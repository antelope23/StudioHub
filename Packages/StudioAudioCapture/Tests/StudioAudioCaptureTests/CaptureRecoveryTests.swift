import CoreAudio
import CStudioCapture
import Synchronization
import Testing
@testable import StudioAudioCapture

@Test(arguments: [
    HALProperty.system(kAudioHardwarePropertyDefaultOutputDevice),
    HALProperty.system(kAudioHardwarePropertyDefaultInputDevice),
    HALProperty(10, kAudioDevicePropertyNominalSampleRate),
    HALProperty(30, kAudioDevicePropertyDeviceIsAlive),
])
func routeChangeRebuildsInTeardownOrder(property: HALProperty) async throws {
    let hal = MockHAL()
    let engine = ProcessTapEngine(hal: hal)
    try await engine.start()
    #expect(hal.emit(property))

    _ = await engine.status()
    #expect(hal.events.suffix(9) == [
        "stop", "destroyIOProc", "destroyAggregate", "destroyTap", "tap", "aggregate", "ioProc", "inputUsage", "start",
    ])
    try await engine.stop()
}

@Test func routeChangeWaitsForTheNextRetryWhenStopFails() async throws {
    let clock = TestCaptureClock()
    let hal = MockHAL()
    let engine = ProcessTapEngine(hal: hal, now: clock.now)
    try await engine.start()
    let initialEventCount = hal.events.count

    hal.failedOperation = "stop"
    #expect(hal.emit(.system(kAudioHardwarePropertyDefaultOutputDevice)))
    #expect(await engine.status() == .reconnecting)
    #expect(Array(hal.events.dropFirst(initialEventCount)) == ["stop"])

    hal.failedOperation = nil
    clock.advance(by: .milliseconds(250))
    #expect(await engine.status() == .verifyingSampleRate(nominal: 48_000))
    #expect(hal.events.suffix(9) == [
        "stop", "destroyIOProc", "destroyAggregate", "destroyTap", "tap", "aggregate", "ioProc", "inputUsage", "start",
    ])
    try await engine.stop()
}

@Test(arguments: [kAudioHardwareBadObjectError, kAudioHardwareBadDeviceError])
func deviceVanishingDuringStopDoesNotPreventTheRouteRebuild(error: OSStatus) async throws {
    let hal = MockHAL()
    let engine = ProcessTapEngine(hal: hal)
    try await engine.start()

    hal.stopError = .coreAudio(error)
    #expect(hal.emit(.system(kAudioHardwarePropertyDefaultOutputDevice)))
    #expect(await engine.status() == .verifyingSampleRate(nominal: 48_000))
    #expect(hal.events.suffix(7) == ["stop", "destroyTap", "tap", "aggregate", "ioProc", "inputUsage", "start"])

    hal.stopError = nil
    try await engine.stop()
}

@Test func rebuiltAggregateIsWatchedWhenItsObjectIDIsReused() async throws {
    let hal = MockHAL()
    let engine = ProcessTapEngine(hal: hal)
    try await engine.start()

    #expect(hal.emit(.system(kAudioHardwarePropertyDefaultOutputDevice)))
    _ = await engine.status()
    #expect(hal.emit(HALProperty(22, kAudioDevicePropertyDeviceIsAlive)))
    _ = await engine.status()
    #expect(hal.events.filter { $0 == "start" }.count == 3)
    try await engine.stop()
}

@Test func invalidDefaultOutputIsRejectedBeforeCreatingATap() async throws {
    let hal = MockHAL()
    hal.missingObjects = [hal.outputDevice]
    let engine = ProcessTapEngine(hal: hal)

    await #expect(throws: AudioCaptureError.outputDeviceUnavailable) { try await engine.start() }
    #expect(hal.events.isEmpty)
}

@Test func teardownSkipsObjectsThatReusedTheOldNumericIDs() async throws {
    let hal = MockHAL()
    let engine = ProcessTapEngine(hal: hal)
    try await engine.start()
    let initialEventCount = hal.events.count

    hal.replacementUIDs = [21: "unrelated-tap", 22: "unrelated-device"]
    try await engine.stop()
    #expect(hal.events.count == initialEventCount)
}

