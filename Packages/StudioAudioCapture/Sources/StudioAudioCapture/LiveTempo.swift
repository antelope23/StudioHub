import Accelerate
import Foundation

struct LiveTempo {
    private let hopsPerSecond: Double
    private var onsets: [Float]
    private var head = 0
    private var count = 0

    init(hopsPerSecond: Double) {
        self.hopsPerSecond = hopsPerSecond
        onsets = [Float](repeating: 0, count: max(2, Int(hopsPerSecond * 8)))
    }

    mutating func append(_ onset: Float) {
        onsets[head] = onset
        head = (head + 1) % onsets.count
        count = min(count + 1, onsets.count)
    }

    mutating func reset() {
        head = 0
        count = 0
    }

    func estimate() -> Double? {
        guard count >= Int(hopsPerSecond * 3) else { return nil }
        let start = (head + onsets.count - count) % onsets.count
        let values = (0..<count).map { onsets[(start + $0) % onsets.count] }
        var energy: [Double] = [0]
        energy.reserveCapacity(count + 1)
        for value in values {
            energy.append((energy.last ?? 0) + Double(value) * Double(value))
        }
        guard let totalEnergy = energy.last, totalEnergy > 1e-5 else { return nil }
        let lower = max(2, Int(hopsPerSecond * 60 / 200))
        let upper = min(count - 2, Int(ceil(hopsPerSecond * 60 / 55)))
        guard lower <= upper else { return nil }
        let scores = values.withUnsafeBufferPointer { samples in
            ((lower - 1)...(upper + 1)).map { lag -> Double in
                let length = count - lag
                let norm = sqrt(energy[length] * (totalEnergy - energy[lag]))
                guard norm > 1e-5 else { return 0 }
                var dot: Float = 0
                vDSP_dotpr(samples.baseAddress!, 1, samples.baseAddress! + lag, 1, &dot, vDSP_Length(length))
                return Double(dot) / norm
            }
        }
        let peaks = (1..<(scores.count - 1)).compactMap { index -> (lag: Double, score: Double)? in
            let (left, center, right) = (scores[index - 1], scores[index], scores[index + 1])
            guard center >= 0.25, center >= left, center >= right else { return nil }
            let curvature = left - 2 * center + right
            let offset = curvature < 0 ? max(-0.5, min(0.5, 0.5 * (left - right) / curvature)) : 0
            return (Double(lower + index - 1) + offset, center + 0.25 * (right - left) * offset)
        }
        guard let strongest = peaks.max(by: { $0.score < $1.score }) else { return nil }
        // A multiple of a fractional hop can correlate better than the beat
        // itself. Prefer a strong earlier peak at an integer divisor.
        let beat = peaks.first { peak in
            let multiple = (strongest.lag / peak.lag).rounded()
            return multiple >= 1 && peak.score >= strongest.score * 0.8 &&
                abs(strongest.lag - multiple * peak.lag) < 1
        } ?? strongest
        return 60 * hopsPerSecond / beat.lag
    }
}
