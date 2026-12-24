import AppKit
import CoreMedia
import JavaScriptCore
import ScreenCaptureKit
import Vision

/// Quick hands for things that can't wait for the model (a game, something moving): the model writes a small program once, and it runs here, on every
/// frame of the screen, for as long as it takes. A look at the screen through the model takes 2-4 s; a frame here takes 0.02.
/// The program (JavaScript) sees colors, shapes and moving things, and can only press plain keys and the mouse inside the window it was started on:
/// no files, no network, no shortcuts. It ends when it says so, when its time is up, when you take the mouse or when another app comes to the front.
public final class Pilot: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    public struct Result: Sendable {
        public var end = "", why = "", log: [String] = [], things: [String] = [], places: [String: [Double]] = [:], fresh = false, lives = 0, seconds = 0.0, fps = 0.0
        public var strip: Data?          // the last moments as one picture
        /// For the model: how it ended and what it wrote down.
        public var report: String {
            String(format: "%@ after %.1f s%@", end, seconds, why.isEmpty ? "" : ": " + why) + (log.isEmpty ? "" : "\n" + log.suffix(40).joined(separator: "\n")) + (things.isEmpty ? "" : "\n" + things.joined(separator: "\n"))
        }
        public var ok: Bool { end == "done" || end == "look" || end == "ended" }
    }

    /// One frame, small: BGRA rows without padding.
    final class Picture { var w = 0, h = 0, px: [UInt8] = [], at = 0.0 }

    static let width = 900
    private let q = DispatchQueue(label: "daedalus.pilot", qos: .userInteractive)
    private let input: InputDriver, display: CGDirectDisplayID, window: CGRect, pid: pid_t, keepOut: [CGRect]
    private let bounds: CGRect
    private var place = ""   // the page or app: things followed by name are only known where they were found
    private var stream: SCStream?, timer: DispatchSourceTimer?, js: JSContext!
    private var pic = Picture(), began = Date(), limit = 60.0, frames = 0, lastBeat = 0.0
    private var result = Result(), finished: ((Result) -> Void)?, over = false
    private var held: [String: (CGKeyCode, CGEventFlags)] = [:], mouseDown = false, pointer: CGPoint?, elsewhere = 0
    private var tracks: [Int: Track] = [:], alias: [Int: String] = [:]
    /// Kept between programs on the same window: where the game is, and the things followed by name.
    private struct Kept { var pid: pid_t, place: String, window: CGRect, view: [Double], named: [String: Track], at: Date }
    nonisolated(unsafe) private static var kept: Kept?
    private static let keptLock = NSLock()
    /// The part of the screen (0...1000) the pictures show: all of it, or only the game, sharper.
    private var view = [0.0, 0, 1000, 1000], coming: (view: [Double], w: Int, h: Int, then: JSValue?)?
    private var named: [String: Track] = [:]
    private var strip: [(Double, CGImage)] = [], lastStrip = -9.0, death: Data?
    private let reader = Reader()

    init(input: InputDriver, display: CGDirectDisplayID, window: CGRect, pid: pid_t, keepOut: [CGRect]) {
        self.input = input; self.display = display; self.window = window; self.pid = pid; self.keepOut = keepOut; bounds = CGDisplayBounds(display)
    }

    /// Runs a program on the window in front, kept away from buttons that send, buy or delete.
    /// `watching` gets hold of it while it runs, to look over its shoulder.
    static func fly(_ code: String, seconds: Double, input: InputDriver, display: CGDirectDisplayID? = nil, watching: ((Pilot) -> Void)? = nil) async -> Result {
        let display = display ?? Screen.displayID(), area = CGDisplayBounds(display)
        guard let pid = InputDriver.appShowing(in: area), let window = InputDriver.windowFrame(pid: pid) else { return Result(end: "error", why: "no window is in front") }
        let risky = (await Agent.within(0.6) { UIElements.collect(app: pid, area: area) } ?? []).filter { PlanAhead.commits(["press": 1], label: $0.label, role: $0.role) }.map(\.frame)
        let p = Pilot(input: input, display: display, window: window, pid: pid, keepOut: risky)
        p.place = await Agent.place(display)
        watching?(p)
        return await p.run(code, seconds: seconds)
    }

    // MARK: Running

    /// Runs the program to its end. Cancelling the task ends it at once, with every key let go.
    func run(_ code: String, seconds: Double) async -> Result {
        limit = min(max(1, seconds), 900)
        if let k = Self.keptLock.withLock({ Self.kept }), k.pid == pid, k.place == place, k.window == window, Date().timeIntervalSince(k.at) < 900 { view = k.view; named = k.named; for t in named.values { t.resume() } }
        do { try await startStream() } catch { return Result(end: "error", why: "the screen can't be watched: \(error.localizedDescription)") }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { c in
                q.async { [self] in
                    finished = { c.resume(returning: $0) }
                    if over { finish("stopped", ""); return }
                    began = Date()
                    start(code)
                }
            }
        } onCancel: { q.async { self.finish("stopped", "") } }
    }

    /// How it's going so far, while it goes on. Nil once it has ended.
    func peek() async -> Result? {
        await withCheckedContinuation { c in q.async { [self] in
            guard finished != nil else { c.resume(returning: nil); return }
            var r = result; r.end = "still running"; r.seconds = t; r.strip = death ?? Self.join(strip.suffix(4).map { $0 }); c.resume(returning: r)
        } }
    }
    /// Ends it because something better takes over: keys are let go, nothing else changes.
    func replace(_ why: String) { q.async { self.finish("replaced", why) } }

    private func startStream() async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let d = content.displays.first(where: { $0.displayID == display }) ?? content.displays.first else { throw ProviderError(message: "no display") }
        let me = content.applications.filter { $0.processID == getpid() }
        let cfg = configuration(view)
        let s = SCStream(filter: SCContentFilter(display: d, excludingApplications: me, exceptingWindows: []), configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: q)
        try await s.startCapture()
        stream = s
        for _ in 0..<100 { if q.sync(execute: { pic.w > 0 }) { return }; try await Task.sleep(nanoseconds: 10_000_000) }
        throw ProviderError(message: "no picture arrived")
    }

    private func configuration(_ v: [Double]) -> SCStreamConfiguration {
        let cfg = SCStreamConfiguration()
        let r = CGRect(x: v[0] * bounds.width / 1000, y: v[1] * bounds.height / 1000, width: (v[2] - v[0]) * bounds.width / 1000, height: (v[3] - v[1]) * bounds.height / 1000)
        if r.width < bounds.width - 1 || r.height < bounds.height - 1 { cfg.sourceRect = r }
        let scale = min(2, Double(Self.width) / r.width, 700 / r.height)
        cfg.width = Int(r.width * scale); cfg.height = Int(r.height * scale)
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 60); cfg.pixelFormat = kCVPixelFormatType_32BGRA; cfg.showsCursor = false; cfg.queueDepth = 4
        return cfg
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) { q.async { self.finish("error", "the picture stopped: \(error.localizedDescription)") } }

    public func stream(_ stream: SCStream, didOutputSampleBuffer b: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, !over, let buf = b.imageBuffer else { return }
        CVPixelBufferLockBaseAddress(buf, .readOnly); defer { CVPixelBufferUnlockBaseAddress(buf, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buf) else { return }
        let w = CVPixelBufferGetWidth(buf), h = CVPixelBufferGetHeight(buf), row = CVPixelBufferGetBytesPerRow(buf)
        if pic.w != w || pic.h != h { pic.px = [UInt8](repeating: 0, count: w * h * 4); pic.w = w; pic.h = h }
        pic.px.withUnsafeMutableBytes { d in for y in 0..<h { memcpy(d.baseAddress! + y * w * 4, base + y * row, w * 4) } }
        pic.at = t; frames += 1
        if let c = coming, c.w == w, c.h == h { view = c.view; coming = nil; c.then?.call(withArguments: []) }
        if finished != nil { beat(new: true) }
    }

    private var t: Double { Date().timeIntervalSince(began) }

    private func start(_ code: String) {
        js = JSContext()
        js.exceptionHandler = { [weak self] _, e in self?.finish("error", Self.describe(e)) }
        limitScripts()
        expose()
        js.evaluateScript(Self.prelude)
        let code = code.replacingOccurrences(of: #"(?<![\w.])(?<!await )area\("#, with: "await area(", options: .regularExpression)
        js.evaluateScript("(async()=>{\n\(code)\n})().then(()=>__end('ended','the program came to its end'),e=>__fail(e))", withSourceURL: URL(string: "program"))
        let tm = DispatchSource.makeTimerSource(queue: q)
        tm.schedule(deadline: .now(), repeating: .milliseconds(8)); tm.setEventHandler { [weak self] in self?.beat(new: false) }
        tm.resume(); timer = tm
    }

    /// A program that never waits would hang this queue: it's cut off after a second.
    private func limitScripts() {
        typealias F = @convention(c) (JSContextGroupRef?, Double, (@convention(c) (JSContextRef?, UnsafeMutableRawPointer?) -> Bool)?, UnsafeMutableRawPointer?) -> Void
        guard let p = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "JSContextGroupSetExecutionTimeLimit") else { return }
        unsafeBitCast(p, to: F.self)(JSContextGetGroup(js.jsGlobalContextRef), 1, { _, _ in true }, nil)
    }

    private static func describe(_ e: JSValue?) -> String {
        guard let e else { return "unknown error" }
        let line = e.isObject ? (e.forProperty("line")?.toInt32() ?? 0) - 1 : 0
        return (e.toString() ?? "error") + (line > 0 ? " (line \(line))" : "")
    }

    private func beat(new: Bool) {
        guard !over else { return }
        let now = t
        if now > limit { finish("time", "its \(Int(limit)) s are up"); return }
        if now - lastBeat > 0.25 {
            lastBeat = now
            if let p = pointer { let m = InputDriver.pointer
                // Three times in a row: right after the program moved it, macOS can still give the place before.
                if hypot(m.x - p.x, m.y - p.y) > 30 { elsewhere += 1; if elsewhere >= 3 { finish("user", "the user took the mouse"); return } } else { elsewhere = 0 } }
            else { pointer = InputDriver.pointer }
            if let f = NSWorkspace.shared.frontmostApplication, f.processIdentifier != pid, f.processIdentifier != getpid() { finish("away", "\(f.localizedName ?? "another app") came to the front"); return }
        }
        if new {
            for tr in tracks.values { tr.update(pic, at: now) }
            for tr in named.values { tr.update(pic, at: now) }
            if now - lastStrip > 0.35 { lastStrip = now; if let i = image() { strip.append((now, i)); if strip.count > 6 { strip.removeFirst() } } }
        }
        js.objectForKeyedSubscript("__tick")?.call(withArguments: [now, new])
    }

    private func finish(_ end: String, _ why: String) {
        guard let f = finished else { over = true; return }
        guard !over || result.end.isEmpty else { return }
        over = true; finished = nil
        for k in held.keys { post(k, down: false) }
        held = [:]
        if mouseDown, let p = pointer { input.rawMouse(.leftMouseUp, p) }
        timer?.cancel(); timer = nil
        let s = stream; stream = nil
        Task { try? await s?.stopCapture() }
        result.end = end; result.why = why; result.seconds = t; result.fps = Double(frames) / max(0.1, t)
        if let i = image() { strip.append((t, i)) }
        result.strip = death ?? Self.join(strip.suffix(4).map { $0 })
        for (n, tr) in named.sorted(by: { $0.key < $1.key }) {
            let a = back(tr.x, tr.y)
            if tr.seen { result.places[n] = [a.0, a.1] }
            result.things.append(tr.seen ? "\(n) is at (\(Int(a.0)),\(Int(a.1)))" + tr.motion { self.back($0, $1) } : "\(n) isn't in sight")
        }
        Self.keptLock.withLock { Self.kept = Kept(pid: pid, place: place, window: window, view: view, named: named, at: Date()) }
        tracks = [:]
        f(result)
    }

    // MARK: What the program can use

    private func X(_ x: Double) -> Double { (x - view[0]) * Double(pic.w) / (view[2] - view[0]) }
    private func Y(_ y: Double) -> Double { (y - view[1]) * Double(pic.h) / (view[3] - view[1]) }
    private func screen(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: bounds.minX + x * bounds.width / 1000, y: bounds.minY + y * bounds.height / 1000) }
    private func box(_ v: [Double]?) -> (Int, Int, Int, Int) {
        let v = v.flatMap { $0.count == 4 ? $0 : nil } ?? view
        let x0 = max(0, min(pic.w - 1, Int(X(min(v[0], v[2]))))), x1 = max(x0 + 1, min(pic.w, Int(X(max(v[0], v[2])).rounded(.up))))
        let y0 = max(0, min(pic.h - 1, Int(Y(min(v[1], v[3]))))), y1 = max(y0 + 1, min(pic.h, Int(Y(max(v[1], v[3])).rounded(.up))))
        return (x0, y0, x1, y1)
    }
    private func back(_ x: Double, _ y: Double) -> (Double, Double) { (((x * (view[2] - view[0]) / Double(pic.w) + view[0]) * 10).rounded() / 10, ((y * (view[3] - view[1]) / Double(pic.h) + view[1]) * 10).rounded() / 10) }

    private func size(_ w: Double, _ h: Double) -> (Double, Double) { let a = back(w, h), o = back(0, 0); return (a.0 - o.0, a.1 - o.1) }
    private func post(_ k: String, down: Bool) {
        guard let (code, flags) = held[k] else { return }
        input.rawKey(code, flags, down: down)
    }

    private func expose() {
        func set(_ n: String, _ f: Any) { js.setObject(f, forKeyedSubscript: n as NSString) }
        let key: @convention(block) (String, Bool) -> String = { [unowned self] k, down in
            guard !over else { return "" }
            let k = k.lowercased().trimmingCharacters(in: .whitespaces)
            if !down { if held[k] != nil { post(k, down: false); held[k] = nil }; return "" }
            if held[k] != nil { return "" }
            guard !k.contains("+") || k == "+", let (code, f) = InputDriver.parseCombo(k) else { return "unknown key \(k): only single plain keys (left, space, a, ...)" }
            var flags = f; if (123...126).contains(code) { flags.insert([.maskNumericPad, .maskSecondaryFn]) }
            if held.isEmpty, InputDriver.typing(in: pid) { return "the keyboard is in a text field: click the game first" }
            held[k] = (code, flags); post(k, down: true)
            return ""
        }
        set("__key", key)
        let heldKeys: @convention(block) () -> [String] = { [unowned self] in Array(held.keys) }
        set("__held", heldKeys)
        let mouse: @convention(block) (String, Double, Double) -> String = { [unowned self] what, x, y in
            guard !over else { return "" }
            let p = screen(x, y)
            guard window.contains(p) else { return "(\(Int(x)),\(Int(y))) is outside the window" }
            if what == "down", keepOut.contains(where: { $0.contains(p) }) { return "that button may send, buy or delete: not pressed by a program" }
            pointer = p
            switch what {
            case "down": mouseDown = true; input.rawMouse(.leftMouseDown, p)
            case "up": mouseDown = false; input.rawMouse(.leftMouseUp, p)
            default: input.rawMouse(mouseDown ? .leftMouseDragged : .mouseMoved, p)
            }
            return ""
        }
        set("__mouse", mouse)
        let end: @convention(block) (String, String) -> Void = { [unowned self] a, b in finish(a, String(b.prefix(300))) }
        set("__end", end)
        let fail: @convention(block) (JSValue) -> Void = { [unowned self] e in finish("error", Self.describe(e)) }
        set("__fail", fail)
        let log: @convention(block) (String) -> Void = { [unowned self] s in
            guard result.log.last?.hasSuffix(" " + s) != true else { return }
            result.log.append(String(format: "%.1f ", t) + s.prefix(200)); if result.log.count > 400 { result.log.removeFirst(100) }
        }
        set("__log", log)
        let tuned: @convention(block) (String) -> String = { [unowned self] id in Tuned.get(place + " " + id) ?? "" }
        set("__tuned", tuned)
        let keep: @convention(block) (String, String) -> Void = { [unowned self] id, v in Tuned.set(place + " " + id, v) }
        set("__keep", keep)
        // The moments before a try ended are what there is to learn from, not the restart after it.
        let died: @convention(block) () -> Void = { [unowned self] in if let i = image() { strip.append((t, i)) }; death = Self.join(strip.suffix(4).map { $0 }); strip = []; result.lives += 1 }
        set("__died", died)
        let clock: @convention(block) () -> Double = { [unowned self] in t }
        set("now", clock)
        // The middle color of a small patch, or of a box.
        let color: @convention(block) ([Double]) -> [Int] = { [unowned self] v in
            let b = v.count >= 4 ? box(v) : box([v[0] - 2, v[1] - 3, v[0] + 2, v[1] + 3])
            return Pixels.middle(pic, b)
        }
        set("__color", color)
        let find: @convention(block) ([Int], Double, [Double], Double, Double, Bool) -> [[Double]] = { [unowned self] rgb, tol, inside, least, most, shade in
            Pixels.blobs(pic, rgb, tol, box(inside.count == 4 ? inside : nil), least: Int(least), most: Int(min(most, 1e9)), shade: shade).map { b in
                let a = back(b.x, b.y), s = size(b.w, b.h); return [a.0, a.1, s.0, s.1, Double(b.n)]
            }
        }
        set("__find", find)
        let row: @convention(block) (Double, [[Int]], Double, Double, Double, Double, Bool) -> [[Double]] = { [unowned self] y, rgbs, tol, x0, x1, gap, shade in
            Pixels.runs(pic, y: min(pic.h - 1, max(0, Int(Y(y)))), rgbs, tol, Int(X(x0)), Int(X(x1)), gap: max(1, Int(X(view[0] + gap))), shade: shade).map { [back($0.0, 0).0, back($0.1, 0).0] }
        }
        set("__row", row)
        let col: @convention(block) (Double, [[Int]], Double, Double, Double, Double, Bool) -> [[Double]] = { [unowned self] x, rgbs, tol, y0, y1, gap, shade in
            Pixels.columns(pic, x: min(pic.w - 1, max(0, Int(X(x)))), rgbs, tol, Int(Y(y0)), Int(Y(y1)), gap: max(1, Int(Y(view[1] + gap))), shade: shade).map { [back(0, $0.0).1, back(0, $0.1).1] }
        }
        set("__col", col)
        let track: @convention(block) (Int, [Double], [Double]) -> Bool = { [unowned self] id, v, inside in
            let tr = Track(pic, box(v), box(inside.count == 4 ? inside : nil)); tracks[id] = tr; return tr.good
        }
        set("__track", track)
        let name: @convention(block) (Int, String, [Double]) -> Bool = { [unowned self] id, n, v in
            if v.count == 4 { let tr = Track(pic, box(v), box(nil)); guard tr.good else { return false }; named[n] = tr }
            guard let tr = named[n] else { return false }
            tracks[id] = nil; alias[id] = n; _ = tr; return true
        }
        set("__name", name)
        let where_: @convention(block) ([Double], JSValue) -> Void = { [unowned self] v, then in
            let v = v.count == 4 ? [max(0, min(v[0], v[2])), max(0, min(v[1], v[3])), min(1000, max(v[0], v[2])), min(1000, max(v[1], v[3]))] : [0, 0, 1000, 1000]
            guard v[2] - v[0] > 20, v[3] - v[1] > 20, zip(v, view).contains(where: { abs($0 - $1) > 4 }), let s = stream else { then.call(withArguments: []); return }
            let cfg = configuration(v)
            if cfg.width == pic.w, cfg.height == pic.h { cfg.width -= 2 }   // a new size tells the first picture of the new kind
            coming = (v, cfg.width, cfg.height, then); named = [:]; tracks = [:]; strip = []
            Task { do { try await s.updateConfiguration(cfg) } catch { self.q.async { self.coming = nil; then.call(withArguments: []) } } }
        }
        set("__area", where_)
        let fresh: @convention(block) () -> Void = { [unowned self] in result.fresh = true }
        set("fresh", fresh)
        let wheel: @convention(block) (Double, Double, Double, JSValue) -> Void = { [unowned self] x, y, points, then in
            let p = screen(x, y); guard window.contains(p), !over else { then.call(withArguments: []); return }
            pointer = p
            let me = Unmanaged.passRetained(self)
            Task { [input] in await input.scroll(at: p, points: Int(max(-3000, min(3000, points)))); let s = me.takeRetainedValue(); s.q.async { if !s.over { then.call(withArguments: []) } } }
        }
        set("__wheel", wheel)
        let place: @convention(block) (Int) -> [Double] = { [unowned self] id in
            guard let tr = tracks[id] ?? alias[id].flatMap({ named[$0] }) else { return [] }
            let a = back(tr.x, tr.y), v = size(tr.vx, tr.vy)
            return [a.0, a.1, v.0, v.1, tr.seen ? 1 : 0, tr.score]
        }
        set("__place", place)
        let snap: @convention(block) ([Double]) -> [Int] = { [unowned self] v in Pixels.thumb(pic, box(v)) }
        set("__thumb", snap)
        let text: @convention(block) ([Double], JSValue) -> Void = { [unowned self] v, done in
            let a = screen(v.count == 4 ? v[0] : 0, v.count == 4 ? v[1] : 0), b = screen(v.count == 4 ? v[2] : 1000, v.count == 4 ? v[3] : 1000)
            let area = CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
            let me = Unmanaged.passRetained(self), reader = reader, pid = pid, display = display   // the reading may outlast the program
            Task.detached {
                let s = await reader.read(area, pid: pid, display: display)
                let p = me.takeRetainedValue(); p.q.async { if !p.over { done.call(withArguments: [s]) } }
            }
        }
        set("__text", text)
    }

    static let prelude = """
    var __s=[],__f=[],__n=0;
    function __tick(t,nw){let r=__s.filter(e=>e[0]<=t);if(r.length){__s=__s.filter(e=>e[0]>t);r.forEach(e=>e[1]())}
     if(nw||t-__n>0.05){__n=t;let f=__f;__f=[];f.forEach(g=>g(t))}}
    function __c(e){if(e)throw new Error(e)}
    function log(...a){__log(a.map(x=>typeof x==='string'?x:JSON.stringify(x)).join(' '))}
    function area(...v){change.m={};return new Promise(r=>__area(v.flat(),r))}
    function frame(){return new Promise(r=>__f.push(r))}
    function sleep(s){const t=now()+s;return new Promise(r=>__s.push([t,r]))}
    function down(...k){k.flat().forEach(x=>__c(__key(x,true)))}
    function up(...k){k=k.flat();(k.length?k:__held()).forEach(x=>__key(x,false))}
    function keys(...k){k=k.flat().filter(x=>x);__held().forEach(h=>{if(!k.includes(h))__key(h,false)});down(k)}
    async function tap(k,s=0.06){down(k);await sleep(s);up(k)}
    async function until(f,s=5){const t=now()+s;while(now()<t){if(f())return true;await frame()}return false}
    function __p(a,b){return Array.isArray(a)?a:[a,b]}
    async function click(a,b,s=0.04){const p=__p(a,b);__c(__mouse('move',p[0],p[1]));await sleep(0.02);__c(__mouse('down',p[0],p[1]));await sleep(s);__c(__mouse('up',p[0],p[1]))}
    function aim(a,b){const p=__p(a,b);__c(__mouse('move',p[0],p[1]))}
    function scroll(x,y,p){return new Promise(r=>__wheel(x,y,p,r))}
    function press(a,b){const p=__p(a,b);__c(__mouse('down',p[0],p[1]))}
    function release(a,b){const p=__p(a,b);__c(__mouse('up',p[0],p[1]))}
    function color(...a){return __color(a.flat())}
    function near(a,b){return Math.max(Math.abs(a[0]-b[0]),Math.abs(a[1]-b[1]),Math.abs(a[2]-b[2]))}
    function find(rgb,o={}){return __find(rgb,o.tol??40,o.in??[],o.min??6,o.max??1e9,!!o.shade).map(b=>({x:b[0],y:b[1],w:b[2],h:b[3],n:b[4]}))}
    function __cs(c){return Array.isArray(c[0])?c:[c]}
    function row(y,c,o={}){return __row(y,__cs(c),o.tol??30,o.from??0,o.to??1000,o.gap??8,!!o.shade).map(r=>({a:r[0],b:r[1],mid:(r[0]+r[1])/2,size:r[1]-r[0]}))}
    function column(x,c,o={}){return __col(x,__cs(c),o.tol??30,o.from??0,o.to??1000,o.gap??8,!!o.shade).map(r=>({a:r[0],b:r[1],mid:(r[0]+r[1])/2,size:r[1]-r[0]}))}
    // A pair of keys as a wheel: pressed for part of each 0.1 s, more the further off `e` is, less when it's already coming back.
    var __l={};
    function lean(e,o={}){const a=o.neg??'left',b=o.pos??'right',k=a+b,t=now(),s=__l[k]??(__l[k]={e:e,t:t,v:0});
     const dt=t-s.t;if(dt>0.004){const v=(e-s.e)/dt;s.v=dt>0.5?0:s.v*0.75+v*0.25;s.e=e;s.t=t}
     let u=(e+s.v*(o.ahead??0.25))/(o.full??100);if(Math.abs(u)<(o.rest??0.08))u=0;const on=Math.abs(u)>=1||(t%0.1)/0.1<Math.abs(u);
     const want=on&&u?(u>0?b:a):null;for(const x of [a,b])if(x!==want)__key(x,false);if(want)down(want);return u}
    // Numbers the program isn't sure of, tried out between lives: every other life changes one or two, and what does better on average stays.
    var __t=null;
    function tune(o){const id=Object.keys(o).map(k=>k+':'+o[k]).join(),old=JSON.parse(__tuned(id)||'null');
     __t=old??{id,best:{...o},mean:0,n:0};__t.now={...__t.best};__t.trial=false;__t.k={...__t.best};
     if(old&&old.n)log('tuned before, '+old.n+' lives: '+JSON.stringify(old.best)+' usually '+old.mean.toFixed(1));return __t.k}
    function life(score){__died();const t=__t;if(!t){log('life: '+score);return}
     const r=v=>Math.round(v*1000)/1000;
     const mid=a=>{const b=[...a].sort((x,y)=>x-y);return b.length?(b[b.length>>1]+b[(b.length-1)>>1])/2:-1/0};t.seen=t.seen??[];t.n++;score=r(score)
     // Judged by the middle of its last five lives: a restart that didn't take or one lucky run says nothing about the numbers.
     if(t.trial){if(score>mid(t.seen)){t.best={...t.k};t.seen=[score,...t.seen.slice(0,1)];log('better: '+score+' with '+JSON.stringify(t.best))}}
     else t.seen=[score,...t.seen].slice(0,5);
     t.mean=mid(t.seen);if(!isFinite(t.mean))t.mean=score;
     log('life '+t.n+': '+score+(t.trial?' (trying '+JSON.stringify(t.k)+')':'')+', the best so far usually '+t.mean.toFixed(1));
     t.trial=!t.trial||Math.random()<0.4;Object.assign(t.k,t.best);
     if(t.trial){const ks=Object.keys(t.best);for(let i=0;i<(Math.random()<0.5?1:2);i++){const k=ks[Math.floor(Math.random()*ks.length)],v=t.best[k];t.k[k]=r(v+(Math.random()*2-1)*0.35*(Math.abs(v)||1))}}
     __keep(t.id,JSON.stringify({id:t.id,best:t.best,mean:t.mean,n:t.n,seen:t.seen}))}
    var __id=0;
    function track(b,inside=[]){const i=++__id;if(typeof b==='string'){if(!__name(i,b,inside))throw new Error(inside.length?'nothing distinct to follow in ['+inside+']':'nothing is called '+b+' yet: give its box')}
     else if(!__track(i,b,inside))throw new Error('nothing distinct to follow in ['+b+']');
     const g=n=>__place(i)[n];return {get x(){return g(0)},get y(){return g(1)},get vx(){return g(2)},get vy(){return g(3)},get seen(){return g(4)==1},get score(){return g(5)}}}
    // Brings something followed with track() to x with two keys, pressing others on the way as it passes given places; false when it doesn't get there.
    async function bring(p,o){const a=o.neg??'left',b=o.pos??'right',tol=o.tol??8,end=now()+(o.s??8),jobs=(o.press??[]).map(j=>[...j]);let bx=p.x,by=p.y,bt=now(),was=p.x;
     while(now()<end){const x=p.x,d=o.x-(x+p.vx*0.09);
      for(const j of jobs)if(!j.done&&(was-j[0])*(x+p.vx*0.03-j[0])<=0){j.done=1;tap(j[1],j[2]??0.15)}
      was=x;if(Math.abs(o.x-x)<=tol&&Math.abs(p.vx)<60){up(a,b);if(Math.abs(p.vy)<40&&(p.x-was)**2<4){if(!o.t0)o.t0=now();if(now()-o.t0>0.12)return true}else o.t0=0;await frame();continue}o.t0=0;
      if(Math.abs(d)<=tol*0.6)up(a,b);else{__key(d>0?a:b,false);down(d>0?b:a)}
      if(Math.hypot(p.x-bx,p.y-by)>6){bx=p.x;by=p.y;bt=now()}else if(now()-bt>1.2&&Math.abs(d)>tol){up(a,b);log(`stuck at ${p.x|0},${p.y|0} on the way to x ${o.x}`);return false}
      if(!p.seen&&now()-bt>1){up(a,b);log(`lost sight of it near ${p.x|0},${p.y|0}`);return false}
      await frame()}
     up(a,b);log(`not at x ${o.x} in time: at ${p.x|0},${p.y|0}`);return false}
    function text(...b){return new Promise(r=>__text(b.flat(),r))}
    function change(...b){b=b.flat();const k=b.join(),a=__thumb(b),o=change.m[k];change.m[k]=a;if(!o)return 0;let d=0;for(let i=0;i<a.length;i++)if(Math.abs(a[i]-o[i])>24)d++;return 100*d/a.length}
    change.m={};
    function look(r=''){up();__end('look',String(r));return new Promise(()=>{})}
    function done(r=''){up();__end('done',String(r));return new Promise(()=>{})}
    """

    // MARK: Pictures

    private func image() -> CGImage? {
        guard pic.w > 0, let p = CGDataProvider(data: Data(pic.px) as CFData) else { return nil }
        return CGImage(width: pic.w, height: pic.h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: pic.w * 4, space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue), provider: p, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
    /// The last pictures in a 2x2 grid, oldest first.
    private static func join(_ s: [(Double, CGImage)]) -> Data? {
        guard s.count > 1, let f = s.first?.1 else { return s.first.map { Screen.encodeJPEG($0.1, quality: 0.8) } }
        guard let c = CGContext(data: nil, width: f.width * 2, height: f.height * ((s.count + 1) / 2), bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue) else { return nil }
        for (i, one) in s.enumerated() { c.draw(one.1, in: CGRect(x: (i % 2) * f.width, y: c.height - (i / 2 + 1) * f.height, width: f.width, height: f.height)) }
        return c.makeImage().map { Screen.encodeJPEG($0, quality: 0.75) }
    }
}

