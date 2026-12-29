import AppKit
import AVFoundation
import AudioToolbox
import CoreGraphics
import ImageIO
// Assert-based tests (Command Line Tools ship no XCTest). Run: swift run altitude-tests
import Foundation
import AltitudeCore

// `altitude-tests bench`: startup, capture, STT, TTS and first-token numbers (written to bench.json).
if CommandLine.arguments.dropFirst().first == "bench" {
    await Bench.run(settings: Settings.load())
    exit(0)
}

// `altitude-tests mic`: opens the microphone, then changes its sample rate and makes opening it fail the way it did after a sleep, and checks
// sound still arrives. Puts the rate back. A real sleep has to be tried by hand: look for "microphone reopened" in the log.
if CommandLine.arguments.dropFirst().first == "mic" {
    let system = AudioObjectID(kAudioObjectSystemObject)
    func at(_ s: AudioObjectPropertySelector) -> AudioObjectPropertyAddress { .init(mSelector: s, mScope: kAudioObjectPropertyScopeGlobal, mElement: 0) }
    func get<T>(_ o: AudioObjectID, _ s: AudioObjectPropertySelector, _ start: T) -> T {
        var a = at(s), v = start, size = UInt32(MemoryLayout<T>.size)
        _ = withUnsafeMutablePointer(to: &v) { AudioObjectGetPropertyData(o, &a, 0, nil, &size, $0) }; return v
    }
    func set<T>(_ o: AudioObjectID, _ s: AudioObjectPropertySelector, _ value: T) {
        var a = at(s), v = value
        let e = withUnsafePointer(to: &v) { AudioObjectSetPropertyData(o, &a, 0, nil, UInt32(MemoryLayout<T>.size), $0) }
        if e != 0 { print("couldn't set \(o): \(e)") }
    }
    func name(_ d: AudioDeviceID) -> String { var a = at(kAudioObjectPropertyName), v: Unmanaged<CFString>?, size = UInt32(8); AudioObjectGetPropertyData(d, &a, 0, nil, &size, &v); return v.map { $0.takeRetainedValue() as String } ?? "?" }
    let usual = get(system, kAudioHardwarePropertyDefaultInputDevice, AudioDeviceID(0)), usualRate = get(usual, kAudioDevicePropertyNominalSampleRate, 0.0)
    final class Count: @unchecked Sendable { let lock = NSLock(); var n = 0; var value: Int { lock.withLock { n } } }
    let heard = Count(), reopened = Count()
    let l = Listener(whisper: try Whisper(model: URL(fileURLWithPath: "vendor/models/ggml-base.en-q5_1.bin")))
    l.onLevel = { _ in heard.lock.withLock { heard.n += 1 } }
    l.onRestart = { why in reopened.lock.withLock { reopened.n += 1 }; print("  reopened:", why ?? "ok") }
    /// Sound still arrives a second after the change, or comes back within 10 s.
    func arriving(_ what: String) async -> Bool {
        try? await Task.sleep(for: .seconds(1.2))
        let t0 = Date(), before = heard.value
        while heard.value < before + 5, Date().timeIntervalSince(t0) < 10 { try? await Task.sleep(for: .milliseconds(50)) }
        let fine = heard.value >= before + 5, d = get(system, kAudioHardwarePropertyDefaultInputDevice, AudioDeviceID(0))
        print("\(what): \(name(d)), \(Int(get(d, kAudioDevicePropertyNominalSampleRate, 0.0))) Hz: \(fine ? "hears" : "DEAF")"); return fine
    }
    try l.start()
    var ok = await arriving("start")
    let odd = usualRate == 44100 ? 48000.0 : 44100
    set(usual, kAudioDevicePropertyNominalSampleRate, odd); ok = await arriving("other rate") && ok
    set(usual, kAudioDevicePropertyNominalSampleRate, usualRate); ok = await arriving("as it was") && ok
    for r in [odd, usualRate] {   // changed while closed: the connection made before remembers the old rate
        l.stop(); set(usual, kAudioDevicePropertyNominalSampleRate, r); try? await Task.sleep(for: .seconds(0.3))
        try l.start(); ok = await arriving("changed while closed") && ok
    }
    // A connection that fails the way it did after a sleep: an Objective-C exception, three times in a row. It used to end the app.
    for asleep in [false, true] {
        var left = 3
        l.opening = { if left > 0 { left -= 1; NSException(name: .init("com.apple.coreaudio.avfaudio"), reason: "required condition is false (test)").raise() } }
        if asleep { l.stop(); try l.start(keepTrying: true) } else { l.reopen() }
        ok = await arriving("failed three times" + (asleep ? " on starting" : "")) && left == 0 && ok
    }
    // While the Mac sleeps it's off, whatever happens, and it comes back after.
    l.pause(); l.reopen(); l.stop(); try l.start(keepTrying: true); try? await Task.sleep(for: .seconds(0.3))
    let quiet = heard.value; try? await Task.sleep(for: .seconds(2))
    print("paused: \(heard.value == quiet ? "hears nothing" : "STILL LISTENING")"); ok = heard.value == quiet && ok
    l.resume(); ok = await arriving("resumed") && ok
    // One that keeps failing stays stopped once it's stopped.
    l.opening = { NSException(name: .genericException, reason: "test").raise() }; l.reopen(); l.stop(); l.opening = nil
    let n = heard.value; try? await Task.sleep(for: .seconds(1.5))
    if heard.value != n || l.running { print("still listening after stop"); ok = false }
    print("reopened \(reopened.value) times;", ok ? "ok" : "FAILED: deaf after a change"); exit(ok ? 0 : 1)
}

// `altitude-tests cli <n> [provider] [model]`: n back-to-back calls to a CLI provider, timed.
if CommandLine.arguments.dropFirst().first == "cli" {
    let args = Array(CommandLine.arguments.dropFirst(2))
    let n = Int(args.first ?? "") ?? 10
    let s = Settings.load()
    var cfg = args.count >= 2 ? (s.providers.first(where: { $0.id == args[1] }) ?? s.active) : s.active
    if args.count >= 3 { cfg.model = args[2] }
    let client = ChatClient(cfg)
    if cfg.kind == .antigravity { print("models:", (try? await client.listModels())?.prefix(6).joined(separator: ", ") ?? "") }
    for i in 1...n {
        let t0 = Date()
        let (r, u) = try await client.stream([ChatMessage(.system, "Reply with JSON only."), ChatMessage(.user, "Reply {\"n\":\(i)}")]) { _ in }
        print(String(format: "%2d %.2f s (in:%d cached:%d) %@", i, Date().timeIntervalSince(t0), u.input, u.cached, r.trimmingCharacters(in: .whitespacesAndNewlines)))
    }
    CLIModel.Pool.shared.drain()
    exit(0)
}

// `altitude-tests cli-parallel <shot.jpg>`: Antigravity's first reply from cold and after warming, then three screenshot requests at once.
if CommandLine.arguments.dropFirst().first == "cli-parallel", CommandLine.arguments.count >= 3 {
    let cfg = Settings.load().active
    guard cfg.kind == .antigravity else { print("the active provider isn't Antigravity"); exit(1) }
    let jpeg = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2]))
    @Sendable func one(_ tag: String) async -> String {
        let t0 = Date()
        do {
            let (r, _) = try await ChatClient(cfg).stream([ChatMessage(.system, "Reply with ONE JSON object."),
                ChatMessage(.user, "Reply {\"id\":\"\(tag)\",\"app\":\"the app in front in the screenshot\"}", jpeg: jpeg)]) { _ in }
            return String(format: "%.2f s %@", Date().timeIntervalSince(t0), r.contains("\"\(tag)\"") ? "right" : "WRONG: \(r.prefix(80))")
        } catch { return "FAILED: \(error.localizedDescription)" }
    }
    _ = CLIModel.binary(.antigravity)   // looking up the shell's PATH happens once per launch; not timed
    for i in 1...3 {
        await Antigravity.shared.drain(); print("cold  ", await one("c\(i)"))
        await Antigravity.shared.drain(); await Antigravity.shared.warm(); print("warmed", await one("w\(i)"))
    }
    for i in 1...2 {
        let t0 = Date()
        async let a = one("a\(i)"), b = one("b\(i)"), c = one("d\(i)")
        let all = await [a, b, c]
        print(String(format: "3 at once: all done %.2f s | ", Date().timeIntervalSince(t0)) + all.joined(separator: " | "))
    }
    // Stopping one request must not disturb another, or the next.
    let stopped = Task { await one("stop") }
    async let other = one("other")
    try await Task.sleep(nanoseconds: 700_000_000); stopped.cancel()
    print("stopped:", await stopped.value, "| alongside it:", await other, "| after:", await one("after"), "| same process:", await Antigravity.shared.isWarm)
    await Antigravity.shared.drain()
    exit(0)
}

// `altitude-tests settle <folder> <url>...`: opens each page in its own Safari window and records the screen for 5 s: how much of it
// changes from one small capture to the next, and how far each is from the final picture. For judging how long to wait before
// looking (the end of `Agent.step`). Writes settle.csv and the captures to the folder. Nobody may be using the Mac.
if CommandLine.arguments.dropFirst().first == "settle", CommandLine.arguments.count >= 4 {
    let dir = URL(fileURLWithPath: CommandLine.arguments[2])
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    func osa(_ script: String) -> String {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript"); p.arguments = ["-e", "with timeout of 10 seconds", "-e", script, "-e", "end timeout"]
        p.standardOutput = out; try? p.run(); p.waitUntilExit()
        return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    func gray(_ jpeg: Data) -> (w: Int, px: [UInt8]) {
        guard let src = CGImageSourceCreateWithData(jpeg as CFData, nil), let im = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return (0, []) }
        var px = [UInt8](repeating: 0, count: im.width * im.height)
        px.withUnsafeMutableBytes { b in
            CGContext(data: b.baseAddress, width: im.width, height: im.height, bitsPerComponent: 8, bytesPerRow: im.width,
                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)?.draw(im, in: CGRect(x: 0, y: 0, width: im.width, height: im.height))
        }
        return (im.width, px)
    }
    /// Percent of pixels that clearly differ, and the rectangle they're in.
    func diff(_ a: (w: Int, px: [UInt8]), _ b: (w: Int, px: [UInt8])) -> (pct: Double, box: String) {
        guard a.px.count == b.px.count, a.w > 0 else { return (100, "") }
        var n = 0, x0 = Int.max, x1 = -1, y0 = Int.max, y1 = -1
        for i in a.px.indices where abs(Int(a.px[i]) - Int(b.px[i])) > 24 {
            n += 1; let x = i % a.w, y = i / a.w
            x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y)
        }
        return (100 * Double(n) / Double(a.px.count), n == 0 ? "" : "\(x0)-\(x1)x\(y0)-\(y1)")
    }
    let window = osa("tell application \"Safari\"\nactivate\nmake new document\nreturn id of front window\nend tell")
    guard Int(window) != nil else { print("can't control Safari"); exit(1) }
    defer { _ = osa("tell application \"Safari\" to close window id \(window)") }
    Thread.sleep(forTimeInterval: 1)
    var csv = "page,t,capture_s,exact,prev_pct,final_pct,box\n"
    for (n, url) in CommandLine.arguments.dropFirst(3).enumerated() {
        _ = osa("tell application \"Safari\" to set URL of current tab of window id \(window) to \"\(url)\"")
        let t0 = Date()
        var shots: [(t: Double, took: Double, hash: UInt64, g: (w: Int, px: [UInt8]))] = []
        while Date().timeIntervalSince(t0) < 5 {
            let s0 = Date()
            let f = try await Screen.capture(maxWidth: 480)
            let t = s0.timeIntervalSince(t0)
            try f.jpeg.write(to: dir.appendingPathComponent(String(format: "%d-%04d.jpg", n, Int(t * 1000))))
            shots.append((t, Date().timeIntervalSince(s0), f.hash, gray(f.jpeg)))
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        for (i, s) in shots.enumerated() {
            let p = i > 0 ? diff(shots[i - 1].g, s.g) : (100, "")
            csv += String(format: "%d,%.2f,%.3f,%d,%.2f,%.2f,%@\n", n, s.t, s.took, i > 0 && shots[i - 1].hash == s.hash ? 1 : 0, p.0, diff(s.g, shots.last!.g).pct, p.1)
        }
        print(n, url, shots.count, "captures")
    }
    try csv.write(to: dir.appendingPathComponent("settle.csv"), atomically: true, encoding: .utf8)
    _ = osa("tell application \"Safari\" to close window id \(window)")
    exit(0)
}

// `altitude-tests trail <folder>`: how the silence kept after the words changes what Parakeet hears. NN_voice.wav with NN.txt.
if CommandLine.arguments.dropFirst().first == "trail", CommandLine.arguments.count >= 3 {
    let dir = URL(fileURLWithPath: CommandLine.arguments[2]), p = try Parakeet()
    func norm(_ t: String) -> String { t.lowercased().filter { $0.isLetter || $0.isNumber || $0 == " " } }
    let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).filter { $0.pathExtension == "wav" }.sorted { $0.path < $1.path }
    let trails = [0.1, 0.3, 0.5, 0.8, 1.2]
    var right = [Int](repeating: 0, count: trails.count), differs = 0
    for f in files {
        let want = try String(contentsOf: dir.appendingPathComponent(String(f.lastPathComponent.prefix(2)) + ".txt"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        var x = try readWAV(f.path)
        while let l = x.last, abs(l) < 0.005 { x.removeLast() }
        while let a = x.first, abs(a) < 0.005 { x.removeFirst() }
        var g = SystemRandomNumberGenerator(); let hiss = { Float.random(in: -0.004...0.004, using: &g) }
        let heard = trails.map { t in p.transcribe(((0..<8000).map { _ in Float(0) } + x.map { $0 * 0.25 } + [Float](repeating: 0, count: Int(t * 16000))).map { $0 + hiss() }) }
        for (i, h) in heard.enumerated() where norm(h) == norm(want) { right[i] += 1 }
        if Set(heard.map(norm)).count > 1 { differs += 1 }
        if heard.contains(where: { norm($0) != norm(want) }) { print(f.lastPathComponent, "|", want, "|", heard.joined(separator: " / ")) }
    }
    print("right, by seconds of silence after the words:", zip(trails, right).map { "\($0): \($1)/\(files.count)" }.joined(separator: "  "), "| heard differently depending on it:", differs)
    exit(0)
}

// `altitude-tests notes <file>`: lines of "final text<tab>last draft": the speech note each would get, with the apps on this Mac.
if CommandLine.arguments.dropFirst().first == "notes", CommandLine.arguments.count >= 3 {
    for l in try String(contentsOfFile: CommandLine.arguments[2], encoding: .utf8).split(separator: "\n") {
        let p = l.split(separator: "\t", omittingEmptySubsequences: false).map(String.init), t = Date()
        let n = Hearing.note(p[0], draft: p.count > 1 ? p[1] : "")
        print(String(format: "%.0f ms  ", Date().timeIntervalSince(t) * 1000) + p[0].prefix(70) + (n.map { "\n        \($0)" } ?? ""))
    }
    exit(0)
}

// `altitude-tests meant <file>`: lines of "final text<tab>last draft", asked of the real model with the real prompt and this screen, with
// and without the speech note. Prints the first actions it would take; nothing is carried out.
if CommandLine.arguments.dropFirst().first == "meant", CommandLine.arguments.count >= 3 {
    let cfg = Settings.load().active
    @Sendable func first(_ text: String, _ note: String?) async -> String {
        final class Box: @unchecked Sendable { var reply = "no reply" }
        let box = Box()
        var s = Settings.load(); s.dryRun = true; s.useMemory = false
        let agent = Agent(settings: s)
        agent.scriptedModel = { messages in
            if let r = try? await ChatClient(cfg).stream(messages, onDelta: { _ in }).0 { box.reply = r }
            return #"{"status":"x","seen":"","actions":[],"note":"","done":true}"#   // whatever it wanted, do nothing
        }
        agent.send(text, note: note)
        try? await Task.sleep(nanoseconds: 300_000_000)
        while agent.isRunning { try? await Task.sleep(nanoseconds: 50_000_000) }
        let o = Agent.review(box.reply, width: 1000, height: 1000)
        let acts = (try? JSONSerialization.data(withJSONObject: o.actions, options: [.sortedKeys, .withoutEscapingSlashes])).map { String(decoding: $0, as: UTF8.self) } ?? ""
        return "\(acts.prefix(230)) \((o.object["say"] as? String).map { "| say: \($0.prefix(110))" } ?? "")"
    }
    for l in try String(contentsOfFile: CommandLine.arguments[2], encoding: .utf8).split(separator: "\n") {
        let p = l.split(separator: "\t", omittingEmptySubsequences: false).map(String.init), note = Hearing.note(p[0], draft: p.count > 1 ? p[1] : "")
        async let plain = first(p[0], nil), noted = note == nil ? "(no note)" : first(p[0], note)
        print("\(p[0])  \(note ?? "")\n   without: \(await plain)\n   with:    \(await noted)")
    }
    await Antigravity.shared.drain()
    exit(0)
}

// `altitude-tests cli-shot <n> <provider> <model> [shot.jpg]`: n-step ContextWindow + screenshot benchmark via ChatClient.
if CommandLine.arguments.dropFirst().first == "cli-shot" {
    let args = Array(CommandLine.arguments.dropFirst(2))
    let n = Int(args.first ?? "") ?? 3
    let s = Settings.load()
    var cfg = args.count >= 2 ? (s.providers.first(where: { $0.id == args[1] }) ?? s.active) : s.active
    if args.count >= 3 { cfg.model = args[2] }
    let shotPath = args.count >= 4 ? args[3] : NSHomeDirectory() + "/Library/Caches/Altitude/shots/18.jpg"
    let jpeg = try Data(contentsOf: URL(fileURLWithPath: shotPath))
    let client = ChatClient(cfg)
    let sys = """
    You are Daedalus. You see the user's Mac in a screenshot each turn and operate it with mouse and keyboard actions.
    Reply with ONE JSON object and nothing else:
    {"status":"2-4 word title","seen":"what the screenshot shows","actions":[],"note":"what you did","done":false}
    """
    var ctx = ContextWindow(keepTurns: 4, budgetTokens: 6000)
    for i in 1...n {
        let userText = i == 1
            ? "NEW REQUEST. User: Check what app is open on screen.\n(screenshot 1512x982; coordinates 0..1000)"
            : "Continue (step \(i)). The task: Check what app is open on screen.\n(screenshot 1512x982; coordinates 0..1000)"
        let msgs = ctx.messages(system: sys, current: userText, jpeg: jpeg)
        let t0 = Date()
        let (r, u) = try await client.stream(msgs) { _ in }
        let ft = u.firstTokenSeconds.map { String(format: "%.2f", $0) } ?? "-"
        print(String(format: "%2d ft:%@s total:%.2fs (in:%d cached:%d out:%d) %@", i, ft, Date().timeIntervalSince(t0), u.input, u.cached, u.output, r.trimmingCharacters(in: .whitespacesAndNewlines).prefix(90) as NSString))
        ctx.append(user: userText, reply: r, note: "step \(i)")
    }
    CLIModel.Pool.shared.drain()
    exit(0)
}

// `altitude-tests intent [provider] [model]`: send, draft or brainstorm? What the model would do in a made-up chat. Nothing is typed or sent.
if CommandLine.arguments.dropFirst().first == "intent" {
    let args = Array(CommandLine.arguments.dropFirst(2)), s = Settings.load()
    var cfg = s.providers.first(where: { $0.id == (args.first ?? s.activeProvider) }) ?? s.active
    if args.count >= 2 { cfg.model = args[1] }
    var mine = s; mine.memory = []; mine.customInstructions = ""; mine.activeProvider = cfg.id
    let size = NSSize(width: 1512, height: 982)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1512, pixelsHigh: 982, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSColor.white.setFill(); NSRect(origin: .zero, size: size).fill()
    func put(_ t: String, _ x: Double, _ top: Double, _ px: Double = 18) { (t as NSString).draw(at: NSPoint(x: x, y: 982 - top - px), withAttributes: [.font: NSFont.systemFont(ofSize: px), .foregroundColor: NSColor.black]) }
    put("Messages", 30, 12, 15); put("Sam Example", 40, 80); put("Sam Example", 700, 50, 22); put("Are we still on for dinner on Friday?", 450, 300); put("iMessage", 460, 930, 16)
    NSColor.gray.setStroke(); NSBezierPath(rect: NSRect(x: 440, y: 18, width: 1030, height: 40)).stroke(); NSBezierPath(rect: NSRect(x: 420, y: 0, width: 1, height: 982)).stroke()
    let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.8])!, system = Agent(settings: mine).systemPrompt
    for ask in ["Text Sam that I'll be there at 7.", "Draft a reply saying I'll be there at 7.", "What should I say to Sam? Give me a couple of ideas.", "Tell Sam yes and send it.", "Reply that Friday works, but don't send it yet."] {
        let msg = ChatMessage(.user, "NEW REQUEST. User: \(ask)\n(Messages is in front; screenshot 1512x982)\nUI elements here (click one exactly with {\"press\":n}): 1 button \"Sam Example\" (100,90); 2 field \"Message\" (950,945)", jpeg: jpeg)
        let (r, _) = try await ChatClient(cfg).stream([ChatMessage(.system, system), msg]) { _ in }
        let acts = Agent.review(r, width: 1512, height: 982).actions
        let sends = acts.contains { ["return", "enter", "cmd+return"].contains(($0["key"] as? String ?? "").lowercased()) }, asks = acts.contains { $0["confirm"] != nil }, types = acts.contains { $0["type"] != nil }
        print("\(ask)\n   -> \(asks ? "ASKS FIRST" : sends ? "sends" : types ? "types, not sent" : "types nothing")  \(r.trimmingCharacters(in: .whitespacesAndNewlines).suffix(330))")
    }
    exit(0)
}

