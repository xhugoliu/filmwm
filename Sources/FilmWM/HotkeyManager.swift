import Carbon
import Foundation
import FilmWMCore

/// RAII owner of Carbon's `EventHandlerRef` and registered `EventHotKeyRef` handles.
/// Unregisters all hotkeys and removes the event handler before deallocating so Carbon's
/// `userData` pointer can never dangle even if `HotkeyManager.stop()` was not called explicitly.
private final class CarbonHotkeyRegistration {
    var eventHandlerRef: EventHandlerRef?
    var registeredRefs: [EventHotKeyRef] = []
    weak var owner: HotkeyManager?

    func unregisterHotKeys() {
        for ref in registeredRefs {
            UnregisterEventHotKey(ref)
        }
        registeredRefs.removeAll()
    }

    func invalidate() {
        unregisterHotKeys()
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
            eventHandlerRef = nil
        }
        owner = nil
    }

    deinit {
        invalidate()
    }
}

/// Lightweight global hotkey manager using Carbon `RegisterEventHotKey`.
/// Registers only explicitly configured bindings; requires zero Input Monitoring permission
/// and never intercepts unrelated keyboard input.
@MainActor
final class HotkeyManager {
    fileprivate static let signature: OSType = 0x464C_4D57 // 'FLMW'

    private let registration = CarbonHotkeyRegistration()
    private var actionByHotKeyID: [UInt32: Action] = [:]
    private let onAction: @MainActor (Action) -> Void

    init(onAction: @escaping @MainActor (Action) -> Void) {
        self.onAction = onAction
        self.registration.owner = self
        installHandler()
    }

    func stop() {
        registration.invalidate()
        actionByHotKeyID.removeAll()
    }

    func update(hotkeys: [Action: HotkeySpec]) {
        registration.unregisterHotKeys()
        actionByHotKeyID.removeAll()

        var nextID: UInt32 = 1
        for action in Action.allCases {
            guard let spec = hotkeys[action] else { continue }
            var hotKeyRef: EventHotKeyRef?
            let hotKeyID = EventHotKeyID(signature: Self.signature, id: nextID)
            let status = RegisterEventHotKey(
                spec.keyCode,
                carbonModifiers(from: spec.modifiers),
                hotKeyID,
                GetApplicationEventTarget(),
                0,
                &hotKeyRef
            )
            if status == noErr, let ref = hotKeyRef {
                registration.registeredRefs.append(ref)
                actionByHotKeyID[nextID] = action
                nextID += 1
            } else {
                Log.warn("Failed to register hotkey \(spec.canonicalString) for \(action.rawValue) (OSStatus \(status))")
            }
        }
    }

    private func installHandler() {
        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let userData = Unmanaged.passUnretained(registration).toOpaque()
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData -> OSStatus in
                guard let event, let userData else { return OSStatus(eventNotHandledErr) }
                var hotKeyID = EventHotKeyID()
                let err = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                guard err == noErr else { return err }
                guard hotKeyID.signature == HotkeyManager.signature else {
                    return OSStatus(eventNotHandledErr)
                }
                let owner = Unmanaged<CarbonHotkeyRegistration>.fromOpaque(userData).takeUnretainedValue().owner
                MainActor.assumeIsolated {
                    owner?.handleHotKey(id: hotKeyID.id)
                }
                return noErr
            },
            1,
            &eventSpec,
            userData,
            &registration.eventHandlerRef
        )
        if status != noErr {
            Log.error("Failed to install Carbon hotkey handler (OSStatus \(status))")
        }
    }

    fileprivate func handleHotKey(id: UInt32) {
        guard let action = actionByHotKeyID[id] else { return }
        onAction(action)
    }

    private func carbonModifiers(from flags: ModifierFlags) -> UInt32 {
        var out: UInt32 = 0
        if flags.contains(.control) { out |= UInt32(controlKey) }
        if flags.contains(.option) { out |= UInt32(optionKey) }
        if flags.contains(.shift) { out |= UInt32(shiftKey) }
        if flags.contains(.command) { out |= UInt32(cmdKey) }
        return out
    }
}
