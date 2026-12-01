import CoreAudio
import CStudioCapture
import Foundation
import Synchronization

public enum AudioCaptureError: Error, Equatable, Sendable {
    case missingAudioCaptureUsageDescription
    case hostProcessUnavailable
    case outputDeviceUnavailable
    case unsupportedTapFormat
    case tapStreamUnavailable
    case captureStorageUnavailable
    case invalidHALProperty(AudioObjectPropertySelector)
    case coreAudio(OSStatus)
}

/// Owns a private system audio tap. All calls into the HAL run on its serial control queue.
public final class ProcessTapEngine: @unchecked Sendable {
    private static let systemProperties = [
        kAudioHardwarePropertyServiceRestarted, kAudioHardwarePropertyDefaultOutputDevice,
        kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyProcessObjectList,
    ].map(HALProperty.system)

    private let hal: any ProcessTapHAL
    private let hasUsageDescription: @Sendable () -> Bool
    private let now: @Sendable () -> ContinuousClock.Instant
    private let automaticallyPoll: Bool
    private let keyProfile: LiveKeyProfile
    private let controlQueue = DispatchQueue(label: "com.studiohub.capture.control")
    private let queueKey = DispatchSpecificKey<UInt8>()
    private var session = Session()
    private var captureRequested = false
    private var captureStatus: ProcessTapStatus = .stopped
    private var health: CaptureHealth?
    private var consumers: CaptureConsumers?
    private let meterReset = MeteringReset()
    let shadowPlayExportInProgress = Atomic(false)
    private var timer: DispatchSourceTimer?
    private var needsReconnect = false
    private var retryAt: ContinuousClock.Instant?
    private var retryDelay: Duration = .milliseconds(250)
    private var watches = HALObservations()
    private var watchesDirty = true
    private var watchRetryAt: ContinuousClock.Instant?
    private var processActivityDirty = true
    private var outputProcesses: [AudioObjectID] = []
    private var expectsSignal = false

    public convenience init(keyProfile: LiveKeyProfile = .bgate) {
        self.init(hal: CoreAudioHAL(), automaticallyPoll: true, keyProfile: keyProfile, hasUsageDescription: {
            guard let description = Bundle.main.object(forInfoDictionaryKey: "NSAudioCaptureUsageDescription") as? String
            else { return false }
            return !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        })
    }

    init(
        hal: any ProcessTapHAL,
        automaticallyPoll: Bool = false,
        keyProfile: LiveKeyProfile = .bgate,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
        hasUsageDescription: @escaping @Sendable () -> Bool = { true }
    ) {
        self.hal = hal
        self.automaticallyPoll = automaticallyPoll
        self.keyProfile = keyProfile
        self.now = now
        self.hasUsageDescription = hasUsageDescription
        controlQueue.setSpecific(key: queueKey, value: 1)
    }

    deinit {
        if DispatchQueue.getSpecific(key: queueKey) == nil {
            controlQueue.sync { try? stopCapture() }
        } else {
            try? stopCapture()
        }
    }

    public func start() async throws {
        try await onControlQueue {
            guard self.health == nil || self.needsReconnect else { return }
            guard self.hasUsageDescription() else { throw AudioCaptureError.missingAudioCaptureUsageDescription }
            self.captureRequested = true
            self.startTimer()
            try self.reconnect()
        }
    }

    public func stop() async throws {
        try await onControlQueue { try self.stopCapture() }
    }

    /// The status includes the timestamp-verified rate and any zero-stream diagnosis.
    public func status() async -> ProcessTapStatus {
        await withCheckedContinuation { continuation in
            controlQueue.async {
                self.poll()
                continuation.resume(returning: self.captureStatus)
            }
        }
    }

    /// The metering reader processes PCM on its own 60 Hz queue.
    public func meteringSnapshot() async -> MeteringSnapshot? {
        await activeConsumers()?.metering.read { $0.snapshot }
    }

