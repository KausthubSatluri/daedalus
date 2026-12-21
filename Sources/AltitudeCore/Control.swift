import AppKit
import ApplicationServices
import ScreenCaptureKit

/// Lets another program on this Mac, run by the same user, work through Daedalus: read windows, press things, watch for events,
/// or hand it a whole task. One JSON object per line over a socket only the user can open; `scripts/dae` is the command for it.
/// Off unless "Let coding agents use Daedalus" is on in Settings: whoever can open the socket has Daedalus's permissions.
public final class ControlServer: @unchecked Sendable {
    public static let shared = ControlServer()
    public static var path: String { Paths.support.appendingPathComponent("control.sock").path }

    // The app fills these in.
    public var startTask: (@Sendable (String) -> Void)?
    public var stopTask: (@Sendable () -> Void)?
    public var answer: (@Sendable (Bool) -> Void)?
    public var isWorking: (@Sendable () async -> Bool)?
    public var log: (@Sendable (String) -> Void)?
    public var settings: (@Sendable () async -> Settings)?

    struct Reply: @unchecked Sendable {
        var o: [String: Any]
        static func ok(_ text: String, _ more: [String: Any] = [:]) -> Reply { Reply(o: more.merging(["ok": true, "text": text]) { a, _ in a }) }
        static func no(_ why: String, _ more: [String: Any] = [:]) -> Reply { Reply(o: more.merging(["ok": false, "error": why]) { a, _ in a }) }
        var isOK: Bool { o["ok"] as? Bool == true }
    }
    struct Request: @unchecked Sendable {
        let o: [String: Any]
        func s(_ k: String) -> String? { (o[k] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (o[k] as? NSNumber).map { "\($0)" } }
        func n(_ k: String) -> Double? { (o[k] as? NSNumber)?.doubleValue ?? (o[k] as? String).flatMap(Double.init) }
        func b(_ k: String) -> Bool { (o[k] as? NSNumber)?.boolValue ?? false }
        var app: String? { s("app") }
    }

    private var listening: Int32 = -1
    private let lock = NSLock()

    public var isOn: Bool { lock.withLock { listening >= 0 } }

    public func start() {
        guard !isOn else { return }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { log?("control: no socket"); return }
        var a = sockaddr_un(); a.sun_family = sa_family_t(AF_UNIX)
        let p = Self.path
        guard p.utf8.count < MemoryLayout.size(ofValue: a.sun_path) else { log?("control: path too long"); Darwin.close(fd); return }
        withUnsafeMutableBytes(of: &a.sun_path) { $0.copyBytes(from: Array(p.utf8) + [0]) }
        unlink(p)
        let old = umask(0o177)
        let bound = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        umask(old)
        guard bound == 0, listen(fd, 16) == 0 else { log?("control: can't listen (\(errno))"); Darwin.close(fd); return }
        lock.withLock { listening = fd }
        log?("control: on")
        Thread.detachNewThread { [weak self] in
            while true {
                let c = accept(fd, nil, nil)
                if c < 0 { if errno == EINTR || errno == ECONNABORTED { continue }; break }
                var uid: uid_t = 0, gid: gid_t = 0
                guard getpeereid(c, &uid, &gid) == 0, uid == getuid() else { Darwin.close(c); continue }
                var one: Int32 = 1
                setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                Thread.detachNewThread { self?.serve(c) }
            }
        }
    }

    public func stop() {
        let fd = lock.withLock { defer { listening = -1 }; return listening }
        if fd >= 0 { shutdown(fd, SHUT_RDWR); Darwin.close(fd); log?("control: off") }
    }

    private func serve(_ c: Int32) {
        var buffer = Data(), chunk = [UInt8](repeating: 0, count: 65536)
        while buffer.count < 4_000_000 {
            if let nl = buffer.firstIndex(of: 10) {
                let line = Data(buffer[buffer.startIndex..<nl]); buffer = Data(buffer[buffer.index(after: nl)...])
                let o = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
                let wait = DispatchSemaphore(value: 0)
                let work = Task.detached { [self] in
                    if let o { await respond(Request(o: o)) { Self.send($0, to: c) } } else { _ = Self.send(.no("that isn't a JSON object"), to: c) }
                    wait.signal()
                }
                // The caller going away (a killed command) ends its work: a watch would otherwise run for ever.
                while wait.wait(timeout: .now() + 0.2) == .timedOut {
                    var p = pollfd(fd: c, events: Int16(POLLHUP), revents: 0)
                    if poll(&p, 1, 0) > 0, p.revents & Int16(POLLHUP | POLLERR | POLLNVAL) != 0 { work.cancel(); wait.wait(); break }
                }
                continue
            }
            let n = read(c, &chunk, chunk.count)
            if n <= 0 { break }
            buffer.append(contentsOf: chunk[0..<n])
        }
        Darwin.close(c)
    }

    @discardableResult private static func send(_ r: Reply, to c: Int32) -> Bool {
        guard var d = try? JSONSerialization.data(withJSONObject: r.o) else { return false }
        d.append(10)
        return d.withUnsafeBytes { p in
            var at = 0
            while at < p.count { let n = write(c, p.baseAddress! + at, p.count - at); if n <= 0 { return false }; at += n }
            return true
        }
    }

    // MARK: Requests

    private func respond(_ r: Request, send: @escaping @Sendable (Reply) -> Bool) async {
        let t = Date(), what = r.s("do") ?? ""
        if what == "watch" { await watch(r, send: send); return }
        var reply: Reply
        if what == "batch" {
            // Several at once, one after the other; the first that fails ends it.
            var all: [[String: Any]] = []
            for (i, one) in ((r.o["steps"] as? [[String: Any]]) ?? []).enumerated() {
                let a = await handle(Request(o: one)); all.append(a.o)
                if !a.isOK || Task.isCancelled { reply = .no("step \(i + 1) (\(one["do"] ?? "?")): \(a.o["error"] ?? "stopped")", ["steps": all]); _ = send(reply); return }
            }
            reply = all.isEmpty ? .no("batch needs steps") : .ok("", ["steps": all])
        } else { reply = await handle(r) }
        reply.o["ms"] = Int(Date().timeIntervalSince(t) * 1000)
        // Never what was typed or read: only what kind of thing was done, where.
        log?("control: \(what) \(r.app ?? "") \(reply.isOK ? "ok" : "failed: \(reply.o["error"] ?? "")") in \(reply.o["ms"] ?? 0) ms")
        _ = send(reply)
    }

