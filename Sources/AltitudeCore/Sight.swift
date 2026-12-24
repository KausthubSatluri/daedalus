import AppKit
import ApplicationServices

/// What the model is given to look at. A picture adds about 0.5 s to the wait for the first word, whatever its size, while a window read as
/// text (controls with their places, and its words) adds nothing measurable. So a step sees the window as text first, and the model asks for the picture
/// when the words don't settle it ("the red one", a map, an app that tells macOS nothing).
public struct Sight: Sendable {
    /// What a request being prepared was shown, known before its reply is.
    final class Box: @unchecked Sendable {
        private let lock = NSLock(); private var s: Sight?
        var sight: Sight? { get { lock.withLock { s } } set { lock.withLock { s = newValue } } }
    }

    var frame: Frame
    var elements: [UIElement]
    var words = ""            // everything readable in the front window, visible part
    var pid: pid_t = 0
    var title = ""            // of the front window
    var mission = false       // Mission Control is open: windows and apps by name are all there is to read
    var small: [UInt8]?       // the screen at that moment, to compare with
    var picture: Bool { !frame.jpeg.isEmpty }

    /// `ALTITUDE_WORDS=0`: always the picture, as before, for comparing the two with one build.
    static let on = ProcessInfo.processInfo.environment["ALTITUDE_WORDS"] != "0"

    /// Requests about how something looks, or where things are drawn: the picture at once instead of after a round in words.
    public static func wantsPicture(_ request: String) -> Bool {
        let visual: Set<String> = ["color", "colour", "colors", "red", "blue", "green", "yellow", "orange", "purple", "black", "white", "gray", "grey", "pink", "picture", "pictures", "image", "images", "photo", "photos", "icon", "icons", "logo",
            "drawing", "draw", "circle", "arrow", "highlight", "highlighted", "video", "game", "chess", "chart", "graph", "diagram", "figure", "meme", "looks", "wearing", "blurry", "drag", "crop", "dock"]
        let w = Set(request.lowercased().split { !$0.isLetter }.map(String.init))
        return !visual.isDisjoint(with: w) || ["street view", "where in the world", "what place is this", "look like"].contains { request.lowercased().contains($0) } || request.lowercased().contains("looks like")
    }

    /// Whether the text says enough about this window to begin with. An app that shows macOS a few buttons and nothing else needs the picture.
    var tells: Bool {
        if mission { return true }
        let own = elements.filter { $0.role != "menu bar icon" && !["close", "minimize", "zoom", "full screen"].contains($0.label.lowercased()) && $0.label != title }
        return own.count >= 5 || words.count >= 200 || own.contains { ["text area", "field"].contains($0.role) && $0.label.contains("\"") }
    }

    /// A place to act in without a screenshot: the same size and coordinates as one.
    static func blank(display id: CGDirectDisplayID, width: Int) -> Frame {
        let b = CGDisplayBounds(id), s = min(1, Double(width) / b.width)
        return Frame(jpeg: Data(), pixelSize: CGSize(width: (b.width * s).rounded(.down), height: (b.height * s).rounded(.down)), screenSize: b.size, hash: 0, capturedAt: Date(), origin: b.origin, displayID: id)
    }

    /// The front window as text. Two reads: the controls that can be pressed by number, and the words in reading order.
    static func read(pid: pid_t?, display: CGDirectDisplayID, width: Int) async -> Sight {
        if SystemControls.missionControlOpen == true { return Sight(frame: blank(display: display, width: width), elements: [], title: "Mission Control", mission: true) }
        let area = CGDisplayBounds(display)
        let list = Task.detached { UIElements.collect(app: pid, area: area, maxCount: 110) }
        let words = Task.detached { () -> (String, String) in
            guard let pid else { return ("", "") }
            let l = AXTree.shared.look(pid: pid, all: false, max: 350, budget: 0.35, textLimit: 1500, patient: false)
            // Counting lines is what it gets wrong (16 for 18 files): the list says how many there are.
            var count = "", lists: [(AXUIElement, [AXUIElement])] = [], tried = 0
            for row in l.items.reversed() where row.role == "row" && tried < 40 {
                tried += 1
                var up: AXUIElement? = row.element
                for _ in 0..<3 {
                    guard let e = up, !lists.contains(where: { CFEqual($0.0, e) }) else { break }
                    if let rows = UIElements.attr(e, "AXRows") as? [AXUIElement] { lists.append((e, rows)); break }
                    up = UIElements.attr(e, kAXParentAttribute).map { $0 as! AXUIElement }
                }
            }
            if let rows = lists.map(\.1).max(by: { $0.count < $1.count }), rows.count > 4 {
                // What's inside a folder opened in the list isn't in the folder itself.
                let top = rows.count > 150 ? rows.count : rows.filter { ((UIElements.attr($0, "AXDisclosureLevel") as? NSNumber)?.intValue ?? 0) == 0 }.count
                count = "(The longest list here has \(top) rows, counted by the Mac" + (top < rows.count ? ", and \(rows.count - top) more inside opened ones" : "") + ".)\n"
            }
            return (l.window, count + Agent.ends(AXTree.lines(l).joined(separator: "\n"), 6000))
        }
        var s = Sight(frame: blank(display: display, width: width), elements: [], pid: pid ?? 0)
        s.elements = (await Agent.within(0.6) { await list.value } ?? []).filter { area.contains($0.center) }
        (s.title, s.words) = await Agent.within(0.3) { await words.value } ?? ("", "")
        return s
    }

