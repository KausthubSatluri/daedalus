import AppKit
import AVFoundation
import CCatch
import CSherpa
import CWhisper
import Foundation

// MARK: - Speech to text (whisper.cpp, English-only model, in-process, Metal)

public final class Whisper: @unchecked Sendable {
    /// One loaded model. Exit keeps a strong list of these, so it also waits for a model another thread is freeing right now.
    private final class Loaded: @unchecked Sendable {
        private var ctx: OpaquePointer?   // nil once freed
        private let lock = NSLock()
        init(_ c: OpaquePointer) { ctx = c }
        func use<T>(_ f: (OpaquePointer?) -> T) -> T { lock.withLock { f(ctx) } }
        /// Frees the model, after any transcription (or freeing) in progress.
        func close() { lock.withLock { if let c = ctx { whisper_free(c); ctx = nil } } }
    }
    private let model: Loaded

    // whisper.cpp's Metal cleanup aborts ("quit unexpectedly") if the process exits before every model is freed, so exit
    // frees them first. Registered after the first load: exit handlers run newest first.
    // Not weak references: those are already nil while the last owner, often an audio block on another thread, is still freeing.
    nonisolated(unsafe) private static var loaded: [Loaded] = []
    private static let loadedLock = NSLock()
    private static let closeAtExit: Void = { atexit { Whisper.loadedLock.withLock { Whisper.loaded }.forEach { $0.close() } } }()

    public init(model: URL, gpu: Bool? = nil) throws {
        let gpu = gpu ?? (ProcessInfo.processInfo.environment["ALTITUDE_STT_GPU"].map { $0 == "1" } ?? WhisperModel.appleSilicon)   // Metal: 3-4x faster than the CPU on every model, same memory
        whisper_log_set({ _, _, _ in }, nil)  // keep stderr quiet
        var cp = whisper_context_default_params()
        cp.use_gpu = gpu
        cp.flash_attn = true
        guard let c = whisper_init_from_file_with_params(model.path, cp) else {
            throw ProviderError(message: "the speech model \(model.lastPathComponent) is missing or damaged. Reinstall Daedalus, or put it in \(Paths.models.path)")
        }
        let m = Loaded(c)
        self.model = m
        _ = Self.closeAtExit
        Self.loadedLock.withLock { Self.loaded.append(m) }
    }
    deinit {
        model.close()
        let m = model
        Self.loadedLock.withLock { Self.loaded.removeAll { $0 === m } }   // only once it's really freed
    }

    /// 16 kHz mono float samples in, text out. `draft`: faster and a little less exact, for the live transcript only.
    /// The final text always re-reads the whole utterance with beam search; nothing acts on a draft.
    public func transcribe(_ samples: [Float], draft: Bool = false, prompt: String? = nil) -> String {
        model.use { ctx in ctx.map { Self.transcribe($0, samples, draft: draft, prompt: prompt) } ?? "" }
    }

    private static func transcribe(_ ctx: OpaquePointer, _ samples: [Float], draft: Bool, prompt: String?) -> String {
        // Drafts look at the last 28 s (one Whisper window); the final pass reads everything, window by window.
        let samples = draft ? Array(samples.suffix(16000 * 28)) : samples
        var p = whisper_full_default_params(draft ? WHISPER_SAMPLING_GREEDY : WHISPER_SAMPLING_BEAM_SEARCH)
        if !draft { p.beam_search.beam_size = 5 }
        p.n_threads = Int32(min(4, ProcessInfo.processInfo.activeProcessorCount))
        p.no_timestamps = true
        p.single_segment = draft
        p.no_context = true
        p.suppress_blank = true
        // Drafts encode only as much of Whisper's 30 s window as the utterance needs (50 frames per second, plus margin):
        // about 3x faster, but it misses some words, so the final text always uses the full window.
        if draft {
            p.audio_ctx = Int32(min(1500, (samples.count * 50 / 16000 + 256) / 64 * 64))   // +5 s: less margin repeats words
        }
        p.print_progress = false; p.print_realtime = false; p.print_special = false; p.print_timestamps = false
        let rc: Int32 = "en".withCString { lang in
            (prompt ?? Self.style).withCString { prompt in
                p.language = lang
                if !draft { p.initial_prompt = prompt }   // a punctuated example keeps commas and full stops in the final text
                return samples.withUnsafeBufferPointer { whisper_full(ctx, p, $0.baseAddress, Int32($0.count)) }
            }
        }
        guard rc == 0 else { return "" }
        var text = ""
        for i in 0..<whisper_full_n_segments(ctx) { text += String(cString: whisper_full_get_segment_text(ctx, i)) }
        return draft ? Self.collapseRepeats(Self.clean(text)) : Self.clean(text)
    }

    /// Drafts of a growing clip sometimes loop ("No wait. No wait. No wait."): show each sentence once in a row.
    public static func collapseRepeats(_ s: String) -> String {
        var out: [String] = []
        s.enumerateSubstrings(in: s.startIndex..., options: .bySentences) { sub, _, _, _ in
            guard let t = sub?.trimmingCharacters(in: .whitespaces), !t.isEmpty else { return }
            if out.last?.lowercased() != t.lowercased() { out.append(t) }
        }
        return out.isEmpty ? s : out.joined(separator: " ")
    }

    static let style = "Open Safari, then search for pancake recipes. In Notes, make the first line bold."