    private func find(_ r: Request) async -> (pid: pid_t, name: String)? {
        guard let want = r.app else { return InputDriver.appInFront().map { ($0.processIdentifier, $0.localizedName ?? "?") } }
        if let p = Int32(want), let a = NSRunningApplication(processIdentifier: p) { return (p, a.localizedName ?? "?") }
        if let a = Self.running(want) { return (a.processIdentifier, a.localizedName ?? "?") }
        return nil
    }
    /// The running app with this name; ones without a Dock icon only by their exact name.
    static func running(_ name: String) -> NSRunningApplication? {
        let q = name.lowercased(), apps = NSWorkspace.shared.runningApplications, normal = apps.filter { $0.activationPolicy == .regular }
        // "Beeper Desktop" is the file; the app calls itself "Beeper".
        func file(_ a: NSRunningApplication) -> String? { a.bundleURL?.deletingPathExtension().lastPathComponent.lowercased() }
        return normal.first { $0.localizedName?.lowercased() == q || $0.bundleIdentifier?.lowercased() == q } ?? normal.first { file($0) == q || $0.executableURL?.lastPathComponent.lowercased() == q }
            ?? QuickCommand.runningApp(q, exact: false)
            ?? apps.first { $0.localizedName?.lowercased() == q || $0.bundleIdentifier?.lowercased() == q }
    }
    private static func notRunning(_ r: Request) -> Reply {
        .no("\(r.app ?? "no app") isn't running. Running: " + NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.compactMap(\.localizedName).joined(separator: ", "))
    }

    private func look(_ r: Request, _ pid: pid_t, all: Bool? = nil, max: Int? = nil) -> AXTree.Look {
        AXTree.shared.look(pid: pid, window: r.s("window"), all: all ?? r.b("all"), max: max ?? Int(r.n("max") ?? 400), budget: r.n("budget") ?? 2, textLimit: Int(r.n("chars") ?? 160))
    }

    private func handle(_ r: Request) async -> Reply {
        // --back: the app you were in comes forward again, before the reply.
        guard r.b("back"), let was = NSWorkspace.shared.frontmostApplication else { return await handled(r) }
        let reply = await handled(r)
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != was.processIdentifier, !was.isTerminated { _ = await Self.bringForward(was.processIdentifier) }
        return reply
    }

    private func handled(_ r: Request) async -> Reply {
        switch r.s("do") ?? "" {
        case "state": return await state()
        case "look": return await looked(r)
        case "read": return await readText(r)
        case "press": return await press(r)
        case "set": return await set(r)
        case "act": return await act(r)
        case "menu": return await menu(r)
        case "wait": return await waitFor(r)
        case "shot": return await shot(r)
        case "task": return await task(r)
        case "stop": stopTask?(); return .ok("stopped")
        case "answer": answer?(r.b("yes")); return .ok("answered")
        case "system":
            guard let c = (r.s("text")).flatMap(SystemCommand.parse) else { return .no("no such instant command: \(r.s("text") ?? "")") }
            guard let d = await SystemControls.shared.run(c) else { return .no("that isn't available this way") }
            return .ok(d)
        default: return .no("unknown request \"\(r.s("do") ?? "")\"")
        }
    }

