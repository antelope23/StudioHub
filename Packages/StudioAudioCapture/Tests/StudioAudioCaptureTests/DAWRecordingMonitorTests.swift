import CoreAudio
import Synchronization
import Testing
@testable import StudioAudioCapture

@Test(arguments: ["com.apple.logic10", "com.image-line.flstudio"])
func pausesJobsOnlyWhileSupportedDAWUsesAnActiveInput(bundleID: String) async {
    let hal = MockHAL()
    let jobs = MockMLJobGate()
    hal.audioProcesses = [42, 51]
    hal.bundleIDs = [42: bundleID, 51: "com.example.call"]
    hal.outputProcesses = [42]
    hal.activeInputProcesses = [51]
    hal.processInputs = [42: [30], 51: [30]]
    hal.runningInputDevices = [30]
    let monitor = DAWRecordingMonitor(hal: hal, setMLJobsPaused: jobs.setPaused)
    await monitor.start()
    #expect(jobs.transitions.isEmpty)

    hal.activeInputProcesses.insert(42)
    #expect(hal.emit(HALProperty(42, kAudioProcessPropertyIsRunning)))
    #expect(await monitor.recordingActive())
    #expect(jobs.transitions == [true])

    #expect(hal.emit(HALProperty(30, kAudioDevicePropertyDeviceIsRunningSomewhere)))
    #expect(await monitor.recordingActive())
    #expect(jobs.transitions == [true])

    hal.activeInputProcesses.remove(42)
    #expect(hal.emit(HALProperty(42, kAudioProcessPropertyIsRunningInput)))
    #expect(!(await monitor.recordingActive()))
    #expect(jobs.transitions == [true, false])
    await monitor.stop()
}

@Test func recognizesNonDefaultLogicInputAndRecoversAfterHALRestart() async {
    let hal = MockHAL()
    let jobs = MockMLJobGate()
    hal.audioProcesses = [42]
    hal.bundleIDs = [42: "com.apple.mobilelogic"]
    hal.activeInputProcesses = [42]
    hal.processInputs = [42: [65]]
    hal.runningInputDevices = [65]
    let monitor = DAWRecordingMonitor(hal: hal, setMLJobsPaused: jobs.setPaused)
    await monitor.start()
    #expect(jobs.transitions == [true])

    #expect(hal.emit(.system(kAudioHardwarePropertyServiceRestarted), serviceReset: true))
    #expect(await monitor.recordingActive())
    #expect(jobs.transitions == [true])

    hal.runningInputDevices.remove(65)
    #expect(hal.emit(HALProperty(65, kAudioDevicePropertyDeviceIsRunningSomewhere)))
    #expect(!(await monitor.recordingActive()))
    #expect(jobs.transitions == [true, false])
    await monitor.stop()
}

@Test func defaultInputFallbackAndStopReleaseTheRecordingPause() async {
    let hal = MockHAL()
    let jobs = MockMLJobGate()
    hal.audioProcesses = [42]
    hal.bundleIDs = [42: "com.example.daw"]
    hal.activeInputProcesses = [42]
    hal.runningInputDevices = [30]
    let monitor = DAWRecordingMonitor(hal: hal, dawBundleIdentifiers: ["com.example.daw"],
                                      setMLJobsPaused: jobs.setPaused)
    await monitor.start()
    #expect(await monitor.recordingActive())
    await monitor.start()
    #expect(jobs.transitions == [true])
    await monitor.stop()
    #expect(jobs.transitions == [true, false])
    #expect(!hal.emit(HALProperty(30, kAudioDevicePropertyDeviceIsRunningSomewhere)))
}

@Test func oneIdleDAWDoesNotResumeWorkWhileAnotherRecords() async {
    let hal = MockHAL()
    let jobs = MockMLJobGate()
    hal.audioProcesses = [42, 51]
    hal.bundleIDs = [42: "com.apple.logic10", 51: "com.apple.mobilelogic"]
    hal.activeInputProcesses = [42, 51]
    hal.processInputs = [42: [30], 51: [31]]
    hal.runningInputDevices = [30, 31]
    let monitor = DAWRecordingMonitor(hal: hal, setMLJobsPaused: jobs.setPaused)
    await monitor.start()

    hal.activeInputProcesses.remove(42)
    #expect(hal.emit(HALProperty(42, kAudioProcessPropertyIsRunningInput)))
    #expect(await monitor.recordingActive())
    #expect(jobs.transitions == [true])

    hal.audioProcesses.removeAll()
    #expect(hal.emit(.system(kAudioHardwarePropertyProcessObjectList)))
    #expect(!(await monitor.recordingActive()))
    #expect(jobs.transitions == [true, false])
    await monitor.stop()
}

@Test func unresolvedNonDefaultInputDoesNotReleaseAnActivePause() async {
    let hal = MockHAL()
    let jobs = MockMLJobGate()
    hal.audioProcesses = [42]
    hal.bundleIDs = [42: "com.apple.logic10"]
    hal.activeInputProcesses = [42]
    hal.processInputs = [42: [65]]
    hal.runningInputDevices = [65]
    let monitor = DAWRecordingMonitor(hal: hal, setMLJobsPaused: jobs.setPaused)
    await monitor.start()
    hal.processInputs[42] = []
    #expect(hal.emit(HALProperty(42, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeInput)))
    #expect(await monitor.recordingActive())
    #expect(jobs.transitions == [true])
    await monitor.stop()
}

private final class MockMLJobGate: Sendable {
    private let changes = Mutex<[Bool]>([])

    var transitions: [Bool] { changes.withLock { $0 } }
    func setPaused(_ value: Bool) { changes.withLock { $0.append(value) } }
}
