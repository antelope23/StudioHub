import CoreAudio
import CStudioCapture
import Foundation

protocol ProcessTapHAL: AudioHALListening {
    func defaultOutputDevice() throws -> AudioObjectID
    func activeSubdevices(of device: AudioObjectID) throws -> [AudioObjectID]?
    func deviceUID(_ device: AudioObjectID) throws -> String
    func processObject(for pid: pid_t) throws -> AudioObjectID
    func processExpectsOutput(_ process: AudioObjectID) -> Bool
    func createTap(excluding process: AudioObjectID) throws -> AudioObjectID
    func tapUID(_ tap: AudioObjectID) throws -> String
    func tapFormat(_ tap: AudioObjectID) throws -> AudioStreamBasicDescription
    func createAggregate(_ configuration: CaptureAggregateConfiguration) throws -> AudioObjectID
    func tapStreamPlan(device: AudioObjectID) throws -> TapStreamPlan
    func createIOProc(device: AudioObjectID, context: UnsafeMutableRawPointer) throws -> AudioDeviceIOProcID
    func setStreamUsage(device: AudioObjectID, ioProc: AudioDeviceIOProcID, scope: AudioObjectPropertyScope,
                        enabled: [Bool]) throws
    func start(device: AudioObjectID, ioProc: AudioDeviceIOProcID) throws
    func stop(device: AudioObjectID, ioProc: AudioDeviceIOProcID) throws
    func destroyIOProc(device: AudioObjectID, ioProc: AudioDeviceIOProcID) throws
    func destroyAggregate(_ device: AudioObjectID) throws
    func destroyTap(_ tap: AudioObjectID) throws
}

struct CaptureAggregateConfiguration {
    let uid = UUID().uuidString
    let tapUID: String
    let subdeviceUIDs: [String]

    var description: [String: Any] {
        return [
            kAudioAggregateDeviceUIDKey: uid,
            kAudioAggregateDeviceNameKey: "StudioHub System Audio",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceSubDeviceListKey: subdeviceUIDs.enumerated().map { index, uid in
                [kAudioSubDeviceUIDKey: uid, kAudioSubDeviceDriftCompensationKey: index != 0]
            },
            kAudioAggregateDeviceMainSubDeviceKey: subdeviceUIDs[0],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: tapUID,
                kAudioSubTapDriftCompensationKey: true,
            ]],
        ]
    }
}

struct CoreAudioHAL: ProcessTapHAL {
    func defaultOutputDevice() throws -> AudioObjectID {
        try property(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, initial: 0)
    }

    func activeSubdevices(of device: AudioObjectID) throws -> [AudioObjectID]? {
        let kind: AudioClassID = try property(device, kAudioObjectPropertyClass, initial: 0)
        guard kind == kAudioAggregateDeviceClassID else { return nil }
        var children = try objectIDs(device, kAudioAggregateDevicePropertyActiveSubDeviceList)
        // Keep the user's clock master first as each aggregate is reduced to devices.
        if let mainUID = try? string(device, kAudioAggregateDevicePropertyMainSubDevice),
           let index = children.firstIndex(where: { objectExists($0) && (try? deviceUID($0)) == mainUID }) {
            children.insert(children.remove(at: index), at: 0)
        }
        return children
    }

    func deviceUID(_ device: AudioObjectID) throws -> String {
        try string(device, kAudioDevicePropertyDeviceUID)
    }

    func processObject(for pid: pid_t) throws -> AudioObjectID {
        var pid = pid
        return try withUnsafeBytes(of: &pid) { qualifier in
            try property(
                AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyTranslatePIDToProcessObject,
                initial: 0, qualifier: qualifier
            )
        }
    }

