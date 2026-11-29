import Foundation
import Synchronization

public enum SSDBeatAnalysisError: Error, Equatable {
    case pythonUnavailable
    case workerUnavailable
    case volumeUnavailable
    case workerFailed(stage: String, status: Int32)
    case invalidAudioAnalysis
}

/// Runs the bundled analysis entry point using the Python environment provisioned on the SSD.
public struct SSDBeatAnalyzer: BeatAnalyzing {
    private let ssdRoot: URL
    private let environment: [String: String]

    public init(ssdRoot: URL, environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.ssdRoot = ssdRoot.standardizedFileURL.resolvingSymlinksInPath()
        self.environment = environment
    }

    public func analyze(_ url: URL, mode: BeatAnalysisMode) async throws -> BeatAnalysis {
        try Task.checkCancellation()
        let files = FileManager.default
        let python = ssdRoot.appending(path: ".venv/bin/python")
        let rootPrefix = ssdRoot.path.hasSuffix("/") ? ssdRoot.path : ssdRoot.path + "/"
        guard files.isExecutableFile(atPath: python.path),
              python.resolvingSymlinksInPath().path.hasPrefix(rootPrefix)
        else {
            throw SSDBeatAnalysisError.pythonUnavailable
        }
        guard let script = Bundle.module.url(forResource: "beat_analysis", withExtension: "py") else {
            throw SSDBeatAnalysisError.workerUnavailable
        }

        let processes = AnalysisProcesses()
        let monitor = try SSDUnmountMonitor(root: ssdRoot) {
            processes.stop(because: SSDBeatAnalysisError.volumeUnavailable)
        }
        defer { withExtendedLifetime(monitor) {} }
        try processes.checkRunning()

        let workspace = ssdRoot.appending(path: "index-work")
        let job = workspace.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let weights = ssdRoot.appending(path: "models/all-in-one-mlx")
        let caches = ssdRoot.appending(path: "cache")
        let demucs = ssdRoot.appending(path: "models/demucs-mlx")
        guard [job, weights, caches, demucs].allSatisfy({
            $0.resolvingSymlinksInPath().path.hasPrefix(rootPrefix)
        }) else {
            throw SSDBeatAnalysisError.volumeUnavailable
        }
        do {
            try files.createDirectory(at: workspace, withIntermediateDirectories: false)
        } catch CocoaError.fileWriteFileExists {
            guard try workspace.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
                throw CocoaError(.fileWriteFileExists)
            }
        }
        try files.createDirectory(at: job, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: job) }

        let structureDirectory = job.appending(path: "structure")
        let audioOutput = job.appending(path: "audio.ndjson")
        try Data().write(to: audioOutput)
        let output = try FileHandle(forWritingTo: audioOutput)
        defer { try? output.close() }

        let environment = self.environment.merging([
            "STUDIOHUB_SSD_ROOT": ssdRoot.path,
            "PATH": python.deletingLastPathComponent().path + ":" +
                (self.environment["PATH"] ?? "/usr/bin:/bin"),
            "TMPDIR": job.path,
            "TMP": job.path,
            "TEMP": job.path,
            "XDG_CACHE_HOME": caches.path,
            "HF_HOME": caches.appending(path: "huggingface").path,
            "HF_HUB_CACHE": caches.appending(path: "huggingface/hub").path,
            "UV_CACHE_DIR": caches.appending(path: "uv").path,
            "UV_PYTHON_INSTALL_DIR": ssdRoot.appending(path: "python").path,
            "TORCH_HOME": caches.appending(path: "torch").path,
            "DEMUCS_MLX_CACHE_DIR": demucs.path,
            "MLX_AUDIO_SEPARATOR_DEMUCS_CACHE_DIR": ssdRoot.appending(path: "models/separator-demucs").path,
        ]) { _, override in override }

        let prefix = ["-I", "-B", script.path]
        try await processes.run(
            python, arguments: prefix + ["demix", url.path], in: job, environment: environment,
            stage: "demix")
        try await processes.run(
            python,
            arguments: prefix + [
                "structure", url.path, "--out-dir", structureDirectory.path,
                "--model", mode.harmonixModel, "--mlx-weights-dir", weights.path,
                "--stems-dir", job.appending(path: "stems").path,
                "--mlx-batch-size", "1", "--no-ensemble-parallel", "--no-multiprocess", "--no-mlx-compile",
            ],
            in: job, environment: environment, stage: "structure")
        try await processes.run(
            python, arguments: prefix + ["audio", url.path], in: job, environment: environment,
            stage: "audio", standardOutput: output)

        let decoder = JSONDecoder()
        let structureOutput = structureDirectory.appending(
            path: url.deletingPathExtension().lastPathComponent + ".json")
        let structure = try decoder.decode(BeatStructure.self, from: Data(contentsOf: structureOutput))
        let audio = try decoder.decode(WorkerEvent.self, from: Data(contentsOf: audioOutput))
        guard audio.type == "analysis", audio.audio.durationSeconds > 0 else {
            throw SSDBeatAnalysisError.invalidAudioAnalysis
        }
        try processes.checkRunning()
        return BeatAnalysis(structure: structure, audio: audio.audio)
    }

    private struct WorkerEvent: Decodable {
        let type: String
        let audio: BeatAudioAnalysis
    }
}

private final class AnalysisProcesses: Sendable {
    private struct State {
        var process: Process?
        var stopped: (any Error)?
    }

    private let state = Mutex(State())

    func checkRunning() throws {
        try Task.checkCancellation()
        if let error = state.withLock({ $0.stopped }) { throw error }
    }

    func run(
        _ executable: URL, arguments: [String], in directory: URL, environment: [String: String],
        stage: String, standardOutput: FileHandle = .standardError
    ) async throws {
        let status: Int32 = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                do {
                    try state.withLock { state in
                        try Task.checkCancellation()
                        if let error = state.stopped { throw error }
                        let process = Process()
                        process.executableURL = executable
                        process.arguments = arguments
                        process.currentDirectoryURL = directory
                        process.environment = environment
                        process.standardOutput = standardOutput
                        process.standardError = FileHandle.standardError
                        process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
                        try process.run()
                        state.process = process
                    }
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            self.stop(because: CancellationError())
        }
        try checkRunning()
        guard status == 0 else { throw SSDBeatAnalysisError.workerFailed(stage: stage, status: status) }
    }

    func stop(because error: any Error) {
        state.withLock { state in
            guard state.stopped == nil else { return }
            state.stopped = error
            if let process = state.process, process.isRunning {
                process.terminate()
            }
        }
    }
}