    public static func clean(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        // Whisper's non-speech hallucinations on silence/noise.
        for junk in ["[BLANK_AUDIO]", "(silence)", "[ Silence ]", "[Music]", "(music)", "[MUSIC]", "(wind blowing)"] { t = t.replacingOccurrences(of: junk, with: "") }
        t = t.trimmingCharacters(in: .whitespacesAndNewlines)
        return ["you", "thank you.", "thanks for watching!", "."].contains(t.lowercased()) ? "" : t
    }

    /// A model you downloaded wins; otherwise the base.en model bundled in Daedalus.app.
    public static func modelURL(_ name: String) -> URL {
        let local = Paths.models.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: local.path) { return local }
        return Bundle.main.url(forResource: "ggml-base.en-q5_1", withExtension: "bin") ?? local
    }
}

/// The Whisper models Daedalus offers (whisper.cpp ggml files, downloaded on demand from Hugging Face).
public struct WhisperModel: Identifiable, Hashable, Sendable {
    public let id: String          // file name
    public let name: String
    public let megabytes: Int
    public let note: String

    public static let all: [WhisperModel] = [
        .init(id: "ggml-base.en-q5_1.bin", name: "Base (English)", megabytes: 57, note: "Fastest. Built in."),
        .init(id: "ggml-small.en-q5_1.bin", name: "Small (English)", megabytes: 181, note: "Fast and more accurate."),
        .init(id: "ggml-medium.en-q5_0.bin", name: "Medium (English)", megabytes: 514, note: "Accurate, slower on older Macs."),
        .init(id: "ggml-large-v3-turbo-q5_0.bin", name: "Large v3 Turbo", megabytes: 547, note: "Near-large accuracy, fast on the GPU."),
        .init(id: "ggml-large-v3-q5_0.bin", name: "Large v3", megabytes: 1031, note: "Most accurate, slowest."),
    ]
    public static let bundled = all[0]

    public var url: URL { URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/\(id)")! }
    public var file: URL { Paths.models.appendingPathComponent(id) }
    public var installed: Bool { self == Self.bundled || FileManager.default.fileExists(atPath: file.path) }


    public static var ramGB: Int { Int(ProcessInfo.processInfo.physicalMemory >> 30) }
    public static var chip: String {
        var size = 0; sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
        var buf = [CChar](repeating: 0, count: max(1, size)); sysctlbyname("machdep.cpu.brand_string", &buf, &size, nil, 0)
        return String(cString: buf)
    }
    public static var appleSilicon: Bool { chip.hasPrefix("Apple") }

    /// Picked from the chip and memory. Measured on an M4 (GPU) for a 3-7 s command: base 0.07 s, small 0.2-0.3 s,
    /// Turbo about 1 s. So Turbo needs 16 GB and a chip newer than the plain M1; everything else gets small (Intel: base).
    public static func recommended(chip: String = chip, ramGB: Int = ramGB) -> WhisperModel {
        guard chip.hasPrefix("Apple") else { return ramGB >= 16 ? all[1] : all[0] }
        return ramGB >= 16 && chip != "Apple M1" ? all[3] : all[1]
    }

    /// "" means "Recommended". Falls back to the best model already on disk while the chosen one downloads.
    public static func resolve(_ setting: String) -> WhisperModel {
        let want = all.first { $0.id == setting } ?? recommended()
        if want.installed { return want }
        return all.filter(\.installed).last { $0.megabytes <= want.megabytes } ?? bundled
    }
}

/// Downloads a file with progress (0...1) and moves it into place only when complete.
public enum Download {
    public static func fetch(_ url: URL, to dest: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tmp: URL = try await withCheckedThrowingContinuation { c in
            let task = URLSession.shared.downloadTask(with: url) { file, response, error in
                if let error { c.resume(throwing: error); return }
                guard let file, (response as? HTTPURLResponse)?.statusCode == 200 else {
                    c.resume(throwing: ProviderError(message: "download failed (HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0))")); return
                }
                // The system deletes `file` when this handler returns: keep it.
                let keep = dest.deletingLastPathComponent().appendingPathComponent(".\(dest.lastPathComponent).part")
                try? FileManager.default.removeItem(at: keep)
                do { try FileManager.default.moveItem(at: file, to: keep); c.resume(returning: keep) } catch { c.resume(throwing: error) }
            }
            task.resume()
            DispatchQueue.global(qos: .utility).async {
                while task.state == .running { progress(task.progress.fractionCompleted); usleep(250_000) }
            }
        }
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: tmp, to: dest)
        progress(1)
    }
}

/// Microphone capture with a simple energy VAD. One turn is everything you say until a generous pause
/// (`silence`, longer when your words so far sound unfinished), or until you press send. Only then is the whole
/// recording transcribed and delivered: short pauses, "um"s and mid-sentence corrections never start anything.
public final class Listener: @unchecked Sendable {
    public var onText: (@Sendable (String) -> Void)?
    /// What you've said so far in the current turn, updated about once a second while you talk. Display only.
    public var onPartial: (@Sendable (String) -> Void)?
    fileprivate var pausedAt = ""
    /// The words so far, 0.2-0.3 s into a pause that may be the end of the turn, with the hearing before that one.
    public var onPause: (@Sendable (String, String) -> Void)?
    public var onLevel: (@Sendable (Float) -> Void)?
    public var onSpeaking: (@Sendable (Bool) -> Void)?
    public private(set) var muted = false
    /// Local SkyDive: 0.8 s (was 1.6 s). Words that trail off still get `trailingExtra` more, so a mid-sentence
    /// "and"/"um" pause doesn't cut you off.
    public static let defaultSilence = 0.8
    public static let trailingExtra = 1.2
    public var silence = Listener.defaultSilence
    public static let maxTurn = 16000 * 90   // samples: a safety cap, far past any spoken instruction

