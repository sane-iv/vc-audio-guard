import AppKit
import Carbon.HIToolbox

/// One global hotkey through Carbon's RegisterEventHotKey, which needs no
/// Accessibility permission.
@MainActor
final class HotKey {
    private var reference: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private let action: @MainActor () -> Void
    private static var instance: HotKey?

    init(action: @escaping @MainActor () -> Void) {
        self.action = action
        HotKey.instance = self
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            MainActor.assumeIsolated { HotKey.instance?.action() }
            return noErr
        }, 1, &spec, nil, &handler)
    }

    /// Returns false if the combination is taken by another app.
    @discardableResult
    func register(_ spec: HotKeySpec?) -> Bool {
        if let reference { UnregisterEventHotKey(reference) }
        reference = nil
        guard let spec else { return true }
        let id = EventHotKeyID(signature: OSType(0x5643_4147), id: 1) // 'VCAG'
        let status = RegisterEventHotKey(spec.keyCode, spec.carbonModifiers, id, GetApplicationEventTarget(), 0, &reference)
        return status == noErr
    }

    /// Converts an NSEvent key-down into a spec, or nil if it has no modifier.
    static func spec(from event: NSEvent) -> HotKeySpec? {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard !flags.isEmpty, !flags.subtracting(.shift).isEmpty else { return nil }
        var carbon: UInt32 = 0
        var display = ""
        if flags.contains(.control) { carbon |= UInt32(controlKey); display += "⌃" }
        if flags.contains(.option) { carbon |= UInt32(optionKey); display += "⌥" }
        if flags.contains(.shift) { carbon |= UInt32(shiftKey); display += "⇧" }
        if flags.contains(.command) { carbon |= UInt32(cmdKey); display += "⌘" }
        let key = event.charactersIgnoringModifiers?.uppercased() ?? "?"
        display += Self.keyName(code: event.keyCode) ?? key
        return HotKeySpec(keyCode: UInt32(event.keyCode), carbonModifiers: carbon, display: display)
    }

    private static func keyName(code: UInt16) -> String? {
        switch Int(code) {
        case kVK_Space: "Space"
        case kVK_Return: "↩"
        case kVK_Delete: "⌫"
        case kVK_Escape: "⎋"
        default: nil
        }
    }
}
