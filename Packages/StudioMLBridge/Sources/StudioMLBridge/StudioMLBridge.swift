import Dispatch
import Foundation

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
        let request: Data
        let updates: AsyncThrowingStream<WorkerJobUpdate, Error>.Continuation
        var ssdLease: FileHandle?
        var process: WorkerProcess?
        var parser = WorkerNDJSONParser()
        var failure: (any Error)?
        var terminal: WorkerEvent?

        init(id: String, request: Data, updates: AsyncThrowingStream<WorkerJobUpdate, Error>.Continuation) {
            self.id = id
            self.request = request
            self.updates = updates
        }
    }

    // DiskArbitration callbacks, job state, and pipe callbacks share this queue.
    let queue = DispatchQueue(label: "com.studiohub.ml-bridge")
    private let command: @Sendable (URL) -> WorkerCommand
    private var arbitration: SSDArbitration?
    private var disk = SSDStateMachine()
    private var diskObservers: [UUID: AsyncStream<SSDStatus>.Continuation] = [:]
    private var job: Job?
    private var recording = false

    /// Pass the repository's Worker directory, with Scripts alongside it.
    public convenience init(
        workerDirectory: URL, ssd: SSDConfiguration,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws {
        self.init { root in
            WorkerCommand.studioWorker(directory: workerDirectory, ssdRoot: root, environment: environment)
        }
        try queue.sync {
            let arbitration = try SSDArbitration(configuration: ssd, bridge: self)
            self.arbitration = arbitration
            arbitration.start()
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
        queue.sync { disk.status }
    }

    /// Emits the current state immediately and then each availability change.
    public func ssdStatuses() -> AsyncStream<SSDStatus> {
        queue.sync {
            let token = UUID()
            let (stream, observer) = AsyncStream<SSDStatus>.makeStream()
            observer.onTermination = { [weak self] _ in
                self?.queue.async { [weak self] in self?.diskObservers[token] = nil }
            }
            diskObservers[token] = observer
            observer.yield(disk.status)
            return stream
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

    public func start(_ request: WorkerRequest) throws -> WorkerJob {
        guard request.input.isFileURL else { throw StudioMLBridgeError.invalidInputURL }
        var data = try JSONEncoder().encode(request)
        data.append(0x0A)
        return try queue.sync {
            guard job == nil else { throw StudioMLBridgeError.busy }
            guard isSSDOnline else { throw StudioMLBridgeError.ssdOffline }
            let (stream, updates) = AsyncThrowingStream<WorkerJobUpdate, Error>.makeStream()
            let job = Job(id: request.id, request: data, updates: updates)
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
            if recording {
                updates.yield(.pausedForRecording)
            } else {
                launch(job)
            }
            return WorkerJob(id: request.id, updates: stream, cancelJob: cancel)
        }
    }

    /// Accepts the host's DAW input-activity signal. Call from a control queue.
    public func setDAWRecordingActive(_ active: Bool) {
        queue.async {
            guard self.recording != active else { return }
            self.recording = active
            guard let job = self.job, job.failure == nil else { return }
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
            stopJob(because: StudioMLBridgeError.ssdOffline, replaceFailure: true)
        }
    }

    private func launch(_ job: Job) {
        do {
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
            try process.start(request: job.request)
            job.process = process
            job.updates.yield(.running)
        } catch {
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
                    job.terminal = event
                    continue
                }
                guard event.id == job.id else {
                    throw StudioMLBridgeError.invalidProtocol("Unexpected request ID.")
                }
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
        if let failure = job.failure {
            finish(job, throwing: failure)
        } else if let terminal = job.terminal, case .error(let message) = terminal.payload {
            job.updates.yield(.event(terminal))
            finish(job, throwing: StudioMLBridgeError.workerError(message))
        } else if status != 0 {
            finish(job, throwing: StudioMLBridgeError.workerExited(status: status, stderr: stderr))
        } else if let terminal = job.terminal {
            job.updates.yield(.event(terminal))
            finish(job)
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
}
