import AppKit
import ApplicationServices

/// How far to scroll, whether anything moved, and scrolling until named words show, all without asking the model.
public enum Scroll {
    /// The model's unit: dy = -10 is 500 points down.
    static let unit = 50
    /// One scroll never moves more than this much of the pane, so nothing is skipped over.
    static let overlap = 0.8

    /// `points` < 0 scrolls down. Never more than most of the pane.
    public static func clamp(_ points: Int, pane: CGFloat) -> Int {
        let most = max(40, Int(pane * overlap))
        return max(-most, min(most, points))
    }

    /// A spoken "scroll down" (dy 10), "a little" (5) or "a lot" (20), as a share of the pane it scrolls.
    public static func spoken(_ dy: Int, pane: CGFloat) -> Int {
        let share = abs(dy) <= 5 ? 0.25 : abs(dy) < 20 ? 0.65 : overlap
        return (dy < 0 ? -1 : 1) * Int(pane * share)
    }

    /// The wheel events for a scroll, as a trackpad sends them: began (1), moving (2), ended (4).
    /// Without the phases Mos took them for a mouse wheel and moved three times as far (500 asked, 1500 scrolled), and
    /// reversed them: that is why the sign once had to follow the "natural scrolling" setting. With phases it leaves them
    /// alone, and a negative value scrolls down whatever that setting says.
    public static func gesture(_ points: Int) -> [(delta: Int, phase: Int64)] {
        var left = points, out: [(delta: Int, phase: Int64)] = []
        while left != 0 {
            let part = max(-100, min(100, left))
            left -= part
            out.append((part, out.isEmpty ? 1 : 2))
        }
        return out.isEmpty ? [] : out + [(0, 4)]
    }

    /// The part of a small gray picture that shows the pane (all in points), without its edges: a scroll bar fading in
    /// at the end of a list isn't movement.
    public static func crop(_ picture: [UInt8], width: Int, to pane: CGRect, display: CGRect, skipped: Int) -> [UInt8] {
        guard width > 0, display.width > 0 else { return [] }
        let scale = Double(width) / display.width, rows = picture.count / width
        let r = pane.insetBy(dx: min(20, pane.width / 8), dy: min(6, pane.height / 8)).offsetBy(dx: -display.minX, dy: -display.minY)
        let x0 = max(0, Int(r.minX * scale)), x1 = min(width, Int(r.maxX * scale))
        let y0 = max(0, Int(r.minY * scale) - skipped), y1 = min(rows, Int(r.maxY * scale) - skipped)
        guard x1 > x0, y1 > y0 else { return [] }
        return (y0..<y1).flatMap { picture[($0 * width + x0)..<($0 * width + x1)] }
    }

    /// Whether the pane looks different. Can't tell counts as moved: better silent than a wrong "it's at the end".
    public static func moved(_ before: [UInt8], _ after: [UInt8]) -> Bool {
        before.isEmpty || before.count != after.count || Settle.changed(before, after) >= Settle.tiny
    }

    // MARK: Scrolling to words

    public struct Text: Sendable {
        public let role: String, label: String, frame: CGRect
        public init(role: String, label: String, frame: CGRect) { self.role = role; self.label = label; self.frame = frame }
    }

    /// The text in the pane that these words most likely mean, on screen or not. `near`: the x the model pointed at, so
    /// that a link in a sidebar doesn't win over the heading in the column being scrolled.
    public static func find(_ words: String, in texts: [Text], pane: CGRect, near x: CGFloat) -> Text? {
        let want = PlanAhead.norm(words)
        guard !want.isEmpty else { return nil }
        func rank(_ t: Text) -> (Int, Int, Int, CGFloat)? {
            let label = PlanAhead.norm(t.label)
            // Short words only as a whole word: "Al" isn't in "Calendar".
            let inside = want.count >= 4 ? label.contains(want) : label.split { !$0.isLetter && !$0.isNumber }.contains(Substring(want))
            guard inside, t.frame.width >= 4, t.frame.height >= 4, t.frame.height <= pane.height / 2,
                  t.frame.maxX > pane.minX, t.frame.minX < pane.maxX else { return nil }
            let column = abs(t.frame.midX - x) <= pane.width * 0.4 ? 0 : 1
            let close = label == want ? 0 : label.count <= want.count * 3 + 15 ? 1 : 2
            let control = ["link", "button", "tab", "menu", "menu item"].contains(t.role) ? 1 : 0
            return (column, close, control, t.frame.minY)
        }
        return texts.compactMap { t in rank(t).map { (t, $0) } }.min { $0.1 < $1.1 }?.0
    }

