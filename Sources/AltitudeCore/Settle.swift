import AppKit
import ApplicationServices
import ImageIO
import ScreenCaptureKit

/// Decides when the screen is ready for the next look, from small pictures taken every ~0.15 s after the actions.
/// A still picture isn't enough: the old page stays up, unmoving, until a new one arrives. So while the browser says
/// it's loading, this waits; and tiny changes (a blinking cursor, a spinner) don't count as movement.
public struct Settle: Sendable {
    /// Percent of the picture that must clearly differ to count as a change.
    static let tiny = 0.3
    /// A page that has shown up and stayed still this long is used even if something (ads, trackers) is still loading.
    static let shownFor = 1.2
    static let cap = 2.5, loadingCap = 5.0
    /// A web app (Maps) changes its address at once and fetches the rest without saying so: the picture must have changed and
    /// stayed still this long. Also the stillness asked for when the model said to wait.
    static let quiet = 0.5, quietAfterAction = 0.8
    /// The browser says it's done, but something keeps moving (a video, an advert): no longer than this.
    static let movingAfterLoad = 1.2

    private var first: [UInt8]?, last: [UInt8]?
    private var lastMove = 0.0, moved = false
    /// After a click or Return in a browser: how long a still, not-loading screen isn't believed yet. Safari took over
    /// 0.6 s to begin loading an address typed in a new tab, and the look came before anything had happened.
    private let patience: Double
    private var began: Double?, sawLoading = false, ended: Double?
    /// A wait the model asked for: at most this long, less if something changes and then stays still for `still`.
    private let hold: Double?, still: Double
    public private(set) var reason = ""
    public var why: String { reason + (began.map { String(format: ", began at %.2fs", $0) } ?? "") }

    /// `before`: the screen before the last action (or as the model saw it), to tell whether anything has changed.
    public init(patience: Double = 0, before: [UInt8]? = nil, hold: Double? = nil, alone: Bool = false) {
        self.patience = patience; self.hold = hold; first = before
        still = alone ? Self.quiet : Self.quietAfterAction
    }

    /// Return can take a moment to start anything; a click is quicker; typing and scrolling don't go anywhere.
    public static func patience(after a: [String: Any]?) -> Double {
        guard let a else { return 0 }
        if let k = a["key"] as? String, ["return", "enter"].contains(k.lowercased()) { return 1.2 }
        if a["open"] != nil { return 1.2 }
        return a["click"] != nil || a["press"] != nil || a["next"] != nil || a["double"] != nil ? 0.8 : 0
    }

