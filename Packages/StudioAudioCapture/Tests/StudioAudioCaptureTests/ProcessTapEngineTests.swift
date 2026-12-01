import CoreAudio
import Foundation
import Synchronization
import Testing
@testable import StudioAudioCapture

@Test func flattensNestedAggregatesAndExcludesTheHost() async throws {
    let hal = MockHAL()
    hal.subdevices = [10: [11, 13], 11: [12, 13], 13: [14, 10]]
    let engine = ProcessTapEngine(hal: hal)

    try await engine.start()
    try await engine.stop()

    let configuration = try #require(hal.configuration)
    #expect(configuration.subdeviceUIDs == ["device-12", "device-14"])
    #expect(hal.excludedProcess == 77)
    #expect(hal.translatedPID == getpid())
    let tapList = configuration.description[kAudioAggregateDeviceTapListKey] as? [[String: Any]]
    #expect(tapList?.first?[kAudioSubTapUIDKey] as? String == "test-tap")
    #expect(tapList?.first?[kAudioSubTapDriftCompensationKey] as? Bool == true)
    #expect(configuration.description[kAudioAggregateDeviceIsPrivateKey] as? Bool == true)
    #expect(hal.events == ["tap", "aggregate", "ioProc", "inputUsage", "start", "stop",
                           "destroyIOProc", "destroyAggregate", "destroyTap"])
}

@Test func missingHostProcessPreventsTapCreation() async throws {
    let hal = MockHAL()
    hal.process = 0
    let engine = ProcessTapEngine(hal: hal)

    await #expect(throws: AudioCaptureError.hostProcessUnavailable) { try await engine.start() }
    #expect(hal.events.isEmpty)
}

@Test func failedIOProcRegistrationUnwindsAndAllowsAnotherStart() async throws {
    let hal = MockHAL()
    let engine = ProcessTapEngine(hal: hal)
    hal.failedOperation = "ioProc"
    await #expect(throws: MockHAL.Failure.self) { try await engine.start() }
    #expect(hal.events == ["tap", "aggregate", "ioProc", "destroyAggregate", "destroyTap"])

    hal.failedOperation = nil
    try await engine.start()
    try await engine.stop()
    #expect(hal.events.suffix(4) == ["stop", "destroyIOProc", "destroyAggregate", "destroyTap"])
}

@Test func repeatedStartAndStopLeaveOnlyOneLifecycle() async throws {
    let hal = MockHAL()
    let engine = ProcessTapEngine(hal: hal)

    async let first: Void = engine.start()
    async let second: Void = engine.start()
    _ = try await (first, second)
    try await engine.stop()
    try await engine.stop()

    #expect(hal.events.filter { $0 == "start" }.count == 1)
    #expect(hal.events.filter { $0 == "destroyTap" }.count == 1)
}

@Test func failedStopDoesNotDestroyAnIOProcThatMayStillBeRunning() async throws {
    let hal = MockHAL()
    let engine = ProcessTapEngine(hal: hal)
    try await engine.start()
    hal.failedOperation = "stop"

    await #expect(throws: MockHAL.Failure.self) { try await engine.stop() }
    #expect(hal.events.suffix(1) == ["stop"])

    hal.failedOperation = nil
    try await engine.stop()
    #expect(hal.events.suffix(4) == ["stop", "destroyIOProc", "destroyAggregate", "destroyTap"])
}

@Test func streamUsageDisablesHardwareInputsAndOutputsBeforeStart() async throws {
    let hal = MockHAL()
    hal.inputStreamCount = 3
    hal.outputStreamCount = 2
    let engine = ProcessTapEngine(hal: hal)

    try await engine.start()
    try await engine.stop()

    #expect(hal.outputUsage == [false, false])
    #expect(hal.inputUsage == [false, false, true])
    #expect(hal.events.prefix(6).suffix(3) == ["outputUsage", "inputUsage", "start"])
}

@Test func rejectingTheInputMaskUnwindsBeforeStartingAudio() async throws {
    let hal = MockHAL()
    hal.inputStreamCount = 2
    hal.outputStreamCount = 1
    hal.failedOperation = "inputUsage"
    let engine = ProcessTapEngine(hal: hal)

    await #expect(throws: MockHAL.Failure.self) { try await engine.start() }
    #expect(hal.events == ["tap", "aggregate", "ioProc", "outputUsage", "inputUsage",
                           "destroyIOProc", "destroyAggregate", "destroyTap"])
}

