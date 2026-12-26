import AVFoundation
import AppKit
import AltitudeCore
import Carbon.HIToolbox
import SwiftUI

@main
struct AltitudeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model = AppModel.shared

    init() {
        // `--render-logo <out.png> <pixels>`: the build script renders the app icon with the app's own logo code.
        let a = CommandLine.arguments
        if let i = a.firstIndex(of: "--render-logo"), i + 2 < a.count, let px = Int(a[i + 2]) {
            exit(AltitudeLogo.writePNG(a[i + 1], pixels: px) ? 0 : 1)
        }
        if let i = a.firstIndex(of: "--render-cursor"), i + 1 < a.count { exit(AgentCursor.writePNG(a[i + 1]) ? 0 : 1) }
    }

    var body: some Scene {
        Window("Daedalus", id: "home") {
            HomeView().environmentObject(model)
                .frame(width: 520).fixedSize()
        }
        .windowResizability(.contentSize)
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About Daedalus") { NSApp.orderFrontStandardAboutPanel(options: [.applicationIcon: NSApp.applicationIconImage as Any]) }
            }
            WindowCommands(model: model)
            CommandMenu("Session") {
                Button("Open Daedalus  (\(HotKey.describe(model.settings.hotkey)))") { OverlayController.shared.toggle() }
                Button("Type to Daedalus") { OverlayController.shared.show(); OverlayController.shared.focusTyping() }.keyboardShortcut("l", modifiers: .command)
                Button(model.voiceMode ? "Switch to Typing" : "Switch to Voice") { model.toggleVoice() }.keyboardShortcut("d", modifiers: .command)
                Button("Stop Task") { model.stop() }.keyboardShortcut(".", modifiers: .command)
                Button(model.muted ? "Unmute Microphone  (\(HotKey.describe(model.settings.muteHotkey)))" : "Mute Microphone  (\(HotKey.describe(model.settings.muteHotkey)))") { model.toggleMute() }
                Divider()
                Button("Clear Drawings") { model.clearDrawings() }.keyboardShortcut("k", modifiers: [.command, .shift])
            }
            CommandGroup(replacing: .help) {
                Button("Daedalus Help") { NSWorkspace.shared.open(URL(string: "https://github.com/carbongotfound/altitude#readme")!) }
                Button("Send Feedback…") { AppDelegate.sendFeedback() }
            }
        }
        Settings {
            SettingsView().environmentObject(model)
        }
    }
}

