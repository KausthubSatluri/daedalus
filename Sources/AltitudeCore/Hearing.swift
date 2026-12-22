import AppKit

/// Speech recognition hears the same words differently from one pass to the next, and names worst of all ("Open Zen"
/// as "Opens up", "Antigravity" as "into gravity"). The other hearings go along with a request, for the model to weigh.
public enum Hearing {
    /// A rough sound of some words: vowels alike, similar consonants alike, no spaces.
    static func sound(_ s: String) -> [Character] {
        var t = s.lowercased()
        for (a, b) in [("ph", "f"), ("th", "d"), ("ck", "k"), ("sh", "s"), ("ch", "s"), ("x", "ks"), ("wh", "w")] { t = t.replacingOccurrences(of: a, with: b) }
        var out: [Character] = []
        for c in t where c.isLetter || c.isNumber {
            let k: Character
            switch c {
            case "a", "e", "i", "o", "u", "y": k = "a"
            case "z", "s": k = "s"
            case "c", "k", "q", "g", "j": k = "k"
            case "d", "t": k = "t"
            case "b", "p": k = "p"
            case "v", "f": k = "f"
            case "h": continue
            default: k = c
            }
            if out.last != k { out.append(k) }
        }
        return out
    }

    static func distance(_ a: [Character], _ b: [Character]) -> Int {
        if a.isEmpty || b.isEmpty { return max(a.count, b.count) }
        var row = Array(0...b.count)
        for i in 1...a.count {
            var diagonal = row[0]; row[0] = i
            for j in 1...b.count {
                let up = row[j]
                row[j] = min(up + 1, row[j - 1] + 1, diagonal + (a[i - 1] == b[j - 1] ? 0 : 1))
                diagonal = up
            }
        }
        return row[b.count]
    }

    /// Apps a short "open/go to ..." could have meant although no app by those words exists. Only ever a hint.
    public static func apps(in text: String, names: [String]) -> [String] {
        let words = text.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" })
        guard (1...6).contains(words.count) else { return [] }
        let heard = sound(text)
        var best: [(String, Int)] = []
        for n in Set(names) {
            let name = sound(n)
            guard name.count >= 3 else { continue }
            let allowed = name.count >= 7 ? 2 : 1
            let d = ["open ", "go to ", "go ", "switch to ", "pull up ", "close ", "quit "].map { distance(heard, sound($0 + n)) }.min()!
            // A long name is also recognisable at the end of other words ("put it into gravity").
            let tail = name.count >= 9 && heard.count > name.count ? distance(Array(heard.suffix(name.count)), name) : 99
            if d <= allowed || tail <= 1 { best.append((n, min(d, tail))) }
        }
        guard let least = best.map(\.1).min() else { return [] }
        return best.filter { $0.1 == least }.map(\.0).sorted().prefix(3).map { $0 }
    }

    /// Names that up to three neighbouring words in a longer sentence sound just like ("the ghosty window"). The idea of matching
    /// groups of words against known names is Handy's (github.com/cjpais/Handy, MIT).
    static func inside(_ text: String, names: [String]) -> [String] {
        let known = Set(names).map { ($0, sound($0)) }.filter { $0.1.count >= 5 }
        var out: [String] = []
        for clause in text.split(whereSeparator: { ",.;:?!".contains($0) }) {   // a name doesn't cross a comma
            let words = clause.split(separator: " ")
            for n in 1...3 where words.count >= n {
                for i in 0...(words.count - n) {
                    let w = words[i..<(i + n)].joined(separator: " "), s = sound(w)
                    for (name, k) in known where plain(w) != plain(name) && spelled(w, name) && (s == k || k.count >= 8 && distance(s, k) <= 1) { out.append(name) }
                }
            }
        }
        return out
    }

    /// At least half the letters agree: "gosty" is Ghostty, "videos" isn't Photos.
    static func spelled(_ a: String, _ b: String) -> Bool {
        let a = Array(plain(a)), b = Array(plain(b))
        return distance(a, b) * 2 <= max(a.count, b.count)
    }

    static func plain(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }

    /// What to add to a request for the model, or nil when there's nothing to doubt. `draft`: the last live hearing of the same
    /// words; a shorter one is only an earlier part of the sentence.
    public static func note(_ text: String, draft: String, names: [String]) -> String? {
        var parts: [String] = []
        let a = plain(text), b = plain(draft)
        if !b.isEmpty, a != b, !a.hasPrefix(b), Double(b.count) >= Double(a.count) * 0.6 { parts.append("also heard as \"\(draft.trimmingCharacters(in: .whitespaces))\"") }
        let known = names.contains { let n = plain($0); return n.count >= 3 && a.contains(n) }
        if !known {
            let found = apps(in: text, names: names) + apps(in: draft, names: names) + inside(text, names: names)
            if !found.isEmpty { parts.append("sounds like the app " + Array(Set(found)).sorted().prefix(3).joined(separator: " or ")) }
        }
        return parts.isEmpty ? nil : "[speech note: " + parts.joined(separator: "; ") + "]"
    }

    /// Whether a plan asked for with one speech note still holds for the finished words, whose note may have changed since. Another hearing of a
    /// longer sentence is no reason to ask again; in a few words, or with an app it may have meant, it is.
    public static func agrees(prepared: String?, final: String) -> Bool {
        let r = #"\[speech note:[^\]]*\]"#, note = final.range(of: r, options: .regularExpression).map { String(final[$0]) }
        if note == prepared { return true }
        func app(_ n: String?) -> String? { n.flatMap { $0.range(of: "sounds like the app [^\\];]*", options: .regularExpression).map { r in String(n![r]) } } }
        return app(note) == app(prepared) && Routes.plain(final).split(separator: " ").count > 4
    }

    public static func note(_ text: String, draft: String) -> String? {
        note(text, draft: draft, names: QuickCommand.installedApps().map(\.name))
    }
}