@Test func identifiesTapAfterHardwareStreamsEvenWithReservedChannelNumbers() throws {
    let plan = try TapStreamPlan(
        hardwareInputs: [.init(channels: 2, terminalType: 0x201)],
        aggregateInputs: [
            .init(layout: .init(channels: 2, terminalType: 0x201), startingChannel: 1, stereoFloatPCM: true),
            .init(layout: .init(channels: 2, terminalType: 0), startingChannel: 8, stereoFloatPCM: true),
        ],
        outputCount: 1, activeTapCount: 1
    )
    #expect(plan.tapIndex == 1)
    #expect(plan.inputUsage == [false, true])
}

@Test func unexpectedAggregateLayoutFailsClosed() {
    #expect(throws: AudioCaptureError.tapStreamUnavailable) {
        try TapStreamPlan(
            hardwareInputs: [.init(channels: 2, terminalType: 0x201)],
            aggregateInputs: [
                .init(layout: .init(channels: 2, terminalType: 0), startingChannel: 1, stereoFloatPCM: true),
                .init(layout: .init(channels: 2, terminalType: 0x202), startingChannel: 3, stereoFloatPCM: true),
            ],
            outputCount: 1, activeTapCount: 1
        )
    }
}

@Test func alreadyStoppedHALDeviceCanStillBeTornDown() async throws {
    let hal = MockHAL()
    let engine = ProcessTapEngine(hal: hal)
    try await engine.start()
    hal.stopError = .coreAudio(kAudioHardwareNotRunningError)
    try await engine.stop()
    #expect(hal.events.suffix(4) == ["stop", "destroyIOProc", "destroyAggregate", "destroyTap"])
}

@Test func ambiguousStereoHardwareAndTapInputsFailClosed() {
    #expect(throws: AudioCaptureError.tapStreamUnavailable) {
        try TapStreamPlan(
            hardwareInputs: [.init(channels: 2, terminalType: 0)],
            aggregateInputs: [
                .init(layout: .init(channels: 2, terminalType: 0), startingChannel: 1, stereoFloatPCM: true),
                .init(layout: .init(channels: 2, terminalType: 0), startingChannel: 3, stereoFloatPCM: true),
            ],
            outputCount: 1, activeTapCount: 1
        )
    }
}

@Test func tapOrderCanChangeWithoutEnablingTheHardwareInput() throws {
    let plan = try TapStreamPlan(
        hardwareInputs: [.init(channels: 2, terminalType: 0x201)],
        aggregateInputs: [
            .init(layout: .init(channels: 2, terminalType: 0), startingChannel: 1, stereoFloatPCM: true),
            .init(layout: .init(channels: 2, terminalType: 0x201), startingChannel: 3, stereoFloatPCM: true),
        ],
        outputCount: 1, activeTapCount: 1
    )
    #expect(plan.tapIndex == 0)
    #expect(plan.inputUsage == [true, false])
}

final class MockHAL: ProcessTapHAL, DAWRecordingHAL, @unchecked Sendable {
    struct Failure: Error {}

    // Set fixture inputs between awaited operations. Log mutations are serialized by the engine.
    var subdevices: [AudioObjectID: [AudioObjectID]] = [:]
    var process: AudioObjectID = 77
    var outputDevice: AudioObjectID = 10
    var inputDevice: AudioObjectID = 30
    var audioProcesses: [AudioObjectID] = []
    var outputProcesses: Set<AudioObjectID> = []
    var bundleIDs: [AudioObjectID: String] = [:]
    var activeInputProcesses: Set<AudioObjectID> = []
    var processInputs: [AudioObjectID: [AudioObjectID]] = [:]
    var runningInputDevices: Set<AudioObjectID> = []
    var failedOperation: String?
    var stopError: AudioCaptureError?
    var missingObjects: Set<AudioObjectID> = []
    var replacementUIDs: [AudioObjectID: String] = [:]
    var inputStreamCount = 1
    var outputStreamCount = 0
    private(set) var outputUsage: [Bool] = []
    private(set) var inputUsage: [Bool] = []
    private var aggregateUID: String?
    private(set) var configuration: CaptureAggregateConfiguration?
    private(set) var translatedPID: pid_t?
    private(set) var excludedProcess: AudioObjectID?
    private(set) var callbackContext: UnsafeMutableRawPointer?
    private(set) var events: [String] = []
    private struct Listener: Sendable {
        let id: UUID
        let queue: DispatchQueue
        let change: @Sendable () -> Void
    }
    private let listeners = Mutex<[HALProperty: Listener]>([:])

