import AVFAudio
import Darwin
import Foundation
import Observation

/// Streams an aligned folder of WAV stems through one audio engine.
@MainActor
@Observable
public final class MultiStemAuditionPlayer {
    public struct Stem: Identifiable, Equatable, Sendable {
        public let id: URL
        public let name: String
        public fileprivate(set) var isSoloed = false
        public fileprivate(set) var isMuted = false
        public fileprivate(set) var gain: Float = 1
    }

    public private(set) var stems: [Stem] = []
    public private(set) var duration: TimeInterval = 0
    public private(set) var position: TimeInterval = 0
    public private(set) var isPlaying = false
    public private(set) var volume: Float = 1

    private struct Track {
        let file: AVAudioFile
        let node = AVAudioPlayerNode()

        let frames: Range<AVAudioFramePosition>
        var sampleRate: Double { file.processingFormat.sampleRate }
        var duration: TimeInterval { Double(frames.count) / sampleRate }

        init(_ url: URL, frames: Range<AVAudioFramePosition>? = nil) throws {
            file = try AVAudioFile(forReading: url)
            self.frames = frames ?? 0..<file.length
            guard !self.frames.isEmpty, self.frames.lowerBound >= 0, self.frames.upperBound <= file.length else {
                throw CocoaError(.fileReadCorruptFile, userInfo: [NSURLErrorKey: url])
            }
        }
    }

    private let engine: AVAudioEngine
    @ObservationIgnored private var tracks: [Track] = []
    @ObservationIgnored private var clockTrack: Track?
    @ObservationIgnored private var playbackOrigin: TimeInterval = 0
    @ObservationIgnored private var positionUpdates: Task<Void, Never>?

    public convenience init() {
        self.init(engine: AVAudioEngine())
    }

    init(engine: AVAudioEngine) {
        self.engine = engine
    }

    deinit { positionUpdates?.cancel() }

    /// Loads every regular WAV recursively, including the worker's `drumsep` folder.
    public func load(directory: URL) throws {
        try load(files: Self.wavFiles(in: directory))
    }

    /// Loads specific layers from an artifact list, without also playing a combined mix.
    public func load(files: [URL]) throws {
        let tracks = try files.map { try Track($0) }
        install(tracks, clock: tracks.max { $0.duration < $1.duration })
    }

    /// The processed file defines the timeline. Both takes start together and
    /// switching the audible node never reschedules audio or moves the playhead.
    public func loadComparison(original: URL, result: URL, originalFrames: Range<AVAudioFramePosition>? = nil) throws {
        let processed = try Track(result)
        let source = try Track(original, frames: originalFrames)
        install([source, processed], clock: processed)
        soloOnly(result)
    }

    private func install(_ nextTracks: [Track], clock: Track?) {
        unload()
        tracks = nextTracks
        clockTrack = clock
        duration = clockTrack?.duration ?? 0
        for track in tracks {
            engine.attach(track.node)
            engine.connect(track.node, to: engine.mainMixerNode, format: track.file.processingFormat)
        }
        stems = tracks.map { Stem(id: $0.file.url, name: $0.file.url.deletingPathExtension().lastPathComponent) }
        if !tracks.isEmpty { engine.mainMixerNode.outputVolume = volume }
    }

    /// Stops playback and releases the files, for example when the SSD disappears.
    public func unload() {
        clearSchedule()
        engine.stop()
        for track in tracks { engine.detach(track.node) }
        tracks.removeAll()
        clockTrack = nil
        stems.removeAll()
        duration = 0
        position = 0
    }

    public func play() throws {
        guard !isPlaying, !tracks.isEmpty else { return }
        if position >= duration { position = 0 }
        try startPlayback()
    }

    public func pause() {
        guard isPlaying else { return }
        refreshPosition()
        if isPlaying { suspendPlayback() }
    }

    /// Seeks on the shared timeline and resumes immediately if playback was active.
    public func seek(to seconds: TimeInterval) throws {
        guard seconds.isFinite else { return }
        let target = min(max(0, seconds), duration)
        guard target != position else { return }
        let resume = isPlaying && target < duration
        if isPlaying { clearSchedule() }
        position = target
        if resume {
            try startPlayback()
        } else if engine.isRunning {
            engine.pause()
        }
    }

    /// Any solo limits playback to soloed stems. Mute takes precedence within that group.
    public func setSolo(_ isSoloed: Bool, for id: Stem.ID) {
        updateStem(id) { $0.isSoloed = isSoloed }
    }

    public func soloOnly(_ id: Stem.ID) {
        guard stems.contains(where: { $0.id == id }) else { return }
        for index in stems.indices { stems[index].isSoloed = stems[index].id == id }
        applyLevels()
    }

