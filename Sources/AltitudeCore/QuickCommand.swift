import AppKit
import Foundation

/// Simple, unambiguous requests ("open Messages", "close this tab", "copy") done straight away, without a
/// screenshot or a model call: well under a second instead of several. Anything longer or unclear goes to the model.
public enum QuickCommand: Equatable, Sendable {
    case openApp(String)                 // the name as spoken; resolved to an installed app when run
    case openURL(String)
    case quit(String, exact: Bool)       // "close X" only quits an app named exactly X
    case key(String, done: String, browserOnly: Bool)
    case system(SystemCommand)           // volume, music, windows, timers, quick answers...
    case scroll(Int)                     // dy as the model uses it: negative scrolls down
    case zenTabs(named: Bool)            // Zen's hidden tab bar (cmd+s); `named` when the request says "Zen"

    /// Small talk that often comes before a request ("I see. Go back to Messages."): skipped.
    static let fillers: Set<String> = ["i see", "okay", "ok", "interesting", "alright", "all right", "cool", "nice", "great", "got it", "thanks",
                                       "thank you", "uh", "um", "hmm", "wait", "so", "yeah", "yes", "perfect", "good", "awesome", "oh", "ah", "huh", "right", "sure"]
    /// Well-known sites a name alone means when no app has it ("go to YouTube").
    public static let sites: [String: String] = ["youtube": "youtube.com", "gmail": "mail.google.com", "google": "google.com", "github": "github.com",
        "reddit": "reddit.com", "twitter": "x.com", "wikipedia": "wikipedia.org", "netflix": "netflix.com", "amazon": "amazon.com",
        "linkedin": "linkedin.com", "instagram": "instagram.com", "facebook": "facebook.com", "google docs": "docs.google.com",
        "google drive": "drive.google.com", "google calendar": "calendar.google.com", "canvas": "canvas.cmu.edu", "hacker news": "news.ycombinator.com"]

    static let keys: [(phrases: [String], combo: String, done: String, browser: Bool)] = [
        (["new tab", "open a new tab", "open new tab", "open a tab", "new browser tab"], "cmd+t", "Opened a new tab.", true),
        (["close this tab", "close the tab", "close tab", "close current tab", "close the current tab"], "cmd+w", "Closed the tab.", true),
        (["reopen the tab", "reopen that tab", "reopen tab", "reopen the last tab", "reopen the closed tab", "reopen closed tab",
          "reopen the last closed tab", "undo close tab", "bring back that tab", "bring back the tab"], "cmd+shift+t", "Reopened the tab.", true),
        (["close this window", "close the window", "close window"], "cmd+w", "Closed the window.", false),
        (["go back", "back", "go back a page", "previous page"], "cmd+[", "Went back.", true),
        (["go forward", "forward", "next page"], "cmd+]", "Went forward.", true),
        (["reload", "refresh", "reload the page", "refresh the page", "reload this page", "refresh this page", "reload page", "refresh page"], "cmd+r", "Reloaded.", true),
        (["copy", "copy that", "copy this", "copy it"], "cmd+c", "Copied.", false),
        (["paste", "paste that", "paste it", "paste here"], "cmd+v", "Pasted.", false),
        (["undo", "undo that", "undo it"], "cmd+z", "Undone.", false),
        (["redo", "redo that"], "cmd+shift+z", "Redone.", false),
        (["minimize", "minimize this", "minimize this window", "minimize the window", "minimise", "minimise this window", "minimise the window"], "cmd+m", "Minimized.", false),
        (["hide this app", "hide this", "hide it"], "cmd+h", "Hidden.", false),
    ]

    /// "Tab view", "open the tab bar", "close the tab sidebar in Zen" ("top view" is how "tab view" gets misheard).
    static let tabBarPattern = #"^(?:(?:open(?:ed)?(?: up)?|show(?: me)?|bring up|pull up|toggle|close(?:d)?|hide) )?"#
        + #"(?:(?:the|my) )?(?:zen(?:'s)? )?(?:tab ?view|tab ?bar|tabs bar|tabs? ?side ?bar|top view)(?: (?:in|on) zen(?: browser)?)?$"#

