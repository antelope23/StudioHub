import AudioToolbox
import AVFoundation
import Foundation

public struct PitchAudio: Sendable {
    public let samples: [Float]
    public let sampleRate: Double
    public var duration: Double { Double(samples.count) / sampleRate }

    public init(samples: [Float], sampleRate: Double) throws {
        guard !samples.isEmpty, samples.allSatisfy(\.isFinite),
              sampleRate.isFinite, sampleRate > 0,
              (Double(samples.count) / sampleRate).isFinite else {
            throw PitchEditorError.invalidAudio
        }
        self.samples = samples
        self.sampleRate = sampleRate
    }

    /// Reads mono integer PCM or IEEE float32 WAV as noninterleaved float32 PCM.
    public static func readWAV(at url: URL) throws -> PitchAudio {
        let file = try openWAV(at: url)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 65_536),
              let channel = buffer.floatChannelData?.pointee,
              let frameCount = Int(exactly: file.length) else { throw PitchEditorError.invalidAudio }
        var samples: [Float] = []
        samples.reserveCapacity(frameCount)
        while samples.count < frameCount {
            try Task.checkCancellation()
            let requested = UInt32(min(frameCount - samples.count, Int(buffer.frameCapacity)))
            try file.read(into: buffer, frameCount: requested)
            guard buffer.frameLength > 0 else { throw PitchEditorError.invalidAudio }
            samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        }
        return try PitchAudio(samples: samples, sampleRate: file.processingFormat.sampleRate)
    }

    static func openWAV(at url: URL) throws -> AVAudioFile {
        guard url.isFileURL else { throw PitchEditorError.invalidAudio }
        var handle: AudioFileID?
        guard AudioFileOpenURL(url as CFURL, .readPermission, 0, &handle) == noErr,
              let handle else { throw PitchEditorError.invalidAudio }
        defer { AudioFileClose(handle) }
        var type: AudioFileTypeID = 0
        var size = UInt32(MemoryLayout<AudioFileTypeID>.size)
        guard AudioFileGetProperty(handle, kAudioFilePropertyFileFormat, &size, &type) == noErr,
              type == kAudioFileWAVEType || type == kAudioFileRF64Type else {
            throw PitchEditorError.invalidAudio
        }

        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = file.fileFormat.streamDescription.pointee
        guard file.length > 0, format.mChannelsPerFrame == 1, format.mFormatID == kAudioFormatLinearPCM,
              (format.mFormatFlags & kAudioFormatFlagIsFloat == 0 || format.mBitsPerChannel == 32),
              format.mSampleRate.isFinite, format.mSampleRate > 0 else {
            throw PitchEditorError.invalidAudio
        }
        return file
    }
}