    private var engine: AVAudioEngine?
    private let whisper: Whisper
    private let queue = DispatchQueue(label: "altitude.stt")
    private let partialQueue = DispatchQueue(label: "altitude.stt.partial", qos: .userInitiated)
    private var partialBusy = false
    private var partialAt = 0
    private var lastDraft = ""
    /// The last live hearing of this turn: up to which sample, and where its last word ended.
    private var drafted: (text: String, through: Int, wordsEnd: Int?)?
    /// The one before it, when it said something else.
    private var otherDraft = ""
    private var utterance = 0
    private let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
    private var segment: [Float] = []
    private var speaking = false
    private var quietSamples = 0
    private var noiseFloor: Float = 0.004
    public private(set) var running = false

    /// Seconds of quiet that end a turn. Words that trail off ("and", "um", a comma) get `trailingExtra` more.
    /// So does a long sentence, a little: people stop for breath in those, and they were sent off in halves.
    public static func endOfTurn(after draft: String, base: Double) -> Double {
        unfinished(draft) ? base + trailingExtra : draft.split(separator: " ").count >= 10 ? base + 0.4 : base
    }

    static let trailing: Set<String> = ["um", "uh", "er", "erm", "hmm", "like", "and", "or", "but", "so", "then", "to", "the", "a", "an",
                                        "of", "with", "for", "in", "on", "at", "my", "your", "is", "because", "that", "which", "also",
                                        "plus", "into", "from", "wait", "no", "actually", "i", "it's", "let's",
                                        "be", "if", "when", "where", "while", "could", "would", "should", "very", "than", "as"]
    public static func unfinished(_ text: String) -> Bool {
        let t = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasSuffix(",") || t.hasSuffix("...") || t.hasSuffix("…") || t.hasSuffix("-") { return true }
        let last = t.split(whereSeparator: { !$0.isLetter && $0 != "'" }).last.map(String.init) ?? ""
        return trailing.contains(last)
    }

    /// Local SkyDive: Apple's on-device recognizer, fed while you talk (see AppleSpeech.swift). When set, it
    /// provides the live and final text; Whisper is only the fallback if it returns nothing.
    public var live: LiveTranscriber? {
        didSet {
            live?.onPartial = { [weak self] t in
                guard let self else { return }
                self.queue.async {
                    guard self.speaking else { return }
                    self.lastDraft = t
                    self.onPartial?(t)
                }
            }
        }
    }

    /// Local SkyDive: Parakeet, when loaded, transcribes the turn (and the live drafts) instead of Whisper.
    public var parakeet: Parakeet?
    public var parakeetLoad: ParakeetLoad?
    /// For finished words; live drafts don't wait.
    private var best: Parakeet? { parakeet ?? parakeetLoad?.wait() }
    /// Asleep: Parakeet will be loaded on waking, so a request said with the name is left to it.
    public var parakeetComing = false
    /// What Parakeet hears after the name, nil if it can't be had or didn't catch the name.
    private func best(in audio: [Float]) -> String? {
        guard let said = best.flatMap({ WakeWord.called($0.transcribe(audio)) }), !said.isEmpty else { return nil }
        return said
    }

    /// Only your voice: with a voice check and your enrolled voice set, audio that isn't you (a video, music,
    /// other people) is dropped before it's transcribed.
    public var voice: VoicePrint?
    public var profile: [Float]?
    /// Voice setup: while set, each finished turn's audio goes here instead of being transcribed and sent.
    public var onEnroll: (@Sendable ([Float]) -> Void)?
    /// Asleep: while set, the only thing listened for is the wake word. Called with whatever was said after it.
    /// Nothing else is kept, shown or sent.
    public var onWake: (@Sendable (String) -> Void)?
    /// After waking mid-sentence: what followed the name ("Daedalus, pause the music").
    public var onRequest: (@Sendable (String) -> Void)?
    /// The last live hearing of the words `onText` is about to deliver.
    public var onHearing: (@Sendable (String) -> Void)?
    private var justWoken = false
    private var calledAt = 0
    /// A turn dropped because it wasn't your voice (similarity), for the log.
    public var onIgnored: (@Sendable (Float) -> Void)?
    /// Every finished turn's match, and how much of it came from the room (while the Mac plays something), for the log.
    public var onJudged: (@Sendable (Float, Float?) -> Void)?
    private var heardYou = false
    private var misses = 0
    private var checkedAt = 0
    static let window = 24000   // 1.5 s of audio per in-turn voice check
    static let hop = 12000      // checked every 0.75 s

    public init(whisper: Whisper) { self.whisper = whisper }

    public static func requestPermission(_ done: @escaping @Sendable (Bool) -> Void) {
        AVCaptureDevice.requestAccess(for: .audio, completionHandler: done)
    }

    /// Opens the microphone. `keepTrying`: if it isn't ready, no error; it's tried again until it is.
    public func start(keepTrying: Bool = false) throws {
        guard !running else { return }
        if paused { running = true } else { do { try open(); running = true } catch {
            close()
            guard keepTrying else { throw error }
            running = true; failed(error)
        } }
        if wakes.isEmpty {   // the engine can say it's running after a sleep and hear nothing
            let center = NSWorkspace.shared.notificationCenter
            wakes = [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification].map {
                center.addObserver(forName: $0, object: nil, queue: .main) { [weak self] _ in
                    for s in [2.0, 10] { DispatchQueue.main.asyncAfter(deadline: .now() + s) { self?.reopenIfDeaf() } }
                }
            }
        }
    }

