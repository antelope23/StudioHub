import AVFoundation
import Observation

@MainActor @Observable
public final class BeatAudition {
    public var volume: Double = 1 { didSet { applyGain() } }
    public var isMuted = false { didSet { applyGain() } }
    public var autoGain = false {
        didSet {
            applyGain()
            if !autoGain && isWaitingForLoudness { play() }
        }
    }

    public private(set) var fileURL: URL?
    public private(set) var duration = 0.0
    public private(set) var currentTime = 0.0
    public private(set) var isPlaying = false
    public private(set) var isWaitingForLoudness = false
    public private(set) var error: String?
    public var isReady: Bool { fileURL != nil }

    private struct Source {
        let file: AVAudioFile
        let engine: AVAudioEngine
        let player: AVAudioPlayerNode
        let gain: AVAudioUnitEQ
        let frames: AVAudioFramePosition
        let sampleRate: Double
    }

    @ObservationIgnored private var source: Source?
    @ObservationIgnored private var tracking: Task<Void, Never>?
    @ObservationIgnored private var scheduleID: UInt64 = 0
    @ObservationIgnored private var scheduleStart = 0.0
    @ObservationIgnored private var loudnessReady = false
    @ObservationIgnored private var normalizationGain: Float = 0

    public init() {}

    public func prepare(_ url: URL) {
        close()
        do {
            let file = try AVAudioFile(forReading: url)
            let format = file.processingFormat
            let frames = file.length
            guard frames > 0, format.sampleRate > 0, format.channelCount > 0 else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let engine = AVAudioEngine()
            let player = AVAudioPlayerNode()
            let gain = AVAudioUnitEQ(numberOfBands: 1)
            gain.bands.first?.bypass = true
            engine.attach(player)
            engine.attach(gain)
            engine.connect(player, to: gain, format: format)
            engine.connect(gain, to: engine.mainMixerNode, format: format)
            source = Source(file: file, engine: engine, player: player, gain: gain,
                            frames: frames, sampleRate: format.sampleRate)
            duration = Double(frames) / format.sampleRate
            fileURL = url
            applyGain()
        } catch {
            self.error = "Could not open this beat for playback. \(error.localizedDescription)"
        }
    }

    public func finishLoudness(gainDB: Float?) {
        normalizationGain = gainDB ?? 0
        loudnessReady = true
        applyGain()
        if isWaitingForLoudness { play() }
    }

    public func togglePlayback() {
        if isPlaying || isWaitingForLoudness {
            if let source, isPlaying { updateTime(from: source) }
            pause()
        } else {
            play()
        }
    }

    public func seek(to seconds: Double) {
        guard let source, seconds.isFinite else { return }
        currentTime = min(duration, max(0, seconds))
        if currentTime >= duration {
            pause()
        } else if isPlaying {
            schedule(source, at: currentTime)
        }
    }

    public func play(from seconds: Double? = nil) {
        guard let source else { return }
        if let seconds, seconds.isFinite {
            currentTime = min(duration, max(0, seconds))
        } else if currentTime >= duration {
            currentTime = 0
        }
        guard currentTime < duration else { pause(); return }
        if autoGain && !loudnessReady {
            pause()
            isWaitingForLoudness = true
        } else {
            isWaitingForLoudness = false
            schedule(source, at: currentTime)
        }
    }

    public func close() {
        pause()
        source = nil
        fileURL = nil
        currentTime = 0
        duration = 0
        error = nil
        loudnessReady = false
        normalizationGain = 0
    }

    private func applyGain() {
        guard let source else { return }
        source.player.volume = isMuted ? 0 : Float(min(1, max(0, volume)))
        source.gain.globalGain = autoGain ? normalizationGain : 0
    }

    private func schedule(_ source: Source, at time: Double) {
        scheduleID &+= 1
        let id = scheduleID
        let frame = min(source.frames - 1, AVAudioFramePosition(time * source.sampleRate))
        let count = AVAudioFrameCount(clamping: source.frames - frame)
        let end = Double(frame + AVAudioFramePosition(count)) / source.sampleRate
        scheduleStart = Double(frame) / source.sampleRate
        do {
            source.player.stop()
            if !source.engine.isRunning { try source.engine.start() }
            source.player.scheduleSegment(source.file, startingFrame: frame, frameCount: count, at: nil,
                                          completionCallbackType: .dataPlayedBack) { @Sendable [weak self] _ in
                // The node is stopped or rescheduled only after leaving the AVAudio callback.
                Task { @MainActor in self?.didFinish(id, at: end) }
            }
            if #available(macOS 27.0, *) {
                try source.player.playAudio()
            } else {
                source.player.play()
            }
            isPlaying = true
            error = nil
            startTracking()
        } catch {
            pause()
            self.error = "Could not start beat playback. \(error.localizedDescription)"
        }
    }

    private func startTracking() {
        guard tracking == nil else { return }
        tracking = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(33))
                guard !Task.isCancelled, let self, let source else { return }
                guard source.engine.isRunning else {
                    pause()
                    error = "Audio output changed. Press Play to resume."
                    return
                }
                updateTime(from: source)
            }
        }
    }

    private func updateTime(from source: Source) {
        guard let renderTime = source.player.lastRenderTime, renderTime.isSampleTimeValid,
              let time = source.player.playerTime(forNodeTime: renderTime),
              time.isSampleTimeValid, time.sampleRate > 0 else { return }
        currentTime = min(duration, max(currentTime, scheduleStart + Double(time.sampleTime) / time.sampleRate))
    }

    private func didFinish(_ id: UInt64, at time: Double) {
        guard scheduleID == id, isPlaying, let source else { return }
        currentTime = time
        if time < duration {
            schedule(source, at: time)
        } else {
            pause()
        }
    }

    private func pause() {
        scheduleID &+= 1
        tracking?.cancel()
        tracking = nil
        source?.player.stop()
        source?.engine.pause()
        isPlaying = false
        isWaitingForLoudness = false
    }
}