/// Window › Daedalus (⌘0). Also hands `openWindow` to the model, which AppKit code can't reach.
struct WindowCommands: Commands {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        let _ = model.openHome = { [openWindow] in openWindow(id: "home") }
        CommandGroup(replacing: .newItem) {}
        CommandGroup(before: .windowList) {
            Button("Daedalus") { model.showHome() }.keyboardShortcut("0", modifiers: .command)
            Divider()
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {

    /// Closing the windows ("You are dismissed") leaves it waiting for its name.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let start = ProcessInfo.processInfo.environment["ALTITUDE_LAUNCH_T0"].flatMap(Double.init)
        // `--key-usage <out.txt>`: what the saved OpenRouter key has spent, as OpenRouter counts it, then quits. The key itself is never written.
        if let i = CommandLine.arguments.firstIndex(of: "--key-usage"), i + 1 < CommandLine.arguments.count {
            let out = CommandLine.arguments[i + 1]
            Task.detached {
                var text = "no OpenRouter key saved"
                if let key = AltitudeCore.Settings.load().providers.first(where: { $0.id == "openrouter" })?.apiKey {
                    var req = URLRequest(url: URL(string: "https://openrouter.ai/api/v1/key")!, timeoutInterval: 15)
                    req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
                    do {
                        let (data, _) = try await URLSession.shared.data(for: req)
                        let d = (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["data"] as? [String: Any] ?? [:]
                        text = ["usage", "usage_daily", "limit", "limit_remaining"].map { "\($0): \(d[$0] ?? "?")" }.joined(separator: "\n")
                    } catch { text = "couldn't ask OpenRouter: \(error.localizedDescription)" }
                }
                try? (text + "\n").write(toFile: out, atomically: true, encoding: .utf8); exit(0)
            }
            return
        }
        MainActor.assumeIsolated {
            OverlayController.shared.setUp()
            AnnotationController.shared.setUp()
            AppModel.shared.registerHotKey()
            MicKey.shared.update(AppModel.shared)
            AppModel.shared.launched(CommandLine.arguments)
            SystemControls.shared.onAlert = { text in Task { @MainActor in
                AppModel.shared.log("timer: \(text)")
                OverlayController.shared.show(listen: false); AppModel.shared.show(reply: text)
                for i in 0..<3 { DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 1.2) { NSSound(named: "Glass")?.play() } }
            } }
            DispatchQueue.global(qos: .utility).async { UIElements.refreshMenuOwners() }
            if CommandLine.arguments.contains("--overlay") { OverlayController.shared.show(listen: CommandLine.arguments.contains("--listen")) }
            let args0 = CommandLine.arguments
            if args0.contains("--demo") { OverlayController.shared.show(); AppModel.shared.demo() }
            // `--voice-set`: the voice recorder (Settings > Voice). `--voice-set-test <folder> <wav>`: goes through it by itself with that file
            // instead of the microphone, redoes one, and quits.
            if args0.contains("--voice-set") { VoiceSetWindow.shared.open() }
            if let i = args0.firstIndex(of: "--voice-set-test"), i + 2 < args0.count { Self.testVoiceSet(URL(fileURLWithPath: args0[i + 1]), args0[i + 2]); return }
            // `--settings <tab>`: open Settings on that tab; `--download <model file | kokoro>`: same as its Download button.
            if let i = args0.firstIndex(of: "--settings"), i + 1 < args0.count {
                UserDefaults.standard.set(args0[i + 1], forKey: "settingsTab")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    NSApp.activate()   // the app menu's own "Settings…" item (⌘,)
                    if let m = NSApp.mainMenu?.items.first?.submenu, let k = m.items.firstIndex(where: { $0.keyEquivalent == "," }) { m.performActionForItem(at: k) }
                }
            }
            if let i = args0.firstIndex(of: "--download"), i + 1 < args0.count {
                if args0[i + 1] == "kokoro" { AppModel.shared.downloadVoice() }
                else if let m = WhisperModel.all.first(where: { $0.id == args0[i + 1] }) { AppModel.shared.download(m) }
            }
            // `--mic-test <file> <seconds> <0|1>`: write the mic level every 0.1 s, with Apple's voice processing off or on.
            if let i = args0.firstIndex(of: "--mic-test"), i + 3 < args0.count {
                let out = args0[i + 1], secs = Double(args0[i + 2]) ?? 5, vp = args0[i + 3] == "1"
                let engine = AVAudioEngine(), input = engine.inputNode
                if vp { do { try input.setVoiceProcessingEnabled(true) } catch { try? "vp error \(error)".write(toFile: out, atomically: true, encoding: .utf8); exit(1) } }
                let fmt = input.outputFormat(forBus: 0)
                let lock = NSLock(); nonisolated(unsafe) var lines: [String] = ["format \(fmt)"]
                nonisolated(unsafe) var acc: [Float] = []
                input.installTap(onBus: 0, bufferSize: 4800, format: fmt) { buf, _ in
                    guard let ch = buf.floatChannelData?[0] else { return }
                    let n = Int(buf.frameLength); var sum: Float = 0
                    for k in 0..<n { sum += ch[k] * ch[k] }
                    lock.withLock { acc.append(sqrt(sum / Float(max(1, n)))); if acc.count >= 1 { lines.append(String(format: "%.4f", acc.reduce(0, +) / Float(acc.count))); acc = [] } }
                }
                engine.prepare()
                do { try engine.start() } catch { lock.withLock { lines.append("start error \(error)") } }
                DispatchQueue.main.asyncAfter(deadline: .now() + secs) {
                    engine.stop()
                    try? lock.withLock { lines }.joined(separator: "\n").write(toFile: out, atomically: true, encoding: .utf8); exit(0)
                }
            }
            // `--echo-record <dir> <seconds>`: save the mic and what the Mac is playing, with clock times (echo tests).
            if let i = args0.firstIndex(of: "--echo-record"), i + 2 < args0.count {
                let dir = args0[i + 1], secs = Double(args0[i + 2]) ?? 10
                let lock = NSLock(); nonisolated(unsafe) var parts: [String: (Data, String)] = ["mic": (Data(), ""), "ref": (Data(), "")]
                let save: @Sendable (String, [Float], Double) -> Void = { k, s, t in
                    let late = CMClockGetTime(CMClockGetHostTimeClock()).seconds - t
                    lock.withLock { s.withUnsafeBytes { parts[k]!.0.append(contentsOf: $0) }; parts[k]!.1 += String(format: "%.6f %d %.4f\n", t, s.count, late) }
                }
                let sys = SystemAudio(); sys.onAudio = { save("ref", $0, $1) }
                let engine = AVAudioEngine(), fmt = engine.inputNode.outputFormat(forBus: 0)
                let to = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
                let conv = AVAudioConverter(from: fmt, to: to)!
                engine.inputNode.installTap(onBus: 0, bufferSize: 1600, format: fmt) { buf, when in
                    guard let s = Listener.convert(buf, with: conv, to: to) else { return }
                    save("mic", s, AVAudioTime.seconds(forHostTime: when.hostTime))
                }
                Task {
                    do { try await sys.start(); try engine.start() } catch { try? "\(error)".write(toFile: dir + "/error.txt", atomically: true, encoding: .utf8) }
                    try? await Task.sleep(for: .seconds(secs))
                    lock.withLock { for (k, v) in parts { try? v.0.write(to: URL(fileURLWithPath: "\(dir)/\(k).f32")); try? v.1.write(toFile: "\(dir)/\(k).txt", atomically: true, encoding: .utf8) } }
                    exit(0)
                }
                return
            }
            // `--ax-find <text> <file>`: write the raw Accessibility path of elements in the front app whose text matches.
            if let i = args0.firstIndex(of: "--ax-find"), i + 2 < args0.count {
                let want = args0[i + 1], out = args0[i + 2]
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    let text = UIElements.find(text: want, app: InputDriver.appInFront()?.processIdentifier)
                    try? text.write(toFile: out, atomically: true, encoding: .utf8); exit(0)
                }
            }
            // `--ax-loop <file>` (with --overlay): read the elements as a task does, 8 times, in the background.
            if let i = args0.firstIndex(of: "--ax-loop"), i + 1 < args0.count {
                let out = args0[i + 1]
                Task.detached {
                    var log = ""
                    for _ in 0..<8 {
                        try? await Task.sleep(for: .seconds(1.5))
                        let area = CGDisplayBounds(Screen.displayID())
                        let pid = InputDriver.appShowing(in: area) ?? InputDriver.appInFront()?.processIdentifier
                        let t0 = Date()
                        let list = UIElements.collect(app: pid, area: area), n = list.count, t1 = Date()
                        log += String(format: "collect %d in %.3fs", n, t1.timeIntervalSince(t0))
                        log += "\n"
                    }
                    log += UIElements.menuExtras(area: .infinite).map { "\($0.label) \(Int($0.center.x)),\(Int($0.center.y))" }.joined(separator: "; ")
                    try? log.write(toFile: out, atomically: true, encoding: .utf8); exit(0)
                }
            }
            // `--page-watch <seconds> <file>`: whether the front browser says its page is loading, each time that changes.
            if let i = args0.firstIndex(of: "--page-watch"), i + 2 < args0.count, let secs = Double(args0[i + 1]) {
                let out = args0[i + 2]
                Task.detached {
                    let t0 = Date(); var log = "", last = "", slowest = 0.0
                    while Date().timeIntervalSince(t0) < secs {
                        let a = Date()
                        if let pid = InputDriver.appShowing(in: CGDisplayBounds(Screen.displayID())) {
                            let s = UIElements.toolbarState(app: pid), took = Date().timeIntervalSince(a), now = (s.loading.map { "\($0)" } ?? "unknown") + " " + UIElements.pageAttributes(app: pid)
                            slowest = max(slowest, took)
                            if now != last { log += String(format: "%.2f loading: %@ (read in %.3fs, %d elements)", a.timeIntervalSince1970, now, took, s.visited) + (last.isEmpty ? " buttons: \(s.buttons)" : "") + "\n"; last = now }
                        }
                        try? await Task.sleep(for: .milliseconds(40))
                    }
                    log += String(format: "slowest read %.3fs\n", slowest)
                    try? log.write(toFile: out, atomically: true, encoding: .utf8); exit(0)
                }
                return
            }
            // `--settle-test <folder> <url>...`: opens each page in Safari and waits as a task does; saves the screen then and 3 s later.
            // For checking that it neither looks too early nor waits too long. Run it with its own Safari window in front.
            // "next" instead of a URL: waits for the front browser, whichever it is, to go somewhere by itself.
            if let i = args0.firstIndex(of: "--settle-test"), i + 2 < args0.count {
                let dir = URL(fileURLWithPath: args0[i + 1]), urls = args0[(i + 2)...].compactMap { URL(string: $0) }
                Task {
                    let d = Screen.displayID(); var log = ""
                    for (n, u) in urls.enumerated() {
                        let safari = URL(fileURLWithPath: "/Applications/Safari.app"), from = await Settle.address(display: d), t = Date()
                        if u.absoluteString != "next" { _ = try? await NSWorkspace.shared.open([u], withApplicationAt: safari, configuration: NSWorkspace.OpenConfiguration()) }
                        else if let pid = InputDriver.appShowing(in: CGDisplayBounds(d)) {
                            for _ in 0..<400 where UIElements.pageLoading(app: pid) != true { try? await Task.sleep(for: .milliseconds(30)) }
                        }
                        try? await Task.sleep(for: .milliseconds(120))
                        let opened = Date().timeIntervalSince(t), why = (try? await Settle.wait(display: d, from: from, patience: 1.2)) ?? "failed", took = Date().timeIntervalSince(t)
                        let now = try? await Screen.capture(maxWidth: 800, display: d)
                        try? await Task.sleep(for: .seconds(3))
                        let later = try? await Screen.capture(maxWidth: 800, display: d)
                        try? now?.jpeg.write(to: dir.appendingPathComponent("\(n)-a.jpg")); try? later?.jpeg.write(to: dir.appendingPathComponent("\(n)-b.jpg"))
                        log += String(format: "%d %@ looked at %.2fs (opening took %.2fs): %@\n", n, u.host() ?? "", took, opened, why)
                        try? log.write(to: dir.appendingPathComponent("log.txt"), atomically: true, encoding: .utf8)
                    }
                    try? (log + "end\n").write(to: dir.appendingPathComponent("log.txt"), atomically: true, encoding: .utf8); exit(0)
                }
                return
            }
            // `--quick "volume 20%;mute;wait 2" <file>`: run instant commands one after another and write what each said.
            if let i = args0.firstIndex(of: "--quick"), i + 2 < args0.count {
                let list = args0[i + 1].split(separator: ";").map(String.init), out = args0[i + 2]
                Task {
                    try? await Task.sleep(for: .seconds(1))
                    var log = ""
                    for p in list {
                        if p.hasPrefix("wait "), let s = Double(p.dropFirst(5)) { try? await Task.sleep(for: .seconds(s)); continue }
                        // "click 900 600": the agent's click, with who owns the window there and who is in front afterwards.
                        let n = p.split(separator: " ").compactMap { Double($0) }
                        if p.hasPrefix("click "), n.count == 2 {
                            let at = CGPoint(x: n[0], y: n[1]), owner = InputDriver.topOwner(at: at), mc = SystemControls.missionControlOpen
                            await InputDriver().click(at); try? await Task.sleep(for: .seconds(1.5))
                            log += "\(p) on \(owner) mission control \(mc.map { "\($0)" } ?? "?") -> \(SystemControls.missionControlOpen.map { "\($0)" } ?? "?"), front: \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "?")\n"
                            continue
                        }
                        // "input double 900 600, key cmd+c, wait 0.3, click 9 9": the agent's own input, one right after the other.
                        if p.hasPrefix("input ") {
                            let input = InputDriver()
                            for one in p.dropFirst(6).split(separator: ",") {
                                let w = one.split(separator: " ").map(String.init), x = w.dropFirst().compactMap(Double.init)
                                switch (w.first, x.count) {
                                case ("click", 2): await input.click(CGPoint(x: x[0], y: x[1]))
                                case ("double", 2): await input.click(CGPoint(x: x[0], y: x[1]), count: 2)
                                case ("wait", 1): try? await Task.sleep(for: .seconds(x[0]))
                                case ("key", 0) where w.count == 2: input.keyTarget = await input.agentKeyTarget(); await input.key(w[1])
                                default: log += "?\(one) "
                                }
                            }
                            log += "\(p)\n"; continue
                        }
                        guard let c = SystemCommand.parse(p) else { log += "\(p) -> not instant\n"; continue }
                        let t = Date(), r = await SystemControls.shared.run(c)
                        log += String(format: "%@ -> %@ (%.2fs)\n", p, r ?? "nil: the model does it", Date().timeIntervalSince(t))
                        try? log.write(toFile: out, atomically: true, encoding: .utf8)
                    }
                    try? (log + "end\n").write(toFile: out, atomically: true, encoding: .utf8); exit(0)
                }
                return
            }
            // `--ax-dump <file>`: write the element list the model would get (front app, pointer's display) and quit.
            if let i = args0.firstIndex(of: "--ax-dump"), i + 1 < args0.count {
                let out = args0[i + 1]
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    let area = Screen.displays().reduce(CGRect.null) { $0.union($1.bounds) }
                    let app = InputDriver.appInFront()
                    let t0 = Date()
                    let els = UIElements.collect(app: app?.processIdentifier, area: area)
                    let t1 = Date(); _ = UIElements.collect(app: app?.processIdentifier, area: area)
                    let t2 = Date(); _ = UIElements.menuExtras(area: area)
                    let t3 = Date()
                    let timing = String(format: " second: %.3fs menu: %.3fs", t2.timeIntervalSince(t1), t3.timeIntervalSince(t2))
                    var text = "app: \(app?.localizedName ?? "?") area: \(area) took: \(String(format: "%.3f", Date().timeIntervalSince(t0)))s count: \(els.count)\(timing)\n"
                    for (n, e) in els.enumerated() { text += "\(n + 1) \(e.role) \"\(e.label)\" \(Int(e.frame.midX)),\(Int(e.frame.midY))\n" }
                    try? text.write(toFile: out, atomically: true, encoding: .utf8)
                    exit(0)
                }
            }
            // `--scroll-test <line|pixel|cont> <amount>`: post one scroll at the pointer and quit (tuning scroll events).
            if let i = args0.firstIndex(of: "--scroll-test"), i + 2 < args0.count, let amt = Int32(args0[i + 2]) {
                let p = CGEvent(source: nil)?.location ?? .zero
                let mode = args0[i + 1]
                for _ in 0..<(mode == "line" ? 1 : 10) {
                    let e = CGEvent(scrollWheelEvent2Source: nil, units: mode == "line" ? .line : .pixel, wheelCount: 1, wheel1: mode == "line" ? amt : amt / 10, wheel2: 0, wheel3: 0)
                    if mode == "cont" { e?.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1) }
                    e?.location = p
                    e?.post(tap: .cghidEventTap)
                    usleep(12000)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { exit(0) }
            }
            // `--hear <audio file>`: speak to Daedalus with a recording instead of the microphone.
            if let i = CommandLine.arguments.firstIndex(of: "--hear"), i + 1 < CommandLine.arguments.count {
                OverlayController.shared.show()
                AppModel.shared.startListening(recording: URL(fileURLWithPath: CommandLine.arguments[i + 1]))
            }
            // `--run "instruction"`: open the overlay and start a task (scripting and end-to-end tests).
            let args = CommandLine.arguments
            // `--hide-others`: a clean desktop for recordings; everything comes back when Daedalus quits.
            if args.contains("--hide-others") { NSApp.hideOtherApplications(nil); self.hidOthers = true }
            if let i = args.firstIndex(of: "--run"), i + 1 < args.count {
                OverlayController.shared.show()
                // `--delay N`: show "Listening" for N seconds first (demo recordings with a voice-over of the request).
                let delay = args.firstIndex(of: "--delay").flatMap { $0 + 1 < args.count ? Double(args[$0 + 1]) : nil } ?? 0
                if delay > 0 { AppModel.shared.status = "Listening" }
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { AppModel.shared.send(args[i + 1]) }
                // `--then "next request"` (any number): sent in the same session, each once the one before has ended.
                let later = args.indices.filter { args[$0] == "--then" && $0 + 1 < args.count }.map { args[$0 + 1] }
                if !later.isEmpty {
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(delay + 1))
                        for next in later {
                            var quiet = 0
                            while quiet < 8 { try? await Task.sleep(for: .milliseconds(250)); quiet = AppModel.shared.working ? 0 : quiet + 1 }
                            AppModel.shared.send(next)
                        }
                    }
                }
            }
            if args.contains(where: { ["--run", "--overlay", "--demo", "--hear", "--settings", "--voice-set"].contains($0) }) {   // scripted: overlay only, no main window
                DispatchQueue.main.async { NSApp.windows.filter { $0.identifier?.rawValue.hasPrefix("home") == true }.forEach { $0.orderOut(nil) } }
            }
            // A plain launch always shows the window, even if it was closed when Daedalus last quit.
            if !args.contains(where: { ["--run", "--overlay", "--demo", "--hear", "--settings", "--voice-set"].contains($0) }) { AppModel.shared.showHome() }
        }
        if let start {   // startup benchmark hook: time from exec to a ready UI
            DispatchQueue.main.async {
                let ms = (Date().timeIntervalSince1970 - start) * 1000
                try? String(format: "%.0f", ms).write(toFile: NSTemporaryDirectory() + "altitude-startup-ms", atomically: true, encoding: .utf8)
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Dock click: bring back the main window like any app. (`flag` is useless here: the overlay windows always count.)
        MainActor.assumeIsolated { AppModel.shared.showHome() }
        return false
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let m = NSMenu()
        m.addItem(withTitle: "Open Daedalus", action: #selector(openOverlay), keyEquivalent: "").target = self
        m.addItem(withTitle: "Send Feedback", action: #selector(feedback), keyEquivalent: "").target = self
        return m
    }

    private var hidOthers = false

    /// System Settings quits apps after a Screen Recording change; Daedalus comes straight back instead of staying closed.
    /// Quits from you (menu, Dock, ⌘Q) or a logout are left alone.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let settingsApps = ["com.apple.systempreferences", "com.apple.Settings"] + [ProcessInfo.processInfo.environment["ALTITUDE_RELAUNCH_SENDER"]].compactMap { $0 }
        if let e = NSAppleEventManager.shared().currentAppleEvent {
            let pid = e.attributeDescriptor(forKeyword: keySenderPIDAttr)?.int32Value ?? 0
            MainActor.assumeIsolated { AppModel.shared.log("terminate: \(String(e.eventID, radix: 16)) from \(pid) \(Self.processID(pid))") }
        }
        if let e = NSAppleEventManager.shared().currentAppleEvent, e.eventID == kAEQuitApplication,
           let pid = e.attributeDescriptor(forKeyword: keySenderPIDAttr)?.int32Value, pid != getpid(),
           settingsApps.contains(Self.processID(pid)) {
            let id = Self.processID(pid)
            MainActor.assumeIsolated { AppModel.shared.log("relaunch: quit by \(id)") }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", "sleep 1.5; /usr/bin/open \"$0\"", Bundle.main.bundlePath]
            try? p.run()
        }
        return .terminateNow
    }

    @MainActor static func testVoiceSet(_ folder: URL, _ wav: String) {
        VoiceSetWindow.shared.open(VoiceSet(folder: folder), microphone: false)
        guard let m = VoiceSetWindow.shared.model, let f = try? AVAudioFile(forReading: URL(fileURLWithPath: wav)),
              let b = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length)), (try? f.read(into: b)) != nil else { exit(1) }
        let times = max(1, Int(48000 / f.processingFormat.sampleRate))   // the recorder expects 48 kHz until a microphone says otherwise
        let x = UnsafeBufferPointer(start: b.floatChannelData![0], count: Int(b.frameLength)).flatMap { [Float](repeating: $0, count: times) }
        Task { @MainActor in
            func wait(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }
            @MainActor func take() async { m.toggle(); await wait(0.1); m.recorder.add(x); await wait(0.2); if m.recording { m.toggle() }; await wait(0.6) }
            await wait(1.5); m.toggle()                    // "Ready"
            await take(); await wait(0.5); await take()    // the silent one, then the first sentence
            m.back(); await take()                         // redo it
            m.toggle(); await wait(2)                      // left recording, for a picture
            exit(m.index == 2 && VoiceSet(folder: folder).next == 2 ? 0 : 1)
        }
    }

    /// Bundle id of a process, or its executable name for plain tools.
    static func processID(_ pid: pid_t) -> String {
        if let id = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier { return id }
        var buf = [CChar](repeating: 0, count: 256)
        return proc_name(pid, &buf, UInt32(buf.count)) > 0 ? String(cString: buf) : ""
    }

    func applicationWillTerminate(_ notification: Notification) {
        if hidOthers { NSApp.unhideAllApplications(nil) }
        MainActor.assumeIsolated { AppModel.shared.releaseVoice() }   // ggml's Metal teardown aborts if a Whisper context outlives exit()
        CLIModel.Pool.shared.drain()
    }

    @objc func openOverlay() { MainActor.assumeIsolated { OverlayController.shared.show(listen: true) } }
    @objc func feedback() { Self.sendFeedback() }
    static func sendFeedback() { NSWorkspace.shared.open(URL(string: "https://github.com/carbongotfound/altitude/issues/new")!) }
}