/// Quick questions about a small picture.
enum Pixels {
    typealias Box = (Int, Int, Int, Int)
    @inline(__always) static func close(_ p: UnsafePointer<UInt8>, _ i: Int, _ c: (Int, Int, Int), _ tol: Int) -> Bool {
        abs(Int(p[i + 2]) - c.0) <= tol && abs(Int(p[i + 1]) - c.1) <= tol && abs(Int(p[i]) - c.2) <= tol
    }
    /// The same color in more or less light: its mix of red, green and blue, whatever the brightness. Near black it has none to tell.
    @inline(__always) static func alike(_ p: UnsafePointer<UInt8>, _ i: Int, _ c: (Int, Int, Int), _ tol: Int) -> Bool {
        let r = Int(p[i + 2]), g = Int(p[i + 1]), b = Int(p[i]), s = r + g + b, cs = max(1, c.0 + c.1 + c.2)
        guard s > 75 else { return cs < 75 }
        return abs(r * 384 / s - c.0 * 384 / cs) <= tol && abs(g * 384 / s - c.1 * 384 / cs) <= tol && abs(b * 384 / s - c.2 * 384 / cs) <= tol
    }
    static func middle(_ p: Pilot.Picture, _ b: Box) -> [Int] {
        var r: [UInt8] = [], g: [UInt8] = [], l: [UInt8] = []
        let step = max(1, Int(Double((b.2 - b.0) * (b.3 - b.1)).squareRoot() / 24))
        for y in stride(from: b.1, to: b.3, by: step) { for x in stride(from: b.0, to: b.2, by: step) { let i = (y * p.w + x) * 4; l.append(p.px[i]); g.append(p.px[i + 1]); r.append(p.px[i + 2]) } }
        return [r, g, l].map { let s = $0.sorted(); return s.isEmpty ? 0 : Int(s[s.count / 2]) }
    }
    struct Blob { var x = 0.0, y = 0.0, w = 0.0, h = 0.0, n = 0 }
    /// Connected areas of a color (on a grid of 2 px in large boxes), largest first.
    static func blobs(_ p: Pilot.Picture, _ rgb: [Int], _ tol: Double, _ b: Box, least: Int, most: Int, shade: Bool) -> [Blob] {
        guard rgb.count == 3 else { return [] }
        let c = (rgb[0], rgb[1], rgb[2]), t = Int(tol), w = b.2 - b.0, h = b.3 - b.1
        var on = [Bool](repeating: false, count: w * h), out: [Blob] = [], stack: [Int] = []
        p.px.withUnsafeBufferPointer { px in for y in 0..<h { for x in 0..<w { let i = ((y + b.1) * p.w + x + b.0) * 4; on[y * w + x] = shade ? alike(px.baseAddress!, i, c, t) : close(px.baseAddress!, i, c, t) } } }
        for s in 0..<(w * h) where on[s] {
            on[s] = false; stack.append(s)
            var n = 0, x0 = w, x1 = 0, y0 = h, y1 = 0
            while let i = stack.popLast() {
                let x = i % w, y = i / w; n += 1
                x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y)
                for dy in -1...1 { for dx in -2...2 { let a = x + dx, d = y + dy; if a >= 0, d >= 0, a < w, d < h, on[d * w + a] { on[d * w + a] = false; stack.append(d * w + a) } } }
            }
            if n >= least, n <= most { out.append(Blob(x: Double(x0 + x1 + 1) / 2 + Double(b.0), y: Double(y0 + y1 + 1) / 2 + Double(b.1), w: Double(x1 - x0 + 1), h: Double(y1 - y0 + 1), n: n)) }
        }
        return Array(out.sorted { $0.n > $1.n }.prefix(40))
    }
    static func runs(_ p: Pilot.Picture, y: Int, _ rgbs: [[Int]], _ tol: Double, _ x0: Int, _ x1: Int, gap: Int, shade: Bool) -> [(Double, Double)] {
        line(p, rgbs, tol, max(0, x0), min(p.w, x1), gap, shade) { (y * p.w + $0) * 4 }
    }
    static func columns(_ p: Pilot.Picture, x: Int, _ rgbs: [[Int]], _ tol: Double, _ y0: Int, _ y1: Int, gap: Int, shade: Bool) -> [(Double, Double)] {
        line(p, rgbs, tol, max(0, y0), min(p.h, y1), gap, shade) { ($0 * p.w + x) * 4 }
    }
    /// Stretches of any of these colors along a line, joined over gaps smaller than `gap`; longest first.
    private static func line(_ p: Pilot.Picture, _ rgbs: [[Int]], _ tol: Double, _ from: Int, _ to: Int, _ gap: Int, _ shade: Bool, _ at: (Int) -> Int) -> [(Double, Double)] {
        let cs = rgbs.filter { $0.count == 3 }.map { ($0[0], $0[1], $0[2]) }, t = Int(tol)
        var out: [(Int, Int)] = []
        guard from < to else { return [] }
        p.px.withUnsafeBufferPointer { px in
            for i in from..<to where cs.contains(where: { shade ? alike(px.baseAddress!, at(i), $0, t) : close(px.baseAddress!, at(i), $0, t) }) {
                if let l = out.last, i - l.1 <= gap { out[out.count - 1].1 = i } else { out.append((i, i)) }
            }
        }
        return out.sorted { $0.1 - $0.0 > $1.1 - $1.0 }.prefix(12).map { (Double($0.0), Double($0.1 + 1)) }
    }
    /// A box as 24x24 gray values, to see whether anything in it moves.
    static func thumb(_ p: Pilot.Picture, _ b: Box) -> [Int] {
        (0..<576).map { k in let x = b.0 + (k % 24) * (b.2 - b.0) / 24, y = b.1 + (k / 24) * (b.3 - b.1) / 24, i = (y * p.w + x) * 4; return (Int(p.px[i]) + Int(p.px[i + 1]) * 2 + Int(p.px[i + 2])) / 4 }
    }
}

