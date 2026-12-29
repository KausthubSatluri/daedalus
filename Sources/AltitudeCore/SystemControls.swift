import AppKit
import CoreAudio
import CoreWLAN
import IOKit.ps
import IOKit.pwr_mgt

/// Does what `SystemCommand` says, straight through macOS: no pointer, no screenshot. Levels are read back, so what's
/// reported is what the Mac really has. Some controls have no public API; those are looked up when used and reported
/// as unavailable if a macOS update removes them.
public final class SystemControls: @unchecked Sendable {
    public static let shared = SystemControls()
    /// A timer went off (what to tell the user).
    public var onAlert: (@Sendable (String) -> Void)?
    private let lock = NSLock()

    private static func symbol<T>(_ framework: String, _ name: String, _ type: T.Type) -> T? {
        guard let h = dlopen(framework, RTLD_NOW), let s = dlsym(h, name) else { return nil }
        return unsafeBitCast(s, to: type)
    }
    private static func hidden(_ f: String) -> String { "/System/Library/PrivateFrameworks/\(f).framework/\(f)" }
    private static func object(_ cls: String) -> NSObject? {
        _ = dlopen(hidden("CoreBrightness"), RTLD_NOW)
        return (NSClassFromString(cls) as? NSObject.Type)?.init()
    }
    private static func method<T>(_ o: NSObject, _ sel: String, _ type: T.Type) -> T? {
        let s = NSSelectorFromString(sel)
        guard o.responds(to: s), let m = o.method(for: s) else { return nil }
        return unsafeBitCast(m, to: type)
    }

    /// Runs something macOS may hold up with a permission question. nil if it hasn't answered in time (it carries on alone).
    private static func patiently<T: Sendable>(_ seconds: Double, _ work: @escaping @Sendable () -> T) async -> T? {
        await Agent.within(seconds) { await withCheckedContinuation { c in DispatchQueue.global().async { c.resume(returning: work()) } } }
    }

    // MARK: Sound

    private static func address(_ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: s, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }
    private static func get<T>(_ o: AudioObjectID, _ a: AudioObjectPropertyAddress, _ v: T) -> T? {
        var a = a, v = v, n = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(o, &a, 0, nil, &n, &v) == noErr ? v : nil
    }
    private static func set<T>(_ o: AudioObjectID, _ a: AudioObjectPropertyAddress, _ v: T) -> Bool {
        var a = a, v = v
        return AudioObjectSetPropertyData(o, &a, 0, nil, UInt32(MemoryLayout<T>.size), &v) == noErr
    }
    static var outputDevice: AudioDeviceID { Self.get(AudioObjectID(kAudioObjectSystemObject), address(kAudioHardwarePropertyDefaultOutputDevice), AudioDeviceID(0)) ?? 0 }
    private static let mainVolume = address(AudioObjectPropertySelector(0x766D_7663), kAudioDevicePropertyScopeOutput)   // 'vmvc', the menu bar's volume
    static func name(_ d: AudioDeviceID) -> String { (get(d, address(kAudioObjectPropertyName), nil as CFString?) ?? nil) as String? ?? "the speakers" }