    func createTap(excluding process: AudioObjectID) throws -> AudioObjectID {
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [process])
        description.name = "StudioHub System Audio"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        var tap = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateProcessTap(description, &tap))
        return tap
    }

    func tapUID(_ tap: AudioObjectID) throws -> String { try string(tap, kAudioTapPropertyUID) }

    func tapFormat(_ tap: AudioObjectID) throws -> AudioStreamBasicDescription {
        try property(tap, kAudioTapPropertyFormat, initial: AudioStreamBasicDescription())
    }

    func createAggregate(_ configuration: CaptureAggregateConfiguration) throws -> AudioObjectID {
        var device = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateAggregateDevice(configuration.description as CFDictionary, &device))
        return device
    }

    func createIOProc(device: AudioObjectID, context: UnsafeMutableRawPointer) throws -> AudioDeviceIOProcID {
        var ioProc: AudioDeviceIOProcID?
        try check(AudioDeviceCreateIOProcID(device, studio_capture_io_proc, context, &ioProc))
        guard let ioProc else { throw AudioCaptureError.coreAudio(kAudioHardwareIllegalOperationError) }
        return ioProc
    }

    func setStreamUsage(
        device: AudioObjectID, ioProc: AudioDeviceIOProcID, scope: AudioObjectPropertyScope, enabled: [Bool]
    ) throws {
        try enabled.withUnsafeBufferPointer { flags in
            guard let base = flags.baseAddress, !flags.isEmpty else { return }
            try check(studio_capture_set_stream_usage(device, ioProc, scope, base, flags.count))
        }
    }

    func start(device: AudioObjectID, ioProc: AudioDeviceIOProcID) throws {
        try check(AudioDeviceStart(device, ioProc))
    }

    func stop(device: AudioObjectID, ioProc: AudioDeviceIOProcID) throws {
        try check(AudioDeviceStop(device, ioProc))
    }

    func destroyIOProc(device: AudioObjectID, ioProc: AudioDeviceIOProcID) throws {
        try check(AudioDeviceDestroyIOProcID(device, ioProc))
    }

    func destroyAggregate(_ device: AudioObjectID) throws { try check(AudioHardwareDestroyAggregateDevice(device)) }
    func destroyTap(_ tap: AudioObjectID) throws { try check(AudioHardwareDestroyProcessTap(tap)) }
}

func isStereoFloatPCM(_ format: AudioStreamBasicDescription) -> Bool {
    let required = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked
    let incompatible = kAudioFormatFlagIsNonInterleaved | kAudioFormatFlagIsBigEndian
    return format.mFormatID == kAudioFormatLinearPCM
        && format.mFormatFlags & required == required
        && format.mFormatFlags & incompatible == 0
        && format.mChannelsPerFrame == 2
        && format.mBitsPerChannel == 32
        && format.mBytesPerFrame == 8
}

func halAddress(
    _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}

func check(_ status: OSStatus) throws {
    guard status == noErr else { throw AudioCaptureError.coreAudio(status) }
}

extension CoreAudioHAL {
    func property<T>(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, initial: T,
        qualifier: UnsafeRawBufferPointer = .init(start: nil, count: 0)
    ) throws -> T {
        var address = halAddress(selector, scope: scope)
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        try withUnsafeMutableBytes(of: &value) {
            try check(AudioObjectGetPropertyData(
                object, &address, UInt32(qualifier.count), qualifier.baseAddress, &size, $0.baseAddress!
            ))
        }
        guard size == MemoryLayout<T>.size else { throw AudioCaptureError.invalidHALProperty(selector) }
        return value
    }

    func objectIDs(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) throws -> [AudioObjectID] {
        var address = halAddress(selector, scope: scope)
        var size: UInt32 = 0
        try check(AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size))
        guard size > 0 else { return [] }
        let stride = MemoryLayout<AudioObjectID>.stride
        guard Int(size) % stride == 0 else { throw AudioCaptureError.invalidHALProperty(selector) }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / stride)
        try ids.withUnsafeMutableBytes {
            try check(AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0.baseAddress!))
        }
        guard Int(size) % stride == 0, Int(size) / stride <= ids.count else {
            throw AudioCaptureError.invalidHALProperty(selector)
        }
        return Array(ids.prefix(Int(size) / stride))
    }

    func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) throws -> String {
        let value: Unmanaged<CFString>? = try property(object, selector, initial: nil)
        guard let value else { throw AudioCaptureError.invalidHALProperty(selector) }
        return value.takeRetainedValue() as String
    }
}
