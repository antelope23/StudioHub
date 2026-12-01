import Foundation

public enum RemakeScope: String, Codable, Sendable {
    case hookLoop = "hook_loop"
    case fullTrack = "full_track"
}

public enum DAWTargetMode: String, Codable, Sendable {
    case logicPro = "logic_pro"
    case flStudio = "fl_studio"
}

public struct RemakeChordBar: Codable, Equatable, Sendable {
    public let bar: Int
    public let beat: Int
    public let chord: String
    public let durationBeats: Double

    public init(bar: Int, beat: Int, chord: String, durationBeats: Double) {
        self.bar = bar
        self.beat = beat
        self.chord = chord
        self.durationBeats = durationBeats
    }

    private enum CodingKeys: String, CodingKey {
        case bar, beat, chord
        case durationBeats = "duration_beats"
    }
}

public struct RemakeChip: Codable, Equatable, Identifiable, Sendable {
    public enum Category: String, Codable, Sendable {
        case masterMIDI = "master_midi"
        case midi
        case audioGuide = "audio_guide"
        case oneShot = "oneshot"
    }

    public enum Role: String, Codable, CaseIterable, Sendable {
        case allMIDI = "all_midi"
        case chords, melody
        case bass808 = "bass_808"
        case kickMIDI = "kick_midi"
        case snareMIDI = "snare_midi"
        case hihatMIDI = "hihat_midi"
        case percMIDI = "perc_midi"
        case vocalBar1 = "vocal_bar1"
        case instrumentalBar1 = "instrumental_bar1"
        case vocalLogicRaw = "vocal_logic_raw"
        case kickShot = "kick_shot"
        case snareShot = "snare_shot"
        case hihatShot = "hihat_shot"
    }

    public enum DAWHint: String, Codable, Sendable {
        case both
        case logicPro = "logic_pro"
        case flStudio = "fl_studio"

        func matches(_ target: DAWTargetMode) -> Bool {
            switch (self, target) {
            case (.both, _), (.logicPro, .logicPro), (.flStudio, .flStudio): true
            default: false
            }
        }
    }

    public let id: String
    public let category: Category
    public let role: Role
    public let label: String
    public let subtitle: String
    public let filePath: String
    public let dawHint: DAWHint
    public let durationSec: Double?
    public let noteHint: String?

    public var fileURL: URL { URL(fileURLWithPath: filePath) }

    public init(
        id: String,
        category: Category,
        role: Role,
        label: String,
        subtitle: String,
        filePath: String,
        dawHint: DAWHint,
        durationSec: Double? = nil,
        noteHint: String? = nil
    ) {
        self.id = id
        self.category = category
        self.role = role
        self.label = label
        self.subtitle = subtitle
        self.filePath = filePath
        self.dawHint = dawHint
        self.durationSec = durationSec
        self.noteHint = noteHint
    }

    private enum CodingKeys: String, CodingKey {
        case id, category, role, label, subtitle
        case filePath = "file_path"
        case dawHint = "daw_hint"
        case durationSec = "duration_sec"
        case noteHint = "note_hint"
    }
}

public struct RemakeManifest: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let trackTitle: String
    public let sourcePath: String
    public let scope: RemakeScope
    public let bpm: Double
    public let isVariableTempo: Bool
    public let key: String
    public let barsCount: Int
    public let downbeatOffsetSec: Double
    public let chordProgression: [RemakeChordBar]
    public let masterMIDIPath: String
    public let chips: [RemakeChip]
    public let cacheHit: Bool
    public let outputDir: String

    public var sourceURL: URL { URL(fileURLWithPath: sourcePath) }
    public var masterMIDIURL: URL { URL(fileURLWithPath: masterMIDIPath) }
    public var outputDirectoryURL: URL { URL(fileURLWithPath: outputDir, isDirectory: true) }

    public init(
        schemaVersion: Int = 1,
        trackTitle: String,
        sourcePath: String,
        scope: RemakeScope,
        bpm: Double,
        isVariableTempo: Bool,
        key: String,
        barsCount: Int,
        downbeatOffsetSec: Double,
        chordProgression: [RemakeChordBar],
        masterMIDIPath: String,
        chips: [RemakeChip],
        cacheHit: Bool,
        outputDir: String
    ) {
        self.schemaVersion = schemaVersion
        self.trackTitle = trackTitle
        self.sourcePath = sourcePath
        self.scope = scope
        self.bpm = bpm
        self.isVariableTempo = isVariableTempo
        self.key = key
        self.barsCount = barsCount
        self.downbeatOffsetSec = downbeatOffsetSec
        self.chordProgression = chordProgression
        self.masterMIDIPath = masterMIDIPath
        self.chips = chips
        self.cacheHit = cacheHit
        self.outputDir = outputDir
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case trackTitle = "track_title"
        case sourcePath = "source_path"
        case scope, bpm, key, chips
        case isVariableTempo = "is_variable_tempo"
        case barsCount = "bars_count"
        case downbeatOffsetSec = "downbeat_offset_sec"
        case chordProgression = "chord_progression"
        case masterMIDIPath = "master_midi_path"
        case cacheHit = "cache_hit"
        case outputDir = "output_dir"
    }
}