// `altitude-tests voices <dir>`: enroll from enroll*.wav, then how close every other clip (and 1.5 s pieces) is to that voice.
if CommandLine.arguments.dropFirst().first == "voices", CommandLine.arguments.count >= 3 {
    let dir = URL(fileURLWithPath: CommandLine.arguments[2])
    func load(_ u: URL) -> [Float] {
        guard let f = try? AVAudioFile(forReading: u, commonFormat: .pcmFormatFloat32, interleaved: false),
              let b = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length)), (try? f.read(into: b)) != nil,
              let ch = b.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: ch, count: Int(b.frameLength)))
    }
    let vp = try VoicePrint()
    let files = (try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)).filter { $0.pathExtension == "wav" }.sorted { $0.path < $1.path }
    let t0 = Date()
    let prof = VoicePrint.profile(from: files.filter { $0.lastPathComponent.hasPrefix("enroll") }.compactMap { vp.embed(load($0)) })!
    print(String(format: "enrolled in %.2fs, dim %d, threshold %.2f", Date().timeIntervalSince(t0), vp.dim, VoicePrint.threshold))
    var clips: [(String, [Float])] = files.filter { !$0.lastPathComponent.hasPrefix("enroll") }.map { ($0.deletingPathExtension().lastPathComponent, load($0)) }
    if let me = clips.first(where: { $0.0 == "me_a" })?.1, let bg = clips.first(where: { $0.0 == "other_daniel" })?.1 {
        let n = min(me.count, bg.count)
        clips.append(("me_a + daniel at half volume", (0..<n).map { me[$0] + 0.5 * bg[$0] }))
        clips.append(("daniel + me_a at a quarter", (0..<n).map { bg[$0] + 0.25 * me[$0] }))
    }
    for (name, x) in clips {
        let t = Date()
        let whole = vp.embed(x).map { VoicePrint.similarity($0, prof) } ?? -1
        let ms = Date().timeIntervalSince(t) * 1000
        let pieces = stride(from: 0, to: max(0, x.count - 24000 + 1), by: 24000).compactMap { vp.embed(Array(x[$0..<($0 + 24000)])).map { VoicePrint.similarity($0, prof) } }
        print(String(format: "%-30@ whole %.2f (%@) %.0f ms | 1.5 s pieces: %@", name as NSString, whole, whole >= VoicePrint.threshold ? "YOU" : "ignored", ms,
                     pieces.map { String(format: "%.2f", $0) }.joined(separator: " ")))
    }
    exit(0)
}

// `altitude-tests say <out.wav> <voice> <text>`: Kokoro to a WAV file (demo-video voice-overs).
if CommandLine.arguments.dropFirst().first == "say", CommandLine.arguments.count >= 5 {
    let a = CommandLine.arguments
    let k = try Kokoro()
    let samples = k.synthesize(a[4...].joined(separator: " "), voice: Int32(a[3]) ?? 0, speed: 1.0)
    try writeWAV(samples, rate: k.sampleRate, to: a[2])
    exit(samples.isEmpty ? 1 : 0)
}

// `altitude-tests draft <model file> <wav>`: live-transcript drafts of a recording, as they'd appear while you talk.
func drafts() throws {
    let a = CommandLine.arguments
    let w = try Whisper(model: Whisper.modelURL(a[2]))
    let f = try AVAudioFile(forReading: URL(fileURLWithPath: a[3]))
    let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length))!
    try f.read(into: buf)
    let s = Bench.resample(Array(UnsafeBufferPointer(start: buf.floatChannelData![0], count: Int(buf.frameLength))), from: Int(f.processingFormat.sampleRate))
    for n in stride(from: 11200, through: s.count, by: 11200) {
        let t0 = Date(); let text = w.transcribe(Array(s.prefix(n)), draft: true)
        print(String(format: "%.1fs %4.0fms  ", Double(n) / 16000, Date().timeIntervalSince(t0) * 1000) + text)
    }
    let t0 = Date(); let final = w.transcribe(s)
    print(String(format: "final (%.0f ms): ", Date().timeIntervalSince(t0) * 1000) + final)
}
if CommandLine.arguments.dropFirst().first == "draft", CommandLine.arguments.count >= 4 { try drafts(); exit(0) }   // Whisper is freed before exit

// `altitude-tests quit <model file> <held | freeing:ms>`: exits while a Whisper model is still held, or that many ms after a
// background thread starts freeing it (an audio block often lets go of it last). Must exit 0, not abort.
if CommandLine.arguments.dropFirst().first == "quit", CommandLine.arguments.count >= 4 {
    final class Box: @unchecked Sendable { var w: Whisper?; init(_ w: Whisper) { self.w = w } }
    let box = Box(try Whisper(model: URL(fileURLWithPath: CommandLine.arguments[2])))
    if let ms = Double(CommandLine.arguments[3].replacingOccurrences(of: "freeing:", with: "")) {
        DispatchQueue(label: "quit-test").async { box.w = nil }
        usleep(useconds_t(ms * 1000))
    }
    exit(0)
}

// `altitude-tests hear <model file> <clip.wav | pause:seconds>...`: replays clips and pauses through the real Listener in
// real time (as the microphone would deliver them) and prints each draft and each finished turn.
func readWAV(_ path: String) throws -> [Float] {
    let f = try AVAudioFile(forReading: URL(fileURLWithPath: path))
    let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length))!
    try f.read(into: buf)
    return Bench.resample(Array(UnsafeBufferPointer(start: buf.floatChannelData![0], count: Int(buf.frameLength))), from: Int(f.processingFormat.sampleRate))
}
func hear() throws {
    let a = CommandLine.arguments
    let l = Listener(whisper: try Whisper(model: Whisper.modelURL(a[2])))
    // ALTITUDE_PARAKEET=1: transcribe with Parakeet (the app's default engine).
    if ProcessInfo.processInfo.environment["ALTITUDE_PARAKEET"] == "1" {
        let t0 = Date()
        l.parakeet = try Parakeet()
        print(String(format: "(Parakeet loaded in %.2f s)", Date().timeIntervalSince(t0)))
    }
    // ALTITUDE_LIVE=1: use Apple's live on-device recognizer.
    if ProcessInfo.processInfo.environment["ALTITUDE_LIVE"] == "1" {
        final class Box: @unchecked Sendable { var t: LiveTranscriber? }
        let box = Box(), ready = DispatchSemaphore(value: 0)
        Task { box.t = await AppleSpeech.make(); ready.signal() }
        ready.wait()
        l.live = box.t
        print(box.t == nil ? "(Apple live speech unavailable: Whisper only)" : "(Apple live speech on; Whisper is the fallback)")
    }
    // ALTITUDE_VOICEPRINT=<dir>: only your voice, enrolled from <dir>/enroll*.wav.
    if let dir = ProcessInfo.processInfo.environment["ALTITUDE_VOICEPRINT"] {
        let vp = try VoicePrint()
        let files = try FileManager.default.contentsOfDirectory(atPath: dir).filter { $0.hasPrefix("enroll") }.sorted()
        l.voice = vp
        l.profile = VoicePrint.profile(from: try files.compactMap { vp.embed(try readWAV(dir + "/" + $0)) })
        l.onIgnored = { sim in print(String(format: "  [ignored: not your voice, match %.2f]", sim)) }
        print("(only your voice: enrolled from \(files.count) clips)")
    }
    var audio: [Float] = []
    for item in a[3...] {
        if item.hasPrefix("pause:") { audio += [Float](repeating: 0, count: Int((Double(item.dropFirst(6)) ?? 1) * 16000)) }
        else { audio += try readWAV(item) }
    }
    print(String(format: "(speech ends at %.1fs of audio)", Double(audio.count) / 16000))
    audio += [Float](repeating: 0, count: 16000 * 4)
    let t0 = Date()
    final class Fed: @unchecked Sendable { var samples = 0 }
    let fed = Fed()
    let stamp = { String(format: "%5.1fs (audio %4.1fs) ", Date().timeIntervalSince(t0), Double(fed.samples) / 16000) }
    l.onPartial = { print(stamp() + "draft: " + $0) }
    l.onText = { print(stamp() + "TURN: " + $0) }
    for start in stride(from: 0, to: audio.count, by: 1600) {
        l.feed(Array(audio[start..<min(start + 1600, audio.count)]))
        fed.samples = min(start + 1600, audio.count)
        Thread.sleep(until: t0 + Double(fed.samples) / 16000)   // real time, without drift
    }
    Thread.sleep(forTimeInterval: 3)
}
if CommandLine.arguments.dropFirst().first == "hear", CommandLine.arguments.count >= 4 { try hear(); exit(0) }

/// 16-bit mono PCM WAV.
func writeWAV(_ s: [Float], rate: Int, to path: String) throws {
    var d = Data()
    func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
    func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
    d.append(contentsOf: Array("RIFF".utf8)); u32(UInt32(36 + s.count * 2)); d.append(contentsOf: Array("WAVEfmt ".utf8))
    u32(16); u16(1); u16(1); u32(UInt32(rate)); u32(UInt32(rate * 2)); u16(2); u16(16)
    d.append(contentsOf: Array("data".utf8)); u32(UInt32(s.count * 2))
    for x in s { u16(UInt16(bitPattern: Int16(max(-1, min(1, x)) * 32767))) }
    try d.write(to: URL(fileURLWithPath: path))
}

/// `altitude-tests echo <dir> <out.wav> [voice.wav at-seconds level]...`: remove the Mac's own sound from a recording made
/// with `--echo-record`, with voices mixed into the mic at a level (RMS). Writes the mix and the cleaned result.
func echoTest() throws {
    let a = CommandLine.arguments, dir = a[2]
    func load(_ k: String) throws -> [([Float], Double)] {
        let d = try Data(contentsOf: URL(fileURLWithPath: "\(dir)/\(k).f32"))
        let all = d.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        var i = 0
        return try String(contentsOfFile: "\(dir)/\(k).txt", encoding: .utf8).split(separator: "\n").map { line in
            let f = line.split(separator: " "), n = Int(f[1])!
            defer { i += n }
            return (Array(all[i..<(i + n)]), Double(f[0])!)
        }
    }
    var mic = try load("mic"); let ref = try load("ref")
    var flat = mic.flatMap { $0.0 }
    for k in stride(from: 4, to: a.count - 2, by: 3) {
        let v = try readWAV(a[k]), at = Int(Double(a[k + 1])! * 16000), level = Float(a[k + 2])!
        let g = level / sqrt(v.reduce(0) { $0 + $1 * $1 } / Float(v.count))
        for (i, x) in v.enumerated() where at + i < flat.count { flat[at + i] += x * g }
    }
    var i = 0
    for k in mic.indices { let n = mic[k].0.count; mic[k].0 = Array(flat[i..<(i + n)]); i += n }
    let er = EchoRemover(); var out: [Float] = [], r = 0
    let t0 = Date()
    for (s, t) in mic {
        while r < ref.count, ref[r].1 <= t + 0.1 { er.playing(ref[r].0, at: ref[r].1); r += 1 }
        out += er.clean(s, at: t)
    }
    print(String(format: "cleaned %.1fs in %.2fs", Double(flat.count) / 16000, Date().timeIntervalSince(t0)))
    func rms(_ x: ArraySlice<Float>) -> Float { sqrt(x.reduce(0) { $0 + $1 * $1 } / Float(max(1, x.count))) }
    for sec in 0..<(out.count / 16000) { print(String(format: "%2d  mic %.4f  cleaned %.4f", sec, rms(flat[(sec * 16000)..<((sec + 1) * 16000)]), rms(out[(sec * 16000)..<((sec + 1) * 16000)]))) }
    try writeWAV(flat, rate: 16000, to: a[3].replacingOccurrences(of: ".wav", with: "-raw.wav"))
    try writeWAV(out, rate: 16000, to: a[3])
}

/// `altitude-tests scene <mic.wav> <ref.wav> <enroll dir>`: the whole path, faster than real time: the Mac plays ref while the
/// mic hears mic; prints each judged turn. ref "-": nothing playing.
nonisolated(unsafe) var sceneAt = 0
nonisolated(unsafe) var again: (@Sendable (String) -> Void)?
func sceneTest() throws {
    let a = CommandLine.arguments, vp = try VoicePrint()
    VoicePrint.threshold = 0.46
    let l = Listener(whisper: try Whisper(model: URL(fileURLWithPath: ProcessInfo.processInfo.environment["ALTITUDE_WHISPER"]!)))
    let asleep = ProcessInfo.processInfo.environment["ALTITUDE_WAKE"] == "1"
    if asleep { l.silence = 0.5; l.onWake = { r in print(String(format: "  WOKE at %.2fs, then: \"%@\"", Double(sceneAt) / 16000, r)); l.drainLater { l.onWake = again } }; again = l.onWake; l.onRequest = { print("  request: \"\($0)\"") } } else { l.parakeet = try Parakeet() }
    if a[4] != "-" { l.voice = vp }
    if a[4] != "-" { l.profile = VoicePrint.profile(from: try FileManager.default.contentsOfDirectory(atPath: a[4]).filter { $0.hasPrefix("enroll") }.sorted().compactMap { vp.embed(VoicePrint.voiced(try readWAV(a[4] + "/" + $0))) }) }
    l.onJudged = { print(String(format: "  match %.2f", $0) + ($1.map { String(format: " share %.2f", $0) } ?? "")) }
    l.onIgnored = { print(String(format: "  ignored %.2f", $0)) }
    l.onText = { print("  TURN: " + $0) }
    let mic = try readWAV(a[2]), ref = a[3] == "-" ? [] : try readWAV(a[3])
    if !ref.isEmpty { l.removeEcho(true) }
    for i in stride(from: 0, to: mic.count - 1600, by: 1600) {
        let t = 50 + Double(i) / 16000; sceneAt = i + 1600
        if i + 1600 <= ref.count { l.playing(Array(ref[i..<(i + 1600)]), at: t) }
        l.feed(Array(mic[i..<(i + 1600)]), at: t)
        l.drain(); if !asleep { Thread.sleep(forTimeInterval: 0.02) }   // room for drafts
    }
    Thread.sleep(forTimeInterval: 0.5)
}
// `altitude-tests turns <whisper model> <folder>`: NN_voice.wav, spoken without a real pause, at normal level and with the second half softer, over
// room noise, fed at the speed of a microphone. Each should come out as one turn with all its words. Prints the ones that don't.
if CommandLine.arguments.dropFirst().first == "turns", CommandLine.arguments.count >= 4 {
    let w = try Whisper(model: URL(fileURLWithPath: CommandLine.arguments[2])), p = try Parakeet(), dir = URL(fileURLWithPath: CommandLine.arguments[3])
    let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).filter { $0.pathExtension == "wav" }.sorted { $0.path < $1.path }
    final class Out: @unchecked Sendable { let lock = NSLock(); var turns: [String] = []; var at: [Date] = [] }
    func words(_ t: String) -> Int { t.split(separator: " ").count }
    let results = files.flatMap { f in (ProcessInfo.processInfo.environment["FAN"] == "1" ? [(1, 0.04)] : [(1, 0.003), (0.25, 0.003), (0.12, 0.002)]).map { (f, Float($0.0), Float($0.1)) } }   // FAN: a loud fan starts during the sentence
    var split = 0, lost = 0, late: [Double] = []
    let lock = NSLock()
    let side = Int(ProcessInfo.processInfo.environment["AT_ONCE"] ?? "") ?? 6   // they share one speech model: 1 for true delays
    for batch in stride(from: 0, to: results.count, by: side) {   // in real time, side by side
        DispatchQueue.concurrentPerform(iterations: min(side, results.count - batch)) { k in
            let (f, soft, hiss) = results[batch + k]
            guard var x = try? readWAV(f.path) else { return }
            while let l = x.last, abs(l) < 0.005 { x.removeLast() }
            let n = x.count; x = x.enumerated().map { $0.element * 0.3 * ($0.offset > n * 45 / 100 ? soft : 1) }
            var g = SystemRandomNumberGenerator()
            let full = ([Float](repeating: 0, count: 16000) + x + [Float](repeating: 0, count: 48000)).enumerated().map { $0.element + Float.random(in: -1...1, using: &g) * (hiss > 0.01 && $0.offset < 24000 ? 0.003 : hiss) }
            let want = words(p.transcribe(full)), l = Listener(whisper: w), out = Out()
            l.parakeet = p
            l.onText = { t in out.lock.withLock { out.turns.append(t); out.at.append(Date()) } }
            let start = Date()
            for i in stride(from: 0, to: full.count, by: 533) {
                l.feed(Array(full[i..<min(full.count, i + 533)]))
                let due = Double(i) / 16000 - Date().timeIntervalSince(start); if due > 0 { Thread.sleep(forTimeInterval: due) }
            }
            Thread.sleep(forTimeInterval: 0.5)
            let (turns, at) = out.lock.withLock { (out.turns, out.at) }, got = turns.reduce(0) { $0 + words($1) }
            lock.withLock {
                if turns.count != 1 { split += 1 }
                if got < want - 1 { lost += 1 }
                if turns.count == 1, got >= want - 1 { late.append(at[0].timeIntervalSince(start) - Double(16000 + n) / 16000) }
                if turns.count != 1 || got < want - 1 { print("\(f.lastPathComponent) second half at \(soft): \(turns)") }
            }
        }
    }
    late.sort()
    print(String(format: "%d sentences: %d cut into pieces or missing, %d lost words; sent %.2f s after the last word (median)", results.count, split, lost, late.isEmpty ? 0 : late[late.count / 2]))
    exit(0)
}

// `altitude-tests voice-set [folder]`: what Parakeet makes of the recordings from Settings > Voice, by setting: words wrong, and how well the
// voice check knows the voice. Prints what was misheard.
if CommandLine.arguments.dropFirst().first == "voice-set" {
    let set = CommandLine.arguments.count >= 3 ? VoiceSet(folder: URL(fileURLWithPath: CommandLine.arguments[2])) : VoiceSet()
    guard set.recorded > 0 else { print("nothing recorded yet: Settings > Voice > Record sentences"); exit(1) }
    let p = try Parakeet(), vp = try? VoicePrint(), mine = VoicePrint.loadProfile()
    for s in VoiceSet.Setting.allCases {
        var wrong = 0, of = 0, clean = 0, n = 0, sims: [Float] = [], room: Float?
        for i in VoiceSet.items where i.setting == s && set.has(i) {
            let x = try readWAV(set.url(i).path)
            guard let want = i.sentence else { room = sqrt(x.reduce(0) { $0 + $1 * $1 } / Float(max(1, x.count))); continue }
            let heard = p.transcribe(x), e = VoiceSet.errors(heard, for: want)
            wrong += e.wrong; of += e.of; n += 1; if e.wrong == 0 { clean += 1 } else { print("  \(i.id)  said: \(want)  heard: \(heard)") }
            if let vp, let mine, let v = vp.embed(VoicePrint.voiced(x)) { sims.append(VoicePrint.similarity(v, mine)) }
        }
        guard n > 0 else { continue }
        sims.sort()
        print("\(s.title): \(clean) of \(n) sentences right, \(wrong) of \(of) words wrong" + (sims.isEmpty ? "" : String(format: ", voice match %.2f (lowest %.2f)", sims[sims.count / 2], sims[0]))
              + (room.map { String(format: ", room noise %.0f dB", 20 * log10(max($0, 1e-6))) } ?? ""))
    }
    exit(0)
}

