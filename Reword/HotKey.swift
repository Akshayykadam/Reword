import AppKit
import Carbon.HIToolbox

@MainActor
final class HotKey {
    static let display = "⌥⇧W"
    private var reference: EventHotKeyRef?
    private var handler: EventHandlerRef?

    func register() -> Bool {
        if reference != nil { return true }
        if handler == nil {
            var event = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            let installed = InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
                Task { @MainActor in (NSApplication.shared.delegate as? AppDelegate)?.openWritingTools() }
                return noErr
            }, 1, &event, nil, &handler)
            guard installed == noErr else { return false }
        }
        let identifier = EventHotKeyID(signature: 0x52575244, id: 1)
        return RegisterEventHotKey(UInt32(kVK_ANSI_W), UInt32(optionKey | shiftKey),
                                   identifier, GetApplicationEventTarget(), 0, &reference) == noErr
    }

    func pause() {
        if let reference { UnregisterEventHotKey(reference) }
        reference = nil
    }

    func unregister() {
        pause()
        if let handler { RemoveEventHandler(handler) }
        handler = nil
    }
}
