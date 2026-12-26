import AppKit
import ApplicationServices

/// A window's contents as text, read through Accessibility: works for windows behind others, without a screenshot or the mouse.
/// Every element keeps its number for as long as it exists, so a number from an earlier look can still be pressed.
public final class AXTree: @unchecked Sendable {
    public static let shared = AXTree()

    public struct Item: @unchecked Sendable {
        public let id: Int, role: String, label: String, value: String, depth: Int
        public let frame: CGRect
        public let disabled: Bool, focused: Bool, selected: Bool
        public var closed = false       // folds out, and hasn't
        let element: AXUIElement
        var limit = 160

        /// One line for a model: `e12 button "Save" disabled`. The "e" keeps numbers apart from names: Calculator has a button called 7.
        public var line: String {
            var s = "e\(id) \(role)"
            if !label.isEmpty { s += " \"\(label)\"" }
            if !value.isEmpty { s += " = \"\(value)\"" }
            if disabled { s += " disabled" }
            if focused { s += " focused" }
            if selected { s += " selected" }
            if closed { s += " closed" }
            return s
        }
    }

    public struct Look: Sendable {
        public var app = "", window = "", items: [Item] = []
        public var windows: [String] = []
        public var cut: String?          // why the list isn't complete
        public var frame = CGRect.null
        public var seconds = 0.0
        public var front = ""            // the app in front at that moment
    }

    private struct Key: Hashable {
        let el: AXUIElement
        static func == (a: Key, b: Key) -> Bool { CFEqual(a.el, b.el) }
        func hash(into h: inout Hasher) { h.combine(CFHash(el)) }
    }
    private let lock = NSLock()
    private var ids: [Key: Int] = [:]
    private var seen: [Int: Item] = [:]
    /// Starts somewhere else at every launch, so a number from before a restart can't mean another element now.
    private var next = Int(Date().timeIntervalSince1970) % 9000 * 100 + 1000

    private func number(_ el: AXUIElement) -> Int {
        lock.withLock {
            if let n = ids[Key(el: el)] { return n }
            if ids.count > 30000 { ids = [:]; seen = [:] }   // long sessions: old numbers are forgotten, never reused
            defer { next += 1 }
            ids[Key(el: el)] = next; return next
        }
    }
    func remembered(_ id: Int) -> Item? { lock.withLock { seen[id] } }

    static let roles = UIElements.roles.merging(["AXSecureTextField": "password field", "AXRow": "row", "AXImage": "image", "AXHeading": "heading",
        "AXTabButton": "tab", "AXProgressIndicator": "progress", "AXBusyIndicator": "busy", "AXLevelIndicator": "level", "AXDateField": "date",
        "AXDateTimeArea": "date", "AXTimeField": "time", "AXDockItem": "dock item", "AXMenuBarItem": "menu"]) { a, _ in a }
    static let fields: Set<String> = ["field", "search", "text area", "combo", "date", "time"]

