import Accelerate
import AVFAudio

/// V3 Mix Matcher publishes the processed excerpt and its reverb tail, without
/// the source start frame. Recover the exact input range using the worker's
/// 20-second sustained-energy selection (90th percentile cap, median tie).
public enum MatcherExcerpt {
    public static func frames(in url: URL) throws -> Range<AVAudioFramePosition> {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let rate = AVAudioFrameCount(format.sampleRate.rounded())
        let length = AVAudioFramePosition(rate) * 20
        guard file.length > length else { return 0..<file.length }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: rate),
              let samples = buffer.floatChannelData else { throw CocoaError(.fileReadCorruptFile) }

        var powers: [Double] = []
        var doubles = [Double](repeating: 0, count: Int(rate))
        while file.framePosition < file.length {
            try Task.checkCancellation()
            try file.read(into: buffer, frameCount: rate)
            let count = vDSP_Length(buffer.frameLength)
            guard count > 0 else { throw CocoaError(.fileReadCorruptFile) }
            var sum = 0.0
            for channel in 0..<Int(format.channelCount) {
                vDSP_vspdp(samples[channel], 1, &doubles, 1, count)
                var power = 0.0
                vDSP_svesqD(doubles, 1, &power, count)
                sum += power
            }
            powers.append(sum / Double(count) / Double(format.channelCount))
        }
        let positive = powers.filter { $0 > 1e-10 }.sorted()
        let maxStart = file.length - length
        guard !positive.isEmpty else {
            let start = maxStart / 2
            return start..<start + length
        }
        func percentile(_ fraction: Double) -> Double {
            let index = fraction * Double(positive.count - 1)
            let low = positive[Int(index)]
            return low + (positive[Int(index.rounded(.up))] - low) * (index - floor(index))
        }
        let median = percentile(0.5)
        let cap = percentile(0.9)
        let levels = powers.map { log1p(min($0, cap) / median) }
        let scores = (0...levels.count - 20).map { levels[$0..<$0 + 20].reduce(0, +) }
        let highest = scores.max() ?? 0
        let candidates = scores.indices.filter { scores[$0] >= highest - 1e-6 }
        guard !candidates.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        let start = min(AVAudioFramePosition(candidates[candidates.count / 2]) * AVAudioFramePosition(rate), maxStart)
        return start..<start + length
    }
}
