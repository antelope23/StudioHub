import Foundation

public struct BeatTempo: Equatable, Sendable {
    public let detectedBPM: Double
    public let isHalfTimeCandidate: Bool

    private var detectedInHalfTime: Bool { isHalfTimeCandidate || detectedBPM < 100 }

    var defaultsToHalfSpeed: Bool { detectedInHalfTime && !isHalfTimeCandidate }

    public func bpm(useHalfSpeed: Bool? = nil) -> Double {
        guard let useHalfSpeed else { return isHalfTimeCandidate ? detectedBPM * 2 : detectedBPM }
        if useHalfSpeed == detectedInHalfTime { return detectedBPM }
        return useHalfSpeed ? detectedBPM / 2 : detectedBPM * 2
    }

    public static func detect(
        bpm: Double?, onsetDensity: Double?, rms: Double?, danceability: Double?
    ) -> BeatTempo? {
        guard let bpm, bpm.isFinite, bpm > 0 else { return nil }
        let isHalfTime = (65...88).contains(bpm)
            && exceeds(onsetDensity, threshold: 3)
            && exceeds(rms, threshold: 0.4)
            && exceeds(danceability, threshold: 0.55)
        return BeatTempo(detectedBPM: bpm, isHalfTimeCandidate: isHalfTime)
    }

    private static func exceeds(_ value: Double?, threshold: Double) -> Bool {
        guard let value else { return false }
        return value.isFinite && value > threshold
    }
}

/// A normalized RMS measurement from the 20–120 Hz band, timed at the frame center.
public struct SubBassFrame: Decodable, Equatable, Sendable {
    public let timeSeconds: Double
    public let rms: Double

    public init(timeSeconds: Double, rms: Double) {
        self.timeSeconds = timeSeconds
        self.rms = rms
    }
}

public enum BeatDropDetector {
    /// Returns the downbeat at the strongest sub-bass entrance near a chorus or verse boundary.
    public static func detect(structure: BeatStructure, subBass: [SubBassFrame]) -> Double? {
        let frames = subBass.filter {
            $0.timeSeconds.isFinite && $0.timeSeconds >= 0 && $0.rms.isFinite && $0.rms >= 0
        }
        let downbeats = structure.downbeats.filter { $0.isFinite && $0 >= 0 }.sorted()
        var best: (time: Double, rise: Double)?

        for segment in structure.segments {
            let label = segment.label.lowercased()
            guard label == "verse" || label == "chorus",
                  let time = downbeats.min(by: {
                      abs($0 - segment.startSeconds) < abs($1 - segment.startSeconds)
                  }),
                  abs(time - segment.startSeconds) <= 0.75, time < segment.endSeconds,
                  let before = level(frames, from: time - 1, until: time),
                  let attack = level(frames, from: time, until: time + 0.35),
                  let after = level(frames, from: time, until: time + 1)
            else { continue }

            // Compare the entrance and the following second against the previous second.
            let threshold = max(0.02, before * 2, before + 0.015)
            guard attack >= threshold, after >= threshold else { continue }
            let rise = after - before
            if let best, best.rise > rise || (best.rise == rise && best.time <= time) { continue }
            best = (time, rise)
        }
        return best?.time
    }

    private static func level(_ frames: [SubBassFrame], from start: Double, until end: Double) -> Double? {
        var sum = 0.0
        var count = 0
        for frame in frames where frame.timeSeconds >= start && frame.timeSeconds < end {
            sum += frame.rms * frame.rms
            count += 1
        }
        return count >= 3 && sum.isFinite ? sqrt(sum / Double(count)) : nil
    }
}
