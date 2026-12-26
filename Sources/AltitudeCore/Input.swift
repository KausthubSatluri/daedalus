import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics

/// `start`: where the pointer was before a move, so the drawn one sets off from there.
public enum Gesture: String, Sendable { case start, move, click, doubleClick, rightClick, drag, scroll, type, key }

/// Synthesizes mouse and keyboard input. Every move is reported to `onCursor` so the app can draw its own agent cursor.
public final class InputDriver: @unchecked Sendable {
    public var speed: ActionSpeed = .balanced
    public var dryRun = false
    public var onCursor: (@Sendable (CGPoint, Gesture) -> Void)?
    /// Gives the keyboard back to the app in front when Daedalus's own field holds it. Its overlay can hold it while another app is in
    /// front: an address meant for the browser was typed into Daedalus, and the return sent it as a new request, cutting the step off.
    public var freeKeyboard: (@MainActor @Sendable () async -> Void)?
    /// Keystrokes go to this app when set (see `keyboardTarget`), else to whatever has keyboard focus.
    public var keyTarget: pid_t?
    private func postKey(_ e: CGEvent) {
        ignoreKeysUntil = Date() + 1.5
        e.setIntegerValueField(.eventSourceUserData, value: Self.ownMark)
        // Posted to a process, keys never reach Save/Open dialogs (they run in a separate system process), so a
        // file name typed there went nowhere. When the target app is in front, type like a real keyboard instead.
        if let p = keyTarget, NSWorkspace.shared.frontmostApplication?.processIdentifier != p { e.postToPid(p) }
        else { e.post(tap: .cghidEventTap) }
    }
    private static let ownMark: Int64 = 0x4441_4544   // "DAED"
    /// A key Daedalus pressed itself, not the user: two Escapes to back out of a menu stopped its own task.
    public static func isOwn(_ e: CGEvent?) -> Bool { e?.getIntegerValueField(.eventSourceUserData) == ownMark }
    /// Keystrokes before this moment aren't "the user typing": our own, or the Return that just sent Daedalus a request.
    public var ignoreKeysUntil = Date.distantPast
    private var agentPoint: CGPoint?
    /// The app whose window the agent last clicked: keystrokes go there. With two screens the "frontmost" app is
    /// often the one on the other screen, and typing landed in it (a Save dialog's name never changed).
    public var clickPid: pid_t?

    public init() {}

    public static var isTrusted: Bool { AXIsProcessTrusted() }
    public static func requestTrust() {
        AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    }

    public var mouse: CGPoint { CGEvent(source: nil)?.location ?? .zero }

    /// True when keyboard focus, or the field the agent just clicked (focus can lag a click), is a password field.
    public func focusIsSecure() -> Bool {
        func secure(_ el: AXUIElement?) -> Bool {
            var sub: CFTypeRef?
            guard let el else { return false }
            AXUIElementCopyAttributeValue(el, kAXSubroleAttribute as CFString, &sub)
            return sub as? String == kAXSecureTextFieldSubrole as String
        }
        let system = AXUIElementCreateSystemWide()
        var focused: CFTypeRef?
        if AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
           let focused, CFGetTypeID(focused) == AXUIElementGetTypeID(), secure((focused as! AXUIElement)) { return true }
        var hit: AXUIElement?
        guard let p = agentPoint, AXUIElementCopyElementAtPosition(system, Float(p.x), Float(p.y), &hit) == .success else { return false }
        return secure(hit)
    }