@Test func serviceRestartDropsDeadHandlesAndReinstallsListeners() async throws {
    let hal = MockHAL()
    let engine = ProcessTapEngine(hal: hal)
    try await engine.start()
    let beforeRestart = try #require(hal.callbackContext)

    #expect(hal.emit(.system(kAudioHardwarePropertyServiceRestarted), serviceReset: true))
    _ = await engine.status()
    #expect(!hal.events.contains("stop"))
    #expect(!hal.events.contains("destroyTap"))
    #expect(hal.events.filter { $0 == "start" }.count == 2)
    #expect(hal.callbackContext != beforeRestart)

    #expect(hal.emit(.system(kAudioHardwarePropertyDefaultInputDevice)))
    _ = await engine.status()
    #expect(hal.events.filter { $0 == "start" }.count == 3)
    try await engine.stop()
}

@Test func reconnectRetriesWhenAnOutputDeviceBecomesAvailable() async throws {
    let clock = TestCaptureClock()
    let hal = MockHAL()
    let engine = ProcessTapEngine(hal: hal, now: clock.now)
    try await engine.start()

    hal.outputDevice = 0
    #expect(hal.emit(.system(kAudioHardwarePropertyDefaultOutputDevice)))
    #expect(await engine.status() == .reconnecting)

    hal.outputDevice = 11
    clock.advance(by: .seconds(3))
    #expect(await engine.status() == .verifyingSampleRate(nominal: 48_000))
    #expect(hal.configuration?.subdeviceUIDs == ["device-11"])
    try await engine.stop()
}

@Test func memberChangesInNestedAggregatesTriggerRebuild() async throws {
    let hal = MockHAL()
    hal.subdevices = [10: [11], 11: [12]]
    let engine = ProcessTapEngine(hal: hal)
    try await engine.start()
    hal.subdevices[11] = [14]
    #expect(hal.emit(HALProperty(11, kAudioAggregateDevicePropertyActiveSubDeviceList)))
    _ = await engine.status()
    #expect(hal.configuration?.subdeviceUIDs == ["device-14"])
    try await engine.stop()
}

@Test func timestampsOverrideAStaleNominalRateAfterEachRebuild() async throws {
    let hal = MockHAL()
    let engine = ProcessTapEngine(hal: hal)
    try await engine.start()

    let firstContext = try #require(hal.callbackContext)
    feedClock(context: firstContext, rate: 96_000)
    guard case .running(let first) = await engine.status() else {
        Issue.record("A valid input clock and signal should start capture")
        return
    }
    #expect(first.nominal == 48_000)
    #expect(abs(first.measured - 96_000) < 1)
    #expect(first.effective == 96_000)

    #expect(hal.emit(HALProperty(10, kAudioDevicePropertyNominalSampleRate)))
    #expect(await engine.status() == .verifyingSampleRate(nominal: 48_000))
    let secondContext = try #require(hal.callbackContext)
    feedClock(context: firstContext, rate: 96_000)
    #expect(await engine.status() == .verifyingSampleRate(nominal: 48_000))
    feedClock(context: secondContext, rate: 44_100)
    guard case .running(let second) = await engine.status() else {
        Issue.record("The rebuilt tap should verify its own clock")
        return
    }
    #expect(second.effective == 44_100)
    try await engine.stop()
}

@Test func aSingleBadTimestampWindowCannotLockTheEffectiveRate() async throws {
    let hal = MockHAL()
    let engine = ProcessTapEngine(hal: hal)
    try await engine.start()
    let context = try #require(hal.callbackContext)
    let hostFrequency = AudioGetHostClockFrequency()
    let pcm = [Float](repeating: 0.5, count: 19_200)
    for (block, seconds) in [0.0, 0.12, 0.32, 0.52].enumerated() {
        // The first host interval incorrectly implies 80 kHz.
        feedPCM(context: context, samples: pcm, sampleTime: Double(block * 9_600),
                hostTime: 100 + UInt64(seconds * hostFrequency))
        if block == 1 {
            #expect(await engine.status() == .verifyingSampleRate(nominal: 48_000))
        }
    }
    guard case .running(let rate) = await engine.status() else {
        Issue.record("The two consistent input intervals should resolve the sample rate")
        return
    }
    #expect(rate.effective == 48_000)
    try await engine.stop()
}

