import Carbon.HIToolbox

/// Registers system-wide keyboard shortcuts and runs their actions.
final class GlobalShortcutCenter {
    enum Action: UInt32 {
        case toggleTimeline = 1
        case toggleMarker
    }

    static let shared = GlobalShortcutCenter()

    private var handlers: [UInt32: () -> Void] = [:]
    private var registrations: [UInt32: EventHotKeyRef] = [:]
    private static let signature: OSType = 0x52574E44 // 'RWND'

    private init() {
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hotKeyID = EventHotKeyID()
            GetEventParameter(
                event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID
            )
            let id = hotKeyID.id
            // Carbon delivers hot key events on the main thread.
            MainActor.assumeIsolated { GlobalShortcutCenter.shared.handlers[id]?() }
            return noErr
        }, 1, &eventType, nil, nil)
    }

    /// Binds `shortcut` to `action`, replacing its previous shortcut. Pass `nil` to unbind.
    func set(_ shortcut: Shortcut?, for action: Action, handler: @escaping () -> Void) {
        if let registration = registrations.removeValue(forKey: action.rawValue) {
            UnregisterEventHotKey(registration)
        }
        handlers[action.rawValue] = handler
        guard let shortcut else { return }
        var reference: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: Self.signature, id: action.rawValue)
        RegisterEventHotKey(shortcut.keyCode, shortcut.carbonModifiers, hotKeyID, GetApplicationEventTarget(), 0, &reference)
        registrations[action.rawValue] = reference
    }
}
