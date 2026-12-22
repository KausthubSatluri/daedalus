import CryptoKit
import Foundation

/// Pulls complete action objects out of a streaming JSON reply, so each action can run as soon as it's written.
public struct StreamingActionParser {
    private var text = ""
    private var scanned = 0
    private var inActions = false
    private var depth = 0
    private var inString = false
    private var escaped = false
    private var objectStart: String.Index?
    public private(set) var status: String?
    public private(set) var say: String?

    public init() {}

    public var fullText: String { text }

    /// Feeds a chunk; returns the action objects completed by it.
    public mutating func feed(_ chunk: String) -> [[String: Any]] {
        text += chunk
        if status == nil, let s = Self.stringField("status", in: text) { status = s }
        if say == nil, let s = Self.stringField("say", in: text) { say = s }
        var found: [[String: Any]] = []
        var i = text.index(text.startIndex, offsetBy: scanned)
        while i < text.endIndex {
            let c = text[i]
            if !inActions {
                // Look for "actions" followed by '['.
                if c == "[", text[..<i].range(of: "\"actions\"", options: .backwards).map({ text[$0.upperBound..<i].allSatisfy { $0 == ":" || $0.isWhitespace } }) == true {
                    inActions = true; depth = 0
                }
            } else if inString {
                if escaped { escaped = false } else if c == "\\" { escaped = true } else if c == "\"" { inString = false }
            } else {
                switch c {
                case "\"": inString = true
                case "{": if depth == 0 { objectStart = i }; depth += 1
                case "}":
                    depth -= 1
                    if depth == 0, let start = objectStart {
                        let slice = String(text[start...i])
                        if let obj = try? JSONSerialization.jsonObject(with: Data(slice.utf8)) as? [String: Any] { found.append(obj) }
                        objectStart = nil
                    }
                case "]": if depth == 0 { inActions = false }
                default: break
                }
            }
            i = text.index(after: i)
        }
        scanned = text.count
        return found
    }

    /// Extracts a complete top-level string field ("status": "...") even before the JSON is complete.
    static func stringField(_ key: String, in text: String) -> String? {
        guard let r = text.range(of: "\"\(key)\"") else { return nil }
        var i = r.upperBound
        while i < text.endIndex, text[i] == ":" || text[i].isWhitespace { i = text.index(after: i) }
        guard i < text.endIndex, text[i] == "\"" else { return nil }
        var out = "", esc = false
        i = text.index(after: i)
        while i < text.endIndex {
            let c = text[i]
            if esc { out.append(c); esc = false } else if c == "\\" { esc = true } else if c == "\"" { return out } else { out.append(c) }
            i = text.index(after: i)
        }
        return nil
    }

    /// Parses the final reply leniently: the first {...} object in the text (models sometimes add prose or fences).
    public static func parseReply(_ text: String) -> [String: Any]? {
        guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start < end else { return nil }
        if let whole = try? JSONSerialization.jsonObject(with: Data(text[start...end].utf8)) as? [String: Any] { return whole }
        // One reply in two objects, {"actions":[...],"say":".."} {"done":true}: asking again cost a whole round.
        var merged: [String: Any] = [:], depth = 0, inString = false, escaped = false, from = start
        for i in text[start...end].indices {
            let c = text[i]
            if inString { if escaped { escaped = false } else if c == "\\" { escaped = true } else if c == "\"" { inString = false }; continue }
            switch c {
            case "\"": inString = true
            case "{": if depth == 0 { from = i }; depth += 1
            case "}":
                depth -= 1
                if depth == 0 {
                    guard let o = try? JSONSerialization.jsonObject(with: Data(text[from...i].utf8)) as? [String: Any] else { return nil }
                    merged.merge(o) { a, b in if let x = a as? [Any], let y = b as? [Any] { return x + y }; return b }
                }
                if depth < 0 { return nil }
            default: break
            }
        }
        return depth == 0 && merged["actions"] != nil ? merged : nil
    }
}

/// Keeps the prompt small: a fixed system prefix (cache-friendly), a compact running summary of older steps,
/// the last few steps verbatim, and only the newest screenshot.
public struct ContextWindow {
    public struct Turn: Codable { public var user: String; public var reply: String; public var note: String }
    public var turns: [Turn] = []
    public var summary = ""
    public var keepTurns = 4
    public var budgetTokens = 6000

