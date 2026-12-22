import AppKit
import ApplicationServices

/// Plan-ahead: the model names controls it expects to see after its first action, and Daedalus finds each one on screen itself
/// (a few hundredths of a second) instead of asking the model to look again (2-3 s). Anything that doesn't match stops the batch.
public enum PlanAhead {
    /// `ALTITUDE_PLAN_AHEAD=0` gives the old prompt, for timing one against the other with the same build.
    public static let on = ProcessInfo.processInfo.environment["ALTITUDE_PLAN_AHEAD"] != "0"

    static let prompt = """

        {"menu":["Window","Move & Resize","Right"]} picks an item from the front app's menu bar by its names, without opening it: exact and instant, so always prefer it to clicking through menus. If a name is wrong you get the real ones back.
        {"next":"Label"} clicks a button, link, field or tab that is NOT on screen yet but will be after your previous action: Daedalus waits for it to appear, then clicks it. Use its exact visible name; {"next":"Search"} is the search field of the window that just opened. {"expect":"words"} waits until a control, text or window title with those words is on screen, without clicking.
        """
    static let rule = """
        2. Plan ahead: every look at the screen costs the user 2-3 seconds, so when you know the app, send the whole sequence in one reply. Link the parts with "menu", "next" and "expect": each is checked on the real screen, and if one doesn't match, the rest is not run and you get a new screenshot. Example: {"key":"cmd+n"},{"expect":"Untitled"},{"type":"Hello"}. After the screen changes never use "press" numbers or x,y from this screenshot. Stop and look only when you must read something, choose between results, don't know the names, or are about to close, delete, send or pay. With done=true, end on an "expect" if the result could fail.
        Typing beats pressing on-screen keys one by one (Calculator: type 18*64 and return). No "wait" before type, next, expect or read: they wait by themselves.
        Daedalus checks these itself and tells you when one fails: press, next, menu, expect, select, open, quit, new, and scroll to words. So don't look again only to confirm one: if it completes the request, set done=true in that same reply. If you can work out what will show (the result of a sum, a window's title, the month you go to), end with {"expect":"that"} and done=true instead of looking.
        """

    /// A listed label without its value: fields are listed as: name = "value".
    static func name(_ label: String) -> String { (label.range(of: " = \"").map { String(label[..<$0.lowerBound]) } ?? label).trimmingCharacters(in: .whitespaces) }

