import AppKit
import Foundation

/// A game or moving task the model plays through programs (`Pilot`): it writes one, sees what came of it, writes the next. The programs that led to the goal
/// are kept on this Mac, so the same thing goes without the model the next time, and it's only asked again where that goes wrong.
public struct Skill: Codable, Sendable {
    public struct Part: Codable, Sendable { public var code: String, end: String, places: [String: [Double]]
        public init(code: String, end: String, places: [String: [Double]]) { self.code = code; self.end = end; self.places = places } }
    public var place: String, goal: String, parts: [Part], seconds: Double, used: Date

    public init(place: String, goal: String, parts: [Part], seconds: Double, used: Date) { self.place = place; self.goal = goal; self.parts = parts; self.seconds = seconds; self.used = used }
    public static let file = Paths.support.appendingPathComponent("skills.json")
    public static func all(_ file: URL = file) -> [Skill] { (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([Skill].self, from: $0) } ?? [] }
    /// The one for this goal in this place; nearly the same words count.
    public static func match(_ goal: String, place: String, in list: [Skill]) -> Skill? {
        let want = Routes.words(goal)
        return list.filter { $0.place == place }.map { s -> (Skill, Double) in let w = Routes.words(s.goal); return (s, Double(w.intersection(want).count) / Double(max(1, w.union(want).count))) }
            .filter { $0.1 >= 0.6 }.max { $0.1 < $1.1 }?.0
    }
    public static func keep(_ s: Skill, file: URL = file) {
        var list = all(file); list.removeAll { $0.place == s.place && Routes.words($0.goal) == Routes.words(s.goal) }
        list.append(s)
        if let d = try? JSONEncoder().encode(Array(list.suffix(60))) { try? d.write(to: file, options: .atomic) }
    }
    public static func forget(_ s: Skill, file: URL = file) {
        var list = all(file); list.removeAll { $0.place == s.place && $0.goal == s.goal }
        if let d = try? JSONEncoder().encode(list) { try? d.write(to: file, options: .atomic) }
    }
    /// Whether things ended up where they did when this part worked.
    public static func agrees(_ was: [String: [Double]], _ now: [String: [Double]], within: Double = 45) -> Bool {
        was.allSatisfy { n, p in now[n].map { hypot($0[0] - p[0], $0[1] - p[1]) <= within } ?? false }
    }
}

extension Pilot {
    /// A request to play something that's in front already: the programs at once, without a look by the usual way first.
    public static func wants(_ request: String) -> Bool {
        let s = " " + Routes.plain(request).lowercased().map { $0.isLetter || $0.isNumber ? String($0) : " " }.joined() + " "
        func has(_ w: [String]) -> Bool { w.contains { s.contains(" " + $0 + " ") } }
        guard has(["play", "drive", "steer", "beat", "finish", "keep playing", "win"]), !has(["open", "go to", "launch", "start up", "song", "music", "video", "movie", "playlist", "album", "podcast", "spotify", "youtube", "chess", "directions"]) else { return false }
        return has(["game", "level", "arrow keys", "high score", "highest score", "score", "car", "road", "round", "lap", "race"])
    }