    public init(keepTurns: Int = 4, budgetTokens: Int = 6000) { self.keepTurns = keepTurns; self.budgetTokens = budgetTokens }

    public static func estimateTokens(_ s: String) -> Int { (s.utf8.count + 3) / 4 }
    public static func imageTokens(width: Double, height: Double) -> Int { Int(width * height / 750) }

    public mutating func append(user: String, reply: String, note: String) {
        // Store replies compactly: a long reply only needs its gist for later steps.
        turns.append(Turn(user: Self.remembered(user), reply: String(reply.prefix(500)), note: note))
        compact()
    }

    /// What's kept of a step's message once the step is over. The list of buttons, the screens and the running apps were true only then, and
    /// what was done, found and said is repeated in full in the newest message: together they were over half of every request.
    public static func remembered(_ user: String) -> String {
        var s = user[...]
        for list in ["\nWindows on screen, front to back: ", "\nUI elements here (click", "\nThe words in the front window", "\nScreens: 1 ", "\nAlso running, not visible now ("] {   // always the last parts, in this order
            if let r = s.range(of: list) { s = s[..<r.lowerBound] }
        }
        let repeated = ["Your plan: ", "Done so far in this task (", "Facts you found earlier in this task (", "What you told the user recently ("]
        let kept = s.split(separator: "\n", omittingEmptySubsequences: false).filter { line in !repeated.contains { line.hasPrefix($0) } }
        return String(kept.joined(separator: "\n").prefix(1800))
    }

    /// Folds old turns into the one-paragraph summary when there are too many or they're over the budget. Then half of them go at once:
    /// the summary comes first, so folding one every step changed the start of every request, and nothing after it could be reused from the cache.
    public mutating func compact(systemTokens: Int = 0) {
        func size() -> Int { systemTokens + Self.estimateTokens(summary) + turns.reduce(0) { $0 + Self.estimateTokens($1.user + $1.reply) } }
        let many = turns.count > keepTurns, large = turns.count > 1 && size() > budgetTokens
        guard many || large else { return }
        let keep = max(1, (keepTurns + 1) / 2), room = systemTokens + max(0, budgetTokens - systemTokens) / 2
        while turns.count > 1, turns.count > keep || size() > (large ? room : budgetTokens) {
            let t = turns.removeFirst()
            let gist = t.note.isEmpty ? String(t.user.prefix(80)) : t.note
            summary = summary.isEmpty ? gist : summary + "; " + gist
            if summary.count > 900 { summary = "…" + summary.suffix(860) }  // oldest detail goes first
        }
    }

    public func messages(system: String, current: String, jpeg: Data?) -> [ChatMessage] {
        var m = [ChatMessage(.system, system)]
        if !summary.isEmpty { m.append(ChatMessage(.user, "Earlier in this session: \(summary)")); m.append(ChatMessage(.assistant, "{\"note\":\"ok\"}")) }
        for t in turns { m.append(ChatMessage(.user, t.user + " [old screenshot omitted]")); m.append(ChatMessage(.assistant, t.reply)) }
        m.append(ChatMessage(.user, current, jpeg: jpeg))
        return m
    }

    public mutating func reset() { turns = []; summary = "" }
}

/// Tiny disk cache for text-only requests (CLI `ask`): identical prompt+model returns instantly with zero tokens.
public enum ResponseCache {
    static func key(_ model: String, _ messages: [ChatMessage]) -> String {
        var h = SHA256()
        h.update(data: Data(model.utf8))
        for m in messages { h.update(data: Data((m.role.rawValue + "\u{1}" + m.text + "\u{2}").utf8)) }
        return h.finalize().map { String(format: "%02x", $0) }.joined()
    }
    public static func get(_ model: String, _ messages: [ChatMessage]) -> String? {
        guard messages.allSatisfy({ $0.jpeg == nil }) else { return nil }
        return try? String(contentsOf: Paths.cache.appendingPathComponent(key(model, messages)), encoding: .utf8)
    }
    public static func put(_ model: String, _ messages: [ChatMessage], _ reply: String) {
        guard messages.allSatisfy({ $0.jpeg == nil }) else { return }
        try? reply.write(to: Paths.cache.appendingPathComponent(key(model, messages)), atomically: true, encoding: .utf8)
    }
}
