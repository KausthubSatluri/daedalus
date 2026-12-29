import Foundation

/// Mac controls, quick answers and small tools that need no screen and no model: "volume 25%", "dim the screen",
/// "next song", "put this on the left half", "set a 10 minute timer", "what's 18% of 64".
/// Every phrase must match whole; anything else goes to the model.
public enum SystemCommand: Equatable, Sendable {
    public enum Level: String, Sendable { case volume, brightness, keyboard }
    public enum Change: Equatable, Sendable { case set(Int), by(Int), read }
    public enum Switch: String, Sendable { case dark, nightShift, trueTone, bluetooth, wifi, focus }
    public enum Media: Int, Sendable { case play = 0, pause = 1, next = 4, previous = 5 }
    public enum Place: String, Sendable { case left, right, top, bottom, full, center }
    public enum Fact: String, Sendable { case battery, batteryHealth, usage, usageHere, usageOpen, time, date, wifi, storage, song, output }

    case level(Level, Change)
    case mute(Bool)
    case toggle(Switch, Bool?)              // nil: the other way round
    case output(String)
    case media(Media)
    case place(Place, app: String?)
    case toScreen(String, app: String?)     // "monitor" or "laptop"
    case hideOthers, unhide, showDesktop
    case missionControl(Bool?)              // open, close, or nil: whichever it isn't
    case fixDock                            // the empty strip a hidden Dock leaves behind
    case fact(Fact)
    case answer(String)                     // worked out while reading it: math, conversions
    case timer(Int, label: String?), cancelTimers, timersLeft
    case screenshot(clipboard: Bool)
    case lock, displayOff, sleep
    case awake(Int?), allowSleep            // seconds, nil: until told otherwise
    case folder(String)
    case creep(down: Bool), creepSpeed(Double)

    /// Safe to do in the middle of a running task without disturbing it.
    public var independent: Bool {
        switch self {
        case .place, .toScreen, .fixDock, .hideOthers, .unhide, .showDesktop, .folder, .creep, .creepSpeed, .lock, .displayOff: return false
        case .toggle(.wifi, _): return false
        default: return true
        }
    }

    // MARK: Matching