    /// Always a new engine: one made before the Mac slept can keep the old microphone's format, and then the tap raises an Objective-C exception,
    /// which Swift can't catch: it ended the app after nearly every sleep. The same happens without an input device.
    private func open() throws {
        guard AVCaptureDevice.default(for: .audio) != nil else { throw ProviderError(message: "no microphone found. Connect one, or click Daedalus to type") }
        let unavailable = ProviderError(message: "the microphone isn't available. Click Daedalus to type")
        var problem: Error?
        let raised = CatchException {
            opening?()
            let new = AVAudioEngine(); engine = new
            let input = new.inputNode, fmt = input.outputFormat(forBus: 0), target = self.target
            guard fmt.sampleRate > 0, fmt.channelCount > 0, let converter = AVAudioConverter(from: fmt, to: target) else { problem = unavailable; return }
            input.installTap(onBus: 0, bufferSize: 1600, format: fmt) { [weak self] buf, when in self?.ingest(buf, when, converter) }
            new.prepare()
            do { try new.start() } catch { problem = error }
        }
        if let raised { throw ProviderError(message: "the microphone couldn't be opened (\(raised.reason ?? raised.name.rawValue))") }
        if let problem { throw problem }
        changes = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            // AirPods connected, the Mac woke up...: macOS stops the engine, and a listener that only waits would stay deaf
            self?.reopen(after: 0.5) { $0.engine?.isRunning != true }
        }
    }

    private func close() {
        if let changes { NotificationCenter.default.removeObserver(changes) }; changes = nil
        if let engine { _ = CatchException { engine.inputNode.removeTap(onBus: 0); engine.stop() } }
        engine = nil
    }

    private var changes: NSObjectProtocol?
    private var wakes: [NSObjectProtocol] = []
    deinit {
        if let changes { NotificationCenter.default.removeObserver(changes) }
        for w in wakes { NSWorkspace.shared.notificationCenter.removeObserver(w) }
    }
    /// Called each time just before the microphone is opened, where a raised exception is caught (tests).
    public var opening: (() -> Void)?

    private var again: DispatchWorkItem?
    private var failures = 0
    private func reopen(after s: Double, if needed: @escaping (Listener) -> Bool = { _ in true }) {
        again?.cancel()
        let w = DispatchWorkItem { [weak self] in if let self, needed(self) { self.reopen() } }
        again = w; DispatchQueue.main.asyncAfter(deadline: .now() + s, execute: w)
    }

    /// Opens the microphone again after the sound hardware changed, and goes on trying until that works.
    public func reopen() {
        guard running, !paused else { return }
        again?.cancel(); close(); queue.async { self.reset() }
        do { try open(); failures = 0; onRestart?(nil) } catch { close(); failed(error) }
    }
    private func failed(_ error: Error) {
        failures += 1
        if failures == 1 { onRestart?(error.localizedDescription) }   // the log gets the first one, not every try
        reopen(after: min(5, 0.5 * pow(2, Double(failures - 1))))
    }
    /// Closed while the Mac sleeps: nothing is heard, and nothing opens it, until `resume`.
    public private(set) var paused = false
    public func pause() {
        guard !paused else { return }
        paused = true; again?.cancel(); failures = 0
        close(); queue.async { self.reset() }
    }
    public func resume() { guard paused else { return }; paused = false; reopen() }
    private func reopenIfDeaf() {
        guard running, engine != nil, Date().timeIntervalSince(heardLock.withLock { heardAt }) > 1 else { return }
        reopen()
    }
    /// When the microphone last delivered anything, silence included.
    private var heardAt = Date.distantPast
    private let heardLock = NSLock()
    /// The microphone was opened again (nil), or couldn't be and is being tried again (why).
    public var onRestart: (@Sendable (String?) -> Void)?

    public func stop() {
        guard running else { return }
        again?.cancel(); failures = 0
        close()
        running = false
        queue.async { self.reset() }
    }

    /// Audio from somewhere other than the microphone (16 kHz mono), through the same voice detection and transcription.
    public func feed(_ samples: [Float]) { queue.async { self.process(samples) } }

    /// A microphone recording with its clock time, with whatever `playing` was given removed (tests).
    public func feed(_ samples: [Float], at t: Double) { queue.async { self.process(self.echoOn ? self.echo.clean(samples, at: t) : samples) } }
    public func drain() { queue.sync {} }
    /// Runs something once the current turn is over (tests).
    public func drainLater(_ f: @escaping @Sendable () -> Void) { queue.async { if self.justWoken { self.queue.asyncAfter(deadline: .now() + 0.002) { self.drainLater(f) } } else { f() } } }

    public func setMuted(_ m: Bool) { muted = m; if m { queue.async { self.reset() } } }

    /// Ends your turn now (the send button or Return) instead of waiting for the pause.
    public func finish() { queue.async { if self.speaking { self.endTurn() } } }

    /// Throws away what you've said this turn (Esc): nothing is sent.
    public func discard() { queue.async { if self.speaking { self.reset(); self.onSpeaking?(false) } } }

    private func reset() { segment = []; heardYou = false; misses = 0; checkedAt = 0; justWoken = false; calledAt = 0; speaking = false; quietSamples = 0; partialAt = 0; lastDraft = ""; drafted = nil; otherDraft = ""; pausedAt = ""; utterance += 1; live?.cancel() }

    fileprivate func dropNotYou(_ sim: Float, keep: [Float]) {
        reset(); onSpeaking?(false); onIgnored?(sim)
        segment = keep
    }

    fileprivate func endTurn() {
        let audio = segment
        if let enroll = onEnroll { reset(); onSpeaking?(false); live?.cancel(); if audio.count > 16000 { enroll(audio) }; return }
        if let wake = onWake {
            reset(); onSpeaking?(false)
            guard audio.count > 16000 * 4 / 10, let rest = calledIn(audio, whole: true) else { return }
            guard !rest.isEmpty, parakeetComing, let request = onRequest else { wake(rest); return }
            // The name and the request in one quick breath: waking starts Parakeet loading, and it hears the request again.
            wake("")
            partialQueue.async {
                for _ in 0..<50 where self.queue.sync(execute: { self.parakeet == nil && self.parakeetLoad == nil }) { Thread.sleep(forTimeInterval: 0.02) }
                let better = self.queue.sync { self.best(in: audio) }
                request(better ?? rest)
            }
            return
        }
        if justWoken {   // it woke while you were still talking: the rest of that breath is your request, if any
            let draft = lastDraft
            reset(); onSpeaking?(false)
            // The better model if it caught the name; the small one is only for the name.
            if let rest = best.flatMap({ WakeWord.called($0.transcribe(audio)) }) ?? WakeWord.called(whisper.transcribe(audio, prompt: WakeWord.hint)), !rest.isEmpty {
                onHearing?(WakeWord.called(draft) ?? draft); onRequest?(rest)
            }
            return
        }
        // The whole turn is judged at once: far more reliable than any single 1.5 s piece.
        // Measure voiced speech only — `audio` includes ~1.3 s of pre-roll and trailing silence, which made single-word cues fail the voice check.
        var unsure: Float?
        let voiced = VoicePrint.voiced(audio)
        if let vp = voice, let p = profile, Double(voiced.count) / 16000 >= VoicePrint.minSeconds, let e = vp.embed(voiced) {
            let sim = VoicePrint.similarity(e, p), share = echoOn ? echo.roomShare(last: audio.count) : nil
            onJudged?(sim, share)
            if !VoicePrint.accepts(sim, share: share, known: false) {
                guard VoicePrint.accepts(sim, share: share, known: true) else { reset(); onSpeaking?(false); onIgnored?(sim); return }
                unsure = sim   // only if the words turn out to be a plain command
            }
        }
        // Apple's recognizer has been transcribing all along: collecting its text takes ~0.1 s.
        var text = live?.finish(timeout: 1.5) ?? ""
        // The last live hearing already covers everything up to the pause, so it's the final text too; the one before is the second opinion.
        let heard = drafted.flatMap { d in live == nil && parakeet != nil && d.wordsEnd != nil && audio.count - d.through <= 6400 ? d.text : nil }
        let draft = heard == nil ? lastDraft : otherDraft
        if text.isEmpty, let heard { text = heard }
        reset()
        onSpeaking?(false)
        guard audio.count > 16000 * 3 / 10 else { return }
        if text.isEmpty { text = best?.transcribe(audio) ?? whisper.transcribe(audio) }   // no live recognizer, or it heard nothing
        // The final pass sometimes hears nothing at all in words the draft had: those requests vanished without a trace.
        if text.isEmpty { text = draft }
        if let unsure, !QuickCommand.isKnown(text), !WakeWord.isDismissal(text) { onIgnored?(unsure); return }
        if !text.isEmpty { onHearing?(draft); onText?(text) }
    }

    /// A mic buffer as 16 kHz mono.
    public static func convert(_ buf: AVAudioPCMBuffer, with converter: AVAudioConverter, to target: AVAudioFormat) -> [Float]? {
        let cap = AVAudioFrameCount(Double(buf.frameLength) * 16000 / buf.format.sampleRate) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: cap) else { return nil }
        var fed = false
        converter.convert(to: out, error: nil) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true; status.pointee = .haveData; return buf
        }
        guard let ch = out.floatChannelData?[0] else { return nil }
        return Array(UnsafeBufferPointer(start: ch, count: Int(out.frameLength)))
    }

    private func ingest(_ buf: AVAudioPCMBuffer, _ when: AVAudioTime, _ converter: AVAudioConverter) {
        heardLock.withLock { heardAt = Date() }
        guard let samples = Self.convert(buf, with: converter, to: target) else { return }
        let t = AVAudioTime.seconds(forHostTime: when.hostTime)
        queue.async { self.process(self.echoOn ? self.echo.clean(samples, at: t) : samples) }
    }

    /// While set, the Mac's own sound is subtracted from the mic.
    private var echoOn = false
    private let echo = EchoRemover()
    public func removeEcho(_ on: Bool) {
        queue.async {
            guard on != self.echoOn else { return }
            self.echoOn = on
            if !on { let rest = self.echo.pause(); if self.running { self.process(rest) } }
        }
    }
    /// What the Mac is playing right now (16 kHz mono) and the clock time of its first sample.
    public func playing(_ samples: [Float], at t: Double) { queue.async { if self.echoOn { self.echo.playing(samples, at: t) } } }

    func process(_ samples: [Float]) {
        guard !muted, !samples.isEmpty else { return }
        let rms = sqrt(samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count))
        onLevel?(min(1, rms * 12))
        let threshold = max(0.012, noiseFloor * 3.5)
        if rms > threshold {
            if !speaking {
                speaking = true; onSpeaking?(true)
                if onWake == nil { live?.begin(); live?.append(segment) }   // segment holds the ~0.5 s pre-roll
            }
            quietSamples = 0
        } else {
            // During a turn the floor only goes down: soft words counted as noise raised it until the rest of the sentence was "silence".
            if !speaking || rms < noiseFloor { noiseFloor = noiseFloor * 0.97 + rms * 0.03 }
            if speaking { quietSamples += samples.count }
        }
        if speaking {
            segment += samples
            // The last hearing already reached into this silence: no need for another to know the words so far.
            if quietSamples >= 3200, onWake == nil, let d = drafted, d.through >= segment.count - quietSamples { pause(d.text) }
            if onWake == nil { live?.append(samples) }
            if onWake != nil, hearName() { return }
            if checkVoice() { return }
            if Double(quietSamples) / 16000 >= Self.endOfTurn(after: lastDraft, base: silence) || segment.count > Self.maxTurn {
                if stillTalking() { return }
                endTurn()
            }
            // Or it never gets quiet (a fan, traffic) but no words have come for that long.
            else if wordsOver() { endTurn() }
            // First draft after 1.2 s: shorter clips make Whisper repeat itself ("open my, open my").
            else if live == nil, onWake == nil, !partialBusy, segment.count >= 19200,
                    segment.count - partialAt >= 16000 * 7 / 10 || (quietSamples >= 3200 && partialAt < segment.count - quietSamples) {
                // Live transcript: re-read the turn so far off the capture queue; a stale result is dropped. It also
                // tells the end-of-turn check whether your words so far trail off. So there's always one just after you stop:
                // an older one missed the last word ("some slowdowns in").
                startDraft()
            }
        } else {
            // Keep ~0.5 s of pre-roll so the first syllable isn't clipped.
            segment = Array((segment + samples).suffix(8000))
        }
    }
}

