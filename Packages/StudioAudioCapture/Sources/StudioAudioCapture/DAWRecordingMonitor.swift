import CoreAudio
import Dispatch

protocol DAWRecordingHAL: AudioHALListening {
    func bundleIdentifier(for process: AudioObjectID) -> String?
    func processHasActiveInput(_ process: AudioObjectID) throws -> Bool
    func inputDevices(for process: AudioObjectID) throws -> [AudioObjectID]
    func deviceIsRunningSomewhere(_ device: AudioObjectID) throws -> Bool
}

extension CoreAudioHAL: DAWRecordingHAL {
    func bundleIdentifier(for process: AudioObjectID) -> String? {
        try? string(process, kAudioProcessPropertyBundleID)
    }

    func processHasActiveInput(_ process: AudioObjectID) throws -> Bool {
        try property(process, kAudioProcessPropertyIsRunningInput, initial: UInt32(0)) != 0
    }

    func inputDevices(for process: AudioObjectID) throws -> [AudioObjectID] {
        try objectIDs(process, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeInput)
    }

    func deviceIsRunningSomewhere(_ device: AudioObjectID) throws -> Bool {
        try property(device, kAudioDevicePropertyDeviceIsRunningSomewhere, initial: UInt32(0)) != 0
    }
}

/// Holds the background job gate while a supported DAW has active input I/O.
/// An input-monitored track also counts as active input to the HAL.
public final class DAWRecordingMonitor: @unchecked Sendable {
    public static let logicBundleIdentifiers: Set<String> = ["com.apple.logic10", "com.apple.mobilelogic"]
    public static let supportedBundleIdentifiers = logicBundleIdentifiers.union(["com.image-line.flstudio"])

    private static let systemProperties = [
        kAudioHardwarePropertyServiceRestarted,
        kAudioHardwarePropertyProcessObjectList,
        kAudioHardwarePropertyDefaultInputDevice,
    ].map(HALProperty.system)

    private let hal: any DAWRecordingHAL
    private let dawBundleIdentifiers: Set<String>
    private let setMLJobsPaused: @Sendable (Bool) -> Void
    private let automaticallyPoll: Bool
    private let controlQueue = DispatchQueue(label: "com.studiohub.capture.recording")
    private let queueKey = DispatchSpecificKey<UInt8>()
    private var timer: DispatchSourceTimer?
    private var watches = HALObservations()
    private var started = false
    private var recording = false
    private var knownDAWs = Set<AudioObjectID>()
    private var knownInputs: [AudioObjectID: [AudioObjectID]] = [:]

    /// Supply the worker scheduler's recording pause reason. The callback runs on the
    /// monitor's control queue and fires once for each pause or resume transition.
    public convenience init(
        dawBundleIdentifiers: Set<String> = DAWRecordingMonitor.supportedBundleIdentifiers,
        setMLJobsPaused: @escaping @Sendable (Bool) -> Void
    ) {
        self.init(hal: CoreAudioHAL(), dawBundleIdentifiers: dawBundleIdentifiers,
                  automaticallyPoll: true, setMLJobsPaused: setMLJobsPaused)
    }

    init(
        hal: any DAWRecordingHAL,
        dawBundleIdentifiers: Set<String> = DAWRecordingMonitor.supportedBundleIdentifiers,
        automaticallyPoll: Bool = false,
        setMLJobsPaused: @escaping @Sendable (Bool) -> Void
    ) {
        self.hal = hal
        self.dawBundleIdentifiers = dawBundleIdentifiers
        self.automaticallyPoll = automaticallyPoll
        self.setMLJobsPaused = setMLJobsPaused
        controlQueue.setSpecific(key: queueKey, value: 1)
    }

    deinit {
        if DispatchQueue.getSpecific(key: queueKey) == nil {
            controlQueue.sync { stopMonitoring() }
        } else {
            stopMonitoring()
        }
    }

    public func start() async {
        await onControlQueue { monitor in
            guard !monitor.started else { return }
            monitor.started = true
            monitor.updateWatches(Self.systemProperties)
            monitor.refresh()
            monitor.startTimer()
        }
    }

