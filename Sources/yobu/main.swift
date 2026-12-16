import AppKit
import SwiftUI
import AVFoundation

let PORT: UInt16 = 9400

// MARK: - Log

private let logURL: URL = {
    let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/yobu")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.appendingPathComponent("yobu.log")
}()
private let logQueue = DispatchQueue(label: "yobu.log")
private let logStamp: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return f
}()

func log(_ message: String) {
    logQueue.async {
        let line = "\(logStamp.string(from: Date())) \(message)\n"
        if let handle = try? FileHandle(forWritingTo: logURL) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        } else {
            try? Data(line.utf8).write(to: logURL)
        }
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
        call.answer = a
        call.answeredAt = Date()
        log("answer \(call.id) how=\(a.how) text=\(a.text.replacingOccurrences(of: "\n", with: " ⏎ "))")
        pending.removeAll { $0 === call }
        if call === current { voice.stop() }
        refresh()
    }

    private func refresh() {
        model.queued = pending.count
        onChange?()
    }

    // MARK: Ringing

    /// Reads the message, listens for a reply, and repeats until the call is answered.
    private func ring(_ call: Call) async {
        model.from = call.from
        model.text = call.text
        model.draft = ""
        model.status = ""
        showPanel()
        voice.prepare("伝えます")

        let ear = Ear()
        let earReady = Task { @MainActor () -> String? in
            do { try await ear.start(); return nil } catch { return "\(error)" }
        }
        var round = 0
        while call.answer == nil {
            round += 1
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
            await voice.speak("\(call.from) からです。" + call.text)
            if call.answer != nil { break }
            // The same message is read again `repeatEvery` seconds after this reading began, and never
            // sooner than 8 s after it ended, so there is always time to answer.
            let nextAt = max(roundStart.addingTimeInterval(call.repeatEvery), Date().addingTimeInterval(8))

            if let problem = await earReady.value {
                if round == 1 { log("ear unavailable: \(problem)") }
                model.status = "声は聞き取れません(\(problem))。ボタンか入力で返事してください"
                await pause(nextAt.timeIntervalSinceNow, call)
                continue
            }
            try? await Task.sleep(for: .milliseconds(250))   // let the speaker's tail die out
            // Keep listening until the next reading is due.
            while call.answer == nil, nextAt.timeIntervalSinceNow > 0.5 {
                guard let heard = await listen(ear, call, until: nextAt) else { break }
                if Judge.needsReplyWord && !Judge.isAddressed(heard) {
                    if Judge.isPlainReply(heard) {
                        // 「はい」「OKです」: plainly a reply, no need to call ずんだもん by name.
                        answer(call, Answer(text: heard, how: "voice"))
                        break
                    }
                    // Someone else's voice, or talking to oneself: not sent anywhere, not logged.
                    model.status = "短い返事か、「ずんだもん、…」と呼びかけた声だけを返事にします"
                    await pause(1.5, call)
                    continue
                }
                model.status = "判定しています: \(heard)"
                let verdict = await Judge.check(message: call.text, heard: heard)
                if call.answer != nil { break }
                if verdict.isReply {
                    answer(call, Answer(text: verdict.reply, how: "voice"))
                    break
                }
                log("not a reply (\(call.id)): \(heard)")
                model.status = "返事ではなさそうなので続けます: \(heard)"
                await pause(1.5, call)
            }
        }
        await ear.stop()
        if call.answer?.how == "voice" {
            model.status = "伝えます: \(call.answer?.text ?? "")"
            await voice.speak("伝えます")
        }
    }

    /// Returns what was said (after ~1.6 s of silence), or nil if nothing was said before `deadline`.
    private func listen(_ ear: Ear, _ call: Call, until deadline: Date) async -> String? {
        ear.open()
        defer { ear.close() }
        let start = Date()
        var last = ""
        var lastChange = Date()
        while true {
            try? await Task.sleep(for: .milliseconds(150))
            if call.answer != nil { return nil }
            let now = Date()
            let text = ear.text
            if text != last { last = text; lastChange = now }
            let left = max(0, Int(deadline.timeIntervalSince(now).rounded()))
            let how = Judge.needsReplyWord ? "「はい」「OK」か、「ずんだもん、…」と呼びかけて返事をどうぞ" : "声で返事をどうぞ"
            model.status = last.isEmpty ? "聞いています… \(how)(次の読み上げまで \(left) 秒)" : "聞いています: \(last)"
            if last.isEmpty {
                if now >= deadline { return nil }
            } else if now.timeIntervalSince(lastChange) > quiet(last) || now.timeIntervalSince(start) > 90 {
                await ear.flush()
                try? await Task.sleep(for: .milliseconds(350))
                let flushed = ear.text
                if flushed != last && now.timeIntervalSince(start) <= 90 {
                    last = flushed; lastChange = Date()
                    continue
                }
                return flushed.isEmpty ? last : flushed
            }
        }
    }

    /// How long a silence ends the utterance. After just 「ずんだもん」 people pause before the reply itself,
    /// so wait longer there.
    private func quiet(_ heard: String) -> Double {
        Judge.needsReplyWord && Judge.isOnlyReplyWord(heard) ? 5 : 1.6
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
            log("started on 127.0.0.1:\(PORT), judge=\(Judge.apiKey == nil ? "none (no key)" : Judge.model)")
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

// `yobu --classify "聞こえた文"` prints how that speech would be treated, without starting the app.
if CommandLine.arguments.count >= 3, CommandLine.arguments[1] == "--classify" {
    for heard in CommandLine.arguments.dropFirst(2) {
        let kind = Judge.isAddressed(heard) ? "呼びかけあり" : Judge.isPlainReply(heard) ? "短い返事" : "無視"
        print("\(kind)\t\(heard)")
    }
    exit(0)
}

let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { AppDelegate() }
app.delegate = delegate
app.run()
