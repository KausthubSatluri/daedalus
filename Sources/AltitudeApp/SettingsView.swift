import AltitudeCore
import Carbon.HIToolbox
import SwiftUI

struct SettingsView: View {
    @AppStorage("settingsTab") private var tab = "general"
    var body: some View {
        TabView(selection: $tab) {
            GeneralSettings().tabItem { Label("General", systemImage: "gearshape") }.tag("general")
            ModelsSettings().tabItem { Label("Models", systemImage: "cpu") }.tag("models")
            VoiceSettings().tabItem { Label("Voice", systemImage: "waveform") }.tag("voice")
        }
        .frame(width: 560, height: 600)
        .tint(Palette.accent)
    }
}

struct GeneralSettings: View {
    @EnvironmentObject var model: AppModel
    @State private var editing = false
    var body: some View {
        Form {
            Section("Daedalus") {
                LabeledContent("Open Daedalus") { ShortcutRecorder(key: \.hotkey) }
                LabeledContent("Mute microphone") { ShortcutRecorder(key: \.muteHotkey) }
                Toggle("The mic key (F5) mutes the microphone", isOn: $model.settings.micKeyMutes)
                LabeledContent("Custom instructions") {
                    Button("Edit…") { editing = true }
                }
                Picker("Model speed", selection: $model.settings.modelSpeed) {
                    Text("Default").tag(ModelSpeed.default); Text("Fastest").tag(ModelSpeed.fastest)
                }
                Text("Applies next time you stop Daedalus. Fastest uses the fast provider and shorter replies.").font(.caption).foregroundStyle(.secondary)
                Picker("Typing speed", selection: $model.settings.actionSpeed) {
                    Text("Deliberate").tag(ActionSpeed.deliberate); Text("Balanced").tag(ActionSpeed.balanced); Text("Fast").tag(ActionSpeed.fast)
                }
                Picker("Drawings on screen", selection: $model.settings.drawings) {
                    Text("Only when helpful").tag(DrawMode.helpful); Text("Off").tag(DrawMode.off)
                }
                Text("Arrows, circles, labels and checklists, for “where is…” and “show me how” requests.").font(.caption).foregroundStyle(.secondary)
                Toggle("Listen when Daedalus opens (click it to type instead)", isOn: $model.settings.autoListen)
                Toggle("Keep focus in Daedalus (type while it controls your apps)", isOn: $model.settings.keepFocus)
            }
            Section {
                Toggle("Show what it's spending time on, beside the icon", isOn: $model.settings.showPhases)
                Toggle("Let coding agents on this Mac use Daedalus", isOn: $model.settings.agentControl)
                    .help("Programs you run, like Claude Code, can then read your windows, press buttons and type through Daedalus.")
                Toggle("Remember preferences you mention", isOn: $model.settings.useMemory)
                if model.settings.memory.isEmpty {
                    Text("Nothing yet. When you say something like “use Apple Mail for email”, Daedalus keeps it here.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                ForEach(Array(model.settings.memory.enumerated()), id: \.offset) { i, m in
                    HStack {
                        Text(m).textSelection(.enabled)
                        Spacer()
                        Button { model.settings.memory.remove(at: i) } label: { Image(systemName: "xmark") }
                            .buttonStyle(.borderless).foregroundStyle(.secondary).help("Forget this").accessibilityLabel("Forget \(m)")
                    }
                }
                if !model.settings.memory.isEmpty {
                    Button("Forget all", role: .destructive) { model.resetMemory() }
                }
            } header: { Text("Remembered preferences") }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $editing) { InstructionsEditor(text: $model.settings.customInstructions, done: { editing = false }) }
    }
}

struct InstructionsEditor: View {
    @Binding var text: String
    let done: () -> Void
    @State private var draft = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Custom instructions").font(.headline)
            Text("Tell Daedalus how you like to work, e.g. “Use Apple Mail for email.”").font(.caption).foregroundStyle(.secondary)
            TextEditor(text: $draft).font(.body).frame(height: 160).scrollContentBackground(.hidden)
                .padding(6).background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
            HStack { Spacer(); Button("Cancel", action: done); Button("Save") { text = draft; done() }.buttonStyle(.borderedProminent) }
        }
        .padding(20).frame(width: 440)
        .onAppear { draft = text }
    }
}