extension Listener {
    fileprivate func startDraft() {
        guard !partialBusy else { return }
        partialBusy = true; partialAt = segment.count
        let audio = segment, id = utterance
        partialQueue.async {
            let heard: (text: String, wordsEnd: Int?) = self.parakeet?.hear(audio) ?? (self.whisper.transcribe(audio, draft: true), nil)
            self.queue.async {
                self.partialBusy = false
                guard id == self.utterance else { return }
                if let d = self.drafted?.text, !d.isEmpty, Hearing.plain(d) != Hearing.plain(heard.text) { self.otherDraft = d }
                self.drafted = (heard.text, audio.count, heard.wordsEnd)
                guard !heard.text.isEmpty else { return }
                self.lastDraft = heard.text
                self.onPartial?(heard.text)
                if let end = heard.wordsEnd, audio.count - end >= 2400 { self.pause(heard.text) }
            }
        }
    }

    /// Tells once per wording that a pause has begun.
    fileprivate func pause(_ text: String) {
        guard !text.isEmpty, text != pausedAt, !Self.unfinished(text) else { return }
        pausedAt = text; onPause?(text, otherDraft)
    }

    /// The speech model hears no more words although the room isn't quiet, or never heard any.
    fileprivate func wordsOver() -> Bool {
        guard parakeet != nil, live == nil, onWake == nil, onEnroll == nil, !justWoken, let d = drafted, segment.count - d.through <= 6400 else { return false }
        guard let end = d.wordsEnd else { return d.text.isEmpty && d.through > 16000 * 4 }
        return Double(d.through - end) / 16000 >= Self.endOfTurn(after: d.text, base: silence) + 0.2
    }