/// Global shortcut through Carbon's RegisterEventHotKey: needs no Accessibility permission.
final class HotKey {
    private var ref: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private let action: () -> Void
    private let number: UInt32
    private static var nextNumber: UInt32 = 1

    init?(keyCode: UInt32, modifiers: UInt32, action: @escaping () -> Void) {
        self.action = action
        number = Self.nextNumber; Self.nextNumber += 1
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let me = Unmanaged.passUnretained(self).toOpaque()
        // Every shortcut's handler sees every press: each acts only on its own.
        InstallEventHandler(GetApplicationEventTarget(), { _, event, ctx in
            guard let ctx, let event else { return OSStatus(eventNotHandledErr) }
            let me = Unmanaged<HotKey>.fromOpaque(ctx).takeUnretainedValue()
            var pressed = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &pressed)
            guard pressed.id == me.number else { return OSStatus(eventNotHandledErr) }
            me.action()
            return noErr
        }, 1, &spec, me, &handler)
        let id = EventHotKeyID(signature: OSType(0x414C5444), id: number)  // 'ALTD'
        guard RegisterEventHotKey(keyCode, modifiers, id, GetApplicationEventTarget(), 0, &ref) == noErr else { return nil }
    }
    deinit {
        if let ref { UnregisterEventHotKey(ref) }
        if let handler { RemoveEventHandler(handler) }
    }

    static func describe(_ h: Hotkey) -> String {
        var s = ""
        if h.modifiers & UInt32(controlKey) != 0 { s += "⌃" }
        if h.modifiers & UInt32(optionKey) != 0 { s += "⌥" }
        if h.modifiers & UInt32(shiftKey) != 0 { s += "⇧" }
        if h.modifiers & UInt32(cmdKey) != 0 { s += "⌘" }
        let names: [UInt32: String] = [49: "Space", 36: "Return", 48: "Tab", 53: "Esc", 122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6"]
        if let n = names[h.keyCode] { return s + n }
        // Letters/digits: ask the current keyboard layout what this key types.
        let src = TISCopyCurrentKeyboardLayoutInputSource().takeRetainedValue()
        guard let data = TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData) else { return s + "Key \(h.keyCode)" }
        let layout = unsafeBitCast(data, to: CFData.self)
        var dead: UInt32 = 0; var len = 0; var chars = [UniChar](repeating: 0, count: 4)
        UCKeyTranslate(CFDataGetBytePtr(layout).withMemoryRebound(to: UCKeyboardLayout.self, capacity: 1) { $0 }, UInt16(h.keyCode),
                       UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, 4, &len, &chars)
        return s + String(utf16CodeUnits: chars, count: len).uppercased()
    }

    /// NSEvent modifier flags → Carbon modifier mask.
    static func carbonModifiers(_ f: NSEvent.ModifierFlags) -> UInt32 {
        var m: UInt32 = 0
        if f.contains(.control) { m |= UInt32(controlKey) }
        if f.contains(.option) { m |= UInt32(optionKey) }
        if f.contains(.shift) { m |= UInt32(shiftKey) }
        if f.contains(.command) { m |= UInt32(cmdKey) }
        return m
    }
}