    /// The request in its simplest form: lower case, no punctuation, fillers ("please", "can you") removed.
    static func normalize(_ text: String) -> String {
        var t = text.lowercased().replacingOccurrences(of: "’", with: "'")
        t = t.components(separatedBy: CharacterSet(charactersIn: ",!?;\"")).joined(separator: " ")
        t = t.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        while t.hasSuffix(".") { t.removeLast() }
        var changed = true
        while changed {
            changed = false
            for p in ["hey altitude ", "altitude ", "hey daedalus ", "daedalus ", "okay ", "ok ", "please ", "can you ", "could you ", "would you ", "will you ", "go ahead and ", "just ", "now ",
                      "i see ", "alright ", "all right ", "so ", "uh ", "um ", "hmm ", "wait ", "interesting ", "cool ", "great ", "nice ", "yeah ", "perfect ", "oh ", "and ", "also ", "then "]
            where t.hasPrefix(p) { t.removeFirst(p.count); changed = true }
            for s in [" please", " for me", " now", " thanks", " thank you"] where t.hasSuffix(s) { t.removeLast(s.count); changed = true }
        }
        return t.trimmingCharacters(in: .whitespaces)
    }

    /// Every part of a request when each one is simple ("Okay, close this tab and go back to Messages"), else nil.
    public static func parseAll(_ text: String) -> [QuickCommand]? {
        if let s = SystemCommand.parse(text) { return [.system(s)] }   // whole first: "a timer for 1 minute and 30 seconds"
        var t = " " + text.replacingOccurrences(of: "’", with: "'") + " "
        for sep in [", and then ", " and then ", ", then ", " then ", ", and ", " and ", ". ", "! ", "? ", "; "] {
            t = t.replacingOccurrences(of: sep, with: " \u{1F} ", options: .caseInsensitive)
        }
        let parts = t.components(separatedBy: "\u{1F}").map { normalize($0) }.filter { !$0.isEmpty && !fillers.contains($0) }
        guard !parts.isEmpty, parts.count <= 4 else { return nil }
        var out: [QuickCommand] = []
        for p in parts { guard let q = parse(p) else { return nil }; out.append(q) }
        return out
    }

    /// "Stop", "wait, stop": end the running task at once.
    /// Plain commands that are safe to accept from a voice Daedalus is only fairly sure about.
    public static func isKnown(_ text: String) -> Bool {
        if isStop(text) || parseAll(text) != nil { return true }
        let words = normalize(text).split(separator: " ")
        return words.count <= 5 && ["pause", "play", "resume", "stop", "mute", "unmute", "skip", "next"].contains(words.first.map(String.init) ?? "")
    }

    /// Whether these words will be carried out without the model. "Close this pop-up" reads like "close <app>", but no such app is open.
    @MainActor public static func runsHere(_ text: String) -> Bool {
        if isStop(text) { return true }
        guard let qs = parseAll(text) else { return false }
        return qs.allSatisfy { q in
            switch q {
            case .openApp(let n): return findApp(n) != nil || sites[n] != nil
            case .quit(let n, let exact): return runningApp(n, exact: exact) != nil
            default: return true
            }
        }
    }

    public static func isStop(_ text: String) -> Bool {
        let t = normalize(text)
        return ["stop", "stop it", "stop that", "stop scrolling", "stop stop", "cancel", "never mind", "nevermind", "hold on", "pause", "halt", "enough"].contains(t)
    }

