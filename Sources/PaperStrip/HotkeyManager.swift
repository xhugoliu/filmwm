import Carbon
import Foundation
import PaperStripCore

/// Lightweight global hotkey manager using Carbon `RegisterEventHotKey`.
/// Registers only explicitly configured bindings; requires zero Input Monitoring permission
/// and never intercepts unrelated keyboard input.
@MainActor
final class HotkeyManager {
    private static let signature: OSType = 0x5053_5452 // 'PSTR'

    private var eventHandlerRef: EventHandlerRef?
    private var registeredRefs: [EventHotKeyRef] = []
    private var actionByHotKeyID: [UInt32: Action] = [:]
    private let onAction: @MainActor (Action) -> Void

    init(onAction: @escaping @MainActor (Action) -> Void) {
        self.onAction = onAction
        installHandler()
    }

    func stop() {
        for ref in registeredRefs {
            UnregisterEventHotKey(ref)
        }
        registeredRefs.removeAll()
        actionByHotKeyID.removeAll()
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
            eventHandlerRef = nil
        }
    }

    func update(hotkeys: [Action: HotkeySpec]) {
        for ref in registeredRefs {
            UnregisterEventHotKey(ref)
        }
        registeredRefs.removeAll()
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
                registeredRefs.append(ref)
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
        let userData = Unmanaged.passUnretained(self).toOpaque()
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
                let manager = Unmanaged<HotkeyManager>.fromOpaque(userData).takeUnretainedValue()
                MainActor.assumeIsolated {
                    manager.handleHotKey(id: hotKeyID.id)
                }
                return noErr
            },
            1,
            &eventSpec,
            userData,
            &eventHandlerRef
        )
        if status != noErr {
            Log.error("Failed to install Carbon hotkey handler (OSStatus \(status))")
        }
    }

    private func handleHotKey(id: UInt32) {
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
