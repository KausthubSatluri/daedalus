import AVFoundation
import AppKit
import AltitudeCore
import SwiftUI

/// App-wide state. Everything heavy (Whisper, Kokoro) loads on demand and unloads after idle time,
/// so a closed overlay costs no CPU and little RAM (battery- and 8 GB-friendly).
@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    @Published var settings = Settings.load() { didSet { settings.save(); applySettings() } }
    @Published var status = "Ready"
    @Published var working = false
    @Published var voiceMode = false        // true = mic listening, false = typing
    @Published var muted = false
    @Published var speakingLevel: Float = 0
    @Published var userSpeaking = false
    @Published var replies: [String] = []    // the last few on-screen replies, newest last
    @Published var replySize: Double = 15
    @Published var confirmQuestion: String?
    @Published var annotations: [Annotation] = []
    @Published var textColor: Color = .white
    @Published var labelBackground: Color = .clear
    @Published var cursor: CursorWarp? { didSet { if (cursor == nil) != (oldValue == nil) { MacArrow.hide(cursor != nil); watchForUser() } } }
    @Published var cursorMoving = false
    private var cursorStops: DispatchWorkItem?
    @Published var cursorPress = false
    @Published var sessionTokens = 0
    @Published var lastFirstToken: Double?
    @Published var overlayVisible = false
    @Published var title: String?            // the current task's short name, shown in the pill while it runs
    @Published var heard = ""                // live transcript of what you're saying
    @Published var downloads: [String: Double] = [:]   // file or "kokoro" -> progress 0...1
    @Published var downloadError = ""

    let speaker = Speaker()
    private(set) var agent: Agent!
    private var listener: Listener?
    private var whisper: Whisper?
    private var parakeet: Parakeet?
    private var voicePrint: VoicePrint?
    /// Voice setup: which sentence you're reading (0...2), nil when not running.
    @Published var voiceSetup: Int?
    @Published var hasVoiceProfile = VoicePrint.loadProfile() != nil
    private var setupClips: [[Float]] = []
    /// Whisper model the listener should hold: the chosen one for the Whisper engine, else the small built-in
    /// backup (Parakeet and Apple speech do the real work, so the 547 MB Turbo model isn't loaded).
    private var expectedWhisper: WhisperModel {
        SpeechEngine.current == .whisper ? WhisperModel.resolve(settings.sttModel) : WhisperModel.bundled
    }
    private var unloadVoice: DispatchWorkItem?
    private var unloadTTS: DispatchWorkItem?
    private var replyHide: DispatchWorkItem?
    private var heardHide: DispatchWorkItem?
    private var whisperID: String?

    init() {
        // Conversations were removed in 1.0: clear what older builds saved. Only remembered preferences persist.
        for f in ["conversations", "runs.json", "conversation.json"] { try? FileManager.default.removeItem(at: Paths.support.appendingPathComponent(f)) }
        UserDefaults.standard.removeObject(forKey: "currentConversation"); UserDefaults.standard.removeObject(forKey: "pane")
        rebuildAgent()
        speaker.onLatency = { [weak self] s in Task { @MainActor in self?.log(String(format: "spoke after %.2f s", s)) } }
        speaker.onError = { [weak self] msg in Task { @MainActor in self?.show(reply: "Can't speak: \(msg)") } }
    }

    func applySettings() {
        speaker.voice = settings.ttsVoice; speaker.speed = settings.ttsSpeed; speaker.enabled = settings.speakReplies
        // A different speech model was picked (or finished downloading): load it next time, or now if listening.
        let parakeetArrived = SpeechEngine.current == .parakeet && Parakeet.installed && parakeet == nil && loadingParakeet == nil && listener != nil && !asleep
        if parakeetArrived || (whisperID != nil && whisperID != expectedWhisper.id) {
            let listening = voiceMode
            listener?.stop(); listener = nil; whisper = nil; whisperID = nil; parakeet = nil
            if listening { startListening() }
        }
        agent?.settings = settings
        agent?.input.speed = settings.actionSpeed
        VoicePrint.threshold = Float(settings.voiceMatch)
        MicKey.shared.update(self)
        if ready { updateControl() }
        if voiceSetup == nil { listener?.voice = settings.onlyMyVoice ? voicePrint : nil }
        if asleep, !settings.wakeByName { asleep = false; releaseVoice(); log("asleep: not listening") }
        else if !asleep, settings.wakeByName, ready { sleepUntilCalled() }
    }
    private var ready = false
    /// The app has finished launching.
    func launched(_ args: [String]) { watchSleep(); ready = args.count <= 1 || args.contains("--asleep"); if ready { sleepUntilCalled(); updateControl() } }

    /// Coding agents on this Mac may work through Daedalus while this is on.
    private func updateControl() {
        let c = ControlServer.shared
        guard settings.agentControl else { c.stop(); return }
        CLIModel.warm(settings.active)   // a task from outside comes without a wake word, so nothing has started the model's process yet (1.2 s)
        guard !c.isOn else { return }
        c.log = { line in Task { @MainActor in AppModel.shared.log(line) } }
        c.settings = { await MainActor.run { AppModel.shared.settings } }
        c.isWorking = { await MainActor.run { AppModel.shared.working } }
        c.startTask = { text in Task { @MainActor in OverlayController.shared.show(listen: false); AppModel.shared.send(text) } }
        c.stopTask = { Task { @MainActor in AppModel.shared.stop() } }
        c.answer = { ok in Task { @MainActor in ControlServer.shared.note("answered"); AppModel.shared.confirm(ok) } }
        c.start()
    }

    // MARK: Only your voice

    private func loadVoicePrint() {
        guard voicePrint == nil, VoicePrint.installed else { return }
        do { voicePrint = try VoicePrint(); log("voice: voice check loaded") } catch { log("voice: voice check unavailable: \(error.localizedDescription)") }
    }

    func startVoiceSetup() {
        if !VoicePrint.installed {
            guard downloads["voiceprint"] == nil else { return }
            fetch("voiceprint", "the voice check") { progress in try await VoicePrint.download(progress: progress) }
            return
        }
        loadVoicePrint()
        guard voicePrint != nil else { show(reply: "The voice check couldn't load."); return }
        setupClips = []; voiceSetup = 0
        if !voiceMode { startListening() }
        attachSetup()
    }

    private func attachSetup() {
        guard voiceSetup != nil else { return }
        guard let l = listener else { DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.attachSetup() }; return }
        l.voice = nil
        l.onEnroll = { audio in Task { @MainActor in self.addSetupClip(audio) } }
    }

    private func addSetupClip(_ audio: [Float]) {
        guard voiceSetup != nil, let vp = voicePrint else { return }
        guard Double(audio.count) / 16000 >= 1.5, vp.embed(audio) != nil else { show(reply: "That was too short. Read the whole sentence."); return }
        setupClips.append(audio)
        if setupClips.count < VoicePrint.setupSentences.count { voiceSetup = setupClips.count; return }
        let embeddings = setupClips.compactMap { vp.embed(VoicePrint.voiced($0)) }
        guard let p = VoicePrint.profile(from: embeddings) else { cancelVoiceSetup(); return }
        let spread = embeddings.map { VoicePrint.similarity($0, p) }
        log("voice: voice set up; sentence matches " + spread.map { String(format: "%.2f", $0) }.joined(separator: " "))
        VoicePrint.saveProfile(p)
        hasVoiceProfile = true
        finishSetup(p)
        show(reply: "Got your voice. I'll ignore other voices and audio from now on.")
    }

    func cancelVoiceSetup() { finishSetup(VoicePrint.loadProfile()) }

    private func finishSetup(_ p: [Float]?) {
        voiceSetup = nil; setupClips = []
        listener?.onEnroll = nil
        listener?.profile = p
        listener?.voice = settings.onlyMyVoice ? voicePrint : nil
    }

    /// The voice recorder is open: no listening, or the sentences read there would be carried out.
    var recordingVoiceSet = false {
        didSet {
            guard recordingVoiceSet != oldValue else { return }
            if recordingVoiceSet {
                if OverlayController.shared.isVisible { OverlayController.shared.hide() }
                if voiceMode { stopListening() }
                listener?.stop(); asleep = false
                log("voice: recorder open, not listening")
            } else { log("voice: recorder closed"); if ready { sleepUntilCalled() } }
        }
    }

    func forgetVoice() { VoicePrint.clearProfile(); hasVoiceProfile = false; listener?.profile = nil }

    func rebuildAgent() {
        agent?.stop()
        let a = Agent(settings: settings, speaker: speaker)
        a.onEvent = { [weak self] e in Task { @MainActor in self?.handle(e) } }
        a.input.onCursor = { [weak self] p, g in Task { @MainActor in self?.moveCursor(p, g) } }
        a.input.freeKeyboard = { await OverlayController.shared.freeKeyboard() }
        agent = a
        applySettings()
    }

    // MARK: Agent events

    /// Every agent event, for diagnosing stuck or odd runs: ~/Library/Logs/Altitude.log (restarted past 5 MB),
    /// or `ALTITUDE_EVENT_LOG=<file>` (end-to-end tests).
    private let eventLog: FileHandle? = {
        let path = ProcessInfo.processInfo.environment["ALTITUDE_EVENT_LOG"] ?? NSHomeDirectory() + "/Library/Logs/Altitude.log"
        if ((try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? 0) ?? 0 > 5_000_000 { try? FileManager.default.removeItem(atPath: path) }
        if !FileManager.default.fileExists(atPath: path) { FileManager.default.createFile(atPath: path, contents: nil) }
        return FileHandle(forWritingAtPath: path)
    }()

    func log(_ line: String) {
        guard let eventLog else { return }
        eventLog.seekToEndOfFile(); eventLog.write(Data("\(String(format: "%.2f", Date().timeIntervalSince1970)) \(line)\n".utf8))
    }

    /// What the current moment of a task is spent on; its totals stay up for a few seconds after it ends.
    @Published var phases = PhaseClock()
    private var phasesHide: DispatchWorkItem?

    private func endPhases() {
        guard phases.now != nil else { return }
        phases.finish()
        if let s = phases.summary { log("time: \(s)") }
        phasesHide?.cancel()
        let w = DispatchWorkItem { [weak self] in withAnimation(Motion.menu) { self?.phases = PhaseClock() } }
        phasesHide = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: w)
    }

    func handle(_ e: AgentEvent) {
        if case .phase(let p) = e {   // not logged: "timing:" and "settled in" lines already say it
            if working { phases.enter(p) }
            return
        }
        log("\(e)")
        ControlServer.shared.note("\(e)")
        switch e {
        case .status(let s): withAnimation(Motion.quick) { status = s }
        case .title(let t): withAnimation(Motion.quick) { title = t; if working { status = "Working" } }   // a new step clears "Retrying" etc.
        case .display(let r): AnnotationController.shared.follow(r)
        case .say(let s): show(reply: s)
        case .working(let w):
            if w { phasesHide?.cancel(); phases = PhaseClock() } else { endPhases() }
            withAnimation(Motion.quick) {
                working = w
                if w { title = nil; status = "Working" }
                else if status != "Stopped" { status = voiceMode ? "Listening" : "Ready" }
            }
            if !w { scheduleTTSUnload() }
        case .action: break
        case .annotate(let a): withAnimation(Motion.enter) { annotations.append(a) }
        case .check(let i):
            if let idx = annotations.lastIndex(where: { $0.kind == .checklist }) { _ = withAnimation(Motion.quick) { annotations[idx].checked.insert(i) } }
        case .clearAnnotations: withAnimation(.easeOut(duration: 0.2)) { annotations.removeAll() }
        case .style(let t, let b, let size):
            withAnimation(Motion.quick) {
                if let t, let c = Color(hex: t) { textColor = c }
                if let b, let c = Color(hex: b) { labelBackground = c }
                if let size { replySize = min(96, max(11, size)) }
            }
        case .confirm(let q): withAnimation(Motion.quick) { confirmQuestion = q }
        case .done, .step, .phase: break
        case .error(let s): show(reply: s); withAnimation(Motion.quick) { status = "Stopped" }
        case .usage(let u, let total): sessionTokens = total; lastFirstToken = u.firstTokenSeconds
        case .remember(let r): if !settings.memory.contains(r) { settings.memory.append(r) }
        }
    }

    /// While the drawn cursor stands in for the Mac's arrow: the user moving the mouse brings theirs back at once.
    private func watchForUser() {
        cursorWatch?.invalidate(); cursorWatch = nil
        guard cursor != nil else { return }
        var away = 0, active = NSApp.isActive
        cursorWatch = Timer.scheduledTimer(withTimeInterval: 1 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let c = self.cursor, let m = CGEvent(source: nil)?.location else { return }
                if active != NSApp.isActive { active.toggle(); MacArrow.keepHidden() }
                away = hypot(m.x - c.target.x, m.y - c.target.y) > 8 ? away + 1 : 0
                if away >= 2 { self.cursor = nil; self.cursorPress = false }   // twice: a move of our own may be on its way here
            }
        }
    }
    private var cursorWatch: Timer?

    func moveCursor(_ p: CGPoint, _ g: AltitudeCore.Gesture) {
        guard overlayVisible || working else { return }   // also for a task started while asleep (typed, or by a coding agent)
        if cursor == nil, g == .type || g == .key { return }   // the mouse is the user's meanwhile
        if g == .start {   // the user may have moved the pointer since: set off from where it really is
            if cursor.map({ hypot($0.target.x - p.x, $0.target.y - p.y) > 6 }) ?? true { cursor = CursorWarp(at: p) }
            return
        }
        if cursor == nil || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { cursor = CursorWarp(at: p) }
        else if cursor?.target != p {
            cursor?.move(to: p); cursorMoving = true
            if g == .move { MacArrow.keepHidden() }
            cursorStops?.cancel()
            let stop = DispatchWorkItem { [weak self] in self?.cursorMoving = false }
            cursorStops = stop
            DispatchQueue.main.asyncAfter(deadline: .now() + CursorWarp.duration + 0.03, execute: stop)
        }
        if g == .click || g == .doubleClick || g == .rightClick {
            cursorPress = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { self.cursorPress = false }
        }
    }

    func show(reply text: String?) {
        guard let text else {   // re-arm the fade timer without adding a line
            replyHide.map { DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: $0) }; return
        }
        log("reply(\(text))")
        withAnimation(Motion.menu) { replies = Array((replies + [text]).suffix(3)) }
        replyHide?.cancel()
        // Lingers while Daedalus works; fades a few seconds after the last reply once it's idle.
        let w = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if self.working { self.show(reply: nil) } else { withAnimation(Motion.menu) { self.replies = [] } }
        }
        replyHide = w
        DispatchQueue.main.asyncAfter(deadline: .now() + max(5, Double(text.count) / 12), execute: w)
    }

    // MARK: Commands

    private var draft = ""

    /// Your finished words, sent with whatever else they may have been.
    private func heardFinal(_ t: String) {
        hear(t, final: true)
        let note = QuickCommand.isKnown(t) ? nil : Hearing.note(t, draft: draft); draft = ""
        if let note { log("voice: \(note)") }
        send(t, note: note)
    }

    /// `note`: what else the words may have been (see `Hearing`), for the model only.
    func send(_ text: String, note: String? = nil) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        if WakeWord.isDismissal(t) { dismiss(); return }
        if confirmQuestion != nil { confirmQuestion = nil }
        unloadTTS?.cancel()
        if settings.speakReplies && !Kokoro.installed && downloads["kokoro"] == nil {
            show(reply: "Getting the voice for spoken replies (130 MB). Replies are shown on screen until it's ready.")
            downloadVoice()
        }
        agent.send(t, note: note)
    }

    func stop() {
        agent.stop()
        confirmQuestion = nil
        withAnimation(Motion.quick) { status = "Stopped"; working = false }
    }

    func confirm(_ ok: Bool) {
        withAnimation(Motion.quick) { confirmQuestion = nil; if working { status = "Working" } }
        agent.resolveConfirm(ok)
    }

    var openHome: (() -> Void)?
    func showHome() { openHome?(); NSApp.activate() }

    func clearDrawings() { withAnimation(.easeOut(duration: 0.2)) { annotations.removeAll() } }
    func remove(_ a: Annotation) { withAnimation(.easeOut(duration: 0.2)) { annotations.removeAll { $0.id == a.id } } }

    // MARK: Asleep: waiting for the name

    /// Closed, but a small listener waits for "Daedalus". The large speech model, the spare Claude process and the voice are unloaded.
    @Published var asleep = false

    func sleepUntilCalled() {
        cursor = nil; cursorPress = false
        guard settings.wakeByName, !voiceMode, !overlayVisible, voiceSetup == nil, !recordingVoiceSet,
              AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
        unloadVoice?.cancel(); unloadTTS?.cancel()
        parakeet = nil; speaker.unload()   // Parakeet takes 1.5 GB; it's loaded again the moment the name is heard
        CLIModel.Pool.shared.drain()
        do {
            let use = expectedWhisper
            if whisper == nil || whisperID != use.id {
                listener?.stop(); listener = nil
                whisper = try Whisper(model: Whisper.modelURL(use.id)); whisperID = use.id
            }
            let l = listener ?? Listener(whisper: whisper!)
            l.parakeet = parakeet; l.parakeetLoad = loadingParakeet; l.parakeetComing = SpeechEngine.current == .parakeet && Parakeet.installed; l.live = nil; l.silence = 0.5
            loadVoicePrint()
            l.profile = VoicePrint.loadProfile()
            l.voice = settings.onlyMyVoice ? voicePrint : nil
            l.onText = nil; l.onPartial = nil; l.onPause = nil; l.onLevel = nil; l.onSpeaking = nil; l.onJudged = nil
            l.onIgnored = nil   // a video playing all day shouldn't fill the log
            l.onRestart = { why in Task { @MainActor in self.log("voice: microphone reopened" + (why.map { " failed: \($0)" } ?? "")) } }
            l.onRequest = { rest in Task { @MainActor in self.heardFinal(rest) } }
            l.onWake = { rest in Task { @MainActor in self.wake(rest) } }
            l.setMuted(muted)
            if micOff { l.pause() } else { l.resume() }
            try l.start(keepTrying: true)   // right after waking the Mac the microphone may not be there yet
            listener = l; asleep = true
            watchMacSound()
            log("asleep: waiting for \"\(WakeWord.name)\"")
        } catch { log("asleep: can't listen (\(error.localizedDescription))") }
    }

    private func wake(_ rest: String) {
        guard asleep else { return }
        loadParakeet()   // first of all: your words wait for it
        log("woken by name" + (rest.isEmpty ? "" : ", with a request"))
        NSSound(named: "Tink")?.play()
        OverlayController.shared.show(listen: false)
        if !voiceMode { startListening() }
        if !rest.isEmpty { hear(rest, final: true); send(rest) }
    }

    // MARK: The Mac's own sleep

    /// The Mac sleeps, or is about to: the microphone and the capture of the Mac's sound are off. macOS runs apps for moments all night.
    private var micOff = false
    private var macSleeps = false
    private var sleepWatchers: [NSObjectProtocol] = []

    /// However it's put to sleep: by voice, the lid, the Apple menu or by itself.
    private func watchSleep() {
        guard sleepWatchers.isEmpty else { return }
        func on(_ n: Notification.Name, _ f: @escaping @MainActor () -> Void) {
            sleepWatchers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: n, object: nil, queue: .main) { _ in MainActor.assumeIsolated(f) })
        }
        on(NSWorkspace.willSleepNotification) { [weak self] in self?.macSleeps = true; self?.micAway() }
        // Awake with the screen dark is macOS's own upkeep, not the user: then the screen decides.
        on(NSWorkspace.didWakeNotification) { [weak self] in self?.macSleeps = false; if CGDisplayIsAsleep(CGMainDisplayID()) == 0 { self?.micBack() } }
        on(NSWorkspace.screensDidWakeNotification) { [weak self] in self?.macSleeps = false; self?.micBack() }
        SystemControls.shared.beforeSleep = { [weak self] in await self?.prepareForSleep() }
    }

    private func micAway() {
        guard !micOff else { return }
        micOff = true; listener?.pause(); dropMacSound()
        log("sleep: microphone off")
    }

    private func micBack() {
        guard micOff else { return }
        micOff = false; log("sleep: over, microphone on")
        listener?.resume()
    }

    /// "Sleep": the microphone goes first, then the session, so it's the name that is waited for after waking.
    private func prepareForSleep() {
        micAway(); dismiss()
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in   // this clock stands still while the Mac sleeps
            guard let self, self.micOff, !self.macSleeps else { return }
            self.log("sleep: the Mac stayed awake"); self.micBack()
        }
    }

    /// "You are dismissed": stop everything, close, and wait to be called.
    func dismiss() {
        log("dismissed")
        agent.stop()
        working = false
        overlayVisible = false
        cursor = nil
        cursorPress = false
        for w in NSApp.windows where w.isVisible && w.styleMask.contains(.titled) { w.close() }
        if OverlayController.shared.isVisible { OverlayController.shared.hide() } else { overlayClosed() }
    }

    // MARK: Voice (Cmd+D toggles)

    private var macSound: SystemAudio?
    private var macSoundTimer: Timer?
    private var lastPlaying = Date.distantPast
    private var macSoundRetry = Date.distantPast

    private var loadingParakeet: ParakeetLoad?
    /// Loads the model that hears your requests, in the background. Words finished before it's ready wait for it: Whisper is only for the name, and a backup.
    private func loadParakeet() {
        guard SpeechEngine.current == .parakeet, Parakeet.installed, parakeet == nil, loadingParakeet == nil else { return }
        let load = ParakeetLoad()
        loadingParakeet = load; listener?.parakeetLoad = load
        let t0 = Date()
        Task.detached(priority: .userInitiated) {
            let loaded = Result { try Parakeet() }
            load.finish(try? loaded.get())
            await MainActor.run {
                self.loadingParakeet = nil; self.listener?.parakeetLoad = nil
                switch loaded {
                case .success(let p):
                    guard SpeechEngine.current == .parakeet, !self.asleep else { return }
                    self.parakeet = p; self.listener?.parakeet = p
                    self.log(String(format: "voice: Parakeet loaded in %.2f s", Date().timeIntervalSince(t0)))
                case .failure(let e): self.log("voice: Parakeet unavailable: \(e.localizedDescription)")
                }
            }
        }
    }

    func toggleVoice() { voiceMode ? stopListening() : startListening() }

    /// `recording`: feed this audio file through the same path as the microphone (Macs without a mic, tests, demos).
    func startListening(recording: URL? = nil) {
        guard !recordingVoiceSet else { return }
        if recording == nil { micBack() }
        unloadVoice?.cancel()
        CLIModel.warm(settings.active)
        log("voice: starting (mic \(AVCaptureDevice.authorizationStatus(for: .audio).rawValue))")
        let ask: (@escaping @Sendable (Bool) -> Void) -> Void = recording == nil ? Listener.requestPermission : { $0(true) }   // a recording needs no mic
        ask { ok in
            Task { @MainActor in
                self.log("voice: permission \(ok)")
                guard ok || recording != nil else { self.show(reply: "Microphone access is off. Turn it on in System Settings > Privacy & Security > Microphone."); return }
                do {
                    let engine = SpeechEngine.current
                    let use = self.expectedWhisper
                    let wanted = WhisperModel.all.first { $0.id == self.settings.sttModel } ?? WhisperModel.recommended()
                    if engine == .parakeet && !Parakeet.installed && self.downloads["parakeet"] == nil {
                        self.show(reply: "Getting the Parakeet speech model (\(Parakeet.megabytes) MB). Using Whisper until it's ready.")
                        self.downloadParakeet()
                    }
                    if engine == .whisper && !wanted.installed && self.downloads[wanted.id] == nil {
                        // Better model for this Mac not here yet: fetch it in the background and listen with what's on disk.
                        self.show(reply: "Getting the \(wanted.name) speech model (\(wanted.megabytes) MB). Using \(use.name) until it's ready.")
                        self.download(wanted)
                    }
                    if self.whisper == nil || self.whisperID != use.id {
                        self.listener?.stop(); self.listener = nil   // the listener holds the old model
                        self.whisper = try Whisper(model: Whisper.modelURL(use.id))
                        self.whisperID = use.id
                        self.log("voice: speech model loaded from \(Whisper.modelURL(use.id).path)")
                    }
                    let l = self.listener ?? Listener(whisper: self.whisper!)
                    l.onWake = nil; l.silence = Listener.defaultSilence; self.asleep = false
                    l.onRestart = { why in Task { @MainActor in self.log("voice: microphone reopened" + (why.map { " failed: \($0)" } ?? "")) } }
                    // Local SkyDive: the speech engine picked in Settings > Voice.
                    switch engine {
                    case .parakeet:
                        l.parakeet = self.parakeet; l.parakeetLoad = self.loadingParakeet; l.live = nil
                        self.loadParakeet(); l.parakeetLoad = self.loadingParakeet   // usually loaded already; if not, your words wait for it
                    case .apple:
                        l.parakeet = nil
                        if l.live == nil { l.live = await AppleSpeech.make() }
                    case .whisper:
                        l.parakeet = nil; l.live = nil
                    }
                    self.loadVoicePrint()
                    l.profile = VoicePrint.loadProfile()
                    l.voice = self.settings.onlyMyVoice && self.voiceSetup == nil ? self.voicePrint : nil
                    l.onIgnored = { sim in Task { @MainActor in self.log(String(format: "voice: ignored audio that isn't your voice (match %.2f)", sim)) } }
                    l.onJudged = { sim, share in Task { @MainActor in self.log(String(format: "voice: match %.2f", sim) + (share.map { String(format: ", room share %.2f", $0) } ?? "")) } }
                    l.onHearing = { d in Task { @MainActor in self.draft = d } }
                    l.onText = { t in Task { @MainActor in
                        self.heardFinal(t)
                    } }
                    l.onPartial = { t in Task { @MainActor in self.hear(t, final: false) } }
                    l.onPause = { t, before in Task { @MainActor in self.paused(t, before: before) } }
                    l.onLevel = { v in Task { @MainActor in self.speakingLevel = v } }
                    l.onSpeaking = { s in Task { @MainActor in withAnimation(Motion.quick) { self.userSpeaking = s } } }
                    l.setMuted(self.muted)
                    if let recording { try self.play(recording, into: l) } else { try l.start() }
                    self.listener = l
                    self.log("voice: listening with \(engine == .parakeet && Parakeet.installed ? "Parakeet" : l.live != nil ? "Apple live speech" : use.id) (backup: Whisper \(use.id))")
                    withAnimation(Motion.quick) { self.voiceMode = true; if !self.working { self.status = self.muted ? "Muted" : "Listening" } }
                    if recording == nil { self.watchMacSound() }
                } catch { self.show(reply: "Voice unavailable: \(error.localizedDescription)") }
            }
        }
    }

    // MARK: Hearing you over the Mac's own sound

    /// While listening: whenever something is playing, capture it and subtract it from the mic. Off 10 s after it stops.
    private func watchMacSound() {
        macSoundTimer?.invalidate(); dropMacSound()   // the listener may be a new one
        macSoundTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkMacSound() }
        }
        checkMacSound()
    }

    private func checkMacSound() {
        let wanted = (voiceMode || asleep) && settings.removeMacSound && !micOff
        if wanted, SystemAudio.somethingPlaying { lastPlaying = Date() }
        let on = wanted && Date().timeIntervalSince(lastPlaying) < 10
        if on, macSound == nil, Date() >= macSoundRetry {
            let s = SystemAudio()
            macSound = s
            s.onAudio = { [weak listener] a, t in listener?.playing(a, at: t) }
            s.onStop = { why in Task { @MainActor [weak self] in guard let self, self.macSound === s else { return }; self.dropMacSound(); self.macSoundRetry = Date() + 5; self.log("voice: lost the Mac's sound (\(why))") } }
            Task { @MainActor in
                do {
                    try await s.start()
                    guard self.macSound === s else { s.stop(); return }
                    self.listener?.removeEcho(true)
                    self.log("voice: removing the Mac's own sound from the mic")
                } catch {
                    if self.macSound === s { self.macSound = nil; self.macSoundRetry = Date() + 60 }
                    self.log("voice: can't capture the Mac's sound (\(error.localizedDescription))")
                }
            }
        } else if !on, macSound != nil { dropMacSound() }
        if !voiceMode && !asleep { macSoundTimer?.invalidate(); macSoundTimer = nil }
    }

    private func dropMacSound() { listener?.removeEcho(false); macSound?.stop(); macSound = nil }

    /// Plays a recording into the listener in real time, 0.1 s at a time, then 3 s of silence to end the turn.
    private func play(_ url: URL, into l: Listener) throws {
        let f = try AVAudioFile(forReading: url)
        guard let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length)) else { return }
        try f.read(into: buf)
        let raw = Array(UnsafeBufferPointer(start: buf.floatChannelData![0], count: Int(buf.frameLength)))
        let samples = Bench.resample(raw, from: Int(f.processingFormat.sampleRate)) + [Float](repeating: 0, count: 16000 * 3)
        for (i, start) in stride(from: 0, to: samples.count, by: 1600).enumerated() {
            let chunk = Array(samples[start..<min(start + 1600, samples.count)])
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1 * Double(i)) { l.feed(chunk) }
        }
    }

    func stopListening() {
        listener?.stop()
        withAnimation(Motion.quick) { voiceMode = false; speakingLevel = 0; userSpeaking = false; if !working { status = "Ready" } }
        // Free the speech models after 2 idle minutes.
        unloadVoice?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.listener = nil; self?.whisper = nil; self?.whisperID = nil; self?.parakeet = nil }
        unloadVoice = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 120, execute: w)
    }

    func releaseVoice() { listener?.stop(); listener = nil; whisper = nil; whisperID = nil; parakeet = nil }

    /// The mute shortcut (⌃⌥M): the microphone stays open but nothing is heard, not even "Daedalus", until it's pressed again.
    func toggleMute() {
        withAnimation(Motion.quick) {
            muted.toggle()
            if muted { userSpeaking = false; speakingLevel = 0; heard = "" }
            if !working { status = muted ? "Muted" : voiceMode ? "Listening" : "Ready" }
        }
        listener?.setMuted(muted)
        log(muted ? "voice: muted" : "voice: unmuted")
        NSSound(named: muted ? "Bottle" : "Tink")?.play()
    }

    /// The send button / Return while you talk: your turn ends now. Esc: what you said this turn is dropped.
    func finishTurn() { log("voice: send pressed"); listener?.finish() }
    func discardTurn() { log("voice: turn discarded"); listener?.discard(); withAnimation(Motion.quick) { heard = "" } }

    /// A pause that may be the end of your turn: the model starts on it now.
    private func paused(_ text: String, before: String) {
        guard !working, confirmQuestion == nil, !WakeWord.isDismissal(text), !QuickCommand.runsHere(text) else { return }
        agent?.prepare(text, note: Hearing.note(text, draft: before))
    }

    /// Live transcript under the pill: drafts while you talk (shown only, never acted on), then the final words.
    func hear(_ text: String, final: Bool) {
        log(final ? "heard(\(text))" : "hearing(\(text))")
        if !final, !working { agent?.glance() }
        if !final { CLIModel.warm(settings.active) }   // it exits after a quiet minute: start it again while you're still talking
        withAnimation(Motion.quick) { heard = text }
        heardHide?.cancel()
        let w = DispatchWorkItem { [weak self] in withAnimation(Motion.menu) { self?.heard = "" } }
        heardHide = w
        DispatchQueue.main.asyncAfter(deadline: .now() + (final ? 2.5 : 10), execute: w)   // a draft stays through your pauses
    }

    // MARK: Downloads (speech models and the voice), with progress for Settings

    func download(_ m: WhisperModel) {
        guard downloads[m.id] == nil, !m.installed else { return }
        fetch(m.id, "the \(m.name) speech model") { progress in try await Download.fetch(m.url, to: m.file, progress: progress) }
    }

    func downloadParakeet() {
        guard downloads["parakeet"] == nil, !Parakeet.installed else { return }
        fetch("parakeet", "the Parakeet speech model") { progress in try await Parakeet.download(progress: progress) }
    }

    func downloadVoice() {
        guard downloads["kokoro"] == nil else { return }
        fetch("kokoro", "the voice") { progress in try await Kokoro.download(progress: progress) }
    }

    private func fetch(_ key: String, _ what: String, _ job: @escaping (@escaping @Sendable (Double) -> Void) async throws -> Void) {
        downloads[key] = 0; downloadError = ""
        log("download: \(key) started")
        Task {
            do {
                try await job { p in Task { @MainActor in if self.downloads[key] != nil { self.downloads[key] = p } } }
                log("download: \(key) done")
                if key == "kokoro" { speaker.unload() }
                if key == "voiceprint" { startVoiceSetup() }
            } catch {
                log("download: \(key) failed: \(error.localizedDescription)")
                downloadError = "Couldn't download \(what): \(error.localizedDescription)"
            }
            downloads[key] = nil
            applySettings()   // switches to a newly downloaded speech model
        }
    }

    private func scheduleTTSUnload() {
        unloadTTS?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.speaker.unload() }
        unloadTTS = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 180, execute: w)
    }

    /// Called when the overlay closes: stop listening so the mic and CPU go idle.
    func overlayClosed() {
        if voiceMode { stopListening() }
        defer { sleepUntilCalled() }
        agent.endSession()   // a new session starts fresh; only remembered preferences carry over
        cursor = nil; cursorPress = false
        withAnimation(Motion.quick) { working = false; status = "Ready"; title = nil; heard = ""; replies = []; replySize = 15; textColor = .white; labelBackground = .clear }
        overlayVisible = false
    }

    /// `--demo`: plays a scripted session through the real event path (screenshots, UI tests; no model or permissions needed).
    func demo() {
        let steps: [(Double, AgentEvent)] = [
            (0.3, .working(true)),
            (0.5, .phase(.looking)), (0.6, .phase(.thinking)), (2.6, .phase(.acting)), (2.9, .phase(.settling)), (3.5, .phase(.looking)), (3.6, .phase(.thinking)),
            (1.0, .title("Make a title slide")),
            (1.2, .say("Opening Keynote for your title slide.")),
            (1.6, .annotate(Annotation(id: 9001, kind: .label, points: [CGPoint(x: 520, y: 330)], text: "Title goes here"))),
            (1.9, .annotate(Annotation(id: 9002, kind: .arrow, points: [CGPoint(x: 700, y: 380), CGPoint(x: 860, y: 520)]))),
            (2.2, .annotate(Annotation(id: 9003, kind: .circle, points: [CGPoint(x: 920, y: 560)], radius: 60))),
            (2.5, .annotate(Annotation(id: 9004, kind: .checklist, points: [CGPoint(x: 1240, y: 300)], items: ["Open Keynote", "Add title slide", "Export as PDF"]))),
            (2.8, .check(0)), (3.4, .check(1)), (3.6, .say("Your title slide is in, with the deck name and today's date. Exporting the PDF to your Desktop next, then I'll open it for you.")), (4.4, .working(false)),
        ]
        for (t, e) in steps { DispatchQueue.main.asyncAfter(deadline: .now() + t) { self.handle(e) } }
        for (t, p) in [(2.9, CGPoint(x: 980, y: 600)), (3.1, CGPoint(x: 1010, y: 640))] {
            DispatchQueue.main.asyncAfter(deadline: .now() + t) { self.moveCursor(p, .click) }
        }
    }

    private var hotKey: HotKey?
    private var muteHotKey: HotKey?
    /// (Re-)registers the global shortcuts; returns false if another app already owns one of them.
    @discardableResult func registerHotKey() -> Bool {
        hotKey = nil; muteHotKey = nil   // unregisters the old ones
        let hk = settings.hotkey, mk = settings.muteHotkey
        hotKey = HotKey(keyCode: hk.keyCode, modifiers: hk.modifiers) { Task { @MainActor in OverlayController.shared.toggle() } }
        if mk != hk { muteHotKey = HotKey(keyCode: mk.keyCode, modifiers: mk.modifiers) { Task { @MainActor in AppModel.shared.toggleMute() } } }
        return hotKey != nil && (mk == hk || muteHotKey != nil)
    }

    func resetMemory() { settings.memory = [] }
}

extension Color {
    init?(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "#", with: "")
        let named: [String: String] = ["red": "ff3b30", "green": "34c759", "blue": "0a84ff", "yellow": "ffd60a", "orange": "ff9f0a",
                                       "purple": "bf5af2", "pink": "ff375f", "white": "ffffff", "black": "000000", "cyan": "64d2ff"]
        if let n = named[s.lowercased()] { s = n }
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return nil }
        self.init(red: Double((v >> 16) & 0xff) / 255, green: Double((v >> 8) & 0xff) / 255, blue: Double(v & 0xff) / 255)
    }
}