    /// It's been quiet long enough to end the turn, but quiet only means not loud: soft words at the end of a sentence counted as silence
    /// and were cut off. So the speech model says when the last word was, and the pause is measured from there. True: keep listening.
    fileprivate func stillTalking() -> Bool {
        guard parakeet != nil, live == nil, onWake == nil, onEnroll == nil, !justWoken, segment.count >= 19200, segment.count <= Self.maxTurn else { return false }
        // A hearing from before the pause says nothing about it: get a new one (~0.1 s), but don't wait for it forever.
        guard let d = drafted, segment.count - d.through <= 6400 else {
            startDraft()
            return Double(quietSamples) / 16000 < Self.endOfTurn(after: lastDraft, base: silence) + 1
        }
        guard let end = d.wordsEnd else { return false }
        quietSamples = min(quietSamples, max(0, segment.count - end))
        return Double(quietSamples) / 16000 < Self.endOfTurn(after: d.text, base: silence)
    }

    /// What was said after the name, "" for just the name, nil if it wasn't called (or not by you).
    fileprivate func calledIn(_ audio: [Float], whole: Bool) -> String? {
        // The name is at the start: a long speech needs no more than that to rule it out.
        let start = audio.count > 16000 * 6 ? Array(audio.prefix(16000 * 4)) : audio
        guard var rest = WakeWord.called(whisper.transcribe(start, prompt: WakeWord.hint)) else { return nil }
        // Expecting the name makes Whisper hear it in similar words: listen again without the hint, and let clear ones win.
        let plain = whisper.transcribe(start, prompt: "")
        guard !WakeWord.soundsOrdinary(plain), whole || WakeWord.couldBe(plain) else { return nil }
        if start.count < audio.count { rest = WakeWord.called(whisper.transcribe(audio, prompt: WakeWord.hint)) ?? rest }
        // A short name says little about whose voice it is: only refuse one that clearly isn't yours.
        if let vp = voice, let p = profile, let e = vp.embed(VoicePrint.voiced(audio)) {
            let sim = VoicePrint.similarity(e, p)
            onJudged?(sim, nil)
            if sim < VoicePrint.reject { if whole { onIgnored?(sim) }; return nil }
        }
        return rest
    }

