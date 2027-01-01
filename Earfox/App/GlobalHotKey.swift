import Carbon.HIToolbox

/// Raccourci clavier global, actif même quand Earfox est en arrière-plan. Passe par `RegisterEventHotKey`
/// (Carbon), qui ne demande aucune autorisation, contrairement à la surveillance du clavier.
final class GlobalHotKey: HotKeyRegistration {
    /// Signature des raccourcis d'Earfox (« EfHk »).
    nonisolated fileprivate static let signature: OSType = 0x4566_486B
    private static var actions: [UInt32: () -> Void] = [:]
    private static var nextID: UInt32 = 1
    private static var handlerInstalled = false

    private var reference: EventHotKeyRef?
    private let id: UInt32

    /// Nil si le raccourci est déjà pris par une autre app ou si le système le refuse.
    init?(keyCode: UInt32, modifiers: UInt32, action: @escaping () -> Void) {
        guard Self.installHandlerIfNeeded() else { return nil }
        id = Self.nextID
        Self.nextID += 1
        var reference: EventHotKeyRef?
        let status = RegisterEventHotKey(
            keyCode, modifiers,
            EventHotKeyID(signature: Self.signature, id: id),
            GetApplicationEventTarget(), 0, &reference
        )
        guard status == noErr, let reference else { return nil }
        self.reference = reference
        Self.actions[id] = action
    }

    /// Libère le raccourci.
    func unregister() {
        guard let reference else { return }
        UnregisterEventHotKey(reference)
        self.reference = nil
        Self.actions[id] = nil
    }

    fileprivate static func fire(_ id: UInt32) {
        actions[id]?()
    }

    private static func installHandlerIfNeeded() -> Bool {
        if handlerInstalled { return true }
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(GetApplicationEventTarget(), hotKeyHandler, 1, &eventType, nil, nil)
        handlerInstalled = status == noErr
        return handlerInstalled
    }
}

/// Appelé par Carbon sur le fil principal (cible d'événements de l'application).
private nonisolated func hotKeyHandler(
    _ next: EventHandlerCallRef?, _ event: EventRef?, _ userData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let event else { return OSStatus(eventNotHandledErr) }
    var hotKeyID = EventHotKeyID()
    let status = GetEventParameter(
        event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
        nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID
    )
    guard status == noErr, hotKeyID.signature == GlobalHotKey.signature else { return OSStatus(eventNotHandledErr) }
    let id = hotKeyID.id
    MainActor.assumeIsolated { GlobalHotKey.fire(id) }
    return noErr
}