@Test func watchdogReportsTwoSecondsWithoutFramesAndRecoversOnSignal() async throws {
    let clock = TestCaptureClock()
    let hal = MockHAL()
    let engine = ProcessTapEngine(hal: hal, now: clock.now)
    try await engine.start()

    clock.advance(by: .milliseconds(1_999))
    #expect(await engine.status() == .verifyingSampleRate(nominal: 48_000))
    clock.advance(by: .milliseconds(1))
    #expect(await engine.status() == .zeroStream(.noFrames))

    feedClock(context: try #require(hal.callbackContext), rate: 48_000)
    guard case .running(let rate) = await engine.status() else {
        Issue.record("The watchdog should recover as soon as valid capture resumes")
        return
    }
    #expect(rate.effective == 48_000)
    try await engine.stop()
}

@Test func silentFramesOnlyFlagTheWatchdogWhileAnotherProcessRunsAudio() async throws {
    let clock = TestCaptureClock()
    let hal = MockHAL()
    hal.audioProcesses = [42, 77]
    hal.outputProcesses = [77]
    let engine = ProcessTapEngine(hal: hal, now: clock.now)
    try await engine.start()
    let context = try #require(hal.callbackContext)

    clock.advance(by: .seconds(2))
    feedClock(context: context, rate: 48_000, contents: 0)
    guard case .waitingForAudio = await engine.status() else {
        Issue.record("Idle silence and the excluded host should not flag TCC")
        return
    }

    hal.outputProcesses.insert(42)
    #expect(hal.emit(HALProperty(42, kAudioProcessPropertyIsRunning)))
    _ = await engine.status()
    clock.advance(by: .seconds(2))
    feedClock(context: context, rate: 48_000, contents: 0)
    #expect(await engine.status() == .zeroStream(.silentActiveProcesses))
    try await engine.stop()
}

@Test func missingHostUsageDescriptionIsReportedBeforeAccessingHAL() async {
    let hal = MockHAL()
    let engine = ProcessTapEngine(hal: hal, hasUsageDescription: { false })
    await #expect(throws: AudioCaptureError.missingAudioCaptureUsageDescription) { try await engine.start() }
    #expect(hal.events.isEmpty)
}

@Test func shadowPlayDropsOldHistoryWhenInputSampleTimeJumps() async throws {
    let hal = MockHAL()
    let engine = ProcessTapEngine(hal: hal)
    try await engine.start()
    let context = try #require(hal.callbackContext)
    let hostFrequency = AudioGetHostClockFrequency()
    let pcm = [Float](repeating: 0.25, count: 16_000)
    for block in 0..<3 {
        feedPCM(context: context, samples: pcm, sampleTime: Double(block * 8_000),
                hostTime: 100 + UInt64(Double(block) * hostFrequency / 6))
    }
    #expect(await engine.shadowPlaySnapshot()?.frameCount == 24_000)

    feedPCM(context: context, samples: [1, -1], sampleTime: 48_000, hostTime: 100 + UInt64(hostFrequency))
    #expect(await engine.shadowPlaySnapshot()?.frameCount == 1)
    try await engine.stop()
}

@Test func stalledCallbackCannotExportOldShadowPlayAudio() async throws {
    let clock = TestCaptureClock()
    let hal = MockHAL()
    let engine = ProcessTapEngine(hal: hal, now: clock.now)
    try await engine.start()
    let context = try #require(hal.callbackContext)
    feedClock(context: context, rate: 48_000)
    #expect(await engine.shadowPlaySnapshot() != nil)
    clock.advance(by: .seconds(2))
    #expect(await engine.status() == .zeroStream(.noFrames))
    #expect(await engine.shadowPlaySnapshot() == nil)
    try await engine.stop()
}

private final class TestCaptureClock: Sendable {
    private let time = Mutex(ContinuousClock.now)

    func now() -> ContinuousClock.Instant { time.withLock { $0 } }
    func advance(by duration: Duration) { time.withLock { $0 += duration } }
}

private func feedClock(context: UnsafeMutableRawPointer, rate: Double, contents: Float = 0.5) {
    let frequency = AudioGetHostClockFrequency()
    let frames = Int(rate / 8)
    let pcm = [Float](repeating: contents, count: 2 * frames)
    for block in 0..<3 {
        feedPCM(context: context, samples: block < 2 ? pcm : [contents, contents],
                sampleTime: Double(block * frames) + 10,
                hostTime: 100 + UInt64(Double(block * frames) * frequency / rate))
    }
}

func feedPCM(
    context: UnsafeMutableRawPointer, samples: [Float], sampleTime: Double = 0, hostTime: UInt64 = 0
) {
    var samples = samples
    var time = AudioTimeStamp()
    time.mSampleTime = sampleTime
    time.mHostTime = hostTime
    time.mFlags = [.sampleTimeValid, .hostTimeValid]
    samples.withUnsafeMutableBytes { bytes in
        var input = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
            mNumberChannels: 2, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress
        ))
        var output = AudioBufferList()
        withUnsafePointer(to: &time) { stamp in
            _ = studio_capture_io_proc(22, stamp, &input, stamp, &output, stamp, context)
        }
    }
}