    /// The user always wins: if they moved the mouse away from where we left it, or are typing, wait until they've
    /// been still for `quiet` seconds.
    public func yieldToUser(quiet: Double = 1.0, cancelled: () -> Bool) async -> Bool {
        let typing = { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown) < quiet && Date() > self.ignoreKeysUntil }
        let moved = agentPoint.map { hypot(mouse.x - $0.x, mouse.y - $0.y) > 6 } ?? false
        guard !dryRun, moved || typing() else { return false }
        var still = mouse, stillSince = Date()
        while !cancelled() {
            try? await Task.sleep(nanoseconds: 100_000_000)
            let now = mouse
            if hypot(now.x - still.x, now.y - still.y) > 1 || typing() { still = now; stillSince = Date() }
            if Date().timeIntervalSince(stillSince) >= quiet { break }
        }
        agentPoint = mouse
        return true
    }

    /// The pointer is there at once. The app draws the way it came (`CursorWarp`), which nothing waits for.
    public func move(to p: CGPoint) async {
        onCursor?(dryRun ? agentPoint ?? mouse : mouse, .start)
        post(.mouseMoved, p, .left)
        onCursor?(p, .move)
        // macOS takes a moment to register it. Going on before that, the next step found the pointer somewhere else and paused
        // for the user, who hadn't touched it.
        for _ in 0..<50 where !dryRun && hypot(mouse.x - p.x, mouse.y - p.y) > 2 { try? await Task.sleep(nanoseconds: 1_000_000) }
        agentPoint = p
    }

    public func click(_ p: CGPoint, right: Bool = false, count: Int = 1) async {
        await move(to: p)
        // A click on a window that isn't in front only brings it forward in Firefox-based browsers (Zen)
        // and many other apps, so the click itself is lost. Bring it forward first, then click.
        // Not in Mission Control: its windows belong to macOS, and a plain click there already picks the window under it.
        let overview = !dryRun && SystemControls.missionControlOpen == true
        clickPid = overview ? nil : await Self.appAt(p)
        if !dryRun, !overview, await Self.raiseWindow(at: p) {
            try? await Task.sleep(nanoseconds: 200_000_000)
            // macOS can refuse one app activating another; then do what "open App" does, which it allows.
            if let pid = clickPid, NSWorkspace.shared.frontmostApplication?.processIdentifier != pid,
               let url = NSRunningApplication(processIdentifier: pid)?.bundleURL {
                let cfg = NSWorkspace.OpenConfiguration(); cfg.activates = true; cfg.promptsUserIfNeeded = false
                _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: cfg)
                for _ in 0..<12 where NSWorkspace.shared.frontmostApplication?.processIdentifier != pid { try? await Task.sleep(nanoseconds: 50_000_000) }
                _ = await Self.raiseWindow(at: p)   // that brings its main window: raise the one under the click again
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
        }
        onCursor?(p, right ? .rightClick : (count > 1 ? .doubleClick : .click))
        let (down, up, btn): (CGEventType, CGEventType, CGMouseButton) = right ? (.rightMouseDown, .rightMouseUp, .right) : (.leftMouseDown, .leftMouseUp, .left)
        // Like a hand: rest on the target, then hold the button briefly. A press and release in the same instant, right as the
        // pointer arrived, was sometimes ignored (Zen's pinned tabs, the Control Center icon).
        if !dryRun { try? await Task.sleep(nanoseconds: 40_000_000) }
        // A double-click within the double-click time of a click somewhere else doesn't open anything (Finder only selects the folder).
        if count > 1, !dryRun, let last = lastClick {
            let rest = Self.restBeforeDoubleClick(since: Date().timeIntervalSince(last), interval: NSEvent.doubleClickInterval)
            if rest > 0 { try? await Task.sleep(nanoseconds: UInt64(rest * 1e9)) }
        }
        for n in 1...max(1, count) {
            if n > 1, !dryRun { try? await Task.sleep(nanoseconds: 60_000_000) }
            post(down, p, btn, clickState: n)
            if !dryRun { await Self.hold(0.06) }
            post(up, p, btn, clickState: n)
        }
        lastClick = Date()
    }
    private var lastClick: Date?
    public static func restBeforeDoubleClick(since: Double, interval: Double) -> Double { max(0, min(interval, 1) + 0.05 - max(0, since)) }

    /// Waits even if the task is cancelled: the button must never be left down, nor released at once.
    private static func hold(_ s: Double) async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in DispatchQueue.global().asyncAfter(deadline: .now() + s) { c.resume() } }
    }

    public func drag(_ a: CGPoint, _ b: CGPoint) async {
        await move(to: a)
        post(.leftMouseDown, a, .left, clickState: 1)
        // Drag-and-drop (Finder, Mail, file uploads) needs a held press before moving and a hover over the target
        // before release; sliders and selections don't mind the extra 0.4 s.
        try? await Task.sleep(nanoseconds: 120_000_000)
        let steps = 24
        for i in 1...steps {
            let q = CGPoint(x: a.x + (b.x - a.x) * Double(i) / Double(steps), y: a.y + (b.y - a.y) * Double(i) / Double(steps))
            post(.leftMouseDragged, q, .left)
            onCursor?(q, .drag)
            try? await Task.sleep(nanoseconds: 12_000_000)
        }
        for d in [2.0, -2.0, 0] {   // a small wiggle over the target so it highlights and accepts the drop
            post(.leftMouseDragged, CGPoint(x: b.x + d, y: b.y), .left)
            try? await Task.sleep(nanoseconds: 60_000_000)
        }
        post(.leftMouseUp, b, .left, clickState: 1)
        agentPoint = b
    }

    /// One mouse-down drag through every point (freehand drawing).
    public func path(_ pts: [CGPoint]) async {
        guard let first = pts.first else { return }
        await move(to: first)
        post(.leftMouseDown, first, .left, clickState: 1)
        var prev = first
        for p in pts.dropFirst() {
            let steps = max(1, Int(hypot(p.x - prev.x, p.y - prev.y) / 8))   // ~8 pt per event so apps see a smooth stroke
            for i in 1...steps {
                let q = CGPoint(x: prev.x + (p.x - prev.x) * Double(i) / Double(steps), y: prev.y + (p.y - prev.y) * Double(i) / Double(steps))
                post(.leftMouseDragged, q, .left)
                onCursor?(q, .drag)
                try? await Task.sleep(nanoseconds: 4_000_000)
            }
            prev = p
        }
        post(.leftMouseUp, prev, .left, clickState: 1)
        agentPoint = prev
    }

    /// Holds one or more keys (or combos) down simultaneously, for games: ["right", "up"] for 0.8 s.
    public func hold(_ combos: [String], seconds: Double) async {
        if !dryRun { await freeKeyboard?() }
        if let p = agentPoint { onCursor?(p, .key) }
        let keys: [(CGKeyCode, CGEventFlags)] = combos.compactMap { combo in
            guard let (code, rawFlags) = Self.parseCombo(combo) else { return nil }
            var flags = rawFlags
            if (123...126).contains(code) { flags.insert([.maskNumericPad, .maskSecondaryFn]) }
            return (code, flags)
        }
        guard !keys.isEmpty, !dryRun else { return }
        func send(_ code: CGKeyCode, _ flags: CGEventFlags, down: Bool, autorepeat: Bool = false) {
            guard let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else { return }
            e.flags = flags
            if autorepeat { e.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
            postKey(e)
        }
        var down: [(CGKeyCode, CGEventFlags)] = []
        defer {
            for (code, flags) in down.reversed() { send(code, flags, down: false) }
        }
        for (code, flags) in keys {
            send(code, flags, down: true)
            down.append((code, flags))
        }
        // Games read key state; resend repeats like a real held key.
        let end = Date().addingTimeInterval(seconds)
        while Date() < end, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 50_000_000)
            if Date() >= end || Task.isCancelled { break }
            for (code, flags) in keys { send(code, flags, down: true, autorepeat: true) }
        }
    }

    /// For `Pilot`: one key going down or up, and the mouse, at once.
    func rawKey(_ code: CGKeyCode, _ flags: CGEventFlags, down: Bool) {
        guard !dryRun, let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else { return }
        e.flags = flags; postKey(e)
    }
    func rawMouse(_ type: CGEventType, _ p: CGPoint) { post(type, p, .left, clickState: type == .mouseMoved ? 0 : 1); agentPoint = p }
    /// Whether this app's keyboard is in a text field, where a game's keys would be typed.
    static func typing(in pid: pid_t) -> Bool {
        let app = AXUIElementCreateApplication(pid); AXUIElementSetMessagingTimeout(app, 0.1)
        guard let f = UIElements.attr(app, kAXFocusedUIElementAttribute), let r = UIElements.attr(f as! AXUIElement, kAXRoleAttribute) as? String else { return false }
        return [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole, "AXSearchField"].contains(r)
    }

    /// Holds a key (or combo) down, for games: "w" for 1.5 s.
    public func hold(_ combo: String, seconds: Double) async { await hold([combo], seconds: seconds) }

    /// The app keystrokes are for. They're posted to it directly: Daedalus's overlay can stay the key window (so you
    /// can type to it) while another app is in front, and system-wide keys would land in the overlay's field.
    @MainActor public static func keyboardTarget() async -> pid_t? {
        if let f = NSWorkspace.shared.frontmostApplication, f.processIdentifier != getpid() { return f.processIdentifier }
        // Daedalus itself is in front (just launched, or you typed into its window): hand over to the app on top.
        guard let target = appInFront() else { return nil }
        let pid = target.processIdentifier
        target.activate()
        for _ in 0..<20 where !target.isActive { try? await Task.sleep(nanoseconds: 25_000_000) }
        try? await Task.sleep(nanoseconds: 150_000_000)   // its window becomes key a moment after the app turns active
        return pid
    }

    /// Where the agent's keystrokes go: the app it last clicked in (brought to the front first), else `keyboardTarget()`.
    @MainActor public func agentKeyTarget() async -> pid_t? {
        guard let p = clickPid, let app = NSRunningApplication(processIdentifier: p), !app.isTerminated else { return await Self.keyboardTarget() }
        if !app.isActive {
            app.activate()
            for _ in 0..<20 where !app.isActive { try? await Task.sleep(nanoseconds: 25_000_000) }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        return p
    }

    /// Parts of macOS that own windows but can't be opened like an app: trying pops up "WindowManager is not open anymore".
    static func isDesktopPart(_ pid: pid_t) -> Bool {
        ["com.apple.WindowManager", "com.apple.dock"].contains(NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "")
    }

    /// For tests: the name of the app whose normal window is on top at a point.
    public static func topOwner(at p: CGPoint) -> String {
        let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
        return list.first { w in
            guard (w[kCGWindowLayer as String] as? Int) == 0, let b = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b) else { return false }
            return r.contains(p)
        }?[kCGWindowOwnerName as String] as? String ?? "nothing"
    }

    /// The owner of the top normal window under a point (not Daedalus).
    @MainActor static func appAt(_ p: CGPoint) -> pid_t? {
        let me = getpid()
        let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
        for w in list where (w[kCGWindowLayer as String] as? Int) == 0 {
            guard let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid != me, let b = w[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: b), r.contains(p) else { continue }
            return isDesktopPart(pid) ? nil : pid
        }
        return nil
    }

    /// The app you're working in: the frontmost one, or when that's Daedalus, the owner of the top window.
    public static func appInFront() -> NSRunningApplication? {
        let me = getpid()
        if let f = NSWorkspace.shared.frontmostApplication, f.processIdentifier != me { return f }
        let wins = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return wins.lazy.compactMap { w -> NSRunningApplication? in
            guard (w[kCGWindowLayer as String] as? Int) == 0, let p = w[kCGWindowOwnerPID as String] as? pid_t, p != me else { return nil }
            return NSRunningApplication(processIdentifier: p)
        }.first
    }

    /// The largest on-screen window of the app you're working in (global top-left coordinates).
    public static func frontWindowFrame() -> CGRect? { appInFront().flatMap { windowFrame(pid: $0.processIdentifier) } }
    public static func windowFrame(pid: pid_t) -> CGRect? {
        let wins = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return wins.compactMap { w -> CGRect? in
            guard (w[kCGWindowLayer as String] as? Int) == 0, (w[kCGWindowOwnerPID as String] as? pid_t) == pid,
                  let b = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b), r.width > 120, r.height > 120 else { return nil }
            return r
        }.max { $0.width * $0.height < $1.width * $1.height }
    }

    /// The app owning the frontmost normal window inside an area (a screen): the frontmost app if it has one there.
    public static func appShowing(in area: CGRect) -> pid_t? {
        let me = getpid()
        let wins = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let owners: [pid_t] = wins.compactMap { w in
            guard (w[kCGWindowLayer as String] as? Int) == 0, let p = w[kCGWindowOwnerPID as String] as? pid_t, p != me,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat], let r = CGRect(dictionaryRepresentation: b as CFDictionary),
                  r.width > 80, r.height > 80, area.contains(CGPoint(x: r.midX, y: r.midY)) else { return nil }
            return p
        }
        if let f = NSWorkspace.shared.frontmostApplication?.processIdentifier, owners.contains(f) { return f }
        return owners.first
    }

    /// Moves and resizes an app's front window (global top-left coordinates) through Accessibility.
    @discardableResult
    public static func placeWindow(app name: String, frame: CGRect) -> Bool {
        let q = name.lowercased()
        let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        guard let app = apps.first(where: { $0.localizedName?.lowercased() == q }) ?? apps.first(where: { $0.localizedName?.lowercased().contains(q) == true })
        else { return false }
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        var win: CFTypeRef?
        if AXUIElementCopyAttributeValue(ax, kAXFocusedWindowAttribute as CFString, &win) != .success || win == nil {
            var list: CFTypeRef?
            AXUIElementCopyAttributeValue(ax, kAXWindowsAttribute as CFString, &list)
            win = (list as? [AXUIElement])?.first
        }
        guard let w = win else { return false }
        let window = w as! AXUIElement   // CFTypeRef from AX is always an AXUIElement here
        // A full-screen window lives in its own Space and can't be moved: bring it out of full screen first.
        var fs: CFTypeRef?
        if AXUIElementCopyAttributeValue(window, "AXFullScreen" as CFString, &fs) == .success, (fs as? Bool) == true {
            AXUIElementSetAttributeValue(window, "AXFullScreen" as CFString, kCFBooleanFalse)
            Thread.sleep(forTimeInterval: 1.2)
        }
        var origin = frame.origin, size = frame.size
        // Size, move, size again: some apps clamp the size against the old position.
        let sz = AXValueCreate(.cgSize, &size)!, pos = AXValueCreate(.cgPoint, &origin)!
        AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sz)
        let moved = AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, pos) == .success
        AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sz)
        app.activate()
        // Check it really moved (a window can refuse): report failure instead of claiming success.
        var p: CFTypeRef?; var now = CGPoint(x: -99999, y: -99999)
        if AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &p) == .success, let p { AXValueGetValue(p as! AXValue, .cgPoint, &now) }
        return moved && abs(now.x - origin.x) < 60 && abs(now.y - origin.y) < 60
    }

    /// Exactly this far (`points` < 0 is down), as one trackpad gesture: see `Scroll.gesture`.
    public func scroll(at p: CGPoint, points: Int) async {
        await move(to: p)
        onCursor?(p, .scroll)
        guard !dryRun else { return }
        for step in Scroll.gesture(points) {
            nudge(at: p, step.delta, phase: step.phase)
            try? await Task.sleep(nanoseconds: 12_000_000)
        }
    }

    /// One small wheel step, for slow continuous scrolling. `points` < 0 scrolls down.
    /// `phase` as on a trackpad (1 began, 2 moving, 4 ended): scroll-smoothing apps like Mos leave those alone, but turn each
    /// small wheel step into 55 points or more.
    public func nudge(at p: CGPoint, _ points: Int, phase: Int64 = 2) {
        guard !dryRun, let e = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: Int32(points), wheel2: 0, wheel3: 0) else { return }
        e.location = p
        e.flags = []   // else a scroll right after a cmd shortcut zooms
        e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        e.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
        e.post(tap: .cghidEventTap)
    }
    public static var pointer: CGPoint { CGEvent(source: nil)?.location ?? .zero }

    /// Whether the keyboard goes to a text field, as far as macOS says.
    private func focusTakesText() -> Bool {
        guard let pid = keyTarget ?? InputDriver.appInFront()?.processIdentifier else { return true }
        let app = AXUIElementCreateApplication(pid); AXUIElementSetMessagingTimeout(app, 0.2)
        guard let f = UIElements.attr(app, kAXFocusedUIElementAttribute), let r = UIElements.attr(f as! AXUIElement, kAXRoleAttribute) as? String else { return false }
        return [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole, "AXSearchField"].contains(r)
    }

    /// `atOnce`: in a few large pieces, for addresses.
    public func type(_ text: String, atOnce: Bool = false) async {
        if !dryRun { await freeKeyboard?() }
        if let p = agentPoint { onCursor?(p, .type) }
        guard !dryRun else { return }
        // Chunked unicode typing: one event pair per chunk unless a per-key delay is wanted.
        // Line breaks use shift+return so multi-line drafts never accidentally send a chat message or submit a form.
        // Only text fields take a chunk whole: Calculator kept the first digit of each ("64*0.18" became 6).
        let oneByOne = !atOnce && speed.keyDelay == 0 && text.count <= 80 && !focusTakesText()
        let chunk = !oneByOne && (speed.keyDelay == 0 || atOnce) ? 16 : 1
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n").split(separator: "\n", omittingEmptySubsequences: false)
        for (idx, line) in lines.enumerated() {
            if idx > 0 {
                await key("shift+return")
                if speed.keyDelay > 0 { try? await Task.sleep(nanoseconds: UInt64(speed.keyDelay * 1e9)) }
            }
            var units = Array(line.utf16)[...]
            while !units.isEmpty {
                let part = Array(units.prefix(chunk)); units = units.dropFirst(chunk)
                for down in [true, false] {
                    guard let e = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down) else { continue }
                    e.keyboardSetUnicodeString(stringLength: part.count, unicodeString: part)
                    e.flags = []   // a fresh event can inherit modifiers from the last combo (cmd+end), turning letters into shortcuts
                    postKey(e)
                }
                if oneByOne { try? await Task.sleep(nanoseconds: 12_000_000) }
                else if speed.keyDelay > 0 { try? await Task.sleep(nanoseconds: UInt64((atOnce ? 0.004 : speed.keyDelay) * 1e9)) }
            }
        }
    }

    /// Presses a combo like "cmd+shift+t", "return", "esc", "left".
    public func key(_ combo: String) async {
        if let p = agentPoint { onCursor?(p, .key) }
        guard let (code, flags) = Self.parseCombo(combo), !dryRun else { return }
        await freeKeyboard?()
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else { continue }
            var f = flags
            if (123...126).contains(code) { f.insert([.maskNumericPad, .maskSecondaryFn]) }
            e.flags = f
            postKey(e)
        }
    }

    public static func parseCombo(_ combo: String) -> (CGKeyCode, CGEventFlags)? {
        var flags: CGEventFlags = []
        var keyName = combo.hasSuffix("++") ? "=" : ""   // cmd++ (zoom in)
        for raw in combo.lowercased().split(separator: "+") {
            let part = raw.trimmingCharacters(in: .whitespaces)
            switch part {
            case "cmd", "command", "meta", "super": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "alt", "option", "opt": flags.insert(.maskAlternate)
            case "ctrl", "control": flags.insert(.maskControl)
            case "fn": flags.insert(.maskSecondaryFn)
            default: keyName = part
            }
        }
        guard let code = keyCodes[keyName] ?? keyCodes[keyName.replacingOccurrences(of: " ", with: "")] else { return nil }
        return (code, flags)
    }

    static let keyCodes: [String: CGKeyCode] = {
        var m: [String: CGKeyCode] = [
            "return": 36, "enter": 36, "tab": 48, "space": 49, "delete": 51, "backspace": 51, "esc": 53, "escape": 53,
            "forwarddelete": 117, "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
            "left": 123, "right": 124, "down": 125, "up": 126,
            "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111,
            "plus": 24, "minus": 27, "spacebar": 49, "del": 51, "pgup": 116, "pgdn": 121, "arrowleft": 123, "arrowright": 124,
            "arrowdown": 125, "arrowup": 126, "page_up": 116, "page_down": 121,
            "-": 27, "=": 24, "[": 33, "]": 30, ";": 41, "'": 39, ",": 43, ".": 47, "/": 44, "\\": 42, "`": 50,
        ]
        let letters = "asdfhgzxcv_bqweryt123465=97-80]ou[ip_lj'k;\\,/nm."
        for (i, ch) in letters.enumerated() where ch != "_" && m[String(ch)] == nil { m[String(ch)] = CGKeyCode(i) }
        return m
    }()

    private var lastPosted: CGPoint?
    private func post(_ type: CGEventType, _ p: CGPoint, _ button: CGMouseButton, clickState: Int = 0) {
        guard !dryRun, let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: button) else { return }
        // A fresh event inherits modifiers from the last shortcut: after cmd+s a click was a cmd+click (Zen selected the tab
        // instead of opening it), after ctrl+tab a ctrl+click (a context menu).
        e.flags = []
        if clickState > 0 { e.setIntegerValueField(.mouseEventClickState, value: Int64(clickState)) }
        // Real mice report how far they moved; drag-and-drop (Finder) only starts a drag session from those deltas.
        if let last = lastPosted {
            e.setIntegerValueField(.mouseEventDeltaX, value: Int64((p.x - last.x).rounded()))
            e.setIntegerValueField(.mouseEventDeltaY, value: Int64((p.y - last.y).rounded()))
        }
        lastPosted = p
        e.post(tap: .cghidEventTap)
    }

    /// True when the app in front is a web browser, so a web link can go into a new tab there by keyboard.
    public static func browserInFront(for url: URL) -> Bool {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""), let app = appInFront()?.bundleURL else { return false }
        return NSWorkspace.shared.urlsForApplications(toOpen: url).contains(app)
    }

    /// Brings forward the window under `p` (and its app) when it isn't already the front window. True if it did.
    @MainActor static func raiseWindow(at p: CGPoint) -> Bool {
        let me = getpid()
        let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
        let normal = list.filter { ($0[kCGWindowLayer as String] as? Int) == 0 && ($0[kCGWindowOwnerPID as String] as? pid_t) != me }
        func bounds(_ w: [String: Any]) -> CGRect {
            guard let b = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b) else { return .null }
            return r
        }
        guard let hit = normal.first(where: { bounds($0).contains(p) }), let pid = hit[kCGWindowOwnerPID as String] as? pid_t, !isDesktopPart(pid) else { return false }
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let isTop = (normal.first.map { ($0[kCGWindowNumber as String] as? Int) == (hit[kCGWindowNumber as String] as? Int) }) ?? false
        if isTop && front == pid { return false }
        let frame = bounds(hit)
        let app = AXUIElementCreateApplication(pid)
        var value: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success, let wins = value as? [AXUIElement] {
            for w in wins {
                var pos: CFTypeRef?, size: CFTypeRef?
                var o = CGPoint.zero, s = CGSize.zero
                guard AXUIElementCopyAttributeValue(w, kAXPositionAttribute as CFString, &pos) == .success,
                      AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &size) == .success else { continue }
                AXValueGetValue(pos as! AXValue, .cgPoint, &o); AXValueGetValue(size as! AXValue, .cgSize, &s)
                if abs(o.x - frame.minX) < 2, abs(o.y - frame.minY) < 2, abs(s.width - frame.width) < 2, abs(s.height - frame.height) < 2 {
                    AXUIElementPerformAction(w, kAXRaiseAction as CFString)
                    break
                }
            }
        }
        if front != pid { NSRunningApplication(processIdentifier: pid)?.activate() }
        return true
    }

    /// Opens an app by name ("Safari", "Notes") or a URL.
    @discardableResult
    public static func open(_ target: String) -> Bool {
        if let url = URL(string: target), url.scheme != nil {
            // A web link opens in the browser you're using, not necessarily the default one.
            let ws = NSWorkspace.shared
            if let app = appInFront()?.bundleURL,
               ["http", "https"].contains(url.scheme?.lowercased() ?? ""), ws.urlsForApplications(toOpen: url).contains(app) {
                ws.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
                return true
            }
            if ws.open(url) { return true }
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-a", target]
        try? p.run(); p.waitUntilExit()
        return p.terminationStatus == 0
    }
}
