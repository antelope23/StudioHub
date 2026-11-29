import AVFoundation
import CStudioDSP

public struct AudioFileAnalysis: Sendable {
    public let key: LiveKey?
    public let bpm: Double?
    public let integratedLUFS: Double?

    /// Reads a mono or stereo bounce off the UI thread. Key and tempo use a
    /// central excerpt, while integrated loudness meters the full file.
    public static func read(_ url: URL, keyProfile: LiveKeyProfile = .bgate) throws -> Self {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: true)
        let format = file.processingFormat
        let channels = Int(format.channelCount)
        let frames = file.length
        guard (1...2).contains(channels), let rate = UInt32(exactly: format.sampleRate), rate >= 10,
              frames > 0, let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_192) else {
            throw CocoaError(.fileReadCorruptFile)
        }

        let layout = channels == 1 ? STUDIO_DSP_METER_MONO : STUDIO_DSP_METER_STEREO
        let blocks = min(8 * 60 * 60 * 10, Int(frames / Int64(rate / 10) + 1))
        let meter = studio_dsp_meter_create(rate, layout, blocks)
        defer { if let meter { studio_dsp_meter_destroy(meter) } }

        let analysis = LiveMusicAnalysis(sampleRate: Int(rate), profile: keyProfile)
        let excerptLength = min(frames, 30 * Int64(rate))
        let excerptStart = (frames - excerptLength) / 2
        let excerptEnd = excerptStart + excerptLength
        var stereo = channels == 1 ? [Float](repeating: 0, count: Int(pcm.frameCapacity) * 2) : []
        var position: Int64 = 0
        while position < frames {
            try Task.checkCancellation()
            try file.read(into: pcm)
            guard pcm.frameLength > 0, let samples = pcm.floatChannelData?.pointee else {
                throw CocoaError(.fileReadCorruptFile)
            }
            if let meter { studio_dsp_meter_process(meter, samples, Int(pcm.frameLength)) }
            let end = position + Int64(pcm.frameLength)
            let startFrame = max(position, excerptStart)
            let count = Int(min(end, excerptEnd) - startFrame)
            if count > 0, let analysis {
                let offset = Int(startFrame - position)
                if channels == 2 {
                    analysis.consume(UnsafeBufferPointer(start: samples + offset * 2, count: count * 2))
                } else {
                    for frame in 0..<count {
                        stereo[frame * 2] = samples[offset + frame]
                        stereo[frame * 2 + 1] = stereo[frame * 2]
                    }
                    stereo.withUnsafeBufferPointer {
                        analysis.consume(UnsafeBufferPointer(rebasing: $0.prefix(count * 2)))
                    }
                }
            }
            position = end
        }

        let loudness = meter.map { studio_dsp_meter_read_integrated_loudness($0) }
        let lufs = loudness.flatMap { $0.lufs.isFinite && !$0.history_truncated ? $0.lufs : nil }
        return Self(key: analysis?.snapshot.key, bpm: analysis?.snapshot.beatsPerMinute, integratedLUFS: lufs)
    }
}
