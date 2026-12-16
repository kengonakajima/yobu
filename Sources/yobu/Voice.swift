import Foundation
import AVFoundation

/// Makes speech audio with Google's Gemini TTS. The key is read from ~/keys/gemini-tts-geminitest202501.txt.
enum GoogleTTS {
    /// `defaults write local.yobu googleModel gemini-3.8-flash-lite-tts` / `googleVoice Puck` to change.
    static var model: String { UserDefaults.standard.string(forKey: "googleModel") ?? "gemini-3.8-flash-tts" }
    static var voiceName: String { UserDefaults.standard.string(forKey: "googleVoice") ?? "Kore" }

    static let apiKey: String? = {
        if let env = ProcessInfo.processInfo.environment["GOOGLE_TTS_API_KEY"], !env.isEmpty { return env }
        let file = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("keys/gemini-tts-geminitest202501.txt")
        guard let s = try? String(contentsOf: file, encoding: .utf8),
              let r = s.range(of: #"AIza[A-Za-z0-9_\-]+"#, options: .regularExpression) else { return nil }
        return String(s[r])
    }()

    /// Returns audio AVAudioPlayer can play (WAV), or nil on any failure.
    static func synthesize(_ text: String) async -> Data? {
        guard let key = apiKey else { return nil }
        let body: [String: Any] = [
            "contents": [["parts": [["text": text]]]],
            "generationConfig": [
                "responseModalities": ["AUDIO"],
                "speechConfig": ["voiceConfig": ["prebuiltVoiceConfig": ["voiceName": voiceName]]]
            ]
        ]
        var req = URLRequest(url: URL(string:
            "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 25
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(key, forHTTPHeaderField: "X-Goog-Api-Key")
        do {
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (data, response) = try await URLSession.shared.data(for: req)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else {
                log("google tts: HTTP \(status) \(String(decoding: data.prefix(300), as: UTF8.self))")
                return nil
            }
            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let candidates = obj["candidates"] as? [[String: Any]],
                  let content = candidates.first?["content"] as? [String: Any],
                  let parts = content["parts"] as? [[String: Any]],
                  let inline = parts.compactMap({ $0["inlineData"] as? [String: Any] }).first,
                  let b64 = inline["data"] as? String,
                  let audio = Data(base64Encoded: b64), !audio.isEmpty else {
                log("google tts: no audio in the answer")
                return nil
            }
            let mime = (inline["mimeType"] as? String ?? "").lowercased()
            if mime.contains("wav") { return audio }
            // Raw 16-bit mono PCM ("audio/L16;rate=24000"): put a WAV header in front.
            var rate = 24000
            if let r = mime.range(of: #"rate=(\d+)"#, options: .regularExpression),
               let n = Int(mime[r].dropFirst(5)) { rate = n }
            return wav(pcm: audio, rate: rate)
        } catch {
            log("google tts: \(error.localizedDescription)")
            return nil
        }
    }

    private static func wav(pcm: Data, rate: Int) -> Data {
        func le<T: FixedWidthInteger>(_ v: T) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
        var d = Data("RIFF".utf8)
        d += le(UInt32(36 + pcm.count)) + Data("WAVEfmt ".utf8)
        d += le(UInt32(16)) + le(UInt16(1)) + le(UInt16(1))
        d += le(UInt32(rate)) + le(UInt32(rate * 2)) + le(UInt16(2)) + le(UInt16(16))
        d += Data("data".utf8) + le(UInt32(pcm.count)) + pcm
        return d
    }
}

/// Makes speech audio with a VOICEVOX engine running on this Mac (ずんだもん). Nothing leaves this Mac.
/// Usable only while the engine answers at 127.0.0.1:50021 (the VOICEVOX app, or the engine alone).
enum VoiceVox {
    static var base: String { UserDefaults.standard.string(forKey: "voicevoxURL") ?? "http://127.0.0.1:50021" }
    /// `defaults write local.yobu zundaStyle あまあま` picks another style of ずんだもん.
    static var styleName: String { UserDefaults.standard.string(forKey: "zundaStyle") ?? "ノーマル" }
    private static var styleID: Int?

    private static func data(_ req: URLRequest) async -> Data? {
        guard let (data, response) = try? await URLSession.shared.data(for: req),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return data
    }

    @MainActor
    private static func speaker() async -> Int? {
        if let styleID { return styleID }
        var req = URLRequest(url: URL(string: base + "/speakers")!)
        req.timeoutInterval = 3
        guard let data = await data(req),
              let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              let zunda = list.first(where: { ($0["name"] as? String) == "ずんだもん" }),
              let styles = zunda["styles"] as? [[String: Any]] else { return nil }
        let style = styles.first { ($0["name"] as? String) == styleName } ?? styles.first
        styleID = style?["id"] as? Int
        return styleID
    }

    /// True while the engine answers. Returns at once when it is not running.
    @MainActor
    static func isUp() async -> Bool {
        if styleID != nil {
            var req = URLRequest(url: URL(string: base + "/version")!)
            req.timeoutInterval = 2
            if await data(req) != nil { return true }
            styleID = nil
            return false
        }
        return await speaker() != nil
    }

    /// WAV audio, or nil when the engine is not running (returns at once in that case).
    @MainActor
    static func synthesize(_ text: String) async -> Data? {
        guard let id = await speaker() else { return nil }
        var comps = URLComponents(string: base + "/audio_query")!
        comps.queryItems = [URLQueryItem(name: "text", value: text), URLQueryItem(name: "speaker", value: String(id))]
        // URLComponents leaves "+" as is; the engine would read it as a space.
        comps.percentEncodedQuery = comps.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        var query = URLRequest(url: comps.url!)
        query.httpMethod = "POST"
        query.timeoutInterval = 10
        guard let queryJSON = await data(query) else { log("voicevox: audio_query failed"); return nil }
        var synth = URLRequest(url: URL(string: base + "/synthesis?speaker=\(id)")!)
        synth.httpMethod = "POST"
        synth.timeoutInterval = 60
        synth.setValue("application/json", forHTTPHeaderField: "Content-Type")
        synth.httpBody = queryJSON
        guard let wav = await data(synth), !wav.isEmpty else { log("voicevox: synthesis failed"); return nil }
        return wav
    }
}

/// Reads text aloud: ずんだもん (VOICEVOX) while its engine is running, else Google's voice, else the Mac's.
/// speak() returns when the reading ends or is stopped.
@MainActor
final class Voice: NSObject, AVAudioPlayerDelegate, AVSpeechSynthesizerDelegate {
    private let synth = AVSpeechSynthesizer()
    private var player: AVAudioPlayer?
    private var cache: [String: Data] = [:]
    private var madeBy: [String: String] = [:]
    private var token = 0                 // which speak() is current
    private var continuation: CheckedContinuation<Void, Never>?
    /// Called while the Google voice is being fetched (a few seconds the first time for each text).
    var onPreparing: (() -> Void)?

    private lazy var macVoice: AVSpeechSynthesisVoice? = {
        let all = AVSpeechSynthesisVoice.speechVoices().filter { $0.language == "ja-JP" }
        if let wanted = UserDefaults.standard.string(forKey: "voice"),
           let v = all.first(where: { $0.name.contains(wanted) || $0.identifier == wanted }) { return v }
        func score(_ v: AVSpeechSynthesisVoice) -> Int {
            v.quality.rawValue * 10 + (v.name.contains("Kyoko") ? 1 : 0)
        }
        return all.max { score($0) < score($1) } ?? AVSpeechSynthesisVoice(language: "ja-JP")
    }()

    override init() {
        super.init()
        synth.delegate = self
    }

    /// Fetch audio ahead of time so a later speak() starts at once.
    func prepare(_ text: String) {
        Task { _ = await audio(for: text) }
    }

    private func audio(for text: String) async -> Data? {
        if UserDefaults.standard.string(forKey: "tts") == "mac" { return nil }
        // The cache remembers which voice made the audio, so starting or stopping VOICEVOX takes effect
        // on the next reading.
        if await VoiceVox.isUp() {
            if let hit = cache[text], madeBy[text] == "voicevox" { return hit }
            // ずんだもん speaks his own way: 「〜なのだ」. Falls back to the text as written.
            let zunda = UserDefaults.standard.string(forKey: "zundaTone") == "off" ? nil : await Judge.zundafy(text)
            if let zunda { log("zunda: \(zunda.replacingOccurrences(of: "\n", with: " ⏎ "))") }
            if let wav = await VoiceVox.synthesize(zunda ?? text) {
                store(text, wav, by: "voicevox")
                return wav
            }
        }
        if let hit = cache[text], madeBy[text] == "google" { return hit }
        guard let data = await GoogleTTS.synthesize(text) else { return nil }
        store(text, data, by: "google")
        return data
    }

    private func store(_ text: String, _ data: Data, by: String) {
        if cache.count > 40 { cache.removeAll(); madeBy.removeAll() }
        if madeBy[text] != by { log("voice: \(by)") }
        cache[text] = data
        madeBy[text] = by
    }

    func speak(_ text: String) async {
        token += 1
        let mine = token
        if cache[text] == nil { onPreparing?() }
        let data = await audio(for: text)
        guard mine == token else { return }   // stopped while fetching

        // If the end is never reported, don't let the call hang silently.
        let watchdog = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Double(text.count) * 0.5 + 20))
            if !Task.isCancelled { self?.finish(mine) }
        }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            continuation = c
            if let data, let p = try? AVAudioPlayer(data: data) {
                p.delegate = self
                player = p
                if !p.play() { finish(mine) }
            } else {
                let utterance = AVSpeechUtterance(string: text)
                utterance.voice = macVoice
                synth.speak(utterance)
            }
        }
        watchdog.cancel()
    }

    func stop() {
        player?.stop()
        if synth.isSpeaking { synth.stopSpeaking(at: .immediate) }
        finish(token)
        token += 1
    }

    private func finish(_ which: Int) {
        guard which == token else { return }
        player = nil
        let c = continuation
        continuation = nil
        c?.resume()
    }

    nonisolated func audioPlayerDidFinishPlaying(_ p: AVAudioPlayer, successfully flag: Bool) {
        DispatchQueue.main.async { MainActor.assumeIsolated { if self.player === p { self.finish(self.token) } } }
    }

    nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        DispatchQueue.main.async { MainActor.assumeIsolated { if self.player == nil { self.finish(self.token) } } }
    }

    nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        // stop() already finished the current reading.
    }
}
