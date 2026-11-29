import GRDB

public struct BeatTrack: Codable, Equatable, Identifiable, Sendable {
    public internal(set) var id: Int64?
    public let path: String
    public var title: String
    public var artist: String?
    public var durationSeconds: Double?
    public var bpm: Double?
    public var musicalKey: String?
    public var bitrateKbps: Int?
    public var isClipped: Bool?
    public internal(set) var keyStrength: Double?
    public internal(set) var analysisMode: BeatAnalysisMode?
    var indexedFileSize: Int64?
    var indexedModificationTime: Double?
    var detectedBPM: Double?
    var halfTimeCandidate: Bool?
    var halfSpeedOverride: Bool?
    var fileMissing: Bool?
    public internal(set) var dropSeconds: Double?

    public var tempo: BeatTempo? {
        guard let bpm = detectedBPM ?? self.bpm, bpm.isFinite, bpm > 0 else { return nil }
        return BeatTempo(detectedBPM: bpm, isHalfTimeCandidate: halfTimeCandidate == true)
    }

    public var usesHalfSpeed: Bool {
        halfTimeCandidate == true && halfSpeedOverride == true
    }

    public var isMissing: Bool { fileMissing == true }

    public init(
        path: String,
        title: String,
        artist: String? = nil,
        durationSeconds: Double? = nil,
        bpm: Double? = nil,
        musicalKey: String? = nil,
        bitrateKbps: Int? = nil,
        isClipped: Bool? = nil
    ) {
        self.path = path
        self.title = title
        self.artist = artist
        self.durationSeconds = durationSeconds
        self.bpm = bpm
        self.musicalKey = musicalKey
        self.bitrateKbps = bitrateKbps
        self.isClipped = isClipped
    }
}

extension BeatTrack: FetchableRecord, MutablePersistableRecord {
    public static let databaseTableName = "tracks"

    public mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }
}

public struct BeatSegment: Codable, Equatable, Sendable {
    public let startSeconds: Double
    public let endSeconds: Double
    public let label: String

    public init(startSeconds: Double, endSeconds: Double, label: String) {
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
        self.label = label
    }
}

extension BeatSegment: FetchableRecord {}