/// Follows a thing by the colors that set it apart from what's around it, so it may change shape, turn or flicker.
final class Track {
    private(set) var x: Double, y: Double, vx = 0.0, vy = 0.0, seen = true, score = 1.0
    let good: Bool
    private var weight = [Float](repeating: 0, count: 4096)
    private let w: Int, h: Int, full: Float, inside: Pixels.Box
    private var at = 0.0, lost = 0
    /// The picture it was first seen in: what hasn't changed since, outside its own box, is scenery, whatever its color (a red gem beside a red figure).
    private let scene: [UInt8], sceneWidth: Int, own: Pixels.Box
    @inline(__always) private func scenery(_ p: UnsafePointer<UInt8>, _ s: UnsafePointer<UInt8>, _ i: Int, _ x: Int, _ y: Int) -> Bool {
        if x >= own.0, x < own.2, y >= own.1, y < own.3 { return false }
        return abs(Int(p[i]) - Int(s[i])) < 14 && abs(Int(p[i + 1]) - Int(s[i + 1])) < 14 && abs(Int(p[i + 2]) - Int(s[i + 2])) < 14
    }

    @inline(__always) private static func bin(_ p: UnsafePointer<UInt8>, _ i: Int) -> Int { Int(p[i + 2] >> 4) << 8 | Int(p[i + 1] >> 4) << 4 | Int(p[i] >> 4) }

