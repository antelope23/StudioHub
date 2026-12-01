import CoreAudio
import Dispatch

struct HALProperty: Hashable, Sendable {
    let object: AudioObjectID
    let selector: AudioObjectPropertySelector
    let scope: AudioObjectPropertyScope

    init(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
         scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) {
        self.object = object
        self.selector = selector
        self.scope = scope
    }

    static func system(_ selector: AudioObjectPropertySelector) -> Self {
        Self(AudioObjectID(kAudioObjectSystemObject), selector)
    }
}

struct HALObservation {
    // Removal uses the same Core Audio block and serial queue as registration.
    let remove: () -> Void
}

protocol AudioHALListening: Sendable {
    func listen(to property: HALProperty, queue: DispatchQueue, change: @escaping @Sendable () -> Void) throws
        -> HALObservation
    func objectExists(_ object: AudioObjectID) -> Bool
    func defaultInputDevice() throws -> AudioObjectID
    func processObjects() throws -> [AudioObjectID]
}

/// Confined to the owner's control queue. Generations discard already queued notifications.
struct HALObservations {
    private struct Watch {
        let id: UInt64
        let observation: HALObservation
    }

    private var watches: [HALProperty: Watch] = [:]
    private var nextID: UInt64 = 0

    func contains(_ property: HALProperty) -> Bool { watches[property] != nil }

    func isCurrent(_ property: HALProperty, id: UInt64) -> Bool { watches[property]?.id == id }

    mutating func update(
        _ properties: [HALProperty], hal: any AudioHALListening, queue: DispatchQueue,
        change: @escaping @Sendable (HALProperty, UInt64) -> Void
    ) {
        let desired = Set(properties)
        for property in Array(watches.keys) where !desired.contains(property) {
            let observation = watches.removeValue(forKey: property)?.observation
            if hal.objectExists(property.object) { observation?.remove() }
        }
        for property in properties where watches[property] == nil {
            guard hal.objectExists(property.object) else { continue }
            nextID &+= 1
            let id = nextID
            if let observation = try? hal.listen(to: property, queue: queue, change: { change(property, id) }) {
                watches[property] = Watch(id: id, observation: observation)
            }
        }
    }

    mutating func cancel(hal: any AudioHALListening) {
        for (property, watch) in watches where hal.objectExists(property.object) {
            watch.observation.remove()
        }
        invalidate()
    }

    /// The service reset invalidates all registrations and their object IDs.
    mutating func invalidate() { watches.removeAll() }
}

extension CoreAudioHAL {
    func defaultInputDevice() throws -> AudioObjectID {
        try property(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice, initial: 0)
    }

    func processObjects() throws -> [AudioObjectID] {
        try objectIDs(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList)
    }

    func processExpectsOutput(_ process: AudioObjectID) -> Bool {
        guard objectExists(process),
              (try? property(process, kAudioProcessPropertyIsRunning, initial: UInt32(0))) == 1 else { return false }
        return (try? objectIDs(process, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeOutput))
            .map { !$0.isEmpty } ?? false
    }

    func objectExists(_ object: AudioObjectID) -> Bool {
        guard object != kAudioObjectUnknown else { return false }
        var address = halAddress(kAudioObjectPropertyClass)
        return AudioObjectHasProperty(object, &address)
    }

    func listen(to property: HALProperty, queue: DispatchQueue, change: @escaping @Sendable () -> Void) throws
        -> HALObservation {
        let block: AudioObjectPropertyListenerBlock = { _, _ in change() }
        var address = halAddress(property.selector, scope: property.scope)
        try check(AudioObjectAddPropertyListenerBlock(property.object, &address, queue, block))
        return HALObservation {
            var address = halAddress(property.selector, scope: property.scope)
            AudioObjectRemovePropertyListenerBlock(property.object, &address, queue, block)
        }
    }
}