    public func setMute(_ isMuted: Bool, for id: Stem.ID) {
        updateStem(id) { $0.isMuted = isMuted }
    }

    /// Sets linear stem gain from 0 (silent) to 1 (unity).
    public func setGain(_ gain: Float, for id: Stem.ID) {
        guard gain.isFinite else { return }
        updateStem(id) { $0.gain = min(max(0, gain), 1) }
    }

    public func setVolume(_ volume: Float) {
        guard volume.isFinite else { return }
        self.volume = min(max(0, volume), 1)
        if !tracks.isEmpty { engine.mainMixerNode.outputVolume = self.volume }
    }

    private func updateStem(_ id: Stem.ID, update: (inout Stem) -> Void) {
        guard let index = stems.firstIndex(where: { $0.id == id }) else { return }
        update(&stems[index])
        applyLevels()
    }

    private func applyLevels() {
        let hasSolo = stems.contains(where: \.isSoloed)
        for (stem, track) in zip(stems, tracks) {
            let audible = !stem.isMuted && (!hasSolo || stem.isSoloed)
            track.node.volume = audible ? stem.gain : 0
        }
    }

    private func startPlayback() throws {
        var scheduled: [AVAudioPlayerNode] = []
        for track in tracks {
            guard position < track.duration else { continue }
            let length = track.frames.upperBound
            let offset = AVAudioFramePosition((position * track.sampleRate).rounded())
            let frame = min(length - 1, track.frames.lowerBound + offset)
            if track.node === clockTrack?.node {
                playbackOrigin = Double(frame - track.frames.lowerBound) / track.sampleRate
            }

            var next = frame
            while next < length {
                let count = AVAudioFrameCount(min(length - next, AVAudioFramePosition(AVAudioFrameCount.max)))
                track.node.scheduleSegment(track.file, startingFrame: next, frameCount: count,
                                           at: nil, completionHandler: nil)
                next += AVAudioFramePosition(count)
            }
            track.node.prepare(withFrameCount: AVAudioFrameCount(min(length - frame, 4096)))
            scheduled.append(track.node)
        }

        do {
            if !engine.isRunning {
                engine.prepare()
                try engine.start()
            }
            // Arm every node with the same host timestamp after their first frames are ready.
            let startTime = engine.isInManualRenderingMode ? nil :
                AVAudioTime(hostTime: mach_absolute_time() + AVAudioTime.hostTime(forSeconds: 0.1))
            for node in scheduled { node.play(at: startTime) }
        } catch {
            suspendPlayback()
            throw error
        }
        isPlaying = true
        positionUpdates = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(33)) } catch { return }
                guard let self else { return }
                self.refreshPosition()
            }
        }
    }

    func refreshPosition() {
        guard isPlaying, let node = clockTrack?.node else { return }
        guard engine.isRunning else {
            clearSchedule()
            return
        }
        // Before the first render quantum the node may return an empty timestamp.
        guard let renderTime = node.lastRenderTime,
              renderTime.isSampleTimeValid || renderTime.isHostTimeValid,
              let playerTime = node.playerTime(forNodeTime: renderTime),
              playerTime.isSampleTimeValid, playerTime.sampleRate > 0 else { return }

        let renderedPosition = playbackOrigin + Double(playerTime.sampleTime) / playerTime.sampleRate
        position = min(duration, max(position, renderedPosition))
        // Let the final samples reach the device before releasing the engine.
        if renderedPosition >= duration + node.outputPresentationLatency { suspendPlayback() }
    }

    private func suspendPlayback() {
        clearSchedule()
        engine.pause()
    }

    private func clearSchedule() {
        positionUpdates?.cancel()
        positionUpdates = nil
        for track in tracks { track.node.stop() }
        isPlaying = false
    }

    private static func wavFiles(in directory: URL) throws -> [URL] {
        guard directory.isFileURL, try directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw CocoaError(.fileReadInvalidFileName, userInfo: [NSURLErrorKey: directory])
        }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        var enumerationError: (any Error)?
        guard let contents = FileManager.default.enumerator(
            at: directory.standardizedFileURL, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles],
            errorHandler: { _, error in
                enumerationError = error
                return false
            }
        ) else {
            throw CocoaError(.fileReadUnknown, userInfo: [NSURLErrorKey: directory])
        }
        var files: [URL] = []
        for case let file as URL in contents where file.pathExtension.lowercased() == "wav" {
            let values = try file.resourceValues(forKeys: keys)
            if values.isRegularFile == true && values.isSymbolicLink != true { files.append(file) }
        }
        if let enumerationError { throw enumerationError }
        return files.sorted { $0.path(percentEncoded: false) < $1.path(percentEncoded: false) }
    }
}
