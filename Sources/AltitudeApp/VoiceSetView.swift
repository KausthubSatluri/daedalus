import AltitudeCore
import AppKit
import SwiftUI

/// Shows one sentence at a time to read aloud and keeps the recordings on this Mac (see `VoiceSet`). Space starts and stops.
@MainActor
final class VoiceSetModel: ObservableObject {
    let set: VoiceSet
    let recorder = TakeRecorder()
    @Published var index: Int
    @Published var recording = false
    @Published var saving = false
    @Published var level: Float = 0
    @Published var message = ""
    @Published var ready: Set<VoiceSet.Setting> = []
    private var silenceEnds: DispatchWorkItem?

    init(_ set: VoiceSet = VoiceSet()) {
        self.set = set; index = set.next ?? VoiceSet.items.count
        recorder.onLevel = { [weak self] v in Task { @MainActor in self?.level = min(1, sqrt(v) * 0.35) } }   // quiet sounds show too
    }

    var item: VoiceSet.Item? { VoiceSet.items.indices.contains(index) ? VoiceSet.items[index] : nil }
    /// A new setting starts with what to switch on or off.
    var introducing: Bool { item.map { !ready.contains($0.setting) } ?? false }

    func toggle() {
        guard let item, !saving else { return }
        if introducing { ready.insert(item.setting); return }
        recording ? finish() : begin(item)
    }

    private func begin(_ item: VoiceSet.Item) {
        message = ""; recorder.begin(); recording = true
        if item.sentence == nil {
            let w = DispatchWorkItem { [weak self] in self?.finish() }
            silenceEnds = w
            DispatchQueue.main.asyncAfter(deadline: .now() + VoiceSet.silence, execute: w)
        }
    }

    private func finish() {
        guard recording, let item else { return }
        silenceEnds?.cancel()
        recording = false; saving = true
        // A little more after the key: people press it on the last word.
        DispatchQueue.main.asyncAfter(deadline: .now() + (item.sentence == nil ? 0 : 0.4)) { [self] in
            let (take, rate) = recorder.end()
            saving = false
            let loud = take.map(abs).max() ?? 0
            guard Double(take.count) / rate >= 0.9 else { message = "That was too short. Try again."; return }
            guard loud > 0.0005 else { message = "The microphone gave only silence. Check which one is selected in System Settings > Sound."; return }
            do { try set.save(take, rate: rate, as: item) } catch { message = "Couldn't save: \(error.localizedDescription)"; return }
            message = loud > 0.98 ? "Saved, but it was very loud. Sit back a little, and redo it if you like." : ""
            index += 1
        }
    }

    func back() {
        guard !recording, !saving, index > 0 else { return }
        index -= 1; message = ""
        if let item { ready.insert(item.setting) }
    }
    func skip() { if !recording, !saving, index < VoiceSet.items.count { index += 1; message = "" } }
}

struct VoiceSetView: View {
    @ObservedObject var m: VoiceSetModel

    var body: some View {
        VStack(spacing: 18) {
            HStack {
                Text(m.item?.setting.title ?? "All done").font(.headline)
                Spacer()
                Text("\(min(m.index + 1, VoiceSet.items.count)) of \(VoiceSet.items.count)").foregroundStyle(.secondary).monospacedDigit()
            }
            ProgressView(value: Double(m.set.recorded), total: Double(VoiceSet.items.count))
            Group {
                if let item = m.item {
                    if m.introducing {
                        Text(item.setting.ask)
                    } else if let s = item.sentence {
                        Text("“\(s)”").font(.title2.weight(.semibold))
                    } else {
                        Text(m.recording ? "Say nothing…" : "First \(Int(VoiceSet.silence)) seconds without you talking, to hear the room.")
                    }
                } else {
                    Text("Thank you. \(m.set.recorded) of \(VoiceSet.items.count) recorded. They stay on this Mac.")
                }
            }
            .multilineTextAlignment(.center).frame(maxWidth: .infinity, minHeight: 84)
            Capsule().fill(.quaternary).frame(height: 6)
                .overlay(alignment: .leading) {
                    GeometryReader { g in Capsule().fill(m.recording ? Color.red : Color.secondary).frame(width: g.size.width * CGFloat(min(1, m.level * 8))) }
                }
                .accessibilityHidden(true)
            Text(m.message.isEmpty ? " " : m.message).font(.caption).foregroundStyle(.orange).lineLimit(2).frame(minHeight: 28)
            HStack {
                Button("Back") { m.back() }.disabled(m.index == 0 || m.recording)
                if m.item != nil { Button("Skip") { m.skip() }.disabled(m.recording) }
                Spacer()
                if m.set.recorded > 0 { Button("Show files") { NSWorkspace.shared.activateFileViewerSelecting([m.set.folder]) } }
                if m.item != nil {
                    Button { m.toggle() } label: {
                        Text(m.introducing ? "Ready" : m.recording ? "Stop" : m.saving ? "Saving" : "Record").frame(minWidth: 64)
                    }
                    .keyboardShortcut(.space, modifiers: []).buttonStyle(.borderedProminent).tint(m.recording ? .red : .accentColor)
                }
            }
            Text("Press space to start, read it as you'd say it to Daedalus, then space again.").font(.caption).foregroundStyle(.secondary)
        }
        .padding(24).frame(width: 520)
    }
}

/// The recorder's window. Daedalus doesn't listen while it's open, so "Open Zen" isn't carried out.
@MainActor
final class VoiceSetWindow: NSObject, NSWindowDelegate {
    static let shared = VoiceSetWindow()
    private var window: NSWindow?
    private(set) var model: VoiceSetModel?

    /// `set`, `microphone`: for tests.
    func open(_ set: VoiceSet = VoiceSet(), microphone: Bool = true) {
        if let window { window.makeKeyAndOrderFront(nil); NSApp.activate(); return }
        let m = VoiceSetModel(set)
        model = m
        AppModel.shared.recordingVoiceSet = true
        let w = NSWindow(contentViewController: NSHostingController(rootView: VoiceSetView(m: m)))
        w.title = "Record your voice"; w.styleMask = [.titled, .closable]; w.isReleasedWhenClosed = false; w.delegate = self; w.center()
        window = w
        w.makeKeyAndOrderFront(nil); NSApp.activate()
        guard microphone else { return }
        Listener.requestPermission { ok in
            Task { @MainActor in
                guard ok else { m.message = "Microphone access is off. Turn it on in System Settings > Privacy & Security > Microphone."; return }
                do { try m.recorder.start() } catch { m.message = error.localizedDescription; return }
                try? await Task.sleep(for: .seconds(1.5))
                let got = m.recorder.input
                AppModel.shared.log(String(format: "voice: recorder microphone %d samples at %.0f Hz, loudest %.4f", got.samples, got.rate, got.peak))
                if got.peak == 0 { m.message = "No sound is coming from the microphone. Check which one is selected in System Settings > Sound." }
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        model?.recorder.stop(); model = nil; window = nil
        AppModel.shared.recordingVoiceSet = false
        if CommandLine.arguments.contains("--voice-set") { NSApp.terminate(nil) }   // opened only for this
    }
}