    /// Publish a lock-free request for the metering reader to apply on its own queue.
    public func resetMetering() {
        meterReset.generation.wrappingAdd(1, ordering: .relaxed)
    }

    public func liveMusicSnapshot(mode: LiveMusicMode = .studio) async -> LiveMusicSnapshot? {
        await activeConsumers()?.music?.read { analysis in
            analysis.setMode(mode)
            return analysis.snapshot
        }
    }

    func shadowPlaySnapshot() async -> ShadowPlaySnapshot? {
        await activeConsumers()?.shadowPlay.read { $0.snapshot() }
    }

    private func activeConsumers() async -> CaptureConsumers? {
        await withCheckedContinuation { continuation in
            controlQueue.async {
                self.poll()
                continuation.resume(returning: self.consumers)
            }
        }
    }

    private func onControlQueue<T: Sendable>(
        _ operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            controlQueue.async { continuation.resume(with: Result(catching: operation)) }
        }
    }

    private func openSession() throws {
        dispatchPrecondition(condition: .onQueue(controlQueue))
        let ownProcess = try hal.processObject(for: getpid())
        guard hal.objectExists(ownProcess) else { throw AudioCaptureError.hostProcessUnavailable }
        let output = try hal.defaultOutputDevice()
        let route = try topology(of: output)
        guard !route.leaves.isEmpty else { throw AudioCaptureError.outputDeviceUnavailable }

        let tap = try hal.createTap(excluding: ownProcess)
        session.tap = SessionObject(id: tap)
        session.ownProcess = ownProcess
        session.route = route
        guard hal.objectExists(tap) else { throw AudioCaptureError.coreAudio(kAudioHardwareBadObjectError) }
        let tapUID = try hal.tapUID(tap)
        session.tap?.uid = tapUID
        let format = try hal.tapFormat(tap)
        guard isStereoFloatPCM(format) else { throw AudioCaptureError.unsupportedTapFormat }
        let configuration = CaptureAggregateConfiguration(
            tapUID: tapUID,
            subdeviceUIDs: route.leaves
        )
        let aggregate = try hal.createAggregate(configuration)
        let aggregateObject = SessionObject(id: aggregate, uid: configuration.uid)
        session.aggregate = aggregateObject
        guard try isCurrent(aggregateObject, readUID: hal.deviceUID) else {
            throw AudioCaptureError.coreAudio(kAudioHardwareBadDeviceError)
        }

        let streams = try hal.tapStreamPlan(device: aggregate)
        let source = try CaptureSource(bufferIndex: streams.tapIndex)
        session.source = source
        let ioProc = try hal.createIOProc(device: aggregate, context: source.attach())
        session.ioProc = ioProc
        if !streams.outputUsage.isEmpty {
            try hal.setStreamUsage(device: aggregate, ioProc: ioProc, scope: kAudioObjectPropertyScopeOutput,
                                   enabled: streams.outputUsage)
        }
        try hal.setStreamUsage(device: aggregate, ioProc: ioProc, scope: kAudioObjectPropertyScopeInput,
                               enabled: streams.inputUsage)
        guard try isCurrent(aggregateObject, readUID: hal.deviceUID) else {
            throw AudioCaptureError.coreAudio(kAudioHardwareBadDeviceError)
        }
        try hal.start(device: aggregate, ioProc: ioProc)
        session.started = true
        health = CaptureHealth(nominalRate: format.mSampleRate, startedAt: now())
    }

    private func topology(of root: AudioObjectID) throws -> RouteTopology {
        var route = RouteTopology()
        var seenUIDs = Set<String>()

        func visit(_ device: AudioObjectID) throws {
            guard device != kAudioObjectUnknown, route.devices.insert(device).inserted else { return }
            guard hal.objectExists(device) else { throw AudioCaptureError.outputDeviceUnavailable }
            if let children = try hal.activeSubdevices(of: device) {
                route.aggregates.insert(device)
                for child in children { try visit(child) }
            } else {
                let uid = try hal.deviceUID(device)
                if seenUIDs.insert(uid).inserted { route.leaves.append(uid) }
            }
        }

        try visit(root)
        return route
    }

    private func closeSession() throws {
        dispatchPrecondition(condition: .onQueue(controlQueue))
        health = nil
        consumers = nil
        session.source?.detach()
        if let aggregate = session.aggregate {
            do { try closeAggregate(aggregate) }
            catch AudioCaptureError.coreAudio(kAudioHardwareBadObjectError),
                  AudioCaptureError.coreAudio(kAudioHardwareBadDeviceError) {
                // The aggregate disappeared while the HAL was tearing it down.
            }
        }
        session.aggregate = nil
        session.ioProc = nil
        session.started = false
        if let tap = session.tap {
            do {
                if try isCurrent(tap, readUID: hal.tapUID) { try hal.destroyTap(tap.id) }
            } catch AudioCaptureError.coreAudio(kAudioHardwareBadObjectError) {
                // The tap disappeared between validation and destruction.
            }
        }
        session = Session()
    }

    private func closeAggregate(_ aggregate: SessionObject) throws {
        guard try isCurrent(aggregate, readUID: hal.deviceUID) else { return }
        let device = aggregate.id
        if let ioProc = session.ioProc {
            if session.started {
                do { try hal.stop(device: device, ioProc: ioProc) }
                catch AudioCaptureError.coreAudio(kAudioHardwareNotRunningError) {}
                session.started = false
            }
            try hal.destroyIOProc(device: device, ioProc: ioProc)
            session.ioProc = nil
        }
        try hal.destroyAggregate(device)
    }

    private func isCurrent(_ object: SessionObject, readUID: (AudioObjectID) throws -> String) throws -> Bool {
        guard hal.objectExists(object.id) else { return false }
        guard let uid = object.uid else { return true }
        do { return try readUID(object.id) == uid }
        catch AudioCaptureError.coreAudio(kAudioHardwareUnknownPropertyError) { return false }
    }

    private func stopCapture() throws {
        captureRequested = false
        captureStatus = .stopped
        timer?.cancel()
        timer = nil
        watches.cancel(hal: hal)
        watchesDirty = true
        watchRetryAt = nil
        processActivityDirty = true
        try closeSession()
    }

    private func startTimer() {
        guard automaticallyPoll, timer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: controlQueue)
        timer.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100), leeway: .milliseconds(10))
        timer.setEventHandler { [weak self] in self?.poll() }
        timer.activate()
        self.timer = timer
    }

    private func poll() {
        guard captureRequested else { return }
        if needsReconnect, retryAt.map({ $0 <= now() }) ?? true {
            try? reconnect()
            return
        }
        if watchesDirty, watchRetryAt.map({ $0 <= now() }) ?? true { refreshWatches() }
        updateHealth()
    }

    private func reconnect() throws {
        captureStatus = .reconnecting
        // Retire per-object registrations before the HAL can reuse a numeric ID.
        updateWatches(Self.systemProperties)
        do {
            try closeSession()
            do { try openSession() }
            catch {
                try? closeSession()
                throw error
            }
            needsReconnect = false
            retryAt = nil
            retryDelay = .milliseconds(250)
            refreshWatches()
            updateHealth()
        } catch {
            needsReconnect = true
            retryAt = now().advanced(by: retryDelay)
            retryDelay = min(retryDelay * 2, .seconds(2))
            refreshWatches()
            throw error
        }
    }

    private func refreshWatches() {
        var devices = session.route.devices
        var aggregates = session.route.aggregates
        if let input = try? hal.defaultInputDevice(), hal.objectExists(input) {
            devices.insert(input)
            if let inputRoute = try? topology(of: input) {
                devices.formUnion(inputRoute.devices)
                aggregates.formUnion(inputRoute.aggregates)
            }
        }
        if let aggregate = session.aggregate { devices.insert(aggregate.id) }
        let deviceProperties = devices.flatMap { device in
            [HALProperty(device, kAudioDevicePropertyNominalSampleRate), HALProperty(device, kAudioDevicePropertyDeviceIsAlive)]
        }
        if let processes = try? hal.processObjects() {
            outputProcesses = processes.filter { $0 != session.ownProcess && $0 != kAudioObjectUnknown }
        }
        let membershipProperties = aggregates.flatMap {
            [HALProperty($0, kAudioAggregateDevicePropertyActiveSubDeviceList),
             HALProperty($0, kAudioAggregateDevicePropertyMainSubDevice)]
        }
        let processProperties = outputProcesses.flatMap {
            [HALProperty($0, kAudioProcessPropertyIsRunning),
             HALProperty($0, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeOutput)]
        }
        let required = Self.systemProperties + deviceProperties + membershipProperties + processProperties
        updateWatches(required)
        watchesDirty = required.contains { !watches.contains($0) }
        watchRetryAt = watchesDirty ? now().advanced(by: .seconds(1)) : nil
        processActivityDirty = true
    }

    private func updateWatches(_ properties: [HALProperty]) {
        // Install the service watcher first so a restart invalidates later notifications.
        watches.update(properties, hal: hal, queue: controlQueue) {
            [weak self] property, id in self?.propertyChanged(property, watchID: id)
        }
    }

    private func propertyChanged(_ property: HALProperty, watchID: UInt64) {
        dispatchPrecondition(condition: .onQueue(controlQueue))
        guard captureRequested, watches.isCurrent(property, id: watchID) else { return }
        switch property.selector {
        case kAudioProcessPropertyIsRunning, kAudioProcessPropertyDevices:
            processActivityDirty = true
            return
        case kAudioHardwarePropertyProcessObjectList:
            watchesDirty = true
            watchRetryAt = nil
            return
        case kAudioHardwarePropertyServiceRestarted:
            // The old server owns these IDs. Retire the local callback without calling HAL teardown.
            session.source?.detach()
            session = Session()
            health = nil
            consumers = nil
            watches.invalidate()
            watchesDirty = true
            watchRetryAt = nil
            outputProcesses.removeAll()
        default:
            break
        }
        needsReconnect = true
        retryAt = nil
        retryDelay = .milliseconds(250)
    }

    private func updateHealth() {
        guard let source = session.source else { return }
        if processActivityDirty {
            expectsSignal = outputProcesses.contains(where: hal.processExpectsOutput)
            processActivityDirty = false
        }
        if let updated = health?.update(studio_capture_source_observe(source.storage), at: now(),
                                        expectingSignal: expectsSignal) {
            if updated == .zeroStream(.noFrames), captureStatus != updated {
                studio_capture_source_discard_buffered_pcm(source.storage)
            }
            captureStatus = updated
        }
        if consumers == nil, let rate = health?.sampleRate?.effective {
            consumers = CaptureConsumers(source: source, sampleRate: rate, keyProfile: keyProfile, meterReset: meterReset)
        }
    }

    private struct Session {
        var ownProcess: AudioObjectID?
        var route = RouteTopology()
        var tap: SessionObject?
        var aggregate: SessionObject?
        var source: CaptureSource?
        var ioProc: AudioDeviceIOProcID?
        var started = false
    }

    private struct SessionObject {
        let id: AudioObjectID
        var uid: String?
    }

    private struct RouteTopology {
        var devices = Set<AudioObjectID>()
        var aggregates = Set<AudioObjectID>()
        var leaves: [String] = []
    }
}

final class CaptureSource: @unchecked Sendable {
    let storage: OpaquePointer

    init(bufferIndex: Int) throws {
        guard let index = UInt32(exactly: bufferIndex), let storage = studio_capture_source_create(index) else {
            throw AudioCaptureError.captureStorageUnavailable
        }
        self.storage = storage
    }

    deinit { studio_capture_source_destroy(storage) }

    func attach() throws -> UnsafeMutableRawPointer {
        guard let context = studio_capture_source_attach(storage) else {
            throw AudioCaptureError.captureStorageUnavailable
        }
        return context
    }

    func detach() { studio_capture_source_detach(storage) }
}