    /// The program in a reply, and the words before it.
    public static func program(in reply: String) -> (code: String, words: String)? {
        guard let a = reply.range(of: "```(js|javascript)?[ \\t]*\\n", options: .regularExpression) else { return nil }
        let rest = reply[a.upperBound...], b = rest.range(of: "```")
        guard let b else { return nil }   // cut off
        let code = rest[..<b.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        return code.isEmpty ? nil : (code, reply[..<a.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// A program with the earlier ones in it, to be run again by number.
    static func with(_ parts: [String], _ code: String) -> String {
        "const __parts={" + parts.enumerated().map { "\($0.offset + 1):async(look,done)=>{\($0.element)\n}" }.joined(separator: ",") + "};async function part(n){const q=r=>{up();throw {over:1}};try{await __parts[n](q,q)}catch(e){if(!e||!e.over)throw e}}\n" + code
    }

    static let guide = """
    You play games and steer moving things on the user's Mac by writing a small JavaScript program. It runs on the Mac itself and sees every frame of the screen (about 50 a second), so it reacts in 20 ms; you see one picture and answer once every few seconds. So never plan single moves for "now": write a program that watches, decides and corrects itself until the goal is reached.

    Reply with one ```js block and nothing after it. Top-level await works. Positions are 0..1000 across and 0..1000 down the whole screenshot, for everything below. Colors are [r,g,b], 0-255.

    TIME  await frame() (next picture)  await sleep(s)  now() (seconds since start)  await until(()=>condition, maxSeconds) (true if it came true)
    KEYS  down("left")  up("left")  up() lets go of all  keys("up","left") holds exactly these and lets go of the rest  await tap("space",0.1)
          Keys: left right up down space a..z 0..9 return esc. Several can be held at once; a held key stays down until up().
          lean(e,{neg:"left",pos:"right",full:120,ahead:0.4}) call it on EVERY frame: turns two keys into a smooth wheel or stick. e<0 presses neg, e>0 pos, the further off the longer (all the time from |e|=full). ahead: seconds it looks ahead, more = less weaving.
    MOUSE await click(x,y)  aim(x,y) moves it  press(x,y) release(x,y)
    SEE   color(x,y) middle color of a small patch; color(x0,y0,x1,y1) of a box
          find([r,g,b],{tol:40,in:[x0,y0,x1,y1],min:6,shade:false}) areas of that color, largest first: [{x,y,w,h,n}] (x,y the middle, n its pixels, of the 900 the area is wide)
          row(y,[r,g,b],{tol,from,to,gap,shade}) stretches of that color along the line at height y, longest first: [{a,b,mid,size}]; a list of colors works too. column(x,...) the same down a line.
          Outdoors, or wherever the light changes, always use shade:true: it compares only the mix of red, green and blue, so sun and shadow don't matter (tol:9 with it, one sampled color is enough; grays all count as one color). A wide tol without it takes in trees, soil and walls.
          await area([x0,y0,x1,y1]) once, first thing: the part of the screen where the game happens. Everything then looks only there, and sharper: up to 3x for a small game. Positions stay those of the whole screen; what's outside it can't be seen any more (text and clicks still work everywhere)
          const p=track("name",[x0,y0,x1,y1]) follows the thing in that box (tight around it) by its colors, on every frame: p.x p.y p.vx p.vy (per second) p.seen. It stays followed after the program ends: a later program says track("name") without a box, and you're told where each one is and how it moved. Give a box again only when it's a different thing or got lost
          await bring(p,{x:640,neg:"a",pos:"d",tol:8,s:6,press:[[430,"w",0.2],[520,"w"]]}) moves a followed thing to x with two keys, and presses other keys as it passes those places (a jump at x 430, another at 520). true once it stands still there, false when it got stuck, lost or ran out of time. A jump is one bring: x is the place to land, press the jump key at the take-off (from where it stands: its own x). Never time a move with sleep: it starts from a slightly different place each time. Two at once: await Promise.all([bring(...),bring(...)])
          await scroll(x,y,points) turns the wheel there (points<0 down or out, >0 up or in)
          await text(x0,y0,x1,y1) the words or numbers shown there (score, speed)   change(x0,y0,x1,y1) % of that box that differs since the last call with the same box
          Prefer numbers the screen shows (speed, score) to guessing from the picture: read them in their own loop beside the main one: (async()=>{while(true){v=parseFloat(await text(...));await sleep(0.1)}})()
    TUNE  const k=tune({lead:40,drop:12}) for the few numbers you can only guess (distances, delays, gains): use k.lead, k.drop in the loop. Call life(score) at the end of every try (the points, or the seconds survived), then restart the game in the program: the Mac itself tries other values from life to life and keeps the best. So where a try is short and restarting is easy, play many lives in one program instead of ending it at the first game over
    AGAIN fresh() call it right after you restarted the level or game: what your earlier programs did no longer counts
          await part(n) runs your program number n from this session again, up to its look(): after a restart, take the parts that worked and go on from there
    END   log("...") short notes for yourself, at most 2 a second   look("why") stops and shows you the screen again   done("result") the goal is reached
          A program may run for minutes. If the goal names a time, play that long, then done(...). If it has no end (keep driving, a high score), play 3 minutes, then done(...).

    Colors in a screenshot can only be guessed: read them from the screen at the start with color(...) at a spot you're sure of, or give a wide tol, and log what you read. Never wait for something without a time limit. Notice when it goes wrong (nothing moves any more, a game over screen, the thing you follow is lost) and recover from it in the program: back off, restart, or look("...").

    What makes such programs work:
    - Something that moves on its own needs a speed you hold, not a key you keep down: read the speed if it's shown, press the gas only below the speed you want and slow down as the correction needed grows, but never to a standstill. Slow and on the road goes further than fast and off it.
    - Things that come at you: decide by time, not distance. Measure their speed over the frames (dx/dt, smoothed) and act when distance/speed drops below a time; that stays right when the game gets faster, a fixed distance doesn't. Too early is as deadly as too late (you come down on it): put that time in tune().
    - After a game over the restart key is often ignored for about a second: wait, press, and check that things move again before the next try counts.
    - Steer by where you want to be a moment from now (a line further ahead), and start from a known state (the reset key, the start of the level) before sampling colors.
    - If the keys do nothing at first, the game doesn't have the keyboard: click once on an empty part of it, then go on.
    - Check that you really move (the speed, or change(...) over 1-2 s); if not for 2-3 s, do what gets you free.
    - A long level goes in stages: write the program for as far as you can be sure of from this picture, check each step by where things really are (positions from track, not time), and end with look("where I got to"); you go on from there with a new picture. Follow each character with its own track, move it to a place (hold the key until p.x is there), and jump from a chosen spot.
    - Before a step that can kill, check in the program that everything stands where the step needs it (p.x, p.y), and stop with look if not. Move one character at a time past dangers, and leave the other well away from edges.
    - A step that may miss (a jump whose height or start you can't know) is tried in the program itself, not in one program per try: loop over a few different starts and key times, check after each whether it worked (where it stands now), get back to the start if not, and log which numbers did it.
    - Do as many steps in one program as you can check: every program costs seconds, a step inside one costs nothing. End with look only when you don't know what comes next.
    - Before look(...) or done(...) leave things safe: brake to a standstill, step off the edge, pause the game if it can be paused. Nobody holds the controls while you think.
    """
}

extension Agent {
    /// Plays until the goal is reached, the programs stop getting anywhere, or you step in. Returns what the model is told about it.
    func fly(_ goal: String, display: CGDirectDisplayID) async throws -> String {
        let place = await Self.place(display), t0 = Date(), provider = settings.active
        var tries: [Try] = [], first = 0   // `first`: where the run that counts began, after the last restart
        var strip: Data?, lives = false
        var better: (code: String, words: String)?   // written while the one before was still playing
        func run(_ code: String, earlier: [String]) async throws -> Pilot.Result {
            emit(.phase(.acting))
            let box = Watch()
            // The slow eye over the quick hands: while the program plays, the model looks now and then whether it's going well, and only steps in if not.
            let eye = Task { [weak self] () -> (String, String)? in
                for wait in [8.0, 20, 40, 60, 90, 120, 180, 240] {
                    try? await Task.sleep(nanoseconds: UInt64(wait * 1e9))
                    guard !Task.isCancelled, let self, let pilot = box.pilot, let now = await pilot.peek(), let frame = try? await Screen.capture(maxWidth: self.settings.screenshotWidth, display: display) else { return nil }
                    var m = ChatMessage(.user, "The goal: \(goal)\nThis program is playing RIGHT NOW:\n```js\n\(code)\n```\nSo far: \(Self.ends(now.report, 1200))\nThe first picture is \(now.lives > 0 ? "the last moments of its latest try, just before that ended" : "its last two seconds") (2x2, oldest first), the second is the screen now. "
                        + "Judge by the pictures and the score, not by the program's own notes. If it's doing what the goal asks, reply only OK. If it clearly isn't (still on a title or game over screen, off course, stuck, following the wrong thing, no progress, every try ending early in the same way), say in one line why, then write a better whole program: it takes over at once, from the state the screen is in.", jpeg: frame.jpeg)
                    m.before = now.strip
                    var client = ChatClient(provider); client.maxTokens = 6000
                    let asked = Date()
                    let reply: String, usage: Usage
                    do { (reply, usage) = try await client.stream([ChatMessage(.system, Pilot.guide), m]) { _ in } } catch {
                        if Task.isCancelled { return nil }
                        self.emit(.step(String(format: "the look while it played failed after %.0fs: %@", Date().timeIntervalSince(asked), error.localizedDescription as CVarArg))); continue
                    }
                    self.emit(.usage(usage, total: usage.input + usage.output))
                    if let p = Pilot.program(in: reply), await pilot.peek() != nil {
                        self.emit(.step("looked while it played, and steps in: \(p.words.prefix(200))")); pilot.replace(String(p.words.prefix(160))); return (p.code, p.words)
                    }
                    self.emit(.step("looked while it played: \(reply.prefix(60))"))
                }
                return nil
            }
            let r = await withTaskCancellationHandler { await Pilot.fly(Pilot.with(earlier, code), seconds: 600, input: input, display: display) { box.pilot = $0 } } onCancel: { eye.cancel() }
            if r.end == "replaced" { better = await eye.value } else { eye.cancel() }
            try Task.checkCancellation()
            emit(.step(String(format: "program ended: %@ (%.0f pictures a second)", r.report.replacingOccurrences(of: "\n", with: " | ").prefix(900) as CVarArg, r.fps)))
            return r
        }
        /// Plays a program and whatever takes over from it; the last one's result counts.
        func play(_ code: String) async throws -> Pilot.Result {
            var code = code
            while true {
                let r = try await run(code, earlier: tries.map(\.code)); strip = r.strip; lives = r.lives > 0
                if r.fresh { first = tries.count }
                tries.append(Try(code: code, report: r.report, end: r.end, places: r.places))
                guard r.end == "replaced", let b = better else { return r }
                better = nil; code = b.code; emitAction("a better program: \(b.words.prefix(80))")
            }
        }
        func over(_ r: Pilot.Result) -> Bool { ["user", "away", "stopped"].contains(r.end) }
        var reached = false
        defer { let t = tries; Try.lock.withLock { Try.unfinished = reached || t.isEmpty ? nil : (place, goal, t, Date()) } }
        if let u = Try.lock.withLock({ Try.unfinished }), u.place == place, Date().timeIntervalSince(u.at) < 3600, Routes.words(u.goal) == Routes.words(goal) {
            tries = Array(u.tries.suffix(12)); first = tries.count
            emit(.step("going on from \(tries.count) earlier program(s)"))
        }
        let known = tries.isEmpty ? Skill.match(goal, place: place, in: Skill.all()) : nil
        if let known {
            emit(.step("known skill: \(known.parts.count) program(s), no model"))
            for (i, p) in known.parts.enumerated() {
                emitAction("program \(i + 1) of \(known.parts.count) from last time")
                let before = tries.count, r = try await play(p.code)
                if over(r) { return "The program stopped: \(r.why)." }
                // Where things stand decides, also when the model had to step in on the way there.
                let same = p.places.isEmpty ? tries.count == before + 1 && r.end == p.end : r.end == p.end
                if i == known.parts.count - 1, same, tries.count == before + 1 || r.end == "done" { reached = true; Skill.keep(known); return "A program that worked before did it again. \(r.report)" }
                if r.end == "done" { reached = true; return "Your program says the goal is reached: \(r.report)" }
                if !same || !Skill.agrees(p.places, r.places) { emit(.step("the skill went another way at program \(i + 1): the model goes on")); break }
            }
        }
        var silent = 0
        for n in 1...40 {
            emit(.phase(.looking))
            let frame = try await Screen.capture(maxWidth: settings.screenshotWidth, display: display)
            var ask = "The goal: \(goal)\n"
            if tries.isEmpty { ask += "Write the program." } else {
                ask += "Your programs so far, and what came of each:\n" + tries.enumerated().map { i, t in
                    "== part \(i + 1)\n" + (i >= tries.count - 3 ? "```js\n\(t.code)\n```\n" : "(code left out)\n") + "-> " + Self.ends(t.report, i >= tries.count - 3 ? 1800 : 400)
                }.joined(separator: "\n")
                ask += "\n" + (strip != nil ? "The first picture is \(lives ? "how the latest try ended, its last moments" : "the last two seconds of your last program") (2x2, oldest first), the second is the screen NOW. " : "") + "In at most three short lines: what worked, what went wrong and why. Then the next whole program, from the state the screen is in now. If the goal is reached already, the program is just done(\"...\")."
            }
            emit(.phase(.thinking))
            var msg = ChatMessage(.user, ask, jpeg: frame.jpeg); msg.before = strip
            var client = ChatClient(provider); client.maxTokens = 6000
            let asked = Date(), (reply, usage) = try await client.stream([ChatMessage(.system, Pilot.guide), msg]) { _ in }
            try Task.checkCancellation()
            emit(.usage(usage, total: usage.input + usage.output))
            guard let p = Pilot.program(in: reply) else {
                silent += 1; if silent >= 3 { throw AgentStop(reason: "the model didn't write a usable program.") }
                continue
            }
            silent = 0
            emit(.step(String(format: "program %d written in %.1fs, %d characters: %@", n, Date().timeIntervalSince(asked), p.code.count, p.words.replacingOccurrences(of: "\n", with: " ") as CVarArg)))
            emitAction("program \(n)" + (p.words.isEmpty ? "" : ": " + p.words.split(separator: "\n").last!.prefix(80)))
            let r = try await play(p.code)
            if over(r) { return "The program stopped: \(r.why)." }
            if r.end == "done" {
                reached = true
                let parts = tries[first...].filter { $0.end != "error" && $0.end != "replaced" }.map { Skill.Part(code: $0.code, end: $0.end, places: $0.places) }
                // Programs that call on others by number can't be kept without them.
                if !parts.contains(where: { $0.code.contains("part(") }) { Skill.keep(Skill(place: place, goal: goal, parts: Array(parts), seconds: Date().timeIntervalSince(t0), used: Date())); emit(.step("skill kept: \(parts.count) program(s)")) }
                return "Your program says the goal is reached, after \(tries.count) program(s): \(r.report)"
            }
            if Date().timeIntervalSince(t0) > 1500 { break }
        }
        return "The programs didn't get there in \(Int(Date().timeIntervalSince(t0))) s. The last one: \(tries.last?.report ?? "")"
    }

    /// Where a skill belongs: the page without its details, or the app and its window.
    static func place(_ display: CGDirectDisplayID) async -> String {
        guard let app = InputDriver.appInFront() else { return "" }
        if Settle.isBrowser(app.processIdentifier), let u = await Settle.address(display: display), !u.isEmpty {
            let full = u.contains("://") ? u : "https://" + u
            if let url = URL(string: full), let h = url.host { return h.replacingOccurrences(of: "www.", with: "") + (url.path == "/" ? "" : url.path) }
        }
        return app.localizedName ?? ""
    }
}

/// One program of a flight and what came of it.
struct Try: Sendable {
    var code: String, report: String, end: String, places: [String: [Double]]
    /// The last flight that was stopped or ran out before its goal: asked for again within the hour, it goes on from what was learned.
    nonisolated(unsafe) static var unfinished: (place: String, goal: String, tries: [Try], at: Date)?
    static let lock = NSLock()
}

/// Hands the running program to whoever looks over its shoulder.
private final class Watch: @unchecked Sendable {
    private let lock = NSLock(); private weak var p: Pilot?
    var pilot: Pilot? { get { lock.withLock { p } } set { lock.withLock { p = newValue } } }
}
