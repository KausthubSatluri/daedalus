import Foundation

/// Ways through apps that worked, kept on this Mac. Checking the usage limits in one app took six looks, every time: the way there was
/// found again from scratch. A route lets the model send the whole way in one reply; each part is still checked on screen (`PlanAhead`).
public struct Route: Codable, Sendable, Equatable {
    public var asked: String, steps: [String], looks: Int, seconds: Double, used: Date
    /// What to say when the steps are the whole task ("Open the battery settings"). Nil: the model reads what they bring up.
    public var say: String?
    public init(asked: String, steps: [String], looks: Int, seconds: Double, used: Date = Date()) { self.asked = asked; self.steps = steps; self.looks = looks; self.seconds = seconds; self.used = used }
}

public enum Routes {
    public static let file = Paths.support.appendingPathComponent("routes.json")
    private static let lock = NSLock()

    public static func all() -> [Route] { lock.withLock { (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([Route].self, from: $0) } ?? [] } }

    static let common: Set<String> = ["the", "and", "for", "with", "can", "you", "please", "could", "that", "this", "what", "how", "much", "many", "have", "has", "are", "was", "its", "from", "into", "out", "see",
        "open", "check", "show", "tell", "get", "look", "find", "now", "right", "okay", "uh", "um", "is", "my", "me", "i", "do", "to", "in", "on", "of", "a", "an", "it", "up", "left", "there", "go", "app"]
    /// Your words without the note on other ways they were heard: with it, a spoken request never was "the same" as before.
    public static func plain(_ s: String) -> String { s.replacingOccurrences(of: #"\s*\[speech note:[^\]]*\]"#, with: "", options: .regularExpression).trimmingCharacters(in: .whitespaces) }

    /// "Sort these", "close this pop-up": what's meant is whatever is on screen then, so the way taken last time means nothing the next time.
    public static func points(_ request: String) -> Bool {
        // "This week", "it takes": nothing on screen is meant.
        let s = plain(request).lowercased().replacingOccurrences(of: #"\b(this|next) (week|month|year|weekend|morning|afternoon|evening)\b|\b(does|will|would|did|can) it (take|cost)\b|\b(is|are) there\b"#, with: " ", options: .regularExpression)
        return !Set(s.split { !$0.isLetter }.map(String.init)).isDisjoint(with: ["this", "these", "that", "those", "here", "it", "them", "there"])
    }

    /// Whether a way may be kept for this request: it says enough to be told apart, and nothing in the way deletes, sends or buys.
    public static func keeps(_ asked: String, _ steps: [String]) -> Bool {
        !points(asked) && words(asked).count >= 2 && !steps.contains { s in
            guard let o = (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any] else { return true }
            return ((o["next"] as? String) ?? (o["menu"] as? [String])?.last).map(PlanAhead.mustLookFirst) == true
        }
    }

    static func words(_ s: String) -> Set<String> {
        Set(plain(s).lowercased().replacingOccurrences(of: "-", with: "").split { !$0.isLetter && !$0.isNumber }.map { w in
            var w = String(w); if w.count > 4, w.hasSuffix("s") { w.removeLast() }; return w }.filter { $0.count > 1 && !common.contains($0) })
    }

    /// The best known route for a request: most of its telling words are the same.
    public static func match(_ request: String, in routes: [Route]) -> Route? {
        let want = words(request); guard !want.isEmpty else { return nil }
        return routes.map { r -> (Route, Double) in let w = words(r.asked); return (r, Double(w.intersection(want).count) / Double(max(1, w.union(want).count))) }
            .filter { $0.1 >= 0.5 }.max { ($0.1, -Double($0.0.looks)) < ($1.1, -Double($1.0.looks)) }?.0
    }

    /// The same request as before, in other small words at most: its way can be taken without asking the model.
    public static func same(_ request: String, in routes: [Route]) -> Route? {
        let want = words(request); guard want.count >= 2, !points(request) else { return nil }
        return routes.last { words($0.asked) == want && numbers($0.asked) == numbers(request) }
    }
    private static func numbers(_ s: String) -> [String] { plain(s).split { !$0.isNumber }.map(String.init) }

    public static func forget(_ r: Route, file: URL = Routes.file) {
        lock.withLock {
            guard var list = (try? Data(contentsOf: file)).flatMap({ try? JSONDecoder().decode([Route].self, from: $0) }) else { return }
            list.removeAll { $0.asked == r.asked && $0.steps == r.steps }
            if let d = try? JSONEncoder().encode(list) { try? d.write(to: file, options: .atomic) }
        }
    }

    /// The reply that takes a known way.
    public static func reply(_ r: Route) -> String {
        let a = r.steps.joined(separator: ",")
        guard let say = r.say else { return "{\"actions\":[\(a)],\"note\":\"Going the way that worked before\",\"done\":false}" }
        return "{\"actions\":[\(a)],\"note\":\"Going the way that worked before\",\"say\":\(Agent.quoted(say)),\"done\":true}"
    }

    /// Whether a way may be kept: nothing in it that holds only today.
    public static func lasting(_ steps: [String]) -> Bool { !steps.contains { $0.range(of: #"20\d\d-\d\d|20\d\d/\d|(?i)(january|february|march|april|may|june|july|august|september|october|november|december)[ %+0-9]"#, options: .regularExpression) != nil } }

    /// Keeps a route if it's new or quicker than the one known for the same request.
    public static func learn(_ r: Route, file: URL = Routes.file) {
        lock.withLock {
            var list = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([Route].self, from: $0) } ?? []
            if let i = list.firstIndex(where: { words($0.asked) == words(r.asked) }) {
                if list[i].looks < r.looks || list[i].steps == r.steps { return }
                list.remove(at: i)
            }
            list.append(r)
            if let d = try? JSONEncoder().encode(Array(list.suffix(200))) { try? d.write(to: file, options: .atomic) }
        }
    }

    /// Only the way there: from the last time an app or page was opened on, one entry per action, without what was typed into messages.
    public static func distill(_ trace: [(app: String, step: String)], browser: (String) -> Bool = { _ in false }) -> [String]? {
        guard let last = trace.last else { return nil }
        // The end of the task in one app; how it got into that app doesn't matter.
        var way = Array(trace.reversed().prefix { $0.app == last.app }.reversed()).map(\.step)
        if let i = way.lastIndex(where: { $0.hasPrefix("{\"open\"") }) { way = Array(way[i...]) }
        else if browser(last.app) || last.app.isEmpty { return nil }
        else { way.insert(Agent.compactJSON(["open": last.app], fallback: "?"), at: 0) }
        guard way.count >= (way.first?.hasPrefix("{\"open\"") == true ? 1 : 2), way.count <= 10, !way.contains(where: { $0.hasPrefix("?") }) else { return nil }
        return way
    }

    /// An address worth keeping: short, and without anything that looks like a sign-in or a one-time code.
    public static func page(_ url: String) -> String? {
        guard let u = URL(string: url), ["http", "https"].contains(u.scheme ?? ""), u.host != nil, url.count <= 140,
              url.range(of: #"(?i)token|session|auth|login|signin|sso|code=|[0-9a-z]{28,}"#, options: .regularExpression) == nil else { return nil }
        return url
    }

    /// One action as it can be repeated: elements by name, never by number or place. "?" when it can't.
    public static func entry(_ a: [String: Any], label: String?) -> String? {
        func q(_ k: String, _ v: Any) -> String { Agent.compactJSON([k: v], fallback: "?") }
        if let o = a["open"] as? String { return q("open", o) }
        if let r = a["read"] { return (r as? String) != nil || (r as? [String]) != nil ? q("read", r) : "?read" }
        if let e = a["expect"] as? String { return q("expect", e) }
        if let m = a["menu"] as? [String] { return q("menu", m) }
        if let k = a["key"] as? String { return q("key", k) }
        if let n = a["next"] as? String { return q("next", n) }
        if a["press"] != nil || a["click"] != nil {
            guard let l = label.map({ PlanAhead.name($0) }), !l.isEmpty, l.count <= 60 else { return "?click" }
            return q("next", l)
        }
        if a["wait"] != nil || a["scroll"] != nil || a["zoom"] != nil || a["move"] != nil { return nil }
        return "?" + (a.keys.sorted().first ?? "")
    }
}