    private func state() async -> Reply {
        let working = await isWorking?() ?? false
        let front = InputDriver.appInFront()
        var t = "front: \(front?.localizedName ?? "?")"
        for d in Screen.displays() { t += "\nscreen \(d.number) \(d.name) \(Int(d.bounds.width))x\(Int(d.bounds.height)) at \(Int(d.bounds.minX)),\(Int(d.bounds.minY)): " + (d.windows.isEmpty ? "no windows" : d.windows.joined(separator: "; ")) }
        t += "\nnot in view: " + Screen.appsOutOfView().joined(separator: ", ")
        t += String(format: "\nlast input %.0f s ago", CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: CGEventType(rawValue: ~0)!))
        if Self.locked { t += "\nthe screen is LOCKED: only reading may work" }
        if working { t += "\nDaedalus is working on a task" }
        return .ok(t)
    }
    static var locked: Bool { (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false }

    private static func heading(_ l: AXTree.Look) -> String {
        "\(l.app) — \(l.window.isEmpty ? "(untitled)" : l.window)" + (l.windows.count > 1 ? " [\(l.windows.count) windows: \(l.windows.map { $0.isEmpty ? "(untitled)" : String($0.prefix(50)) }.joined(separator: " | "))]" : "")
    }

    private func looked(_ r: Request) async -> Reply {
        guard let (pid, _) = await find(r) else { return Self.notRunning(r) }
        if r.b("raw") { return .ok(AXTree.windows(pid).map { AXTree.raw($0) }.joined(separator: "\n\n")) }
        let l = look(r, pid, max: r.s("find") == nil ? nil : 4000)
        if l.items.isEmpty, let c = l.cut { return .no("\(l.app): \(c)", ["windows": l.windows]) }
        var items = l.items
        if let f = r.s("find")?.lowercased() { items = items.filter { $0.label.lowercased().contains(f) || $0.value.lowercased().contains(f) } }
        if r.b("controls") { items = items.filter { !["text", "heading", "image"].contains($0.role) } }
        let where_ = r.b("where")
        var t = Self.heading(l) + "\n" + items.map { $0.line + (where_ && !$0.frame.isNull ? " @\(Int($0.frame.midX)),\(Int($0.frame.midY))" : "") }.joined(separator: "\n")
        if let c = l.cut { t += "\n(not complete: \(c))" }
        return .ok(t, ["count": items.count, "app": l.app, "window": l.window])
    }

    /// Only the words, for finding something out: everything in the window, scrolled out of view or not.
    private func readText(_ r: Request) async -> Reply {
        guard let (pid, _) = await find(r) else { return Self.notRunning(r) }
        let l = AXTree.shared.look(pid: pid, window: r.s("window"), all: !r.b("visible"), max: 6000, budget: r.n("budget") ?? 4, textLimit: 100_000, main: r.b("main"))
        if l.items.isEmpty, let c = l.cut { return .no("\(l.app): \(c)") }
        var lines: [String] = [], last: AXTree.Item?
        for i in l.items {
            let words = i.value.isEmpty ? i.label : i.label.isEmpty || i.value.hasPrefix(i.label) ? i.value : "\(i.label): \(i.value)"
            if words.isEmpty || lines.last == words { continue }
            // A paragraph comes in pieces, split at every link: put them back on one line.
            if let p = last, ["text", "link"].contains(p.role), ["text", "link"].contains(i.role), !p.frame.isNull, !i.frame.isNull, i.frame.minY < p.frame.maxY - 3, i.frame.maxY > p.frame.maxY - 8, !lines.isEmpty {
                lines[lines.count - 1] += (words.first.map { ",.;:)!?'’]".contains($0) } == true || lines.last!.hasSuffix("(") || lines.last!.hasSuffix("[") ? "" : " ") + words
            } else { lines.append(words) }
            last = i
        }
        let text = lines.joined(separator: "\n"), limit = Int(r.n("limit") ?? 20000)
        return .ok(Self.heading(l) + "\n" + text.prefix(limit) + (text.count > limit ? "\n(cut at \(limit) of \(text.count) characters)" : "") + (l.cut.map { "\n(not complete: \($0))" } ?? ""))
    }

    // MARK: Doing things

    /// One thing at a time with the mouse and keyboard.
    private actor Turn {
        private var busy = false, waiting: [CheckedContinuation<Void, Never>] = []
        func take() async { if !busy { busy = true; return }; await withCheckedContinuation { waiting.append($0) } }
        func give() { if waiting.isEmpty { busy = false } else { waiting.removeFirst().resume() } }
    }
    private let turn = Turn()
    private var hand: Agent?

    /// Runs one of the agent's own actions (click, key, type, drag, open...), with coordinates in screen points. Returns what went wrong.
    private func perform(_ a: [String: Any], in pid: pid_t? = nil) async -> String? {
        if await isWorking?() == true { return "Daedalus is working on a task with the mouse and keyboard: stop it or wait" }
        if Self.locked { return "the screen is locked" }
        await turn.take()
        let why = await performNow(a, in: pid)
        await turn.give()
        return why
    }
    private func performNow(_ a: [String: Any], in pid: pid_t?) async -> String? {
        var s = await settings?() ?? Settings(); s.dryRun = false; s.actionSpeed = .fast
        let agent = hand ?? Agent(settings: s); hand = agent
        agent.settings = s; agent.input.speed = .fast
        if let pid { agent.input.clickPid = pid }
        let d = CGMainDisplayID(), all = Screen.displays().reduce(CGRect.null) { $0.union($1.bounds) }
        let frame = Frame(jpeg: Data(), pixelSize: all.size, screenSize: all.size, hash: 0, capturedAt: Date(), origin: .zero, displayID: d)
        for one in Agent.expand(a) {
            if one["confirm"] != nil || one["handoff"] != nil || one["press"] != nil || one["next"] != nil || one["expect"] != nil { return "not an action for here" }
            if let p = Agent.actionNames.first(where: { one[$0] != nil }) == nil ? "unknown action" : nil { return p }
            if one["type"] != nil {
                agent.input.keyTarget = await agent.input.agentKeyTarget()
                if agent.input.focusIsSecure() { return "that's a password field: the person types those" }
            }
            if let why = Self.hitsPrompt(one) { return "not done: \(why)" }
            let work = Task { try await agent.perform(one, frame: frame) }
            // It waits while the user moves the mouse or types: not for ever.
            let limit = Task { try await Task.sleep(nanoseconds: 20_000_000_000); work.cancel() }
            defer { limit.cancel() }
            do { if let e = try await work.value { return e } } catch { return "it didn't get a turn within 20 s (someone is using the Mac)" }
        }
        return nil
    }

    /// Apps where return sends what was typed.
    static let chats: Set<String> = ["com.apple.MobileSMS", "com.automattic.beeper.desktop", "com.tinyspeck.slackmacgap", "com.hnc.Discord", "net.whatsapp.WhatsApp", "ru.keepcoder.Telegram",
                                     "org.whispersystems.signal-desktop", "com.microsoft.teams2", "us.zoom.xos"]
    /// Why this needs the caller to say it's sure, or nil.
    public static func needsSure(_ a: [String: Any], label: String?, role: String?, bundle: String?) -> String? {
        if PlanAhead.commits(a, label: label, role: role) { return "\"\(label ?? a["key"] as? String ?? "this")\" may send, buy or delete something" }
        if let k = (a["key"] as? String)?.lowercased().replacingOccurrences(of: " ", with: "") {
            if ["return", "enter"].contains(k), let bundle, chats.contains(bundle) { return "return sends the message in this app" }
            if ["cmd+delete", "cmd+backspace", "cmd+shift+delete", "cmd+shift+backspace", "cmd+option+delete", "cmd+option+backspace"].contains(k) { return "\(k) deletes things" }
        }
        return nil
    }
    /// macOS's own permission and password prompts.
    static let prompts: Set<String> = ["com.apple.UserNotificationCenter", "com.apple.SecurityAgent", "com.apple.accessibility.universalAccessAuthWarn", "com.apple.LocalAuthentication.UIAgent",
                                       "com.apple.coreservices.uiagent", "com.apple.AuthenticationServices.Helper"]
    /// What only the person at the Mac may decide, whatever the caller says: an agent could otherwise give itself permissions.
    public static func onlyThePerson(label: String?, role: String?, bundle: String?, window: String) -> String? {
        guard let bundle else { return nil }
        if prompts.contains(bundle) { return "this is a permission or password prompt: only the person at the Mac answers those" }
        let l = PlanAhead.norm(label ?? "")
        if bundle == "com.anthropic.claudefordesktop" || bundle == "dev.altitude.Altitude", ["allow", "approve", "yes, allow", "always allow", "bypass", "accept"].contains(where: l.hasPrefix) { return "approving an agent's request is up to the person" }
        if ["com.apple.systempreferences", "com.apple.Settings"].contains(bundle), ["switch", "checkbox", "button"].contains(role ?? ""),
           ["privacy & security", "accessibility", "screen & system audio recording", "screen recording", "full disk access", "automation", "input monitoring", "app management", "developer tools", "filevault", "firewall", "lock screen", "touch id & password"].contains(PlanAhead.norm(window)),
           role != "button" || ["allow", "open anyway", "turn off", "turn on", "add", "remove", "change"].contains(where: l.hasPrefix) { return "security settings are up to the person" }
        return nil
    }
    private static func bundle(_ pid: pid_t) -> String? { NSRunningApplication(processIdentifier: pid)?.bundleIdentifier }
    /// Whether a click at one of these points, or the keyboard, would reach one of macOS's prompts.
    static func promptInTheWay(at points: [CGPoint], keys: Bool) -> Bool {
        guard prompts.contains(where: { !NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty }) else { return false }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.3)
        func isPrompt(_ e: AXUIElement) -> Bool { var p: pid_t = 0; AXUIElementGetPid(e, &p); return bundle(p).map(prompts.contains) ?? false }
        if keys, let f = UIElements.attr(system, kAXFocusedApplicationAttribute), isPrompt(f as! AXUIElement) { return true }
        return points.contains { var hit: AXUIElement?; return AXUIElementCopyElementAtPosition(system, Float($0.x), Float($0.y), &hit) == .success && hit.map(isPrompt) == true }
    }
    /// Keys go to a prompt when it has the keyboard, and a click to whatever is on top there.
    private static func hitsPrompt(_ a: [String: Any]) -> String? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.3)
        func owner(_ e: AnyObject?) -> String? { guard let e, CFGetTypeID(e) == AXUIElementGetTypeID() else { return nil }; var p: pid_t = 0; AXUIElementGetPid(e as! AXUIElement, &p); return bundle(p) }
        if a["key"] != nil || a["type"] != nil || a["hold"] != nil { return onlyThePerson(label: nil, role: nil, bundle: owner(UIElements.attr(system, kAXFocusedApplicationAttribute)), window: "") }
        for k in ["click", "double", "right", "drag", "path"] {
            let n = Agent.nums(a[k]); guard n.count >= 2 else { continue }
            var hit: AXUIElement?
            guard AXUIElementCopyElementAtPosition(system, Float(n[0]), Float(n[1]), &hit) == .success, let hit else { continue }
            var root: AXUIElement? = UIElements.attr(hit, kAXWindowAttribute).map { $0 as! AXUIElement }
            defer { root = nil }
            let label = [kAXTitleAttribute, kAXDescriptionAttribute].compactMap { UIElements.attr(hit, $0) as? String }.first { !$0.isEmpty } ?? UIElements.childText(hit)
            let role = UIElements.attr(hit, kAXSubroleAttribute) as? String == "AXSwitch" ? "switch" : UIElements.roles[UIElements.attr(hit, kAXRoleAttribute) as? String ?? ""]
            if let why = onlyThePerson(label: label, role: role, bundle: owner(hit), window: root.map(AXTree.title) ?? "") { return why }
        }
        return nil
    }
    private static func unsure(_ why: String) -> Reply { .no("not done: \(why). Check first, then ask again with sure", ["needs_sure": true]) }

    /// What changed after something was done: looks until it has stopped changing.
    private func after(_ before: AXTree.Look, _ r: Request, _ pid: pid_t, longest: Double? = nil) async -> String {
        let limit = longest ?? r.n("settle") ?? 1.5, start = Date()
        var last = before.items.map(\.line), changedAt: Double?, now = before
        while Date().timeIntervalSince(start) < limit, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 90_000_000)
            now = look(r, pid)
            let lines = now.items.map(\.line), t = Date().timeIntervalSince(start)
            if lines != last || now.window != before.window && changedAt == nil { changedAt = t; last = lines }
            else if let c = changedAt, t - c > 0.2 { break }
            else if changedAt == nil, t > (r.s("do") == "menu" ? 1.2 : 0.7) { break }
        }
        var out: [String] = []
        if now.window != before.window { out.append("window is now: \(now.window.isEmpty ? "(untitled)" : now.window)") }
        if now.windows.count != before.windows.count { out.append("windows: \(now.windows.map { $0.isEmpty ? "(untitled)" : $0 }.joined(separator: " | "))") }
        if let f = InputDriver.appInFront()?.localizedName, f != before.front { out.append("in front: \(f)") }
        if now.items.isEmpty, !before.items.isEmpty { return (out + ["its window is gone"]).joined(separator: "\n") }
        out += AXTree.difference(before.items, now.items, limit: Int(r.n("changes") ?? 40))
        if now.items.isEmpty, let c = now.cut { out.append(c) }
        return out.isEmpty ? "nothing visible changed" : out.joined(separator: "\n")
    }

    /// The element meant: by number, or by name in the window as it is now.
    private func target(_ r: Request) async -> (AXTree.Item?, pid_t, AXTree.Look, Reply?) {
        if let n = r.n("id").map(Int.init) {
            guard let i = AXTree.shared.remembered(n) else { return (nil, 0, .init(), .no("no element e\(n) (Daedalus may have restarted): look first")) }
            var pid: pid_t = 0; AXUIElementGetPid(i.element, &pid)
            if let c = AXTree.shared.changed(i) { return (nil, pid, .init(), .no(c)) }
            return (i, pid, look(r, pid), nil)
        }
        guard let name = r.s("name") else { return (nil, 0, .init(), .no("say which element: id or name")) }
        guard let (pid, app) = await find(r) else { return (nil, 0, .init(), Self.notRunning(r)) }
        var l = look(r, pid, max: 4000)
        func named(_ l: AXTree.Look) -> [AXTree.Item] {
            let role = r.s("role"), hits = AXTree.pick(name, in: role.map { role in l.items.filter { $0.role == role } } ?? l.items)
            guard hits.allSatisfy({ $0.role == "text" }) else { return hits }
            let beside = AXTree.captioned(name, in: l.items).filter { role == nil || $0.role == role }
            return beside.isEmpty ? hits : beside
        }
        var hits = named(l)
        // Scrolled out of view is fine: pressing needs no mouse.
        if hits.isEmpty, !r.b("all") { let more = look(r, pid, all: true, max: 6000); hits = named(more); if hits.isEmpty { l.cut = more.cut } }
        // A field and its caption have the same name: only the field can be filled.
        if r.s("do") == "set" { let can = hits.filter { AXTree.fields.contains($0.role) || ["slider", "stepper", "popup", "password field"].contains($0.role) }; if !can.isEmpty { hits = can } }
        if hits.isEmpty { return (nil, pid, l, .no("nothing called \"\(name)\" in \(app) — \(l.window)" + (l.cut.map { " (\($0))" } ?? ""))) }
        if hits.count > 1 { return (nil, pid, l, .no("\(hits.count) things match \"\(name)\":\n" + hits.prefix(12).map(\.line).joined(separator: "\n"))) }
        return (hits[0], pid, l, nil)
    }

    private func press(_ r: Request) async -> Reply {
        let (found, pid, before, no) = await target(r)
        guard let i = found else { return no! }
        if let why = Self.onlyThePerson(label: i.label, role: i.role, bundle: Self.bundle(pid), window: before.window) { return .no("not done: \(why)") }
        if i.disabled { return .no("\(i.line): it's greyed out") }
        if !r.b("sure"), let why = Self.needsSure(["press": 1], label: i.label, role: i.role, bundle: nil) { return Self.unsure(why) }
        var how = "clicked"
        let wantsMouse = r.b("mouse") || r.b("double") || r.b("right")
        let p: AXTree.Pressed = wantsMouse ? (UIElements.frame(i.element).map { .click(CGPoint(x: $0.midX, y: $0.midY)) } ?? .no("it isn't on screen")) : AXTree.shared.press(i, action: r.s("action"))
        switch p {
        case .ok(let h): how = h
        case .no(let why): return .no("\(i.line): \(why)")
        case .click(let at):
            _ = await Self.bringForward(pid)
            if let w = UIElements.attr(i.element, kAXWindowAttribute) { AXUIElementPerformAction(w as! AXUIElement, kAXRaiseAction as CFString); try? await Task.sleep(nanoseconds: 150_000_000) }   // from behind the app's other windows
            let now = UIElements.frame(i.element).map { CGPoint(x: $0.midX, y: $0.midY) } ?? at
            if !UIElements.isReachable(UIElement(role: i.role, label: i.label, frame: UIElements.frame(i.element) ?? i.frame)) { return .no("\(i.line): something covers it, so nothing was clicked") }
            if let e = await perform([r.b("double") ? "double" : r.b("right") ? "right" : "click": [now.x, now.y]]) { return .no(e) }
        }
        return .ok("\(how) \(i.line)\n" + (r.b("quiet") ? "" : await after(before, r, pid)))
    }

    /// Picks from a dropdown. Returns why not, or nil. Some (Zen's) only open while their app is in front.
    private func choose(_ text: String, from popup: AXTree.Item, _ r: Request, _ pid: pid_t) async -> String? {
        func options() -> [AXTree.Item] { look(r, pid, max: 4000).items.filter { $0.role == "menu item" } }
        var there = options()
        for forward in [false, true] where there.isEmpty {
            if forward, !(await Self.bringForward(pid)) { return "its choices only open while the app is in front, and it won't come forward" }
            if case .no(let why) = AXTree.shared.press(popup) { return why }
            for _ in 0..<8 where there.isEmpty { try? await Task.sleep(nanoseconds: 80_000_000); there = options() }
        }
        if there.isEmpty { return "its choices didn't open" }
        let hits = AXTree.pick(text, in: there)
        guard hits.count == 1 else {
            _ = AXTree.shared.press(popup)   // closes it again
            return (hits.isEmpty ? "it has no \"\(text)\"" : "\(hits.count) choices match \"\(text)\"") + ". Choices: " + there.prefix(40).map(\.label).joined(separator: ", ")
        }
        if case .no(let why) = AXTree.shared.press(hits[0]) { return why }
        for _ in 0..<15 where !options().isEmpty { try? await Task.sleep(nanoseconds: 60_000_000) }
        return nil
    }

    private func set(_ r: Request) async -> Reply {
        guard let text = r.o["text"] as? String else { return .no("set needs text") }
        let (found, pid, before, no) = await target(r)
        guard let i = found else { return no! }
        if let why = Self.onlyThePerson(label: i.label, role: i.role, bundle: Self.bundle(pid), window: before.window) { return .no("not done: \(why)") }
        if text.contains("/"), PlanAhead.norm(i.label).hasPrefix("save as") || AXTree.captioned("Save As", in: before.items).contains(where: { $0.id == i.id }) {
            return .no("only a file name goes here (a / would become part of it). For the folder: dae key cmd+shift+g, then type its path and press return")
        }
        if !r.b("sure"), i.role == "popup", let why = Self.needsSure(["press": 1], label: text, role: "button", bundle: nil) { return Self.unsure(why) }
        let was = NSWorkspace.shared.frontmostApplication, why = i.role == "popup" ? await choose(text, from: i, r, pid) : AXTree.shared.set(i, text)
        // Focusing a field on a page can bring its browser forward, a moment later: go back to where the user was.
        if let was, was.processIdentifier != pid {
            for _ in 0..<6 where NSWorkspace.shared.frontmostApplication?.processIdentifier != pid { try? await Task.sleep(nanoseconds: 50_000_000) }
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid { _ = await Self.bringForward(was.processIdentifier) }
        }
        if let why { return .no("\(i.line): \(why)") }
        return .ok("set \(i.line)\n" + (r.b("quiet") ? "" : await after(before, r, pid)))
    }

    /// The agent's own actions. With `app`, that app is brought to the front first, so keys can't land in another one.
    private func act(_ r: Request) async -> Reply {
        guard var a = r.o["action"] as? [String: Any], !a.isEmpty else { return .no("act needs an action") }
        // "Visual Studio Code" runs as "Code": the same names work for quitting as for looking.
        if let q = a["quit"] as? String, let app = Self.running(q)?.localizedName { a["quit"] = app }
        let paste = a["paste"] as? String
        if paste != nil { a = ["key": "cmd+v"] }
        var pid: pid_t?
        if r.app != nil {
            guard let (p, name) = await find(r) else { return Self.notRunning(r) }
            pid = p
            if !(await Self.bringForward(p)) { return .no("\(name) didn't come to the front (\(NSWorkspace.shared.frontmostApplication?.localizedName ?? "nothing") is), so nothing was done") }
        }
        let front = pid.flatMap { NSRunningApplication(processIdentifier: $0) } ?? InputDriver.appInFront()
        if !r.b("sure"), let why = Self.needsSure(a, label: nil, role: nil, bundle: front?.bundleIdentifier) { return Self.unsure(why) }
        if let n = r.n("into").map(Int.init) {
            guard let i = AXTree.shared.remembered(n) else { return .no("no element \(n): look first") }
            if i.role == "password field" { return .no("that's a password field: the person types those") }
            AXUIElementSetAttributeValue(i.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            try? await Task.sleep(nanoseconds: 80_000_000)
            if (UIElements.attr(i.element, kAXFocusedAttribute) as? Bool) != true, let f = UIElements.frame(i.element), let e = await perform(["click": [f.midX, f.midY]]) { return .no(e) }
        }
        let watched = pid ?? front?.processIdentifier, before = watched.map { look(r, $0) }
        let mine = paste.map(Self.lend)
        let failed = await perform(a, in: pid)
        if let mine { try? await Task.sleep(nanoseconds: 500_000_000); mine() }   // the app reads it a moment after the keys
        if let e = failed { return .no(e) }
        guard let watched, let before, !r.b("quiet") else { return .ok("done") }
        return .ok("done\n" + (await after(before, r, watched)))
    }

    /// Puts text on the clipboard; what it returns puts back everything that was there, unless something else was copied meanwhile.
    private static func lend(_ text: String) -> @Sendable () -> Void {
        let board = NSPasteboard.general
        nonisolated(unsafe) let old = (board.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for t in item.types { if let d = item.data(forType: t) { copy.setData(d, forType: t) } }
            return copy
        }
        board.clearContents(); board.setString(text, forType: .string)
        let mine = board.changeCount
        return { let board = NSPasteboard.general; if board.changeCount == mine { board.clearContents(); if !old.isEmpty { board.writeObjects(old) } } }
    }

    private func menu(_ r: Request) async -> Reply {
        guard let path = r.o["path"] as? [String], let last = path.last else { return .no("menu needs names") }
        guard let (pid, _) = await find(r) else { return Self.notRunning(r) }
        if !r.b("sure"), PlanAhead.mustLookFirst(last) { return Self.unsure("\"\(last)\" may send or delete something") }
        let before = look(r, pid)
        if let e = PlanAhead.menu(path, app: pid) { return .no(e) }
        return .ok("picked \(path.joined(separator: " > "))\n" + (r.b("quiet") ? "" : await after(before, r, pid)))
    }

    /// Whether the app is in front now. macOS can refuse one app activating another; opening it again is allowed.
    private static func bringForward(_ pid: pid_t) async -> Bool {
        func front() -> Bool { NSWorkspace.shared.frontmostApplication?.processIdentifier == pid }
        guard !front(), let app = NSRunningApplication(processIdentifier: pid) else { return front() }
        app.activate()
        for _ in 0..<8 where !front() { try? await Task.sleep(nanoseconds: 40_000_000) }
        if !front(), let url = app.bundleURL {
            let cfg = NSWorkspace.OpenConfiguration(); cfg.activates = true; cfg.promptsUserIfNeeded = false
            _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: cfg)
            for _ in 0..<30 where !front() { try? await Task.sleep(nanoseconds: 50_000_000) }
        }
        if front() { try? await Task.sleep(nanoseconds: 120_000_000) }   // its window takes keys a moment later
        return front()
    }

    // MARK: Waiting and watching

    private func waitFor(_ r: Request) async -> Reply {
        let limit = r.n("timeout") ?? 30, start = Date()
        guard r.s("text") != nil || r.s("gone") != nil || r.s("title") != nil || r.b("change") else { return .no("wait needs text, gone, title or change") }
        var first: [String]?, wasThere = false
        while !Task.isCancelled {
            let there = await find(r)
            if there == nil, r.s("gone") != nil, r.app != nil { return .ok("\(r.app!) isn't running") }
            if let (pid, _) = there {
                let l = look(r, pid, max: 4000)
                func has(_ s: String) -> AXTree.Item? { let q = s.lowercased(); return l.items.first { $0.label.lowercased().contains(q) || $0.value.lowercased().contains(q) } }
                let took = String(format: "after %.1f s", Date().timeIntervalSince(start))
                if let s = r.s("text"), let i = has(s) { return .ok("\(took): \(i.line)") }
                if let s = r.s("gone"), !l.items.isEmpty, l.cut == nil { if has(s) != nil { wasThere = true } else { return .ok(wasThere ? "\(took): \"\(s)\" is gone" : "\"\(s)\" isn't there, and wasn't when this began", ["was_there": wasThere]) } }
                if let s = r.s("title")?.lowercased(), let t = l.windows.first(where: { $0.lowercased().contains(s) }) { return .ok("\(took): window \(t)") }
                if r.b("change") {
                    let lines = l.items.map(\.line)
                    if let first, first != lines { return .ok("\(took): it changed") }
                    if first == nil { first = lines }
                }
            }
            if Date().timeIntervalSince(start) >= limit { return .no("not within \(Int(limit)) s", ["timeout": true]) }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return .no("stopped")
    }

    /// Streams what happens on the Mac, a line each. `kinds`: app, window, notification, clipboard, file, task. `until`: ends at the first match.
    private func watch(_ r: Request, send: @Sendable (Reply) -> Bool) async {
        let limit = r.n("timeout") ?? 3600, start = Date()
        let kinds = Set((r.s("kinds") ?? "app,window,notification,clipboard,file,task").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
        let until = r.s("until")?.lowercased(), only = r.app?.lowercased()
        let folders = (r.s("folder").map { [($0 as NSString).expandingTildeInPath] }) ?? [NSHomeDirectory() + "/Downloads"]
        var was = Self.snapshot(kinds, folders), seq = lock.withLock { eventCount }
        _ = send(.ok("watching", ["event": "start"]))
        while !Task.isCancelled, Date().timeIntervalSince(start) < limit {
            try? await Task.sleep(nanoseconds: 400_000_000)
            let now = Self.snapshot(kinds, folders)
            var lines = Self.happened(from: was, to: now)
            was = now
            if kinds.contains("task") { let (new, n) = events(since: seq); seq = n; lines += new.map { ("task", $0) } }
            for (kind, text) in lines {
                if let only, kind != "task", kind != "file", kind != "clipboard", !text.lowercased().contains(only) { continue }
                if !send(.ok(text, ["event": kind, "at": Date().timeIntervalSince1970])) { return }
                if let until, "\(kind): \(text)".lowercased().contains(until) { _ = send(.ok("seen", ["event": "end"])); return }
            }
        }
        _ = send(until == nil ? .ok("time is up", ["event": "end"]) : .no("not seen within \(Int(limit)) s", ["event": "end", "timeout": true]))
    }

    public struct Snapshot: Sendable {
        public var front = "", apps: [String] = [], windows: [Int: String] = [:], clipboard = 0, notes: [String] = [], files: [String: Int] = [:]
        public init() {}
    }
    static func snapshot(_ kinds: Set<String>, _ folders: [String]) -> Snapshot {
        var s = Snapshot()
        if kinds.contains("app") {
            s.front = NSWorkspace.shared.frontmostApplication?.localizedName ?? ""
            s.apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.compactMap(\.localizedName)
        }
        if kinds.contains("window") {
            for w in (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? [] where (w[kCGWindowLayer as String] as? Int) == 0 {
                guard let n = w[kCGWindowNumber as String] as? Int, (w[kCGWindowOwnerPID as String] as? pid_t) != getpid() else { continue }
                s.windows[n] = "\(w[kCGWindowOwnerName as String] as? String ?? "?") — \(w[kCGWindowName as String] as? String ?? "")"
            }
        }
        if kinds.contains("clipboard") { s.clipboard = NSPasteboard.general.changeCount }
        if kinds.contains("notification"), let p = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.notificationcenterui").first?.processIdentifier {
            // Widgets are windows of the same process: only what macOS marks as a notification counts.
            for w in AXTree.windows(p).flatMap({ AXTree.parts(of: $0, where: { $0.hasPrefix("AXNotificationCenter") }, deadline: Date() + 0.3) }) {
                let (items, _) = AXTree.shared.walk(w, clip: nil, max: 60, deadline: Date() + 0.3, textLimit: 300, includeRoot: true)
                let text = items.filter { $0.role == "text" }.map(\.label).joined(separator: " | ")
                if !text.isEmpty { s.notes.append(text) }
            }
        }
        if kinds.contains("file") {
            for f in folders { for n in (try? FileManager.default.contentsOfDirectory(atPath: f)) ?? [] where !n.hasPrefix(".") {
                let a = try? FileManager.default.attributesOfItem(atPath: f + "/" + n)
                s.files[f + "/" + n] = (a?[.size] as? Int ?? 0) &+ Int((a?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)
            } }
        }
        return s
    }
    public static func happened(from a: Snapshot, to b: Snapshot) -> [(String, String)] {
        var out: [(String, String)] = []
        for n in b.apps where !a.apps.contains(n) { out.append(("app", "\(n) opened")) }
        for n in a.apps where !b.apps.contains(n) { out.append(("app", "\(n) quit")) }
        if a.front != b.front, !b.front.isEmpty { out.append(("app", "\(b.front) is in front")) }
        for (n, t) in b.windows.sorted(by: { $0.key < $1.key }) {
            if let old = a.windows[n] { if old != t { out.append(("window", "renamed: \(t)")) } } else { out.append(("window", "shown: \(t)")) }
        }
        for (n, t) in a.windows.sorted(by: { $0.key < $1.key }) where b.windows[n] == nil { out.append(("window", "gone: \(t)")) }
        if a.clipboard != b.clipboard { out.append(("clipboard", "changed")) }
        for t in b.notes where !a.notes.contains(t) { out.append(("notification", t)) }
        for (n, v) in b.files.sorted(by: { $0.key < $1.key }) { if let old = a.files[n] { if old != v { out.append(("file", "changed: \(n)")) } } else { out.append(("file", "new: \(n)")) } }
        for n in a.files.keys.sorted() where b.files[n] == nil { out.append(("file", "gone: \(n)")) }
        return out
    }

    // MARK: Pictures

    /// One window (also behind others), an area, or a screen, saved as a JPEG at one pixel per point.
    private func shot(_ r: Request) async -> Reply {
        let dir = Paths.cache.appendingPathComponent("control"); try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let n = lock.withLock { shots += 1; return shots % 40 }, file = r.s("to").map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) } ?? dir.appendingPathComponent("\(n).jpg")
        do {
            let jpeg: Data, at: CGRect
            if r.app != nil {
                guard let (pid, name) = await find(r) else { return Self.notRunning(r) }
                let all = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false).windows
                let mine = all.filter { $0.owningApplication?.processID == pid && $0.windowLayer == 0 && $0.frame.width > 80 && $0.frame.height > 80 }
                let want = r.s("window")?.lowercased(), focused = AXTree.windows(pid).first.flatMap(UIElements.frame)
                let w = want != nil ? mine.first { ($0.title ?? "").lowercased().contains(want!) }
                    : mine.first { f in focused.map { abs($0.minX - f.frame.minX) < 3 && abs($0.minY - f.frame.minY) < 3 && abs($0.width - f.frame.width) < 3 } ?? false } ?? mine.first { $0.isOnScreen } ?? mine.first
                guard let w else { return .no("\(name) has no window to picture") }
                let cfg = SCStreamConfiguration(), k = r.n("scale") ?? 1
                cfg.width = Int(w.frame.width * k); cfg.height = Int(w.frame.height * k); cfg.showsCursor = false; cfg.ignoreShadowsSingleWindow = true
                let image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: w), configuration: cfg)
                jpeg = Screen.encodeJPEG(image, quality: 0.75); at = w.frame
            } else if let q = r.o["area"] as? [NSNumber], q.count == 4 {
                let area = CGRect(x: q[0].doubleValue, y: q[1].doubleValue, width: q[2].doubleValue, height: q[3].doubleValue)
                let f = try await Screen.capture(maxWidth: Int(area.width * (r.n("scale") ?? 1)), region: area); jpeg = f.jpeg; at = CGRect(origin: f.origin, size: f.screenSize)
            } else {
                let list = Screen.displays(), d = r.n("screen").flatMap { n in list.first { $0.number == Int(n) } } ?? list.first { $0.id == CGMainDisplayID() }
                let f = try await Screen.capture(maxWidth: Int(r.n("width") ?? 1512), display: d?.id); jpeg = f.jpeg; at = CGRect(origin: f.origin, size: f.screenSize)
            }
            try jpeg.write(to: file)
            return .ok("\(file.path)\nshows \(Int(at.width))x\(Int(at.height)) points at \(Int(at.minX)),\(Int(at.minY))", ["path": file.path])
        } catch { return .no("no picture: \(error.localizedDescription)") }
    }
    private var shots = 0

    // MARK: Whole tasks, done by Daedalus's own model

    private var eventCount = 0, recent: [(Int, String)] = []
    /// The app passes on every agent event.
    public func note(_ line: String) {
        lock.withLock { eventCount += 1; recent.append((eventCount, line)); if recent.count > 2000 { recent.removeFirst(500) } }
    }
    private func events(since n: Int) -> ([String], Int) { lock.withLock { (recent.filter { $0.0 > n }.map(\.1), eventCount) } }

    private func task(_ r: Request) async -> Reply {
        guard let startTask else { return .no("tasks aren't available here") }
        let begun: Int
        if let from = r.n("since") { begun = Int(from) } else {
            guard let text = r.s("text") else { return .no("task needs text") }
            if await isWorking?() == true { return .no("Daedalus is already working: wait, or stop it") }
            if Self.locked { return .no("the screen is locked") }
            begun = lock.withLock { eventCount }
            startTask(text)
        }
        let start = Date(), limit = r.n("timeout") ?? 120
        func result(_ state: String) -> [String: Any] {
            let all = events(since: begun).0
            func last(_ k: String) -> String? { all.last { $0.hasPrefix(k + "(") }.map { String($0.dropFirst(k.count + 1).dropLast()).trimmingCharacters(in: CharacterSet(charactersIn: "\"")) } }
            return ["state": state, "since": begun, "answer": last("say") ?? last("done") ?? last("error") ?? "", "steps": all.filter { $0.hasPrefix("usage(") }.count,
                    "actions": all.filter { $0.hasPrefix("action(") }.map { String($0.dropFirst(7).dropLast()) }, "seconds": Int(Date().timeIntervalSince(start))]
        }
        while !Task.isCancelled {
            let all = events(since: begun).0
            if all.last(where: { $0.hasPrefix("working(") }) == "working(false)" {
                let failed = all.contains { $0.hasPrefix("error(") } || all.contains { $0.hasPrefix("status(\"Stopped") }
                let o = result(failed ? "stopped" : "finished")
                return failed ? .no("\(o["answer"] ?? "")", o) : .ok("\(o["answer"] ?? "")", o)
            }
            if let q = all.last(where: { $0.hasPrefix("confirm(") || $0.hasPrefix("answered") }), q.hasPrefix("confirm(") { return .no("it asks: \(q.dropFirst(9).dropLast(2))", result("asking")) }
            if Date().timeIntervalSince(start) > limit { return .no("still working after \(Int(limit)) s", result("working")) }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        // The caller went away: don't leave the mouse moving with nobody watching.
        stopTask?()
        return .no("stopped")
    }
}
