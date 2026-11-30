import Accelerate
import Foundation

enum YINPitchDetector {
    static func frames(in audio: PitchAudio) throws -> [PitchFrame] {
        // Bring the working rate near 12 kHz. The vocal search band ends at 1.2 kHz.
        guard (4_000...768_000).contains(audio.sampleRate) else { throw PitchEditorError.invalidAudio }
        let factor = max(1, Int(audio.sampleRate / 12_000))
        let rate = audio.sampleRate / Double(factor)
        let count = (audio.samples.count - 1) / factor + 1
        let maxLag = Int((rate / 55).rounded(.up))
        let minLag = Int((rate / 1_200).rounded(.down))
        let comparison = maxLag * 2
        let window = comparison + maxLag
        let hop = max(1, Int((rate * 0.01).rounded()))
        // Center the search window at the timestamp, with zeros outside the original clip.
        let pad = window / 2
        var decimated = [Float](repeating: 0, count: count + window)
        for index in 0..<count {
            if index.isMultiple(of: 16_384) { try Task.checkCancellation() }
            let start = index * factor
            let end = min(start + factor, audio.samples.count)
            var sum: Float = 0
            for sample in audio.samples[start..<end] { sum += sample }
            decimated[index + pad] = sum / Float(end - start)
        }

        return try decimated.withUnsafeBufferPointer { data in
            var result: [PitchFrame] = []
            result.reserveCapacity(count / hop + 1)
            var differences = [Double](repeating: 1, count: maxLag + 1)
            for index in stride(from: 0, to: count, by: hop) {
                try Task.checkCancellation()
                let time = Double(index) / rate
                let start = data.baseAddress! + index
                let estimate = estimatePitch(
                    start, lagRange: minLag...maxLag, comparison: comparison, rate: rate, work: &differences
                )
                result.append(PitchFrame(time: time, f0Hz: estimate.hz, confidence: estimate.confidence))
            }
            return result
        }
    }

    private static func estimatePitch(
        _ start: UnsafePointer<Float>, lagRange: ClosedRange<Int>, comparison: Int, rate: Double,
        work: inout [Double]
    ) -> (hz: Double, confidence: Double) {
        var meanSquare: Float = 0
        vDSP_measqv(start, 1, &meanSquare, vDSP_Length(comparison + lagRange.upperBound))
        guard meanSquare > 1e-8 else { return (0, 0) }
        var total = 0.0
        for lag in 1...lagRange.upperBound {
            var distance: Float = 0
            vDSP_distancesq(start, 1, start + lag, 1, &distance, vDSP_Length(comparison))
            total += Double(distance)
            work[lag] = total > 0 ? Double(distance) * Double(lag) / total : 1
        }

        var lag = lagRange.lowerBound
        while lag < lagRange.upperBound, work[lag] >= 0.15 { lag += 1 }
        if work[lag] < 0.15 {
            while lag < lagRange.upperBound, work[lag + 1] < work[lag] { lag += 1 }
        } else {
            for candidate in lagRange where work[candidate] < work[lag] { lag = candidate }
        }
        let confidence = min(1, max(0, 1 - work[lag]))
        guard confidence >= 0.5 else { return (0, confidence) }

        var period = Double(lag)
        if lag > lagRange.lowerBound, lag < lagRange.upperBound {
            let curvature = work[lag - 1] - 2 * work[lag] + work[lag + 1]
            if curvature > 0 {
                period += 0.5 * (work[lag - 1] - work[lag + 1]) / curvature
            }
        }
        return (rate / period, confidence)
    }
}