    static func norm(_ s: String) -> String {
        var t = s.lowercased().replacingOccurrences(of: "…", with: "").replacingOccurrences(of: "...", with: "")
        if let r = t.range(of: " = \"") { t = String(t[..<r.lowerBound]) }   // fields are listed as: name = "value"
        return t.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Buttons with consequences are never pressed unseen: the model must look at the screen first.
    public static func mustLookFirst(_ label: String) -> Bool {
        let words = Set(norm(label).split { !$0.isLetter }.map(String.init))
        return !words.isDisjoint(with: ["send", "pay", "buy", "purchase", "checkout", "submit", "post", "publish", "delete", "erase", "trash",
                                        "discard", "remove", "reset", "uninstall", "overwrite", "replace"])
            || ["sign out", "log out", "place order", "don't save", "don’t save", "shut down", "restart"].contains { norm(label).contains($0) }
    }

    /// The step that commits what came before it: Book, Submit, Send, Pay, or a shortcut that sends.
    public static func commits(_ action: [String: Any], label: String?, role: String?) -> Bool {
        if let k = (action["key"] as? String)?.lowercased().replacingOccurrences(of: " ", with: "") {
            return ["cmd+return", "cmd+enter", "command+return", "command+enter", "cmd+shift+d", "command+shift+d"].contains(k)
        }
        guard let label, role == nil || ["button", "link", "menu item"].contains(role!) else { return false }
        return mustLookFirst(label) || !Set(norm(label).split { !$0.isLetter }.map(String.init)).isDisjoint(with: ["book", "reserve", "order", "confirm", "register", "transfer"])
            || norm(label).contains("sign up")
    }

    public static func key(_ e: UIElement) -> String { "\(e.role)|\(norm(e.label))|\(Int(e.frame.midX / 8))|\(Int(e.frame.midY / 8))" }

    public enum Pick { case none, several(Int), one(UIElement, new: Bool) }

    /// The one control with this name. What appeared since the last action wins over what was already there ("Right" in a new popover).
    public static func pick(_ label: String, in now: [UIElement], known: Set<String>) -> Pick {
        let want = norm(label)
        guard !want.isEmpty else { return .none }
        var hits = now.filter { norm($0.label) == want }
        if hits.isEmpty, want.count >= 4 { hits = now.filter { norm($0.label).hasPrefix(want) } }
        // Search fields often have no name: "Search" is the one there is.
        if hits.isEmpty, ["search", "search field", "search bar", "search box"].contains(want) { hits = now.filter { $0.role == "search" } }
        guard !hits.isEmpty else { return .none }
        let fresh = hits.filter { !known.contains(key($0)) }
        if !fresh.isEmpty { hits = fresh }
        let controls = hits.filter { $0.role != "text" }   // a button and the text inside it
        if !controls.isEmpty { hits = controls }
        let exact = hits.filter { $0.role != "row" }   // a link and the wide row it stands in: the row's middle is empty
        if !exact.isEmpty { hits = exact }
        var distinct: [UIElement] = []
        for e in hits where !distinct.contains(where: { $0.frame.insetBy(dx: -3, dy: -3).contains(e.center) || e.frame.insetBy(dx: -3, dy: -3).contains($0.center) }) { distinct.append(e) }
        return distinct.count == 1 ? .one(distinct[0], new: !fresh.isEmpty) : .several(distinct.count)
    }

    public enum Seen { case no, old, new }
    /// Whether these words are on screen, and whether they only just appeared: an "Untitled" that was already open isn't the new one.
    public static func seen(_ words: String, titles: [String], elements: [UIElement], known: Set<String>) -> Seen {
        let want = norm(words)
        guard !want.isEmpty else { return .no }
        // Calculator tells macOS its result in words: "eleven point five two".
        let spelt = Double(want.replacingOccurrences(of: ",", with: "")).flatMap { NumberFormatter.localizedString(from: NSNumber(value: $0), number: .spellOut) as String? } ?? want
        let keys = titles.filter { norm($0).contains(want) }.map(titleKey) + elements.filter { let l = $0.label.lowercased(); return l.contains(want) || l == spelt }.map(key)
        return keys.isEmpty ? .no : keys.contains { !known.contains($0) } ? .new : .old
    }
    public static func titleKey(_ t: String) -> String { "title|" + norm(t) }

    static func windowTitles(_ pid: pid_t) -> [String] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        return ((UIElements.attr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []).compactMap { UIElements.attr($0, kAXTitleAttribute) as? String }
    }

    /// Picks a menu item by its path of names. Returns why not, or nil once it's pressed.
    static func menu(_ path: [String], app pid: pid_t) -> String? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        guard let bar = UIElements.attr(app, kAXMenuBarAttribute) else { return "this app has no menu bar that can be read: click it instead" }
        var level = bar as! AXUIElement, shown = "the menu bar"
        var opened: AXUIElement?, parent: AXUIElement?
        defer { if let o = opened { AXUIElementPerformAction(o, kAXCancelAction as CFString) } }   // no menu stays open after a miss
        for (i, name) in path.enumerated() {
            AXUIElementSetMessagingTimeout(level, 0.5)
            var items: [(AXUIElement, String)] = []
            func fill() {
                items = []
                for c in (UIElements.attr(level, kAXChildrenAttribute) as? [AXUIElement]) ?? [] {
                    AXUIElementSetMessagingTimeout(c, 0.5)
                    if let t = UIElements.attr(c, kAXTitleAttribute) as? String, !t.isEmpty { items.append((c, t)) }
                }
            }
            fill()
            // Some apps (Chess) fill a menu only when it's opened.
            if items.isEmpty, let p = parent {
                AXUIElementPerformAction(p, kAXPressAction as CFString); opened = level
                for _ in 0..<10 where items.isEmpty { Thread.sleep(forTimeInterval: 0.05); fill() }
            }
            let hits = items.filter { norm($0.1) == norm(name) }
            guard hits.count == 1 else {
                return (hits.isEmpty ? "no \"\(name)\" in \(shown)" : "\(hits.count) items are called \"\(name)\" in \(shown)") + ". It has: " + items.prefix(40).map(\.1).joined(separator: ", ")
            }
            let item = hits[0].0
            if i == path.count - 1 {
                if (UIElements.attr(item, kAXEnabledAttribute) as? Bool) == false { return "\"\(name)\" is greyed out right now" }
                let r = AXUIElementPerformAction(item, kAXPressAction as CFString)
                opened = nil
                // Some items (a dialog, a full-screen change) keep the app busy past the reply: the press still went through.
                return r == .success || r == .cannotComplete ? nil : "\"\(name)\" couldn't be pressed (\(r.rawValue))"
            }
            guard let sub = ((UIElements.attr(item, kAXChildrenAttribute) as? [AXUIElement]) ?? []).first else { return "\"\(name)\" has no submenu" }
            parent = item; level = sub; shown = "\"\(name)\""
        }
        return "menu needs names"
    }
}

