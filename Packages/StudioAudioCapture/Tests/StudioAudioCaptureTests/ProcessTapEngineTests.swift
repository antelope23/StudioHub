import CoreAudio
import Foundation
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
    #expect(hal.events == ["tap", "aggregate", "ioProc", "start", "stop", "destroyIOProc", "destroyAggregate", "destroyTap"])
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

final class MockHAL: ProcessTapHAL, @unchecked Sendable {
    struct Failure: Error {}

    // Set fixture inputs between awaited operations. Log mutations are serialized by the engine.
    var subdevices: [AudioObjectID: [AudioObjectID]] = [:]
    var process: AudioObjectID = 77
    var failedOperation: String?
    private(set) var configuration: CaptureAggregateConfiguration?
    private(set) var translatedPID: pid_t?
    private(set) var excludedProcess: AudioObjectID?
    private(set) var events: [String] = []

    func defaultOutputDevice() throws -> AudioObjectID { 10 }
    func activeSubdevices(of device: AudioObjectID) throws -> [AudioObjectID]? { subdevices[device] }
    func deviceUID(_ device: AudioObjectID) throws -> String { "device-\(device)" }

    func processObject(for pid: pid_t) throws -> AudioObjectID {
        translatedPID = pid
        return process
    }

    func createTap(excluding process: AudioObjectID) throws -> AudioObjectID {
        excludedProcess = process
        try record("tap")
        return 21
    }

    func tapUID(_ tap: AudioObjectID) throws -> String { "test-tap" }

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
        return 22
    }

    func tapInputIndex(device: AudioObjectID, tapFormat: AudioStreamBasicDescription) throws -> Int { 0 }

    func createIOProc(device: AudioObjectID, context: UnsafeMutableRawPointer) throws -> AudioDeviceIOProcID {
        try record("ioProc")
        return mockIOProc
    }

    func start(device: AudioObjectID, ioProc: AudioDeviceIOProcID) throws { try record("start") }
    func stop(device: AudioObjectID, ioProc: AudioDeviceIOProcID) throws { try record("stop") }
    func destroyIOProc(device: AudioObjectID, ioProc: AudioDeviceIOProcID) throws { try record("destroyIOProc") }
    func destroyAggregate(_ device: AudioObjectID) throws { try record("destroyAggregate") }
    func destroyTap(_ tap: AudioObjectID) throws { try record("destroyTap") }

    func record(_ event: String) throws {
        events.append(event)
        if failedOperation == event { throw Failure() }
    }
}

private let mockIOProc: AudioDeviceIOProc = { _, _, _, _, _, _, _ in noErr }
