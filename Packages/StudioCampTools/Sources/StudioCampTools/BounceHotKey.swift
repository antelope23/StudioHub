import Carbon

private let bounceHotKeySignature: OSType = 0x53544842 // STHB

@MainActor final class BounceHotKey {
    private let registration: Registration

    init(released: @escaping @Sendable () -> Void) throws {
        registration = try Registration(released: released)
    }

    func cancel() {
        registration.cancel()
    }

    deinit {
        Task { @MainActor [registration] in registration.cancel() }
    }

    @MainActor private final class Registration {
        private let callback: BounceHotKeyCallback
        private var key: EventHotKeyRef?
        private var handler: EventHandlerRef?

        init(released: @escaping @Sendable () -> Void) throws {
            callback = BounceHotKeyCallback(released: released)
            let target = GetApplicationEventTarget()
            var event = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
            let installation = InstallEventHandler(
                target, receiveBounceHotKey, 1, &event, Unmanaged.passUnretained(callback).toOpaque(), &handler
            )
            guard installation == noErr else { throw CampBounceError.hotKeyRegistrationFailed(installation) }

            let id = EventHotKeyID(signature: bounceHotKeySignature, id: 1)
            let status = RegisterEventHotKey(
                UInt32(kVK_ANSI_B), UInt32(cmdKey | shiftKey), id, target, OptionBits(kEventHotKeyExclusive), &key
            )
            guard status == noErr else {
                cancel()
                throw CampBounceError.hotKeyRegistrationFailed(status)
            }
        }

        func cancel() {
            if let key { UnregisterEventHotKey(key) }
            if let handler { RemoveEventHandler(handler) }
            key = nil
            handler = nil
        }
    }
}

private final class BounceHotKeyCallback {
    let released: @Sendable () -> Void

    init(released: @escaping @Sendable () -> Void) {
        self.released = released
    }
}

private func receiveBounceHotKey(
    _ handler: EventHandlerCallRef?, _ event: EventRef?, _ info: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let event, let info else { return OSStatus(eventNotHandledErr) }
    var id = EventHotKeyID()
    let status = GetEventParameter(
        event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
        nil, MemoryLayout<EventHotKeyID>.size, nil, &id
    )
    guard status == noErr, id.signature == bounceHotKeySignature, id.id == 1 else {
        return OSStatus(eventNotHandledErr)
    }
    Unmanaged<BounceHotKeyCallback>.fromOpaque(info).takeUnretainedValue().released()
    return noErr
}
