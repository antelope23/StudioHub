import Foundation

public struct SessionPassport: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let trackTitle: String
    public let createdAt: Date
    public let key: String?
    public let bpm: Double?
    public let sampleRate: Double?
    public let micModel: String
    public let preampGain: String
    public let uadChainNotes: String
    public let dawChainNotes: String
    public let deliveryNotes: String
    /// An exported lyrics snapshot, relative to passport.json.
    public internal(set) var linkedLyricsFilename: String?
    /// An exported window screenshot, relative to passport.json.
    public internal(set) var screenshotFilename: String?
    public let projectFolderPath: String

    public init(
        id: UUID = UUID(),
        trackTitle: String,
        createdAt: Date = .now,
        key: String? = nil,
        bpm: Double? = nil,
        sampleRate: Double? = nil,
        micModel: String = "",
        preampGain: String = "",
        uadChainNotes: String = "",
        dawChainNotes: String = "",
        deliveryNotes: String = "",
        linkedLyricsFilename: String? = nil,
        screenshotFilename: String? = nil,
        projectFolderPath: String
    ) {
        self.id = id
        self.trackTitle = trackTitle
        self.createdAt = createdAt
        self.key = key
        self.bpm = bpm
        self.sampleRate = sampleRate
        self.micModel = micModel
        self.preampGain = preampGain
        self.uadChainNotes = uadChainNotes
        self.dawChainNotes = dawChainNotes
        self.deliveryNotes = deliveryNotes
        self.linkedLyricsFilename = linkedLyricsFilename
        self.screenshotFilename = screenshotFilename
        self.projectFolderPath = projectFolderPath
    }
}

public struct SessionPassportAssets: Equatable, Sendable {
    public let screenshotPNG: Data?
    public let lyricsText: String?

    public init(screenshotPNG: Data? = nil, lyricsText: String? = nil) {
        self.screenshotPNG = screenshotPNG
        self.lyricsText = lyricsText
    }
}
