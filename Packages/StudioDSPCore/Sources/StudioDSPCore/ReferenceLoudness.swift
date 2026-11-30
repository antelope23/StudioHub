import AVFAudio
import CStudioDSP

struct ReferenceLoudness {
    let hopSeconds: Double
    let shortTerm: [Double?]
    let integrated: Double?

    var isValid: Bool {
        hopSeconds.isFinite && hopSeconds > 0 && !shortTerm.isEmpty
            && shortTerm.allSatisfy { $0?.isFinite ?? true }
            && (integrated?.isFinite ?? true)
    }

    static func measure(_ url: URL) throws -> Self {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: true)
        let format = file.processingFormat
        let length = file.length
        guard (1...2).contains(format.channelCount), let rate = UInt32(exactly: format.sampleRate),
              (8_000...384_000).contains(rate), length > 0 else {
            throw StudioHubSharedStore.StoreError.unsupportedReferenceFormat
        }

        let hop = rate / 10
        let layout = format.channelCount == 1 ? STUDIO_DSP_METER_MONO : STUDIO_DSP_METER_STEREO
        let blocks = min(8 * 60 * 60 * 10, Int(length / Int64(hop)) + 1)
        guard let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: hop),
              let meter = studio_dsp_meter_create(rate, layout, blocks) else {
            throw CocoaError(.fileReadUnknown)
        }
        defer { studio_dsp_meter_destroy(meter) }

        // The first point is at frame zero. Each subsequent point describes the
        // previous three seconds, aligned with the AU's reference playhead.
        var shortTerm: [Double?] = [nil]
        while file.framePosition < length {
            try Task.checkCancellation()
            let frames = AVAudioFrameCount(min(Int64(hop), length - file.framePosition))
            try file.read(into: pcm, frameCount: frames)
            guard pcm.frameLength > 0, let samples = pcm.floatChannelData?.pointee else { break }
            studio_dsp_meter_process_loudness(meter, samples, Int(pcm.frameLength))
            if pcm.frameLength < frames { break }
            if file.framePosition < length {
                let level = studio_dsp_meter_read_short_term_loudness(meter)
                shortTerm.append(level.isFinite ? level : nil)
            }
        }
        guard file.framePosition > 0 else { throw CocoaError(.fileReadCorruptFile) }
        let integrated = studio_dsp_meter_read_integrated_loudness(meter)
        return Self(hopSeconds: Double(hop) / Double(rate), shortTerm: shortTerm,
                    integrated: integrated.lufs.isFinite && !integrated.history_truncated ? integrated.lufs : nil)
    }
}