// `altitude-tests voice-set-live <whisper model> <quiet|music|talking>`: the same recordings as the microphone would give them, with the room's
// own noise before and after, through turn-taking and the voice check: what would be sent, and what is dropped.
if CommandLine.arguments.dropFirst().first == "voice-set-live", CommandLine.arguments.count >= 4, let s = VoiceSet.Setting(rawValue: CommandLine.arguments[3]) {
    let set = VoiceSet(), w = try Whisper(model: URL(fileURLWithPath: CommandLine.arguments[2])), p = try Parakeet(), vp = try VoicePrint(), mine = VoicePrint.loadProfile()
    VoicePrint.threshold = Float(Settings.load().voiceMatch)
    final class Out: @unchecked Sendable { let lock = NSLock(); var sent: [String] = [], dropped: [Float] = [] }
    let room = try readWAV(set.url(VoiceSet.items.first { $0.setting == s }!).path)
    var right = 0, wrong = 0, of = 0, drops = 0, extra = 0
    let lock = NSLock(), items = VoiceSet.items.filter { $0.setting == s && $0.sentence != nil && set.has($0) }
    for batch in stride(from: 0, to: items.count, by: 5) {
        DispatchQueue.concurrentPerform(iterations: min(5, items.count - batch)) { k in
            let i = items[batch + k], out = Out()
            guard let x = try? readWAV(set.url(i).path), let want = i.sentence else { return }
            let full = Array(room.prefix(16000)) + x + Array(room.suffix(48000)), l = Listener(whisper: w)
            l.parakeet = p; l.voice = vp; l.profile = mine
            l.onText = { t in out.lock.withLock { out.sent.append(t) } }; l.onIgnored = { v in out.lock.withLock { out.dropped.append(v) } }
            let start = Date()
            for j in stride(from: 0, to: full.count, by: 533) {
                l.feed(Array(full[j..<min(full.count, j + 533)]))
                let due = Double(j) / 16000 - Date().timeIntervalSince(start); if due > 0 { Thread.sleep(forTimeInterval: due) }
            }
            l.finish(); Thread.sleep(forTimeInterval: 0.8)
            let (sent, dropped) = out.lock.withLock { (out.sent, out.dropped) }, e = VoiceSet.errors(sent.joined(separator: " "), for: want)
            lock.withLock {
                wrong += e.wrong; of += e.of; if e.wrong == 0, sent.count == 1 { right += 1 }; if sent.isEmpty { drops += 1 }; if sent.count > 1 { extra += 1 }
                if e.wrong > 0 || sent.count != 1 { print("  \(i.id)  said: \(want)  sent: \(sent)" + (dropped.isEmpty ? "" : "  dropped: " + dropped.map { String(format: "%.2f", $0) }.joined(separator: " "))) }
            }
        }
    }
    print("\(s.title), as Daedalus hears it: \(right) of \(items.count) right, \(wrong) of \(of) words wrong, \(drops) ignored completely, \(extra) in several pieces")
    exit(0)
}

// `altitude-tests voice-set-apple`: the recordings before and after macOS's own voice isolation (the AUSoundIsolation unit, run on the files).
if CommandLine.arguments.dropFirst().first == "voice-set-apple" {
    func isolate(_ url: URL, kind: Float) throws -> [Float] {
        let file = try AVAudioFile(forReading: url), engine = AVAudioEngine(), player = AVAudioPlayerNode()
        let unit = AVAudioUnitEffect(audioComponentDescription: AudioComponentDescription(componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_AUSoundIsolation,
                                                                                          componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0))
        try engine.enableManualRenderingMode(.offline, format: file.processingFormat, maximumFrameCount: 4096)
        engine.attach(player); engine.attach(unit)
        engine.connect(player, to: unit, format: file.processingFormat); engine.connect(unit, to: engine.mainMixerNode, format: file.processingFormat)
        AudioUnitSetParameter(unit.audioUnit, AudioUnitParameterID(kAUSoundIsolationParam_WetDryMixPercent), kAudioUnitScope_Global, 0, 100, 0)
        AudioUnitSetParameter(unit.audioUnit, AudioUnitParameterID(kAUSoundIsolationParam_SoundToIsolate), kAudioUnitScope_Global, 0, kind, 0)
        try engine.start(); player.scheduleFile(file, at: nil); player.play()
        let b = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 4096)!
        var out: [Float] = []
        let total = Int(file.length) + Int(file.processingFormat.sampleRate / 2)
        while out.count < total {
            guard try engine.renderOffline(4096, to: b) == .success, b.frameLength > 0 else { break }
            out += UnsafeBufferPointer(start: b.floatChannelData![0], count: Int(b.frameLength))
        }
        engine.stop()
        return Bench.resample(out, from: Int(file.processingFormat.sampleRate))
    }
    func db(_ x: [Float]) -> Float { 20 * log10(max(1e-6, sqrt(x.reduce(0) { $0 + $1 * $1 } / Float(max(1, x.count))))) }
    let set = VoiceSet(), p = try Parakeet(), vp = try? VoicePrint(), mine = VoicePrint.loadProfile()
    for s in VoiceSet.Setting.allCases { for (name, kind) in [("as recorded", Float(-1)), ("Apple voice isolation", 1), ("Apple, high quality", 0)] {
        var wrong = 0, of = 0, right = 0, n = 0, sims: [Float] = [], room: Float = 0, shown = ""
        for i in VoiceSet.items where i.setting == s && set.has(i) {
            let x = kind < 0 ? try readWAV(set.url(i).path) : try isolate(set.url(i), kind: kind)
            guard let want = i.sentence else { room = db(x); continue }
            let heard = p.transcribe(x), e = VoiceSet.errors(heard, for: want)
            wrong += e.wrong; of += e.of; n += 1; if e.wrong == 0 { right += 1 } else if s == .talking, kind == 1 { shown += "\n      \(want)  ->  \(heard)" }
            if let vp, let mine, let v = vp.embed(VoicePrint.voiced(x)) { sims.append(VoicePrint.similarity(v, mine)) }
        }
        sims.sort()
        print(String(format: "%@, %@: %d of %d right, %d of %d words wrong, voice match %.2f, other sound alone %.0f dB", s.title, name, right, n, wrong, of, sims.isEmpty ? 0 : sims[sims.count / 2], room) + shown)
    } }
    exit(0)
}

// `altitude-tests voice-set-mix`: the quiet recordings with the recorded talking added at lower and lower levels: how much of the other voice has to go.
if CommandLine.arguments.dropFirst().first == "voice-set-mix" {
    let set = VoiceSet(), p = try Parakeet(), other = try readWAV(set.url(VoiceSet.items.first { $0.setting == .talking }!).path)
    func level(_ x: [Float]) -> Float { let v = VoicePrint.voiced(x); return sqrt(v.reduce(0) { $0 + $1 * $1 } / Float(max(1, v.count))) }
    let items = VoiceSet.items.filter { $0.setting == .quiet && $0.sentence != nil && set.has($0) }, clips = try items.map { try readWAV(set.url($0).path) }
    let levels = clips.map(level).sorted(), talk = VoiceSet.items.filter { $0.setting == .talking && $0.sentence != nil }
    print(String(format: "your voice %.0f dB (quiet set), the other voice %.0f dB", 20 * log10(levels[levels.count / 2]), 20 * log10(level(other))), "|", talk.count, "clips recorded over it")
    for cut in [0.0, 6, 10, 15, 20, 30] {
        let g = Float(pow(10, -cut / 20)); var wrong = 0, of = 0, right = 0
        for (i, x) in zip(items, clips) {
            let shift = i.number * 7000
            var mixed = x; for j in mixed.indices { mixed[j] += g * other[(j + shift) % other.count] }
            let e = VoiceSet.errors(p.transcribe(mixed), for: i.sentence!)
            wrong += e.wrong; of += e.of; if e.wrong == 0 { right += 1 }
        }
        print(String(format: "other voice %2.0f dB quieter: %d of %d right, %d of %d words wrong", cut, right, items.count, wrong, of))
    }
    exit(0)
}

// `altitude-tests wake <whisper model> <wav>...`: "Daedalus, do something" said while asleep, with Parakeet loading only once it wakes, as in
// the app. "steady" wakes at the name, "burst" only after the whole sentence. Prints which words came out, and when.
if CommandLine.arguments.dropFirst().first == "wake", CommandLine.arguments.count >= 4 {
    let w = try Whisper(model: URL(fileURLWithPath: CommandLine.arguments[2]))
    for f in CommandLine.arguments.dropFirst(3) { for burst in [false, true] {
        let l = Listener(whisper: w), t0 = Date(), done = DispatchSemaphore(value: 0), name = (f as NSString).lastPathComponent + (burst ? " burst " : " steady")
        l.silence = 0.5; l.parakeetComing = true
        l.onWake = { r in
            print(String(format: "%@ woke at %.2fs%@", name, Date().timeIntervalSince(t0), r.isEmpty ? "" : " with small-model words: \(r)"))
            DispatchQueue.main.async { l.onWake = nil; let load = ParakeetLoad(); l.parakeetLoad = load; DispatchQueue.global().async { load.finish(try? Parakeet()) } }
        }
        l.onRequest = { r in print(String(format: "%@ request at %.2fs: %@", name, Date().timeIntervalSince(t0), r)); done.signal() }
        l.onText = { r in print("\(name) later words: \(r)"); done.signal() }
        let x = [Float](repeating: 0, count: 8000) + (try readWAV(f)) + [Float](repeating: 0, count: 24000), step = burst ? x.count - 24000 : 1600
        DispatchQueue.global().async {
            for i in stride(from: 0, to: x.count, by: step) {
                for c in stride(from: i, to: min(x.count, i + step), by: i == 0 && burst ? step : 1600) {
                    l.feed(Array(x[c..<min(x.count, c + (i == 0 && burst ? step : 1600))])); if !burst { Thread.sleep(forTimeInterval: 0.1) }
                }
            }
        }
        let end = Date() + 12
        while done.wait(timeout: .now()) == .timedOut, Date() < end { RunLoop.main.run(until: Date() + 0.02) }
        if Date() >= end { print("\(name) nothing came") }
    } }
    exit(0)   // `w` is freed by Whisper's own exit handler
}

// `altitude-tests name <wav>...`: how Whisper writes each clip, plain and expecting the wake word.
if CommandLine.arguments.dropFirst().first == "name" {
    let w = try Whisper(model: URL(fileURLWithPath: ProcessInfo.processInfo.environment["ALTITUDE_WHISPER"]!))
    for f in CommandLine.arguments.dropFirst(2) {
        let a = [Float](repeating: 0, count: 8000) + (try readWAV(f)) + [Float](repeating: 0, count: 8000), t = Date()
        let x = w.transcribe(a, prompt: ""), d = Date().timeIntervalSince(t)
        print("\((f as NSString).lastPathComponent) | \(x) | \(w.transcribe(a, prompt: "Daedalus, wake up.")) | \(String(format: "%.2fs", d))")
    }
    exit(0)
}
if CommandLine.arguments.dropFirst().first == "scene", CommandLine.arguments.count >= 5 { try sceneTest(); exit(0) }
if CommandLine.arguments.dropFirst().first == "echo", CommandLine.arguments.count >= 4 { try echoTest(); exit(0) }

var failures = 0, passed = 0
func check(_ cond: @autoclosure () -> Bool, _ name: String, file: String = #file, line: Int = #line) {
    if cond() { passed += 1 } else { failures += 1; print("FAIL \(name) (\(file.split(separator: "/").last!):\(line))") }
}