    /// Asleep, while you're still talking: wakes as soon as the name is out instead of after the pause. Checked every 0.2 s in
    /// the first 2.5 s of a turn. True if it woke.
    fileprivate func hearName() -> Bool {
        let preroll = 8000
        guard segment.count >= preroll + 8000, segment.count <= preroll + 40000, segment.count - calledAt >= 3200 else { return false }
        calledAt = segment.count
        guard calledIn(segment, whole: false) != nil, let wake = onWake else { return false }
        onWake = nil; justWoken = true
        wake("")
        return true
    }

    /// Checks the latest 1.5 s of a turn against your voice, only to end what would never end on its own (a video keeps
    /// playing): clearly not you → drop it; you, then clearly not you → your turn is over. Anything in between is
    /// left for the check of the whole turn, so a sentence is never cut in two by one weak moment. True if it acted.
    fileprivate func checkVoice() -> Bool {
        guard onEnroll == nil, let vp = voice, let p = profile, segment.count >= Self.window, segment.count - checkedAt >= Self.hop else { return false }
        checkedAt = segment.count
        let voiced = VoicePrint.voiced(Array(segment.suffix(Self.window)))
        guard voiced.count >= 12800, let e = vp.embed(voiced) else { return false }   // under 0.8 s of voice says little
        let sim = VoicePrint.similarity(e, p)
        if sim >= VoicePrint.threshold { heardYou = true }
        if heardYou {
            misses = sim < VoicePrint.reject ? misses + 1 : 0
            guard misses >= 2 else { return false }
            segment = Array(segment.dropLast(Self.hop * 2)); endTurn()   // without the part that wasn't you
            return true
        }
        // Not sure for a long while: a TV or someone else, close enough to keep passing as "maybe".
        guard sim < VoicePrint.reject || segment.count > 16000 * 8 else { return false }
        dropNotYou(sim, keep: Array(segment.suffix(8000)))   // keep 0.5 s: you may have just started talking over it
        return true
    }
}

// MARK: - Text to speech (Kokoro via sherpa-onnx, in-process)

public final class Kokoro: @unchecked Sendable {
    private let tts: OpaquePointer
    public let sampleRate: Int

    public init(dir: URL = Kokoro.defaultDir,
                threads: Int32 = Int32(ProcessInfo.processInfo.environment["ALTITUDE_TTS_THREADS"] ?? "") ?? 4,
                provider: String = ProcessInfo.processInfo.environment["ALTITUDE_TTS_PROVIDER"] ?? "cpu") throws {
        let path = { (p: String) -> UnsafeMutablePointer<CChar>? in
            let url = dir.appendingPathComponent(p)
            return FileManager.default.fileExists(atPath: url.path) ? strdup(url.path) : nil   // lexicon/dict are optional
        }
        let owned = [path("model.int8.onnx"), path("voices.bin"), path("tokens.txt"), path("espeak-ng-data"),
                     path("dict"), path("lexicon-us-en.txt"), strdup(provider), strdup("en-us")]
        defer { owned.forEach { free($0) } }
        guard Kokoro.runtimeAvailable else { throw ProviderError(message: "speech runtime unavailable on this Mac") }
        guard owned[0] != nil, owned[1] != nil, owned[2] != nil else { throw ProviderError(message: "Kokoro model missing in \(dir.path)") }
        var cfg = SherpaOnnxOfflineTtsConfig()
        cfg.model.kokoro.model = UnsafePointer(owned[0]); cfg.model.kokoro.voices = UnsafePointer(owned[1])
        cfg.model.kokoro.tokens = UnsafePointer(owned[2]); cfg.model.kokoro.data_dir = UnsafePointer(owned[3])
        cfg.model.kokoro.dict_dir = UnsafePointer(owned[4]); cfg.model.kokoro.lexicon = UnsafePointer(owned[5])
        if owned[5] != nil { cfg.model.kokoro.lang = UnsafePointer(owned[7]) }
        cfg.model.kokoro.length_scale = 1.0
        cfg.model.num_threads = threads
        cfg.model.provider = UnsafePointer(owned[6])
        cfg.max_num_sentences = 1
        guard let t = SherpaOnnxCreateOfflineTts(&cfg) else { throw ProviderError(message: "could not load Kokoro from \(dir.path)") }
        tts = t
        sampleRate = Int(SherpaOnnxOfflineTtsSampleRate(t))
    }

    public static var installed: Bool { FileManager.default.fileExists(atPath: defaultDir.appendingPathComponent("model.int8.onnx").path) }

    /// Downloads and unpacks Kokoro (sherpa-onnx release, int8, 28 English voices) into `defaultDir`.
    public static func download(from url: URL = URL(string: "https://github.com/k2-fsa/sherpa-onnx/releases/download/tts-models/kokoro-int8-multi-lang-v1_0.tar.bz2")!,
                                progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws {
        let parent = defaultDir.deletingLastPathComponent()
        let tmp = parent.appendingPathComponent("kokoro.tar.bz2")
        try await Download.fetch(url, to: tmp) { progress($0 * 0.95) }   // unpacking is the last 5 %
        defer { try? FileManager.default.removeItem(at: tmp) }
        let staging = parent.appendingPathComponent("kokoro-download")
        try? FileManager.default.removeItem(at: staging)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-xjf", tmp.path, "-C", staging.path, "--strip-components", "1"]
        try tar.run(); tar.waitUntilExit()
        guard tar.terminationStatus == 0, FileManager.default.fileExists(atPath: staging.appendingPathComponent("model.int8.onnx").path) else {
            try? FileManager.default.removeItem(at: staging); throw ProviderError(message: "could not unpack the voice")
        }
        try? FileManager.default.removeItem(at: defaultDir)
        try FileManager.default.moveItem(at: staging, to: defaultDir)
    }

    /// English voices in the installed voice pack, by speaker id. v1.0 (current download) has 28; v1.1 (Daedalus 1.0) has 3.
    public static func englishVoices(dir: URL = defaultDir) -> [(id: Int32, name: String)] {
        let size = (try? FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent("voices.bin").path)[.size] as? Int) ?? 0
        if size / (510 * 256 * 4) == 103 { return [(0, "Maple"), (1, "Sol"), (2, "Vale (British)")] }
        let names = ["Alloy", "Aoede", "Bella", "Heart", "Jessica", "Kore", "Nicole", "Nova", "River", "Sarah", "Sky",
                     "Adam", "Echo", "Eric", "Fenrir", "Liam", "Michael", "Onyx", "Puck", "Santa",
                     "Alice (British)", "Emma (British)", "Isabella (British)", "Lily (British)",
                     "Daniel (British)", "Fable (British)", "George (British)", "Lewis (British)"]
        return names.enumerated().map { (Int32($0.offset), $0.element) }
    }

