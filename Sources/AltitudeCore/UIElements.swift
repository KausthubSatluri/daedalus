import AppKit
import ApplicationServices

/// The buttons, links, fields and menu bar icons macOS knows about, with their exact positions, so the model can
/// pick a control by number instead of estimating its position from pixels.
public struct UIElement: Sendable {
    public let role: String      // short: button, link, field, checkbox, tab, menu, menu bar icon...
    public let label: String
    public let frame: CGRect     // global top-left points
    public var center: CGPoint { CGPoint(x: frame.midX, y: frame.midY) }
    public init(role: String, label: String, frame: CGRect) { self.role = role; self.label = label; self.frame = frame }
}

public enum UIElements {
    /// False when something else is on top of the element's center: a tab in a collapsed sidebar, a row under a
    /// popup. Pressing it would click whatever covers it (a hidden Zen tab's press hit Gmail's "More labels").
    public static func isReachable(_ e: UIElement) -> Bool {
        var hit: AXUIElement?
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.3)
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(e.center.x), Float(e.center.y), &hit) == .success,
              let hit, let f = frame(hit) else { return true }   // can't tell: don't block
        let inside = e.frame.insetBy(dx: -3, dy: -3)
        if inside.contains(f) { return true }                                     // a part of it (its text, icon)
        if f.contains(e.frame.insetBy(dx: 1, dy: 1)) && f.width * f.height <= e.frame.width * e.frame.height * 6 { return true }   // its wrapper
        let label = [attr(hit, kAXTitleAttribute), attr(hit, kAXDescriptionAttribute), attr(hit, kAXValueAttribute)].compactMap { $0 as? String }
        if label.contains(where: { !$0.isEmpty && (e.label.hasPrefix($0.prefix(20)) || $0.hasPrefix(e.label.prefix(20))) }) { return true }
        // Drawn by the app itself on one big surface (Chess's pieces): macOS only finds the surface. Not in browsers, where a hidden tab lies under the page.
        var owner: pid_t = 0; AXUIElementGetPid(hit, &owner)
        if label.allSatisfy(\.isEmpty), f.contains(e.frame.insetBy(dx: 1, dy: 1)), ["AXGroup", "AXWindow", "AXUnknown", "AXLayoutArea", "AXOpaqueProviderGroup"].contains(attr(hit, kAXRoleAttribute) as? String ?? ""),
           let b = NSRunningApplication(processIdentifier: owner)?.bundleIdentifier, !browsers.contains(b), !isChromium(owner) { return true }
        // Overlaps it heavily (a sibling layer of the same control): fine. Something else entirely: covered.
        let overlap = f.intersection(e.frame)
        return !overlap.isNull && overlap.width * overlap.height >= 0.6 * min(f.width * f.height, e.frame.width * e.frame.height)
    }

    static let roles: [String: String] = [
        "AXButton": "button", "AXLink": "link", "AXTextField": "field", "AXTextArea": "text area", "AXSearchField": "search",
        "AXCheckBox": "checkbox", "AXRadioButton": "option", "AXPopUpButton": "popup", "AXMenuButton": "menu", "AXComboBox": "combo",
        "AXTab": "tab", "AXMenuItem": "menu item", "AXMenuBarItem": "menu", "AXSlider": "slider", "AXDisclosureTriangle": "disclosure",
        "AXIncrementor": "stepper", "AXColorWell": "color", "AXSwitch": "switch",
    ]
    static let containers: Set<String> = ["AXWindow", "AXGroup", "AXScrollArea", "AXWebArea", "AXSplitGroup", "AXTabGroup", "AXToolbar",
                                          "AXList", "AXOutline", "AXTable", "AXRow", "AXCell", "AXLayoutArea", "AXSheet", "AXDrawer",
                                          "AXBrowser", "AXCollection", "AXSection", "AXLandmark", "AXGenericElement", "AXForm",
                                          "AXHeading", "AXArticle", "AXDocument", "AXSplitter", "AXPopover", "AXMenu", "AXUnknown",
                                          "AXRadioGroup", "AXDialog", "AXApplication", "AXStaticText", "AXImage", "AXListItem"]

    /// Interactive elements of the app in front (its windows on `area`), plus menu bar icons there, nearest the top first.
    /// Stops after `budget` seconds: a huge web page can't stall a step.
    public static func collect(app pid: pid_t?, area: CGRect, maxCount: Int = 70, budget: Double = 0.35) -> [UIElement] {
        let deadline = Date().addingTimeInterval(budget)
        var out: [UIElement] = []
        if let pid {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.3)
            AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.3)   // children don't inherit the app's timeout   // a busy app (a browser building its tree) can't stall the step
            enableWebAccessibility(app)
            var windows: [AXUIElement] = []
            if let focused = attr(app, kAXFocusedWindowAttribute) { windows.append(focused as! AXUIElement) }
            for w in (attr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? [] where !windows.contains(where: { CFEqual($0, w) }) { windows.append(w) }
            for w in windows.prefix(3) {
                guard let f = frame(w), f.intersects(area) else { continue }
                let vis = f.intersection(area)
                // Walk the frontmost web/dialog container first (e.g. a floating link preview or modal over Gmail)
                // so its buttons and links aren't crowded out by the underlying page before the element cap hits.
                for front in frontContainers(in: app, window: w, visible: vis) {
                    walk(front, visible: vis, into: &out, max: maxCount * 2, deadline: deadline)
                    if out.count >= maxCount * 2 || Date() > deadline { break }
                }
                walk(w, visible: vis, into: &out, max: maxCount * 3, deadline: deadline)
                if out.count >= maxCount * 3 || Date() > deadline { break }
            }
        }
        // Dedupe overlapping same-label hits (a link wrapping a button), keep reading order.
        var seen = Set<String>()
        out = out.filter { e in
            let k = "\(e.label)|\(Int(e.frame.midX / 8))|\(Int(e.frame.midY / 8))"
            return seen.insert(k).inserted
        }
        // "More" as a link and as the wide row it stands in: pressing the row clicked its empty middle.
        let named = Set(out.filter { $0.role == "link" || $0.role == "button" }.map(\.label))
        out = out.filter { e in e.role != "row" || !named.contains(e.label) || !out.contains { ($0.role == "link" || $0.role == "button") && $0.label == e.label && e.frame.contains($0.center) } }
        // Controls first; plain text fills what's left, up to 40 (a long page's paragraphs would crowd them out).
        let controls = out.filter { $0.role != "text" }.prefix(maxCount)
        let texts = out.filter { $0.role == "text" }.prefix(min(40, max(0, maxCount + 30 - controls.count)))
        out = Array(controls) + Array(texts)
        out.sort { ($0.frame.minY, $0.frame.minX) < ($1.frame.minY, $1.frame.minX) }
        return out + menuExtras(area: area)
    }

    private static let ownersLock = NSLock()
    static func ownersWithLock<T>(_ work: () -> T) -> T { ownersLock.withLock(work) }
    nonisolated(unsafe) private static var owners: [pid_t] = []
    nonisolated(unsafe) private static var ownersRead = Date.distantPast
    nonisolated(unsafe) private static var ownersBusy = false

    /// Finds which apps have menu bar icons. Any running process can be frozen and take 0.3 s to not answer (two stalled
    /// widgets used to empty the whole list, every step), so all are asked at once, and never while a step waits.
    public static func refreshMenuOwners() {
        guard ownersLock.withLock({ if ownersBusy { return false }; ownersBusy = true; return true }) else { return }
        let apps = NSWorkspace.shared.runningApplications.map(\.processIdentifier)
        let found = NSMutableIndexSet(), lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: apps.count) { i in
            let el = AXUIElementCreateApplication(apps[i])
            AXUIElementSetMessagingTimeout(el, 0.3)
            let t = Date()
            if attr(el, "AXExtrasMenuBar") != nil, Date().timeIntervalSince(t) < 0.25 { lock.withLock { found.add(i) } }
        }
        ownersLock.withLock { owners = apps.indices.filter { found.contains($0) }.map { apps[$0] }; ownersRead = Date(); ownersBusy = false }
    }

    /// Status icons on the right of the menu bar, named by their app (MOS, LinearMouse, Wi-Fi...).
    public static func menuExtras(area: CGRect) -> [UIElement] {
        let (known, read) = ownersLock.withLock { (owners, ownersRead) }
        if Date().timeIntervalSince(read) > 15 { DispatchQueue.global(qos: .utility).async { refreshMenuOwners() } }
        var out: [UIElement] = []
        let deadline = Date() + 0.12
        for pid in known where Date() < deadline {
            guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else { continue }
            let el = AXUIElementCreateApplication(pid)
            guard let bar = attr(el, "AXExtrasMenuBar") else { continue }
            for item in (attr(bar as! AXUIElement, kAXChildrenAttribute) as? [AXUIElement]) ?? [] {
                guard let f = frame(item), f.width > 0, area.contains(CGPoint(x: f.midX, y: f.midY)) else { continue }
                func text(_ e: AXUIElement) -> String? {
                    [attr(e, kAXTitleAttribute), attr(e, kAXDescriptionAttribute), attr(e, kAXHelpAttribute)].compactMap { $0 as? String }.first { !$0.isEmpty }
                }
                let name = app.localizedName ?? "?"
                // macOS's own icons (Control Center, Clock) are unnamed wrappers: the name is on the item inside.
                if text(item) == nil, let inner = (attr(item, kAXChildrenAttribute) as? [AXUIElement])?.first(where: { text($0) != nil }), let label = text(inner) {
                    out.append(UIElement(role: "menu bar icon", label: label, frame: frame(inner) ?? f)); continue
                }
                out.append(UIElement(role: "menu bar icon", label: text(item).map { $0 == name ? name : "\(name): \($0)" } ?? name, frame: f))
            }
        }
        return out.sorted { $0.frame.minX < $1.frame.minX }
    }

    /// Chromium and Electron apps only build their web accessibility tree when asked; Firefox/Zen when an assistive
    /// app shows up. Cheap to set every time.
    nonisolated(unsafe) static var enabled = Set<pid_t>()
    static func enableWebAccessibility(_ app: AXUIElement) {
        // Once per app: setting it again on every step may make the browser rebuild its tree (slow lists).
        var pid: pid_t = 0; AXUIElementGetPid(app, &pid)
        guard ownersLock.withLock({ enabled.insert(pid).inserted }) else { return }   // two reads at once crashed it
        askForWeb(app)
    }
    private static func askForWeb(_ app: AXUIElement) {
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
    }

    nonisolated(unsafe) private static var chromium: [pid_t: Bool] = [:], askedAgain: [pid_t: Date] = [:]
    static func isChromium(_ pid: pid_t) -> Bool {
        if let known = ownersLock.withLock({ chromium[pid] }) { return known }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: (NSRunningApplication(processIdentifier: pid)?.bundleURL?.path ?? "") + "/Contents/Frameworks")) ?? []
        let is_ = names.contains { $0.hasPrefix("Electron Framework") || $0.hasSuffix("Browser Framework.framework") || $0.contains("Chrome Framework") || $0.contains("Chromium Framework") || $0.contains("Edge Framework") }
        ownersLock.withLock { chromium[pid] = is_ }
        return is_
    }
    /// Asks a Chromium or Electron app again when its page isn't listed: one still starting up loses the first request, and Chrome and
    /// VS Code then stayed unreadable for good. At most every 3 s. True if it was asked.
    static func askAgainForWeb(_ pid: pid_t) -> Bool {
        let is_ = isChromium(pid)
        let ask = ownersLock.withLock { () -> Bool in
            guard is_, Date().timeIntervalSince(askedAgain[pid] ?? .distantPast) > 3 else { return false }
            askedAgain[pid] = Date(); return true
        }
        if ask {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 1)
            AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanFalse)
            askForWeb(app)
        }
        return ask
    }

    /// Finds the topmost interactive container (a floating preview's AXWebArea, modal AXDialog, AXSheet, or AXPopover)
    /// by hit-testing the window's visible center and checking the focused element.
    static func frontContainers(in app: AXUIElement, window: AXUIElement, visible: CGRect) -> [AXUIElement] {
        var seeds: [AXUIElement] = []
        let probePoints = [
            CGPoint(x: visible.midX, y: visible.midY),
            CGPoint(x: visible.midX, y: visible.minY + visible.height * 0.35),
        ]
        for p in probePoints {
            var hit: AXUIElement?
            if AXUIElementCopyElementAtPosition(app, Float(p.x), Float(p.y), &hit) == .success, let hit {
                seeds.append(hit)
            }
        }
        if let focused = attr(app, kAXFocusedUIElementAttribute) { seeds.append(focused as! AXUIElement) }
        var roots: [AXUIElement] = []
        let targets: Set<String> = ["AXWebArea", "AXDialog", "AXSheet", "AXPopover"]
        for seed in seeds {
            var cur: AXUIElement? = seed
            for _ in 0..<25 {
                guard let el = cur else { break }
                let role = (attr(el, kAXRoleAttribute) as? String) ?? ""
                if role == "AXWindow" || role == "AXApplication" { break }
                if targets.contains(role) {
                    if !roots.contains(where: { CFEqual($0, el) }) { roots.append(el) }
                    break
                }
                cur = attr(el, kAXParentAttribute).map { $0 as! AXUIElement }
            }
        }
        if let sheets = attr(window, "AXSheets") as? [AXUIElement] {
            for s in sheets where !roots.contains(where: { CFEqual($0, s) }) { roots.append(s) }
        }
        return roots
    }

    static func walk(_ root: AXUIElement, visible: CGRect, into out: inout [UIElement], max: Int, deadline: Date) {
        // An open menu reaches past its window ("Scientific" under Calculator's small button): it's clipped by the screen only.
        let screen = CGDisplayBounds(Screen.displayID(at: CGPoint(x: visible.midX, y: visible.midY)))
        var queue: [(AXUIElement, Int, CGRect)] = [(root, 0, visible)]
        var i = 0
        while i < queue.count, out.count < max, Date() < deadline {
            let (el, depth, clip) = queue[i]; i += 1
            let names = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute,
                         "AXPlaceholderValue", kAXPositionAttribute, kAXSizeAttribute, kAXChildrenAttribute, kAXSelectedAttribute, "AXExpanded"] as CFArray
            var values: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(el, names, AXCopyMultipleAttributeOptions(rawValue: 0), &values) == .success,
                  let v = values as? [AnyObject], v.count == 11 else { continue }
            func str(_ x: AnyObject) -> String? { (x as? String).flatMap { $0.isEmpty ? nil : $0 } }
            let role = str(v[0]) ?? "", sub = str(v[1]) ?? ""
            var f = CGRect.null
            if CFGetTypeID(v[6]) == AXValueGetTypeID(), CFGetTypeID(v[7]) == AXValueGetTypeID() {
                var p = CGPoint.zero, s = CGSize.zero
                AXValueGetValue(v[6] as! AXValue, .cgPoint, &p); AXValueGetValue(v[7] as! AXValue, .cgSize, &s)
                f = real(CGRect(origin: p, size: s)) ?? .null
            }
            // Off-screen parts of a long page: skip the branch (its children are off-screen too, mostly).
            let visible = role == "AXMenu" ? screen : clip
            // A container without a height of its own can still hold a whole dialog (Claude's settings: every button in it was missing).
            if !f.isNull, f.width > 0, f.height > 0, depth > 1, !f.intersects(visible) { continue }
            // Short labels (sidebar folders in Obsidian, Finder's file names, web list items) are often plain text
            // in a clickable group, with no button role: list them as "text" so they can be pressed too.
            let shortText = role == "AXStaticText" ? str(v[4]).flatMap { t in t.count >= 2 && t.count <= 40 && !t.contains("\n") ? t : nil } : nil
            let kind = sub == "AXSearchField" ? "search" : sub == "AXTabButton" ? "tab" : role == "AXRow" ? "row" : shortText != nil ? "text" : roles[role]
            if let kind, !f.isNull, f.width >= 4, f.height >= 4, visible.contains(CGPoint(x: f.midX, y: f.midY)) {
                var label = shortText ?? str(v[2]) ?? str(v[3]) ?? ""
                if ["field", "search", "text area", "combo"].contains(kind) {
                    let value = str(v[4]).map { "\"\(String($0.prefix(30)))\"" }
                    let hint = str(v[5]) ?? ""
                    label = [label.isEmpty ? hint : label, value].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " = ")
                } else if label.isEmpty, kind == "checkbox" || kind == "option" || kind == "switch" {
                    label = str(v[4]) ?? ""
                }
                if kind == "slider" {   // sliders are often unnamed; the value says where the knob is
                    if label.isEmpty { label = "unnamed" }
                    if let now = (v[4] as? NSNumber)?.doubleValue, let lo = (attr(el, kAXMinValueAttribute) as? NSNumber)?.doubleValue,
                       let hi = (attr(el, kAXMaxValueAttribute) as? NSNumber)?.doubleValue, hi > lo { label = "\(label.prefix(40)) \(Int((now - lo) / (hi - lo) * 100))%" }
                }
                if label.isEmpty, kind == "link" || kind == "button" || kind == "row" { label = childText(el) }
                label = label.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
                // What's on or chosen: read as text, the default resolution was given as the one in use.
                var state = ""
                if ["checkbox", "option", "switch"].contains(kind), let n = v[4] as? NSNumber { state = [" = \"off\"", " = \"on\"", " = \"mixed\""][Swift.min(2, Swift.max(0, n.intValue))] }
                else if ["row", "tab", "button", "option"].contains(kind), (v[9] as? Bool) == true { state = " = \"selected\"" }
                if state.isEmpty, closed(kind, expanded: v[10], value: v[4]), foldsOut(el, kind) { state = " = \"closed\"" }
                if !label.isEmpty || ["field", "search", "text area"].contains(kind) {
                    out.append(UIElement(role: kind, label: String(label.prefix(50)) + state, frame: f))
                }
                if kind != "menu" && kind != "popup" && kind != "combo" { /* still look inside: links hold buttons */ }
            }
            if depth < 40, let kids = v[8] as? [AXUIElement] {
                for k in kids.prefix(300) { queue.append((k, depth + 1, visible)) }
            }
        }
    }

    /// Selects words in the focused text field, exactly, without the pointer. Returns why not, or nil when they're selected.
    public static func select(_ words: String, occurrence: Int?, in pid: pid_t?) async -> String? {
        guard let pid else { return "no app is in front" }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1)
        guard let f = attr(app, kAXFocusedUIElementAttribute) else { return "no text field has the cursor: click in it first" }
        let field = f as! AXUIElement
        guard let value = attr(field, kAXValueAttribute) as? String, !value.isEmpty else { return "the focused field's text can't be read: zoom in and use arrows with shift" }
        let text = value as NSString
        var found: [NSRange] = []
        for options in [[], [.caseInsensitive]] as [NSString.CompareOptions] where found.isEmpty {
            var from = 0
            while from < text.length {
                let r = text.range(of: words, options: options, range: NSRange(location: from, length: text.length - from))
                if r.location == NSNotFound { break }
                found.append(r); from = r.location + max(1, r.length)
            }
        }
        guard !found.isEmpty else { return "\"\(words.prefix(60))\" isn't in the focused field. It says: \"\(value.prefix(300))\"" }
        if found.count > 1, occurrence == nil { return "that appears \(found.count) times: include more words around it, or give [text, which one]" }
        guard let n = occurrence ?? 1 as Int?, found.indices.contains(n - 1) else { return "there are only \(found.count)" }
        var range = CFRange(location: found[n - 1].location, length: found[n - 1].length)
        let cannot = "this field doesn't allow exact selection: zoom in, or use arrows with shift"
        guard let v = AXValueCreate(.cfRange, &range), AXUIElementSetAttributeValue(field, kAXSelectedTextRangeAttribute as CFString, v) == .success else { return cannot }
        let wanted = text.substring(with: found[n - 1])
        for i in 1...10 {
            try? await Task.sleep(nanoseconds: 60_000_000)
            if attr(field, kAXSelectedTextAttribute) as? String == wanted { return nil }
            if i % 3 == 0 { AXUIElementSetAttributeValue(field, kAXSelectedTextRangeAttribute as CFString, v) }   // a click just before it can land after it
        }
        return cannot
    }

    /// Where the link under a point goes.
    static func link(at p: CGPoint) -> String? {
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(p.x), Float(p.y), &hit) == .success else { return nil }
        for _ in 0..<5 {
            guard let el = hit else { return nil }
            if attr(el, kAXRoleAttribute) as? String == "AXLink" { return (attr(el, "AXURL") as? URL)?.absoluteString }
            hit = attr(el, kAXParentAttribute).map { $0 as! AXUIElement }
        }
        return nil
    }

    /// Picks an item of an open menu. A click there first brought the window behind it forward, which closed the menu.
    static func pressMenuItem(_ e: UIElement, app pid: pid_t) -> Bool {
        guard e.role == "menu item" else { return false }
        for root in [AXUIElementCreateApplication(pid), AXUIElementCreateSystemWide()] {
            var hit: AXUIElement?
            guard AXUIElementCopyElementAtPosition(root, Float(e.center.x), Float(e.center.y), &hit) == .success else { continue }
            for _ in 0..<4 {
                guard let el = hit else { break }
                if attr(el, kAXRoleAttribute) as? String == "AXMenuItem" { return AXUIElementPerformAction(el, kAXPressAction as CFString) == .success }
                hit = attr(el, kAXParentAttribute).map { $0 as! AXUIElement }
            }
        }
        return false
    }

    /// Presses the close button of each of an app's windows.
    public static func closeWindows(of pid: pid_t) {
        let app = AXUIElementCreateApplication(pid)
        for w in (attr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? [] {
            if let b = attr(w, kAXCloseButtonAttribute) { AXUIElementPerformAction(b as! AXUIElement, kAXPressAction as CFString) }
        }
    }

    /// Presses an enabled menu item under `menu` in `pid`'s menu bar (case-insensitive).
    public static func pressMenuItem(app pid: pid_t, menu: String, items: [String]) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        guard let barObj = attr(app, kAXMenuBarAttribute) else { return false }
        let bar = barObj as! AXUIElement
        AXUIElementSetMessagingTimeout(bar, 0.5)
        let wantMenu = menu.lowercased()
        let wantItems = items.map { $0.lowercased() }
        for top in (attr(bar, kAXChildrenAttribute) as? [AXUIElement]) ?? [] {
            AXUIElementSetMessagingTimeout(top, 0.5)
            guard (attr(top, kAXTitleAttribute) as? String)?.lowercased() == wantMenu else { continue }
            for sub in (attr(top, kAXChildrenAttribute) as? [AXUIElement]) ?? [] {
                AXUIElementSetMessagingTimeout(sub, 0.5)
                guard (attr(sub, kAXRoleAttribute) as? String) == kAXMenuRole else { continue }
                let menuItems = (attr(sub, kAXChildrenAttribute) as? [AXUIElement]) ?? []
                for want in wantItems {
                    for item in menuItems {
                        AXUIElementSetMessagingTimeout(item, 0.5)
                        guard (attr(item, kAXEnabledAttribute) as? Bool) == true,
                              (attr(item, kAXTitleAttribute) as? String)?.lowercased() == want else { continue }
                        return AXUIElementPerformAction(item, kAXPressAction as CFString) == .success
                    }
                }
            }
        }
        return false
    }

    /// Dev aid: role paths of elements whose text contains `text`.
    public static func find(text: String, app pid: pid_t?) -> String {
        guard let pid else { return "no app" }
        let app = AXUIElementCreateApplication(pid); enableWebAccessibility(app)
        var q: [(AXUIElement, String)] = [(app, "")], i = 0, out = ""
        while i < q.count, i < 30000 {
            let (e, path) = q[i]; i += 1
            let r = attr(e, kAXRoleAttribute) as? String ?? "", sr = attr(e, kAXSubroleAttribute) as? String ?? ""
            let t = [attr(e, kAXValueAttribute), attr(e, kAXTitleAttribute), attr(e, kAXDescriptionAttribute)].compactMap { $0 as? String }.joined(separator: "|")
            let acts = (attr(e, "AXActionNames") as? [String])?.joined(separator: ",") ?? ""
            if t.contains(text) { out += "\(path) -> \(r) \(sr) '\(t.prefix(60))' frame:\(frame(e).map { "\($0)" } ?? "-") \(acts)\n" }
            for k in (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] { q.append((k, String((path + "/" + r.dropFirst(2) + (sr.isEmpty ? "" : "(\(sr.dropFirst(2)))")).suffix(160)))) }
        }
        return out + "visited \(i)\n"
    }

    /// A link or button without its own name: the text inside it.
    static func childText(_ el: AXUIElement) -> String {
        var queue = [el], i = 0
        while i < queue.count, i < 12 {
            let e = queue[i]; i += 1
            if (attr(e, kAXRoleAttribute) as? String) == "AXStaticText", let t = attr(e, kAXValueAttribute) as? String, !t.isEmpty { return t }
            queue += (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? []
        }
        return ""
    }

    /// A row or button that folds out where it stands, and hasn't. Not menus and dropdowns: those are always closed.
    public static func closed(_ kind: String, expanded: AnyObject, value: AnyObject) -> Bool {
        guard ["button", "link", "disclosure", "heading", "row", "tab"].contains(kind) else { return false }
        if CFGetTypeID(expanded) == CFBooleanGetTypeID() { return (expanded as? Bool) == false }
        return kind == "disclosure" && (value as? NSNumber)?.intValue == 0
    }

    /// Claude, Chrome and other Chromium apps say "not expanded" for every button, also one with nothing to fold out: only the real ones name the attribute.
    static func foldsOut(_ el: AXUIElement, _ kind: String) -> Bool {
        if kind == "disclosure" { return true }
        var n: CFArray?
        return AXUIElementCopyAttributeNames(el, &n) == .success && (n as? [String])?.contains("AXExpanded") == true
    }

    static func attr(_ el: AXUIElement, _ name: String) -> AnyObject? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success ? v : nil
    }

    /// Nil for a position that isn't a number, or is beyond any screen: Numbers' tables have those, and turning one into an Int crashes.
    static func real(_ r: CGRect) -> CGRect? {
        [r.origin.x, r.origin.y, r.width, r.height].allSatisfy { $0.isFinite && abs($0) < 1e7 } ? r : nil
    }

    static func frame(_ el: AXUIElement) -> CGRect? {
        guard let p = attr(el, kAXPositionAttribute), let s = attr(el, kAXSizeAttribute),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var o = CGPoint.zero, z = CGSize.zero
        AXValueGetValue(p as! AXValue, .cgPoint, &o); AXValueGetValue(s as! AXValue, .cgSize, &z)
        return real(CGRect(origin: o, size: z))
    }
}