    init(_ p: Pilot.Picture, _ b: Pixels.Box, _ inside: Pixels.Box) {
        w = max(3, b.2 - b.0); h = max(3, b.3 - b.1); x = Double(b.0 + b.2) / 2; y = Double(b.1 + b.3) / 2; self.inside = inside
        scene = p.px; sceneWidth = p.w; let m = 4; self.own = (b.0 - m, b.1 - m, b.2 + m, b.3 + m)
        var own = [Float](repeating: 0, count: 4096), rest = own, no: Float = 0, nr: Float = 0
        p.px.withUnsafeBufferPointer { px in
            for yy in stride(from: inside.1, to: inside.3, by: 1) { for xx in stride(from: inside.0, to: inside.2, by: 1) {
                let k = Self.bin(px.baseAddress!, (yy * p.w + xx) * 4)
                if xx >= b.0, xx < b.2, yy >= b.1, yy < b.3 { own[k] += 1; no += 1 } else if abs(xx - (b.0 + b.2) / 2) < 8 * (b.2 - b.0) || (xx + yy) % 5 == 0 { rest[k] += 1; nr += 1 }
            } }
        }
        for k in 0..<4096 where own[k] > 0 { let r = (own[k] / max(1, no)) / (rest[k] / max(1, nr) + 1e-4); weight[k] = r > 3 ? min(4, log2(r)) : 0 }
        var sum: Float = 0
        for k in 0..<4096 { sum += weight[k] * own[k] }
        full = sum; good = sum > Float(max(6, w * h / 20))
    }