    struct Output { let id: AudioDeviceID, name: String, transport: UInt32 }
    static func outputs() -> [Output] {
        var a = address(kAudioHardwarePropertyDevices), n = UInt32(0)
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &n) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(n) / 4)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &n, &ids)
        return ids.compactMap { d in
            var s = address(kAudioDevicePropertyStreams, kAudioDevicePropertyScopeOutput), size = UInt32(0)
            guard AudioObjectGetPropertyDataSize(d, &s, 0, nil, &size) == noErr, size > 0 else { return nil }
            return Output(id: d, name: name(d), transport: get(d, address(kAudioDevicePropertyTransportType), UInt32(0)) ?? 0)
        }
    }
    /// The device a spoken name means: its own name, else the kind ("headphones" → whatever is on Bluetooth).
    public static func pick(_ spoken: String, from list: [(name: String, builtIn: Bool, wireless: Bool, display: Bool)]) -> Int? {
        let q = QuickCommand.squash(spoken)
        if let i = list.firstIndex(where: { QuickCommand.squash($0.name) == q }) { return i }
        let own = ["laptop", "mac", "built", "internal", "computer"].contains { spoken.contains($0) }
        if spoken.contains("monitor") { return list.firstIndex { $0.display } }
        if own || match(spoken, ["speaker", "speakers"]) { return list.firstIndex { $0.builtIn } }
        if let i = list.firstIndex(where: { !$0.builtIn && QuickCommand.squash($0.name).contains(q.hasSuffix("s") ? String(q.dropLast()) : q) }) { return i }
        let wearable = ["headphone", "airpod", "earbud", "earphone", "headset", "bluetooth"].contains { q.contains($0) }
        if wearable { let w = list.indices.filter { list[$0].wireless }; return w.count == 1 ? w[0] : nil }
        return nil
    }
    private static func match(_ s: String, _ l: [String]) -> Bool { l.contains(s) }

    private var volume: Int? { Self.get(Self.outputDevice, Self.mainVolume, Float(0)).map { Int(($0 * 100).rounded()) } }

    // MARK: Screen and keyboard

    private static var laptopScreen: CGDirectDisplayID? {
        var ids = [CGDirectDisplayID](repeating: 0, count: 8), n = UInt32(0)
        CGGetOnlineDisplayList(8, &ids, &n)
        return ids.prefix(Int(n)).first { CGDisplayIsBuiltin($0) != 0 }
    }
    private static func brightness(_ d: CGDirectDisplayID) -> Int? {
        guard let f = symbol(hidden("DisplayServices"), "DisplayServicesGetBrightness", (@convention(c) (UInt32, UnsafeMutablePointer<Float>) -> Int32).self) else { return nil }
        var v: Float = 0
        return f(d, &v) == 0 ? Int((v * 100).rounded()) : nil
    }
    private static func setBrightness(_ d: CGDirectDisplayID, _ v: Int) -> Bool {
        symbol(hidden("DisplayServices"), "DisplayServicesSetBrightness", (@convention(c) (UInt32, Float) -> Int32).self)?(d, Float(v) / 100) == 0
    }
    private static let keyboard: (NSObject, UInt64)? = {
        guard let o = object("KeyboardBrightnessClient"), o.responds(to: NSSelectorFromString("copyKeyboardBacklightIDs")),
              let ids = o.perform(NSSelectorFromString("copyKeyboardBacklightIDs"))?.takeRetainedValue() as? [NSNumber], let id = ids.first else { return nil }
        return (o, id.uint64Value)
    }()
    private static var keyboardLevel: Int? {
        guard let (o, id) = keyboard, let f = method(o, "brightnessForKeyboard:", (@convention(c) (NSObject, Selector, UInt64) -> Float).self) else { return nil }
        return Int((f(o, NSSelectorFromString("brightnessForKeyboard:"), id) * 100).rounded())
    }
    private static func setKeyboard(_ v: Int) -> Bool {
        guard let (o, id) = keyboard, let f = method(o, "setBrightness:forKeyboard:", (@convention(c) (NSObject, Selector, Float, UInt64) -> Bool).self) else { return false }
        return f(o, NSSelectorFromString("setBrightness:forKeyboard:"), Float(v) / 100, id)
    }

    private func level(_ l: SystemCommand.Level, _ c: SystemCommand.Change) -> String {
        let name: String, now: Int?, put: (Int) -> Bool
        switch l {
        case .volume:
            let d = Self.outputDevice
            name = "Volume"; now = volume
            guard now != nil else { return "\(Self.name(d)) doesn't let the Mac set its volume." }
            put = { v in
                let ok = Self.set(d, Self.mainVolume, Float(v) / 100)
                if v > 0 { _ = Self.set(d, Self.address(kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput), UInt32(0)) }
                return ok
            }
        case .brightness:
            guard let d = Self.laptopScreen, let b = Self.brightness(d) else { return "I can only change the laptop screen's brightness, and it isn't on." }
            name = "Brightness"; now = b; put = { Self.setBrightness(d, $0) }
        case .keyboard:
            guard let k = Self.keyboardLevel else { return "I can't reach the keyboard light on this Mac." }
            name = "Keyboard light"; now = k; put = { Self.setKeyboard($0) }
        }
        let was = now ?? 0
        switch c {
        case .read: return "\(name) is at \(was)%."
        case .set(let v): guard put(v) else { return "\(name) couldn't be changed." }
        case .by(let d):
            let low = l == .brightness ? min(was, 5) : 0   // "dimmer" never turns the screen black
            guard put(max(low, min(100, was + d))) else { return "\(name) couldn't be changed." }
        }
        usleep(60_000)
        let after = (l == .volume ? volume : l == .brightness ? Self.laptopScreen.flatMap(Self.brightness) : Self.keyboardLevel) ?? was
        return after == 0 && l == .keyboard ? "Keyboard light is off." : "\(name) is at \(after)%."
    }

    // MARK: Switches

    private struct BlueLight { var active = false, enabled = false, sunSchedule = false; var mode: Int32 = 0; var from = (Int32(0), Int32(0)), to = (Int32(0), Int32(0)); var flags: UInt64 = 0; var available = false; var pad = (UInt64(0), UInt64(0)) }

    private func toggle(_ s: SystemCommand.Switch, _ want: Bool?) async -> String? {
        func done(_ name: String, _ on: Bool?, _ wanted: Bool) -> String { on == nil || on == wanted ? "\(name) is \(wanted ? "on" : "off")." : "\(name) didn't change." }
        switch s {
        case .dark:
            let f = "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight"
            guard let get = Self.symbol(f, "SLSGetAppearanceThemeLegacy", (@convention(c) () -> Bool).self),
                  let set = Self.symbol(f, "SLSSetAppearanceThemeLegacy", (@convention(c) (Bool) -> Void).self) else { return nil }
            let on = want ?? !get(); set(on); usleep(80_000)
            return get() != on ? nil : on ? "Dark mode is on." : "Light mode is on."
        case .nightShift:
            guard let o = Self.object("CBBlueLightClient"), let set = Self.method(o, "setEnabled:", (@convention(c) (NSObject, Selector, Bool) -> Bool).self),
                  let read = Self.method(o, "getBlueLightStatus:", (@convention(c) (NSObject, Selector, UnsafeMutableRawPointer) -> Bool).self) else { return nil }
            func now() -> Bool? { var b = BlueLight(); return withUnsafeMutableBytes(of: &b) { read(o, NSSelectorFromString("getBlueLightStatus:"), $0.baseAddress!) } ? b.enabled : nil }
            let on = want ?? !(now() ?? false)
            _ = set(o, NSSelectorFromString("setEnabled:"), on); usleep(150_000)
            return done("Night Shift", now(), on)
        case .trueTone:
            guard let o = Self.object("CBTrueToneClient"), let set = Self.method(o, "setEnabled:", (@convention(c) (NSObject, Selector, Bool) -> Bool).self),
                  let read = Self.method(o, "enabled", (@convention(c) (NSObject, Selector) -> Bool).self) else { return nil }
            let on = want ?? !read(o, NSSelectorFromString("enabled"))
            _ = set(o, NSSelectorFromString("setEnabled:"), on); usleep(150_000)
            return done("True Tone", read(o, NSSelectorFromString("enabled")), on)
        case .bluetooth:
            let f = "/System/Library/Frameworks/IOBluetooth.framework/IOBluetooth"
            guard let get = Self.symbol(f, "IOBluetoothPreferenceGetControllerPowerState", (@convention(c) () -> Int32).self),
                  let set = Self.symbol(f, "IOBluetoothPreferenceSetControllerPowerState", (@convention(c) (Int32) -> Int32).self) else { return nil }
            guard let state = await Self.patiently(4, { get() }) else { return "macOS is asking whether Daedalus may use Bluetooth. Press Allow, then ask me again." }
            let on = want ?? (state == 0)
            if (state != 0) != on {
                _ = set(on ? 1 : 0)
                for _ in 0..<20 where (get() != 0) != on { try? await Task.sleep(nanoseconds: 100_000_000) }
            }
            return done("Bluetooth", get() != 0, on)
        case .wifi:
            guard let i = CWWiFiClient.shared().interface() else { return nil }
            let on = want ?? !i.powerOn()
            do { try i.setPower(on) } catch { return "Wi-Fi couldn't be changed." }
            return done("Wi-Fi", i.powerOn(), on)
        case .focus:
            // macOS only lets Shortcuts change Focus. Without these two shortcuts the model does it on screen.
            let name = want == false ? "Do Not Disturb Off" : "Do Not Disturb On"
            guard want != nil, Self.run("/usr/bin/shortcuts", ["list"]).split(separator: "\n").contains(Substring(name)) else { return nil }
            _ = Self.run("/usr/bin/shortcuts", ["run", name])
            return "Do Not Disturb is \(want! ? "on" : "off")."
        }
    }

    @discardableResult private static func run(_ path: String, _ args: [String]) -> String {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: path); p.arguments = args; p.standardOutput = out; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return "" }
        let d = out.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
        return String(decoding: d, as: UTF8.self)
    }

    // MARK: Windows

    nonisolated(unsafe) private var hiddenApps: [NSRunningApplication] = []

    /// The Dock draws Mission Control: it's open while the Dock has a screen-sized window up. nil when the Dock always has one
    /// (it isn't set to hide), so there's no telling.
    public static var missionControlOpen: Bool? {
        guard UserDefaults(suiteName: "com.apple.dock")?.bool(forKey: "autohide") == true else { return nil }
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.contains { w in
            guard w[kCGWindowOwnerName as String] as? String == "Dock", let l = w[kCGWindowLayer as String] as? Int, (18...20).contains(l),
                  let b = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b) else { return false }
            return r.width > 800 && r.height > 500
        }
    }

    /// A screen's usable area (no menu bar, no Dock) in global top-left points.
    static func usable(_ s: NSScreen) -> CGRect {
        let top = NSScreen.screens.first?.frame.maxY ?? s.frame.maxY
        return CGRect(x: s.visibleFrame.minX, y: top - s.visibleFrame.maxY, width: s.visibleFrame.width, height: s.visibleFrame.height)
    }
    public static func rect(_ p: SystemCommand.Place, in a: CGRect, size: CGSize) -> CGRect {
        switch p {
        case .left: return CGRect(x: a.minX, y: a.minY, width: a.width / 2, height: a.height)
        case .right: return CGRect(x: a.midX, y: a.minY, width: a.width / 2, height: a.height)
        case .top: return CGRect(x: a.minX, y: a.minY, width: a.width, height: a.height / 2)
        case .bottom: return CGRect(x: a.minX, y: a.midY, width: a.width, height: a.height / 2)
        case .full: return a
        case .center:
            let w = min(size.width, a.width), h = min(size.height, a.height)
            return CGRect(x: a.midX - w / 2, y: a.midY - h / 2, width: w, height: h)
        }
    }
    /// An app's window, even when it's behind a full-screen app or in another Space.
    private static func frame(of pid: pid_t) -> CGRect? {
        let ax = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(ax, 1)
        let w = UIElements.attr(ax, kAXFocusedWindowAttribute) ?? UIElements.attr(ax, kAXMainWindowAttribute) ?? (UIElements.attr(ax, kAXWindowsAttribute) as? [AXUIElement])?.first
        return w.flatMap { UIElements.frame($0 as! AXUIElement) } ?? InputDriver.windowFrame(pid: pid)
    }
    private func app(_ name: String?) -> NSRunningApplication? { name == nil ? InputDriver.appInFront() : QuickCommand.runningApp(name!, exact: false) }

    @MainActor private func place(_ p: SystemCommand.Place, _ name: String?, screen: String?) async -> String? {
        guard let app = app(name), let shown = app.localizedName, let now = Self.frame(of: app.processIdentifier) else { return nil }
        let here = NSScreen.screens.max { a, b in Self.usable(a).intersection(now).area < Self.usable(b).intersection(now).area }
        var target = here
        if let screen {
            func laptop(_ s: NSScreen) -> Bool { (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID).map { CGDisplayIsBuiltin($0) != 0 } ?? false }
            target = NSScreen.screens.first { screen == "laptop" ? laptop($0) : screen == "monitor" ? !laptop($0) : $0 != here }
            guard target != nil else { return "I only see one screen." }
        }
        guard let target else { return nil }
        let area = Self.usable(target)
        // Moving to another screen keeps the size when it fits, centred there.
        let r = Self.rect(p, in: area, size: now.size)
        // Read back where it ended up: some apps are still animating from the last move and take only part of it.
        var moved = false
        for i in 0..<5 where !moved {
            if i > 0 { try? await Task.sleep(nanoseconds: 300_000_000) }
            _ = InputDriver.placeWindow(app: shown, frame: r)
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard let f = Self.frame(of: app.processIdentifier) else { continue }
            moved = abs(f.minX - r.minX) < 30 && abs(f.minY - r.minY) < 30 && (p == .center || (abs(f.width - r.width) < 30 && abs(f.height - r.height) < 30))
        }
        // Some windows have a fixed or smallest size: near enough counts.
        if !moved, let f = Self.frame(of: app.processIdentifier), r.insetBy(dx: -60, dy: -60).contains(CGPoint(x: f.minX, y: f.minY)) { moved = true }
        guard moved else { return "\(shown)'s window wouldn't move." }
        if let screen { return "Moved \(shown) to the \(screen == "other" ? "other screen" : screen)." }
        return ["left": "Put \(shown) on the left half.", "right": "Put \(shown) on the right half.", "top": "Put \(shown) on the top half.", "bottom": "Put \(shown) on the bottom half.",
                "full": "\(shown) fills the screen.", "center": "Centered \(shown)."][p.rawValue]
    }

    /// A window that starts at the top and touches a side, but stops a Dock's height above the bottom: the same window reaching all the way down.
    public static func stretched(_ w: CGRect, in a: CGRect) -> CGRect {
        let short = a.maxY - w.maxY
        guard abs(w.minY - a.minY) < 6, abs(w.minX - a.minX) < 6 || abs(w.maxX - a.maxX) < 6, w.width > a.width / 3, (20...140).contains(short) else { return w }
        return CGRect(x: w.minX, y: w.minY, width: w.width, height: w.height + short)
    }
    /// Every window on screen, of every app, with its place.
    private static func windowsOnScreen() -> [(window: AXUIElement, frame: CGRect)] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let shown = Set(list.filter { $0[kCGWindowLayer as String] as? Int == 0 }.compactMap { $0[kCGWindowOwnerPID as String] as? pid_t })
        return NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && shown.contains($0.processIdentifier) && $0.processIdentifier != getpid() }.flatMap { (app: NSRunningApplication) -> [(window: AXUIElement, frame: CGRect)] in
            let ax = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(ax, 0.4)
            return ((UIElements.attr(ax, kAXWindowsAttribute) as? [AXUIElement]) ?? []).compactMap { (w: AXUIElement) -> (window: AXUIElement, frame: CGRect)? in
                guard UIElements.attr(w, "AXFullScreen") as? Bool != true, UIElements.attr(w, kAXMinimizedAttribute) as? Bool != true else { return nil }
                return UIElements.frame(w).map { (w, $0) }
            }
        }
    }
    /// Puts windows back to `before`, reaching the bottom where they stopped short. Nothing comes to the front.
    @MainActor private static func refill(_ before: [(window: AXUIElement, frame: CGRect)]) {
        for (w, was) in before {
            guard let screen = NSScreen.screens.max(by: { usable($0).intersection(was).area < usable($1).intersection(was).area }), let now = UIElements.frame(w) else { continue }
            var to = stretched(was, in: usable(screen))
            guard abs(now.minX - to.minX) > 3 || abs(now.minY - to.minY) > 3 || abs(now.width - to.width) > 3 || abs(now.height - to.height) > 3,
                  let pos = AXValueCreate(.cgPoint, &to.origin), let size = AXValueCreate(.cgSize, &to.size) else { continue }
            AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, pos)
            AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, size)
        }
    }

    /// macOS 27 sometimes keeps space for a Dock that is hidden, so windows stop short of the bottom edge. Turning auto-hide
    /// over and back (what option+cmd+D twice does) makes it measure again; then the window in front takes the freed space.
    /// The Dock showing for a moment also shortens the windows on its screen, and macOS leaves them so: they are put back.
    @MainActor private func fixDock() async -> String? {
        let lib = "/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices"
        guard let hides = Self.symbol(lib, "CoreDockGetAutoHideEnabled", (@convention(c) () -> UInt8).self),
              let hide = Self.symbol(lib, "CoreDockSetAutoHideEnabled", (@convention(c) (UInt8) -> Void).self) else { return nil }
        func areas() -> [CGRect] { NSScreen.screens.map(\.visibleFrame) }
        func gap() -> Bool { NSScreen.screens.contains { $0.visibleFrame.minY - $0.frame.minY > 5 || $0.frame.width - $0.visibleFrame.width > 5 } }
        func wait(_ seconds: Double, until ok: () -> Bool) async {
            let end = Date() + seconds
            while !ok(), Date() < end { try? await Task.sleep(nanoseconds: 50_000_000) }
        }
        let was = hides() != 0, before = areas(), windows = Self.windowsOnScreen()
        hide(was ? 0 : 1)
        await wait(1) { (hides() != 0) != was && areas() != before }
        try? await Task.sleep(nanoseconds: 250_000_000)   // switched back mid-slide, the Dock may not measure again
        hide(was ? 1 : 0)
        await wait(2) { (hides() != 0) == was && (was ? !gap() : areas() == before) }
        guard (hides() != 0) == was else { return "The Dock didn't switch back: press option, command, D." }
        if was, gap() { return "I reset the Dock, but the gap is still there." }
        // Twice: a window still sliding from the Dock's move takes only part of the first.
        for _ in 0..<2 {
            try? await Task.sleep(nanoseconds: 250_000_000)
            Self.refill(windows)
        }
        return "Reset the Dock. " + (await place(.full, nil, screen: nil) ?? "There's no window in front to fill.")
    }

    // MARK: Timers and sleep

    /// Finished before the Mac is put to sleep: the app turns the microphone off.
    public var beforeSleep: (@Sendable () async -> Void)?

    private var timers: [(end: Date, label: String?, work: DispatchWorkItem)] = []
    private var assertion = IOPMAssertionID(0)

    private func addTimer(_ s: Int, _ label: String?) -> String {
        let end = Date() + Double(s)
        let w = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.withLock { self.timers.removeAll { $0.end == end } }
            self.onAlert?(label.map { "Reminder: \($0)." } ?? "Time's up: \(SystemCommand.duration(s)).")
        }
        lock.withLock { timers.append((end, label, w)) }
        DispatchQueue.main.asyncAfter(wallDeadline: .now() + Double(s), execute: w)
        return label.map { "I'll remind you to \($0) in \(SystemCommand.duration(s))." } ?? "Timer set for \(SystemCommand.duration(s))."
    }

    private func stayAwake(_ s: Int?) -> String {
        letSleep()
        let ok = IOPMAssertionCreateWithDescription(kIOPMAssertPreventUserIdleDisplaySleep as CFString, "Daedalus: keep awake" as CFString, nil, nil, nil,
                                                    s.map(Double.init) ?? 0, s == nil ? nil : kIOPMAssertionTimeoutActionRelease as CFString, &assertion) == kIOReturnSuccess
        return ok ? "I'll keep your Mac awake" + (s.map { " for \(SystemCommand.duration($0))." } ?? " until you tell me to let it sleep.") : "I couldn't keep the Mac awake."
    }
    private func letSleep() { if assertion != 0 { IOPMAssertionRelease(assertion); assertion = 0 } }

    // MARK: Facts

    /// "Gemini Models<tab>Weekly Limit Remaining<tab>33%<tab>2026-12-25T16:50:39Z" lines, said.
    nonisolated public static func usageWords(_ raw: String, now: Date = Date(), zone: TimeZone = .current) -> String? {
        var groups: [(name: String, parts: [String])] = []
        let iso = ISO8601DateFormatter()
        for line in raw.split(separator: "\n") {
            let c = line.split(separator: "\t", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
            guard c.count >= 3, c[2].hasSuffix("%") else { continue }
            let name = c[0].replacingOccurrences(of: " Models", with: "").replacingOccurrences(of: " models", with: "")
            let which = c[1].lowercased().contains("week") ? "weekly" : "five-hour"
            var s = "\(c[2]) of the \(which) limit left"
            if c.count > 3, let d = iso.date(from: c[3]), d > now, c[2] != "100%" {
                let f = DateFormatter(); f.locale = Locale(identifier: "en_US"); f.timeZone = zone
                f.dateFormat = d.timeIntervalSince(now) < 86400 ? "h:mm a" : "EEEE 'at' h a"
                s += " (resets \(d.timeIntervalSince(now) < 86400 ? "at " : "")\(f.string(from: d)))"
            }
            if let i = groups.firstIndex(where: { $0.name == name }) { groups[i].parts.append(s) } else { groups.append((name, [s])) }
        }
        guard !groups.isEmpty else { return nil }
        // The five-hour one first: it's what runs out while working.
        return groups.map { g in "\(g.name): " + g.parts.sorted { a, _ in a.contains("five-hour") }.joined(separator: ", ") + "." }.joined(separator: " ")
    }

    private func fact(_ f: SystemCommand.Fact) async -> String? {
        let d = DateFormatter(); d.locale = Locale(identifier: "en_US")
        switch f {
        case .time: d.dateFormat = "h:mm a"; return "It's \(d.string(from: Date()))."
        case .date: d.dateFormat = "EEEE, MMMM d"; return "It's \(d.string(from: Date()))."
        case .battery:
            let info = IOPSCopyPowerSourcesInfo().takeRetainedValue()
            for p in IOPSCopyPowerSourcesList(info).takeRetainedValue() as [CFTypeRef] {
                guard let i = IOPSGetPowerSourceDescription(info, p)?.takeUnretainedValue() as? [String: Any], let pct = i[kIOPSCurrentCapacityKey] as? Int else { continue }
                let plugged = i[kIOPSPowerSourceStateKey] as? String == kIOPSACPowerValue, left = i[kIOPSTimeToEmptyKey] as? Int ?? -1
                let more = i[kIOPSIsChargingKey] as? Bool == true ? ", charging" : plugged ? ", plugged in but not charging" : left > 0 ? ", about \(SystemCommand.duration(left / 10 * 600)) left" : ""
                return "Battery is at \(pct)%\(more)."
            }
            return "I can't see a battery."
        case .usageHere where InputDriver.appInFront()?.localizedName != "Antigravity": return nil   // whose usage? the model looks
        case .usage, .usageHere, .usageOpen:
            if f == .usageOpen, let u = QuickCommand.findApp("antigravity") { let c = NSWorkspace.OpenConfiguration(); c.activates = true; NSWorkspace.shared.openApplication(at: u, configuration: c, completionHandler: nil) }
            // Its own command: always current. The page in its settings keeps showing old numbers until it's refreshed.
            return await Task.detached { CLIModel.binary(.antigravity).flatMap { CLIModel.output($0, ["usage"], timeout: 10) }.flatMap { SystemControls.usageWords($0) } }.value
        case .batteryHealth:
            let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery")); defer { IOObjectRelease(svc) }
            func n(_ k: String) -> Int? { (IORegistryEntryCreateCFProperty(svc, k as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber)?.intValue }
            guard svc != 0, let cycles = n("CycleCount") else { return nil }
            // The percentage System Settings shows; the raw numbers differ from it by a point or two.
            let p = Process(), o = Pipe(); p.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler"); p.arguments = ["SPPowerDataType"]; p.standardOutput = o
            guard (try? p.run()) != nil else { return nil }
            let text = String(decoding: o.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            let pct = text.range(of: #"Maximum Capacity: \d+%"#, options: .regularExpression).map { text[$0].dropFirst(18) }
            return "Your battery has \(cycles) charge cycles" + (pct.map { " and \($0) of its original capacity." } ?? ".")
        case .wifi: return CWWiFiClient.shared().interface()?.ssid().map { "You're on \($0)." }   // hidden without Location access: the model looks
        case .storage:
            guard let v = try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey]),
                  let free = v.volumeAvailableCapacityForImportantUsage, let total = v.volumeTotalCapacity else { return nil }
            return "You have \(free / 1_000_000_000) GB free of \(total / 1_000_000_000) GB."
        case .output: return "Sound is playing through \(Self.name(Self.outputDevice))."
        case .song:
            for (name, id) in [("Spotify", "com.spotify.client"), ("Music", "com.apple.Music")] where !NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty {
                guard let said = await Self.patiently(4, { () -> String in
                var err: NSDictionary?
                let r = NSAppleScript(source: "tell application \"\(name)\" to if player state is playing then return (name of current track) & \" by \" & (artist of current track)")?.executeAndReturnError(&err)
                return r?.stringValue ?? ""
                }) else { return "macOS is asking whether Daedalus may look at \(name). Press OK, then ask me again." }
                if !said.isEmpty { return "This is \(said)." }
            }
            return nil   // a browser: the model reads it off the screen
        }
    }

    private static func folder(_ n: String) -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        switch n {
        case "home": return home
        case "applications": return URL(fileURLWithPath: "/Applications")
        case "trash": return home.appendingPathComponent(".Trash")
        case "screenshots": return shots
        default: return home.appendingPathComponent(n.capitalized)
        }
    }
    /// Where macOS saves screenshots.
    private static var shots: URL {
        let p = UserDefaults(suiteName: "com.apple.screencapture")?.string(forKey: "location")
        let u = p.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
        if let u, FileManager.default.fileExists(atPath: u.path) { return u }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop")
    }

    private func screenshot(clipboard: Bool) async -> String? {
        let d = Screen.displayID()
        guard let f = try? await Screen.capture(maxWidth: 8000, quality: 0.97, display: d, region: CGDisplayBounds(d)),
              let png = NSBitmapImageRep(data: f.jpeg)?.representation(using: .png, properties: [:]) else { return nil }
        if clipboard {
            NSPasteboard.general.clearContents()
            return NSPasteboard.general.setData(png, forType: .png) ? "Copied a screenshot." : nil
        }
        let df = DateFormatter(); df.locale = Locale(identifier: "en_US_POSIX"); df.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let u = Self.shots.appendingPathComponent("Screenshot \(df.string(from: Date())).png")
        do { try png.write(to: u, options: .withoutOverwriting) } catch { return "I couldn't save the screenshot." }
        return "Saved a screenshot to \(Self.shots.lastPathComponent)."
    }

    // MARK: Running one

    /// Does it and returns what to say, or nil when it needs the model after all. `.creep` is the agent's (it scrolls).
    public func run(_ c: SystemCommand) async -> String? {
        switch c {
        case .level(let l, let change): return level(l, change)
        case .mute(let m):
            let d = Self.outputDevice, ok = Self.set(d, Self.address(kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput), UInt32(m ? 1 : 0))
            return ok ? (m ? "Muted." : "Sound is on, at \(volume ?? 0)%.") : "\(Self.name(d)) can't be muted from the Mac."
        case .toggle(let s, let on): return await toggle(s, on)
        case .output(let n):
            let list = Self.outputs()
            guard let i = Self.pick(n, from: list.map { ($0.name, $0.transport == kAudioDeviceTransportTypeBuiltIn, [kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE].contains($0.transport),
                                                          [kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort].contains($0.transport)) }) else {
                return "I can't find \(n). I see: \(list.map(\.name).joined(separator: ", "))."
            }
            _ = Self.set(AudioObjectID(kAudioObjectSystemObject), Self.address(kAudioHardwarePropertyDefaultOutputDevice), list[i].id)
            usleep(150_000)
            return Self.outputDevice == list[i].id ? "Sound now plays through \(list[i].name)." : "\(list[i].name) didn't take over the sound."
        case .media(let m):
            guard let send = Self.symbol(Self.hidden("MediaRemote"), "MRMediaRemoteSendCommand", (@convention(c) (Int32, CFDictionary?) -> Bool).self), send(Int32(m.rawValue), nil) else { return nil }
            return [.play: "Playing.", .pause: "Paused.", .next: "Next one.", .previous: "Went back one."][m]
        case .place(let p, let app): return await place(p, app, screen: nil)
        case .toScreen(let s, let app): return await place(.center, app, screen: s)
        case .fixDock: return await fixDock()
        case .hideOthers:
            guard let front = InputDriver.appInFront() else { return nil }
            let others = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && $0 != front && $0.processIdentifier != getpid() && !$0.isHidden }
            others.forEach { $0.hide() }
            hiddenApps = others
            return "Hid everything except \(front.localizedName ?? "this")."
        case .unhide:
            guard !hiddenApps.isEmpty else { return nil }
            hiddenApps.forEach { $0.unhide() }; hiddenApps = []
            return "Brought everything back."
        case .missionControl(let want):
            guard let f = Self.symbol("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", "CoreDockSendNotification", (@convention(c) (CFString, Int32) -> Int32).self) else { return nil }
            let open = Self.missionControlOpen
            if let want, let open, want == open { return "Mission Control is already \(open ? "open" : "closed")." }
            guard f("com.apple.expose.awake" as CFString, 0) == 0 else { return nil }   // the same signal opens and closes it
            return want ?? !(open ?? false) ? "Opened Mission Control." : "Closed Mission Control."
        case .showDesktop:
            guard let f = Self.symbol("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", "CoreDockSendNotification", (@convention(c) (CFString, Int32) -> Int32).self) else { return nil }
            _ = f("com.apple.showdesktop.awake" as CFString, 0)
            return "Here's the desktop. Say it again to bring the windows back."
        case .fact(let f): return await fact(f)
        case .answer(let s): return s
        case .timer(let s, let label): return addTimer(s, label)
        case .cancelTimers:
            let n = lock.withLock { () -> Int in let n = timers.count; timers.forEach { $0.work.cancel() }; timers = []; return n }
            return n == 0 ? "No timers are running." : n == 1 ? "Timer canceled." : "Canceled \(n) timers."
        case .timersLeft:
            let t = lock.withLock { timers.sorted { $0.end < $1.end } }
            return t.isEmpty ? "No timers are running." : t.map { SystemCommand.duration(max(1, Int($0.end.timeIntervalSinceNow.rounded()))) + " left" + ($0.label.map { " to \($0)" } ?? "") }.joined(separator: ", ") + "."
        case .screenshot(let clip): return await screenshot(clipboard: clip)
        case .lock:
            guard let f = Self.symbol(Self.hidden("login"), "SACLockScreenImmediate", (@convention(c) () -> Int32).self) else { return nil }
            return f() == 0 ? "Locked." : nil
        case .displayOff: Self.run("/usr/bin/pmset", ["displaysleepnow"]); return "Screen off."
        case .sleep:
            await beforeSleep?()
            Self.run("/usr/bin/pmset", ["sleepnow"]); return "Going to sleep."
        case .awake(let s): return stayAwake(s)
        case .allowSleep: letSleep(); return "Your Mac can sleep again."
        case .folder(let n):
            guard let u = Self.folder(n), FileManager.default.fileExists(atPath: u.path) else { return nil }
            NSWorkspace.shared.open(u, configuration: .init(), completionHandler: nil)   // not waiting: Finder can take seconds to answer
            return "Opened \(n.capitalized)."
        case .creep, .creepSpeed: return nil
        }
    }
}

extension CGRect { var area: CGFloat { isNull ? 0 : width * height } }
