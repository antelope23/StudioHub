import Dispatch
import Foundation
import OSLog

public enum StudioDiagnostics {
    private static let subsystem = "com.studiohub.app"
    private static let firstEvent = Date.now
    static let worker: Logger = {
        startSession()
        return Logger(subsystem: subsystem, category: "MLWorker")
    }()

    public static func startSession() { _ = firstEvent }

    public static func export(to destination: URL) async throws {
        try await Task.detached(priority: .utility) {
            let store = try OSLogStore(scope: .currentProcessIdentifier)
            let predicate = NSPredicate(format: "subsystem == %@", subsystem)
            let start = store.position(date: firstEvent.addingTimeInterval(-1))
            let entries = try store.getEntries(at: start, matching: predicate)
            let formatter = ISO8601DateFormatter()
            var lines = ["StudioHub · \(ProcessInfo.processInfo.operatingSystemVersionString)"]
            for case let entry as OSLogEntryLog in entries {
                lines.append("\(formatter.string(from: entry.date)) [\(entry.category)] \(entry.composedMessage)")
            }
            if lines.count == 1 { lines.append("No diagnostic events in this session.") }
            try (lines.joined(separator: "\n") + "\n").write(to: destination, atomically: true, encoding: .utf8)
        }.value
    }
}

public enum WorkerJobUpdate: Equatable, Sendable {
    case running
    case pausedForRecording
    case cancelling
    case event(WorkerEvent)
}

public struct WorkerJob: Sendable {
    public let id: String
    public let updates: AsyncThrowingStream<WorkerJobUpdate, Error>
    fileprivate let cancelJob: @Sendable () -> Void

    public func cancel() { cancelJob() }
}

/// Owns one worker job at a time and keeps its SSD guarded until the process exits.
public final class StudioMLBridge: @unchecked Sendable {
    private final class Job {
        let token = UUID()
        let id: String
        let encodeRequest: @Sendable (Bool?) throws -> Data
        let module: WorkerV3Module?
        let isInspection: Bool
        let updates: AsyncThrowingStream<WorkerJobUpdate, Error>.Continuation
        var ssdLease: FileHandle?
        var process: WorkerProcess?
        var parser = WorkerNDJSONParser()
        var failure: (any Error)?
        var terminal: WorkerEvent?
        var progress: Double = 0

        init(id: String, module: WorkerV3Module?, isInspection: Bool,
             encodeRequest: @escaping @Sendable (Bool?) throws -> Data,
             updates: AsyncThrowingStream<WorkerJobUpdate, Error>.Continuation) {
            self.id = id
            self.module = module
            self.encodeRequest = encodeRequest
            self.isInspection = isInspection
            self.updates = updates
        }
    }

    // DiskArbitration callbacks, job state, and pipe callbacks share this queue.
    let queue = DispatchQueue(label: "com.studiohub.ml-bridge", qos: .utility)
    private let command: @Sendable (URL) -> WorkerCommand
    private var arbitration: SSDArbitration?
    private var disk = SSDStateMachine()
    private var diskObservers: [UUID: AsyncStream<SSDStatus>.Continuation] = [:]
    private var job: Job?
    private var cacheCleanup: Task<Void, Never>?
    private var recording = false
    private var commercialSafeOnly: Bool?

    /// Pass the repository's Worker directory, with Scripts alongside it.
    public convenience init(
        workerDirectory: URL, ssd: SSDConfiguration,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) async throws {
        self.init { root in
            WorkerCommand.studioWorker(directory: workerDirectory, ssdRoot: root, environment: environment)
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            queue.async {
                continuation.resume(with: Result {
                    let arbitration = try SSDArbitration(configuration: ssd, bridge: self)
                    self.arbitration = arbitration
                    arbitration.start()
                })
            }
        }
    }

    init(command: @escaping @Sendable (URL) -> WorkerCommand) {
        self.command = command
    }

    deinit {
        for observer in diskObservers.values { observer.finish() }
        job?.updates.finish(throwing: CancellationError())
    }

    public var ssdStatus: SSDStatus {
        get async {
            await withCheckedContinuation { continuation in
                queue.async { continuation.resume(returning: self.disk.status) }
            }
        }
    }