    public static func shows(_ f: CGRect, in pane: CGRect) -> Bool { f.midY > pane.minY + 4 && f.midY < pane.maxY - 4 }

    public enum Sought: Equatable, Sendable {
        case found(CGRect, scrolled: Bool)
        case missing          // looked at the whole pane
        case unreadable       // the app gives no text to look through
        case gaveUp           // too long, or stopped
    }

    /// Scrolls until the words show: straight there when the app says where they are, else a pane at a time, down to the
    /// end and then up. `look`: the pane's text now. `scroll`: scrolls (< 0 down) and says whether anything moved.
    public static func seek(_ words: String, pane: CGRect, near x: CGFloat, maxScrolls: Int = 30, stop: () -> Bool = { false },
                            look: () async -> [Text], scroll: (Int) async -> Bool) async -> Sought {
        let h = pane.height
        var direction = -1, turned = false, scrolled = false, trusted = true
        for _ in 0...maxScrolls {
            if stop() { return .gaveUp }
            let texts = await look()
            if !scrolled, texts.isEmpty { return .unreadable }
            if let hit = find(words, in: texts, pane: pane, near: x), trusted || shows(hit.frame, in: pane) {
                // Where it should sit: in the upper third, so what belongs to it (a chart under its heading) shows too.
                let off = Int(hit.frame.midY - (pane.minY + h * 0.3))
                if shows(hit.frame, in: pane) {
                    if hit.frame.midY > pane.minY + h * 0.67, await scroll(clamp(-off, pane: h)) { scrolled = true }
                    else { return .found(hit.frame, scrolled: scrolled) }
                    let again = find(words, in: await look(), pane: pane, near: x)?.frame
                    return .found(again ?? hit.frame, scrolled: true)
                }
                if await scroll(clamp(-off, pane: h)) { scrolled = true } else { trusted = false }   // a position that leads nowhere
                continue
            }
            if await scroll(direction * Int(h * 0.7)) { scrolled = true }
            else if turned { return .missing }
            else { turned = true; direction = 1 }
        }
        return .gaveUp
    }

    // MARK: The pane on screen

    struct Pane: @unchecked Sendable {
        let element: AXUIElement?   // nil: the app doesn't say what scrolls there
        let frame: CGRect
    }

    /// What scrolls under a point: its scroll area or web page, else the whole window. A frozen app costs 0.3 s, not the step.
    static func pane(at p: CGPoint, app pid: pid_t) -> Pane? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        let window = InputDriver.windowFrame(pid: pid)
        var hit: AXUIElement?
        if AXUIElementCopyElementAtPosition(app, Float(p.x), Float(p.y), &hit) == .success {
            var current = hit, list: Pane?
            for _ in 0..<25 {
                guard let el = current else { break }
                AXUIElementSetMessagingTimeout(el, 0.3)
                let role = UIElements.attr(el, kAXRoleAttribute) as? String ?? ""
                if role == "AXWindow" || role == "AXApplication" { break }
                if ["AXScrollArea", "AXWebArea", "AXTable", "AXOutline", "AXList"].contains(role), var f = UIElements.frame(el) {
                    if let window, window.contains(p) { f = f.intersection(window) }   // a web page can be as tall as its contents
                    if f.height >= 60, f.width >= 60, f.contains(p) {
                        if role == "AXScrollArea" || role == "AXWebArea" { return Pane(element: el, frame: f) }
                        if list == nil { list = Pane(element: el, frame: f) }
                    }
                }
                current = UIElements.attr(el, kAXParentAttribute).map { $0 as! AXUIElement }
            }
            if let list { return list }
        }
        return window.flatMap { $0.contains(p) ? Pane(element: nil, frame: $0) : nil }
    }

    static func texts(_ pane: Pane) -> [Text] {
        guard let el = pane.element else { return [] }
        return AXTree.shared.walk(el, clip: nil, max: 3000, deadline: Date() + 1.2, textLimit: 300).0
            .filter { !$0.label.isEmpty && !$0.frame.isNull }.map { Text(role: $0.role, label: $0.label, frame: $0.frame) }
    }

    /// Straight to the words, by asking the app to show that element: one read of the page instead of one per screenful. Nil when the app doesn't do that.
    static func jump(_ words: String, pane: Pane, near x: CGFloat) -> Sought? {
        guard let el = pane.element else { return nil }
        let items = AXTree.shared.walk(el, clip: nil, max: 3000, deadline: Date() + 1.2, textLimit: 300).0.filter { !$0.label.isEmpty && !$0.frame.isNull }
        guard let hit = find(words, in: items.map { Text(role: $0.role, label: $0.label, frame: $0.frame) }, pane: pane.frame, near: x),
              let item = items.first(where: { $0.frame == hit.frame && $0.label == hit.label }) else { return nil }
        if shows(hit.frame, in: pane.frame), hit.frame.midY < pane.frame.minY + pane.frame.height * 0.67 { return .found(hit.frame, scrolled: false) }
        guard AXUIElementPerformAction(item.element, "AXScrollToVisible" as CFString) == .success else { return nil }
        var last = hit.frame
        for _ in 0..<8 {   // a smooth scroll takes a moment: until it's there and has stopped
            Thread.sleep(forTimeInterval: 0.06)
            guard let f = UIElements.frame(item.element) else { return nil }
            if f == last, f != hit.frame { break }
            last = f
        }
        return shows(last, in: pane.frame) ? .found(last, scrolled: last != hit.frame) : nil
    }

    /// The pane as it looks now, small and gray. Empty if there's no picture.
    static func picture(_ pane: CGRect) async -> [UInt8] {
        var id = CGMainDisplayID(), count: UInt32 = 0
        _ = CGGetDisplaysWithPoint(CGPoint(x: pane.midX, y: pane.midY), 1, &id, &count)
        guard let small = try? await Screen.small(display: id) else { return [] }
        let display = CGDisplayBounds(id)
        return crop(small, width: 480, to: pane, display: display, skipped: Int((40 * 480 / display.width).rounded(.up)))
    }
}

