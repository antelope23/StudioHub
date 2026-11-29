import Carbon
import Foundation

private let shadowPlayHotKeySignature: OSType = 0x53544853 // STHS

extension ProcessTapEngine {
    /// Keep the returned registration alive for as long as the global ⌘⇧S shortcut is enabled.
    @MainActor
    public func registerShadowPlayHotKey(
        ssdRoot: URL? = nil,
        completion: @escaping @MainActor @Sendable (Result<URL, any Error>) -> Void
    ) throws -> ShadowPlayHotKey {
        try registerShadowPlayHotKey {
            Task {
                do {
                    let url = try await self.exportShadowPlay(to: ssdRoot)
                    completion(.success(url))
                } catch {
                    completion(.failure(error))
                }
            }
        }
    }

    /// Handle the same global shortcut with settings and metadata resolved by the host.
    @MainActor
    public func registerShadowPlayHotKey(
        onTrigger: @escaping @MainActor @Sendable () -> Void
    ) throws -> ShadowPlayHotKey {
        try ShadowPlayHotKey {
            Task { @MainActor in onTrigger() }
        }
    }
}

@MainActor public final class ShadowPlayHotKey {
    private let registration: Registration

    init(released: @escaping @Sendable () -> Void) throws {
        registration = try Registration(released: released)
    }

    public func cancel() { registration.cancel() }

    deinit { Task { @MainActor [registration] in registration.cancel() } }

    @MainActor private final class Registration {
        private let callback: ShadowPlayHotKeyCallback
        private var key: EventHotKeyRef?
        private var handler: EventHandlerRef?

        init(released: @escaping @Sendable () -> Void) throws {
            callback = ShadowPlayHotKeyCallback(released: released)
            let target = GetApplicationEventTarget()
            var event = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
            let install = InstallEventHandler(
                target, receiveShadowPlayHotKey, 1, &event, Unmanaged.passUnretained(callback).toOpaque(), &handler
            )
            guard install == noErr else { throw ShadowPlayError.hotKeyRegistrationFailed(install) }

            let id = EventHotKeyID(signature: shadowPlayHotKeySignature, id: 1)
            let status = RegisterEventHotKey(
                UInt32(kVK_ANSI_S), UInt32(cmdKey | shiftKey), id, target, OptionBits(kEventHotKeyExclusive), &key
            )
            guard status == noErr else {
                cancel()
                throw ShadowPlayError.hotKeyRegistrationFailed(status)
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

private final class ShadowPlayHotKeyCallback {
    let released: @Sendable () -> Void

    init(released: @escaping @Sendable () -> Void) { self.released = released }
}

private func receiveShadowPlayHotKey(
    _ handler: EventHandlerCallRef?, _ event: EventRef?, _ info: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let event, let info else { return OSStatus(eventNotHandledErr) }
    var id = EventHotKeyID()
    let status = GetEventParameter(
        event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
        nil, MemoryLayout<EventHotKeyID>.size, nil, &id
    )
    guard status == noErr, id.signature == shadowPlayHotKeySignature, id.id == 1 else {
        return OSStatus(eventNotHandledErr)
    }
    Unmanaged<ShadowPlayHotKeyCallback>.fromOpaque(info).takeUnretainedValue().released()
    return noErr
}
