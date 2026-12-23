import Foundation
import AVFoundation
import Speech

struct EarError: Error, CustomStringConvertible {
    let description: String
    init(_ s: String) { description = s }
}

/// Microphone + on-device speech recognition (SpeechAnalyzer, macOS 26). Nothing leaves this Mac.
/// The mic engine runs for the whole call, but audio reaches the recognizer only between open() and close(),
/// so the app never hears its own reading voice.
final class Ear {
    private let engine = AVAudioEngine()
    private var analyzer: SpeechAnalyzer?
    private var continuation: AsyncStream<AnalyzerInput>.Continuation?
    private var resultsTask: Task<Void, Never>?
    private var analyzerFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var converterInputFormat: AVAudioFormat?
    private let lock = NSLock()
    private var feeding = false          // guarded by lock
    private var started = false

    // Main thread only.
    private var finals = ""
    private var volatile = ""
    private var generation = 0
    /// Everything heard since open(): finished segments plus the segment being spoken.
    var text: String { (finals + volatile).trimmingCharacters(in: .whitespacesAndNewlines) }

    static func requestMicPermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    @MainActor
    func start(locale: Locale = Locale(identifier: "ja-JP")) async throws {
        guard await Ear.requestMicPermission() else { throw EarError("マイクの許可がありません") }
        let supported = await SpeechTranscriber.supportedLocales
        guard supported.contains(where: { $0.identifier(.bcp47) == locale.identifier(.bcp47) }) else {
            throw EarError("この Mac の音声認識は \(locale.identifier) に対応していません")
        }
        let module = SpeechTranscriber(locale: locale,
                                       transcriptionOptions: [],
                                       reportingOptions: [.volatileResults, .fastResults],
                                       attributeOptions: [])
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
            try await request.downloadAndInstall()
        }
        guard let fmt = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else {
            throw EarError("音声認識に合う音声形式がありません")
        }
        analyzerFormat = fmt
        let analyzer = SpeechAnalyzer(modules: [module])
        self.analyzer = analyzer
        let (stream, cont) = AsyncStream<AnalyzerInput>.makeStream()
        continuation = cont

        resultsTask = Task { [weak self] in
            do {
                for try await result in module.results {
                    let text = String(result.text.characters)
                    let isFinal = result.isFinal
                    DispatchQueue.main.async {
                        guard let self else { return }
                        if isFinal { self.finals += text; self.volatile = "" } else { self.volatile = text }
                    }
                }
            } catch {
                log("ear: recognition stream ended: \(error)")
            }
        }
        // Bias recognition toward the wake word and common reply words.
        let context = AnalysisContext()
        context.contextualStrings[.general] = ["ずんだもん", "OK", "オーケー", "オッケー", "了解", "戻しました", "続けて"]
        try? await analyzer.setContext(context)
        try await analyzer.start(inputSequence: stream)

        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw EarError("マイクが見つかりません") }
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
            self?.feed(buffer)
        }
        engine.prepare()
        try engine.start()
        started = true
    }

    /// Start hearing. Clears what was heard before.
    @MainActor
    func open() {
        finals = ""; volatile = ""
        generation += 1
        lock.lock(); feeding = true; lock.unlock()
    }

    @MainActor
    func close() {
        lock.lock(); feeding = false; lock.unlock()
    }

    /// Ask the recognizer to finish the segment in progress now instead of waiting for its own end-of-speech.
    func flush() async {
        try? await analyzer?.finalize(through: nil)
    }

    private func feed(_ buffer: AVAudioPCMBuffer) {
        lock.lock(); defer { lock.unlock() }
        guard feeding, let continuation, let outFormat = analyzerFormat else { return }
        if converter == nil || converterInputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: outFormat)
            converterInputFormat = buffer.format
        }
        guard let converter else { return }
        let ratio = outFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity) else { return }
        var consumed = false
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, outStatus in
            if consumed { outStatus.pointee = .noDataNow; return nil }
            consumed = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, out.frameLength > 0 else { return }
        continuation.yield(AnalyzerInput(buffer: out))
    }

    private func detach() -> AsyncStream<AnalyzerInput>.Continuation? {
        lock.lock(); defer { lock.unlock() }
        feeding = false
        let cont = continuation
        continuation = nil
        return cont
    }

    func stop() async {
        let cont = detach()
        if started {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            started = false
        }
        cont?.finish()
        try? await analyzer?.finalizeAndFinishThroughEndOfInput()
        resultsTask?.cancel()
    }
}