    /// The same with a screenshot instead of the words.
    static func shoot(pid: pid_t?, display: CGDirectDisplayID, width: Int) async -> Sight? {
        let area = CGDisplayBounds(display), mission = SystemControls.missionControlOpen == true
        let list = Task.detached { mission ? [] : UIElements.collect(app: pid, area: area) }
        guard let f = try? await Screen.capture(maxWidth: width, display: display) else { return nil }
        let small = try? await Screen.small(display: display)
        let e = (await Agent.within(0.5) { await list.value } ?? []).filter { area.contains($0.center) }
        return Sight(frame: f, elements: e, pid: pid ?? 0, title: front().title, mission: mission, small: small)
    }

    /// Whether what's in front is still what this was taken of: the same window, and for a picture much the same screen.
    func holds() async -> Bool {
        if mission { return SystemControls.missionControlOpen == true }
        let now = Self.front()
        guard SystemControls.missionControlOpen != true, now.pid == pid, now.title == title else { return false }
        guard picture else { return true }
        guard let a = small, let b = try? await Screen.small(display: frame.displayID) else { return false }
        return Settle.changed(a, b) < 2
    }

    func same(_ o: Sight) -> Bool { pid == o.pid && title == o.title && words == o.words && elements.map(PlanAhead.key) == o.elements.map(PlanAhead.key) }

    /// The window once it has changed and stopped changing, told from its own text: about 0.25 s, against 0.7 for pictures and the read after it.
    /// Nil when that can't be told this way (a page still loading, nothing changed yet): then the pictures decide.
    /// `sure`: the last action already waited for its result ("expect"), so no change needs to be seen.
    static func settled(after old: Sight, sure: Bool, display: CGDirectDisplayID, width: Int) async -> Sight? {
        let t0 = Date(); var last: Sight?
        while Date().timeIntervalSince(t0) < 0.9, !Task.isCancelled {
            guard let pid = InputDriver.appShowing(in: CGDisplayBounds(display)) else { return nil }
            if Settle.isBrowser(pid), UIElements.pageLoading(app: pid) != false { return nil }
            let now = await read(pid: pid, display: display, width: width)
            guard now.tells else { return nil }
            if let l = last, l.same(now), sure || !now.same(old) { return now }
            last = now
            try? await Task.sleep(nanoseconds: 70_000_000)
        }
        return nil
    }

    /// The window in front now: its app and title, to tell whether an answer prepared a moment ago is still about what's on screen.
    static func front() -> (pid: pid_t, title: String) {
        guard let pid = InputDriver.appInFront()?.processIdentifier else { return (0, "") }
        return (pid, AXTree.windows(pid).first.map(AXTree.title) ?? "")
    }
}

extension UIElements {
    /// Where to click an element. The middle of a link that runs over two lines is empty: "Gustave / Eiffel" was clicked beside its words, and nothing opened.
    static func clickPoint(_ e: UIElement) -> CGPoint {
        guard e.role == "link", e.frame.height > 26 else { return e.center }
        func onIt(_ p: CGPoint) -> Bool {
            var hit: AXUIElement?
            guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(p.x), Float(p.y), &hit) == .success else { return false }
            var cur = hit
            for _ in 0..<4 {
                guard let el = cur else { return false }
                if attr(el, kAXRoleAttribute) as? String == "AXLink" { return frame(el).map { abs($0.minX - e.frame.minX) < 4 && abs($0.minY - e.frame.minY) < 4 } ?? false }
                cur = attr(el, kAXParentAttribute).map { $0 as! AXUIElement }
            }
            return false
        }
        let f = e.frame
        for p in [e.center, CGPoint(x: f.maxX - 10, y: f.minY + 9), CGPoint(x: f.minX + 10, y: f.maxY - 9), CGPoint(x: f.minX + 10, y: f.minY + 9)] where onIt(p) { return p }
        return e.center
    }

    /// A question the app is asking in its own window or sheet ("Save changes?"): its words and buttons. Nil when there's none.
    static func question(of pid: pid_t) -> String? {
        let app = AXUIElementCreateApplication(pid); AXUIElementSetMessagingTimeout(app, 0.2)
        for w in ((attr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []).prefix(6) {
            let sheet = ((attr(w, "AXSheets") as? [AXUIElement])?.first) ?? ((attr(w, kAXChildrenAttribute) as? [AXUIElement]) ?? []).first { (attr($0, kAXRoleAttribute) as? String) == "AXSheet" }
            guard let box = sheet ?? (["AXDialog", "AXSystemDialog"].contains(attr(w, kAXSubroleAttribute) as? String ?? "") ? w : nil) else { continue }
            var buttons: [String] = [], words: [String] = [], queue = [box], i = 0
            while i < queue.count, i < 80 {
                let e = queue[i]; i += 1
                switch attr(e, kAXRoleAttribute) as? String {
                case "AXButton": if let t = attr(e, kAXTitleAttribute) as? String, !t.isEmpty { buttons.append(t) }
                case "AXStaticText": if let t = attr(e, kAXValueAttribute) as? String, !t.isEmpty, !t.hasSuffix(":") { words.append(t) }
                default: queue += (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? []
                }
            }
            if buttons.count >= 2 { return "\"\(words.joined(separator: " ").prefix(200))\" with the buttons " + buttons.map { "\"\($0)\"" }.joined(separator: ", ") }
        }
        return nil
    }
}