    public static func parse(_ text: String) -> QuickCommand? {
        let t = normalize(text)
        guard !t.isEmpty, t.count <= 60 else { return nil }
        if let s = SystemCommand.parse(text) { return .system(s) }
        for k in keys where k.phrases.contains(t) { return .key(k.combo, done: k.done, browserOnly: k.browser) }
        if t.range(of: tabBarPattern, options: .regularExpression) != nil { return .zenTabs(named: t.split(separator: " ").contains { $0 == "zen" || $0 == "zen's" }) }
        let scrolls: [String: Int] = ["scroll": -10, "scroll down": -10, "scroll down more": -10, "keep scrolling": -10, "keep scrolling down": -10,
            "scroll more": -10, "page down": -20,
            "scroll up": 10, "scroll back up": 10, "keep scrolling up": 10, "page up": 20,
            "scroll down a lot": -20, "scroll up a lot": 20]
        if let dy = scrolls[t] { return .scroll(dy) }
        // "Scroll down just a little bit", "scroll a tiny bit up".
        if t.range(of: #"^scroll(?: back)?(?: down| up)?(?: just)? a (?:(?:little|tiny)(?: bit)?|bit)(?: more)?(?: down| up)?(?: more)?$"#, options: .regularExpression) != nil {
            return .scroll(t.contains(" up") ? 5 : -5)
        }
        // "Close Find My on my laptop screen": an app is the same app on any screen.
        if let r = t.range(of: #"^(?:close|quit|force quit|exit) .+(?= (?:on|from) (?:my |the )?(?:laptop|monitor|other screen|mac|computer)(?: screen)?$)"#, options: .regularExpression) { return parse(String(t[r])) }
        // More than one thing to do ("open Notes and make a list") is a real task.
        var body = t
        for p in ["switch back to ", "go back to ", "back to ", "switch to ", "go to ", "head to ", "take me to ", "return to "] where body.hasPrefix(p) { body.removeFirst(p.count) }
        if body.split(separator: " ").contains(where: { ["and", "then", "with", "about", "to", "in", "on", "from", "where", "that", "which", "if", "but", "also"].contains(String($0)) }) { return nil }
        func rest(after verbs: [String]) -> String? {
            for v in verbs where t.hasPrefix(v + " ") {
                var r = String(t.dropFirst(v.count + 1))
                for a in ["the ", "my ", "up "] where r.hasPrefix(a) { r.removeFirst(a.count) }
                for s in [" app", " application", " browser"] where r.hasSuffix(s) && r.count > s.count { r.removeLast(s.count) }
                r = r.trimmingCharacters(in: .whitespaces)
                return r.isEmpty || r.split(separator: " ").count > 4 ? nil : r
            }
            return nil
        }
        if let r = rest(after: ["quit", "force quit", "exit"]) { return .quit(r, exact: false) }
        if let r = rest(after: ["close"]) { return .quit(r, exact: true) }
        if let r = rest(after: ["open", "launch", "start", "switch back to", "go back to", "back to", "switch to", "go to", "head to", "take me to", "return to", "bring up", "pull up"]) {
            if isURL(r) { return .openURL(r.hasPrefix("http") ? r : "https://" + r) }
            if r.split(separator: " ").count > 3 || ["it", "this", "that", "a", "new"].contains(r) { return nil }
            return .openApp(r)
        }
        return nil
    }

    static func isURL(_ s: String) -> Bool {
        if s.hasPrefix("http://") || s.hasPrefix("https://") { return !s.contains(" ") }
        guard !s.contains(" "), let dot = s.lastIndex(of: "."), s.firstIndex(of: ".") != s.startIndex else { return false }
        let tld = s[s.index(after: dot)...].prefix { $0 != "/" }
        return tld.count >= 2 && tld.allSatisfy(\.isLetter)
    }

    // MARK: Finding apps

    nonisolated(unsafe) static var installed: [(name: String, url: URL)]?
    private static let installedLock = NSLock()

    /// Apps in the usual folders, by their file name ("Google Chrome").
    static func installedApps() -> [(name: String, url: URL)] {
        installedLock.lock(); defer { installedLock.unlock() }
        if let c = installed { return c }
        let fm = FileManager.default
        var out: [(String, URL)] = []
        let dirs = ["/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities",
                    "/System/Library/CoreServices/Applications", NSHomeDirectory() + "/Applications"]
        for d in dirs {
            for f in (try? fm.contentsOfDirectory(atPath: d)) ?? [] where f.hasSuffix(".app") {
                out.append((String(f.dropLast(4)), URL(fileURLWithPath: d).appendingPathComponent(f)))
            }
        }
        out.append(("Finder", URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")))
        installed = out
        return out
    }

    static func squash(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }

    /// One app matching a spoken name: an exact name, else the only app with that whole word in its name
    /// ("chrome" → Google Chrome). nil when there's no match or several.
    public static func bestMatch(_ spoken: String, in names: [String]) -> String? {
        let q = squash(spoken)
        guard !q.isEmpty else { return nil }
        if let n = names.first(where: { squash($0) == q }) { return n }
        let words = Set(spoken.lowercased().split(separator: " ").map(String.init))
        let hits = Set(names.filter { name in
            let w = name.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
            return words.count == 1 ? w.contains(q) : Set(w).isSuperset(of: words)
        })
        return hits.count == 1 ? hits.first : nil
    }

    static func findApp(_ spoken: String) -> URL? {
        let running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        let runNames = running.compactMap(\.localizedName)
        if let n = bestMatch(spoken, in: runNames), let u = running.first(where: { $0.localizedName == n })?.bundleURL { return u }
        let apps = installedApps()
        guard let n = bestMatch(spoken, in: apps.map(\.name)) else { return nil }
        return apps.first { $0.name == n }?.url
    }

    static func runningApp(_ spoken: String, exact: Bool) -> NSRunningApplication? {
        let running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && $0.processIdentifier != getpid() }
        let names = running.compactMap(\.localizedName)
        let spoken = squash(spoken) == "settings" ? "system settings" : spoken
        // "Apple Maps" is called Maps.
        let n = exact ? names.first { squash($0) == squash(spoken) || "apple" + squash($0) == squash(spoken) } : bestMatch(spoken, in: names)
        return n.flatMap { n in running.first { $0.localizedName == n } }
    }
}