    /// The chosen voice if the installed pack has it as an English voice, else the pack's first one.
    public static func voice(_ wanted: Int32) -> Int32 {
        let list = englishVoices()
        return list.contains { $0.id == wanted } ? wanted : list.first?.id ?? 0
    }

    public static var defaultDir: URL {
        if let d = ProcessInfo.processInfo.environment["ALTITUDE_TTS_DIR"] { return URL(fileURLWithPath: d) }
        return Paths.models.appendingPathComponent("kokoro")
    }
    deinit { SherpaOnnxDestroyOfflineTts(tts) }

    /// The sherpa/onnxruntime dylibs are weak-linked; this is false if dyld couldn't load them.
    public static let runtimeAvailable = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "SherpaOnnxCreateOfflineTts") != nil

    public func synthesize(_ text: String, voice: Int32 = 0, speed: Float = 1.1) -> [Float] {
        guard let audio = SherpaOnnxOfflineTtsGenerate(tts, text, voice, speed) else { return [] }
        defer { SherpaOnnxDestroyOfflineTtsGeneratedAudio(audio) }
        return Array(UnsafeBufferPointer(start: audio.pointee.samples, count: Int(audio.pointee.n)))
    }
}

/// Speaks status updates without ever blocking the caller. While one line is being synthesized, newer lines
/// replace older queued ones, so speech never lags far behind what the agent is doing.
public final class Speaker: @unchecked Sendable {
    public var voice: Int32 = 0
    public var speed: Float = 1.15
    public var enabled = true
    public var onLatency: (@Sendable (Double) -> Void)?
    public var onError: (@Sendable (String) -> Void)?
    private var loadError: String?

    private let queue = DispatchQueue(label: "altitude.tts", qos: .userInitiated)
    private let lock = NSLock()
    private var pending: (String, Date)?
    private var busy = false
    private var kokoro: Kokoro?
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var format: AVAudioFormat?
    private var lastUse = Date()
    private var epoch = 0   // bumped by stop() and by each new line, so sentences of an older line are dropped

    public init() {}

    public func say(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard enabled, !t.isEmpty, Kokoro.installed else { return }   // not downloaded yet: replies are only shown
        let start: Bool = lock.withLock { pending = (t, Date()); epoch += 1; if busy { return false }; busy = true; return true }
        if start { queue.async { self.drain() } }
    }

    public func stop() {
        lock.withLock { pending = nil; epoch += 1 }
        player.stop()
    }

    /// Releases the TTS model (~150 MB).
    public func unload() { queue.async { self.kokoro = nil } }

    public func warm() { queue.async { _ = self.loadIfNeeded() } }

    private func loadIfNeeded() -> Kokoro? {
        if kokoro == nil {
            do { kokoro = try Kokoro() } catch { loadError = "\(error)" }
        }
        return kokoro
    }

    private func drain() {
        while true {
            guard let (text, asked, line) = lock.withLock({ () -> (String, Date, Int)? in
                guard let p = pending else { busy = false; return nil }
                pending = nil; return (p.0, p.1, epoch)
            }) else { return }
            guard let k = loadIfNeeded() else { lock.withLock { busy = false }; onError?(loadError ?? "speech unavailable"); return }
            // Sentence by sentence: the first one plays while the rest are synthesized.
            for (i, sentence) in Self.sentences(text).enumerated() {
                guard lock.withLock({ epoch == line }) else { break }
                let samples = k.synthesize(sentence, voice: Kokoro.voice(voice), speed: speed)
                guard lock.withLock({ epoch == line }) else { break }
                play(samples, rate: k.sampleRate, replace: i == 0)
                if i == 0 { onLatency?(Date().timeIntervalSince(asked)) }
            }
            lastUse = Date()
        }
    }

    static func sentences(_ text: String) -> [String] {
        var out: [String] = []
        text.enumerateSubstrings(in: text.startIndex..., options: .bySentences) { s, _, _, _ in
            if let s = s?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty { out.append(s) }
        }
        return out.isEmpty ? [text] : out
    }

    private func play(_ samples: [Float], rate: Int, replace: Bool) {
        guard !samples.isEmpty else { return }
        if format == nil {
            format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1)
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: format)
        }
        guard let format, let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else { return }
        buf.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { buf.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        if !engine.isRunning { try? engine.start() }
        if replace { player.stop() }  // a new line cuts off the old one; its later sentences queue up behind it
        player.scheduleBuffer(buf)
        player.play()
    }
}
