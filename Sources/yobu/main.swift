import AppKit
import SwiftUI
import AVFoundation

let PORT: UInt16 = 9400

// MARK: - Log

private let logDirURL: URL = {
    let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/yobu")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}()
private let logURL = logDirURL.appendingPathComponent("yobu.log")
private let eventsURL = logDirURL.appendingPathComponent("events.jsonl")
private let logQueue = DispatchQueue(label: "yobu.log")
private let logStamp: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return f
}()
private let isoStamp: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    f.timeZone = TimeZone.current
    return f
}()

private func appendLine(_ data: Data, to url: URL) {
    if let handle = try? FileHandle(forWritingTo: url) {
        handle.seekToEndOfFile()
        handle.write(data)
        try? handle.close()
    } else {
        try? data.write(to: url)
    }
}

func log(_ message: String) {
    let now = Date()
    logQueue.async {
        let line = "\(logStamp.string(from: now)) \(message)\n"
        appendLine(Data(line.utf8), to: logURL)
    }
}

func logEvent(_ event: String, _ fields: [String: Any] = [:]) {
    let now = Date()
    var record = fields
    record["ts"] = isoStamp.string(from: now)
    record["event"] = event
    guard JSONSerialization.isValidJSONObject(record),
          var data = try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys, .withoutEscapingSlashes]) else {
        return
    }
    data.append(0x0A) // newline
    logQueue.async {
        appendLine(data, to: eventsURL)
    }
}

// MARK: - Model

struct Answer {
    let text: String
    let how: String   // voice | click | text | cancel
}

final class Call {
    let id: String
    let from: String
    let text: String
    let created = Date()
    var rounds = 0
    var answer: Answer?
    var answeredAt: Date?
    /// Seconds from the start of one reading to the start of the next.
    let repeatEvery: Double

    /// `defaults write local.yobu repeatSeconds 30` changes the default interval.
    static var defaultRepeat: Double {
        let d = UserDefaults.standard.double(forKey: "repeatSeconds")
        return d > 0 ? d : 60
    }

    init(from: String, text: String, repeatEvery: Double? = nil) {
        id = String(UUID().uuidString.prefix(8)).lowercased()
        self.from = from
        self.text = text
        self.repeatEvery = max(10, repeatEvery ?? Call.defaultRepeat)
    }
}

// MARK: - Panel

final class PanelModel: ObservableObject {
    @Published var from = ""
    @Published var text = ""
    @Published var status = ""
    @Published var conversation: [String] = []
    @Published var queued = 0
    @Published var draft = ""
    var onOK: (() -> Void)?
    var onSend: ((String) -> Void)?
}

