import Foundation

public struct PitchAnalysis: Sendable {
    public let duration: Double
    public let frames: [PitchFrame]
    public let notes: [VocalNoteBlock]
    let frameEnds: [Double]
    let noteFrameRanges: [Range<Int>]
}

public struct PitchContourAnalyzer: Sendable {
    public let pitchHoldMilliseconds: Double

    public init(pitchHoldMilliseconds: Double = 45) {
        self.pitchHoldMilliseconds = pitchHoldMilliseconds
    }

    public func analyze(_ audio: PitchAudio) throws -> PitchAnalysis {
        try segment(YINPitchDetector.frames(in: audio), duration: audio.duration)
    }

    /// JSON exported from SwiftF0's PitchResult arrays, or an array of PitchFrame objects.
    public static func loadSwiftF0(_ data: Data) throws -> [PitchFrame] {
        let result = try JSONDecoder().decode(SwiftF0Export.self, from: data)
        try validate(result.frames)
        return result.frames
    }

    public func segment(_ frames: [PitchFrame], duration: Double) throws -> PitchAnalysis {
        guard pitchHoldMilliseconds.isFinite, pitchHoldMilliseconds >= 0 else {
            throw PitchEditorError.invalidAnalysisConfiguration
        }
        guard duration.isFinite, duration > 0 else { throw PitchEditorError.invalidAudio }
        try Self.validate(frames, duration: duration)

        let ends = Self.supportEnds(for: frames, duration: duration)
        var ranges: [Range<Int>] = []
        var index = 0
        while index < frames.count {
            if index.isMultiple(of: 256) { try Task.checkCancellation() }
            guard frames[index].isVoiced, ends[index] > frames[index].time else {
                index += 1
                continue
            }
            let start = index
            index += 1
            while index < frames.count, frames[index].isVoiced,
                  ends[index - 1] == frames[index].time, ends[index] > frames[index].time {
                index += 1
            }
            split(frames, ends: ends, run: start..<index, into: &ranges)
        }
        let notes = ranges.map { Self.note(for: $0, frames: frames, end: ends[$0.upperBound - 1]) }
        return PitchAnalysis(
            duration: duration, frames: frames, notes: notes, frameEnds: ends, noteFrameRanges: ranges
        )
    }

    private static func validate(_ frames: [PitchFrame], duration: Double = .infinity) throws {
        var previous = -Double.infinity
        for frame in frames {
            guard frame.time.isFinite, frame.time >= 0, frame.time <= duration, frame.time > previous,
                  frame.f0Hz.isFinite, frame.f0Hz >= 0,
                  (0...1).contains(frame.confidence) else { throw PitchEditorError.invalidContour }
            previous = frame.time
        }
    }

    private static func supportEnds(for frames: [PitchFrame], duration: Double) -> [Double] {
        let intervals = zip(frames, frames.dropFirst()).map { $1.time - $0.time }.sorted()
        let hop = intervals.isEmpty ? 0.01 : intervals[(intervals.count - 1) / 2]
        return frames.indices.map { index in
            let time = frames[index].time
            let next = index + 1 < frames.count ? frames[index + 1].time : duration
            return next - time <= 1.6 * hop ? next : time + hop
        }
    }

    private func split(
        _ frames: [PitchFrame], ends: [Double], run: Range<Int>, into ranges: inout [Range<Int>]
    ) {
        let hold = pitchHoldMilliseconds / 1000
        var start = run.lowerBound
        var reference = frames[start].midiPitch
        var pending: (start: Int, pitch: Double)?
        for index in run.dropFirst() {
            let pitch = frames[index].midiPitch
            if abs(pitch - reference) < 0.75 {
                pending = nil
                reference += (pitch - reference) / Double(min(8, index - start + 1))
                continue
            }
            if let candidate = pending, abs(pitch - candidate.pitch) < 0.6 {
                pending = candidate
            } else {
                pending = (index, pitch)
            }
            if let candidate = pending, ends[index] - frames[candidate.start].time + 1e-12 >= hold {
                ranges.append(start..<candidate.start)
                start = candidate.start
                reference = candidate.pitch
                pending = nil
            }
        }
        ranges.append(start..<run.upperBound)
    }

    private static func note(for range: Range<Int>, frames: [PitchFrame], end: Double) -> VocalNoteBlock {
        let start = frames[range.lowerBound].time
        let duration = end - start
        let pitches = range.map { frames[$0].midiPitch }.sorted()
        let median = pitches[pitches.count / 2]
        var weight = 0.0
        var timeSum = 0.0
        var pitchSum = 0.0
        var timeSquared = 0.0
        var timePitch = 0.0
        // A brief excursion absorbed by pitch hold should not pull the fitted note center.
        for index in range where abs(frames[index].midiPitch - median) < 0.75 {
            let frame = frames[index]
            let x = (frame.time - start) / duration - 0.5
            let y = frame.midiPitch - median
            let w = frame.confidence
            weight += w
            timeSum += w * x
            pitchSum += w * y
            timeSquared += w * x * x
            timePitch += w * x * y
        }
        let variance = timeSquared - timeSum * timeSum / weight
        let drift = variance > 1e-12 ? (timePitch - timeSum * pitchSum / weight) / variance : 0
        let center = median + (pitchSum - drift * timeSum) / weight
        let midi = Int(min(127, max(0, center.rounded())))
        var residualEnergy = 0.0
        var totalConfidence = 0.0
        for index in range {
            let frame = frames[index]
            let x = (frame.time - start) / duration - 0.5
            let residual = frame.midiPitch - center - drift * x
            residualEnergy += frame.confidence * residual * residual
            totalConfidence += frame.confidence
        }
        return VocalNoteBlock(
            startTime: start, duration: duration, midiNote: midi, centsOffset: (center - Double(midi)) * 100,
            vibratoDepth: 100 * sqrt(residualEnergy / totalConfidence), pitchDrift: 100 * drift
        )
    }
}

private struct SwiftF0Export: Decodable {
    let frames: [PitchFrame]

    private enum CodingKeys: String, CodingKey { case timestamps, pitch_hz, confidence }

    init(from decoder: Decoder) throws {
        if var list = try? decoder.unkeyedContainer() {
            var frames: [PitchFrame] = []
            while !list.isAtEnd { frames.append(try list.decode(PitchFrame.self)) }
            self.frames = frames
            return
        }
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let times = try values.decode([Double].self, forKey: .timestamps)
        let frequencies = try values.decode([Double].self, forKey: .pitch_hz)
        let confidence = try values.decode([Double].self, forKey: .confidence)
        guard times.count == frequencies.count, times.count == confidence.count else {
            throw PitchEditorError.invalidContour
        }
        frames = times.indices.map { PitchFrame(time: times[$0], f0Hz: frequencies[$0], confidence: confidence[$0]) }
    }
}
