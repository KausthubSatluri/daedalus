import AppKit
import AltitudeCore

/// The MacBook's microphone key (F5, the Dictation key) mutes and unmutes Daedalus instead of starting Dictation.
/// It isn't an ordinary key a shortcut can claim, so an event tap catches it (uses the Accessibility permission Daedalus already has).
/// Plain F5 counts too, for when the top row is set to work as standard function keys.
@MainActor
final class MicKey {
    static let shared = MicKey()
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var lastTry = Date.distantPast

    /// Key codes the mic key arrives as: 176 on Apple silicon MacBooks; 96 is F5 itself.
    nonisolated static let dictation: Int64 = 176, f5: Int64 = 96

    private weak var model: AppModel?

    /// Called with the model itself: this runs while AppModel.shared is still being made.
    func update(_ model: AppModel) {
        self.model = model
        let want = model.settings.micKeyMutes
        if want, tap == nil { start() } else if !want, tap != nil { stop() }
    }

    private func start() {
        guard let model else { return }
        guard Date().timeIntervalSince(lastTry) > 5 else { return }   // settings change often; don't retry a refused tap each time
        lastTry = Date()
        let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue) | (1 << 14)   // 14: system-defined (media keys)
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                        eventsOfInterest: mask, callback: MicKey.callback, userInfo: nil) else {
            model.log("mic key: can't watch for it (needs Accessibility)"); return
        }
        tap = t
        source = CFMachPortCreateRunLoopSource(nil, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        model.log("mic key: mutes the microphone")
    }

    private func stop() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false); CFMachPortInvalidate(tap) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        tap = nil; source = nil
    }

    private nonisolated static let callback: CGEventTapCallBack = { _, type, event, _ in
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            Task { @MainActor in if let t = MicKey.shared.tap { CGEvent.tapEnable(tap: t, enable: true) } }
            return Unmanaged.passUnretained(event)
        }
        if type.rawValue == 14 {
            // Media keys come this way; note any we don't know, in case this Mac's mic key is one of them.
            if let e = NSEvent(cgEvent: event), e.subtype.rawValue == 8 {
                let key = (e.data1 & 0xFFFF0000) >> 16, down = (e.data1 & 0xFF00) >> 8 == 0x0A
                if down, ![0, 1, 2, 3, 7, 16, 17, 18, 19, 20, 21, 22, 23].contains(key) {
                    Task { @MainActor in AppModel.shared.log("mic key: saw media key \(key)") }
                }
            }
            return Unmanaged.passUnretained(event)
        }
        guard type == .keyDown || type == .keyUp else { return Unmanaged.passUnretained(event) }
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        let mods = event.flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift])
        guard code == dictation || (code == f5 && mods.isEmpty) else { return Unmanaged.passUnretained(event) }
        if type == .keyDown, event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
            Task { @MainActor in AppModel.shared.log("mic key: pressed (\(code))"); AppModel.shared.toggleMute() }
        }
        return nil   // swallowed: Dictation doesn't start
    }
}