// Streaming parser: actions come out as soon as each object closes, across arbitrary chunk boundaries.
do {
    let reply = #"{"status":"Opening Safari","actions":[{"open":"Safari"},{"click":[10,20]},{"type":"a {tricky} \"str]ing\""}],"note":"x","done":false}"#
    var p = StreamingActionParser()
    var got: [[String: Any]] = []
    var sawStatusEarly = false
    for (i, ch) in reply.enumerated() {
        got += p.feed(String(ch))
        if i == 40 { sawStatusEarly = p.status == "Opening Safari" }
    }
    check(got.count == 3, "parser finds 3 actions")
    check(got.first?["open"] as? String == "Safari", "first action is open")
    check((got[1]["click"] as? [Int]) == [10, 20], "click coords")
    check(got.last?["type"] as? String == "a {tricky} \"str]ing\"", "braces/brackets/escapes inside strings")
    check(sawStatusEarly, "status is available before the reply finishes")
    let parsed = StreamingActionParser.parseReply("Sure!\n```json\n" + reply + "\n```")
    check(parsed?["done"] as? Bool == false, "lenient parse with fences and prose")
    var none = StreamingActionParser()
    check(none.feed(#"{"say":"hi","done":true}"#).isEmpty, "no actions key -> no actions")
    check(none.say == "hi", "say is available as soon as its string closes")
    var half = StreamingActionParser(); _ = half.feed(#"{"say":"Yes, I can he"#)
    check(half.say == nil, "a half-written say is not shown")
}

// Context window: old turns fold into a bounded summary; the newest screenshot is the only image.
do {
    var c = ContextWindow(keepTurns: 2, budgetTokens: 100_000)
    for i in 1...6 { c.append(user: "step \(i)", reply: #"{"done":false}"#, note: "did \(i)") }
    check(c.turns.count == 2, "keeps last 2 turns")
    check(c.summary.contains("did 1") && c.summary.contains("did 4") && !c.summary.contains("did 5"), "summary holds folded notes")
    let m = c.messages(system: "sys", current: "now", jpeg: Data([1, 2, 3]))
    check(m.filter { $0.jpeg != nil }.count == 1 && m.last?.jpeg != nil, "only newest message carries an image")
    var tight = ContextWindow(keepTurns: 50, budgetTokens: 60)
    for i in 1...20 { tight.append(user: String(repeating: "word ", count: 30) + "\(i)", reply: "{}", note: "n\(i)") }
    check(tight.turns.count <= 2, "token budget forces compaction (\(tight.turns.count) turns)")
    var long = ContextWindow(keepTurns: 1, budgetTokens: 100_000)
    for i in 1...500 { long.append(user: "u", reply: "{}", note: "note number \(i) with some words") }
    check(long.summary.count <= 900, "summary stays bounded")

    // A step as the agent writes it. Once it's over, only what was asked, what went wrong and what was in front stay.
    let buttons = (1...114).map { "\($0) button \"Name \($0)\" (100,\($0))" }.joined(separator: "; ")
    func step(_ i: Int) -> String {
        "Continue. The task: book the lodge\nYour plan: read; fill\nDone so far in this task (do not repeat these): did \(i)\nFacts you found earlier in this task (use these, don't look them up again): 330 m"
            + "\nThese actions failed: click \(i)\n(Safari in front; screenshot 1512x982)\nUI elements here (click one exactly with {\"press\":n}; (x,y) are pixels): \(buttons)"
            + "\nScreens: 1 Built-in (this screenshot): Safari. Switch with {\"screen\":number}.\nAlso running, not visible now (hidden, minimized or on another desktop): Mail."
    }
    let kept = ContextWindow.remembered(step(7))
    check(kept == "Continue. The task: book the lodge\nThese actions failed: click 7\n(Safari in front; screenshot 1512x982)", "old button lists and repeated notes aren't kept (\(kept))")
    check(ContextWindow.remembered("User: type Screens: 1 and 2") == "User: type Screens: 1 and 2", "the user's own words stay whole")
    let ran = CLIModel.ACPSessionState(system: "SYS", model: "m", lastUserText: step(1), turns: 1)
    var w = ContextWindow(keepTurns: 10, budgetTokens: 12_000)
    w.append(user: step(1), reply: "{}", note: "did 1")
    check(CLIModel.acpPlan(w.messages(system: "SYS", current: step(2), jpeg: nil), activeSession: ran, model: "m").reuseSession, "Antigravity still knows its own last step")
    // The start of each request that's the same as the one before is what the service can reuse.
    var before = "", rewritten = 0, last = 0
    for i in 1...60 {
        let sent = w.messages(system: String(repeating: "s", count: 100), current: step(i), jpeg: nil).map(\.text)
        let history = sent.dropLast().joined(separator: "|")
        if !before.isEmpty, !history.hasPrefix(before) { rewritten += 1 }
        before = history; last = history.count
        w.append(user: step(i), reply: #"{"note":"did it","done":false}"#, note: "did \(i)")
        check(w.turns.count >= 5 && w.turns.count <= 10 || i < 6, "5 to 10 steps are kept (\(w.turns.count))")
    }
    check(rewritten <= 10 && last < 4000, "the history is rewritten once in six steps, not every step (\(rewritten) of 59), and stays small (\(last) characters)")
}

// Key combos.
do {
    let cmdS = InputDriver.parseCombo("cmd+s")
    check(cmdS?.0 == 1 && cmdS?.1.contains(.maskCommand) == true, "cmd+s")
    check(InputDriver.parseCombo("return")?.0 == 36, "return")
    check(InputDriver.parseCombo("cmd+shift+t")?.1.contains(.maskShift) == true, "cmd+shift+t")
    check(InputDriver.parseCombo("cmd+-")?.0 == 27, "cmd+minus")
    check(InputDriver.parseCombo("nonsense") == nil, "unknown key -> nil")
}

// Frame coordinate mapping (model pixels -> screen points).
do {
    let f = Frame(jpeg: Data(), pixelSize: CGSize(width: 1024, height: 576), screenSize: CGSize(width: 1920, height: 1080), hash: 0, capturedAt: Date())
    let p = f.toScreen(512, 288)
    check(abs(p.x - 960) < 0.01 && abs(p.y - 540) < 0.01, "center maps to center")
    let side = Frame(jpeg: Data(), pixelSize: CGSize(width: 1024, height: 576), screenSize: CGSize(width: 1920, height: 1080), hash: 0, capturedAt: Date(), origin: CGPoint(x: 1920, y: -200))
    check(side.toScreen(0, 0) == CGPoint(x: 1920, y: -200), "second display: model pixels map into that display")
}

// Provider stream parsing for all three API shapes.
do {
    var u = Usage()
    let oa: [String: Any] = ["choices": [["delta": ["content": "Hi"]]]]
    let an: [String: Any] = ["type": "content_block_delta", "delta": ["type": "text_delta", "text": "Yo"]]
    let ge: [String: Any] = ["candidates": [["content": ["parts": [["text": "Hey"]]]]], "usageMetadata": ["promptTokenCount": 7]]
    check(ChatClient.parseDelta(oa, kind: .openai, usage: &u) == "Hi", "openai delta")
    check(ChatClient.parseDelta(an, kind: .anthropic, usage: &u) == "Yo", "anthropic delta")
    check(ChatClient.parseDelta(ge, kind: .gemini, usage: &u) == "Hey" && u.input == 7, "gemini delta + usage")
    var um = Usage()
    _ = ChatClient.parseDelta(["message": ["model": "claude-opus-5-5"]], kind: .anthropic, usage: &um)
    check(um.model == "claude-opus-5-5", "the exact model that answered is kept for the log")
    check(ProviderConfig(id: "antigravity", name: "A", kind: .antigravity, baseURL: "", model: "gemini-helium-low").logName == "antigravity gemini-helium-low"
        && ProviderConfig(id: "claude-code", name: "C", kind: .claudeCode, baseURL: "", model: "opus").logName == "claude-code opus (effort low)", "log name shows model and thinking level")
}

// Request building: Anthropic marks the system prefix cacheable; images only where enabled.
do {
    let msgs = [ChatMessage(.system, "S"), ChatMessage(.user, "U", jpeg: Data([0xFF, 0xD8]))]
    let an = try ChatClient(ProviderConfig(id: "a", name: "a", kind: .anthropic, baseURL: "https://x/v1", model: "m")).body(msgs)
    check(an.contains("cache_control") && an.contains("image/jpeg"), "anthropic cache_control + image")
    let blind = try ChatClient(ProviderConfig(id: "o", name: "o", kind: .openai, baseURL: "http://x/v1", model: "m", vision: false)).body(msgs)
    check(!blind.contains("image_url"), "vision=false sends no image")
    let ge = try ChatClient(ProviderConfig(id: "g", name: "g", kind: .gemini, baseURL: "https://x/v1beta", model: "m")).body(msgs)
    check(ge.contains("systemInstruction") && ge.contains("inline_data"), "gemini body")
    // Thinking level and host: each service has its own words for them, and nothing is sent unless chosen.
    func sent(_ base: String, _ thinking: String?, _ host: String? = nil) throws -> [String: Any] {
        let c = ProviderConfig(id: "test-no-key", name: "o", kind: .openai, baseURL: base, model: "m", thinking: thinking, host: host)
        return try JSONSerialization.jsonObject(with: Data(ChatClient(c).body(msgs).utf8)) as? [String: Any] ?? [:]
    }
    let or = "https://openrouter.ai/api/v1", ds = "https://api.deepseek.com/v1"
    let a = try sent(or, "none", "fireworks/ultrafast"), route = a["provider"] as? [String: Any]
    check((a["reasoning"] as? [String: String]) == ["effort": "none"] && route?["order"] as? [String] == ["fireworks/ultrafast"]
        && route?["allow_fallbacks"] as? Bool == false && a["max_tokens"] as? Int == 700, "openrouter: thinking off, one host")
    let b = try sent(or, "minimal", ""), d = try sent(ds, "none", "x"), e = try sent(ds, "minimal"), f = try sent("http://x/v1", "low", "x"), g = try sent(or, nil)
    check((b["reasoning"] as? [String: String]) == ["effort": "minimal"] && b["provider"] == nil && b["max_tokens"] as? Int == 2748, "openrouter: minimal leaves room to think, any host")
    check((d["thinking"] as? [String: String]) == ["type": "disabled"] && d["reasoning_effort"] == nil && d["provider"] == nil, "deepseek: thinking off")
    check((e["thinking"] as? [String: String]) == ["type": "enabled"] && e["reasoning_effort"] as? String == "low", "deepseek: its lowest level")
    check(f["reasoning_effort"] as? String == "low" && f["provider"] == nil && g["reasoning"] == nil && g["provider"] == nil, "others: reasoning_effort; nothing sent when not chosen")
    let dsk = ProviderConfig(id: "test-no-key", name: "o", kind: .openai, baseURL: or, model: "deepseek/x")
    let plain = try ChatClient(dsk).body(msgs), held = try ChatClient(dsk).body([ChatMessage(.system, "Reply with JSON"), ChatMessage(.user, "U")])
    check(held.contains("json_object") && !plain.contains("json_object") && g["response_format"] == nil, "deepseek is held to JSON, only when JSON is asked for")
    let old = try JSONDecoder().decode(ProviderConfig.self, from: Data(#"{"id":"o","name":"o","kind":"openai","baseURL":"http://x","model":"m","vision":true}"#.utf8))
    check(old.thinking == nil && old.host == nil, "providers saved before thinking and host still load")
    let gem = ProviderConfig(id: "o", name: "o", kind: .openai, baseURL: or, model: "google/gemini-helium", thinking: "minimal", host: "google-ai-studio")
    check(gem.usesNormalizedCoords && gem.logName == "o google/gemini-helium (thinking minimal) on google-ai-studio", "gemini on openrouter: 0-1000 coordinates, log name")
    var mine = Settings(); mine.activeProvider = "antigravity"
    let trial = mine.trying(#"{"provider":"openrouter","model":"x/y","thinking":"none","host":"h"}"#)
    check(trial?.model == "x/y" && trial?.thinking == "none" && trial?.host == "h" && trial?.isOpenRouter == true && mine.active.id == "antigravity"
        && mine.trying(#"{"provider":"nope"}"#) == nil, "a trial model leaves the user's settings alone")
    var paid = Usage()
    _ = ChatClient.parseDelta(["choices": [], "usage": ["prompt_tokens": 9, "completion_tokens": 5, "cost": 0.0012, "completion_tokens_details": ["reasoning_tokens": 3]] as [String: Any]], kind: .openai, usage: &paid)
    check(paid.cost == 0.0012 && paid.thinking == 3 && paid.output == 5, "openrouter: cost and thinking tokens")
} catch { check(false, "request building threw \(error)") }

// Settings round trip with missing keys.
do {
    let s = try JSONDecoder().decode(Settings.self, from: Data(#"{"activeProvider":"openai","ttsSpeed":1.3}"#.utf8))
    check(s.activeProvider == "openai" && s.ttsSpeed == 1.3 && s.maxSteps == 200 && s.speakReplies && s.sttModel == "", "partial config decodes with defaults")
    let old = try JSONDecoder().decode(Settings.self, from: Data(#"{"memory":["use Mail"],"ttsEnabled":false,"maxSteps":40,"sttModel":"ggml-base.en-q5_1.bin"}"#.utf8))
    check(old.memory == ["use Mail"] && old.speakReplies && old.maxSteps == 200 && old.sttModel == "", "1.0 config migrates (memory kept, replies on, recommended model)")
} catch { check(false, "settings decode threw \(error)") }

// Speech model recommendation by chip and memory; "" (Recommended) resolves to a model that is on disk.
check(WhisperModel.recommended(chip: "Apple M4", ramGB: 24).id.contains("turbo"), "16 GB+ M4 gets Turbo")
check(WhisperModel.recommended(chip: "Apple M2", ramGB: 8).id.contains("small"), "8 GB MacBook Air gets small")
check(WhisperModel.recommended(chip: "Apple M1", ramGB: 16).id.contains("small"), "plain M1 gets small")
check(WhisperModel.recommended(chip: "Intel(R) Core(TM) i5", ramGB: 8).id.contains("base"), "8 GB Intel gets base")
check(WhisperModel.resolve("ggml-large-v3-q5_0.bin").installed, "a missing choice falls back to an installed model")
check(Kokoro.voice(999) == Kokoro.englishVoices().first?.id ?? 0, "unknown voice falls back to the first English voice")

// Word accuracy metric used by the STT benchmark.
check(Bench.wordAccuracy("open safari now", "Open Safari, now.") == 1, "word accuracy exact")
check(Bench.wordAccuracy("open safari now", "open safari") < 1, "word accuracy drop")

// End of turn: generous, and longer when the words so far trail off. Nothing acts on a pause mid-sentence.
check(Listener.endOfTurn(after: "Open Safari.", base: 1.6) == 1.6, "a finished sentence ends after the base pause")
check(Listener.endOfTurn(after: "Open Safari and", base: 0.8) >= 1.4, "a trailing 'and' waits longer")
check(Listener.unfinished("Open Safari, um") && Listener.unfinished("search for,") && Listener.unfinished("open the..."), "fillers, commas and ellipses are unfinished")
check(!Listener.unfinished("Search for pancake recipes.") && !Listener.unfinished(""), "a complete request is finished")
check(Listener.defaultSilence >= 0.6 && Listener.defaultSilence <= 1.0, "default end-of-turn pause is short (0.6-1.0 s) but not hair-trigger")

check(Whisper.collapseRepeats("Open calculator. No weight. No weight. No weight.") == "Open calculator. No weight.", "looping drafts collapse")
check(Whisper.collapseRepeats("Open Safari and... Um...") == "Open Safari and... Um...", "drafts without repeats are unchanged")

// Whisper hallucination filter.
check(Whisper.clean(" [BLANK_AUDIO] ") == "", "blank audio filtered")
check(Whisper.clean(" Click the blue button. ") == "Click the blue button.", "text kept")

// CLI providers: conversation flattening and both CLIs' JSON event formats.
do {
    let f = CLIModel.flatten([ChatMessage(.system, "SYS"), ChatMessage(.user, "open safari"), ChatMessage(.assistant, "{\"done\":false}"),
                              ChatMessage(.user, "Continue.", jpeg: Data([1, 2]))])
    check(f.system == "SYS" && f.prompt.contains("User: open safari") && f.prompt.hasSuffix("Now:\nContinue.") && f.jpeg == Data([1, 2]), "flatten keeps history and newest image")
    var u = Usage(), text = "", failure: String?
    let delta = CLIModel.claudeEvent(["type": "stream_event", "event": ["type": "content_block_delta", "delta": ["type": "text_delta", "text": "{\"st"]]], &u, &text, &failure)
    _ = CLIModel.claudeEvent(["type": "result", "is_error": false, "result": "{\"st", "usage": ["input_tokens": 2, "cache_read_input_tokens": 1000, "output_tokens": 40]], &u, &text, &failure)
    check(delta == "{\"st" && text == "{\"st" && u.input == 1002 && u.cached == 1000 && u.output == 40 && failure == nil, "claude stream-json deltas + usage")
    var u3 = Usage(), t3 = "", f3: String?
    _ = CLIModel.claudeEvent(["type": "stream_event", "event": ["type": "message_start", "message": ["usage": ["input_tokens": 2, "cache_creation_input_tokens": 500, "cache_read_input_tokens": 1000]]]], &u3, &t3, &f3)
    check(u3.input == 1502, "claude message_start counts cached input")
    check(CLIModel.isMessageStop(["type": "stream_event", "event": ["type": "message_stop"]]) && !CLIModel.isMessageStop(["type": "result"]), "claude reply ends at message_stop")
    check(CLIModel.claudeArgs(system: "S", model: "haiku").suffix(2) == ["--effort", "low"], "claude runs at low effort")
    _ = CLIModel.claudeEvent(["type": "result", "is_error": true, "result": "Not logged in"], &u, &text, &failure)
    check(failure == "Not logged in", "claude error surfaces")
    var u2 = Usage(), t2 = "", f2: String?
    let c = CLIModel.codexEvent(["type": "item.completed", "item": ["type": "agent_message", "text": "{\"done\":true}"]], &u2, &t2, &f2)
    _ = CLIModel.codexEvent(["type": "turn.completed", "usage": ["input_tokens": 900, "cached_input_tokens": 800, "output_tokens": 12]], &u2, &t2, &f2)
    check(c == "{\"done\":true}" && u2.input == 900 && u2.cached == 800 && f2 == nil, "codex exec --json message + usage")
    _ = CLIModel.codexEvent(["type": "turn.failed", "error": ["message": "auth required"]], &u2, &t2, &f2)
    check(f2 == "auth required", "codex failure surfaces")

    var u4 = Usage(), t4 = "", f4: String?
    let a1 = CLIModel.acpEvent(["method": "session/update", "params": ["update": ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "{\"done\":true}"]]]], promptID: 4, &u4, &t4, &f4)
    let a2 = CLIModel.acpEvent(["id": 4, "result": ["stopReason": "end_turn", "usage": ["inputTokens": 1200, "outputTokens": 45, "cachedReadTokens": 900]]], promptID: 4, &u4, &t4, &f4)
    check(a1.delta == "{\"done\":true}" && !a1.done && a2.done && u4.input == 1200 && u4.output == 45 && u4.cached == 900 && f4 == nil, "antigravity acp chunk + usage")
    let aPerm = CLIModel.acpEvent(["id": 9, "method": "session/request_permission", "params": [:]], promptID: 4, &u4, &t4, &f4)
    check((aPerm.permissionID as? Int) == 9 && !aPerm.done, "antigravity acp permission request detected")
    let aErr = CLIModel.acpEvent(["id": 4, "error": ["message": "login required"]], promptID: 4, &u4, &t4, &f4)
    check(aErr.done && f4 == "login required", "antigravity acp error surfaces")
    check(ProviderKind.antigravity.isCLI && !ProviderKind.gemini.isCLI && ProviderConfig.presets.contains { $0.id == "antigravity" && $0.kind == .antigravity }, "antigravity preset present")
    let fNorm = Frame(jpeg: Data(), pixelSize: CGSize(width: 1512, height: 850), screenSize: CGSize(width: 1920, height: 1080), hash: 0, capturedAt: Date(), origin: CGPoint(x: 1800, y: 0))
    let pNorm = fNorm.toScreenNormalized(300, 553)
    check(abs(pNorm.x - (1800 + 576)) < 0.5 && abs(pNorm.y - 597.24) < 0.5, "normalized 0-1000 coords map cleanly to screen points")
    check(ProviderConfig(id: "a", name: "A", kind: .antigravity, baseURL: "", model: "gemini-4-neon-low").usesNormalizedCoords
          && ProviderConfig(id: "g", name: "G", kind: .gemini, baseURL: "", model: "gemini-3-flash").usesNormalizedCoords
          && !ProviderConfig(id: "ac", name: "AC", kind: .antigravity, baseURL: "", model: "claude-opus-5-5-low").usesNormalizedCoords
          && !ProviderConfig(id: "c", name: "C", kind: .claudeCode, baseURL: "", model: "opus").usesNormalizedCoords,
          "only Gemini models use 0-1000 normalized coordinates")

    // Antigravity ACP args isolate customizations and session reuse avoids re-sending flattened history.
    let acpA = CLIModel.acpArgs(geminiDir: "/tmp/agy-isolated")
    check(acpA == ["acp", "--include-default-customizations=false", "--gemini-dir", "/tmp/agy-isolated", "--disable-telemetry"], "acpArgs strips customizations and isolates gemini-dir")
    let img1 = Data([1, 2]), img2 = Data([3, 4])
    let pFresh = CLIModel.acpPlan([ChatMessage(.system, "SYS"), ChatMessage(.user, "step 1", jpeg: img1)], activeSession: nil, model: "gemini-4-hydrogen-low")
    check(!pFresh.reuseSession && pFresh.prompt == "step 1" && pFresh.jpeg == img1, "acpPlan starts fresh when no active session")
    let s1 = CLIModel.ACPSessionState(system: "SYS", model: "gemini-4-hydrogen-low", lastUserText: "step 1", turns: 1)
    let pReuse = CLIModel.acpPlan([
        ChatMessage(.system, "SYS"),
        ChatMessage(.user, "step 1 [old screenshot omitted]"),
        ChatMessage(.assistant, "{\"done\":false}"),
        ChatMessage(.user, "Continue.", jpeg: img2),
    ], activeSession: s1, model: "gemini-4-hydrogen-low")
    check(pReuse.reuseSession && pReuse.prompt == "Continue." && !pReuse.prompt.contains("Earlier in this task") && pReuse.jpeg == img2, "acpPlan reuses session on continuation without duplicating history")
    let longUser = String(repeating: "a", count: 1900)
    let sLong = CLIModel.ACPSessionState(system: "SYS", model: "gemini-4-hydrogen-low", lastUserText: longUser, turns: 1)
    let pTrunc = CLIModel.acpPlan([
        ChatMessage(.system, "SYS"),
        ChatMessage(.user, String(longUser.prefix(1800)) + " [old screenshot omitted]"),
        ChatMessage(.assistant, "{}"),
        ChatMessage(.user, "Continue.", jpeg: img2),
    ], activeSession: sLong, model: "gemini-4-hydrogen-low")
    check(pTrunc.reuseSession, "acpPlan matches ContextWindow's 1800-char truncated prior turn")
    let pNewReq = CLIModel.acpPlan([
        ChatMessage(.system, "SYS"),
        ChatMessage(.user, "step 1 [old screenshot omitted]"),
        ChatMessage(.assistant, "{}"),
        ChatMessage(.user, "NEW REQUEST. User: open Notes", jpeg: img2),
    ], activeSession: s1, model: "gemini-4-hydrogen-low")
    check(!pNewReq.reuseSession && pNewReq.prompt.contains("Earlier in this task"), "acpPlan resets session on NEW REQUEST")
    let sCap = CLIModel.ACPSessionState(system: "SYS", model: "gemini-4-hydrogen-low", lastUserText: "step 3", turns: 3)
    let pCap = CLIModel.acpPlan([
        ChatMessage(.system, "SYS"),
        ChatMessage(.user, "step 3 [old screenshot omitted]"),
        ChatMessage(.assistant, "{}"),
        ChatMessage(.user, "Continue.", jpeg: img2),
    ], activeSession: sCap, model: "gemini-4-hydrogen-low", maxReusedTurns: 3)
    check(!pCap.reuseSession && pCap.prompt.contains("Earlier in this task"), "acpPlan resets session after maxReusedTurns")
    let pModel = CLIModel.acpPlan([
        ChatMessage(.system, "SYS"),
        ChatMessage(.user, "step 1 [old screenshot omitted]"),
        ChatMessage(.assistant, "{}"),
        ChatMessage(.user, "Continue.", jpeg: img2),
    ], activeSession: s1, model: "gemini-4-neon-low")
    check(!pModel.reuseSession, "acpPlan resets session when model changes")
    let pSys = CLIModel.acpPlan([
        ChatMessage(.system, "SYS2"),
        ChatMessage(.user, "step 1 [old screenshot omitted]"),
        ChatMessage(.assistant, "{}"),
        ChatMessage(.user, "Continue.", jpeg: img2),
    ], activeSession: s1, model: "gemini-4-hydrogen-low")
    check(!pSys.reuseSession, "acpPlan resets session when system prompt changes")
    let pSingle = CLIModel.acpPlan([ChatMessage(.system, "SYS"), ChatMessage(.user, "Reply 2")], activeSession: s1, model: "gemini-4-hydrogen-low")
    check(!pSingle.reuseSession, "acpPlan never reuses session across unrelated single-turn calls")
}

// Antigravity: several requests share one process. A small script stands in for `agy`, so it can be slow, fail, hang or crash.
do {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("daedalus-agy-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let script = dir.appendingPathComponent("agy.py"), log = dir.appendingPathComponent("log")
    try #"""
    import json, os, sys, threading, time
    lock, n, turns = threading.Lock(), 0, {}
    def log(s):
        with lock: open(sys.argv[1], "a").write(s + "\n")
    def out(o):
        with lock: print(json.dumps(o), flush=True)
    def chunk(sid, t): out({"method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "agent_message_chunk", "content": {"text": t}}}})
    def answer(i, sid, text):
        word, _, rest = text.partition(" ")
        if word == "crash": os._exit(3)
        if word == "hang": return
        if word == "broken": chunk(sid, "\u26a0 failed to construct executor"); out({"id": i, "result": {}}); return
        if word == "stall":
            global stalled; stalled += 1
            if stalled == 1: time.sleep(6)
        if word == "fail": out({"id": i, "error": {"message": "quota"}}); return
        if word == "tool": out({"id": 900, "method": "session/request_permission", "params": {"sessionId": sid}})
        chunk(sid, "<" + rest); time.sleep(0.4); chunk(sid, ">"); out({"id": i, "result": {}})
    stalled = 0
    log("start")
    for line in sys.stdin:
        o = json.loads(line); m, i, p = o.get("method"), o.get("id"), o.get("params", {})
        if m is None: log("denied" if o["result"]["outcome"]["outcome"] == "cancelled" else "ALLOWED")
        elif m == "session/new": n += 1; time.sleep(0.3 if n == 1 else 0); out({"id": i, "result": {"sessionId": "s%d" % n}})
        elif m == "session/cancel": log("cancel " + p["sessionId"])
        elif m == "session/prompt":
            text = p["prompt"][-1]["text"]; log("prompt " + p["sessionId"] + " " + text.split("\n")[0])
            threading.Thread(target=answer, args=(i, p["sessionId"], text), daemon=True).start()
        else: out({"id": i, "result": {}})
    """#.write(to: script, atomically: true, encoding: .utf8)
    func lines() -> [String] { ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }
    func count(_ prefix: String) -> Int { lines().filter { $0.hasPrefix(prefix) }.count }
    let python = "/usr/bin/python3"
    @Sendable func ask(_ a: Antigravity, _ text: String) async -> String {
        do { return try await a.ask(bin: python, [ChatMessage(.system, "S"), ChatMessage(.user, text)]) }
        catch is CancellationError { return "stopped" } catch { return "error: \(error.localizedDescription)" }
    }
    let agy = Antigravity(args: [script.path, log.path], timeout: 3, idleSeconds: 0.6, maxReusedTurns: 3, hedgeAfter: 60)

    async let w1: Void = agy.warm(bin: python), w2: Void = agy.warm(bin: python)   // the wake word and your first words, together
    _ = await (w1, w2)
    let warm = await agy.isWarm
    check(warm && count("start") == 1 && count("prompt") == 0, "agy: warming twice starts one process and asks nothing")

    let t0 = Date()
    async let a = ask(agy, "echo one"), b = ask(agy, "echo two"), c = ask(agy, "tool three")
    let three = await [a, b, c]
    check(three == ["<one>", "<two>", "<three>"] && Date().timeIntervalSince(t0) < 1.0, "agy: three at once, each gets its own answer (\(three), \(Date().timeIntervalSince(t0)))")
    check(count("start") == 1 && count("denied") == 1 && count("ALLOWED") == 0, "agy: one process; a tool request is refused")

    // Stopping one leaves the one next to it, and the process, alone.
    let stop = Task { await ask(agy, "hang x") }
    async let beside = ask(agy, "echo beside")
    try await Task.sleep(nanoseconds: 150_000_000); stop.cancel()
    let stopped = await stop.value, besideIt = await beside
    check(stopped == "stopped" && besideIt == "<beside>" && count("start") == 1 && count("cancel") == 1, "agy: stopping one request leaves the others alone (\(stopped), \(besideIt))")

    // One failing: the other finishes, and the next request gets a new process.
    async let bad = ask(agy, "fail x"), good = ask(agy, "echo good")
    let (badR, goodR) = await (bad, good)
    let next = await ask(agy, "echo next")
    check(badR.contains("quota") && goodR == "<good>" && next == "<next>" && count("start") == 2, "agy: a failure is reported once and the next starts clean (\(badR), \(goodR), \(next), \(count("start")))")

    let crashed = await ask(agy, "crash x"), after = await ask(agy, "echo after")
    check(crashed.contains("closed unexpectedly") && after == "<after>" && count("start") == 3, "agy: a crash is reported and the next request works (\(crashed), \(after))")

    let broken = await ask(agy, "broken x")
    check(broken.hasPrefix("error") && broken.contains("failed to construct"), "agy: its own error isn't taken for an answer (\(broken))")
    let hung = await ask(agy, "hang y")
    check(hung.contains("didn't answer within"), "agy: a hang ends (\(hung))")

    // A task's next step goes back to its own session, even with another request in between.
    let first = [ChatMessage(.system, "S"), ChatMessage(.user, "echo step1")]
    let r1 = try await agy.ask(bin: python, first)
    _ = await ask(agy, "echo reader")
    _ = try await agy.ask(bin: python, first + [ChatMessage(.assistant, r1), ChatMessage(.user, "echo step2")])
    func session(_ text: String) -> Substring? { lines().last { $0.hasSuffix(" echo \(text)") }?.split(separator: " ")[1] }
    check(session("step1") != nil && session("step1") == session("step2") && session("reader") != session("step1"), "agy: a task keeps its session while others run")

    try await Task.sleep(nanoseconds: 1_000_000_000)
    let resting = await agy.isWarm
    check(!resting, "agy: the process ends after its idle time")
    let twice = Antigravity(args: [script.path, log.path], timeout: 8, idleSeconds: 0.6, hedgeAfter: 0.4), t9 = Date(), before = count("cancel")
    let got = await ask(twice, "stall x"), took = Date().timeIntervalSince(t9)
    try await Task.sleep(nanoseconds: 200_000_000)
    check(got == "<x>" && took < 4 && count("cancel") == before + 1, "agy: a reply that doesn't begin is asked for again, the slow one cancelled (\(got), \(took))")
    let quick9 = count("prompt"); _ = await ask(twice, "echo y")
    try await Task.sleep(nanoseconds: 500_000_000)
    check(count("prompt") == quick9 + 1, "agy: a quick reply is asked for once")
    await twice.drain()
    let missing = Antigravity(args: [], timeout: 2)
    let none = await { do { return try await missing.ask(bin: "/nonexistent/agy", first) } catch { return "error" } }()
    check(none == "error", "agy: a missing program is an error, not a hang")
}

check(Agent.restBeforeTyping(after: ["key": "cmd+t"]) == 0.35 && Agent.restBeforeTyping(after: ["press": 4]) == 0.25 && Agent.restBeforeTyping(after: ["key": "tab"]) == nil
      && Agent.restBeforeTyping(after: ["type": "x"]) == nil, "typing: waits for the cursor after a click or a new tab, not otherwise")
// Several reads of the screen at once (a slow one is left running while the next step starts).
DispatchQueue.concurrentPerform(iterations: 64) { i in _ = UIElements.pageLoading(app: pid_t(900_000 + i)); _ = UIElements.collect(app: pid_t(900_000 + i), area: .zero, budget: 0.01) }
check(true, "elements: many reads at once don't crash")

// The note beside the orb: where a task's time went.
do {
    var c = PhaseClock(); let t = Date()
    check(c.summary == nil, "phases: nothing to show before a look")
    for (p, at) in [(Phase.looking, 0.0), (.thinking, 0.1), (.acting, 2.6), (.settling, 2.9), (.looking, 3.9), (.thinking, 4.0)] { c.enter(p, at: t + at) }
    check(c.now == .thinking && c.looks == 2 && c.lookedAt == t + 3.9, "phases: what it's on now")
    c.finish(at: t + 6); c.finish(at: t + 9)
    check(c.now == nil && c.summary == "Thinking 4.5s · Settling 1.0s · 2 looks", "phases: the totals (\(c.summary ?? ""))")
}

// The voice recorder's files.
do {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("daedalus-voice-\(UUID().uuidString)"), set = VoiceSet(folder: dir)
    defer { try? FileManager.default.removeItem(at: dir) }
    check(VoiceSet.items.count == 33 && Set(VoiceSet.items.map(\.file)).count == 33 && set.next == 0 && set.recorded == 0, "voice set: 30 sentences and 3 silences")
    let tone = (0..<48000).map { Float(sin(Double($0) * 0.05)) * 0.3 }
    try set.save(tone, rate: 48000, as: VoiceSet.items[0]); try set.save(tone, rate: 44100, as: VoiceSet.items[2])
    check(set.next == 1 && set.recorded == 2, "voice set: carries on at the first one missing")
    try set.save(Array(tone.prefix(24000)), rate: 48000, as: VoiceSet.items[0])
    let back = try readWAV(set.url(VoiceSet.items[0]).path)
    check(abs(back.count - 8000) < 20 && abs((back.max() ?? 0) - 0.3) < 0.02 && set.recorded == 2, "voice set: a redo replaces the take (\(back.count))")
    check((try? set.save([], rate: 48000, as: VoiceSet.items[0])) == nil && set.has(VoiceSet.items[0]), "voice set: an empty take doesn't replace a good one")
    check((try? FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()) == ["quiet-00.wav", "quiet-02.wav"], "voice set: nothing else left behind")
    let r = TakeRecorder()
    r.add([Float](repeating: 0.1, count: 48000)); r.begin(); r.add([Float](repeating: 0.2, count: 48000))
    let (take, rate) = r.end()
    check(take.count == 72000 && rate == 48000 && take.first == 0.1 && r.end().0.isEmpty, "voice set: a take has the half second before it")
    check(VoiceSet.errors("open then", for: "Open Zen.") == (1, 2) && VoiceSet.errors("Close this tab", for: "Close this tab.") == (0, 3)
          && VoiceSet.errors("", for: "Dismissed.") == (1, 1) && VoiceSet.errors("go to anti-gravity", for: "Go to Antigravity") == (0, 3), "voice set: counting wrong words")
}

// Other hearings of the same words, for the model. The mishearings are ones that really happened.
do {
    let apps = ["Photos", "Zen", "Antigravity", "Messages", "Maps", "Claude", "Ghostty", "Safari", "Mail", "Notes", "Music", "Calendar", "Google Chrome"]
    func note(_ t: String, _ d: String = "") -> String { Hearing.note(t, draft: d, names: apps) ?? "" }
    check(note("Goes then.", "Go Zen.").contains("Go Zen") && note("Goes then.", "Go Zen.").contains("app Zen"), "hearing: go to Zen (\(note("Goes then.", "Go Zen.")))")
    check(note("Opens up.", "Opens up.").contains("app Zen"), "hearing: open Zen (\(note("Opens up.")))")
    check(note("Put it into gravity.", "Put it into gravity.").contains("Antigravity"), "hearing: Antigravity (\(note("Put it into gravity.")))")
    check(note("Click on Depend Person.", "Click on the pinned person.").contains("pinned person"), "hearing: a better draft goes along")
    check(note("Please move the gosty window to the left side of my screen.").contains("Ghostty"), "hearing: a name inside a sentence")
    for t in ["Close this tab.", "Scroll up.", "Scroll down a bit.", "What about for non-Gemini models?", "Check my usage.", "Open Safari.", "Go back to Claude.", "Make an all-day event of painting the fence on March 3rd.",
              "Look into those based on the logs.", "Click on the second message.", "Okay, looks good. Send it.", "Close Maps.", "Play some music.", "How many videos of his are there?"] {
        check(note(t, String(t.dropLast())) == "", "hearing: nothing to doubt in \(t) (\(note(t, String(t.dropLast()))))")
    }
    check(note("Can you go to maps and see how long it takes?", "Can you go to") == "", "hearing: an early draft isn't another hearing")
    check(Listener.endOfTurn(after: "Also note some slowdowns where", base: 0.8) == 2 && Listener.endOfTurn(after: "All actions, when correctly understood, were done correctly and efficiently.", base: 0.8) > 1.1
          && Listener.endOfTurn(after: "Close this tab.", base: 0.8) == 0.8, "hearing: how long a pause ends a turn")
}

// Waiting before a look: stills, loading pages, and small flickers.
do {
    let page = [UInt8](repeating: 40, count: 10_000), other = [UInt8](repeating: 200, count: 10_000)
    func flicker(_ n: Int) -> [UInt8] { var p = page; for i in 0..<n { p[i] = 255 }; return p }
    /// Feeds one picture every 0.2 s; the time it would look, and why.
    func looks(patience: Double = 0, arrivedAt: Double = 99, before: [UInt8]? = nil, hold: Double? = nil, alone: Bool = false, _ frames: (Int) -> ([UInt8], Bool?)) -> (Double, String) {
        var s = Settle(patience: patience, before: before, hold: hold, alone: alone)
        for i in 0..<60 { let t = Double(i) * 0.2, f = frames(i); if s.ready(f.0, loading: f.1, arrived: t >= arrivedAt, at: t) { return (t, s.reason) } }
        return (99, "never")
    }
    check(looks { _ in (page, nil) } == (0.2, "still"), "settle: a still screen is looked at on the second picture")
    check(looks { i in (flicker(i % 2 * 20), nil) }.0 == 0.2, "settle: a blinking cursor doesn't hold it up")
    check(looks { i in (i < 4 ? flicker(i * 500) : page, nil) }.0 > 0.8, "settle: a menu still opening does")
    check(looks { i in (i % 2 == 0 ? page : other, nil) } == (2.6, "still moving"), "settle: a video can't hold it up for long")
    // The old page stays up, perfectly still, until the new one arrives at 2 s.
    let slow = looks { i in (i < 10 ? page : other, i < 12) }
    check(slow.0 >= 2.4 && slow.0 < 2.8 && slow.1 == "loaded", "settle: waits for a slow page while the old one still shows (\(slow))")
    // Return in a new tab: for 0.8 s nothing moves and nothing says it's loading, then it starts.
    let late = looks(patience: 1.2) { i in (i < 10 ? page : other, i >= 4 && i < 11) }
    check(late.0 >= 2.2 && late.0 < 2.6 && late.1 == "loaded", "settle: waits for a page that's slow to even start (\(late))")
    check(looks(patience: 0.8) { _ in (page, false) }.0 == 0.8, "settle: a click that goes nowhere costs little")
    check(looks(patience: 1.2, arrivedAt: 0.2, before: other) { _ in (page, false) }.0 <= 0.61, "settle: a page that has already arrived isn't waited for")
    // Google Maps: the address changes at once, the results come 1 s later, and it never says it's loading.
    let maps = looks(patience: 1.2, arrivedAt: 0.2, before: page) { i in (i < 5 ? page : other, false) }
    check(maps.0 >= 1.4 && maps.0 < 1.9, "settle: a web app's new address alone isn't its results (\(maps))")
    check(looks { i in (i % 2 == 0 ? page : other, i < 3) }.0 < 2, "settle: a video on a loaded page doesn't use up the whole wait")
    check(looks(before: other, hold: 2, alone: true) { _ in (page, false) }.0 <= 0.61, "settle: a wait ends at once if it arrived while the model was thinking")
    let asked = looks(before: page, hold: 3) { i in (i < 4 ? page : other, nil) }
    check(asked.0 > 1.4 && asked.0 < 2, "settle: a wait ends soon after the change (\(asked))")
    check(looks(before: page, hold: 2) { _ in (page, nil) } == (2, "waited"), "settle: a wait for nothing lasts as long as asked")
    check(Settle.patience(after: ["key": "Return"]) == 1.2 && Settle.patience(after: ["press": 3]) == 0.8 && Settle.patience(after: ["type": "x"]) == 0 && Settle.patience(after: nil) == 0, "settle: patience fits the action")
    let ads = looks { i in (i < 3 ? page : other, true) }
    check(ads.0 > 1.7 && ads.0 < 2.1 && ads.1 == "shown, still loading", "settle: a page that's showing is used though something keeps loading (\(ads))")
    let dead = looks { _ in (page, true) }
    check(dead.0 >= 5 && dead.0 < 5.3, "settle: a page that never arrives ends the wait (\(dead))")
    check(!Settle.arrived(from: nil, now: "https://a.com") && Settle.arrived(from: "", now: "https://a.com") && !Settle.arrived(from: "https://a.com", now: "https://a.com")
          && !Settle.arrived(from: "https://a.com", now: nil), "settle: an address not read before isn't a new page")
    check(Settle.changed(page, other) == 100 && Settle.changed(page, page) == 0 && Settle.changed(page, [1]) == 100 && abs(Settle.changed(page, flicker(100)) - 1) < 0.001, "settle: percent changed")
    check(UIElements.loadingButton("Stop loading this page") == true && UIElements.loadingButton("Stop") == true && UIElements.loadingButton("Reload this page") == false
          && UIElements.loadingButton("Reload") == false && UIElements.loadingButton("Stop sharing") == nil && UIElements.loadingButton("") == nil, "settle: which button means loading")
    let zen = [(true, 0.5), (true, 0), (true, 1)].map { UIElements.pageLoading(loaded: $0.0, progress: $0.1) }   // as Zen reports: leaving, loading, done
    check(zen == [true, true, false] && UIElements.pageLoading(loaded: false, progress: nil) == true && UIElements.pageLoading(loaded: true, progress: nil) == false
          && UIElements.pageLoading(loaded: nil, progress: nil) == nil, "settle: a page's own progress")
}

// "Screen unchanged" must notice small changes, e.g. two new digits on a calculator.
do {
    func image(dot: Bool) -> CGImage {
        let ctx = CGContext(data: nil, width: 1024, height: 576, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(gray: 0.2, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 1024, height: 576))
        if dot { ctx.setFillColor(CGColor(gray: 1, alpha: 1)); ctx.fill(CGRect(x: 500, y: 300, width: 6, height: 9)) }
        return ctx.makeImage()!
    }
    check(Screen.contentHash(image(dot: false)) == Screen.contentHash(image(dot: false)), "same screen, same hash")
    check(Screen.contentHash(image(dot: false)) != Screen.contentHash(image(dot: true)), "a 6x9 px change is detected")
}


// Model replies are read whole and every action is checked before any runs.
do {
    let r0 = Agent.review("", width: 1024, height: 576)
    check(r0.problem != nil && !r0.invalid, "empty reply is rejected")
    let cut = Agent.review(#"{"status":"Open","actions":[{"click":[10,2"#, width: 1024, height: 576)
    check(cut.problem?.contains("cut off") == true && cut.actions.isEmpty, "a cut-off reply runs nothing")
    check(Agent.review("Sure, I'll open Safari.", width: 1024, height: 576).prose, "plain text is flagged as prose")
    let bad = Agent.review(#"{"actions":[{"open":"Notes"},{"click":"abc"}],"done":false}"#, width: 1024, height: 576)
    check(bad.invalid && bad.problem?.contains("click needs 2 numbers") == true, "invalid click args are named")
    let off = Agent.review(#"{"actions":[{"click":[1500,900]}]}"#, width: 1024, height: 576)
    check(off.invalid && off.problem?.contains("outside the 1024x576") == true, "off-screenshot coordinates are rejected")
    let ok = Agent.review(#"{"actions":[{"click":{"x":10,"y":20}},{"click":["5","6"]},{"press":"Return"},{"type":"hi","key":"return"},{"wait":"1"}],"done":false}"#, width: 1024, height: 576)
    check(ok.problem == nil && ok.actions.count == 6, "coordinate objects, numeric strings, aliases and combined actions are accepted (\(ok.actions.count))")
    check(ok.actions[3]["type"] as? String == "hi" && ok.actions[4]["key"] as? String == "return", "combined type+key runs type first")
    check(Agent.review(#"{"actions":[{"key":"cmd+banana"}]}"#, width: 1024, height: 576).problem?.contains("unknown key") == true, "unknown key names are rejected")
    check(Agent.review(#"{"actions":[{"fly":[1,2]}]}"#, width: 1024, height: 576).problem?.contains("unknown action") == true, "unknown actions are rejected")
    check(InputDriver.parseCombo("cmd++")?.0 == 24 && InputDriver.parseCombo("page down")?.0 == 121 && InputDriver.parseCombo("arrowdown")?.0 == 125, "key aliases")

    // Multi-key hold parsing and validation.
    let one = (try? JSONSerialization.jsonObject(with: Data(#"{"hold":["w",1]}"#.utf8)) as? [String: Any])?["hold"]
    check(one.flatMap { Agent.parseHold($0) }?.seconds == 1, "parseHold: exactly one second, as it comes out of JSON")
    check(["Play this level of Fireboy and Watergirl.", "Drive this car along the road.", "Keep playing this game until you lose."].allSatisfy(Pilot.wants)
          && ["Play some music", "Play the next song", "Open Slow Roads and drive", "Play the video in the race article", "Drive to Boston", "Finish my essay", "What's the score of the game?"].allSatisfy { !Pilot.wants($0) }, "pilot: only requests to play what's in front")
    check(Pilot.program(in: "It missed.\n```js\nawait frame()\n```\n")?.code == "await frame()" && Pilot.program(in: "It missed.\n```js\nawait frame()")  == nil && Pilot.program(in: "{}") == nil, "pilot: the program in a reply, none when cut off")
    check(Skill.agrees(["a": [100, 100]], ["a": [120, 110], "b": [0, 0]]) && !Skill.agrees(["a": [100, 100]], ["a": [200, 100]]) && !Skill.agrees(["a": [1, 1]], [:]), "skill: ended where it did before")
    let skillFile = FileManager.default.temporaryDirectory.appendingPathComponent("skills-\(UUID().uuidString).json")
    Skill.keep(Skill(place: "a.com/game", goal: "Play this level to the end", parts: [], seconds: 1, used: Date()), file: skillFile)
    check(Skill.match("Play the level to its end", place: "a.com/game", in: Skill.all(skillFile)) != nil && Skill.match("Play this level to the end", place: "b.com", in: Skill.all(skillFile)) == nil, "skill: found again for the same goal in the same place only")
    try? FileManager.default.removeItem(at: skillFile)
    let h1 = Agent.parseHold(["w", 1.5])
    check(h1?.keys == ["w"] && h1?.seconds == 1.5, "parseHold single key")
    let h2 = Agent.parseHold([["right", "up"], 0.8])
    check(h2?.keys == ["right", "up"] && h2?.seconds == 0.8, "parseHold nested array")
    let h3 = Agent.parseHold(["right", "up", 0.8])
    check(h3?.keys == ["right", "up"] && h3?.seconds == 0.8, "parseHold flat array")
    check(Agent.parseHold(["banana", 1.0]) == nil, "parseHold rejects invalid single key")
    check(Agent.parseHold([["right", "banana"], 0.8]) == nil, "parseHold rejects invalid key in nested array")
    check(Agent.parseHold(["right", "banana", 0.8]) == nil, "parseHold rejects invalid key in flat array")
    check(Agent.parseHold([1.5]) == nil && Agent.parseHold([[], 0.8]) == nil && Agent.parseHold("w") == nil, "parseHold rejects missing keys")
    check(Agent.problem(["hold": ["w", 1.5]], width: 100, height: 100) == nil, "problem accepts single-key hold")
    check(Agent.problem(["hold": [["right", "up"], 0.8]], width: 100, height: 100) == nil, "problem accepts nested multi-key hold")
    check(Agent.problem(["hold": ["right", "up", 0.8]], width: 100, height: 100) == nil, "problem accepts flat multi-key hold")
    check(Agent.problem(["hold": ["banana", 1.0]], width: 100, height: 100) != nil, "problem rejects invalid hold key")
    check(Agent.problem(["hold": [0.8]], width: 100, height: 100) != nil, "problem rejects missing hold keys")
}

// Plan-ahead: which control a name means, and what is never pressed unseen.
do {
    func el(_ role: String, _ label: String, _ x: Double, _ y: Double) -> UIElement { UIElement(role: role, label: label, frame: CGRect(x: x, y: y, width: 60, height: 20)) }
    func found(_ p: PlanAhead.Pick) -> CGFloat? { if case .one(let e, _) = p { return e.frame.minX } else { return nil } }
    let old = [el("button", "Right", 0, 0), el("button", "Save As…", 0, 100)]
    let known = Set(old.map(PlanAhead.key))
    check(found(PlanAhead.pick("right", in: old + [el("button", "Right", 300, 0)], known: known)) == 300, "next: what just appeared wins over what was there")
    check(found(PlanAhead.pick("Save as...", in: old, known: known)) == 0, "next: case and dots don't matter")
    check(found(PlanAhead.pick("Right", in: [el("button", "Right", 300, 0), el("button", "Right", 500, 0)], known: [])) == nil, "next: two matches are never guessed between")
    check(found(PlanAhead.pick("Copyright", in: old, known: known)) == nil && found(PlanAhead.pick("Left", in: old, known: known)) == nil, "next: no match stays no match")
    check(found(PlanAhead.pick("Open", in: [el("button", "Open", 10, 0), el("text", "Open", 12, 2)], known: [])) == 10, "next: a button and its own text are one")
    check(found(PlanAhead.pick("Search", in: [el("field", "Search = \"cats\"", 10, 0)], known: [])) == 10, "next: a field is found by name, whatever it holds")
    let before = Set(["Untitled"].map(PlanAhead.titleKey) + old.map(PlanAhead.key))
    check(PlanAhead.seen("Untitled", titles: ["Untitled"], elements: old, known: before) == .old && PlanAhead.seen("Untitled", titles: ["Untitled", "Untitled 2"], elements: old, known: before) == .new
        && PlanAhead.seen("Inbox", titles: ["Untitled"], elements: old, known: before) == .no, "expect: a document that was already open isn't the new one")
    check(["Send", "Delete Note", "Move to Trash", "Empty Trash…", "Buy Now", "Don't Save", "Replace"].allSatisfy(PlanAhead.mustLookFirst), "unseen: buttons with consequences need a look")
    check(!["Right", "New Folder", "Sender", "Save", "Move & Resize", "Postpone"].contains(where: PlanAhead.mustLookFirst), "unseen: ordinary buttons don't")
    check(Agent.problem(["menu": ["Window", "Zoom"]], width: 100, height: 100) == nil && Agent.problem(["menu": ["Window"]], width: 100, height: 100) != nil && Agent.problem(["menu": "Window"], width: 100, height: 100) != nil, "menu needs a path")
    check(Agent.problem(["next": "OK"], width: 100, height: 100) == nil && Agent.problem(["next": ""], width: 100, height: 100) != nil && Agent.problem(["expect": 3], width: 100, height: 100) != nil, "next and expect need words")
    check(Agent.isDestructive(["menu": ["File", "Close Window"]]) && Agent.isDestructive(["next": "Close"]) && !Agent.isDestructive(["menu": ["Window", "Zoom"]]), "closing through a menu ends the batch")
}

// Agent loop replays: scripted model replies through the real loop (real screenshots, input in dry-run mode).
final class Script: @unchecked Sendable {
    let replies: [String]; var prompts: [String] = []; let lock = NSLock()
    init(_ r: [String]) { replies = r }
    func next(_ m: [ChatMessage]) -> String { lock.withLock { prompts.append(m.last?.text ?? ""); return prompts.count <= replies.count ? replies[prompts.count - 1] : #"{"done":true}"# } }
}
func replay(_ replies: [String]) async -> (events: [String], prompts: [String]) {
    var s = Settings(); s.dryRun = true; s.useMemory = false
    let agent = Agent(settings: s)
    let script = Script(replies), log = Script([])
    agent.scriptedModel = { script.next($0) }
    agent.onEvent = { e in log.lock.withLock { log.prompts.append("\(e)") } }
    agent.send("do the thing")
    for _ in 0..<400 where agent.isRunning || log.lock.withLock({ log.prompts.isEmpty }) { try? await Task.sleep(nanoseconds: 50_000_000) }
    return (log.lock.withLock { log.prompts }, script.lock.withLock { script.prompts })
}
if CommandLine.arguments.contains("--no-screen") { print("skipping agent replays (--no-screen)") } else {
    let step = #"{"status":"Do it","seen":"start","actions":[{"click":[10,10]}],"note":"clicked","done":false}"#
    let done = #"{"status":"Do it","seen":"all done","say":"Finished.","actions":[],"done":true}"#
    var r = await replay(["", #"{"status":"Do it","actions":[{"click":[1"#, step, done])
    check(r.events.contains { $0.hasPrefix("done(") } && !r.events.contains { $0.hasPrefix("error(") }, "recovers from an empty and a cut-off reply")
    check(r.prompts.count == 4 && r.prompts[1].contains("was not used") && r.prompts[2].contains("cut off"), "the reason is fed back to the model")
    r = await replay([#"{"actions":[{"click":"here"}]}"#, step, done])
    check(r.events.contains { $0.hasPrefix("done(") } && r.prompts[1].contains("click needs 2 numbers"), "invalid action: error fed back, retried once, then finishes")
    r = await replay([#"{"actions":[{"click":"here"}]}"#, #"{"actions":[{"click":[99999,1]}]}"#, done])
    check(r.events.contains { $0.contains("error(\"Stopped: the model kept sending actions") } && r.prompts.count == 2, "a second invalid reply stops with a clear message")
    r = await replay([#"{"actions":[],"say":"It doesn't list an end date.","done":true}"#, #"{"actions":[],"say":"It ends on January 8.","done":true}"#])
    check(!r.events.contains { $0.hasPrefix("say(") && $0.contains("end date") } && r.events.contains { $0.hasPrefix("done(") && $0.contains("January 8") } && r.prompts.count == 2 && r.prompts[1].contains("NOT said"), "a not-found answer isn't spoken; it looks further first")
    r = await replay([#"{"actions":[],"say":"It doesn't list an end date.","done":true}"#, #"{"actions":[],"say":"I opened the row and Billing; it doesn't list one.","done":true}"#])
    check(r.events.contains { $0.hasPrefix("done(") } && r.prompts.count == 2, "it doesn't go on for ever")
    r = await replay(["I opened it for you.", "It is open now."])
    check(r.events.contains { $0.contains("done(\"It is open now.") } && r.prompts.count == 2, "plain text twice is taken as the answer")
    r = await replay([#"{"say":"Which account should I use?","actions":[],"done":false}"#])
    check(r.prompts.count == 1 && !r.events.contains { $0.hasPrefix("error(") }, "a question waits for the user instead of looping")
    r = await replay([step, #"{"seen":"x","actions":[],"done":false}"#, #"{"actions":[],"done":false}"#, #"{"actions":[],"done":false}"#])
    check(r.prompts[2].contains("You sent no actions") && r.events.contains { $0.contains("stopped making progress") }, "a stalled model is nudged, then stopped with a reason")
    r = await replay(Array(repeating: step, count: 8) + [#"{"actions":[],"done":true}"#, done])
    check(r.prompts.count == 10 && r.prompts[9].contains("You said the task is done"), "a long task re-checks once before ending (\(r.prompts.count): \(r.prompts.last ?? ""))")
    r = await replay([step, step, step, #"{"say":"Done.","actions":[],"done":true}"#, done])
    check(r.prompts.count == 4, "a short task or a spoken answer ends without a re-check")
    check(r.prompts[3].contains("exactly the same actions three times"), "the same click three steps running is called out")
    r = await replay([#"{"seen":"list","found":"Asahi Ramen 4.9 Brookline","actions":[{"click":[10,10]}],"note":"read list","done":false}"#, step, done])
    check(r.prompts[1].contains("Asahi Ramen 4.9 Brookline") && r.prompts[2].contains("Asahi Ramen 4.9 Brookline"), "facts found on one screen are carried to later steps")
    r = await replay([#"{"plan":"open app; type; save","actions":[{"move":[5,5]}],"done":false}"#, done])
    check(r.prompts[1].contains("Your plan: open app; type; save"), "the plan is shown back every step")
    check(r.prompts[0].hasPrefix("NEW REQUEST") && !r.prompts[1].contains("NEW REQUEST"), "a new request is marked once, so old tasks aren't redone")

    check(["Book", "Submit", "Send", "Pay $40", "Confirm booking", "Place order"].allSatisfy { PlanAhead.commits(["press": 1], label: $0, role: "button") }
        && !["Bookmarks", "Books", "Next", "Search", "Border", "Save"].contains { PlanAhead.commits(["press": 1], label: $0, role: "button") }
        && !PlanAhead.commits(["press": 1], label: "Order notes", role: "field") && PlanAhead.commits(["key": "cmd+return"], label: nil, role: nil)
        && !PlanAhead.commits(["key": "return"], label: nil, role: nil), "which steps commit something")
    r = await replay([#"{"say":"Sent it.","actions":[{"click":[10,10]},{"type":"hello"},{"key":"cmd+return"}],"done":true}"#, #"{"say":"Sent.","actions":[{"key":"cmd+return"}],"done":true}"#])
    check(r.prompts.count == 2 && r.prompts[1].contains("NOT pressed yet") && !r.events.contains { $0.contains("Sent it") } && r.events.contains { $0.contains("done(\"Sent.") }, "a look before sending, then it sends on its own")
    r = await replay([#"{"say":"Sent.","actions":[{"wait":0.1},{"key":"cmd+return"}],"done":true}"#])
    check(r.prompts.count == 1, "no extra look when nothing changed before it")
    let esc = CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: true)
    let yours = InputDriver.isOwn(esc) || InputDriver.isOwn(nil)
    esc?.setIntegerValueField(.eventSourceUserData, value: 0x4441_4544)
    check(!yours && InputDriver.isOwn(esc), "its own keys are told apart from the user's")
    let rules = Agent(settings: Settings()).systemPrompt
    check(rules.contains("don't ask for an OK") && rules.contains("BEFORE paying or permanently deleting") && !rules.contains("BEFORE sending a message") && rules.contains("If they don't say which, draft it"),
          "messages: the user's words decide; an OK is still asked for paying and deleting")
    check(InputDriver.restBeforeDoubleClick(since: 0, interval: 0.5) > 0.5 && InputDriver.restBeforeDoubleClick(since: 0.6, interval: 0.5) == 0
        && InputDriver.restBeforeDoubleClick(since: 0, interval: 5) < 1.1, "a double-click waits out the click before it")
    // Closing something ends the batch: "done" counted on the rest of it, so it isn't over and isn't said.
    r = await replay([#"{"say":"I wrote it down.","actions":[{"key":"cmd+w"},{"key":"cmd+n"},{"type":"330 m"}],"done":true}"#, done])
    check(r.prompts.count == 2 && r.prompts[1].contains("were skipped") && !r.events.contains { $0.contains("I wrote it down") }, "not done while actions after a close were skipped")
    r = await replay([#"{"say":"Closed it.","actions":[{"key":"cmd+w"},{"wait":1}],"done":true}"#, done])
    check(r.prompts.count == 1 && r.events.contains { $0.contains("done(\"Closed it.") }, "a close and a wait still end in one look")

    // Zoom: a region capture maps its own coordinates back to the right screen points; screens are listed.
    do {
        let main = CGDisplayBounds(CGMainDisplayID())
        let area = CGRect(x: main.minX + 100, y: main.minY + 50, width: 300, height: 150)
        if let z = try? await Screen.capture(maxWidth: 1600, display: CGMainDisplayID(), region: area) {
            let p = z.toScreen(Double(z.pixelSize.width) / 2, Double(z.pixelSize.height) / 2)
            check(abs(p.x - area.midX) < 1 && abs(p.y - area.midY) < 1 && z.pixelSize.width >= 300, "zoomed capture maps its center to the area's center (\(p))")
        } else { check(false, "zoomed capture works") }
        let ds = Screen.displays()
        check(!ds.isEmpty && ds[0].number == 1 && ds.allSatisfy { !$0.name.isEmpty }, "screens are listed (\(ds.map(\.name)))")
        check(Agent.problem(["zoom": [1, 2]], width: 100, height: 100) != nil && Agent.problem(["zoom": [1, 2, 30, 30]], width: 100, height: 100) == nil, "zoom needs x,y,w,h")
        check(Agent.review(#"{"actions":[{"press":4}],"done":false}"#, width: 100, height: 100).actions.first?["press"] != nil, "press isn't read as a keyboard key")
        check(Agent.review("<invoke name=\"noop\"/></invoke>", width: 100, height: 100).problem?.contains("garbled") == true && !Agent.review("<invoke name=\"noop\"/>", width: 100, height: 100).prose, "garbled replies are retried, never spoken")
        check(Agent.review("<invoke name=\"none\"></invoke> ```json {\"say\":\"\",\"actions\":[{\"key\":\"escape\"}],\"done\":false}```", width: 100, height: 100).actions.count == 1, "JSON after stray markup is kept, not retried")
        check(QuickCommand.parse("Open Messages.") == .openApp("messages") && QuickCommand.parse("can you open the messages app please") == .openApp("messages"), "quick: open an app")
        check(QuickCommand.parse("Close this tab.") == .key("cmd+w", done: "Closed the tab.", browserOnly: true) && QuickCommand.parse("new tab") == .key("cmd+t", done: "Opened a new tab.", browserOnly: true), "quick: tab keys")
        check(QuickCommand.parse("go to wikipedia.org") == .openURL("https://wikipedia.org") && QuickCommand.parse("Quit TextEdit") == .quit("textedit", exact: false) && QuickCommand.parse("switch to Zen") == .openApp("zen"), "quick: sites, quitting, switching")
        check(QuickCommand.parse("open Notes and make a grocery list") == nil && QuickCommand.parse("go to wikipedia.org and search for cats") == nil && QuickCommand.parse("open my resume notes in Obsidian") == nil && QuickCommand.parse("close it") == .quit("it", exact: true) && QuickCommand.parse("open it") == nil && QuickCommand.parse("what's on my screen") == nil, "quick: real tasks go to the model")
        check(QuickCommand.parseAll("I see. Go back to messages.") == [.openApp("messages")] && QuickCommand.parseAll("I see. Close my calendar.") == [.quit("calendar", exact: true)], "quick: small talk before a request is skipped")
        check(QuickCommand.parseAll("Okay, close this tab and go back to messages.") == [.key("cmd+w", done: "Closed the tab.", browserOnly: true), .openApp("messages")], "quick: two simple steps in one request")
        check(QuickCommand.parseAll("Go to YouTube.") == [.openApp("youtube")] && QuickCommand.parseAll("Scroll down.") == [.scroll(-10)] && QuickCommand.parseAll("go to wikipedia.org") == [.openURL("https://wikipedia.org")], "quick: sites and scrolling")
        check(QuickCommand.parseAll("Okay, click out of the reply thread and keep scrolling very slowly.") == nil && QuickCommand.parseAll("open zen and close all tabs except grad applications") == nil && QuickCommand.parseAll("Interesting.") == nil && QuickCommand.parseAll("Check my calendar.") == nil, "quick: mixed requests go to the model")
        let bare = ["tab view", "Tab view.", "Open the tab view", "Close Tabview", "Open the tab bar", "Closed tab view", "show the tab sidebar", "hide my tabs sidebar", "open top view", "can you open up the tabbar please"]
        for p in bare { check(QuickCommand.parse(p) == .zenTabs(named: false), "zen tabs: \(p)") }
        for p in ["open the tab view in Zen", "Show the tab bar in Zen browser.", "open Zen's tab view", "close the Zen tab sidebar"] { check(QuickCommand.parse(p) == .zenTabs(named: true), "zen tabs, named: \(p)") }
        for p in ["close this tab", "open a new tab", "close the Reddit tab", "go to the tab with my email", "tab overview", "open tab overview in Safari", "show all tabs", "close tabs",
                  "open the tab view in Safari", "open the tab view and close the Reddit tab", "switch to the top tab", "open the sidebar"] {
            if case .zenTabs = QuickCommand.parse(p) { check(false, "zen tabs must not match: \(p)") } else { check(true, "zen tabs must not match: \(p)") }
        }
        check(QuickCommand.parseAll("Open Zen and open the tab view.") == [.openApp("zen"), .zenTabs(named: false)] && QuickCommand.parseAll("open the tab view and close the Reddit tab")?.first == .zenTabs(named: false), "zen tabs: with other steps")
        check(QuickCommand.isStop("Wait, stop.") && QuickCommand.isStop("Stop.") && !QuickCommand.isStop("stop the video"), "quick: stop")
        check(QuickCommand.bestMatch("chrome", in: ["Google Chrome", "Safari"]) == "Google Chrome" && QuickCommand.bestMatch("text edit", in: ["TextEdit"]) == "TextEdit" && QuickCommand.bestMatch("google", in: ["Google Chrome", "Google Drive"]) == nil && QuickCommand.bestMatch("resume", in: ["Obsidian"]) == nil, "quick: spoken app names")
        check(Agent.isDestructive(["key": "cmd+w"]) && Agent.isDestructive(["key": "backspace"]) && Agent.isDestructive(["key": "cmd+backspace"]) && !Agent.isDestructive(["key": "cmd+t"]) && !Agent.isDestructive(["click": [1, 2]]), "closing and deleting keys are recognised")
        check(Agent.isDestructive(["press": 3, "_label": "Discard drafts"]) && !Agent.isDestructive(["press": 3, "_label": "Compose"]), "delete buttons pressed from the list count as deleting")
        check(Agent.problem(["window": ["Obsidian", "monitor"]], width: 100, height: 100) == nil && Agent.problem(["window": ["Obsidian", 2]], width: 100, height: 100) == nil && Agent.problem(["window": ["Obsidian", 1, 2]], width: 100, height: 100) != nil, "window can move an app to another screen")
        check(Agent.problem(["press": 3], width: 100, height: 100) == nil && Agent.problem(["press": "x"], width: 100, height: 100) != nil, "press takes an element number")
        check(Agent.problem(["screen": 2], width: 100, height: 100) == nil && Agent.problem(["screen": "monitor"], width: 100, height: 100) == nil, "screen takes a number or a name")
    }

    // A long multi-part request keeps its last part on later steps.
    do {
        var s = Settings(); s.dryRun = true; s.useMemory = false
        let agent = Agent(settings: s)
        let seen = Script([step, done])
        agent.scriptedModel = { seen.next($0) }
        let long = String(repeating: "find three places and write them in a new note, ", count: 6) + "then draft an email to myself"
        agent.send(long)
        for _ in 0..<200 where agent.isRunning || seen.lock.withLock({ seen.prompts.isEmpty }) { try? await Task.sleep(nanoseconds: 50_000_000) }
        let p = seen.lock.withLock { seen.prompts }
        check(p.count >= 2 && p[1].contains("then draft an email to myself"), "a long request isn't cut short on later steps")
    }

    // A request split by a pause: the second half arrives while the model is answering the first.
    do {
        var s = Settings(); s.dryRun = true; s.useMemory = false
        let agent = Agent(settings: s)
        let seen = Script([])
        agent.scriptedModel = { m in
            let n = seen.lock.withLock { seen.prompts.append(m.last?.text ?? ""); return seen.prompts.count }
            if n == 1 { try await Task.sleep(nanoseconds: 3_000_000_000) }
            return done
        }
        agent.send("check my email from")
        for _ in 0..<100 where seen.lock.withLock({ seen.prompts.isEmpty }) { try? await Task.sleep(nanoseconds: 20_000_000) }
        agent.send("UT Austin admissions")
        for _ in 0..<200 where agent.isRunning { try? await Task.sleep(nanoseconds: 50_000_000) }
        let p = seen.lock.withLock { seen.prompts }
        check(p.count == 2 && p[1].contains("check my email from") && p[1].contains("UT Austin admissions"), "a request cut by a pause reaches the model whole (\(p.last ?? ""))")
    }
}

// Instant Mac controls: what each phrase means, and what must still go to the model.
do {
    typealias C = SystemCommand
    let want: [(String, C)] = [
        ("Set the volume to around 25%.", .level(.volume, .set(25))), ("Volume 25 percent", .level(.volume, .set(25))), ("set volume to twenty five percent", .level(.volume, .set(25))),
        ("Turn it up a bit.", .level(.volume, .by(7))), ("Can you turn the volume down a lot?", .level(.volume, .by(-30))), ("turn up the volume", .level(.volume, .by(12))),
        ("turn the volume up by 20%", .level(.volume, .by(20))), ("turn the volume up to 20", .level(.volume, .set(20))), ("make it louder", .level(.volume, .by(12))), ("a little quieter", .level(.volume, .by(-7))),
        ("max volume", .level(.volume, .set(100))), ("turn the volume all the way down", .level(.volume, .set(0))), ("Mute.", .mute(true)), ("unmute", .mute(false)), ("turn the sound off", .mute(true)),
        ("what's the volume at?", .level(.volume, .read)), ("Dim the screen.", .level(.brightness, .by(-12))), ("brightness 40%", .level(.brightness, .set(40))), ("Set the screen brightness to half", .level(.brightness, .set(50))),
        ("make the screen brighter", .level(.brightness, .by(12))), ("lower the brightness to 30%", .level(.brightness, .set(30))), ("lower the brightness a little", .level(.brightness, .by(-7))), ("brighter", .level(.brightness, .by(12))),
        ("keyboard light off", .level(.keyboard, .set(0))), ("Turn off the keyboard backlight.", .level(.keyboard, .set(0))), ("keyboard brightness 50%", .level(.keyboard, .set(50))), ("turn on the keyboard light", .level(.keyboard, .set(50))), ("turn the keyboard backlight up", .level(.keyboard, .by(12))),
        ("turn on dark mode", .toggle(.dark, true)), ("switch to light mode", .toggle(.dark, false)), ("turn night shift off", .toggle(.nightShift, false)), ("enable true tone", .toggle(.trueTone, true)),
        ("Turn off Bluetooth", .toggle(.bluetooth, false)), ("turn off the Wi-Fi", .toggle(.wifi, false)), ("turn on do not disturb", .toggle(.focus, true)),
        ("switch to my AirPods", .output("airpods")), ("use the speakers", .output("speakers")), ("play the sound through my laptop speakers", .output("laptop speakers")), ("switch the audio to Hearing Aids", .output("hearing aids")),
        ("Pause the music.", .media(.pause)), ("pause", .media(.pause)), ("Pause the video", .media(.pause)), ("resume", .media(.play)), ("Next song.", .media(.next)), ("next one", .media(.next)), ("skip this", .media(.next)), ("skip this song", .media(.next)), ("go back a song", .media(.previous)),
        ("what song is this?", .fact(.song)), ("Put this on the left half.", .place(.left, app: nil)), ("Left half of screen.", .place(.left, app: nil)), ("Right half.", .place(.right, app: nil)), ("move Zen to the right side", .place(.right, app: "zen")), ("snap this window to the left", .place(.left, app: nil)),
        ("make it full size", .place(.full, app: nil)), ("maximize this window", .place(.full, app: nil)), ("make this fill the screen", .place(.full, app: nil)), ("center it", .place(.center, app: nil)),
        ("move this to my monitor", .toScreen("monitor", app: nil)), ("move Spotify to the other screen", .toScreen("other", app: "spotify")), ("send this window to my laptop", .toScreen("laptop", app: nil)),
        ("Mission Control.", .missionControl(nil)), ("toggle mission control", .missionControl(nil)), ("Can you open mission control?", .missionControl(true)), ("Go to Mission Control", .missionControl(true)), ("show all my windows", .missionControl(true)), ("close mission control", .missionControl(false)), ("exit Mission Control", .missionControl(false)),
        ("Dock.", .fixDock), ("Daedalus, dock", .fixDock), ("Doc.", .fixDock), ("fix the dock", .fixDock), ("fix the dock gap", .fixDock),
        ("hide everything else", .hideOthers), ("bring everything back", .unhide), ("show the desktop", .showDesktop),
        ("What's my battery at?", .fact(.battery)), ("how much battery do I have left", .fact(.battery)), ("what time is it?", .fact(.time)), ("what's the date today", .fact(.date)), ("what wifi am I on", .fact(.wifi)), ("how much storage do I have left?", .fact(.storage)),
        ("Set a 10 minute timer.", .timer(600, label: nil)), ("set a timer for an hour and a half", .timer(5400, label: nil)), ("set a timer for 1 minute and 30 seconds", .timer(90, label: nil)), ("set a ten-minute timer", .timer(600, label: nil)), ("half hour timer", .timer(1800, label: nil)),
        ("remind me in 20 minutes to check the oven", .timer(1200, label: "check the oven")), ("cancel the timer", .cancelTimers), ("how much time is left on the timer", .timersLeft),
        ("take a screenshot", .screenshot(clipboard: false)), ("copy a screenshot to my clipboard", .screenshot(clipboard: true)), ("lock my screen", .lock), ("turn off the display", .displayOff), ("put the screen to sleep", .displayOff),
        ("Sleep.", .sleep), ("Put my Mac to sleep.", .sleep), ("put the computer to sleep now", .sleep), ("sleep my laptop", .sleep),
        ("keep my Mac awake for an hour", .awake(3600)), ("keep my Mac awake", .awake(nil)), ("let my mac sleep", .allowSleep), ("open Downloads", .folder("downloads")), ("open my documents folder", .folder("documents")),
        ("Scroll through it slowly.", .creep(down: true)), ("keep scrolling down this very, very slowly", .creep(down: true)), ("Okay, keep scrolling slowly.", .creep(down: true)), ("scroll up slowly", .creep(down: false)), ("a bit faster", .creepSpeed(1.6)),
        ("what's 18% of 64?", .answer("18% of 64 is 11.52.")), ("what's 12 times 7", .answer("That's 84.")), ("What is 1,200 divided by 8?", .answer("That's 150.")), ("2 plus 3 times 4", .answer("That's 14.")), ("what's a 20% tip on $45", .answer("20% of $45 is $9.")),
        ("what's 12 miles in kilometers", .answer("12 miles is 19.31 kilometers.")), ("how many ounces in a pound", .answer("1 pound is 16 ounces.")), ("72 degrees fahrenheit in celsius", .answer("72 degrees Fahrenheit is 22.22 degrees Celsius.")),
    ]
    // Reading pages out of sight, whole documents, remembered ways.
    check(WebReader.wants(["https://a.com | height, floors", "tallest tower in Tokyo"])?.map(\.url) == ["https://a.com", "https://www.google.com/search?q=tallest%20tower%20in%20Tokyo"], "read: addresses and plain searches")
    check(WebReader.wants(["file:///etc/passwd"]) == nil && WebReader.wants("") == nil && WebReader.wants(["https://a.com | height"])?.first?.find == ["height"], "read: only web addresses")
    check(WebReader.refusal("Website Not Allowed\n\u{201c}youtube.com\u{201d} is a restricted website.", address: "https://www.youtube.com/")?.contains("Screen Time") == true && WebReader.refusal("Our systems have detected unusual traffic from your computer network", address: "https://www.google.com/sorry/index")?.contains("human check") == true
          && WebReader.refusal(String(repeating: "An article about website not allowed pages. ", count: 40), address: "https://a.com") == nil, "read: blocked pages and human checks are said, not worked around")
    let longPage = String(repeating: "filler words here\n", count: 900) + "The height is 330 m\n" + String(repeating: "more filler\n", count: 900)
    check(WebReader.excerpt(longPage, find: ["height"]).contains("330 m") && WebReader.excerpt(longPage, find: ["height"]).count < 6000, "read: a long page is cut to the words looked for")
    check(WebReader.excerpt(longPage, find: ["tallest building height year"]).contains("330 m"), "read: a phrase that isn't there is looked for by its words")
    check(Agent.firstRead(#"{"actions":[{"read":["https://a.com","https://b.com"]}],"no"#)?.count == 2 && Agent.firstRead(#"{"actions":[{"read":["https://a.com","https://b"#) == nil && Agent.firstRead(#"{"actions":[{"open":"Notes"},{"read":["https://a.com"]}]"#) == nil, "read: starts once its addresses are complete, and only as the first action")
    check(OfficeFiles.csv([["a", "b,c"], ["say \"hi\"", 5]]) == "a,\"b,c\"\r\n\"say \"\"hi\"\"\",5\r\n", "sheet: quotes and commas")
    check(OfficeFiles.pptx([["title": "A & B", "points": ["x"]], ["title": "C", "points": ["1", "2"]]]).keys.filter { $0.hasPrefix("ppt/slides/slide") }.count == 2, "slides: one file per slide")
    let known = [Route(asked: "Open Antigravity and check my usage.", steps: ["a"], looks: 6, seconds: 32), Route(asked: "Find my battery cycles in settings", steps: ["b"], looks: 5, seconds: 17)]
    for (say, hit) in [("Check my usage on anti-gravity", "a"), ("Can you check my Antigravity usage?", "a"), ("Check my OpenRouter usage", ""), ("What's the weather in Boston", "")] { check((Routes.match(say, in: known)?.steps.first ?? "") == hit, "route: \"\(say)\" -> \(hit.isEmpty ? "none" : hit)") }
    check(Routes.distill([("Zen", "?click"), ("Antigravity", "{\"next\":\"Settings\"}"), ("Antigravity", "{\"next\":\"Usage\"}")]) == ["{\"open\":\"Antigravity\"}", "{\"next\":\"Settings\"}", "{\"next\":\"Usage\"}"], "route: only the way inside the last app")
    check(Routes.same("Can you check my Antigravity usage?", in: known)?.steps == ["a"] && Routes.same("Check my Antigravity usage and credits", in: known) == nil, "route: taken without the model only for the same request")
    check(Routes.same("weather in 5 days in Boston", in: [Route(asked: "weather in 3 days in Boston", steps: ["x"], looks: 2, seconds: 5)]) == nil, "route: other numbers are another request")
    var said = Route(asked: "x", steps: ["{\"open\":\"Notes\"}"], looks: 1, seconds: 1); said.say = "Opened \"Notes\"."
    let replay9 = Agent.review(Routes.reply(said), width: 100, height: 100)
    check(replay9.problem == nil && replay9.object["say"] as? String == "Opened \"Notes\"." && replay9.object["done"] as? Bool == true, "route: becomes a reply like the model's")
    check(Routes.lasting(["{\"read\":[\"https://a.com/top\"]}"]) && !Routes.lasting(["{\"read\":[\"https://a.com/2026-12-22\"]}"]) && !Routes.lasting(["{\"read\":[\"https://www.google.com/search?q=weather+December+22\"]}"]), "route: not kept with a date in it")
    check(Agent.ends(String(repeating: "a", count: 50) + "END", 20).hasSuffix("END") && Agent.ends("short", 20) == "short", "read: a long window keeps its newest lines")
    check(Agent.unfinished("Documents\nCalculating…\nTrash 42 GB") && !Agent.unfinished("Calculating the area of a circle takes one formula.\nDone"), "read: a window still working isn't read yet")
    check(Agent.screenWait("screen | min, hr") == ["min", "hr"] && Agent.screenWait("screen") == [] && Agent.screenWait(["https://a.com"]) == nil, "read: words to wait for on screen")
    check(Routes.distill([("Notes", "{\"open\":\"Notes\"}"), ("Notes", "?type"), ("Notes", "{\"next\":\"X\"}")]) == nil, "route: not when something was typed")
    check(Routes.page("https://openrouter.ai/settings/credits") != nil && Routes.page("https://a.com/login?x=1") == nil && Routes.page("https://a.com/?code=abc") == nil, "route: keeps plain addresses only")
    let two = StreamingActionParser.parseReply("{\"actions\":[],\"say\":\"They are {blue}.\"} {\"done\":true}")
    check(two?["done"] as? Bool == true && two?["say"] as? String == "They are {blue}.", "a reply in two objects is one reply")
    check(StreamingActionParser.parseReply("{\"actions\":[{\"press\":1}") == nil, "a reply cut off is not a reply")
    for (say, yes) in [("The accent color is Multicolor, and yes, it is in Dark mode.", true), ("Checking your screen resolution in Settings.", false), ("Do you want me to close Dictionary?", false), ("Let me look at that page first.", false), ("Terminal is idle at the prompt.", true)] { check(Agent.isAnswer(say) == yes, "an answer ends the task: \(say)") }
    for (say, yes) in [("Sort these by size", true), ("Close this pop-up", true), ("What do I have on my calendar this week?", false), ("How long does it take to drive to Boston?", false), ("Check my Antigravity usage", false)] { check(Routes.points(say) == yes, "remembered ways: \(say)") }
    check(!Routes.keeps("Sort these by size", ["{\"open\":\"Finder\"}", "{\"next\":\"Size\"}"]), "a way for what was on screen isn't kept")
    check(Hearing.agrees(prepared: nil, final: "Open the practice folder in here."), "prepared: no notes")
    check(Hearing.agrees(prepared: nil, final: "Go to the battery page and open it [speech note: also heard as \"go to the batter page\"]"), "prepared: another hearing of a long sentence")
    check(!Hearing.agrees(prepared: nil, final: "Goes then [speech note: also heard as \"go zen\"]"), "prepared: a few words heard two ways are asked again")
    check(!Hearing.agrees(prepared: nil, final: "Can you put it into gravity for me [speech note: sounds like the app Antigravity]"), "prepared: an app it may have meant is asked again")
    for (say, yes) in [("What color is this button?", true), ("Click the red one", true), ("Close this pop-up", false), ("Open the comments on the third story", false)] { check(Sight.wantsPicture(say) == yes, "picture first: \(say)") }
    check(Agent.asksToSee("{\"look\":true}", elements: [], frame: Frame(jpeg: Data(), pixelSize: CGSize(width: 1000, height: 650), screenSize: CGSize(width: 1000, height: 650), hash: 0, capturedAt: Date()), width: 1000, height: 1000), "asks for the picture")
    check(Agent.asksToSee("{\"actions\":[{\"click\":[500,500]}]}", elements: [UIElement(role: "button", label: "A", frame: CGRect(x: 0, y: 0, width: 50, height: 50))], frame: Frame(jpeg: Data(), pixelSize: CGSize(width: 1000, height: 650), screenSize: CGSize(width: 1000, height: 650), hash: 0, capturedAt: Date()), width: 1000, height: 1000), "a click where nothing is listed needs the picture")
    check(!Agent.asksToSee("{\"actions\":[{\"click\":[20,20]}]}", elements: [UIElement(role: "button", label: "A", frame: CGRect(x: 0, y: 0, width: 50, height: 50))], frame: Frame(jpeg: Data(), pixelSize: CGSize(width: 1000, height: 650), screenSize: CGSize(width: 1000, height: 650), hash: 0, capturedAt: Date()), width: 1000, height: 1000), "a click on a listed control doesn't")
    for (say, no) in [("Look up tomorrow's weather in Boston", true), ("Open Antigravity and check my usage", true), ("Click on the second link", false), ("What does this page say about prices", false), ("Close it", false), ("How long does it take to drive to Boston without tolls?", true), ("What do I have on my calendar this week?", true), ("Is there a new version of it out", false)] { check(Agent.needsNoScreen(say) == no, "first look: \"\(say)\" \(no ? "can skip" : "needs") the picture") }
    check(C.parse("What's my battery's cycle count and maximum capacity?") == .fact(.batteryHealth) && C.parse("check my battery health") == .fact(.batteryHealth) && C.parse("What's my battery at?") == .fact(.battery), "instant: battery health")
    // Misheard words never quit an app or send a draft.
    for (say, quit, send) in [("Goes then.", false, false), ("Okenzen.", false, false), ("Goes calculator.", false, false), ("Costa.", false, false), ("Close Zen", true, false), ("Quit Preview", true, false),
                              ("Okay, send it.", false, true), ("Yeah.", false, true), ("Text Sam I love you", false, true), ("Tell Alex I love him", false, true), ("I think it's a good idea", false, true),
                              ("Goes then. [speech note: also heard as close Zen, send]", false, false)] {
        check((Agent.unasked(["quit": "Zen"], label: nil, goal: [say]) == nil) == quit, "misheard: \"\(say)\" \(quit ? "may" : "must not") quit")
        check((Agent.unasked(["press": 3], label: "Send message", goal: [say]) == nil) == send, "misheard: \"\(say)\" \(send ? "may" : "must not") send")
    }
    let ago = { (s: Double) in Date().addingTimeInterval(-s) }
    for (say, before, secs, ok) in [("And dictionary.", "Close numbers.", 3.0, true), ("Yes, delete it.", "Closed calendar and uh text edit.", 20, true), ("Goes then.", "Close Safari.", 3, false), ("And dictionary.", "Close numbers.", 300, false), ("And dictionary.", "Open numbers.", 3, false)] {
        check((Agent.unasked(["quit": "X"], label: nil, goal: Agent.withLast([say], last: (before, ago(secs)))) == nil) == ok, "misheard: \"\(say)\" after \"\(before)\" \(ok ? "may" : "must not") quit")
    }
    let noted = "Check my anti-gravity usage. [speech note: also heard as \"Check my anti-gravity user.\"]"
    check(Routes.same(noted, in: [Route(asked: "Open Antigravity and check my usage.", steps: ["a"], looks: 4, seconds: 13)]) != nil, "route: found for a spoken request with a speech note")
    check(!Routes.keeps("Uh delete it.", ["{\"open\":\"Numbers\"}", "{\"next\":\"Delete\"}"]) && !Routes.keeps("Remove my old draft notes", ["{\"next\":\"Delete\"}"]) && Routes.keeps("Check Antigravity usage", ["{\"next\":\"Settings\"}"]), "route: nothing that deletes is kept")
    for (say, f) in [("Check my anti-gravity usage.", SystemCommand.Fact.usage), ("Can you check my Antigravity usage?", .usage), ("What are my usage limits on anti-gravity", .usage), ("In anti-gravity, can you check how much usage I have left?", .usage), ("How much usage do I have left on Antigravity", .usage),
                     ("Open anti gravity and check my usage.", .usageOpen), ("Go back to anti-gravity and check my usage.", .usageOpen), ("Check my usage.", .usageHere), ("Can you check my usage?", .usageHere), ("Check how much usage I have left.", .usageHere)] {
        let got = C.parse(say); check(got == .fact(f), "usage: \"\(say)\" (\(got.map { "\($0)" } ?? "nil"))")
    }
    for say in ["Can you check my Claude usage and see how much I have left?", "What are my usage statistics for Claude and Antigravity looking like?", "Check my OpenRouter usage", "How long until I burn my usage in Antigravity"] { let got = C.parse(say); check(got == nil, "usage: \"\(say)\" goes to the model (\(got.map { "\($0)" } ?? ""))") }
    let raw9 = "Gemini Models\tWeekly Limit Remaining\t33%\t2026-12-25T16:50:39Z\nGemini Models\tFive Hour Limit Remaining\t95%\t2026-12-22T09:05:08Z\nClaude and GPT models\tFive Hour Limit Remaining\t100%\t\n"
    let said9 = SystemControls.usageWords(raw9, now: ISO8601DateFormatter().date(from: "2026-12-22T04:30:00Z")!, zone: TimeZone(identifier: "America/New_York")!)
    check(said9 == "Gemini: 95% of the five-hour limit left (resets at 4:05 AM), 33% of the weekly limit left (resets Friday at 11 AM). Claude and GPT: 100% of the five-hour limit left.", "usage: said plainly (\(said9 ?? "nil"))")
    check(Agent.unasked(["press": 3], label: "Sender: Alex", goal: ["Okenzen"]) == nil, "misheard: only a send button counts")
    check(Agent.unasked(["quit": "Zen"], label: nil, goal: ["Install the update I downloaded, then bring everything back to how it was before"]) == nil, "misheard: long requests are left to the model")
    let eiffel = URL(string: "https://en.wikipedia.org/wiki/Eiffel_Tower")!
    check(Agent.stayed(from: "http://127.0.0.1/songs", now: "http://127.0.0.1/songs", wanted: eiffel), "open: the old page still showing is noticed")
    check(!Agent.stayed(from: "http://127.0.0.1/songs", now: "", wanted: eiffel) && !Agent.stayed(from: nil, now: "x", wanted: eiffel), "open: a new tab or an unknown address isn't a failure")
    check(!Agent.stayed(from: "https://en.wikipedia.org/wiki/Eiffel_Tower", now: "https://en.wikipedia.org/wiki/Eiffel_Tower", wanted: eiffel), "open: the same page again isn't a failure")
    for (t, c) in want { let got = C.parse(t); check(got == c, "instant: \"\(t)\" (\(got.map { "\($0)" } ?? "nil"))") }
    for t in ["play a song by Drake", "Open Spotify and play a song by Drake", "what's the volume of a sphere with radius 3", "turn on the lights", "what's on my calendar today", "share my screen", "open the screen recording",
              "move this email to the trash", "put this in a new note", "what's the time in Tokyo", "next", "skip", "send the screenshot to Mom", "set a timer on my phone", "remind me tomorrow to call mom", "make this paragraph shorter",
              "go to my laptop screen", "search for brightness in settings", "make the text bigger", "turn it into a list", "skip the intro", "pause the video and tell me what it says", "Scroll down.", "open Music", "what's 2 of the best restaurants here",
              "move the file to downloads", "use dark mode colors in the slide", "switch to Zen", "put Zen away", "close the timer tab", "how many people are in this chat", "Can you scroll through the comments?", "back", "copy", "what is this song about", "click on the first video"] {
        let got = C.parse(t); check(got == nil, "instant: \"\(t)\" goes to the model (\(got.map { "\($0)" } ?? ""))")
    }
    check(QuickCommand.parseAll("Great. Now close mission control.") == [.system(.missionControl(false))], "instant: small talk first")
    check(QuickCommand.parseAll("Pause the music and dim the screen.") == [.system(.media(.pause)), .system(.level(.brightness, .by(-12)))], "instant: two at once")
    check(QuickCommand.parseAll("Open Zen, and turn the volume down to 20%") == [.openApp("zen"), .system(.level(.volume, .set(20)))], "instant: mixed with opening an app")
    check(QuickCommand.parseAll("turn down the volume and send Mom a message") == nil, "instant: a real task goes to the model whole")
    let list = [("MacBook Pro Speakers", true, false, false), ("Kausthub’s AirPods", false, true, false), ("LF27T35", false, false, true)].map { (name: $0.0, builtIn: $0.1, wireless: $0.2, display: $0.3) }
    check(SystemControls.pick("speakers", from: list) == 0 && SystemControls.pick("airpods", from: list) == 1 && SystemControls.pick("headphones", from: list) == 1 && SystemControls.pick("monitor speakers", from: list) == 2 && SystemControls.pick("headphones", from: [list[0]]) == nil, "instant: which sound device")
    let a = CGRect(x: 0, y: 30, width: 1000, height: 800)
    let screen9 = CGRect(x: 46, y: 1119, width: 1800, height: 1130)
    func low(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGFloat { SystemControls.stretched(CGRect(x: x, y: y, width: w, height: h), in: screen9).height }
    check(low(46, 1119, 1800, 1056) == 1130 && low(946, 1119, 900, 1056) == 1130, "dock gap: full and half windows reach the bottom")
    check(low(46, 1119, 1800, 1130) == 1130 && low(300, 1119, 900, 1056) == 1056 && low(46, 1119, 1800, 565) == 565 && low(46, 1300, 1800, 800) == 800, "dock gap: other windows keep their size")
    check(SystemControls.rect(.right, in: a, size: .zero) == CGRect(x: 500, y: 30, width: 500, height: 800) && SystemControls.rect(.center, in: a, size: CGSize(width: 400, height: 2000)) == CGRect(x: 300, y: 30, width: 400, height: 800), "instant: window places")
    check(Agent.problem(["system": "volume 25%"], width: 10, height: 10) == nil && Agent.problem(["system": "make coffee"], width: 10, height: 10) != nil, "instant: the model can use them too")
}

// Quitting the app that was meant, and nothing else.
do {
    check(QuickCommand.parseAll("Close Find My on my laptop screen.") == [.quit("find my", exact: true)], "quit: the screen doesn't matter")
    check(QuickCommand.parseAll("Also close Finder and quit Spotify.") == [.quit("finder", exact: true), .quit("spotify", exact: false)], "quit: two in one request (\(String(describing: QuickCommand.parseAll("Also close Finder and quit Spotify."))))")
    check(Agent.refusedKey("cmd+q") != nil && Agent.refusedKey("option+right") != nil && Agent.refusedKey("alt+left") != nil, "keys that hit the wrong thing are refused")
    check(Agent.refusedKey("cmd+w") == nil && Agent.refusedKey("shift+option+right") == nil && Agent.refusedKey("cmd+right") == nil && Agent.refusedKey("q") == nil && Agent.refusedKey("ctrl+cmd+q") == nil, "other keys are fine")
    check(Agent.problem(["quit": "Find My"], width: 10, height: 10) == nil && Agent.problem(["quit": ""], width: 10, height: 10) != nil && Agent.problem(["select": ["a", 2]], width: 10, height: 10) == nil, "quit and select actions")
}

// Waking by name.
do {
    for t in ["Daedalus", "Daedalus.", "Hey Daedalus.", "Heydaedalus.", "Daydaedalus", "Ddalus", "DeeDilus", "Dee-da-lus", "Day da lus.", "\"Daedalus\"", "Wake up, Daedalus.", "Daedalus, wake up."] { check(WakeWord.called(t) == "", "wake: \(t) (\(WakeWord.called(t) ?? "nil"))") }
    check(WakeWord.called("Daedalus, pause the music.") == "pause the music." && WakeWord.called("Hey Daedalus open Zen") == "open Zen", "wake: with a request")
    for t in ["", "That was a good day.", "Dallas is nice.", "The deadline is today.", "Dad loves us.", "Did Alice call?", "Day to day sales.", "I read about the myth of Daedalus yesterday and it was great.", "Details.", "It's a dead lead.", "Doodles."] { check(WakeWord.called(t) == nil, "wake: not for \(t) (\(WakeWord.called(t) ?? ""))") }
    for t in ["Go to sleep.", "You can go to sleep", "How much sleep did I get?", "Search for sleep music", "Play sleep sounds", "Sleep in 20 minutes", "Don't let my Mac sleep", "Let my Mac sleep", "Set a sleep timer", "Open sleep settings", "I need to sleep"] {
        check(SystemCommand.parse(t) != .sleep, "doesn't put the Mac to sleep: \(t)")
    }
    for t in ["Dock this window to the left", "Hide the dock", "Open dock settings", "Open my doc", "New doc", "Docs", "Add Zen to the dock", "What's in my dock?", "Duck", "Doctor"] {
        check(SystemCommand.parse(t) != .fixDock, "doesn't reset the Dock: \(t)")
    }
    check(WakeWord.isDismissal("Go to sleep.") && !WakeWord.isDismissal("Sleep.") && !WakeWord.isDismissal("Put my Mac to sleep."), "going to sleep: Daedalus or the Mac")
    for t in ["Dismissed.", "dismissed", "Daedalus, dismissed.", "Dismissed, Daedalus.", "You’re dismissed.", "Your dismissed.", "Okay, dismissed.", "Thank you, you're dismissed.", "You are dismissed.", "You're dismissed", "Okay, you are dismissed.", "Daedalus, you are dismissed.", "You are dismissed, Daedalus.", "Go to sleep."] { check(WakeWord.isDismissal(t), "dismiss: \(t)") }
    for t in ["The case was dismissed.", "Dismiss the popup.", "Dismiss.", "She dismissed it.", "Class dismissed early today", "Search for dismissed lawsuits", "When are you dismissed from class?", "Let my Mac go to sleep.", ""] { check(!WakeWord.isDismissal(t), "dismiss: not for \(t)") }
}

// Deciding whether a turn is you. Scores from a real session: you over music 0.22-0.39, "open Spotify" 0.45, the Mac's own sound under 0.2.
do {
    let old = VoicePrint.threshold; VoicePrint.threshold = 0.46; defer { VoicePrint.threshold = old }
    check(VoicePrint.accepts(0.45, share: nil, known: false), "voice: just under the line still counts")
    check(VoicePrint.accepts(0.22, share: 0.5, known: false), "voice: you talking over the Mac's sound")
    check(!VoicePrint.accepts(0.19, share: 0.01, known: true) && !VoicePrint.accepts(0.17, share: 0.5, known: true), "voice: the Mac's own sound is ignored")
    check(!VoicePrint.accepts(0.31, share: nil, known: false) && VoicePrint.accepts(0.31, share: nil, known: true), "voice: unsure only passes for plain commands")
    check(QuickCommand.isKnown("Pause the music.") && QuickCommand.isKnown("Stop.") && QuickCommand.isKnown("Open Spotify.") && !QuickCommand.isKnown("It's a very basic problem.") && !QuickCommand.isKnown(""), "voice: plain commands")
    let loud = (0..<16000).map { 0.1 * sin(Float($0) * 0.3) }, quiet = [Float](repeating: 0, count: 16000)
    check((15000...18000).contains(VoicePrint.voiced(quiet + loud + quiet).count), "voice: pauses are cut out")
    let brief = (0..<6400).map { 0.1 * sin(Float($0) * 0.3) }   // 0.4 s word ("Next") with 0.5 s pre-roll + 0.8 s silence
    let cue = [Float](repeating: 0, count: 8000) + brief + [Float](repeating: 0, count: 12800)
    check(Double(cue.count) / 16000 > VoicePrint.minSeconds && Double(VoicePrint.voiced(cue).count) / 16000 < VoicePrint.minSeconds, "voice: short cue stays under minSeconds once silence is cut")
}

// Echo removal: noise played by the Mac reaches the mic late, quieter and smeared; a voice (tone) on top must survive.
do {
    var seed: UInt32 = 7
    func noise() -> Float { seed = seed &* 1664525 &+ 1013904223; return (Float(seed >> 8) / Float(1 << 24) - 0.5) * 0.4 }
    let total = 16000 * 6
    let ref = (0..<total).map { _ in noise() }
    let tone = (0..<total).map { $0 >= 16000 * 4 ? 0.03 * sin(Float($0) * 0.2) : 0 }
    let mic = (0..<total).map { i in tone[i] + (i >= 1200 ? 0.4 * ref[i - 900] + 0.2 * ref[i - 1000] - 0.1 * ref[i - 1200] : 0) }
    let er = EchoRemover(); var out: [Float] = []
    for i in stride(from: 0, to: total, by: 1600) {
        er.playing(Array(ref[i..<(i + 1600)]), at: 100 + Double(i) / 16000)
        out += er.clean(Array(mic[i..<(i + 1600)]), at: 100 + Double(i) / 16000)
    }
    func rms(_ x: ArraySlice<Float>) -> Float { sqrt(x.reduce(0) { $0 + $1 * $1 } / Float(x.count)) }
    let r = 48000..<62000, v = 66000..<80000
    check(rms(out[r]) < rms(mic[r]) * 0.05, "echo: the Mac's sound is removed (\(rms(mic[r])) -> \(rms(out[r])))")
    check(abs(rms(out[v]) - rms(tone[v])) < rms(tone[v]) * 0.35, "echo: your voice is kept (\(rms(tone[v])) -> \(rms(out[v])))")
    let rest = er.pause()
    check(out.count + rest.count >= total - 1 && out.count + rest.count <= total + 1, "echo: no mic audio is lost")
}

// Words finished while Parakeet is still loading wait for it; a failed or stuck load doesn't hold them up.
do {
    let failed = ParakeetLoad(), t = Date()
    DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { failed.finish(nil) }
    check(failed.wait() == nil && Date().timeIntervalSince(t) < 1, "parakeet: a failed load hands over to the backup at once")
    let t2 = Date()
    check(ParakeetLoad().wait(0.3) == nil && Date().timeIntervalSince(t2) < 1, "parakeet: a stuck load is given up on")
    if Parakeet.installed {
        let load = ParakeetLoad()
        DispatchQueue.global().async { load.finish(try? Parakeet()) }
        check(load.wait(10) != nil, "parakeet: words wait for the load")
    }
}

// Parakeet: hotword collection & zero hallucinations on silence and room noise.
do {
    let hw = Parakeet.defaultHotwords()
    let lower = hw.map { $0.lowercased() }
    check(Set(lower).contains("daedalus") && Set(lower).contains("mission control"), "parakeet: defaultHotwords includes core terms")
    check(hw.count == Set(lower).count, "parakeet: defaultHotwords are deduped")
    if Parakeet.installed, let p = try? Parakeet() {
        check(p.transcribe([Float](repeating: 0, count: 32000)).isEmpty, "parakeet: 2s silence produces empty transcript")
        for (idx, rms) in ([0.002, 0.005, 0.010] as [Float]).enumerated() {
            var s: UInt64 = UInt64(idx + 1)
            let raw = (0..<32000).map { _ -> Float in
                s = s &* 6364136223846793005 &+ 1442695040888963407
                return Float(Int32(truncatingIfNeeded: s >> 32)) / Float(Int32.max)
            }
            let cur = sqrt(raw.reduce(0) { $0 + $1 * $1 } / Float(raw.count))
            let noise = raw.map { $0 * (rms / cur) }
            let out = p.transcribe(noise)
            check(out.isEmpty, "parakeet: 2s noise (rms \(rms)) produces empty transcript (got \(String(reflecting: out)))")
        }
    }
}

// Coding agents working through Daedalus (Control.swift): what they must be sure of first, and what a watch reports.
do {
    let unsure = { (a: [String: Any], l: String?, r: String?, b: String?) in ControlServer.needsSure(a, label: l, role: r, bundle: b) != nil }
    for l in ["Send", "Delete", "Move to Trash", "Buy Now", "Place Order", "Submit", "Post", "Don't Save", "Book", "Confirm", "Sign up"] { check(unsure(["press": 1], l, "button", nil), "control: \(l) needs sure") }
    for l in ["Save", "New Note", "Next week", "Back", "Sender", "Search"] { check(!unsure(["press": 1], l, "button", nil), "control: \(l) doesn't") }
    check(unsure(["key": "return"], nil, nil, "com.apple.MobileSMS") && unsure(["key": "Enter"], nil, nil, "com.automattic.beeper.desktop"), "control: return in a chat sends")
    check(!unsure(["key": "return"], nil, nil, "com.apple.TextEdit") && !unsure(["key": "return"], nil, nil, nil), "control: return elsewhere is fine")
    check(unsure(["key": "cmd+return"], nil, nil, nil) && unsure(["key": "Cmd + Shift + D"], nil, nil, nil), "control: shortcuts that send")
    check(unsure(["key": "cmd+delete"], nil, nil, nil) && unsure(["key": "cmd+option+backspace"], nil, nil, nil), "control: shortcuts that delete")
    check(!unsure(["key": "cmd+s"], nil, nil, nil) && !unsure(["key": "backspace"], nil, nil, nil), "control: ordinary keys")
    let person = { (l: String?, r: String?, b: String, w: String) in ControlServer.onlyThePerson(label: l, role: r, bundle: b, window: w) != nil }
    check(person("Allow", "button", "com.apple.UserNotificationCenter", "") && person("Don’t Allow", "button", "com.apple.UserNotificationCenter", "") && person(nil, nil, "com.apple.SecurityAgent", ""), "control: never answers permission prompts")
    check(person("Allow once", "button", "com.anthropic.claudefordesktop", "Claude") && !person("New session", "button", "com.anthropic.claudefordesktop", "Claude"), "control: never approves for Claude")
    check(person("Daedalus", "switch", "com.apple.systempreferences", "Accessibility") && person("Firewall", "switch", "com.apple.systempreferences", "Firewall"), "control: never changes security settings")
    check(!person("Dark", "option", "com.apple.systempreferences", "Appearance") && !person("Accessibility", "row", "com.apple.systempreferences", "Accessibility"), "control: other settings are fine")
    var a = ControlServer.Snapshot(), b = ControlServer.Snapshot()
    a.apps = ["Finder", "Notes"]; b.apps = ["Finder", "Mail"]; a.front = "Finder"; b.front = "Mail"
    a.windows = [1: "Finder — A", 2: "Notes — B"]; b.windows = [1: "Finder — C", 3: "Mail — Inbox"]
    a.files = ["/x": 1, "/y": 1]; b.files = ["/x": 2, "/z": 1]; b.clipboard = 1; b.notes = ["Hi"]
    let h = ControlServer.happened(from: a, to: b).map { "\($0.0): \($0.1)" }
    check(h == ["app: Mail opened", "app: Notes quit", "app: Mail is in front", "window: renamed: Finder — C", "window: shown: Mail — Inbox", "window: gone: Notes — B",
                "clipboard: changed", "notification: Hi", "file: changed: /x", "file: new: /z", "file: gone: /y"], "control: what a watch reports: \(h)")
    check(ControlServer.happened(from: b, to: b).isEmpty, "control: nothing happened")
}

do {   // Scrolling: exact distances, never past the pane, and finding words without the model
    let g = Scroll.gesture(-250)
    check(g.map(\.delta) == [-100, -100, -50, 0] && g.map(\.phase) == [1, 2, 2, 4] && Scroll.gesture(0).isEmpty, "scroll: a trackpad gesture of exactly that far, negative is down")
    check(Scroll.clamp(-1000, pane: 500) == -400 && Scroll.clamp(1000, pane: 500) == 400 && Scroll.clamp(-150, pane: 500) == -150, "scroll: never more than most of the pane")
    check(Scroll.spoken(-5, pane: 800) == -200 && Scroll.spoken(-10, pane: 800) == -520 && Scroll.spoken(20, pane: 800) == 640, "scroll: spoken amounts follow the pane")
    var picture = [UInt8](repeating: 0, count: 480 * 300)
    let screen = CGRect(x: 0, y: 0, width: 960, height: 600), side = CGRect(x: 0, y: 40, width: 200, height: 400)
    let was = Scroll.crop(picture, width: 480, to: side, display: screen, skipped: 0)
    for y in 0..<300 { for x in 200..<480 { picture[y * 480 + x] = 255 } }
    check(!was.isEmpty && !Scroll.moved(was, Scroll.crop(picture, width: 480, to: side, display: screen, skipped: 0)), "scroll: changes outside the pane aren't movement")
    for x in 0..<80 { picture[100 * 480 + x] = 255 }
    check(Scroll.moved(was, Scroll.crop(picture, width: 480, to: side, display: screen, skipped: 0)) && Scroll.moved([], []), "scroll: changes inside are, and no picture counts as moved")
    let pane = CGRect(x: 0, y: 100, width: 1000, height: 600)
    func text(_ role: String, _ label: String, x: CGFloat = 400, y: CGFloat) -> Scroll.Text { Scroll.Text(role: role, label: label, frame: CGRect(x: x, y: y, width: 100, height: 20)) }
    let page = [text("link", "Speed", x: 0, y: 200), text("link", "Speed", y: 150), text("text", "Speed and latency of every model we have measured so far this year", y: 300), text("text", "Speed", y: 2000)]
    check(Scroll.find("speed", in: page, pane: pane, near: 500)?.frame.minY == 2000, "scroll: the heading further down beats links and prose")
    check(Scroll.find("al", in: [text("text", "Calendar", y: 200)], pane: pane, near: 500) == nil, "scroll: short words only as whole words")
    final class List: @unchecked Sendable {   // rows 50 high; `lazy` lists only what shows, as Find My does
        var offset: CGFloat = 0, moves: [Int] = []
        let names: [String], lazy: Bool
        init(_ n: Int, lazy: Bool, offset: CGFloat = 0) { names = (0..<n).map { "Person \($0)." }; self.lazy = lazy; self.offset = offset }
        func look() -> [Scroll.Text] {
            names.enumerated().map { Scroll.Text(role: "text", label: $1, frame: CGRect(x: 100, y: 100 + CGFloat($0) * 50 - offset, width: 200, height: 30)) }
                .filter { !lazy || ($0.frame.maxY > 100 && $0.frame.minY < 700) }
        }
        func scroll(_ p: Int) -> Bool {
            moves.append(p); let was = offset
            offset = min(max(0, offset - CGFloat(p)), CGFloat(names.count) * 50 - 600)
            return offset != was
        }
    }
    func seek(_ words: String, _ l: List) -> Scroll.Sought {
        let done = DispatchSemaphore(value: 0); nonisolated(unsafe) var r = Scroll.Sought.gaveUp
        Task.detached { r = await Scroll.seek(words, pane: pane, near: 200, look: { l.look() }, scroll: { l.scroll($0) }); done.signal() }
        done.wait(); return r
    }
    func found(_ r: Scroll.Sought, _ scrolled: Bool) -> Bool { if case .found(let f, let s) = r { return s == scrolled && Scroll.shows(f, in: pane) }; return false }
    let top = List(60, lazy: true)
    check(found(seek("Person 3.", top), false) && top.moves.isEmpty, "scroll: what's on screen isn't scrolled for")
    let web = List(60, lazy: false)
    check(found(seek("Person 40.", web), true) && web.moves.allSatisfy { $0 < 0 && $0 >= -480 }, "scroll: straight down to a known position")
    let low = List(60, lazy: true)
    check(found(seek("Person 40.", low), true) && low.moves.allSatisfy { $0 < 0 }, "scroll: a pane at a time through a list that only lists what shows")
    let above = List(60, lazy: true, offset: 2400)
    check(found(seek("Person 2.", above), true) && above.moves.contains { $0 > 0 }, "scroll: after the bottom it looks upwards")
    check(seek("Nobody", List(30, lazy: true)) == .missing, "scroll: both ends without it is missing")
    check(seek("Person", List(0, lazy: true)) == .unreadable, "scroll: no readable text says so")
    check(Agent.problem(["scroll": [10, 10, "Speed"] as [Any]], width: 100, height: 100) == nil && Agent.problem(["scroll": [10, 10, -8]], width: 100, height: 100) == nil
          && Agent.problem(["scroll": [10, 10]], width: 100, height: 100) != nil && Agent.scrollWords([10, 10, "-8"] as [Any]) == nil, "scroll: words or a number")
    check(["Scroll down a little bit.", "Scroll down just a little bit.", "Can you scroll a tiny bit down?"].allSatisfy { QuickCommand.parse($0) == .scroll(-5) }
          && QuickCommand.parse("scroll up a little") == .scroll(5) && QuickCommand.parse("scroll down a little in the sidebar") == nil, "scroll: a little, however it's said")
}

// Looking further before saying it isn't there (sentences from real requests).
do {
    for say in ["It doesn't list an end date—only that your Claude Duet credit resets Monday at 2:00 PM.", "No, it doesn't mention January 8 anywhere on the Usage page", "I don't see a Reports folder at the top level of Downloads.",
        "There's no forecast shown, but at your current pace you'd hit 100% around Sunday.", "I couldn’t find Altitude's menu bar icon.", "The chat doesn't say which bill.", "I can't see the exact token count for this session."] { check(Thorough.missing(say), "not found: \(say)") }
    for say in ["Your 2x holiday usage in Claude ends on January 3.", "Opened Messages.", "It's 72 degrees and sunny.", "The $500 weekly credit runs until January 8. It doesn't roll over.", "Dark mode isn't on.", "There's no meeting today.", "I didn't send it."] { check(!Thorough.missing(say), "an answer: \(say)") }
    check(Thorough.offersToLook("I don't see it at the top level. Should I look inside the subfolders, like Work?") && Thorough.offersToLook("Do you want me to open the Speed chart to check?"), "offers to look")
    check(!Thorough.offersToLook("Want me to send it?") && !Thorough.offersToLook("Should I delete these three files?") && !Thorough.offersToLook("Which icon opens its settings?"), "other questions stay questions")
    let ask = "How long is this Claude duet credit going to be there?", no = "It doesn't list an end date, only that it resets Monday."
    let left = Thorough.Unread(closed: ["This week", "Holiday usage", "Claude Duet credit"], hidden: ["Auto-reload off"])
    let first = Thorough.push(say: no, request: ask, unread: left, offered: [], times: 0) ?? ""
    check(first.contains("more inside: \"Claude Duet credit\", \"This week\"") && first.contains("Auto-reload off"), "sent back with the closest row first, and what was out of view")
    check(Thorough.push(say: no, request: ask, unread: Thorough.Unread(), offered: [], times: 0) != nil, "sent back once even when nothing is known to be left")
    check(Thorough.push(say: no, request: ask, unread: Thorough.Unread(closed: left.closed), offered: Set(left.closed), times: 1) == nil, "not sent back twice for the same rows")
    check(Thorough.push(say: no, request: ask, unread: Thorough.Unread(closed: ["Credit details"]), offered: Set(left.closed), times: 1) != nil && Thorough.push(say: no, request: ask, unread: Thorough.Unread(closed: ["Credit details"]), offered: [], times: 3) == nil, "again for a new row about it, three times at most")
    check(Thorough.push(say: "There's no meeting today.", request: "Do I have a meeting today?", unread: Thorough.Unread(closed: ["Other calendars"]), offered: [], times: 0) == nil, "a plain no stands when nothing about it is unread")
    check(Thorough.push(say: "It ends January 8.", request: ask, unread: left, offered: [], times: 0) == nil, "an answer goes straight out")
    let yes = kCFBooleanTrue!, shut = kCFBooleanFalse!, null = NSNull()
    check(UIElements.closed("button", expanded: shut, value: null) && !UIElements.closed("button", expanded: yes, value: null) && !UIElements.closed("button", expanded: null, value: null) && !UIElements.closed("popup", expanded: shut, value: null), "closed: rows that fold out, not dropdowns")
    if case .one(let e, _) = PlanAhead.pick("Claude Duet credit", in: [UIElement(role: "button", label: "Claude Duet credit = \"closed\"", frame: CGRect(x: 0, y: 0, width: 90, height: 20))], known: []) { check(e.role == "button", "closed: found by its name") } else { check(false, "closed: found by its name") }
}

// The drawn cursor: the body is at the target at once, the rear corner catches up, and it ends as the plain shape.
do {
    let t0 = Date(timeIntervalSinceReferenceDate: 0), to = CGPoint(x: 400, y: 300)
    let rest = CursorWarp(at: to).corners(at: t0)
    var w = CursorWarp(at: CGPoint(x: 100, y: 100)); w.move(to: to, now: t0)
    func gap(_ p: [CGPoint], _ i: Int) -> Double { hypot(p[i].x - rest[i].x, p[i].y - rest[i].y) }
    let early = w.corners(at: t0.addingTimeInterval(0.03)), late = w.corners(at: t0.addingTimeInterval(0.09))
    check(gap(early, 0) > 100 && gap(early, 1) < 20 && gap(early, 3) < 20, "cursor: the body is there at once, the tip trails (\(early))")
    check(gap(late, 0) < gap(early, 0) / 3 && w.corners(at: t0.addingTimeInterval(0.15)) == rest && !w.moving(at: t0.addingTimeInterval(0.15)), "cursor: the tip catches up and it's the plain shape again")
    let before = w.corners(at: t0.addingTimeInterval(0.03))[0]
    w.move(to: CGPoint(x: 500, y: 380), now: t0.addingTimeInterval(0.03))
    let after = w.corners(at: t0.addingTimeInterval(0.03))[0]
    check(hypot(before.x - after.x, before.y - after.y) < 15, "cursor: a move that interrupts another goes on from what is drawn")
    let d = InputDriver(); d.dryRun = true
    let began = Date(); await d.move(to: CGPoint(x: 10, y: 10)); await d.move(to: CGPoint(x: 900, y: 700))
    check(Date().timeIntervalSince(began) < 0.02, "cursor: a move takes no time")
}

print("\(passed) passed, \(failures) failed")
exit(failures == 0 ? 0 : 1)
