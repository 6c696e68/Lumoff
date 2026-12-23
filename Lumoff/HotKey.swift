import Carbon.HIToolbox
import Foundation

/// Global hotkey through Carbon RegisterEventHotKey. Needs no Accessibility permission.
final class HotKey {
    fileprivate static let signature: OSType = 0x4C4F4646 // 'LOFF'
    fileprivate static let identifier: UInt32 = 1

    private let keyCode: UInt32
    private let modifiers: UInt32
    private let onPress: @MainActor () -> Void
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?

    init(keyCode: UInt32, modifiers: UInt32, onPress: @escaping @MainActor () -> Void) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.onPress = onPress
    }

    /// Control Option Command D, the toggle-all hotkey.
    static func toggleAll(onPress: @escaping @MainActor () -> Void) -> HotKey {
        HotKey(
            keyCode: UInt32(kVK_ANSI_D),
            modifiers: UInt32(cmdKey | optionKey | controlKey),
            onPress: onPress
        )
    }

    deinit {
        unregister()
    }

    /// Registers the hotkey. Returns false when Carbon refuses the key combination.
    @discardableResult
    func register() -> Bool {
        if hotKeyRef != nil { return true }
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let pointer = Unmanaged.passUnretained(self).toOpaque()
        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            hotKeyEventHandler,
            1,
            &eventType,
            pointer,
            &handlerRef
        )
        guard installStatus == noErr else {
            handlerRef = nil
            return false
        }
        let hotKeyID = EventHotKeyID(signature: Self.signature, id: Self.identifier)
        let registerStatus = RegisterEventHotKey(
            keyCode,
            modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
        guard registerStatus == noErr else {
            if let handlerRef {
                RemoveEventHandler(handlerRef)
            }
            handlerRef = nil
            hotKeyRef = nil
            return false
        }
        return true
    }

    func unregister() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        if let handlerRef {
            RemoveEventHandler(handlerRef)
            self.handlerRef = nil
        }
    }

    fileprivate func handlePress() {
        MainActor.assumeIsolated {
            onPress()
        }
    }
}

private func hotKeyEventHandler(
    _ nextHandler: EventHandlerCallRef?,
    _ event: EventRef?,
    _ userData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let event, let userData else { return OSStatus(eventNotHandledErr) }
    var hotKeyID = EventHotKeyID()
    let status = GetEventParameter(
        event,
        EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &hotKeyID
    )
    guard status == noErr else { return status }
    let hotKey = Unmanaged<HotKey>.fromOpaque(userData).takeUnretainedValue()
    guard hotKeyID.signature == HotKey.signature, hotKeyID.id == HotKey.identifier else {
        return OSStatus(eventNotHandledErr)
    }
    hotKey.handlePress()
    return noErr
}