    func defaultOutputDevice() throws -> AudioObjectID { outputDevice }
    func defaultInputDevice() throws -> AudioObjectID { inputDevice }
    func processObjects() throws -> [AudioObjectID] { audioProcesses }
    func processExpectsOutput(_ process: AudioObjectID) -> Bool { outputProcesses.contains(process) }
    func bundleIdentifier(for process: AudioObjectID) -> String? { bundleIDs[process] }
    func processHasActiveInput(_ process: AudioObjectID) throws -> Bool { activeInputProcesses.contains(process) }
    func inputDevices(for process: AudioObjectID) throws -> [AudioObjectID] { processInputs[process, default: []] }
    func deviceIsRunningSomewhere(_ device: AudioObjectID) throws -> Bool { runningInputDevices.contains(device) }
    func objectExists(_ object: AudioObjectID) -> Bool { object != kAudioObjectUnknown && !missingObjects.contains(object) }

    func listen(to property: HALProperty, queue: DispatchQueue, change: @escaping @Sendable () -> Void) throws
        -> HALObservation {
        let id = UUID()
        listeners.withLock { $0[property] = Listener(id: id, queue: queue, change: change) }
        return HALObservation { [weak self] in
            self?.listeners.withLock { entries in
                if entries[property]?.id == id { entries[property] = nil }
            }
        }
    }

    func emit(_ property: HALProperty, serviceReset: Bool = false) -> Bool {
        let listener = listeners.withLock { entries in
            let listener = entries[property]
            if serviceReset { entries.removeAll() }
            return listener
        }
        guard let listener else { return false }
        listener.queue.async(execute: listener.change)
        return true
    }
    func activeSubdevices(of device: AudioObjectID) throws -> [AudioObjectID]? { subdevices[device] }
    func deviceUID(_ device: AudioObjectID) throws -> String {
        replacementUIDs[device] ?? (device == 22 ? aggregateUID : nil) ?? "device-\(device)"
    }

    func processObject(for pid: pid_t) throws -> AudioObjectID {
        translatedPID = pid
        return process
    }

    func createTap(excluding process: AudioObjectID) throws -> AudioObjectID {
        excludedProcess = process
        try record("tap")
        return 21
    }

    func tapUID(_ tap: AudioObjectID) throws -> String { replacementUIDs[tap] ?? "test-tap" }

    func tapFormat(_ tap: AudioObjectID) throws -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2,
            mBitsPerChannel: 32, mReserved: 0
        )
    }

    func createAggregate(_ configuration: CaptureAggregateConfiguration) throws -> AudioObjectID {
        self.configuration = configuration
        try record("aggregate")
        aggregateUID = configuration.description[kAudioAggregateDeviceUIDKey] as? String
        return 22
    }

    func tapStreamPlan(device: AudioObjectID) throws -> TapStreamPlan {
        let hardware = Array(repeating: TapStreamPlan.Layout(channels: 1, terminalType: 0x201),
                             count: inputStreamCount - 1)
        let inputs = hardware.enumerated().map {
            TapStreamPlan.Input(layout: $0.element, startingChannel: UInt32($0.offset + 1), stereoFloatPCM: false)
        } + [.init(layout: .init(channels: 2, terminalType: 0), startingChannel: UInt32(inputStreamCount),
                   stereoFloatPCM: true)]
        return try TapStreamPlan(hardwareInputs: hardware, aggregateInputs: inputs,
                                 outputCount: outputStreamCount, activeTapCount: 1)
    }

    func createIOProc(device: AudioObjectID, context: UnsafeMutableRawPointer) throws -> AudioDeviceIOProcID {
        try record("ioProc")
        callbackContext = context
        return mockIOProc
    }

    func setStreamUsage(
        device: AudioObjectID, ioProc: AudioDeviceIOProcID, scope: AudioObjectPropertyScope, enabled: [Bool]
    ) throws {
        if scope == kAudioObjectPropertyScopeOutput {
            outputUsage = enabled
            try record("outputUsage")
        } else {
            inputUsage = enabled
            try record("inputUsage")
        }
    }

    func start(device: AudioObjectID, ioProc: AudioDeviceIOProcID) throws { try record("start") }
    func stop(device: AudioObjectID, ioProc: AudioDeviceIOProcID) throws {
        try record("stop")
        if let stopError { throw stopError }
    }
    func destroyIOProc(device: AudioObjectID, ioProc: AudioDeviceIOProcID) throws { try record("destroyIOProc") }
    func destroyAggregate(_ device: AudioObjectID) throws {
        try record("destroyAggregate")
        listeners.withLock { $0 = $0.filter { $0.key.object != device } }
    }
    func destroyTap(_ tap: AudioObjectID) throws { try record("destroyTap") }

    func record(_ event: String) throws {
        events.append(event)
        if failedOperation == event { throw Failure() }
    }
}

private let mockIOProc: AudioDeviceIOProc = { _, _, _, _, _, _, _ in noErr }
