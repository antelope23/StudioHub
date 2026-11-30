import AVFoundation
import Foundation
import Observation

@MainActor
@Observable
final class PitchAudition {
    private(set) var isPlayingTake = false
    private(set) var errorMessage: String?

    private struct Job: Sendable {
        let snapshot: PitchEditorSnapshot
        let engine: PitchRenderEngine
        let noteID: UUID?

        func render() throws -> Data {
            let audio = if let noteID {
                try engine.renderNoteAudition(snapshot, noteID: noteID)
            } else {
                try engine.renderPreview(snapshot)
            }
            return try auditionWAV(audio)
        }
    }

    @ObservationIgnored private var pending: Job?
    @ObservationIgnored private var drain: Task<Void, Never>?
    @ObservationIgnored private var endOfPlayback: Task<Void, Never>?
    @ObservationIgnored private var fadeOut: Task<Void, Never>?
    @ObservationIgnored private var player: AVAudioPlayer?

    func playTake(_ snapshot: PitchEditorSnapshot, engine: PitchRenderEngine) {
        stop()
        isPlayingTake = true
        enqueue(Job(snapshot: snapshot, engine: engine, noteID: nil))
    }

    func audition(_ noteID: UUID, in snapshot: PitchEditorSnapshot, engine: PitchRenderEngine) {
        if isPlayingTake { stop() }
        enqueue(Job(snapshot: snapshot, engine: engine, noteID: noteID))
    }

    func stop() {
        pending = nil
        drain?.cancel()
        drain = nil
        isPlayingTake = false
        retirePlayer()
    }

    private func enqueue(_ job: Job) {
        pending = job
        errorMessage = nil
        guard drain == nil else { return }
        drain = Task { [weak self] in
            while !Task.isCancelled, let job = self?.pending {
                self?.pending = nil
                let worker = Task.detached(priority: .userInitiated) { try job.render() }
                do {
                    let wav = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                    try Task.checkCancellation()
                    try self?.play(wav)
                } catch {
                    if Task.isCancelled { return }
                    self?.errorMessage = error.localizedDescription
                    self?.isPlayingTake = false
                }
                // The next audition uses the latest drag position and replaces the current fragment.
                if job.noteID != nil { try? await Task.sleep(for: .milliseconds(70)) }
            }
            if !Task.isCancelled { self?.drain = nil }
        }
    }

    private func play(_ wav: Data) throws {
        let next = try AVAudioPlayer(data: wav, fileTypeHint: AVFileType.wav.rawValue)
        next.volume = 0
        guard next.prepareToPlay(), next.play() else { throw PitchEditorError.previewPlaybackFailed }
        retirePlayer()
        player = next
        next.setVolume(1, fadeDuration: 0.014)
        endOfPlayback = Task { [weak self, weak next] in
            do {
                try await Task.sleep(for: .seconds((next?.duration ?? 0) + 0.03))
                while next?.isPlaying == true { try await Task.sleep(for: .milliseconds(50)) }
            } catch { return }
            guard self?.player === next else { return }
            self?.player = nil
            self?.isPlayingTake = false
        }
    }

    private func retirePlayer() {
        endOfPlayback?.cancel()
        guard let previous = player else { return }
        player = nil
        previous.setVolume(0, fadeDuration: 0.014)
        fadeOut?.cancel()
        fadeOut = Task {
            try? await Task.sleep(for: .milliseconds(18))
            previous.stop()
        }
    }
}

// AVAudioPlayer handles the audio device and volume ramps. Build its in-memory PCM WAV off-thread.
private func auditionWAV(_ audio: PitchAudio) throws -> Data {
    guard let rate = UInt32(exactly: audio.sampleRate.rounded()), rate > 0, rate <= UInt32.max / 2,
          audio.samples.count <= (Int(UInt32.max) - 36) / 2 else {
        throw PitchEditorError.invalidRenderRange
    }
    let bytes = UInt32(audio.samples.count * 2)
    var data = Data()
    data.reserveCapacity(Int(bytes) + 44)
    func integer<T: FixedWidthInteger>(_ number: T) {
        withUnsafeBytes(of: number.littleEndian) { data.append(contentsOf: $0) }
    }
    data.append(contentsOf: "RIFF".utf8)
    integer(bytes + 36)
    data.append(contentsOf: "WAVEfmt ".utf8)
    integer(UInt32(16))
    integer(UInt16(1))
    integer(UInt16(1))
    integer(rate)
    integer(rate * 2)
    integer(UInt16(2))
    integer(UInt16(16))
    data.append(contentsOf: "data".utf8)
    integer(bytes)
    let fadeFrames = max(1, min(audio.samples.count / 2, Int(Double(rate) * 0.006)))
    var pcm = [Int16](repeating: 0, count: audio.samples.count)
    for index in audio.samples.indices {
        if index.isMultiple(of: 8192) { try Task.checkCancellation() }
        let edge = min(index, audio.samples.count - 1 - index)
        let gain = edge < fadeFrames ? sin(.pi / 2 * Float(edge) / Float(fadeFrames)) : 1
        let value = min(1, max(-1, audio.samples[index] * gain))
        pcm[index] = Int16((Float(Int16.max) * value).rounded()).littleEndian
    }
    pcm.withUnsafeBytes { data.append(contentsOf: $0) }
    return data
}