    /// The groups of a whole-string match ("" for a group that didn't take part), or nil.
    static func match(_ pattern: String, _ s: String) -> [String]? {
        guard let re = try? NSRegularExpression(pattern: "^(?:" + pattern + ")$"),
              let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) else { return nil }
        return (0..<m.numberOfRanges).map { Range(m.range(at: $0), in: s).map { String(s[$0]) } ?? "" }
    }
    static func replace(_ pattern: String, _ with: String, _ s: String) -> String { s.replacingOccurrences(of: pattern, with: with, options: .regularExpression) }

    static let ones = ["zero": 0, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10, "eleven": 11,
                       "twelve": 12, "thirteen": 13, "fourteen": 14, "fifteen": 15, "sixteen": 16, "seventeen": 17, "eighteen": 18, "nineteen": 19]
    static let tens = ["twenty": 20, "thirty": 30, "forty": 40, "fifty": 50, "sixty": 60, "seventy": 70, "eighty": 80, "ninety": 90]

    /// "twenty five percent" → "25%", "1,000" → "1000".
    static func numbers(_ s: String) -> String {
        var t = replace(#"(?<=\d),(?=\d{3})"#, "", s.lowercased().replacingOccurrences(of: "’", with: "'"))
        t = replace(#"(?<=[a-z])-(?=[a-z])"#, " ", t)
        var out: [String] = []
        let words = t.split(separator: " ").map(String.init)
        var i = 0
        func bare(_ w: String) -> (String, String) { let core = w.trimmingCharacters(in: CharacterSet(charactersIn: ".,?!")); return (core, String(w.dropFirst(core.count))) }
        while i < words.count {
            let (w, end) = bare(words[i])
            if let ten = tens[w] {
                if end.isEmpty, i + 1 < words.count, case let (n, e2) = bare(words[i + 1]), let one = ones[n], (1...9).contains(one) { out.append("\(ten + one)\(e2)"); i += 2 }
                else { out.append("\(ten)\(end)"); i += 1 }
            } else if let one = ones[w] { out.append("\(one)\(end)"); i += 1 }
            else if w == "hundred", let last = out.last, let n = Int(last) { out[out.count - 1] = "\(n * 100)\(end)"; i += 1 }
            else { out.append(words[i]); i += 1 }
        }
        t = out.joined(separator: " ")
        t = replace(#"\ba hundred\b"#, "100", t)
        t = replace(#"(\d+) 100\b"#, "$100", t)
        return replace(#"(?<=\d) ?(percent|per cent|%)"#, "%", t)
    }

    static func spoken(_ n: Double) -> String {
        let f = NumberFormatter(); f.numberStyle = .decimal; f.locale = Locale(identifier: "en_US")
        f.maximumFractionDigits = abs(n) >= 1 || n == 0 ? 2 : 4
        return f.string(from: NSNumber(value: n)) ?? "\(n)"
    }

    // MARK: Phrases

    public static func parse(_ text: String) -> SystemCommand? {
        let t = replace(#"^(?:i want (?:you )?to|let's|i'd like (?:you )?to) (?=\w)(?!to\b)"#, "", QuickCommand.normalize(numbers(text)))
        guard !t.isEmpty, t.count <= 90 else { return nil }
        return plain(t) ?? media(t) ?? switches(t) ?? level(t) ?? timer(t) ?? window(t) ?? tools(t) ?? math(t) ?? convert(t)
    }

    private static let agy = "anti[- ]?gravity(?:'s)?", limits = "(?:current )?(?:usage|quota)(?: limits?| statistics| stats)?(?: left)?"
    static let facts: [(String, Fact)] = [
        // Antigravity's limits. "Check my usage" alone means its only while it's in front.
        ("(?:open|go to|go back to|switch to|back to) \(agy) and (?:then )?(?:check|show me|tell me|see) (?:my \(limits)|how much usage i have(?: left)?)", .usageOpen),
        ("(?:in \(agy),? )?(?:(?:check|show me|tell me|see|what's|what is|what are|how's|how is) )?(?:my |the )?\(agy) \(limits)(?: looking| looking like)?|(?:check|what's|what is|what are|how's|how are) my \(limits) (?:on|in|for|with) \(agy)|how much (?:\(agy) usage|usage) do i have(?: left)? (?:on|in|for|with) \(agy)|how much \(agy) usage do i have(?: left)?|in \(agy),? (?:can you )?check (?:my \(limits)|how much usage i have(?: left)?)", .usage),
        ("(?:check|what's|what is|how's) my \(limits)|(?:check )?how much usage (?:do i have|i have)(?: left)?", .usageHere),
        (#"(?:(?:what's|what is|what are|how's|how is|check|show me|tell me) )?(?:my |the )?(?:mac's |laptop's |macbook's )?battery(?:'s)? (?:health|condition|cycles?|cycle count|maximum capacity|max capacity)(?: and (?:health|condition|cycle count|cycles|maximum capacity|max capacity))?|how many (?:battery )?cycles (?:does|has|is) my battery (?:have|had|at|on)|how healthy is my battery"#, .batteryHealth),
        (#"battery|(?:what's|what is|how's|how is|check) (?:my |the )?battery(?: life| level| percentage| at)*|how much battery(?: life)?(?: do i have| is)?(?: left)?|what battery (?:am i at|percentage am i at)"#, .battery),
        (#"(?:what time is it|what's the time|what is the time|tell me the time|time)(?: right)?"#, .time),
        (#"what's the date(?: today)?|what is the date(?: today)?|what's today's date|what is today's date|what day is it(?: today)?|what day is today|what's today"#, .date),
        (#"(?:what|which) (?:wi-?fi|wi fi|network)(?: network)?(?: am i (?:on|connected to|using))|what's (?:my|the) (?:wi-?fi|wi fi|network)(?: name| network)?"#, .wifi),
        (#"how much (?:free )?(?:storage|space|disk space|storage space)(?: space)?(?: do i have| is)?(?: left| free| available| remaining)?(?: on (?:my|this) (?:mac|laptop|computer))?|what's my (?:free )?storage"#, .storage),
        (#"what song is (?:this|playing|that|it)|what's playing(?: right)?|what's this song|what(?:'s| is) the name of this song|what am i listening to|who(?:'s| is) this song by|who sings this(?: song)?"#, .song),
        (#"what (?:speaker|speakers|audio output|output|sound output) am i using|where is (?:the |my )?(?:sound|audio) (?:playing|coming out)"#, .output),
    ]

    static func plain(_ t: String) -> SystemCommand? {
        for (p, f) in facts where match(p, t) != nil { return .fact(f) }
        let mc = #"(?:the )?(?:mission|missing) controls?"#
        if match("(?:close|exit|leave|quit|hide|dismiss|get out of|turn off) \(mc)|\(mc) (?:off|close)", t) != nil { return .missionControl(false) }
        if match("(?:open|show|show me|go to|enter|start|launch|open up|bring up|pull up|turn on) \(mc)(?: again)?|(?:show|show me|see) all (?:of )?(?:the |my )?(?:open )?windows", t) != nil { return .missionControl(true) }
        if match("(?:toggle )?\(mc)", t) != nil { return .missionControl(nil) }
        // "Dock" alone, also written "doc": the two sound the same.
        if match(#"dock?|(?:fix|reset) (?:the |my )?dock(?: gap)?|dock (?:fix|gap)"#, t) != nil { return .fixDock }
        if match(#"(?:show me|show|go to|see) (?:the |my )?desktop"#, t) != nil { return .showDesktop }
        if match(#"hide (?:everything else|(?:all )?(?:the |my )?other (?:apps|windows)|everything but this|everything except this)"#, t) != nil { return .hideOthers }
        if match(#"(?:unhide|show) (?:everything|all(?: my| the)?(?: other)? apps)(?: again)?|bring (?:everything|(?:the |my )?other (?:apps|windows)) back|bring back (?:everything|(?:the |my )?other (?:apps|windows))"#, t) != nil { return .unhide }
        if match(#"lock (?:my |the )?(?:screen|mac|computer|laptop)"#, t) != nil { return .lock }
        // "Go to sleep" alone is for Daedalus (`WakeWord.isDismissal`).
        let mac = #"(?:my |the |this )?(?:mac|macbook|computer|laptop)"#
        if match("sleep(?: \(mac))?(?: now)?|(?:put|send) (?:\(mac)|it) to sleep(?: now)?|make \(mac) (?:go to )?sleep(?: now)?|\(mac) (?:go to )?sleep", t) != nil { return .sleep }
        if match(#"turn (?:off )?(?:my |the )?(?:screen|display|displays|screens)(?: off)?|put (?:my |the )?(?:screen|display) to sleep|sleep (?:my |the )?(?:screen|display)"#, t) != nil, t.contains("off") || t.contains("sleep") { return .displayOff }
        return nil
    }

    static func media(_ t: String) -> SystemCommand? {
        let thing = #"(?:(?:the|my|this|that) )?(?:music|song|video|track|playback|podcast|spotify|audio|youtube video)"#
        if match("pause(?: it| this| that)?|(?:pause|stop|stop playing) \(thing)", t) != nil { return .media(.pause) }
        if match("play|resume|unpause|press play|hit play|(?:play|resume|unpause|continue|keep playing) (?:it|(?:the|my|this) (?:music|song|video|track|podcast)|music)(?: again)?|keep playing|resume playback", t) != nil { return .media(.play) }
        if match(#"(?:next|skip)(?: this| the| to the next)? (?:song|track|one|1)|skip (?:this|it|that)|(?:play|go to|skip to) the next (?:song|track|one|1)"#, t) != nil { return .media(.next) }
        if match(#"(?:previous|last) (?:song|track)|(?:play|go to|go back to) the (?:previous|last) (?:song|track|one)|go back (?:a|one|1) (?:song|track)"#, t) != nil { return .media(.previous) }
        return nil
    }

    static func switches(_ t: String) -> SystemCommand? {
        let names: [(String, Switch)] = [("dark mode", .dark), ("night ?shift", .nightShift), ("true ?tone", .trueTone), ("blue ?tooth", .bluetooth),
                                         ("wi-?fi|wi fi|the internet", .wifi), ("do not disturb|don't disturb|dnd|focus(?: mode)?", .focus)]
        if match(#"(?:(?:turn on|switch to|go to|change to|use|go|enable|put it in) )?light mode(?: on)?"#, t) != nil { return .toggle(.dark, false) }
        if match(#"(?:switch to|go to|change to|use|go|put it in) dark mode|dark mode"#, t) != nil { return .toggle(.dark, true) }
        for (n, s) in names {
            let x = "(?:my |the )?(?:\(n))"
            if match("(?:turn on|switch on|enable|start) \(x)|(?:turn|switch) \(x)(?: back)? on|\(x) on", t) != nil { return .toggle(s, true) }
            if match("(?:turn off|switch off|disable|stop) \(x)|(?:turn|switch) \(x)(?: back)? off|\(x) off", t) != nil { return .toggle(s, false) }
            if match("toggle \(x)", t) != nil { return .toggle(s, nil) }
        }
        // Where the sound goes: only for names that can't be an app ("switch to my AirPods").
        let devices = #"(?:(?:laptop|mac|macbook|built in|internal|computer|monitor|bluetooth) )?(?:speakers?|headphones?|air ?pods?|airpods (?:pro|max)|ear ?buds|earphones|headset)"#
        if let m = match(#"(?:switch|change|set|move|use|send|play|put)(?: (?:the|my))?(?: (?:sound|audio|output|music|it|sound output|audio output))?(?: (?:to|on|through|with|over))? (?:(?:the|my) )?("# + devices + ")", t) { return .output(m[1]) }
        if let m = match(#"(?:switch|change|set|move|send|play|put) (?:the |my )?(?:sound|audio|output|sound output|audio output)(?: output)? (?:to|on|through|over) (?:(?:the|my) )?([\w' -]{2,30})"#, t), match(#"\d+%?|max|half|full|zero|mute"#, m[1]) == nil { return .output(m[1]) }
        return nil
    }

    static func level(_ t: String) -> SystemCommand? {
        if match(#"(?:mute|mute (?:it|this|that|the (?:sound|volume|audio|music|video|mac|computer)|my (?:mac|computer|laptop|volume|sound))|turn (?:the |my )?(?:volume|sound) off|turn off (?:the |my )?(?:volume|sound)|silence)"#, t) != nil { return .mute(true) }
        if match(#"(?:unmute|unmute (?:it|this|that|the (?:sound|volume|audio|music|video|mac|computer)|my (?:mac|computer|laptop|volume|sound))|turn (?:the |my )?(?:volume|sound) (?:back )?on|turn (?:back )?on (?:the |my )?(?:volume|sound))"#, t) != nil { return .mute(false) }
        // Swap what's being changed for "X", then read the change.
        let targets: [(String, Level)] = [
            (#"(?:the |my )?(?:keyboard(?:'s)? ?(?:back ?light(?:ing)?|brightness|lights?)(?: brightness| level)?|(?:brightness|back ?light|lights?) (?:of|on) (?:the |my )?keyboard|back ?light|key lights?)"#, .keyboard),
            (#"(?:the |my )?(?:volume|sound(?: level)?|audio(?: level)?)(?: level)?"#, .volume),
            (#"(?:the |my )?(?:laptop(?:'s)? |mac(?:'s)? )?(?:(?:screen|display)(?:'s)? brightness|brightness(?: (?:of|on) (?:the |my )?(?:laptop|screen|display|laptop screen))?|(?:laptop )?screen|display)"#, .brightness),
        ]
        var x = t, what: Level?
        for (p, l) in targets {
            guard let r = x.range(of: "(?<![\\w'])(?:" + p + ")(?![\\w'])", options: .regularExpression) else { continue }
            x.replaceSubrange(r, with: "X"); what = l; break
        }
        if what == nil {   // "turn it up", "louder": the sound; "brighter": the screen
            if match(#"(?:make (?:it|this) )?(?:a (?:bit|little)(?: bit)? |a lot |much |even |way )?(?:louder|quieter|softer)(?: please)?"#, t) != nil { what = .volume; x = t.hasPrefix("make") ? t : "make it " + t }
            else if match(#"(?:make (?:it|this) )?(?:a (?:bit|little)(?: bit)? |a lot |much |even |way )?(?:brighter|dimmer|darker)"#, t) != nil { what = .brightness; x = t.hasPrefix("make") ? t : "make it " + t }
            else if let r = t.range(of: #"^(?:turn|crank|bring) (?:it|this|that)(?= )"#, options: .regularExpression) { what = .volume; x = t.replacingCharacters(in: r, with: "turn X") }
            x = x.replacingOccurrences(of: "make it ", with: "make X ").replacingOccurrences(of: "make this ", with: "make X ")
            if what != nil, match(#"turn X (?:up|down)(?: .*)?|make X .*"#, x) == nil { return nil }
        }
        guard let what else { return nil }
        if match(#"(?:what's|what is|check|how much is) X(?: at| set to| level)?|how (?:loud|bright) is X"#, x) != nil { return .level(what, .read) }
        // "by 10%", "a bit", "a lot"
        let some = #"(?: (?:by )?(a (?:little|bit|little bit|tiny bit|tad|touch)|slightly|some|a lot|way|much more|more|(?:by )?\d{1,3}%?))?"#
        func amount(_ s: String) -> Int {
            if let n = Int(s.filter(\.isNumber)) { return min(100, n) }
            if s.contains("lot") || s.contains("way") || s.contains("much") { return 30 }
            return s.contains("bit") || s.contains("little") || s.contains("slightly") || s.contains("tad") || s.contains("touch") ? 7 : 12
        }
        let verb = #"(?:(?:set|turn|put|change|make|bring|lower|raise|increase|decrease|crank|drop|reduce|dim|move|get|keep) )?"#
        let toward = #"(?: (?:up|down|back|back up|back down))?(?: level)?(?: (?:to around|to about|to roughly|to exactly|to|at around|at about|at|around|about))?"#
        // "up 20%" is relative, "up to 20%" is not.
        if let m = match("(?:turn |bring |crank |move |push |pump |put )?X (up|down)" + some, x) ?? match("(?:turn|bring|crank|move|push|pump) (up|down) X" + some, x) {
            return .level(what, .by(m[1] == "up" ? amount(m[2]) : -amount(m[2])))
        }
        if let m = match("(?:raise|increase|boost|brighten) X" + some, x) { return .level(what, .by(amount(m[1]))) }
        if let m = match("(?:lower|decrease|reduce|drop|dim|soften) X" + some, x) { return .level(what, .by(-amount(m[1]))) }
        if let m = match(#"make X (?:(a bit|a little|a little bit|a lot|much|way|even) )?(louder|brighter|quieter|softer|dimmer|darker)"#, x) {
            let a = amount(m[1]); return .level(what, .by(["louder", "brighter"].contains(m[2]) ? a : -a))
        }
        if let m = match(verb + "X" + toward + #" (\d{1,3})%?"#, x), let n = Int(m[1]), n <= 100 { return .level(what, .set(n)) }
        if match(verb + #"X(?: up)?(?: (?:to|at|on))?(?: the)? ?(?:all the way up|all the way|max|maximum|full|full blast|full brightness|the max|highest)|(?:max out|max|full) X"#, x) != nil,
           !x.hasPrefix("lower"), !x.hasPrefix("dim"), !x.hasPrefix("drop") { return .level(what, .set(100)) }
        if match(verb + #"X(?: down)?(?: (?:to|at))?(?: the)? ?(?:all the way down|min|minimum|lowest)"#, x) != nil { return .level(what, .set(what == .brightness ? 5 : 0)) }
        if match(verb + #"X (?:to |at )?(?:half|halfway|half way|medium)"#, x) != nil { return .level(what, .set(50)) }
        if what == .keyboard {
            if match(#"(?:turn |switch )?X off|(?:turn|switch) off X|disable X"#, x) != nil { return .level(what, .set(0)) }
            if match(#"(?:turn |switch )?X(?: back)? on|(?:turn|switch) (?:back )?on X|enable X"#, x) != nil { return .level(what, .set(50)) }
        }
        return nil
    }

    // MARK: Time

    /// "10 minutes", "1 hour and 30 minutes", "half an hour", "an hour and a half" → seconds.
    static func seconds(_ text: String) -> Int? {
        var s = text
        s = replace(#"\bhalf an hour\b|\bhalf hour\b"#, "30 minutes", s)
        s = replace(#"\bhalf a minute\b"#, "30 seconds", s)
        s = replace(#"\b(?:an|a) (?=hour|minute|second)"#, "1 ", s)
        s = replace(#"(\d+) and (?:a|1) half (hour|minute)s?"#, "$1.5 $2", s)
        s = replace(#"(\d+) (hour|minute)s? and (?:a|1) half"#, "$1.5 $2", s)
        s = replace(#"-"#, " ", s)
        guard match(#"(?:\d+(?:\.\d+)? (?:hours?|hrs?|minutes?|mins?|seconds?|secs?)(?:,? and |,? |$))+"#, s) != nil,
              let re = try? NSRegularExpression(pattern: #"(\d+(?:\.\d+)?) (h|m|s)"#) else { return nil }
        var total = 0.0
        for m in re.matches(in: s, range: NSRange(s.startIndex..., in: s)) {
            let n = Double(s[Range(m.range(at: 1), in: s)!]) ?? 0
            total += n * (["h": 3600, "m": 60, "s": 1][String(s[Range(m.range(at: 2), in: s)!])] ?? 0)
        }
        return total >= 1 && total <= 86400 ? Int(total) : nil
    }

    static func duration(_ s: Int) -> String {
        let h = s / 3600, m = s % 3600 / 60, r = s % 60
        func u(_ n: Int, _ w: String) -> String? { n == 0 ? nil : "\(n) \(w)\(n == 1 ? "" : "s")" }
        return [u(h, "hour"), u(m, "minute"), u(r, "second")].compactMap { $0 }.joined(separator: " ")
    }

    static func timer(_ t: String) -> SystemCommand? {
        let d = #"((?:a |an |half |\d).{2,40}?)"#
        if let m = match(#"(?:(?:set|start|create|make|give me|run) )?(?:(?:a|an|another) )?"# + #"((?:half |\d)[\w .-]{2,40}?)"# + " timer", t), let s = seconds(m[1]) { return .timer(s, label: nil) }
        if let m = match(#"(?:(?:set|start|create|make|give me|run) )?(?:(?:a|the|another) )?timer (?:for |of |to )?"# + d, t), let s = seconds(m[1]) { return .timer(s, label: nil) }
        if let m = match("remind me in " + d + "(?: (?:to|that|about) (.{2,60}))?", t), !m[2].contains(" and "), let s = seconds(m[1]), s <= 3 * 3600 { return .timer(s, label: m[2].isEmpty ? nil : m[2]) }
        if match(#"(?:cancel|stop|clear|end|turn off|delete) (?:the |my |all |all my |all the )?timers?"#, t) != nil { return .cancelTimers }
        if match(#"how (?:much time|much longer|long)(?: is| do i have)?(?: left)?(?: is left)?(?: on| in)? (?:the|my) timer(?: have)?(?: left)?|how much time is left|how's (?:the|my) timer|check (?:the|my) timer"#, t) != nil { return .timersLeft }
        return nil
    }

    // MARK: Windows and tools

    static func window(_ t: String) -> SystemCommand? {
        let it = #"(?:this|it|that|(?:this|the|my|the current|current) (?:window|app))"#
        let who = "(?:\(it)|(?:the |my )?([a-z][\\w .]{1,24}?)(?: window)?)"
        func app(_ s: String) -> String?? {   // .none: not a name; .some(nil): the window in front
            if s.isEmpty { return .some(nil) }
            return ["volume", "sound", "screen", "text", "cursor", "mouse", "image", "picture"].contains(s) ? .none : .some(s)
        }
        if let m = match(#"(?:the )?(left|right|top|bottom) half(?: of (?:the |my )?screen)?"#, t), let side = Place(rawValue: m[1]) { return .place(side, app: nil) }
        if let m = match("(?:put|move|snap|place|send|tile|dock) \(who)(?: over)? (?:to|on|onto|in|at)? ?(?:the )?(left|right|top|bottom)(?: half| side| hand side| half of the screen| side of the screen| of the screen| of my screen)?", t)
            ?? match("(?:make) \(who) (?:take up|fill|on)? ?(?:the )?(left|right|top|bottom) half(?: of (?:the|my) screen)?", t),
           let a = app(m[1]), let p = Place(rawValue: m[2]) { return .place(p, app: a) }
        if let m = match("(?:maximize|maximise|make|expand) \(who)(?: (?:full size|fill the (?:whole |entire )?screen|as big as possible|maximized|bigger to fill the screen))?", t),
           t.hasPrefix("maxim") || t.contains(" full size") || t.contains(" fill the") || t.contains("as big as") || t.hasSuffix("maximized"), let a = app(m[1]) { return .place(.full, app: a) }
        if t == "maximize" || t == "maximise" { return .place(.full, app: nil) }
        if let m = match("(?:center|centre) \(who)|(?:put|move) \(it) (?:in|to) the (?:center|middle)(?: of (?:the|my) screen)?", t), let a = app(m[1]) { return .place(.center, app: a) }
        if let m = match("(?:move|send|put|throw) \(who)(?: over)? (?:to|on|onto) (?:the |my )?(?:(?:other|big|external|second) )?(monitor|laptop screen|laptop|other screen|other display|external display|screen|display)", t), let a = app(m[1]) {
            return .toScreen(m[2].contains("laptop") ? "laptop" : t.contains("monitor") || t.contains("external") || t.contains("big") ? "monitor" : "other", app: a)
        }
        return nil
    }

    static func tools(_ t: String) -> SystemCommand? {
        let shot = #"(?:screenshot|screen shot|screen capture|screengrab)"#
        if match("(?:take|grab|get|capture|copy|make)(?: me)? (?:a |another |the )?\(shot)(?: of (?:my|the|this) (?:screen|display))? (?:to|on|onto|in) (?:the |my )?clipboard|copy (?:a |the )?\(shot)|(?:a )?\(shot) to (?:the |my )?clipboard|copy (?:my|the|this) screen", t) != nil { return .screenshot(clipboard: true) }
        if match("(?:(?:take|grab|get|capture|save|make)(?: me)? (?:a |another )?)?\(shot)(?: (?:this|of (?:my|the|this) (?:screen|display)))?(?: to (?:the |my )?desktop)?", t) != nil { return .screenshot(clipboard: false) }
        let mac = #"(?:(?:my |the |this )?(?:mac|computer|laptop|screen|display|macbook)|it)"#
        if let m = match("keep \(mac) (?:awake|on)(?: for (.+))?|(?:don't|do not) let \(mac) (?:go to )?sleep(?: for (.+))?|stay awake(?: for (.+))?", t) {
            let d = m[1] + m[2] + m[3]
            if d.isEmpty { return .awake(nil) }
            return seconds(d).map { .awake($0) }
        }
        if match("(?:let|allow) \(mac) (?:to )?(?:go to )?sleep(?: again)?|stop keeping \(mac) awake", t) != nil { return .allowSleep }
        if let m = match(#"(?:open|show|show me|go to|open up)(?: (?:the|my))? (downloads|documents|desktop folder|desktop|applications|pictures|movies|music folder|home folder|trash|screenshots)(?: folder)?(?: in finder)?"#, t) { return .folder(m[1].replacingOccurrences(of: " folder", with: "")) }
        // Slow scrolling until you say stop.
        if let m = match(#"(?:(?:keep|start|continue) )?scroll(?:ing)?(?: (?:down|through|up|through (?:it|this|the page|this page)|the page|this))*(?: (?:very|really|super|nice and|very very|more))* (?:slowly|slow)(?: (?:down|up))?"#, t), !m[0].isEmpty { return .creep(down: !t.contains(" up")) }
        if match(#"slowly scroll(?: down| up| through (?:it|this|the page))?|auto ?scroll(?: down| up)?|(?:start|keep) slowly scrolling(?: down| up)?"#, t) != nil { return .creep(down: !t.contains(" up")) }
        if match(#"(?:(?:go|scroll|scrolling) )?(?:a (?:bit|little)(?: bit)? )?faster|speed (?:it )?up(?: a (?:bit|little))?"#, t) != nil { return .creepSpeed(1.6) }
        if match(#"(?:(?:go|scroll|scrolling) )?(?:a (?:bit|little)(?: bit)? )?slower|slow down(?: a (?:bit|little))?"#, t) != nil { return .creepSpeed(0.6) }
        return nil
    }

    // MARK: Math and units

    static func math(_ t: String) -> SystemCommand? {
        var s = replace(#"^(?:what's|what is|calculate|compute|how much is|what does)(?: a| an)? "#, "", t)
        s = s.replacingOccurrences(of: "$", with: "")
        let n = #"(\d+(?:\.\d+)?)"#
        if let m = match(n + "%(?: tip)? (?:of|on) " + n, s), let a = Double(m[1]), let b = Double(m[2]) {
            let money = t.contains("$") || t.contains("tip")
            return .answer("\(spoken(a))% of \(money ? "$" : "")\(spoken(b)) is \(money ? "$" : "")\(spoken(a * b / 100)).")
        }
        if let m = match("(?:the )?square root of " + n, s), let a = Double(m[1]) { return .answer("The square root of \(spoken(a)) is \(spoken(a.squareRoot())).") }
        if let m = match(n + " squared", s), let a = Double(m[1]) { return .answer("\(spoken(a)) squared is \(spoken(a * a)).") }
        for (p, r) in [(#" ?(?:multiplied by|times|x|×|\*) ?"#, " * "), (#" ?(?:divided by|÷|/) ?"#, " / "), (#" ?(?:plus|\+) ?"#, " + "), (#" ?minus ?| - "#, " - ")] { s = replace(p, r, s) }
        guard match(#"\d+(?:\.\d+)?(?: [*/+-] \d+(?:\.\d+)?)+"#, s) != nil else { return nil }
        // Products first, then sums.
        var parts = s.split(separator: " ").map(String.init), i = 1
        while i < parts.count {
            if parts[i] == "*" || parts[i] == "/" {
                let a = Double(parts[i - 1])!, b = Double(parts[i + 1])!
                if parts[i] == "/" && b == 0 { return .answer("You can't divide by zero.") }
                parts.replaceSubrange((i - 1)...(i + 1), with: ["\(parts[i] == "*" ? a * b : a / b)"])
            } else { i += 2 }
        }
        var total = Double(parts[0])!
        for k in stride(from: 1, to: parts.count, by: 2) { total += (parts[k] == "+" ? 1 : -1) * Double(parts[k + 1])! }
        return .answer("That's \(spoken(total)).")
    }

    static let units: [(String, Dimension, String)] = [
        ("miles?|mi", UnitLength.miles, "miles"), ("kilometers?|kilometres?|km|kms|k", UnitLength.kilometers, "kilometers"), ("feet|foot|ft", UnitLength.feet, "feet"),
        ("inches|inch", UnitLength.inches, "inches"), ("yards?", UnitLength.yards, "yards"), ("meters?|metres?", UnitLength.meters, "meters"),
        ("centimeters?|centimetres?|cm", UnitLength.centimeters, "centimeters"), ("millimeters?|mm", UnitLength.millimeters, "millimeters"),
        ("pounds?|lbs?", UnitMass.pounds, "pounds"), ("kilograms?|kilos?|kg|kgs", UnitMass.kilograms, "kilograms"), ("ounces?|oz", UnitMass.ounces, "ounces"), ("grams?|g", UnitMass.grams, "grams"),
        ("(?:degrees )?(?:fahrenheit|f)", UnitTemperature.fahrenheit, "degrees Fahrenheit"), ("(?:degrees )?(?:celsius|centigrade|c)", UnitTemperature.celsius, "degrees Celsius"),
        ("cups?", UnitVolume.cups, "cups"), ("milliliters?|ml", UnitVolume.milliliters, "milliliters"), ("liters?|litres?", UnitVolume.liters, "liters"), ("gallons?", UnitVolume.gallons, "gallons"),
        ("tablespoons?|tbsp", UnitVolume.tablespoons, "tablespoons"), ("teaspoons?|tsp", UnitVolume.teaspoons, "teaspoons"), ("fluid ounces?", UnitVolume.fluidOunces, "fluid ounces"),
        ("miles per hour|mph", UnitSpeed.milesPerHour, "miles per hour"), ("kilometers per hour|kph|kmh|km/h", UnitSpeed.kilometersPerHour, "kilometers per hour"),
    ]

    static func convert(_ t: String) -> SystemCommand? {
        func unit(_ s: String) -> (Dimension, String)? { units.first { match($0.0, s) != nil }.map { ($0.1, $0.2) } }
        var n: Double, from: String, to: String
        if let m = match(#"(?:(?:what's|what is|convert|how much is|how far is) )?(-?\d+(?:\.\d+)?) ?([a-z/ ]+?) (?:in|to|into) ([a-z/ ]+)"#, t) { n = Double(m[1])!; from = m[2]; to = m[3] }
        else if let m = match(#"how many ([a-z/ ]+?) (?:are |is )?(?:there )?in (\d+(?:\.\d+)?|a|an) ?([a-z/ ]+)"#, t) { n = Double(m[2]) ?? 1; from = m[3]; to = m[1] }
        else { return nil }
        from = replace("^degrees? (?=[fc])", "", from); to = replace("^degrees? (?=[fc])", "", to)
        guard let a = unit(from), let b = unit(to), type(of: a.0).baseUnit() == type(of: b.0).baseUnit() else { return nil }
        func name(_ u: String, _ v: Double) -> String { v == 1 ? (u == "feet" ? "foot" : u == "inches" ? "inch" : u.hasSuffix("s") && !u.contains(" ") ? String(u.dropLast()) : u) : u }
        let r = Measurement(value: n, unit: a.0).converted(to: b.0).value
        return .answer("\(spoken(n)) \(name(a.1, n)) is \(spoken(r)) \(name(b.1, r)).")
    }
}
