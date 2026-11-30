import Foundation

public enum BeatIndexPriority: Sendable {
    case background
    case interactive
}

public enum BeatIndexEvent: Sendable {
    case indexed(BeatTrack)
    case failed(URL, any Error)
}

public enum BeatIndexError: Error, Equatable {
    case fileChangedDuringAnalysis
}

/// Runs at most one analysis at a time. Interactive requests are promoted ahead of queued batch work.
public actor BeatIndexer {
    private struct Job {
        let url: URL
        var mode: BeatAnalysisMode
        var priority: BeatIndexPriority
        var ticket: UInt64 = 0
    }

    private struct QueueEntry {
        let url: URL
        let ticket: UInt64
    }

    let library: BeatLibrary
    private let analyzer: any BeatAnalyzing
    private let onEvent: @Sendable (BeatIndexEvent) -> Void
    private var pending: [URL: Job] = [:]
    private var background: ArraySlice<QueueEntry> = []
    private var interactive: [QueueEntry] = []
    private var nextTicket: UInt64 = 0
    private var active: Task<Void, Never>?
    private var recordingActive = false
    private var separationActive = false
    private var stopped = false

    public init(
        library: BeatLibrary,
        analyzer: any BeatAnalyzing,
        onEvent: @escaping @Sendable (BeatIndexEvent) -> Void = { _ in }
    ) {
        self.library = library
        self.analyzer = analyzer
        self.onEvent = onEvent
    }

    public func enqueue(
        _ files: [URL], mode: BeatAnalysisMode = .balanced, priority: BeatIndexPriority = .background
    ) {
        guard !stopped else { return }
        for file in files where file.isFileURL {
            queue(Job(url: file.standardizedFileURL, mode: mode, priority: priority))
        }
        startNext()
    }

    /// Feed recording state from the host. An in-flight job restarts after recording stops.
    public func setRecordingActive(_ isActive: Bool) {
        recordingActive = isActive
        if isActive {
            active?.cancel()
        } else {
            startNext()
        }
    }

    /// Give Stem Studio exclusive use of the inference worker budget.
    public func setSeparationActive(_ isActive: Bool) async {
        separationActive = isActive
        if isActive {
            let task = active
            task?.cancel()
            await task?.value
        } else {
            startNext()
        }
    }

    /// Drop this catalog's queue before closing or replacing its SSD session.
    public func shutdown() async {
        stopped = true
        pending.removeAll()
        background = []
        interactive = []
        let task = active
        task?.cancel()
        await task?.value
    }

    private func queue(_ job: Job) {
        var job = job
        if let existing = pending[job.url] {
            if existing.mode == .ultra { job.mode = .ultra }
            if existing.priority == .interactive { job.priority = .interactive }
            if existing.priority == job.priority {
                job.ticket = existing.ticket
                pending[job.url] = job
                return
            }
        }
        let entry = QueueEntry(url: job.url, ticket: nextTicket)
        job.ticket = nextTicket
        nextTicket += 1
        if job.priority == .interactive {
            interactive.append(entry)
        } else {
            background.append(entry)
        }
        pending[job.url] = job
    }

    private func nextJob() -> Job? {
        while let entry = interactive.popLast() ?? background.popFirst() {
            if pending[entry.url]?.ticket == entry.ticket {
                return pending.removeValue(forKey: entry.url)
            }
        }
        background = []
        return nil
    }

    private func startNext() {
        guard !stopped, active == nil, !recordingActive, !separationActive, let job = nextJob() else { return }
        active = Task(priority: .utility) {
            do {
                if let track = try await index(job) {
                    onEvent(.indexed(track))
                }
            } catch {
                if Task.isCancelled {
                    if !stopped { queue(job) }
                } else {
                    onEvent(.failed(job.url, error))
                }
            }
            active = nil
            startNext()
        }
    }

    private func index(_ job: Job) async throws -> BeatTrack? {
        let version = try BeatFileVersion(at: job.url)
        if let existing = try await library.track(atPath: job.url.path),
           !existing.isMissing,
           existing.indexedFileSize == version.size,
           existing.indexedModificationTime == version.modifiedAt,
           existing.analysisMode == job.mode || existing.analysisMode == .ultra {
            return nil
        }

        try Task.checkCancellation()
        let analysis = try await analyzer.analyze(job.url, mode: job.mode)
        try Task.checkCancellation()
        guard try BeatFileVersion(at: job.url) == version else {
            throw BeatIndexError.fileChangedDuringAnalysis
        }
        return try await library.storeAnalysis(analysis, url: job.url, version: version, mode: job.mode)
    }
}

extension BeatLibrary {
    fileprivate func storeAnalysis(
        _ analysis: BeatAnalysis, url: URL, version: BeatFileVersion, mode: BeatAnalysisMode
    ) async throws -> BeatTrack {
        let tempo = BeatTempo.detect(
            bpm: analysis.structure.bpm, onsetDensity: analysis.audio.onsetDensity,
            rms: analysis.audio.rms, danceability: analysis.audio.danceability)
        let drop = BeatDropDetector.detect(structure: analysis.structure, subBass: analysis.audio.subBass ?? [])
        return try await pool.write { db in
            var track = try Self.track(atPath: url.path, in: db)
                ?? BeatTrack(path: url.path, title: url.deletingPathExtension().lastPathComponent)
            track.durationSeconds = analysis.audio.durationSeconds
            track.musicalKey = analysis.audio.musicalKey
            track.keyStrength = analysis.audio.keyStrength
            if track.registeredFileSize != version.size || track.registeredModificationTime != version.modifiedAt
                || track.bitrateKbps == nil {
                track.bitrateKbps = analysis.audio.bitrateKbps
            }
            track.isClipped = analysis.audio.isClipped
            track.detectedBPM = tempo?.detectedBPM
            track.halfTimeCandidate = tempo?.isHalfTimeCandidate
            track.bpm = tempo?.bpm(useHalfSpeed: track.halfSpeedOverride)
            track.dropSeconds = drop
            track.analysisMode = mode
            track.fileMissing = nil
            track.indexedFileSize = version.size
            track.indexedModificationTime = version.modifiedAt
            let id = try Self.save(&track, in: db)
            try Self.replaceSegments(analysis.structure.segments, trackID: id, in: db)
            return track
        }
    }
}
