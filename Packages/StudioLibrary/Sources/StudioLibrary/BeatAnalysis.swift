import Foundation

public enum BeatAnalysisMode: String, Codable, Sendable {
    case balanced
    case ultra

    var harmonixModel: String {
        switch self {
        case .balanced: "harmonix-fold0"
        case .ultra: "harmonix-all"
        }
    }
}

public struct BeatStructure: Decodable, Equatable, Sendable {
    public let bpm: Double?
    public let beats: [Double]
    public let downbeats: [Double]
    public let segments: [BeatSegment]

    public init(bpm: Double?, beats: [Double], downbeats: [Double], segments: [BeatSegment]) {
        self.bpm = bpm
        self.beats = beats
        self.downbeats = downbeats
        self.segments = segments
    }

    public init(from decoder: any Decoder) throws {
        let payload = try HarmonixOutput(from: decoder)
        self.init(
            bpm: payload.bpm.flatMap { $0 > 0 ? $0 : nil },
            beats: payload.beats,
            downbeats: payload.downbeats,
            segments: payload.segments.compactMap { segment in
                guard segment.start >= 0, segment.end > segment.start else { return nil }
                return BeatSegment(
                    startSeconds: segment.start, endSeconds: segment.end, label: segment.label)
            })
    }

    private struct HarmonixOutput: Decodable {
        struct Segment: Decodable {
            let start: Double
            let end: Double
            let label: String
        }

        let bpm: Double?
        let beats: [Double]
        let downbeats: [Double]
        let segments: [Segment]
    }
}

public struct BeatAudioAnalysis: Decodable, Equatable, Sendable {
    public let durationSeconds: Double
    public let musicalKey: String?
    public let keyStrength: Double?
    public let bitrateKbps: Int?
    public let isClipped: Bool
    public let onsetDensity: Double?
    public let rms: Double?
    public let danceability: Double?
    public let subBass: [SubBassFrame]?

    public init(
        durationSeconds: Double, musicalKey: String?, keyStrength: Double?, bitrateKbps: Int?, isClipped: Bool,
        onsetDensity: Double? = nil, rms: Double? = nil, danceability: Double? = nil, subBass: [SubBassFrame]? = nil
    ) {
        self.durationSeconds = durationSeconds
        self.musicalKey = musicalKey
        self.keyStrength = keyStrength
        self.bitrateKbps = bitrateKbps
        self.isClipped = isClipped
        self.onsetDensity = onsetDensity
        self.rms = rms
        self.danceability = danceability
        self.subBass = subBass
    }
}

public struct BeatAnalysis: Sendable {
    public let structure: BeatStructure
    public let audio: BeatAudioAnalysis

    public init(structure: BeatStructure, audio: BeatAudioAnalysis) {
        self.structure = structure
        self.audio = audio
    }
}

public protocol BeatAnalyzing: Sendable {
    func analyze(_ url: URL, mode: BeatAnalysisMode) async throws -> BeatAnalysis
}