    /// Percent of pixels that clearly differ; 100 if the pictures can't be compared.
    public static func changed(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 100 }
        var n = 0
        a.withUnsafeBufferPointer { a in b.withUnsafeBufferPointer { b in
            for i in 0..<a.count where abs(Int(a[i]) - Int(b[i])) > 24 { n += 1 }
        } }
        return 100 * Double(n) / Double(a.count)
    }

    /// One more picture, `t` seconds after the actions. `loading`: what the browser says, nil if unknown or not a browser.
    /// `arrived`: the page's address isn't the one from before the last action. True: look now.
    public mutating func ready(_ picture: [UInt8], loading: Bool?, arrived: Bool = false, at t: Double) -> Bool {
        if began == nil, loading == true || arrived { began = t }
        if loading == true { sawLoading = true; ended = nil } else if sawLoading, ended == nil { ended = t }
        guard let before = last else {
            if let first, Self.changed(first, picture) > 1 { moved = true }
            first = first ?? picture; last = picture; lastMove = t; return false
        }
        let start = first ?? before
        let same = Self.changed(before, picture) < Self.tiny
        last = picture
        if !same { lastMove = t }
        if !moved, Self.changed(start, picture) > 1 { moved = true }
        if loading == true {
            if moved, t - lastMove >= Self.shownFor { reason = "shown, still loading"; return true }
            if t >= Self.loadingCap { reason = "still loading"; return true }
            return false
        }
        if let hold {
            if t >= hold { reason = "waited"; return true }
            if moved, t - lastMove >= still { reason = "changed"; return true }
            return false
        }
        if let ended, t - ended >= Self.movingAfterLoad { reason = "loaded, still moving"; return true }
        if same, !sawLoading, began != nil, t < 2 {   // only the address changed
            guard moved, t - lastMove >= Self.quiet else { return false }
        }
        if same, began != nil || t >= patience { reason = loading == false ? "loaded" : "still"; return true }
        if t >= Self.cap { reason = "still moving"; return true }
        return false
    }

    /// The address showing in the browser on this display, read just before the last action: "" if no page shows (a new tab).
    /// Nil: not a browser, or it didn't answer.
    public static func address(display: CGDirectDisplayID) async -> String? {
        guard let pid = InputDriver.appShowing(in: CGDisplayBounds(display)), isBrowser(pid) else { return nil }
        return await Agent.within(0.15) { UIElements.toolbarState(app: pid).url ?? "" }
    }

    /// Whether the page now is another one than before the last action. Without an address from before there's no telling: taking that for
    /// "another one" made every menu pick, shortcut and scroll in a browser wait 2 s for a page that wasn't coming.
    public static func arrived(from: String?, now: String?) -> Bool {
        guard let from, let now else { return false }
        return from != now
    }

    static func isBrowser(_ pid: pid_t) -> Bool {
        NSRunningApplication(processIdentifier: pid)?.bundleIdentifier.map(UIElements.browsers.contains) ?? false
    }

    /// Waits until the display is ready. Returns why it stopped waiting.
    /// `from`: the address before the last action, nil if it wasn't read; `patience`: see `patience(after:)`.
    public static func wait(display: CGDirectDisplayID, from: String? = nil, before: [UInt8]? = nil, patience: Double = 0, hold: Double? = nil, alone: Bool = false) async throws -> String {
        let start = Date(), area = CGDisplayBounds(display)
        let pid = InputDriver.appShowing(in: area)
        let browser = pid.map(isBrowser) ?? false
        var s = Settle(patience: browser ? patience : 0, before: before, hold: hold, alone: alone), loading: Bool?, address = from
        while true {
            let reading = browser ? Task.detached { let s = UIElements.toolbarState(app: pid!); return (s.loading, s.url) } : nil
            guard let picture = try? await Screen.small(display: display) else { return "no picture" }
            // A browser too busy to answer in time is taken to be doing what it last said.
            // The page vanishing from its window is the moment between two pages (seen in Zen).
            if let reading, let now = await Agent.within(0.25, { await reading.value }) {
                loading = now.0 ?? (loading == nil ? nil : true)
                if let u = now.1 { address = u }
            }
            try Task.checkCancellation()
            if s.ready(picture, loading: loading, arrived: arrived(from: from, now: address), at: Date().timeIntervalSince(start)) { return s.why }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }
}

extension Screen {
    /// The display as a small gray picture without its menu bar, whose icons change all the time.
    static func small(display id: CGDirectDisplayID, width: Int = 480) async throws -> [UInt8] {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == id }) ?? content.displays.first else { throw ProviderError(message: "no display to capture") }
        let me = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        let cfg = SCStreamConfiguration(), scale = Double(width) / Double(display.width)
        cfg.width = width; cfg.height = Int(Double(display.height) * scale); cfg.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(display: display, excludingApplications: me, exceptingWindows: []), configuration: cfg)
        return gray(image, skip: Int((40 * scale).rounded(.up)))
    }

    /// The same from a screenshot the model was given (the whole display).
    static func small(jpeg: Data, width: Int = 480) -> [UInt8]? {
        guard let src = CGImageSourceCreateWithData(jpeg as CFData, nil), let im = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        let display = CGDisplayBounds(CGMainDisplayID()), scale = Double(width) / Double(display.width)
        return gray(im, width: width, height: Int(Double(width) * Double(im.height) / Double(im.width)), skip: Int((40 * scale).rounded(.up)))
    }

    private static func gray(_ image: CGImage, width: Int? = nil, height: Int? = nil, skip: Int) -> [UInt8] {
        let w = width ?? image.width, h = height ?? image.height
        var gray = [UInt8](repeating: 0, count: w * h)
        gray.withUnsafeMutableBytes { b in
            CGContext(data: b.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)?
                .draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return Array(gray.dropFirst(w * skip))
    }
}