    private static let names = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, "AXPlaceholderValue",
                                kAXPositionAttribute, kAXSizeAttribute, kAXChildrenAttribute, kAXEnabledAttribute, kAXFocusedAttribute, kAXSelectedAttribute, kAXHelpAttribute, "AXExpanded"]

    /// The windows Accessibility gives for an app, the one in use first.
    static func windows(_ pid: pid_t) -> [AXUIElement] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1)
        var out: [AXUIElement] = []
        for k in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] { if let w = UIElements.attr(app, k) { let w = w as! AXUIElement; if !out.contains(where: { CFEqual($0, w) }) { out.append(w) } } }
        for w in (UIElements.attr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? [] where !out.contains(where: { CFEqual($0, w) }) { out.append(w) }
        return out
    }
    static func title(_ w: AXUIElement) -> String { UIElements.attr(w, kAXTitleAttribute) as? String ?? "" }

    /// `window`: part of a window's title; the one in use otherwise. `all`: also what is scrolled out of view.
    public func look(pid: pid_t, window: String? = nil, all: Bool = false, max: Int = 400, budget: Double = 2, textLimit: Int = 160, main: Bool = false, patient: Bool = true) -> Look {
        let t0 = Date(), app = AXUIElementCreateApplication(pid)
        var r = Look()
        r.front = InputDriver.appInFront()?.localizedName ?? ""
        r.app = NSRunningApplication(processIdentifier: pid)?.localizedName ?? "?"
        AXUIElementSetMessagingTimeout(app, 1)
        let fresh = UIElements.ownersWithLock { !UIElements.enabled.contains(pid) }
        UIElements.enableWebAccessibility(app)
        let list = Self.windows(pid)
        r.windows = list.map(Self.title)
        let want = window?.lowercased() ?? ""
        guard let w = want.isEmpty ? list.first : list.first(where: { Self.title($0).lowercased().contains(want) }) else {
            r.cut = list.isEmpty ? "no window here (none open, or it's minimized or on another desktop)" : "no window is called \"\(window ?? "")\""
            return r
        }
        r.window = Self.title(w); r.frame = UIElements.frame(w) ?? .null
        (r.items, r.cut) = walk(w, clip: all ? nil : r.frame, max: max, deadline: t0 + budget, textLimit: textLimit, only: main ? "AXLandmarkMain" : nil)
        guard patient else { r.seconds = Date().timeIntervalSince(t0); return r }
        // A web or Electron app asked for the first time builds its list now: wait until it stops growing.
        let noPage = !r.items.isEmpty && Self.parts(of: w, where: { _ in false }, deadline: Date() + 0.5, role: "AXWebArea").isEmpty
        if fresh || (noPage && UIElements.askAgainForWeb(pid)) {
            let slow = noPage && UIElements.isChromium(pid)
            for _ in 0..<14 {
                Thread.sleep(forTimeInterval: 0.25)
                let again = walk(w, clip: all ? nil : r.frame, max: max, deadline: Date() + budget, textLimit: textLimit, only: main ? "AXLandmarkMain" : nil)
                let same = again.0.count == r.items.count && !(slow && again.0.count < r.windows.count + 25 && Date().timeIntervalSince(t0) < 3.2)
                (r.items, r.cut) = again
                if same { break }
            }
        }
        r.seconds = Date().timeIntervalSince(t0)
        return r
    }

    /// The words of a window, a line each.
    static func lines(_ l: Look) -> [String] {
        var lines: [String] = [], last: AXTree.Item?
        for i in l.items {
            let words = i.value.isEmpty ? i.label : i.label.isEmpty || i.value.hasPrefix(i.label) ? i.value : "\(i.label): \(i.value)"
            if words.isEmpty || lines.last == words { continue }
            if i.closed { lines.append(words + " (closed: more inside)"); last = i; continue }
            if i.selected, i.role != "text" { lines.append(words + " (selected)"); last = i; continue }
            // A paragraph comes in pieces, split at every link: put them back on one line.
            if let p = last, ["text", "link"].contains(p.role), ["text", "link"].contains(i.role), !p.frame.isNull, !i.frame.isNull, i.frame.minY < p.frame.maxY - 3, i.frame.maxY > p.frame.maxY - 8, !lines.isEmpty {
                lines[lines.count - 1] += (words.first.map { ",.;:)!?'’]".contains($0) } == true || lines.last!.hasSuffix("(") || lines.last!.hasSuffix("[") ? "" : " ") + words
            } else { lines.append(words) }
            last = i
        }
        return lines
    }

    /// Everything under `root` a person could read or use, in reading order.
    func walk(_ root: AXUIElement, clip: CGRect?, max: Int, deadline: Date, textLimit: Int, includeRoot: Bool = false, only: String? = nil) -> ([Item], String?) {
        var main: [AXUIElement] = []
        var out: [Item] = [], cut: String?, visited = 0
        func visit(_ el: AXUIElement, _ depth: Int, _ clip: CGRect?, _ parentLabel: String) {
            if cut != nil { return }
            if out.count >= max { cut = "only the first \(max)"; return }
            if Date() > deadline { cut = "stopped after \(visited) elements: it answers slowly"; return }
            visited += 1
            var values: CFArray?
            var v: [AnyObject] = []
            if AXUIElementCopyMultipleAttributeValues(el, Self.names as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &values) == .success, let all = values as? [AnyObject], all.count == Self.names.count { v = all }
            else {   // some (Numbers' tables) refuse to be asked everything at once
                guard UIElements.attr(el, kAXRoleAttribute) != nil else { return }
                v = Self.names.map { UIElements.attr(el, $0) ?? NSNull() }
            }
            func str(_ i: Int) -> String? { (v[i] as? String).flatMap { let t = $0.trimmingCharacters(in: .whitespacesAndNewlines); return t.isEmpty ? nil : t } }
            let role = str(0) ?? "", sub = str(1) ?? ""
            var f = CGRect.null
            if CFGetTypeID(v[6]) == AXValueGetTypeID(), CFGetTypeID(v[7]) == AXValueGetTypeID() {
                var p = CGPoint.zero, s = CGSize.zero
                if AXValueGetValue(v[6] as! AXValue, .cgPoint, &p), AXValueGetValue(v[7] as! AXValue, .cgSize, &s) { f = UIElements.real(CGRect(origin: p, size: s)) ?? .null }
            }
            if let only, sub == only { main.append(el); return }
            if let clip, !f.isNull, f.width > 0, f.height > 0, depth > 0, !f.intersects(clip) { return }
            // Scrolled-out rows still overlap the window, not the scroll area they're in.
            var inner = clip
            if let c = clip, role == "AXScrollArea" || role == "AXWebArea", !f.isNull, f.width > 0 { inner = c.intersection(f) }

            let secret = role == "AXSecureTextField" || sub == "AXSecureTextField"
            let text = role == "AXStaticText"
            let kind = secret ? "password field" : sub == "AXSearchField" ? "search" : sub == "AXTabButton" ? "tab" : sub == "AXSwitch" ? "switch"
                : text ? "text" : role == "AXWindow" ? nil : Self.roles[role]
            var label = ""
            if let kind, depth > 0 || includeRoot {
                var value = ""
                if text { label = str(4) ?? str(2) ?? str(3) ?? "" }
                else {
                    label = str(2) ?? str(3) ?? ""
                    if Self.fields.contains(kind) { value = str(4) ?? ""; if label.isEmpty { label = str(5) ?? str(12) ?? "" } }
                    else if kind == "password field" { value = str(4) == nil ? "" : "(filled in)" }
                    else if ["checkbox", "switch", "option"].contains(kind) { value = (v[4] as? NSNumber).map { ["off", "on", "mixed"][Swift.min(2, Swift.max(0, $0.intValue))] } ?? "" }
                    else if let n = v[4] as? NSNumber, ["slider", "progress", "level", "stepper"].contains(kind) { value = "\(n)" }
                    else if kind == "popup" || kind == "heading" { value = str(4) ?? ""; if label.isEmpty { label = value; value = "" } }
                    if kind == "popup", let t = UIElements.attr(el, "AXTitleUIElement"), let name = UIElements.attr(t as! AXUIElement, kAXValueAttribute) as? String ?? UIElements.attr(t as! AXUIElement, kAXTitleAttribute) as? String, !name.isEmpty, name != label {
                        if value.isEmpty { value = label }; label = name   // named by the text beside it
                    }
                    if kind == "row" { label = Self.rowText(el) }
                    if label.isEmpty, ["button", "link", "row", "menu", "checkbox", "tab"].contains(kind) { label = UIElements.childText(el) }
                    if label.isEmpty { label = str(12) ?? "" }
                }
                func short(_ s: String) -> String {
                    // Icon fonts draw their pictures with private characters: noise in a list.
                    let s = s.unicodeScalars.contains(where: { (0xE000...0xF8FF).contains($0.value) && $0.value != 0xF8FF }) ? String(String.UnicodeScalarView(s.unicodeScalars.filter { !(0xE000...0xF8FE).contains($0.value) })).trimmingCharacters(in: CharacterSet(charactersIn: " ·")) : s
                    let t = textLimit > 10_000 ? s : s.replacingOccurrences(of: "\n", with: " ⏎ "); return t.count > textLimit ? t.prefix(textLimit) + "…(\(t.count) characters)" : t }
                label = short(label); value = short(value)
                // The text inside a button or link repeats its name; pictures without a name say nothing.
                let repeats = text && !parentLabel.isEmpty && (parentLabel.hasPrefix(label.prefix(60)) || parentLabel.contains(" · ") && " · \(parentLabel) · ".contains(" · \(label) · "))
                let empty = label.isEmpty && value.isEmpty && !Self.fields.contains(kind) && kind != "password field"
                // A table's cells are fields too: the row already says what they hold. One being edited is listed.
                let fixed = kind == "field" && label.isEmpty && !value.isEmpty && (v[10] as? Bool) != true && " · \(parentLabel) · ".contains(" · \(value) · ")
                if !repeats, !empty, !fixed {
                    var item = Item(id: number(el), role: kind, label: label, value: value, depth: depth, frame: f,
                                    disabled: (v[9] as? Bool) == false && !text && kind != "row", focused: (v[10] as? Bool) == true && !text, selected: (v[11] as? Bool) == true, element: el, limit: textLimit)
                    item.closed = UIElements.closed(kind, expanded: v[13], value: v[4]) && UIElements.foldsOut(el, kind)
                    lock.withLock { seen[item.id] = item }
                    out.append(item)
                }
            }
            guard depth < 60, let kids = v[8] as? [AXUIElement] else { return }
            for k in kids { visit(k, depth + 1, inner, label.isEmpty ? parentLabel : label) }
        }
        visit(root, 0, clip, "")
        // Only a page's own contents, not the menus around it.
        if only != nil, !main.isEmpty { out = []; cut = nil; let parts = main; for m in parts { let (o, c) = walk(m, clip: clip, max: max, deadline: deadline, textLimit: textLimit, includeRoot: true); out += o; cut = cut ?? c } }
        return (out, cut)
    }

    /// A list or table row as one line, its name first: "one.txt · Today at 14:37 · 6 bytes · Plain Text".
    static func rowText(_ row: AXUIElement) -> String {
        // A spreadsheet (Numbers): "Row 2: B 1 · C 2 · D 45, Formula result". Its cells hold their value as a description.
        if let d = [kAXDescriptionAttribute, kAXValueAttribute, kAXTitleAttribute].lazy.compactMap({ UIElements.attr(row, $0) as? String }).first(where: { $0.hasPrefix("Row ") }) {
            let cells = ((UIElements.attr(row, kAXChildrenAttribute) as? [AXUIElement]) ?? []).prefix(60).enumerated().compactMap { i, c -> String? in
                var t = (UIElements.attr(c, kAXValueAttribute) as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (UIElements.attr(c, kAXTitleAttribute) as? String).flatMap { $0.isEmpty ? nil : $0 } ?? UIElements.attr(c, kAXDescriptionAttribute) as? String ?? ""
                for h in ["Column header cell", "Row header cell"] { t = t.replacingOccurrences(of: ", " + h, with: "").replacingOccurrences(of: h, with: "") }
                t = t.trimmingCharacters(in: CharacterSet(charactersIn: ", "))
                let column = i < 26 ? String(UnicodeScalar(UInt8(65 + i))) : "A" + String(UnicodeScalar(UInt8(65 + (i - 26) % 26)))
                return t.isEmpty ? nil : "\(column) \(t)"
            }
            return cells.isEmpty ? "" : d + ": " + cells.joined(separator: " · ")
        }
        var queue = [row], i = 0, names: [String] = [], rest: [String] = []
        while i < queue.count, i < 60, names.count + rest.count < 14 {
            let e = queue[i]; i += 1
            let role = UIElements.attr(e, kAXRoleAttribute) as? String ?? ""
            if i > 1, role == "AXRow" { continue }   // rows folded out below this one
            if role == "AXStaticText" || role == "AXTextField" || role == "AXCell", let t = (UIElements.attr(e, kAXValueAttribute) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty, t != "--" {
                if role == "AXTextField" { names.append(t) } else { rest.append(t) }
            }
            queue += (UIElements.attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? []
        }
        return (names + rest).joined(separator: " · ")
    }

    /// The parts of a window with this subrole, not looking inside a match. For macOS's own notification banners.
    static func parts(of root: AXUIElement, where test: (String) -> Bool, deadline: Date, role: String? = nil) -> [AXUIElement] {
        var queue = [root], i = 0, out: [AXUIElement] = []
        while i < queue.count, i < 600, Date() < deadline {
            let e = queue[i]; i += 1
            if let role { if UIElements.attr(e, kAXRoleAttribute) as? String == role { return [e] } }
            else if test(UIElements.attr(e, kAXSubroleAttribute) as? String ?? "") { out.append(e); continue }
            queue += (UIElements.attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? []
        }
        return out
    }

    /// Roles and names as Accessibility gives them, for finding out why something isn't listed.
    static func raw(_ root: AXUIElement, limit: Int = 400) -> String {
        var out: [String] = []
        func visit(_ e: AXUIElement, _ depth: Int) {
            guard out.count < limit, depth < 40 else { return }
            func s(_ k: String) -> String { (UIElements.attr(e, k) as? String).map { String($0.prefix(60)).replacingOccurrences(of: "\n", with: " ") } ?? "" }
            out.append(String(repeating: " ", count: depth) + [s(kAXRoleAttribute), s(kAXSubroleAttribute)].filter { !$0.isEmpty }.joined(separator: " | ") + [("title", kAXTitleAttribute), ("description", kAXDescriptionAttribute), ("value", kAXValueAttribute)].map { n, k in s(k).isEmpty ? "" : " | \(n): \(s(k))" }.joined()
                + (UIElements.frame(e).map { " @\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height))" } ?? " no frame"))
            for k in (UIElements.attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] { visit(k, depth + 1) }
        }
        visit(root, 0)
        return out.joined(separator: "\n")
    }

    /// What a name refers to in this look: exact, then the start, then anywhere. Controls win over plain text.
    public static func pick(_ name: String, in items: [Item]) -> [Item] {
        let want = PlanAhead.norm(name)
        guard !want.isEmpty else { return [] }
        var tries = 0
        for test in [{ $0 == want }, { $0.hasPrefix(want + " · ") }, { $0.hasPrefix(want) }, { $0.contains(want) }] as [(String) -> Bool] {
            let hits = items.filter { test(PlanAhead.norm($0.label)) }
            tries += 1
            if hits.isEmpty { if want.count < 3, tries == 2 { return [] }; continue }   // "7" isn't "7871-1b7a.pdf"
            let controls = hits.filter { $0.role != "text" && $0.role != "heading" && $0.role != "image" }
            return controls.isEmpty ? hits : controls
        }
        // A text box known only by what's in it (Keynote: "Presentation Title").
        return items.filter { fields.contains($0.role) && PlanAhead.norm($0.value) == want }
    }

    /// The unnamed control right after its caption: Zen lists a dropdown only by its current choice.
    static func captioned(_ name: String, in items: [Item]) -> [Item] {
        let want = PlanAhead.norm(name).trimmingCharacters(in: CharacterSet(charactersIn: ": "))
        return zip(items, items.dropFirst()).filter { a, b in
            a.role == "text" && PlanAhead.norm(a.label).trimmingCharacters(in: CharacterSet(charactersIn: ": ")) == want && (b.role == "popup" || b.role == "slider" || b.role == "stepper" || fields.contains(b.role))
        }.map(\.1)
    }

    public enum Pressed: Sendable { case ok(how: String), click(CGPoint), no(String) }

    /// Presses through Accessibility, without the mouse. `.click`: it has no press of its own, so a real click is needed there.
    func press(_ item: Item, action wanted: String? = nil) -> Pressed {
        let el = item.element
        AXUIElementSetMessagingTimeout(el, 2)
        func actions(_ e: AXUIElement) -> [String] { var a: CFArray?; return AXUIElementCopyActionNames(e, &a) == .success ? (a as? [String]) ?? [] : [] }
        func act(_ e: AXUIElement, _ name: String) -> Bool { let r = AXUIElementPerformAction(e, name as CFString); return r == .success || r == .cannotComplete }
        let own = actions(el)
        if let wanted {
            if own.contains(wanted) { return act(el, wanted) ? .ok(how: wanted) : .no("\(wanted) didn't work") }
            // A list row passes it to what's inside it (Finder: the file's name has the menu), or to what holds it.
            var inside = (UIElements.attr(el, kAXChildrenAttribute) as? [AXUIElement]) ?? [], i = 0
            while i < inside.count, i < 40 {
                if actions(inside[i]).contains(wanted) { return act(inside[i], wanted) ? .ok(how: wanted) : .no("\(wanted) didn't work") }
                inside += (UIElements.attr(inside[i], kAXChildrenAttribute) as? [AXUIElement]) ?? []; i += 1
            }
            var up = el
            for _ in 0..<4 {
                guard let p = UIElements.attr(up, kAXParentAttribute) else { break }
                up = p as! AXUIElement
                if actions(up).contains(wanted) { return act(up, wanted) ? .ok(how: wanted) : .no("\(wanted) didn't work") }
            }
            return .no("it can't do \(wanted), only: \(own.joined(separator: ", "))")
        }
        // Finder's sidebar only goes somewhere when it's clicked; selecting a row there just highlights it.
        if item.role == "row", let list = UIElements.attr(el, kAXParentAttribute), UIElements.attr(list as! AXUIElement, kAXDescriptionAttribute) as? String == "sidebar", let f = UIElements.frame(el), f.width > 0 {
            return .click(CGPoint(x: f.midX, y: f.midY))
        }
        if item.role == "row" {
            if AXUIElementSetAttributeValue(el, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success, (UIElements.attr(el, kAXSelectedAttribute) as? Bool) == true { return .ok(how: "selected") }
        }
        if own.contains(kAXPressAction) { return act(el, kAXPressAction) ? .ok(how: "pressed") : .no("the press was refused") }
        if AXTree.fields.contains(item.role), AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success { return .ok(how: "focused") }
        // The text of a clickable group or list row: press what holds it.
        var up = el
        for _ in 0..<4 {
            guard let p = UIElements.attr(up, kAXParentAttribute) else { break }
            up = p as! AXUIElement
            let role = UIElements.attr(up, kAXRoleAttribute) as? String ?? ""
            if ["AXWindow", "AXScrollArea", "AXWebArea", "AXApplication"].contains(role) { break }
            if role == "AXRow", AXUIElementSetAttributeValue(up, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success, (UIElements.attr(up, kAXSelectedAttribute) as? Bool) == true { return .ok(how: "selected its row") }
            if actions(up).contains(kAXPressAction) { return act(up, kAXPressAction) ? .ok(how: "pressed its container") : .no("the press was refused") }
        }
        guard let f = UIElements.frame(el), f.width > 0 else { return .no("it isn't on screen") }
        return .click(CGPoint(x: f.midX, y: f.midY))
    }

    /// Why a remembered element is no longer what was seen, or nil. Lists reuse their rows for other contents.
    func changed(_ item: Item) -> String? {
        var values: CFArray?
        AXUIElementSetMessagingTimeout(item.element, 1)
        guard AXUIElementCopyMultipleAttributeValues(item.element, [kAXRoleAttribute] as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &values) == .success,
              (values as? [AnyObject])?.first is String else { return "e\(item.id) (\(item.label.prefix(40))) is gone: look again" }
        let (now, _) = walk(item.element, clip: nil, max: 1, deadline: Date() + 1, textLimit: item.limit, includeRoot: true)
        guard let n = now.first, n.id == item.id else { return nil }
        return n.label == item.label ? nil : "e\(item.id) was \"\(item.label.prefix(40))\" and is now \"\(n.label.prefix(40))\": check, then press it again"
    }

    /// Puts text in a field without typing. Returns why not, or nil once it reads back the same.
    func set(_ item: Item, _ text: String) -> String? {
        if item.role == "password field" { return "passwords are typed by the person, never by a program" }
        let el = item.element
        AXUIElementSetMessagingTimeout(el, 2)
        let old = UIElements.attr(el, kAXValueAttribute)
        let new: CFTypeRef = old is NSNumber && !(old is String) ? (Double(text).map { $0 as CFNumber } ?? text as CFString) : text as CFString
        var can: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(el, kAXValueAttribute as CFString, &can) == .success, can.boolValue else { return "its value can't be set directly" }
        // On a web page always focus first: Safari puts the text in whichever field has the focus, not in this one.
        // Elsewhere only when it won't work without, since it can bring the app to the front. The other browsers fill the right one
        // unfocused (and Zen can't always focus one while it's in the background).
        var pid: pid_t = 0; AXUIElementGetPid(el, &pid)
        let id = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "", strict = Self.inWebPage(el) && !(id != "com.apple.Safari" && UIElements.browsers.contains(id))
        for focus in strict ? [true] : [false, true] {
            if focus {
                AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                for _ in 0..<10 where (UIElements.attr(el, kAXFocusedAttribute) as? Bool) != true { Thread.sleep(forTimeInterval: 0.03) }
                // Not focused: the text could land in another field, so better none at all.
                if strict, Self.fields.contains(item.role), (UIElements.attr(el, kAXFocusedAttribute) as? Bool) != true { return "it can't be focused: click it and type instead" }
            }
            guard AXUIElementSetAttributeValue(el, kAXValueAttribute as CFString, new) == .success else { if focus { return "it refused the new value" }; continue }
            for _ in 0..<8 {
                let now = UIElements.attr(el, kAXValueAttribute)
                if let s = now as? String, s.trimmingCharacters(in: .whitespacesAndNewlines) == text.trimmingCharacters(in: .whitespacesAndNewlines) { return nil }
                if let n = now as? NSNumber, let d = Double(text), abs(n.doubleValue - d) < 0.01 { return nil }
                Thread.sleep(forTimeInterval: 0.05)
            }
        }
        if let e = step(el, to: Double(text)) { return e.isEmpty ? nil : e }
        return "it took the value but shows \"\((UIElements.attr(el, kAXValueAttribute).map { "\($0)" } ?? "").prefix(80))\""
    }

    static func inWebPage(_ el: AXUIElement) -> Bool {
        var up = el
        for _ in 0..<60 {
            guard let p = UIElements.attr(up, kAXParentAttribute) else { return false }
            up = p as! AXUIElement
            let role = UIElements.attr(up, kAXRoleAttribute) as? String
            if role == "AXWebArea" { return true }
            if role == "AXWindow" || role == "AXApplication" { return false }
        }
        return false
    }

    /// Web sliders and date parts ignore a value but can be stepped up and down. "" when it got there, nil when it can't be stepped.
    private func step(_ el: AXUIElement, to want: Double?) -> String? {
        func now() -> Double? { (UIElements.attr(el, kAXValueAttribute) as? NSNumber)?.doubleValue }
        guard let want, var v = now(), abs(v - want) > 0.0001 else { return nil }
        let up = want > v, name = up ? kAXIncrementAction : kAXDecrementAction, end = Date() + 5
        while Date() < end, up ? v < want : v > want {
            guard AXUIElementPerformAction(el, name as CFString) == .success else { return nil }
            var n = now() ?? v
            for _ in 0..<10 where n == v { Thread.sleep(forTimeInterval: 0.02); n = now() ?? v }
            if n == v { return "it stops at \(v)" }
            if up ? n < v : n > v { return "stepping it went from \(v) to \(n)" }   // it wrapped around
            v = n
        }
        return abs(v - want) < 0.0001 ? "" : "the closest it goes is \(v)"
    }

    /// What two looks at the same window differ in: "+" new, "-" gone, "~" changed.
    public static func difference(_ a: [Item], _ b: [Item], limit: Int = 60) -> [String] {
        let old = Dictionary(a.map { ($0.id, $0) }, uniquingKeysWith: { x, _ in x }), new = Dictionary(b.map { ($0.id, $0) }, uniquingKeysWith: { x, _ in x })
        // Web pages rebuild parts of themselves: the same line under another number isn't a change.
        func bare(_ i: Item) -> String { String(i.line.drop { $0 != " " }) }
        var gone = a.filter { new[$0.id] == nil }, came = b.filter { old[$0.id] == nil }
        let rebuilt = Set(gone.map(bare)).intersection(came.map(bare))
        gone.removeAll { rebuilt.contains(bare($0)) }; came.removeAll { rebuilt.contains(bare($0)) }
        let lines = b.compactMap { i in old[i.id].flatMap { $0.line == i.line ? nil : "~ \(i.line)" } } + came.map { "+ \($0.line)" } + gone.map { "- \($0.line)" }
        return lines.count > limit ? Array(lines.prefix(limit)) + ["…\(lines.count - limit) more changes"] : lines
    }
}