struct ModelsSettings: View {
    @EnvironmentObject var model: AppModel
    @State private var key = ""
    @State private var available: [String] = []
    @State private var test = ""

    var index: Int { model.settings.providers.firstIndex { $0.id == model.settings.activeProvider } ?? 0 }

    var body: some View {
        Form {
            Section("Planner model") {
                Picker("Provider", selection: $model.settings.activeProvider) {
                    ForEach(model.settings.providers) { p in Text(p.name).tag(p.id) }
                }
                .onChange(of: model.settings.activeProvider) { _, _ in key = ""; available = []; test = ""; model.rebuildAgent() }
                if model.settings.active.kind.isCLI {
                    let kind = model.settings.active.kind
                    let prompt = kind == .claudeCode ? "haiku, sonnet or opus" : kind == .antigravity ? "e.g. gemini-4-neon-low, gemini-4-hydrogen-low" : "default"
                    TextField("Model", text: $model.settings.providers[index].model, prompt: Text(prompt))
                    if !available.isEmpty {
                        Picker("Available", selection: $model.settings.providers[index].model) { ForEach(available, id: \.self) { Text($0).tag($0) } }
                    }
                    if let bin = CLIModel.binary(kind) {
                        let plan = kind == .claudeCode ? "Claude" : kind == .antigravity ? "Antigravity (Google)" : "ChatGPT"
                        Text("Uses your signed-in \(plan) plan through \((bin as NSString).abbreviatingWithTildeInPath). No API key needed; its tools are turned off.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text(CLIModel.installHint(kind)).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
                    }
                    HStack {
                        if kind == .antigravity {
                            Button("List models") { Task { available = (try? await ChatClient(model.settings.active).listModels()) ?? []; test = available.isEmpty ? "No models listed" : "" } }
                        }
                        Button("Test") { Task { await runTest() } }
                        Text(test).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                } else {
                    TextField("Model", text: $model.settings.providers[index].model)
                    if !available.isEmpty {
                        Picker("Available", selection: $model.settings.providers[index].model) { ForEach(available, id: \.self) { Text($0).tag($0) } }
                    }
                    TextField("Base URL", text: $model.settings.providers[index].baseURL)
                    if model.settings.active.kind == .openai {
                        Picker("Thinking", selection: Binding(get: { model.settings.providers[index].thinking ?? "" }, set: { model.settings.providers[index].thinking = $0.isEmpty ? nil : $0 })) {
                            Text("Model's default").tag("")
                            ForEach(ProviderConfig.thinkingLevels, id: \.self) { Text($0 == "none" ? "Off" : $0.capitalized).tag($0) }
                        }
                    }
                    if model.settings.active.isOpenRouter {
                        TextField("Host", text: Binding(get: { model.settings.providers[index].host ?? "" }, set: { model.settings.providers[index].host = $0.isEmpty ? nil : $0 }),
                                  prompt: Text("any, or e.g. fireworks/ultrafast"))
                    }
                    SecureField(model.settings.providers[index].apiKey == nil ? "API key (stored in Keychain)" : "API key ••••••• (stored)", text: $key)
                        .onSubmit { Keychain.set(model.settings.activeProvider, key); key = "" }
                    Toggle("Send screenshots (vision model)", isOn: $model.settings.providers[index].vision)
                    HStack {
                        Button("Save key") { Keychain.set(model.settings.activeProvider, key); key = "" }.disabled(key.isEmpty)
                        Button("List models") { Task { available = (try? await ChatClient(model.settings.active).listModels()) ?? []; test = available.isEmpty ? "No models listed" : "" } }
                        Button("Test") { Task { await runTest() } }
                        Text(test).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
            }
            Section("Fastest mode") {
                Picker("Fast provider", selection: Binding(get: { model.settings.fastProvider ?? "" }, set: { model.settings.fastProvider = $0.isEmpty ? nil : $0 })) {
                    Text("Same as planner").tag("")
                    ForEach(model.settings.providers) { p in Text(p.name).tag(p.id) }
                }
            }
            Section("Token budget") {
                Stepper("Screenshot width: \(model.settings.screenshotWidth) px", value: $model.settings.screenshotWidth, in: 616...1896, step: 128)
                Stepper("Recent steps kept verbatim: \(model.settings.historyTurns)", value: $model.settings.historyTurns, in: 1...12)
                Stepper("Context budget: \(model.settings.contextBudgetTokens) tokens", value: $model.settings.contextBudgetTokens, in: 2000...32000, step: 1000)
            }
        }
        .formStyle(.grouped)
    }

    func runTest() async {
        test = "Testing…"
        var c = ChatClient(model.settings.active); c.maxTokens = 16
        do {
            let (text, u) = try await c.stream([ChatMessage(.system, "Reply with one word."), ChatMessage(.user, "Say ready.")]) { _ in }
            test = "“\(text.prefix(20))” · first token \(Int((u.firstTokenSeconds ?? 0) * 1000)) ms"
        } catch { test = error.localizedDescription }
    }
}

struct VoiceSettings: View {
    @EnvironmentObject var model: AppModel
    @AppStorage("sttEngine") private var engine = SpeechEngine.parakeet.rawValue
    private let recommended = WhisperModel.recommended()

    var body: some View {
        Form {
            Section {
                Picker("Speech engine", selection: $engine) {
                    ForEach(SpeechEngine.allCases, id: \.rawValue) { e in Text(e.title).tag(e.rawValue) }
                }
                .onChange(of: engine) { _, new in
                    model.releaseVoice()
                    if new == SpeechEngine.parakeet.rawValue { model.downloadParakeet() }
                }
                if engine == SpeechEngine.parakeet.rawValue {
                    if let p = model.downloads["parakeet"] {
                        ProgressView(value: p) { Text("Downloading Parakeet… \(Int(p * 100))%").font(.caption) }
                    } else if !Parakeet.installed {
                        Button("Download Parakeet (\(Parakeet.megabytes) MB)") { model.downloadParakeet() }
                    }
                }
            } header: {
                Text("Speech engine (all run on this Mac)")
            } footer: {
                Text("Parakeet: most accurate and fast. Apple live speech: transcribes while you talk (macOS 26). Whisper: the models below. Daedalus keeps a small Whisper model as a backup.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                ForEach(WhisperModel.all) { m in SpeechModelRow(m: m, recommended: m == recommended) }
                let use = WhisperModel.resolve(model.settings.sttModel)
                let chosen = WhisperModel.all.first { $0.id == model.settings.sttModel } ?? recommended
                if use != chosen {
                    Text("Using \(use.name) until \(chosen.name) is downloaded.").font(.caption).foregroundStyle(.secondary)
                }
            } header: {
                Text("Speech recognition (Whisper, runs on this Mac)")
            } footer: {
                Text("Recommended for this Mac (\(WhisperModel.chip), \(WhisperModel.ramGB) GB). What you say appears under Daedalus as you talk.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Toggle("Wake up when I say \u{201C}Daedalus\u{201D}", isOn: $model.settings.wakeByName)
                    .help("While closed, a small listener waits for the name; nothing else is kept or sent. Say \u{201C}Dismissed\u{201D} to close.")
                Toggle("Remove this Mac's own sound from the microphone", isOn: $model.settings.removeMacSound)
                Toggle("Only listen to my voice", isOn: $model.settings.onlyMyVoice)
                if let p = model.downloads["voiceprint"] {
                    ProgressView(value: p) { Text("Downloading the voice check… \(Int(p * 100))%").font(.caption) }
                } else if let i = model.voiceSetup {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Read this aloud (\(i + 1) of \(VoicePrint.setupSentences.count)):").font(.caption).foregroundStyle(.secondary)
                        Text("“\(VoicePrint.setupSentences[i])”").font(.title3.weight(.semibold))
                        Button("Cancel") { model.cancelVoiceSetup() }
                    }.padding(.vertical, 4)
                } else {
                    HStack {
                        Button(model.hasVoiceProfile ? "Set up my voice again" : "Set up my voice") { model.startVoiceSetup() }
                        if model.hasVoiceProfile { Button("Forget my voice") { model.forgetVoice() } }
                    }
                    Button("Record sentences to test how well I'm heard…") { VoiceSetWindow.shared.open() }
                    if model.settings.onlyMyVoice {
                        Slider(value: $model.settings.voiceMatch, in: 0.25...0.65) { Text("Strictness") }
                    }
                }
            } header: {
                Text("Only my voice")
            } footer: {
                Text(model.hasVoiceProfile
                     ? "Daedalus ignores speech that isn't you: videos, music, a TV, other people. If it starts ignoring you, lower Strictness or set up your voice again."
                     : "Read three short sentences so Daedalus learns your voice. Then it ignores videos, music and other people. Your voice stays on this Mac (\(VoicePrint.megabytes) MB download).")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Spoken replies (Kokoro, runs on this Mac)") {
                Toggle("Speak replies aloud", isOn: $model.settings.speakReplies)
                    .onChange(of: model.settings.speakReplies) { _, on in if on && !Kokoro.installed { model.downloadVoice() } }
                if let p = model.downloads["kokoro"] {
                    ProgressView(value: p) { Text("Downloading the voice… \(Int(p * 100))%").font(.caption) }
                } else if Kokoro.installed {
                    let voices = Kokoro.englishVoices()
                    Picker("Voice", selection: Binding(get: { Kokoro.voice(model.settings.ttsVoice) }, set: { model.settings.ttsVoice = $0 })) {
                        ForEach(voices, id: \.id) { v in Text(v.name).tag(v.id) }
                    }
                    if voices.count < 10 {
                        Button("Get all 28 voices (130 MB)") { model.downloadVoice() }
                    }
                    Slider(value: $model.settings.ttsSpeed, in: 0.8...1.6) { Text("Speed") }
                    Button("Preview") { model.speaker.say("Hi, I'm Daedalus. I found three flights under four hundred dollars.") }
                } else {
                    Button("Download voice (130 MB)") { model.downloadVoice() }
                    Text("Replies are shown on screen until the voice is downloaded. Nothing you hear is sent anywhere.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if !model.downloadError.isEmpty {
                Text(model.downloadError).font(.caption).foregroundStyle(.red).textSelection(.enabled)
            }
        }
        .formStyle(.grouped)
    }
}

/// One speech model: pick it, download it (with progress), see which one is recommended for this Mac.
struct SpeechModelRow: View {
    @EnvironmentObject var model: AppModel
    let m: WhisperModel
    let recommended: Bool

    var selected: Bool { model.settings.sttModel == m.id || (model.settings.sttModel.isEmpty && recommended) }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(selected ? Palette.accent : Palette.muted)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(m.name)
                    if recommended {
                        Text("Recommended").font(.system(size: 10, weight: .medium)).foregroundStyle(Palette.accent)
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background(Capsule().strokeBorder(Palette.accent.opacity(0.5)))
                    }
                }
                Text("\(m.megabytes) MB · \(m.note)").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if let p = model.downloads[m.id] {
                ProgressView(value: p).frame(width: 80)
                Text("\(Int(p * 100))%").font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 34, alignment: .trailing)
            } else if !m.installed {
                Button("Download") { model.download(m) }.controlSize(.small)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            model.settings.sttModel = recommended ? "" : m.id
            if !m.installed { model.download(m) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}

/// Click, then press a key combination with at least one of ⌃ ⌥ ⌘. Esc cancels.
struct ShortcutRecorder: View {
    @EnvironmentObject var model: AppModel
    let key: WritableKeyPath<AltitudeCore.Settings, Hotkey>
    @State private var recording = false
    @State private var monitor: Any?
    @State private var error = ""

    var body: some View {
        HStack(spacing: 8) {
            if !error.isEmpty { Text(error).font(.caption).foregroundStyle(.red) }
            Button(recording ? "Press shortcut…" : HotKey.describe(model.settings[keyPath: key])) { recording ? stop() : start() }
                .font(.system(.body, design: .rounded))
                .accessibilityLabel("Change shortcut")
        }
        .onDisappear(perform: stop)
    }

    func start() {
        error = ""; recording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            if e.keyCode == 53 { stop(); return nil }
            let mods = HotKey.carbonModifiers(e.modifierFlags)
            guard mods & UInt32(controlKey | optionKey | cmdKey) != 0 else { error = "Add ⌃, ⌥ or ⌘"; return nil }
            let old = model.settings[keyPath: key], new = Hotkey(keyCode: UInt32(e.keyCode), modifiers: mods)
            let other: WritableKeyPath<AltitudeCore.Settings, Hotkey> = key == \AltitudeCore.Settings.hotkey ? \.muteHotkey : \.hotkey
            guard model.settings[keyPath: other] != new else { error = "Already used"; return nil }
            model.settings[keyPath: key] = new
            if !model.registerHotKey() { error = "Taken by another app"; model.settings[keyPath: key] = old; model.registerHotKey() }
            stop(); return nil
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil; recording = false
    }
}