    public func stop() async { await onControlQueue { $0.stopMonitoring() } }

    public func recordingActive() async -> Bool {
        await onControlQueue {
            $0.refresh()
            return $0.recording
        }
    }

    private func startTimer() {
        guard automaticallyPoll else { return }
        let timer = DispatchSource.makeTimerSource(queue: controlQueue)
        timer.setEventHandler { [weak self] in self?.refresh() }
        timer.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250),
                       leeway: .milliseconds(25))
        timer.activate()
        self.timer = timer
    }

    private func stopMonitoring() {
        started = false
        timer?.cancel()
        timer = nil
        watches.cancel(hal: hal)
        forgetProcesses()
        setRecording(false)
    }

    private func refresh() {
        dispatchPrecondition(condition: .onQueue(controlQueue))
        guard started, let allProcesses = try? hal.processObjects() else { return }
        let defaultInput = (try? hal.defaultInputDevice()) ?? kAudioObjectUnknown
        var properties = Self.systemProperties
        var devices = Set<AudioObjectID>()
        var activeDevices = Set<AudioObjectID>()
        var uncertain = false
        knownDAWs.formIntersection(allProcesses)
        knownInputs = knownInputs.filter { knownDAWs.contains($0.key) }

        for process in allProcesses {
            if let bundle = hal.bundleIdentifier(for: process) {
                guard dawBundleIdentifiers.contains(bundle) else {
                    knownDAWs.remove(process)
                    knownInputs[process] = nil
                    continue
                }
                knownDAWs.insert(process)
            } else if !knownDAWs.contains(process) {
                continue
            }
            properties.append(HALProperty(process, kAudioProcessPropertyIsRunning))
            properties.append(HALProperty(process, kAudioProcessPropertyIsRunningInput))
            properties.append(HALProperty(process, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeInput))

            let inputs = ((try? hal.inputDevices(for: process)) ?? []).filter { $0 != kAudioObjectUnknown }
            if !inputs.isEmpty { knownInputs[process] = inputs }
            let fallback = defaultInput == kAudioObjectUnknown ? [] : [defaultInput]
            let candidates = knownInputs[process] ?? fallback
            devices.formUnion(candidates)

            do {
                if try hal.processHasActiveInput(process) {
                    activeDevices.formUnion(candidates)
                    // An empty route can be transient while the DAW still has
                    // input I/O. It cannot disprove the current recording.
                    uncertain = uncertain || inputs.isEmpty
                }
            } catch {
                uncertain = true
            }
        }
        properties += devices.flatMap {
            [HALProperty($0, kAudioDevicePropertyDeviceIsRunningSomewhere), HALProperty($0, kAudioDevicePropertyDeviceIsAlive)]
        }
        updateWatches(properties)

        let running = activeDevices.contains { device in
            do { return try hal.deviceIsRunningSomewhere(device) }
            catch {
                uncertain = true
                return false
            }
        }
        if running || !uncertain { setRecording(running) }
    }

    private func updateWatches(_ properties: [HALProperty]) {
        watches.update(properties, hal: hal, queue: controlQueue) { [weak self] property, id in
            self?.propertyChanged(property, id: id)
        }
    }

    private func propertyChanged(_ property: HALProperty, id: UInt64) {
        guard started, watches.isCurrent(property, id: id) else { return }
        if property.selector == kAudioHardwarePropertyServiceRestarted {
            watches.invalidate()
            forgetProcesses()
            updateWatches(Self.systemProperties)
        }
        refresh()
    }

    private func setRecording(_ next: Bool) {
        guard next != recording else { return }
        recording = next
        setMLJobsPaused(next)
    }

    private func forgetProcesses() {
        knownDAWs.removeAll()
        knownInputs.removeAll()
    }

    private func onControlQueue<Value: Sendable>(
        _ work: @escaping @Sendable (DAWRecordingMonitor) -> Value
    ) async -> Value {
        await withCheckedContinuation { continuation in
            controlQueue.async { continuation.resume(returning: work(self)) }
        }
    }
}