extension UIElements {
    static let browsers: Set<String> = ["com.apple.Safari", "app.zen-browser.zen", "org.mozilla.firefox", "com.google.Chrome", "com.brave.Browser",
                                        "com.microsoft.edgemac", "company.thebrowser.Browser", "com.vivaldi.Vivaldi", "com.operasoftware.Opera"]

    /// Whether the front window's page is still loading, from the browser's own Stop/Reload button: it turns to Stop
    /// within ~0.2 s of going somewhere, while the old page still shows (and still calls itself loaded).
    /// Firefox and Zen don't show that button to other apps, but their page's progress says the same: 0.5 at once on the old
    /// page, 0 on the new one, 1 when done. Nil if there's neither.
    public static func pageLoading(app pid: pid_t, limit: Int = 500) -> Bool? {
        toolbarState(app: pid, limit: limit).loading
    }

    /// With every button seen on the way, for `--page-watch`.
    public static func toolbarState(app pid: pid_t, limit: Int = 500) -> (loading: Bool?, buttons: [String], visited: Int, url: String?) {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        guard let w = attr(app, kAXFocusedWindowAttribute) ?? (attr(app, kAXWindowsAttribute) as? [AXUIElement])?.first else { return (nil, [], 0, nil) }
        var queue = [w as! AXUIElement], i = 0, seen: [String] = [], web: AXUIElement?, button: Bool?
        while i < queue.count, i < limit, button == nil || web == nil {
            let el = queue[i]; i += 1
            let role = attr(el, kAXRoleAttribute) as? String
            if role == "AXWebArea" { if web == nil { web = el }; continue }
            if role == "AXButton" {
                let label = [attr(el, kAXTitleAttribute), attr(el, kAXDescriptionAttribute)].compactMap { $0 as? String }.first { !$0.isEmpty } ?? ""
                seen.append(label)
                if let l = loadingButton(label), (attr(el, kAXEnabledAttribute) as? Bool) != false || !l { button = l }
                continue
            }
            queue += (attr(el, kAXChildrenAttribute) as? [AXUIElement]) ?? []
        }
        let url = web.flatMap { attr($0, "AXURL") as? URL }?.absoluteString
        return (button ?? web.flatMap { pageLoading(loaded: attr($0, "AXLoaded") as? Bool, progress: (attr($0, "AXLoadingProgress") as? NSNumber)?.doubleValue) }, seen, i, url)
    }

    /// What the window's web pages say about themselves, for `--page-watch`.
    public static func pageAttributes(app pid: pid_t, limit: Int = 500) -> String {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        enableWebAccessibility(app)
        guard let w = attr(app, kAXFocusedWindowAttribute) ?? (attr(app, kAXWindowsAttribute) as? [AXUIElement])?.first else { return "no window" }
        var queue = [w as! AXUIElement], i = 0, out: [String] = []
        while i < queue.count, i < limit {
            let el = queue[i]; i += 1
            if attr(el, kAXRoleAttribute) as? String == "AXWebArea" {
                let values = ["AXLoaded", "AXLoadingProgress", "AXElementBusy", "AXURL"].map { n in "\(n.dropFirst(2))=\(attr(el, n).map { "\($0)".prefix(60) } ?? "-")" }
                out.append("[\(CFHash(el) % 100_000) \(values.joined(separator: " ")) children=\((attr(el, kAXChildrenAttribute) as? [AnyObject])?.count ?? -1)]")
                continue
            }
            queue += (attr(el, kAXChildrenAttribute) as? [AXUIElement]) ?? []
        }
        return "\((attr(w as! AXUIElement, kAXTitleAttribute) as? String)?.prefix(50) ?? "-") | " + out.joined(separator: " ")
    }

    /// From the page itself, when there's no button to go by.
    public static func pageLoading(loaded: Bool?, progress: Double?) -> Bool? {
        if loaded == false { return true }
        return progress.map { $0 < 1 } ?? loaded.map { !$0 }
    }

    /// "Stop loading this page" / "Stop": loading. "Reload this page" / "Reload": not. Anything else: another button.
    public static func loadingButton(_ label: String) -> Bool? {
        let l = label.lowercased()
        if l == "stop" || l.hasPrefix("stop loading") { return true }
        return l == "reload" || l.hasPrefix("reload ") ? false : nil
    }
}