/// The window has stopped changing and what was waited for isn't there: it isn't coming. Four seconds were spent on every wrong guess.
struct Stillness {
    private var last = "", since = Date(), began = Date()
    mutating func over(_ elements: [UIElement], _ titles: [String], loading: Bool) -> Bool {
        let now = titles.joined(separator: "|") + elements.filter { $0.role != "menu bar icon" }.map(PlanAhead.key).joined(separator: ";")
        if now != last || loading || elements.isEmpty { last = now; since = Date() }
        return Date().timeIntervalSince(since) > 1.3 && Date().timeIntervalSince(began) > 1.8
    }
}

extension Agent {
    /// What's on the working screen now, read without the model.
    private func look(_ frame: Frame) async -> (elements: [UIElement], titles: [String], loading: Bool) {
        let area = CGDisplayBounds(chosenDisplay ?? frame.displayID)
        return await Task.detached {
            guard let pid = InputDriver.appShowing(in: area) ?? InputDriver.appInFront()?.processIdentifier else { return ([], [], false) }
            let list = UIElements.collect(app: pid, area: area, maxCount: 200)
            // A page with next to nothing on it hasn't come yet, whatever the browser says.
            return (list, PlanAhead.windowTitles(pid), Settle.isBrowser(pid) && (list.filter { $0.role != "menu bar icon" }.count < 12 || UIElements.pageLoading(app: pid) != false))
        }.value
    }

    /// Remembers what's on screen just before an action whose result is waited for.
    func rememberScreen(_ frame: Frame) async {
        async let words = windowWords(frame)
        let now = await look(frame)
        knownWords = await words
        knownElements = Set(now.elements.map(PlanAhead.key) + now.titles.map(PlanAhead.titleKey))
    }

    /// All the words of the working window, also the ones deep in a long text field.
    private func windowWords(_ frame: Frame) async -> String {
        let area = CGDisplayBounds(chosenDisplay ?? frame.displayID)
        return await Task.detached {
            guard let pid = InputDriver.appShowing(in: area) ?? InputDriver.appInFront()?.processIdentifier else { return "" }
            return PlanAhead.norm(AXTree.lines(AXTree.shared.look(pid: pid, max: 350, budget: 0.3, textLimit: 6000, patient: false)).joined(separator: " "))
        }.value
    }

    /// {"next":"Label"}: waits for that control, then clicks it. Returns why not, or nil.
    func pressNext(_ label: String, frame: Frame, timeout: Double = 4) async throws -> String? {
        if PlanAhead.mustLookFirst(label) { return "\"\(label)\" has consequences, so it isn't pressed unseen: look at this screenshot, then press it if it's right" }
        let start = Date()
        var calm = Stillness()
        var last: UIElement?, several = 0, severalSince: Date?
        while Date().timeIntervalSince(start) < timeout {
            let all = await look(frame), now = all.elements
            try Task.checkCancellation()
            if calm.over(all.elements, all.titles, loading: all.loading) { break }
            switch PlanAhead.pick(label, in: now, known: knownElements) {
            case .one(let e, let new):
                // Twice in the same place: a menu or sheet still sliding in would be missed. One that was there all along
                // gets longer, in case the screen it belongs to is about to go.
                if let l = last, abs(l.center.x - e.center.x) < 2, abs(l.center.y - e.center.y) < 2, new || Date().timeIntervalSince(start) > 0.5,
                   UIElements.isReachable(e) {
                    emitAction(String(format: "next %@ %@ (found in %.2fs)", e.role, String(e.label.prefix(30)), Date().timeIntervalSince(start)))
                    if let pid = InputDriver.appInFront()?.processIdentifier, UIElements.pressMenuItem(e, app: pid) { return nil }
                    plainText = e.role == "text" ? Set(now.map(\.label)) : nil
                    await input.click(UIElements.clickPoint(e))
                    return nil
                }
                last = e; several = 0
            case .several(let n):
                several = n; last = nil; severalSince = severalSince ?? Date()
                // The same link twice (a suggestion and the full list) is one link.
                let links = now.filter { $0.role == "link" && PlanAhead.norm($0.label) == PlanAhead.norm(label) }
                if links.count == n, Date().timeIntervalSince(severalSince!) > 0.2, let first = links.first {
                    let to = links.map { UIElements.link(at: UIElements.clickPoint($0)) }
                    if let u = to[0], to.allSatisfy({ $0 == u }) {
                        emitAction("next link \(first.label.prefix(30)) (\(n) of them, all to one place)"); await input.click(UIElements.clickPoint(first)); return nil
                    }
                }
                if Date().timeIntervalSince(severalSince!) > 0.8 { emit(.step("several: " + now.filter { PlanAhead.norm($0.label) == PlanAhead.norm(label) }.map { "\($0.role) \(Int($0.center.x)),\(Int($0.center.y)) \(UIElements.link(at: UIElements.clickPoint($0)) ?? "-")" }.joined(separator: "; "))); return "\(n) things are called \"\(label)\": press the right one" }   // more waiting won't tell them apart
            case .none: several = 0; last = nil; severalSince = nil
            }
            try await Task.sleep(nanoseconds: 60_000_000)
        }
        return several > 0 ? "\(several) things are called \"\(label)\": press the right one" : "\"\(label)\" didn't appear within \(max(1, Int(Date().timeIntervalSince(start)))) s"
    }