extension InputDriver {
    /// Scrolls the pane under `p` by at most most of its height (`points` < 0 is down). `spoken`: a share of the pane instead.
    /// False when nothing moved there: the end, or nothing that scrolls.
    @discardableResult
    public func scrollPane(at p: CGPoint, dy: Int, spoken: Bool = false) async -> (moved: Bool, points: Int) {
        guard !dryRun else { return (true, dy * Scroll.unit) }
        let pid = await Self.appAt(p)
        let pane = await Task.detached { pid.flatMap { Scroll.pane(at: p, app: $0) } }.value
        var points = dy * Scroll.unit
        if let h = pane?.frame.height { points = spoken ? Scroll.spoken(dy, pane: h) : Scroll.clamp(points, pane: h) }
        guard points != 0 else { return (true, 0) }
        let area = pane?.frame ?? CGRect(x: p.x - 200, y: p.y - 200, width: 400, height: 400)
        await move(to: p)
        return (await scrollAndCheck(at: p, points: points, area: area), points)
    }

    private func scrollAndCheck(at p: CGPoint, points: Int, area: CGRect) async -> Bool {
        let before = await Scroll.picture(area)
        await scroll(at: p, points: points)
        try? await Task.sleep(nanoseconds: 300_000_000)   // drawn, and any bounce at the end over
        return Scroll.moved(before, await Scroll.picture(area))
    }

    /// Scrolls the pane under `p` until the words show. Returns how it went.
    public func scroll(at p: CGPoint, to words: String) async -> Scroll.Sought {
        guard !dryRun else { return .unreadable }
        guard let pid = await Self.appAt(p), let pane = await Task.detached(operation: { Scroll.pane(at: p, app: pid) }).value else { return .unreadable }
        await move(to: p)
        if case .found(let f, let scrolled)? = await Task.detached(operation: { Scroll.jump(words, pane: pane, near: p.x) }).value {
            // At the very bottom, what belongs to it (a chart under its heading) is still out of sight.
            let low = f.midY > pane.frame.minY + pane.frame.height * 0.67
            if low { await scroll(at: p, points: Scroll.clamp(-Int(f.midY - (pane.frame.minY + pane.frame.height * 0.3)), pane: pane.frame.height)); try? await Task.sleep(nanoseconds: 200_000_000) }
            return .found(f, scrolled: scrolled || low)
        }
        let until = Date() + 12
        return await Scroll.seek(words, pane: pane.frame, near: p.x,
                                 stop: { Task.isCancelled || Date() > until || hypot(Self.pointer.x - p.x, Self.pointer.y - p.y) > 40 },
                                 look: { await Task.detached { Scroll.texts(pane) }.value },
                                 scroll: { await self.scrollAndCheck(at: p, points: $0, area: pane.frame) })
    }
}
