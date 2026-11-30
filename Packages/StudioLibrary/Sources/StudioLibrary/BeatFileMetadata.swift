import AudioToolbox
import AVFoundation
import Foundation

public enum BeatFileFormat: String, Codable, Sendable {
    case wav = "WAV"
    case flac = "FLAC"
    case aiff = "AIFF"
    case mp3 = "MP3"
    case m4a = "M4A"
    case aac = "AAC"
    case alac = "ALAC"

    public init?(path: String) {
        switch URL(fileURLWithPath: path).pathExtension.lowercased() {
        case "wav", "wave": self = .wav
        case "aiff", "aif", "aifc": self = .aiff
        case let ext:
            guard let format = Self(rawValue: ext.uppercased()) else { return nil }
            self = format
        }
    }
}

extension BeatTrack {
    public var audioFormat: BeatFileFormat? { fileFormat ?? BeatFileFormat(path: path) }

    public var losslessFormatBadge: String? {
        guard let format = audioFormat, fileIsLossless != false else { return nil }
        switch format {
        case .wav, .flac, .aiff, .alac: return format.rawValue
        default: return nil
        }
    }

    public var lowMP3Bitrate: Int? {
        guard audioFormat == .mp3, let bitrateKbps, (1...192).contains(bitrateKbps) else { return nil }
        return bitrateKbps
    }
}

public struct BeatFileMetadata: Sendable {
    public let format: BeatFileFormat?
    public let bitrateKbps: Int?
    public let bitDepth: Int?
    public let sampleRate: Double
    let isLossless: Bool

    init(file: AVAudioFile) {
        self = Self.read(file.url) ?? Self(url: file.url, stream: file.fileFormat.streamDescription.pointee, audioFile: nil)
    }

    static func read(_ url: URL) -> Self? {
        var audioFile: AudioFileID?
        guard AudioFileOpenURL(url as CFURL, .readPermission, 0, &audioFile) == noErr, let audioFile else { return nil }
        defer { AudioFileClose(audioFile) }
        var stream = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioFileGetProperty(audioFile, kAudioFilePropertyDataFormat, &size, &stream) == noErr else { return nil }
        return Self(url: url, stream: stream, audioFile: audioFile)
    }

    private init(url: URL, stream: AudioStreamBasicDescription, audioFile: AudioFileID?) {
        sampleRate = stream.mSampleRate
        let container = Self.property(kAudioFilePropertyFileFormat, in: audioFile)
        switch (stream.mFormatID, container) {
        case (kAudioFormatMPEGLayer3, _): format = .mp3
        case (kAudioFormatFLAC, _): format = .flac
        case (kAudioFormatAppleLossless, _): format = .alac
        case (kAudioFormatMPEG4AAC, _), (kAudioFormatMPEG4AAC_HE, _), (kAudioFormatMPEG4AAC_HE_V2, _),
             (kAudioFormatMPEG4AAC_LD, _), (kAudioFormatMPEG4AAC_ELD, _): format = .aac
        case (_, kAudioFileWAVEType): format = .wav
        case (_, kAudioFileAIFFType), (_, kAudioFileAIFCType): format = .aiff
        case (_, kAudioFileM4AType), (_, kAudioFileMPEG4Type): format = .m4a
        case (_, kAudioFileAAC_ADTSType): format = .aac
        default: format = BeatFileFormat(path: url.path)
        }

        switch stream.mFormatID {
        case kAudioFormatLinearPCM:
            isLossless = true
            bitrateKbps = nil
            bitDepth = stream.mBitsPerChannel > 0 ? Int(stream.mBitsPerChannel) : nil
        case kAudioFormatFLAC, kAudioFormatAppleLossless:
            isLossless = true
            bitrateKbps = nil
            switch stream.mFormatFlags {
            case kAppleLosslessFormatFlag_16BitSourceData: bitDepth = 16
            case kAppleLosslessFormatFlag_20BitSourceData: bitDepth = 20
            case kAppleLosslessFormatFlag_24BitSourceData: bitDepth = 24
            case kAppleLosslessFormatFlag_32BitSourceData: bitDepth = 32
            default: bitDepth = nil
            }
        default:
            isLossless = false
            bitDepth = nil
            bitrateKbps = Self.property(kAudioFilePropertyBitRate, in: audioFile)
                .flatMap { $0 > 0 ? Int((Double($0) / 1000).rounded()) : nil }
        }
    }

    private static func property(_ property: AudioFilePropertyID, in file: AudioFileID?) -> UInt32? {
        guard let file else { return nil }
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioFileGetProperty(file, property, &size, &value) == noErr ? value : nil
    }
}