    private var past: [(t: Double, x: Double, y: Double)] = [], base = 0.0
    /// A new program goes on following it from where it was.
    func resume() { at = 0; lost = 0; vx = 0; vy = 0; past = [] }

    /// How it moved, for the model to plan with: its speed along the ground, and its jumps (from, highest point, to).
    func motion(_ back: (Double, Double) -> (Double, Double)) -> String {
        guard past.count > 12 else { return "" }
        let p = past.map { q -> (t: Double, x: Double, y: Double) in let b = back(q.x, q.y); return (q.t, b.0, b.1) }
        var fast: [Double] = [], jumps: [String] = [], i = 4
        while i < p.count {
            let v = (p[i].x - p[i - 4].x) / max(0.01, p[i].t - p[i - 4].t), up = p[i - 4].y - p[i].y
            if abs(up) < 3, abs(v) > 20 { fast.append(abs(v)) }
            if up > 14 {
                let from = p[i - 4]; var top = from, k = i
                while k < p.count { if p[k].y < top.y { top = p[k] }; if k >= i + 4, abs(p[k].y - p[k - 3].y) < 2, abs(p[k].y - p[k - 2].y) < 2, k > i + 6, p[k].y - top.y > 4 || p[k].t - top.t > 0.3 { break }; k += 1 }
                let to = p[min(k, p.count - 1)]
                jumps.append("(\(Int(from.x)),\(Int(from.y)))→top (\(Int(top.x)),\(Int(top.y)))→(\(Int(to.x)),\(Int(to.y)))"); i = k + 4; continue
            }
            i += 1
        }
        let s = fast.sorted()
        return (s.count > 5 ? "; runs \(Int(s[s.count * 3 / 4]))/s" : "") + (jumps.isEmpty ? "" : "; its jumps: " + jumps.suffix(6).joined(separator: ", "))
    }