struct CallView: View {
    @ObservedObject var m: PanelModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "bell.fill").foregroundStyle(.orange)
                Text("\(m.from) が呼んでいます").font(.headline)
                Spacer()
                if m.queued > 0 { Text("ほか \(m.queued) 件").font(.callout).foregroundStyle(.secondary) }
            }
            if m.text.count > 220 {
                ScrollView { message }.frame(height: 220)
            } else {
                message.fixedSize(horizontal: false, vertical: true)
            }
            if !m.conversation.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(m.conversation.suffix(6).enumerated()), id: \.offset) { _, line in
                            Text(line).font(.callout).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(8)
                }
                .frame(maxHeight: 110)
                .background(Color.secondary.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }
            Text(m.status.isEmpty ? " " : m.status)
                .font(.callout).foregroundStyle(.secondary).lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack {
                TextField("返事を書く(Enter で送る)", text: $m.draft)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        let t = m.draft.trimmingCharacters(in: .whitespacesAndNewlines)
                        if t.isEmpty { m.onOK?() } else { m.onSend?(t) }
                    }
                Button("わかった") { m.onOK?() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
            }
        }
        .padding(16)
        .frame(width: 460)
    }

    private var message: some View {
        Text(m.text).font(.title3).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

final class KeyPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

// MARK: - Call center

@MainActor
final class CallCenter {
    private var calls: [String: Call] = [:]
    private var pending: [Call] = []
    private var current: Call?
    private var running = false
    private let voice = Voice()
    private let model = PanelModel()
    private var panel: KeyPanel?
    private var hosting: NSHostingView<CallView>?
    var onChange: (() -> Void)?

    var summary: String {
        guard let current else { return "待機中" }
        return "\(current.from) が呼び出し中" + (pending.isEmpty ? "" : "(ほか \(pending.count) 件)")
    }

    init() {
        model.onOK = { [weak self] in self?.answerCurrent(Answer(text: "(クリックで了解。言葉での返事はなし)", how: "click")) }
        model.onSend = { [weak self] t in self?.answerCurrent(Answer(text: t, how: "text")) }
    }

    // MARK: HTTP

    func handle(_ req: HTTPRequest) async -> HTTPResponse {
        let wait = Double(req.headers["x-wait"] ?? req.query["wait"] ?? "") ?? 100
        switch (req.method, req.path) {
        case ("POST", "/call"):
            var text = String(decoding: req.body, as: UTF8.self)
            var from = req.headers["x-from"] ?? req.query["from"] ?? ""
            if (req.headers["content-type"] ?? "").contains("json"),
               let obj = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any] {
                text = obj["text"] as? String ?? ""
                if let f = obj["from"] as? String { from = f }
            }
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            from = from.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return .text(400, "読み上げる文がありません\n") }
            let every = Double(req.headers["x-repeat"] ?? req.query["repeat"] ?? "")
            let call = enqueue(from: from.isEmpty ? "エージェント" : from, text: text, repeatEvery: every)
            return await result(of: call, wait: wait)
        case ("GET", "/wait"):
            guard let call = calls[req.query["id"] ?? ""] else { return .text(404, "その id の呼び出しはありません\n") }
            return await result(of: call, wait: wait)
        case ("POST", "/cancel"):
            guard let call = calls[req.query["id"] ?? ""] else { return .text(404, "その id の呼び出しはありません\n") }
            if call.answer == nil { answer(call, Answer(text: "", how: "cancel")) }
            return .text(200, "取り消しました\n")
        case ("GET", "/status"):
            var list: [[String: Any]] = []
            for c in ([current].compactMap { $0 } + pending) where c.answer == nil {
                list.append(["id": c.id, "from": c.from, "text": c.text,
                             "ringing": c === current, "seconds": Int(Date().timeIntervalSince(c.created))])
            }
            let data = (try? JSONSerialization.data(withJSONObject: ["calls": list], options: [.prettyPrinted])) ?? Data()
            return HTTPResponse(status: 200, headers: ["Content-Type": "application/json; charset=utf-8"], body: data)
        default:
            return .text(404, "POST /call, GET /wait?id=, POST /cancel?id=, GET /status\n")
        }
    }

    /// Waits up to `wait` seconds for the answer. 202 means "still ringing, ask again with /wait".
    private func result(of call: Call, wait: Double) async -> HTTPResponse {
        let deadline = Date().addingTimeInterval(max(0, min(wait, 3600)))
        while call.answer == nil && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(150))
        }
        guard let answer = call.answer else { return .text(202, "", headers: ["X-Call-Id": call.id]) }
        if answer.how == "cancel" { return .text(410, "", headers: ["X-Call-Id": call.id, "X-How": "cancel"]) }
        return .text(200, answer.text, headers: ["X-Call-Id": call.id, "X-How": answer.how])
    }

    // MARK: Queue

    func enqueue(from: String, text: String, repeatEvery: Double? = nil) -> Call {
        let call = Call(from: from, text: text, repeatEvery: repeatEvery)
        calls[call.id] = call
        pending.append(call)
        log("call \(call.id) from=\(from) text=\(text.replacingOccurrences(of: "\n", with: " ⏎ "))")
        logEvent("call_enqueued", [
            "call_id": call.id,
            "from": from,
            "call_text": text,
            "repeat_every": call.repeatEvery,
            "queue_depth": pending.count + (current == nil ? 0 : 1)
        ])
        // Forget answered calls after an hour.
        let old = Date().addingTimeInterval(-3600)
        calls = calls.filter { $0.value.answeredAt.map { $0 > old } ?? true }
        refresh()
        if !running {
            running = true
            Task { await pump() }
        }
        return call
    }

    private func pump() async {
        while !pending.isEmpty {
            let call = pending.removeFirst()
            if call.answer != nil { continue }
            current = call
            refresh()
            await ring(call)
            current = nil
            refresh()
        }
        running = false
        hidePanel()
    }

    private func answerCurrent(_ a: Answer) {
        if let current { answer(current, a) }
    }

    private func answer(_ call: Call, _ a: Answer) {
        guard call.answer == nil else { return }
        let answeredAt = Date()
        call.answer = a
        call.answeredAt = answeredAt
        let elapsedMs = Int(answeredAt.timeIntervalSince(call.created) * 1000)
        log("answer \(call.id) how=\(a.how) rounds=\(call.rounds) elapsed_ms=\(elapsedMs) text=\(a.text.replacingOccurrences(of: "\n", with: " ⏎ "))")
        logEvent("call_answered", [
            "call_id": call.id,
            "from": call.from,
            "call_text": call.text,
            "rounds": call.rounds,
            "how": a.how,
            "answer_text": a.text,
            "elapsed_ms": elapsedMs
        ])
        pending.removeAll { $0 === call }
        if call === current { voice.stop() }
        refresh()
    }

    private func refresh() {
        model.queued = pending.count
        onChange?()
    }

    // MARK: Ringing

    /// Reads the message, converses with the user via ずんだもん until a real answer is ready, and repeats if unanswered.
    private func ring(_ call: Call) async {
        model.from = call.from
        model.text = call.text
        model.draft = ""
        model.status = ""
        model.conversation = []
        showPanel()

        let session = Judge.Session(from: call.from, callText: call.text)
        var closingSpeak: String?
        let ear = Ear()
        let earReady = Task { @MainActor () -> String? in
            do { try await ear.start(); return nil } catch { return "\(error)" }
        }
        var round = 0
        while call.answer == nil {
            round += 1
            call.rounds = round
            let reading = round == 1 ? "読み上げています" : "読み上げています(\(round) 回目)"
            model.status = reading
            voice.onPreparing = { [weak self] in self?.model.status = "声を作っています…" }
            let prep = Task { @MainActor [weak self] in
                // The label flips back once the audio is ready; cheap to poll.
                try? await Task.sleep(for: .seconds(4))
                if !Task.isCancelled { self?.model.status = reading }
            }
            defer { prep.cancel() }
            let roundStart = Date()
            log("read \(call.id) #\(round)")
            logEvent("call_read", [
                "call_id": call.id,
                "from": call.from,
                "call_text": call.text,
                "round": round
            ])
            await voice.speak("\(call.from) からです。" + call.text)
            if call.answer != nil { break }
            // The same message is read again `repeatEvery` seconds after this reading began, and never
            // sooner than 8 s after it ended, so there is always time to answer.
            var nextAt = max(roundStart.addingTimeInterval(call.repeatEvery), Date().addingTimeInterval(8))

            if let problem = await earReady.value {
                if round == 1 {
                    log("ear unavailable: \(problem)")
                    logEvent("ear_error", [
                        "call_id": call.id,
                        "round": round,
                        "error": problem
                    ])
                }
                model.status = "声は聞き取れません(\(problem))。ボタンか入力で返事してください"
                await pause(nextAt.timeIntervalSinceNow, call)
                continue
            }
            try? await Task.sleep(for: .milliseconds(250))   // let the speaker's tail die out
            // Keep listening & conversing until the next reading is due.
            while call.answer == nil, nextAt.timeIntervalSinceNow > 0.5 {
                let heardResult = await listen(ear, call, until: nextAt)
                guard let heard = heardResult.text else {
                    if call.answer == nil {
                        logEvent("listen_timeout", [
                            "call_id": call.id,
                            "from": call.from,
                            "round": round,
                            "listen_ms": heardResult.listenMs
                        ])
                    }
                    break
                }
                model.status = "考えています: \(heard)"
                let decision = await session.respond(to: heard, round: round)
                let superseded = call.answer != nil
                logEvent("speech_heard", [
                    "call_id": call.id,
                    "from": call.from,
                    "call_text": call.text,
                    "round": round,
                    "turn": session.heardCount,
                    "history_turns": session.history.count,
                    "raw_heard": heard,
                    "listen_ms": heardResult.listenMs,
                    "is_addressed": Judge.isAddressed(heard),
                    "superseded": superseded,
                    "decision": decision.toDictionary()
                ])
                let oneLineHeard = heard.replacingOccurrences(of: "\n", with: " ⏎ ")
                let oneLineSpeak = decision.speak.replacingOccurrences(of: "\n", with: " ⏎ ")
                let oneLineAnswer = decision.answerForAgent.replacingOccurrences(of: "\n", with: " ⏎ ")
                let oneLineReason = decision.reason.replacingOccurrences(of: "\n", with: " ")
                log("heard \(call.id) #\(round) action=\(decision.action.rawValue) cat=\(decision.category) ms=\(decision.latencyMs) raw=\(oneLineHeard) speak=\(oneLineSpeak) answer=\(oneLineAnswer) reason=\(oneLineReason)")
                if superseded { break }

                switch decision.action {
                case .ignore:
                    model.status = "関係なさそうなので続けます(\(decision.category)): \(heard)"
                    await pause(1.2, call)
                case .replyToUser:
                    model.conversation.append("あなた: \(heard)")
                    model.conversation.append("ずんだもん: \(decision.speak)")
                    showPanel()
                    model.status = "ずんだもん: \(decision.speak)"
                    logEvent("agent_spoke", [
                        "call_id": call.id,
                        "round": round,
                        "turn": session.heardCount,
                        "action": "reply_to_user",
                        "text": decision.speak,
                        "wait_seconds": decision.waitSeconds
                    ])
                    voice.onPreparing = { [weak self] in self?.model.status = "返事の声を作っています…" }
                    await voice.speak(decision.speak, zundafy: false)
                    if call.answer != nil { break }
                    try? await Task.sleep(for: .milliseconds(250))   // let the speaker's tail die out
                    nextAt = Date().addingTimeInterval(Double(decision.waitSeconds))
                case .complete:
                    closingSpeak = decision.speak
                    model.conversation.append("あなた: \(heard)")
                    model.conversation.append("ずんだもん: \(decision.speak)")
                    showPanel()
                    answer(call, Answer(text: decision.answerForAgent, how: "voice"))
                }
            }
        }
        await ear.stop()
        if call.answer?.how == "voice" {
            let closing = closingSpeak ?? "了解なのだ、伝えるのだ！"
            model.status = "伝えます: \(call.answer?.text ?? "")"
            logEvent("agent_spoke", [
                "call_id": call.id,
                "round": call.rounds,
                "turn": session.heardCount,
                "action": "complete",
                "text": closing
            ])
            await voice.speak(closing, zundafy: false)
        }
    }

    /// Returns what was said (after ~1.6 s of silence) and how long we listened, or text == nil if nothing was said before `deadline`.
    private func listen(_ ear: Ear, _ call: Call, until deadline: Date) async -> (text: String?, listenMs: Int) {
        ear.open()
        defer { ear.close() }
        let start = Date()
        var last = ""
        var lastChange = Date()
        while true {
            try? await Task.sleep(for: .milliseconds(150))
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            if call.answer != nil { return (nil, ms) }
            let now = Date()
            let text = ear.text
            if text != last { last = text; lastChange = now }
            let left = max(0, Int(deadline.timeIntervalSince(now).rounded()))
            let how = Judge.strictReplyWord ? "「ずんだもん、…」と呼びかけて返事をどうぞ" : "声で返事をどうぞ"
            model.status = last.isEmpty ? "聞いています… \(how)(次の読み上げまで \(left) 秒)" : "聞いています: \(last)"
            if last.isEmpty {
                if now >= deadline { return (nil, ms) }
            } else if now.timeIntervalSince(lastChange) > quiet(last) || now.timeIntervalSince(start) > 90 {
                await ear.flush()
                try? await Task.sleep(for: .milliseconds(350))
                let flushed = ear.text
                if flushed != last && now.timeIntervalSince(start) <= 90 {
                    last = flushed; lastChange = Date()
                    continue
                }
                let finalMs = Int(Date().timeIntervalSince(start) * 1000)
                return (flushed.isEmpty ? last : flushed, finalMs)
            }
        }
    }

    /// How long a silence ends the utterance. After just 「ずんだもん」 people pause before the reply itself,
    /// so wait longer there.
    private func quiet(_ heard: String) -> Double {
        Judge.isOnlyReplyWord(heard) ? 5 : 1.6
    }

    private func pause(_ seconds: Double, _ call: Call) async {
        let until = Date().addingTimeInterval(seconds)
        while call.answer == nil && Date() < until {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    // MARK: Window

    private func showPanel() {
        if panel == nil {
            let p = KeyPanel(contentRect: NSRect(x: 0, y: 0, width: 460, height: 200),
                             styleMask: [.titled, .nonactivatingPanel],
                             backing: .buffered, defer: false)
            p.title = "呼び出し"
            p.level = .floating
            p.isFloatingPanel = true
            p.hidesOnDeactivate = false
            p.becomesKeyOnlyIfNeeded = true
            p.isReleasedWhenClosed = false
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            let h = NSHostingView(rootView: CallView(m: model))
            p.contentView = h
            hosting = h
            panel = p
        }
        guard let panel, let hosting else { return }
        hosting.layoutSubtreeIfNeeded()
        panel.setContentSize(hosting.fittingSize)
        if let screen = NSScreen.main {
            let v = screen.visibleFrame
            panel.setFrameTopLeftPoint(NSPoint(x: v.maxX - panel.frame.width - 20, y: v.maxY - 20))
        }
        panel.orderFrontRegardless()
    }

    private func hidePanel() {
        panel?.orderOut(nil)
    }
}

// MARK: - App

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var item: NSStatusItem!
    private var statusLine: NSMenuItem!
    private let center = CallCenter()
    private var server: HTTPServer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        statusLine = NSMenuItem(title: "待機中", action: nil, keyEquivalent: "")
        menu.addItem(statusLine)
        menu.addItem(NSMenuItem(title: "http://127.0.0.1:\(PORT)", action: nil, keyEquivalent: ""))
        menu.addItem(.separator())
        let test = NSMenuItem(title: "試しに呼ぶ", action: #selector(testCall), keyEquivalent: "")
        test.target = self
        menu.addItem(test)
        let quit = NSMenuItem(title: "終了", action: #selector(quitApp), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
        item.menu = menu
        center.onChange = { [weak self] in self?.updateIcon() }
        updateIcon()

        do {
            let center = self.center
            let server = try HTTPServer(port: PORT) { req in await center.handle(req) }
            server.onFailure = { message in
                // Most likely another copy already owns the port. Exit cleanly so launchd does not loop.
                log("http listener failed: \(message)")
                exit(0)
            }
            server.start()
            self.server = server
            log("started on 127.0.0.1:\(PORT), judge=\(Judge.apiKey == nil ? "none (no key)" : Judge.model), zunda=\(Judge.zundaModel), strict=\(Judge.strictReplyWord)")
            logEvent("app_started", [
                "port": Int(PORT),
                "judge_model": Judge.model,
                "zunda_model": Judge.zundaModel,
                "has_api_key": Judge.apiKey != nil,
                "strict_reply_word": Judge.strictReplyWord
            ])
        } catch {
            log("could not start http listener: \(error)")
            exit(0)
        }
        Task { _ = await Ear.requestMicPermission() }
    }

    private func updateIcon() {
        let ringing = center.summary != "待機中"
        item.button?.image = NSImage(systemSymbolName: ringing ? "bell.badge.fill" : "bell",
                                     accessibilityDescription: "yobu")
        statusLine.title = center.summary
    }

    @objc private func testCall() {
        _ = center.enqueue(from: "テスト", text: "これは呼び出しの試しです。聞こえたら返事をしてください。")
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}

// CLI test helpers:
//   `yobu --judge "<呼び出し文>" "<聞こえた文>" [...]`   (independent single-turn checks)
//   `yobu --chat "<呼び出し文>" "<発話1>" "<発話2>" [...]` (stateful multi-turn conversation)
//   `yobu --classify "<聞こえた文>" [...]`
if CommandLine.arguments.count >= 3,
   ["--judge", "--chat", "--classify"].contains(CommandLine.arguments[1]) {
    let mode = CommandLine.arguments[1]
    let callText: String
    let samples: [String]
    if mode == "--judge" || mode == "--chat" {
        guard CommandLine.arguments.count >= 4 else {
            fputs("使い方: yobu \(mode) <呼び出し文> <聞こえた文> [...]\n", stderr)
            exit(2)
        }
        callText = CommandLine.arguments[2]
        samples = Array(CommandLine.arguments.dropFirst(3))
    } else {
        callText = "確認が終わったら教えてください。進めていいですか"
        samples = Array(CommandLine.arguments.dropFirst(2))
    }
    let sem = DispatchSemaphore(value: 0)
    Task.detached {
        let sharedSession = Judge.Session(from: "テスト", callText: callText)
        for (idx, heard) in samples.enumerated() {
            let session = (mode == "--chat") ? sharedSession : Judge.Session(from: "テスト", callText: callText)
            let d = await session.respond(to: heard, round: 1)
            var out = d.toDictionary()
            out["turn"] = idx + 1
            out["raw_heard"] = heard
            out["call_text"] = callText
            if let data = try? JSONSerialization.data(withJSONObject: out, options: [.sortedKeys, .withoutEscapingSlashes]),
               let json = String(data: data, encoding: .utf8) {
                print(json)
            }
            if mode == "--chat" && d.action == .complete { break }
        }
        sem.signal()
    }
    sem.wait()
    exit(0)
}

let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { AppDelegate() }
app.delegate = delegate
app.run()
