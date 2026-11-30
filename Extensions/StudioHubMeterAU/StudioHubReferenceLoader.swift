import AVFoundation
import Foundation
import StudioDSPCore

enum StudioHubReferenceLoader {
    enum LoadError: Error {
        case unsupportedAudio
        case tooLarge
        case allocationFailed
        case emptyAudio
        case conversionFailed
    }

    /// Decodes off the audio thread, writing directly into storage owned by CStudioDSP.
    /// The caller owns the result until a successful publication.
    static func load(_ reference: StudioHubSharedStore.Reference, from store: StudioHubSharedStore,
                     rate: UInt32, channels: UInt32, isCurrent: () -> Bool) throws -> (pcm: OpaquePointer, frames: Int) {
        let source = try AVAudioFile(forReading: store.audioURL(for: reference),
                                     commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = source.processingFormat
        let sourceFrames = source.length
        guard (1...2).contains(format.channelCount), format.sampleRate > 0, sourceFrames > 0,
              let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096),
              let outputFormat = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: format.channelCount)
        else { throw LoadError.unsupportedAudio }

        let downmix = channels == 1 && format.channelCount == 2
        let storedChannels = downmix ? 1 : Int(format.channelCount)
        let rateRatio = Double(rate) / format.sampleRate
        let estimated = (Double(sourceFrames) * rateRatio).rounded(.up)
        let maxFrames = 64 * 1024 * 1024 / storedChannels
        guard estimated.isFinite, estimated > 0, estimated <= Double(maxFrames) else { throw LoadError.tooLarge }
        // Allow for end-of-stream rounding and converter priming.
        let capacity = min(maxFrames, Int(estimated) + 4096)
        let points = reference.shortTermLUFS.map { $0.map(Float.init) ?? .nan }
        guard let result = studio_dsp_reference_create(capacity, storedChannels,
                                                       reference.shortTermHopSeconds * Double(rate), points, points.count),
              let samples = studio_dsp_reference_samples(result) else { throw LoadError.allocationFailed }

        var copied = 0
        var succeeded = false
        defer { if !succeeded { studio_dsp_reference_destroy(result) } }

        func append(_ buffer: AVAudioPCMBuffer) throws {
            let frames = Int(buffer.frameLength)
            guard frames > 0 else { return }
            guard frames <= capacity - copied, let planes = buffer.floatChannelData else { throw LoadError.tooLarge }
            let destination = samples + copied * storedChannels
            if format.channelCount == 1 {
                destination.update(from: planes[0], count: frames)
            } else if downmix {
                for frame in 0..<frames {
                    destination[frame] = 0.5 * planes[0][frame] + 0.5 * planes[1][frame]
                }
            } else {
                for frame in 0..<frames {
                    destination[2 * frame] = planes[0][frame]
                    destination[2 * frame + 1] = planes[1][frame]
                }
            }
            copied += frames
        }

        if format.sampleRate == Double(rate) {
            while source.framePosition < sourceFrames {
                guard isCurrent() else { throw CancellationError() }
                try source.read(into: input)
                guard input.frameLength != 0 else { break }
                try append(input)
            }
        } else {
            guard let converter = AVAudioConverter(from: format, to: outputFormat),
                  let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: 4096)
            else { throw LoadError.unsupportedAudio }
            converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
            while true {
                guard isCurrent() else { throw CancellationError() }
                output.frameLength = 0
                var conversionError: NSError?
                var readError: Error?
                let status = converter.convert(to: output, error: &conversionError) { requested, inputStatus in
                    let remaining = sourceFrames - source.framePosition
                    guard remaining > 0 else {
                        inputStatus.pointee = .endOfStream
                        return nil
                    }
                    let frames = min(requested, input.frameCapacity, AVAudioFrameCount(min(remaining, 4096)))
                    do {
                        try source.read(into: input, frameCount: frames)
                        guard input.frameLength > 0 else {
                            inputStatus.pointee = .endOfStream
                            return nil
                        }
                        inputStatus.pointee = .haveData
                        return input
                    } catch {
                        readError = error
                        inputStatus.pointee = .endOfStream
                        return nil
                    }
                }
                if let error = readError ?? conversionError { throw error }
                if status == .error { throw LoadError.conversionFailed }
                try append(output)
                if status == .endOfStream { break }
                guard output.frameLength != 0 else { throw LoadError.conversionFailed }
            }
        }
        guard copied > 0 else { throw LoadError.emptyAudio }
        if downmix && !studio_dsp_reference_analyze_mono(result, rate, copied) {
            throw LoadError.conversionFailed
        }
        succeeded = true
        return (result, copied)
    }
}