    func update(_ p: Pilot.Picture, at t: Double) {
        let dt = max(0.005, t - at); at = t
        let far = lost > 6, rx = far ? p.w : max(24, w * 2) + Int(abs(vx) * dt), ry = far ? p.h : max(24, h * 2) + Int(abs(vy) * dt)
        let cx = Int(x + vx * min(dt, 0.1)), cy = Int(y + vy * min(dt, 0.1))
        let x0 = max(inside.0, cx - rx), x1 = min(inside.2, cx + rx), y0 = max(inside.1, cy - ry), y1 = min(inside.3, cy + ry)
        guard x1 - x0 > w, y1 - y0 > h else { lost += 1; seen = lost < 4; return }
        // The place where a box of its size holds the most of its colors: sums over a table of running totals.
        let W = x1 - x0 + 1, H = y1 - y0 + 1
        var sum = [Float](repeating: 0, count: W * H)
        guard p.w == sceneWidth, p.px.count == scene.count else { seen = false; return }
        p.px.withUnsafeBufferPointer { px in scene.withUnsafeBufferPointer { sc in weight.withUnsafeBufferPointer { wt in sum.withUnsafeMutableBufferPointer { s in
            for yy in 1..<H { var line: Float = 0; for xx in 1..<W {
                let X = xx + x0 - 1, Y = yy + y0 - 1, i = (Y * p.w + X) * 4, v = wt[Self.bin(px.baseAddress!, i)]
                if v > 0, !scenery(px.baseAddress!, sc.baseAddress!, i, X, Y) { line += v }
                s[yy * W + xx] = s[(yy - 1) * W + xx] + line
            } }
        } } } }
        var best: Float = -1, bx = 0, by = 0
        for yy in 0..<(H - h) { for xx in 0..<(W - w) {
            let v = sum[(yy + h) * W + xx + w] - sum[yy * W + xx + w] - sum[(yy + h) * W + xx] + sum[yy * W + xx]
            if v > best { best = v; bx = xx; by = yy }
        } }
        score = Double(best / max(1, full))
        guard score > (lost > 6 ? 0.55 : 0.3) else { lost += 1; seen = lost < 4; if !seen { vx = 0; vy = 0 }; return }
        // Its middle: the balance point of its colors in that box.
        var mx: Float = 0, my: Float = 0, m: Float = 0
        for yy in by..<(by + h) { for xx in bx..<(bx + w) { let v = sum[(yy + 1) * W + xx + 1] - sum[yy * W + xx + 1] - sum[(yy + 1) * W + xx] + sum[yy * W + xx]; mx += v * Float(xx); my += v * Float(yy); m += v } }
        let nx = Double(mx / max(m, 0.01)) + Double(x0) + 0.5, ny = Double(my / max(m, 0.01)) + Double(y0) + 0.5
        if lost > 3 { vx = 0; vy = 0 } else { vx = vx * 0.6 + (nx - x) / dt * 0.4; vy = vy * 0.6 + (ny - y) / dt * 0.4 }
        x = nx; y = ny; lost = 0; seen = true
        if t - (past.last?.t ?? -1) > 0.045 { past.append((t, x, y)); if past.count > 1200 { past.removeFirst(400) } }
    }
}