    /// Emits the current state immediately and then each availability change.
    public func ssdStatuses() async -> AsyncStream<SSDStatus> {
        let queue = self.queue
        return await withCheckedContinuation { continuation in
            queue.async { [self] in
                let token = UUID()
                let (stream, observer) = AsyncStream<SSDStatus>.makeStream(bufferingPolicy: .bufferingNewest(1))
                observer.onTermination = { [weak self] _ in
                    queue.async { [weak self] in self?.diskObservers[token] = nil }
                }
                self.diskObservers[token] = observer
                observer.yield(self.disk.status)
                continuation.resume(returning: stream)
            }
        }
    }

    /// Mounts the selected volume if it is connected and currently unmounted.
    public func mountSSD() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            queue.async {
                guard let arbitration = self.arbitration else {
                    continuation.resume(throwing: StudioMLBridgeError.ssdOffline)
                    return
                }
                arbitration.mount(deviceName: self.disk.volume?.deviceName, continuation: continuation)
            }
        }
    }

    public func start(_ request: WorkerRequest) async throws -> WorkerJob {
        guard request.input.isFileURL else { throw StudioMLBridgeError.invalidInputURL }
        let data = try JSONEncoder().encode(request) + Data([0x0A])
        return try await submit(id: request.id, isInspection: request.isInspection) { _ in data }
    }

    public func start(_ request: WorkerV3Request) async throws -> WorkerJob {
        try await submit(id: request.id, module: request.operation.module, isInspection: false) { mode in
            var request = request
            if let mode { request.commercialSafeOnly = mode }
            return try JSONEncoder().encode(request) + Data([0x0A])
        }
    }

    public func buildRemake(
        input: URL, options: RemakeOptions, id: String = UUID().uuidString,
        onUpdate: @escaping @Sendable (WorkerJobUpdate) async -> Void = { _ in }
    ) async throws -> RemakeManifest {
        try Task.checkCancellation()
        let job = try await start(WorkerV3Request(input: input, operation: .dawRemake(options), id: id))
        // Cancelling the consumer would end AsyncThrowingStream iteration before
        // WorkerProcess has reaped the process group and released the SSD lease.
        let drain = Task.detached(priority: .utility) {
            var result: WorkerV3Result?
            for try await update in job.updates {
                if case .event(let event) = update, case .result(.v3(let terminal)) = event.payload {
                    result = terminal
                } else {
                    await onUpdate(update)
                }
            }
            guard let result else { throw StudioMLBridgeError.missingResult(stderr: "") }
            return try result.readRemakeManifest()
        }
        let manifest = try await withTaskCancellationHandler {
            try await drain.value
        } onCancel: {
            job.cancel()
        }
        try Task.checkCancellation()
        return manifest
    }

    public func cleanTempCache() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            queue.async {
                do {
                    guard self.job == nil, self.cacheCleanup == nil else { throw StudioMLBridgeError.busy }
                    guard let device = self.disk.volume?.deviceName else { throw StudioMLBridgeError.ssdOffline }
                    let root = try self.disk.beginRender()
                    let configuration = self.arbitration?.configuration
                    self.cacheCleanup = Task.detached(priority: .utility) {
                        let result = Result {
                            try SSDTempCache.clean(root: root, expectedDeviceName: device, configuration: configuration)
                        }
                        self.queue.async {
                            self.disk.endRender()
                            self.cacheCleanup = nil
                            continuation.resume(with: result)
                        }
                    }
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Applies to V3 requests that have yet to reach the worker, including a job deferred for recording.
    public func setCommercialSafeOnly(_ enabled: Bool) {
        queue.async { self.commercialSafeOnly = enabled }
    }

    private func submit(
        id: String, module: WorkerV3Module? = nil, isInspection: Bool,
        encode: @escaping @Sendable (Bool?) throws -> Data
    ) async throws -> WorkerJob {
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result {
                    try self.start(id: id, module: module, isInspection: isInspection, encode: encode)
                })
            }
        }
    }

    private func start(
        id: String, module: WorkerV3Module?, isInspection: Bool,
        encode: @escaping @Sendable (Bool?) throws -> Data
    ) throws -> WorkerJob {
        guard job == nil, cacheCleanup == nil else { throw StudioMLBridgeError.busy }
        guard isSSDOnline else { throw StudioMLBridgeError.ssdOffline }
        let (stream, updates) = AsyncThrowingStream<WorkerJobUpdate, Error>.makeStream()
        let job = Job(id: id, module: module, isInspection: isInspection, encodeRequest: encode, updates: updates)
        let token = job.token
        let cancel: @Sendable () -> Void = { [weak self] in
            self?.queue.async { [weak self] in
                guard let self, self.job?.token == token else { return }
                self.stopJob(because: CancellationError())
            }
        }
        updates.onTermination = { reason in
            if case .cancelled = reason { cancel() }
        }
        self.job = job
        if recording && !job.isInspection {
            updates.yield(.pausedForRecording)
        } else {
            launch(job)
        }
        return WorkerJob(id: id, updates: stream, cancelJob: cancel)
    }

    /// Accepts the host's DAW input-activity signal. Call from a control queue.
    public func setDAWRecordingActive(_ active: Bool) {
        queue.async {
            guard self.recording != active else { return }
            self.recording = active
            guard let job = self.job, job.failure == nil, !job.isInspection else { return }
            if let process = job.process {
                if process.setPaused(active) {
                    job.updates.yield(active ? .pausedForRecording : .running)
                }
            } else if !active {
                self.launch(job)
            }
        }
    }

    func observeSSD(_ volume: SSDStateMachine.Volume) {
        let previous = disk.status
        let interrupted = disk.observe(volume)
        ssdDidChange(from: previous, interrupted: interrupted)
    }

    func disappearSSD(_ deviceName: String) {
        let previous = disk.status
        let interrupted = disk.disappear(deviceName)
        ssdDidChange(from: previous, interrupted: interrupted)
    }

    func allowsSSDUnmount(_ deviceName: String) -> Bool { disk.allowsUnmount(deviceName) }
    func allowsSSDEject(_ deviceName: String) -> Bool { disk.allowsEject(deviceName) }
    private var isSSDOnline: Bool {
        if case .online = disk.status { return true }
        return false
    }

    private func ssdDidChange(from previous: SSDStatus, interrupted: Bool) {
        if disk.status != previous {
            for observer in diskObservers.values { observer.yield(disk.status) }
        }
        if interrupted || !isSSDOnline {
            cacheCleanup?.cancel()
            stopJob(because: StudioMLBridgeError.ssdOffline, replaceFailure: true)
        }
    }

    private func launch(_ job: Job) {
        StudioDiagnostics.worker.notice("Starting job \(job.id, privacy: .public)")
        do {
            let request = try job.encodeRequest(commercialSafeOnly)
            let root = try disk.beginRender()
            if let arbitration, let volume = disk.volume {
                job.ssdLease = try arbitration.retainMount(volume, root: root)
            }
            let process = WorkerProcess(
                command: command(root), queue: queue,
                onStdout: { [weak self] bytes in self?.receiveStdout(bytes) },
                onPipeError: { [weak self] error in self?.stopJob(because: error) },
                // Keep the bridge and its unmount guard alive until cleanup.
                onExit: { status, stderr in self.processExited(status: status, stderr: stderr) }
            )
            job.process = process
            try process.start(request: request)
            if job.failure == nil { job.updates.yield(.running) }
        } catch {
            StudioDiagnostics.worker.error("Job \(job.id, privacy: .public) could not start: \(error.localizedDescription, privacy: .public)")
            finish(job, throwing: error)
        }
    }

    private func receiveStdout(_ bytes: Data?) {
        guard let job, job.failure == nil else { return }
        do {
            let events = try bytes.map { try job.parser.append($0) } ?? job.parser.finish()
            for event in events {
                guard job.terminal == nil else {
                    throw StudioMLBridgeError.invalidProtocol("Event after terminal response.")
                }
                if case .error = event.payload, event.id == nil {
                    log(event, jobID: job.id)
                    job.terminal = event
                    continue
                }
                guard event.id == job.id else {
                    throw StudioMLBridgeError.invalidProtocol("Unexpected request ID.")
                }
                guard event.v3Module == job.module else {
                    throw StudioMLBridgeError.invalidProtocol("Unexpected V3 module.")
                }
                if case .v3Progress(let progress) = event.payload {
                    guard progress.fraction >= job.progress, progress.fraction < 1 else {
                        throw StudioMLBridgeError.invalidProtocol("Invalid V3 progress.")
                    }
                    job.progress = progress.fraction
                }
                log(event, jobID: job.id)
                switch event.payload {
                case .result, .error: job.terminal = event
                default: job.updates.yield(.event(event))
                }
            }
        } catch let error as StudioMLBridgeError {
            stopJob(because: error)
        } catch {
            stopJob(because: StudioMLBridgeError.invalidProtocol(String(describing: error)))
        }
    }

    private func stopJob(because error: any Error, replaceFailure: Bool = false) {
        guard let job else { return }
        if job.failure != nil {
            if replaceFailure { job.failure = error }
            return
        }
        job.failure = error
        job.updates.yield(.cancelling)
        if let process = job.process {
            process.terminate()
        } else {
            finish(job, throwing: error)
        }
    }

    private func processExited(status: Int32, stderr: String) {
        guard let job else { return }
        StudioDiagnostics.worker.notice("Job \(job.id, privacy: .public) exited with status \(status)")
        if !stderr.isEmpty {
            StudioDiagnostics.worker.debug("Worker stderr \(job.id, privacy: .public): \(stderr, privacy: .private)")
            let workerFailed: Bool
            if case .error? = job.terminal?.payload { workerFailed = true } else { workerFailed = status != 0 }
            if workerFailed, let lastLine = stderr.split(whereSeparator: \.isNewline).last {
                StudioDiagnostics.worker.error("Job \(job.id, privacy: .public) stderr: \(lastLine, privacy: .public)")
            }
        }
        if let failure = job.failure {
            finish(job, throwing: failure)
        } else if let terminal = job.terminal, case .error(let message) = terminal.payload {
            job.updates.yield(.event(terminal))
            let tail = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            let details = tail.isEmpty || message.contains(tail) ? message : message + "\n" + tail
            if terminal.v3Module != nil, let code = terminal.errorCode {
                finish(job, throwing: StudioMLBridgeError.v3WorkerError(code: code, message: details))
            } else {
                finish(job, throwing: StudioMLBridgeError.workerError(details))
            }
        } else if status != 0 {
            finish(job, throwing: StudioMLBridgeError.workerExited(status: status, stderr: stderr))
        } else if let terminal = job.terminal {
            do {
                if case .result(.v3(let result)) = terminal.payload {
                    guard case .online(let root) = disk.status else { throw StudioMLBridgeError.ssdOffline }
                    try result.verifyPublished(on: root, module: job.module)
                }
                job.updates.yield(.event(terminal))
                finish(job)
            } catch {
                finish(job, throwing: error)
            }
        } else {
            finish(job, throwing: StudioMLBridgeError.missingResult(stderr: stderr))
        }
    }

    private func finish(_ job: Job, throwing error: (any Error)? = nil) {
        job.ssdLease = nil
        disk.endRender()
        self.job = nil
        job.updates.finish(throwing: error)
    }

    private func log(_ event: WorkerEvent, jobID: String) {
        let logger = StudioDiagnostics.worker
        switch event.payload {
        case .source(let source), .result(.inspection(let source)):
            logger.notice("Job \(jobID, privacy: .public) source \(source.codec, privacy: .public), \(source.bitrateBPS ?? 0) bps")
        case .progress(let value):
            let stage = value.stage.rawValue
            logger.notice("Job \(jobID, privacy: .public) \(stage, privacy: .public) \(value.model ?? "", privacy: .public) model \(value.completedModels ?? 0)/\(value.totalModels ?? 0) complete, chunks \(value.completedChunks ?? 0)/\(value.totalChunks ?? 0), fraction \(value.fraction), ETA \(value.etaSeconds ?? -1) s")
        case .v3Progress(let value):
            logger.notice("Job \(jobID, privacy: .public) \(value.stage, privacy: .public), fraction \(value.fraction), ETA \(value.etaSeconds ?? -1) s")
        case .downloadProgress(let value):
            logger.notice("Job \(jobID, privacy: .public) download \(value.modelID, privacy: .public) \(value.downloadedBytes)/\(value.totalBytes ?? -1) bytes, \(value.speedBPS) B/s, ETA \(value.etaSeconds ?? -1) s")
        case .warning(let warning):
            logger.warning("Job \(jobID, privacy: .public) \(warning.code, privacy: .public): \(warning.message, privacy: .public)")
        case .result(.separation(let result)):
            let wavCount = result.stems.count + result.drumStems.count + (result.restoredMix == nil ? 0 : 1)
            logger.notice("Job \(jobID, privacy: .public) published \(wavCount) WAV files, MIDI \(result.drumsMIDI != nil)")
        case .result(.v3(let result)):
            logger.notice("Job \(jobID, privacy: .public) published \(result.artifacts.count) artifacts")
        case .error(let message):
            logger.error("Job \(jobID, privacy: .public) failed: \(message, privacy: .public)")
        }
    }
}
