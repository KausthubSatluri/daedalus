import AppKit
import PDFKit
import WebKit

/// Reads web pages out of sight, several at once: their words go to the model instead of a screenshot of each. Two pages opened, waited for
/// and looked at one after the other took 10 s; read this way they take about as long as the slowest one, 1-2 s.
/// Pages load in a fresh, private browser view: no sign-ins, cookies or history of the user's.
@MainActor public final class WebReader: NSObject {
    public struct Page: Sendable { public let url: String, title: String, text: String, links: [String]; public let seconds: Double; public let problem: String? }
    /// One request in {"read":[...]}: an address, and words to look for on a long page.
    public struct Want: Sendable, Equatable { public let url: String, find: [String]; public init(url: String, find: [String]) { self.url = url; self.find = find } }

    /// {"read":["https://a","https://b | height, floors"]} or a single string.
    nonisolated public static func wants(_ v: Any?) -> [Want]? {
        let list = (v as? [Any]) ?? (v as? String).map { [$0] } ?? []
        let out: [Want] = list.compactMap { item in
            guard let s = item as? String, !s.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            let parts = s.components(separatedBy: " | ")
            var u = parts[0].trimmingCharacters(in: .whitespaces)
            if !u.contains("://") { u = u.contains(".") && !u.contains(" ") ? "https://" + u : "https://www.google.com/search?q=" + (u.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "") }
            guard let url = URL(string: u) ?? u.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed).flatMap(URL.init), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
            let words = parts.dropFirst().joined(separator: ",").split(whereSeparator: { ",;".contains($0) }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.count > 1 }
            return Want(url: url.absoluteString, find: words)
        }
        return out.isEmpty || out.count != list.count ? nil : Array(out.prefix(12))
    }

    public static func read(_ wants: [Want], limit: Double = 7) async -> [Page] {
        await withTaskGroup(of: (Int, Page).self) { g in
            let rush = Rush()
            for (i, w) in wants.enumerated() { g.addTask { (i, await WebReader.one(w, limit: limit, rush: rush)) } }
            var out: [(Int, Page)] = []
            for await p in g {
                out.append(p)
                // One slow site doesn't hold up the rest: once half are in, the others get twice that long, at least 1.5 s more.
                if out.count * 2 >= wants.count, rush.by == nil { rush.by = Date() + max(1.5, p.1.seconds) }
            }
            return out.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    /// After Google asked for a human check, plain searches go to another search engine for half an hour.
    private(set) static var googleRest = Date.distantPast

    /// A page that isn't the page: blocked on this Mac, or a check only the person can pass. Never worked around.
    nonisolated public static func refusal(_ text: String, address: String) -> String? {
        if text.count < 200, text.hasPrefix("Website Not Allowed") || text.contains("is a restricted website") {
            return "this Mac's Screen Time settings don't allow this website. Tell the user that; don't look for another way to it"
        }
        if address.contains("google.") && address.contains("/sorry/") || text.count < 1200 && text.contains("unusual traffic from your computer network") {
            return "Google wants a human check, which only the person can do. Don't retry Google; other sites or plain phrases still work"
        }
        return nil
    }

    private final class Rush { var by: Date? }

    /// The page's words, and where its main links go (for following a search result).
    private static let script = """
    (() => { const b = document.body; if (!b) return {t:'',s:'',l:[]};
      const m = document.querySelector('main, [role=main], #search, article'); let t = m && m.innerText.length > 400 ? m.innerText : b.innerText;
      const h = location.hostname; const seen = new Set(); const l = [];
      if (h.includes('google.') && location.pathname === '/search') {
        for (const a of document.querySelectorAll('a[href]')) { const t3 = a.querySelector('h3'); if (!t3 || seen.has(a.href)) continue; seen.add(a.href);
          const site = (a.innerText.split('\\n').find(x => /^(https?:\\/\\/)?[\\w-]+(\\.[\\w-]+)+/.test(x.trim())) || '').trim().split(/[ \\/›]/).filter(x => x.includes('.'))[0] || ''; l.push(t3.innerText.slice(0,70) + ' · ' + site + ' -> ' + a.href); if (l.length >= 8) break; }
      } else for (const a of (m || b).querySelectorAll('a[href^=http]')) { const x = a.innerText.trim().split('\\n')[0]; const u = a.href.split('#')[0];
        if (x.length < 12 || seen.has(u) || u.length > 220 || (h.includes('google.') && u.includes('google.'))) continue; seen.add(u); l.push(x.slice(0,70) + ' -> ' + u); if (l.length >= 14) break; }
      return {t: t, s: document.title, l: l, p: document.contentType === 'application/pdf'}; })()
    """

    private static func one(_ w: Want, limit: Double, rush: Rush) async -> Page {
        let t0 = Date()
        func age() -> Double { Date().timeIntervalSince(t0) }
        var w = w
        // Only plain phrases, which leave the choice of search engine to Daedalus.
        if Date() < googleRest, w.url.hasPrefix("https://www.google.com/search?q=") { w = Want(url: w.url.replacingOccurrences(of: "https://www.google.com/search?q=", with: "https://duckduckgo.com/?q="), find: w.find) }
        guard let url = URL(string: w.url) else { return Page(url: w.url, title: "", text: "", links: [], seconds: 0, problem: "not an address") }
        if url.path.lowercased().hasSuffix(".pdf") { return await pdf(url, w, t0, limit) }
        let c = WKWebViewConfiguration()
        c.websiteDataStore = .nonPersistent(); c.mediaTypesRequiringUserActionForPlayback = .all
        // Pages can't look for devices on the local network (macOS would ask the user), play sound or open windows.
        c.userContentController.addUserScript(WKUserScript(source: "for (const k of ['RTCPeerConnection','webkitRTCPeerConnection']) try { delete window[k]; window[k] = undefined } catch (e) {}", injectionTime: .atDocumentStart, forMainFrameOnly: false))
        c.preferences.javaScriptCanOpenWindowsAutomatically = false
        let v = WKWebView(frame: NSRect(x: 0, y: 0, width: 1280, height: 2400), configuration: c)
        v.load(URLRequest(url: url, timeoutInterval: limit))
        defer { v.stopLoading() }
        var last = "", still = age(), title = "", links: [String] = []
        while age() < limit, !Task.isCancelled, rush.by.map({ Date() < $0 }) ?? true {
            try? await Task.sleep(nanoseconds: 100_000_000)
            guard let r = (try? await v.evaluateJavaScript(script)) as? [String: Any], let t = r["t"] as? String else { continue }
            if r["p"] as? Bool == true { return await pdf(v.url ?? url, w, t0, limit) }
            title = r["s"] as? String ?? ""; links = r["l"] as? [String] ?? []
            if abs(t.count - last.count) > max(3, last.count / 100) { still = age() }
            last = t
            if let why = Self.refusal(t, address: v.url?.absoluteString ?? "") {
                if why.contains("human check") { googleRest = Date() + 1800 }
                return Page(url: w.url, title: title, text: "", links: [], seconds: age(), problem: why)
            }
            let found = w.find.isEmpty || w.find.contains { t.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
            // Enough words, and no more arriving. What was asked for already showing needs less patience.
            if t.count > 250, age() - still > (found && !w.find.isEmpty ? 0.15 : v.isLoading ? 0.6 : 0.3), found || (!v.isLoading && age() - still > 1.2) { break }
        }
        let text = excerpt(last, find: w.find)
        return Page(url: v.url?.absoluteString ?? w.url, title: title, text: text, links: links, seconds: age(), problem: last.count < 40 ? "nothing readable came in time" : nil)
    }

    /// A PDF's words: the browser view shows its pages as pictures, without text.
    nonisolated private static func pdf(_ url: URL, _ w: Want, _ t0: Date, _ limit: Double) async -> Page {
        func page(_ text: String, _ title: String, _ problem: String?) -> Page { Page(url: url.absoluteString, title: title, text: text, links: [], seconds: Date().timeIntervalSince(t0), problem: problem) }
        let s = URLSessionConfiguration.ephemeral; s.timeoutIntervalForResource = limit + 3
        guard let (data, _) = try? await URLSession(configuration: s).data(from: url) else { return page("", "", "the PDF didn't load in time") }
        guard data.count < 40_000_000, let d = PDFDocument(data: data) else { return page("", "", "the PDF couldn't be read") }
        let text = (0..<min(d.pageCount, 80)).compactMap { d.page(at: $0)?.string }.joined(separator: "\n")
        return page(excerpt(text, find: w.find, cap: 7000), d.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String ?? url.lastPathComponent, text.count < 40 ? "this PDF is pictures of text: open it on screen instead" : nil)
    }

    /// A long page cut to what matters: its beginning, and the passages around the words looked for.
    nonisolated public static func excerpt(_ raw: String, find asked: [String], cap: Int = 5000) -> String {
        func has(_ w: String) -> Bool { raw.range(of: w, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        // "tallest buildings height year" isn't on any page as a phrase: then its words, and with none of those, the page's beginning.
        var find: [String] = []
        for w in asked where !find.contains(w) { if has(w) { find.append(w) } else { find += w.split(separator: " ").map(String.init).filter { $0.count > 3 && has($0) && !find.contains($0) } } }
        let lines = raw.split(separator: "\n").map { $0.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\u{a0}" }).joined(separator: " ") }.filter { !$0.isEmpty }
        let t = lines.joined(separator: "\n")
        guard t.count > cap else { return t }
        guard !find.isEmpty else { return String(t.prefix(cap)) + " …" }
        let chars = Array(t); var keep = [Range<Int>](); keep.append(0..<700)
        let each = max(2, 10 / find.count)
        for word in find {
            var from = t.startIndex, n = 0
            while n < each, let r = t.range(of: word, options: [.caseInsensitive, .diacriticInsensitive], range: from..<t.endIndex) {
                let at = t.distance(from: t.startIndex, to: r.lowerBound)
                from = t.index(r.upperBound, offsetBy: 250, limitedBy: t.endIndex) ?? t.endIndex
                keep.append(max(0, at - 160)..<min(chars.count, at + 320)); n += 1
            }
        }
        var out = "", end = 0, first = true
        for r in keep.sorted(by: { $0.lowerBound < $1.lowerBound }) where r.upperBound > end {
            let a = max(r.lowerBound, end); if !first && a > end { out += "\n…\n" }
            out += String(chars[a..<min(r.upperBound, chars.count)]); end = r.upperBound; first = false
            if out.count > cap { break }
        }
        return out
    }

    nonisolated public static func report(_ pages: [Page]) -> String {
        pages.enumerated().map { i, p in
            "[Page \(i + 1)] \(p.url.prefix(200)) — \(p.title.prefix(100))\n" + (p.problem ?? p.text) + (p.links.isEmpty ? "" : "\nLinks: " + p.links.map { $0.contains("google.com/url?") ? $0.components(separatedBy: " -> ")[0] : $0 }.joined(separator: "; "))
        }.joined(separator: "\n\n")
    }
}

/// A new document with its text, in one action: opening the app, waiting for the empty document and typing took 4 s and several guesses.
enum NewDocument {
    /// Formatted text goes in through the clipboard, which gets its old contents back.
    @MainActor private static func paste(html: String, input: InputDriver) async -> Bool {
        // Line breaks written as line breaks: four lines of a poem ran together into one.
        let html = html.replacingOccurrences(of: #"(?<![>\s])[ \t]*\r?\n[ \t]*(?![<\s])"#, with: "<br>", options: .regularExpression)
        let page = "<meta charset='utf-8'><style>body{font:13px 'Helvetica Neue',Helvetica}</style>" + html
        guard let s = try? NSMutableAttributedString(data: Data(page.utf8), options: [.documentType: NSAttributedString.DocumentType.html, .characterEncoding: String.Encoding.utf8.rawValue], documentAttributes: nil),
              { s.mutableString.replaceOccurrences(of: "\u{2028}", with: "\n", range: NSRange(location: 0, length: s.length)); return true }(),
              let rtf = try? s.data(from: NSRange(location: 0, length: s.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]) else { return false }
        let pb = NSPasteboard.general   // (line separators are made real line breaks above)
        let old = (pb.pasteboardItems ?? []).map { item in item.types.compactMap { t in item.data(forType: t).map { (t, $0) } } }
        pb.clearContents(); pb.setData(rtf, forType: .rtf); pb.setString(s.string, forType: .string)
        await input.key("cmd+v")
        try? await Task.sleep(nanoseconds: 250_000_000)
        pb.clearContents()
        pb.writeObjects(old.map { parts in let i = NSPasteboardItem(); for (t, d) in parts { i.setData(d, forType: t) }; return i })
        return true
    }

    /// Nil when the text is in; otherwise what went wrong.
    static func make(app name: String, text: String, input: InputDriver) async -> String? {
        guard let url = QuickCommand.findApp(name.lowercased().replacingOccurrences(of: ".app", with: "")) else { return "no app named \"\(name)\"" }
        let cfg = NSWorkspace.OpenConfiguration(); cfg.activates = true
        guard let app = try? await NSWorkspace.shared.openApplication(at: url, configuration: cfg) else { return "\(name) couldn't be opened" }
        let pid = app.processIdentifier, start = Date()
        func age() -> Double { Date().timeIntervalSince(start) }
        while age() < 6, NSWorkspace.shared.frontmostApplication?.processIdentifier != pid { try? await Task.sleep(nanoseconds: 25_000_000) }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return "\(name) was opened but isn't in front" }
        let ax = AXUIElementCreateApplication(pid); AXUIElementSetMessagingTimeout(ax, 0.5)
        func field() -> (AXUIElement, String)? {
            guard let f = UIElements.attr(ax, kAXFocusedUIElementAttribute) else { return nil }
            let e = f as! AXUIElement
            guard let role = UIElements.attr(e, kAXRoleAttribute) as? String, role == kAXTextAreaRole as String else { return nil }
            return (e, UIElements.attr(e, kAXValueAttribute) as? String ?? "")
        }
        func title(_ w: AXUIElement) -> String { UIElements.attr(w, kAXTitleAttribute) as? String ?? "" }
        func button(_ name: String, in w: AXUIElement) -> AXUIElement? {
            var queue = [w], i = 0
            while i < queue.count, i < 250 {
                let e = queue[i]; i += 1
                if UIElements.attr(e, kAXRoleAttribute) as? String == kAXButtonRole as String, title(e) == name, (UIElements.attr(e, kAXEnabledAttribute) as? Bool) != false { return e }
                queue += (UIElements.attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? []
            }
            return nil
        }
        var chose = false
        let old = field()?.0
        input.keyTarget = pid
        await input.key("cmd+n")
        let asked = age()
        var again = false
        while age() - asked < 6 {
            if let (e, value) = field(), value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, old == nil || !CFEqual(old!, e) || age() - asked > 0.8 {
                if text.hasPrefix("<") {
                    guard await paste(html: text, input: input) else { return "the formatted text couldn't be made: send it as plain text" }
                    for _ in 0..<20 { try? await Task.sleep(nanoseconds: 50_000_000); if let now = field()?.1, now.count > 3 { return nil } }
                    return "the text may not have arrived: look"
                }
                if AXUIElementSetAttributeValue(e, kAXSelectedTextAttribute as CFString, text as CFString) == .success {
                    try? await Task.sleep(nanoseconds: 60_000_000)
                    if let now = UIElements.attr(e, kAXValueAttribute) as? String, now.contains(text.prefix(20)) { return nil }
                }
                await input.type(text)
                try? await Task.sleep(nanoseconds: 150_000_000)
                return (field()?.1.isEmpty ?? true) ? "the text may not have arrived: look" : nil
            }
            // Pages and others first ask which template: the blank one is already chosen.
            if !chose, age() - asked > 0.25, let w = UIElements.attr(ax, kAXFocusedWindowAttribute), let b = button("Create", in: w as! AXUIElement) {
                chose = true; again = true
                let before = title(w as! AXUIElement)
                AXUIElementPerformAction(b, kAXPressAction as CFString)
                for _ in 0..<100 {   // the new document's own window
                    try? await Task.sleep(nanoseconds: 60_000_000)
                    if let n = UIElements.attr(ax, kAXFocusedWindowAttribute), !CFEqual(n, w), !title(n as! AXUIElement).isEmpty, title(n as! AXUIElement) != before { break }
                }
                try? await Task.sleep(nanoseconds: 250_000_000)
                if field() == nil {
                    // The caret is already in the page; it just doesn't say so. Type, then look for the words.
                    if text.hasPrefix("<") { guard await paste(html: text, input: input) else { return "the formatted text couldn't be made: send it as plain text" } } else { await input.type(text) }
                    let word = text.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression).split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
                    for _ in 0..<12 {
                        try? await Task.sleep(nanoseconds: 100_000_000)
                        if let l = Optional(AXTree.shared.look(pid: pid, all: true, max: 300, budget: 0.6, textLimit: 2000)), l.items.contains(where: { ($0.value + $0.label).contains(word) }) { return nil }
                    }
                    return "the text may not have arrived: look"
                }
            }
            // A freshly started app can miss the first cmd+n.
            if !again, age() - asked > 1.5 { again = true; await input.key("cmd+n") }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        return "\(name) is open, but no empty document with a text field appeared: look, then type"
    }
}