/// Reads the words in a part of the screen: as the app tells them (exact, a few ms once found), else from a sharp picture of it.
actor Reader {
    private var known: [String: [AXUIElement]] = [:], none: [String: Date] = [:]

    func read(_ area: CGRect, pid: pid_t, display: CGDirectDisplayID) async -> String {
        let key = "\(area)"
        if let e = known[key] {
            let s = e.map(Self.words)
            if s.allSatisfy({ $0 != nil }) { return s.compactMap { $0 }.joined(separator: " ") }
            known[key] = nil
        }
        if none[key].map({ Date().timeIntervalSince($0) > 5 }) ?? true {
            let items = AXTree.shared.look(pid: pid, all: false, max: 700, budget: 0.4).items.filter { i in
                guard ["text", "heading", "link", "button", "label"].contains(i.role) || i.role.isEmpty, let f = UIElements.frame(i.element), f.width > 0 else { return false }
                return area.contains(CGPoint(x: f.midX, y: f.midY))
            }
            let e = items.map(\.element).filter { Self.words($0) != nil }
            if !e.isEmpty { known[key] = e; return e.compactMap(Self.words).joined(separator: " ") }
            none[key] = Date()
        }
        guard let f = try? await Screen.capture(maxWidth: 1600, quality: 0.95, display: display, region: area) else { return "" }
        let r = VNRecognizeTextRequest(); r.recognitionLevel = .accurate; r.usesLanguageCorrection = false
        try? VNImageRequestHandler(data: f.jpeg).perform([r])
        return (r.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
    }
    private static func words(_ e: AXUIElement) -> String? {
        for k in [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute] { if let s = UIElements.attr(e, k) as? String, !s.isEmpty { return s } }
        return nil
    }
}

/// What programs found out about their own numbers, kept on this Mac.
enum Tuned {
    static let file = Paths.support.appendingPathComponent("tuned.json")
    private static let lock = NSLock()
    nonisolated(unsafe) private static var all: [String: String]?
    private static func load() -> [String: String] { all ?? ((try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]) }
    static func get(_ k: String) -> String? { lock.withLock { let a = load(); all = a; return a[k] } }
    static func set(_ k: String, _ v: String) {
        lock.withLock { var a = load(); if a.count > 300 { a = [:] }; a[k] = v; all = a; if let d = try? JSONEncoder().encode(a) { try? d.write(to: file, options: .atomic) } }
    }
}
