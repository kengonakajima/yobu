import Foundation
import AVFoundation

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

/// Reads text aloud: ずんだもん (VOICEVOX) while its engine is running, else the Mac's built-in voice.
/// speak() returns when the reading ends or is stopped.
@MainActor
final class Voice: NSObject, AVAudioPlayerDelegate, AVSpeechSynthesizerDelegate {
    private let synth = AVSpeechSynthesizer()
    private var player: AVAudioPlayer?
    private var cache: [String: Data] = [:]
    private var madeBy: [String: String] = [:]
    private var token = 0                 // which speak() is current
    private var continuation: CheckedContinuation<Void, Never>?
    /// Called while the voice is being made (a few seconds the first time for each text).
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
    func prepare(_ text: String, zundafy: Bool = true) {
        Task { _ = await audio(for: text, zundafy: zundafy) }
    }

    private func cacheKey(for text: String, zundafy: Bool) -> String {
        (zundafy ? "z:" : "r:") + text
    }

    private func audio(for text: String, zundafy: Bool) async -> Data? {
        if UserDefaults.standard.string(forKey: "tts") == "mac" { return nil }
        let key = cacheKey(for: text, zundafy: zundafy)
        // The cache remembers which voice made the audio, so starting or stopping VOICEVOX takes effect
        // on the next reading.
        if await VoiceVox.isUp() {
            if let hit = cache[key], madeBy[key] == "voicevox" { return hit }
            // ずんだもん speaks his own way: 「〜なのだ」. Skip zundafy when the text is already in ずんだもん tone.
            let spoken: String
            if zundafy && UserDefaults.standard.string(forKey: "zundaTone") != "off",
               let zunda = await Judge.zundafy(text) {
                log("zunda: \(zunda.replacingOccurrences(of: "\n", with: " ⏎ "))")
                spoken = zunda
            } else {
                spoken = text
            }
            if let wav = await VoiceVox.synthesize(spoken) {
                store(key, wav, by: "voicevox")
                return wav
            }
        }
        return nil
    }

    private func store(_ key: String, _ data: Data, by: String) {
        if cache.count > 40 { cache.removeAll(); madeBy.removeAll() }
        if madeBy[key] != by { log("voice: \(by)") }
        cache[key] = data
        madeBy[key] = by
    }

    func speak(_ text: String, zundafy: Bool = true) async {
        token += 1
        let mine = token
        let key = cacheKey(for: text, zundafy: zundafy)
        if cache[key] == nil { onPreparing?() }
        let data = await audio(for: text, zundafy: zundafy)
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