    /// Clicking plain words often does nothing ("Battery Health" beside its button), while the window may still be moving from the click before:
    /// it counts once the window says something else.
    func saysSomethingElse(than before: Set<String>, frame: Frame) async -> Bool {
        let t0 = Date()
        while Date().timeIntervalSince(t0) < 1.2 {
            let now = Set(await look(frame).elements.map(\.label))
            if now.symmetricDifference(before).count > 1 { return true }
            try? await Task.sleep(nanoseconds: 80_000_000)
        }
        return false
    }

    /// Whether a later step's button is on screen while this one's isn't, for half a second.
    func alreadyPast(_ label: String, later: [String], frame: Frame) async -> Bool {
        guard !later.isEmpty else { return false }
        for _ in 0..<4 {
            let labels = await look(frame).elements.map { PlanAhead.norm($0.label) }
            let has = { (l: String) in let w = PlanAhead.norm(l); return labels.contains { $0 == w || (w.count >= 4 && $0.hasPrefix(w)) } }
            if has(label) { return false }
            if later.contains(where: has) { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return false
    }

    /// {"expect":"words"}: waits until they're on screen. Returns why not, or nil.
    func expect(_ words: String, frame: Frame, timeout: Double = 4) async throws -> String? {
        let start = Date()
        var calm = Stillness()
        while Date().timeIntervalSince(start) < timeout {
            let now = await look(frame)
            try Task.checkCancellation()
            if calm.over(now.elements, now.titles, loading: now.loading) { break }
            // "Chess" after opening Chess: its window is called after the players, so the app itself counts.
            if let app = InputDriver.appInFront(), PlanAhead.norm(app.localizedName ?? "") == PlanAhead.norm(words), UIElements.attr(AXUIElementCreateApplication(app.processIdentifier), kAXFocusedWindowAttribute) != nil {
                emitAction("expect \"\(words.prefix(30))\" (it's in front)"); return nil
            }
            var seen = PlanAhead.seen(words, titles: now.titles, elements: now.elements, known: knownElements)
            // The list has only the start of a long text ("umbrella" added at the end of a note); a list's numbers aren't in its text.
            if seen == .no, Date().timeIntervalSince(start) > 0.15 {
                let want = PlanAhead.norm(words).replacingOccurrences(of: #"^\d{1,2}[.)] "#, with: "", options: .regularExpression)
                if want.count >= 3, await windowWords(frame).contains(want) { seen = knownWords.contains(want) ? .old : .new }
            }
            // There all along: give the last action a moment to show its own result before taking that as the answer.
            if seen == .new || (seen == .old && Date().timeIntervalSince(start) > 1) {
                emitAction(String(format: "expect \"%@\" (seen in %.2fs)", String(words.prefix(30)), Date().timeIntervalSince(start)))
                return nil
            }
            try await Task.sleep(nanoseconds: 60_000_000)
        }
        return "\"\(words)\" didn't appear within \(max(1, Int(Date().timeIntervalSince(start)))) s"
    }
}
