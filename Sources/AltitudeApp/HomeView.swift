import AltitudeCore
import AVFoundation
import SwiftUI

/// The main window: one short page. Type or open Daedalus; everything else lives in Settings.
struct HomeView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.openSettings) private var openSettings
    @State private var perms = Permissions()
    @State private var onboarding = !UserDefaults.standard.bool(forKey: "onboarded") && !CommandLine.arguments.contains("--demo")

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 14) {
                Image(nsImage: AltitudeLogo.image(size: 44)).resizable().frame(width: 44, height: 44).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Daedalus").font(.system(size: 20, weight: .medium))
                    Text("Say or type what to do. It clicks and types in your apps; move the mouse to take over.")
                        .font(.system(size: 13)).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Composer(placeholder: "What should Daedalus do?") { text in
                NSApp.keyWindow?.orderOut(nil)   // get out of the way of the apps it's about to use
                OverlayController.shared.show()
                model.send(text)
            }
            HStack(spacing: 12) {
                Button { OverlayController.shared.show(listen: true) } label: {
                    HStack(spacing: 8) { Text("Open Daedalus"); Keycap(text: HotKey.describe(model.settings.hotkey)) }
                }
                .buttonStyle(AltButtonStyle(kind: .secondary))
                Spacer()
                HStack(spacing: 6) { Keycap(text: "Esc Esc"); Text("stop").foregroundStyle(Palette.muted) }
                HStack(spacing: 6) { Keycap(text: "⌘D"); Text("voice").foregroundStyle(Palette.muted) }
            }
            .font(.system(size: 12))
            if !(perms.screen && perms.accessibility) {
                VStack(spacing: 4) {
                    AccessRow(title: "Screen", detail: "See what's on screen", ok: perms.screen) { PermissionHelper.shared.request(.screen); perms.refresh() }
                    AccessRow(title: "Control", detail: "Click and type", ok: perms.accessibility) { PermissionHelper.shared.request(.accessibility); perms.refresh() }
                }
                .padding(4)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Palette.card))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Palette.hairline))
            }
            HStack(spacing: 8) {
                Circle().fill(modelReady ? Palette.positive : Palette.caution).frame(width: 6, height: 6)
                Text(model.settings.active.name.components(separatedBy: " (").first ?? "").font(.system(size: 12, weight: .medium)).lineLimit(1)
                Text(model.settings.active.model.isEmpty ? "default model" : model.settings.active.model)
                    .font(.system(size: 11, design: .monospaced)).foregroundStyle(Palette.muted).lineLimit(1)
                Spacer()
                IconButton(symbol: "gearshape", label: "Settings") { openSettings() }.help("Settings (⌘,)")
            }
        }
        .padding(.horizontal, 24).padding(.top, 12).padding(.bottom, 16)
        .background(Palette.page.ignoresSafeArea())
        .tint(Palette.accent)
        .onAppear { perms.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .altitudePermissionGranted)) { _ in perms.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in perms.refresh() }
        .sheet(isPresented: $onboarding) { Onboarding { onboarding = false; UserDefaults.standard.set(true, forKey: "onboarded"); perms.refresh() } }
    }

    private var modelReady: Bool {
        let kind = model.settings.active.kind
        return kind.isCLI ? CLIModel.binary(kind) != nil : true
    }
}

struct IconButton: View {
    let symbol: String, label: String, action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 13))
                .foregroundStyle(hover ? Palette.text : Palette.muted)
                .frame(width: 28, height: 28)
                .background(RoundedRectangle(cornerRadius: 6).fill(hover ? Palette.raised : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { h in withAnimation(Motion.quick) { hover = h } }
        .accessibilityLabel(label)
    }
}

// MARK: Composer

/// The instruction field: text, mic, and send.
struct Composer: View {
    @EnvironmentObject var model: AppModel
    let placeholder: String
    let submit: (String) -> Void
    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 8) {
            TextField("", text: $draft, prompt: Text(placeholder).foregroundStyle(Palette.muted), axis: .vertical)
                .lineLimit(1...5)
                .textFieldStyle(.plain).font(.system(size: 15)).focused($focused)
                .onSubmit(send)
                .accessibilityLabel("Instruction")
            IconButton(symbol: "mic", label: "Speak") { model.startListening(); OverlayController.shared.show() }.help("Speak (⌘D)")
            Button(action: send) { Image(systemName: "arrow.up").font(.system(size: 13, weight: .semibold)) }
                .buttonStyle(AltButtonStyle(kind: .primary, height: 32))
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityLabel("Send")
        }
        .padding(.leading, 16).padding(.trailing, 8).padding(.vertical, 10)
        .frame(minHeight: 52)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Palette.card))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(focused ? Palette.accent.opacity(0.6) : Palette.hairline))
        .animation(Motion.quick, value: focused)
        .onAppear { focused = true }
    }

    func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        draft = ""
        submit(text)
    }
}

struct AccessRow: View {
    let title: String, detail: String, ok: Bool, action: () -> Void
    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(ok ? Palette.positive : Palette.caution).frame(width: 6, height: 6)
            VStack(alignment: .leading, spacing: 0) {
                Text(title).font(.system(size: 13, weight: .medium))
                Text(detail).font(.system(size: 12)).foregroundStyle(Palette.muted)
            }
            Spacer()
            if ok { Text("On").font(.system(size: 12)).foregroundStyle(Palette.muted) }
            else { Button("Allow", action: action).buttonStyle(AltButtonStyle(kind: .secondary, height: 24)) }
        }
        .padding(.horizontal, 8).frame(height: 44)
        .accessibilityElement(children: .combine)
        .accessibilityValue(ok ? "Granted" : "Not granted")
    }
}

struct Permissions {
    var screen = false, accessibility = false, mic = false
    mutating func refresh() {
        screen = Screen.hasPermission
        accessibility = InputDriver.isTrusted
        mic = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }
}

// MARK: Onboarding

/// First run: the three permissions and the shortcut, each optional except Screen + Control for acting.
struct Onboarding: View {
    let done: () -> Void
    @State private var perms = Permissions()
    private let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()   // only while this sheet is open

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            HStack(spacing: 16) {
                Image(nsImage: AltitudeLogo.image(size: 56)).resizable().frame(width: 56, height: 56).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Set up Daedalus").font(.system(size: 20, weight: .medium))
                    Text("It needs to see your screen and use your mouse and keyboard. Screen images and audio are never stored.")
                        .font(.system(size: 13)).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            VStack(spacing: 4) {
                AccessRow(title: "Screen Recording", detail: "See what's on screen", ok: perms.screen) { PermissionHelper.shared.request(.screen) }
                AccessRow(title: "Accessibility", detail: "Click and type for you", ok: perms.accessibility) { PermissionHelper.shared.request(.accessibility) }
                AccessRow(title: "Microphone", detail: "Optional, to talk to Daedalus", ok: perms.mic) { Listener.requestPermission { _ in } }
                HStack(spacing: 8) {
                    Color.clear.frame(width: 6, height: 6)
                    Text("Shortcut").font(.system(size: 13, weight: .medium))
                    Spacer()
                    ShortcutRecorder(key: \.hotkey)
                }
                .padding(.horizontal, 8).frame(height: 44)
            }
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Palette.card))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Palette.hairline))
            HStack {
                Spacer()
                Button("Get started", action: done).buttonStyle(AltButtonStyle(kind: .primary, height: 36)).keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 440)
        .background(Palette.page)
        .onAppear { perms.refresh() }
        .onReceive(tick) { _ in perms.refresh() }
    }
}
