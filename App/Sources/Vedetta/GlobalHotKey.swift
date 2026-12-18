import Carbon.HIToolbox
import Foundation

/// A system-wide hotkey through Carbon: unlike an NSEvent monitor it needs
/// no Accessibility grant and swallows the keystroke, so ⌥ Space does not
/// also type into Meet. Several can live at once (the CALL key and the
/// microphone key): one shared handler reads the pressed hotkey's id and
/// runs that one's action — the C callback cannot carry context.
@MainActor
final class GlobalHotKey {
    private let keyCode: UInt32
    private let modifiers: UInt32
    private let action: @MainActor () -> Void
    private let id: UInt32
    private var hotKey: EventHotKeyRef?
    nonisolated(unsafe) private static var registry: [UInt32: GlobalHotKey] = [:]
    nonisolated(unsafe) private static var handler: EventHandlerRef?
    nonisolated(unsafe) private static var nextId: UInt32 = 1

    init(keyCode: UInt32 = UInt32(kVK_Space), modifiers: UInt32 = UInt32(optionKey),
         action: @escaping @MainActor () -> Void) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.action = action
        id = Self.nextId
        Self.nextId += 1
    }

    func register() {
        guard hotKey == nil else { return }
        Self.installHandlerIfNeeded()
        let hotKeyId = EventHotKeyID(signature: OSType(0x4D57_4348), id: id)  // 'MWCH'
        let status = RegisterEventHotKey(keyCode, modifiers, hotKeyId, GetApplicationEventTarget(), 0, &hotKey)
        if status != noErr {
            NSLog("Vedetta: hotkey registration failed: %d", status)
            hotKey = nil
            return
        }
        Self.registry[id] = self
    }

    func unregister() {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = nil
        Self.registry[id] = nil
    }

    var isRegistered: Bool { hotKey != nil }

    private static func installHandlerIfNeeded() {
        guard handler == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let installed = InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var pressed = EventHotKeyID()
            let status = GetEventParameter(
                event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                nil, MemoryLayout<EventHotKeyID>.size, nil, &pressed
            )
            guard status == noErr else { return OSStatus(eventNotHandledErr) }
            let id = pressed.id
            DispatchQueue.main.async {
                MainActor.assumeIsolated { GlobalHotKey.registry[id]?.action() }
            }
            return noErr
        }, 1, &spec, nil, &handler)
        if installed != noErr {
            NSLog("Vedetta: hotkey handler failed: %d", installed)
            handler = nil
        }
    }
}
