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

extension CoreAudioHAL {
    func defaultInputDevice() throws -> AudioObjectID {
        try property(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice, initial: 0)
    }

    func processObjects() throws -> [AudioObjectID] {
        try objectIDs(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList)
    }

    func processExpectsOutput(_ process: AudioObjectID) -> Bool {
        guard (try? property(process, kAudioProcessPropertyIsRunning, initial: UInt32(0))) == 1 else { return false }
        return (try? objectIDs(process, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeOutput))
            .map { !$0.isEmpty } ?? false
    }

    func objectExists(_ object: AudioObjectID) -> Bool {
        var address = halAddress(kAudioObjectPropertyClass)
        var size = UInt32(MemoryLayout<AudioClassID>.size)
        var kind: AudioClassID = 0
        let status = AudioObjectGetPropertyData(object, &address, 0, nil, &size, &kind)
        return status != kAudioHardwareBadObjectError && status != kAudioHardwareBadDeviceError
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
