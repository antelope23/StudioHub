import Foundation

public enum StemStudioPreset: String, CaseIterable, Codable, Sendable {
    case fastPreview = "fast-preview"
    case cleanInstrumental = "clean-instrumental"
    case studioInstrumental = "studio-instrumental"
    case cleanAcapella = "clean-acapella"
    case fullBeat = "full-beat-6-stem"
    case proBeat = "pro-beat-drum-kit-10-stem"
    case drumToMIDIOnly = "drum-to-midi-only"

    public var title: String {
        switch self {
        case .fastPreview: "Fast Preview"
        case .cleanInstrumental: "Clean Instrumental"
        case .studioInstrumental: "Studio Instrumental"
        case .cleanAcapella: "Clean Acapella"
        case .fullBeat: "Full Beat 6-Stem"
        case .proBeat: "Pro Beat + Drum Kit 10-Stem"
        case .drumToMIDIOnly: "Drum-to-MIDI Only"
        }
    }

    public var supportsRestoration: Bool { self != .fastPreview && self != .drumToMIDIOnly }

    public var supportsPhaseFix: Bool {
        switch self {
        case .cleanInstrumental, .studioInstrumental, .cleanAcapella, .proBeat: true
        case .fastPreview, .fullBeat, .drumToMIDIOnly: false
        }
    }

    public var supportsVocalPostFX: Bool {
        switch self {
        case .fastPreview, .cleanAcapella, .fullBeat, .proBeat: true
        case .cleanInstrumental, .studioInstrumental, .drumToMIDIOnly: false
        }
    }

    public var supportsDenoise: Bool { self != .drumToMIDIOnly }
}

public enum StemQuality: Equatable, Sendable {
    public enum Mode: String, Codable, Sendable {
        case balanced, ultra
    }

    /// FP16 inference with four overlapping windows.
    case balanced
    /// FP32 inference with eight overlapping windows.
    case ultra(tta: Bool = false)

    public var mode: Mode {
        switch self {
        case .balanced: .balanced
        case .ultra: .ultra
        }
    }

    public var tta: Bool {
        if case .ultra(let tta) = self { return tta }
        return false
    }
}

public struct MP3Restoration: Equatable, Sendable {
    public var apollo: Bool
    public var delimit: Bool
    public var invertClean: Bool

    public init(apollo: Bool = false, delimit: Bool = false, invertClean: Bool = true) {
        self.apollo = apollo
        self.delimit = delimit
        self.invertClean = invertClean
    }
}

public struct StemPostFX: Equatable, Sendable {
    public var dereverb: Bool
    public var denoise: Bool
    public var karaoke: Bool

    public init(dereverb: Bool = false, denoise: Bool = false, karaoke: Bool = false) {
        self.dereverb = dereverb
        self.denoise = denoise
        self.karaoke = karaoke
    }
}

public enum DrumOutput: Equatable, Sendable {
    public enum Tempo: Equatable, Sendable {
        case detected
        case measured(bpm: Double, beatOffset: Double = 0)
    }

    case none
    /// Uses the worker's DrumSep alias, including its custom checkpoint preference.
    case stems
    case midi(tempo: Tempo = .detected)
}

public struct StemStudioOptions: Equatable, Sendable {
    public var preset: StemStudioPreset
    public var quality: StemQuality
    public var restoration: MP3Restoration
    public var drumOutput: DrumOutput
    public var includeInstrumental: Bool
    public var sourceIsDrums: Bool
    public var keepIntermediateStems: Bool
    public var phaseFix: Bool
    public var postFX: StemPostFX

    public init(
        preset: StemStudioPreset = .fastPreview,
        quality: StemQuality = .balanced,
        restoration: MP3Restoration = .init(),
        drumOutput: DrumOutput = .none,
        includeInstrumental: Bool = false,
        sourceIsDrums: Bool = false,
        keepIntermediateStems: Bool = false,
        phaseFix: Bool = false,
        postFX: StemPostFX = .init()
    ) {
        self.preset = preset
        self.quality = quality
        self.restoration = restoration
        self.drumOutput = drumOutput
        self.includeInstrumental = includeInstrumental
        self.sourceIsDrums = sourceIsDrums
        self.keepIntermediateStems = keepIntermediateStems
        self.phaseFix = phaseFix
        self.postFX = postFX
    }
}

public struct WorkerRequest: Encodable, Sendable {
    public let id: String
    public let input: URL
    private let separation: Separation?

    private struct Separation: Sendable {
        let outputDirectory: String?
        let options: StemStudioOptions
    }

    public static func inspect(input: URL, id: String = UUID().uuidString) -> Self {
        Self(id: id, input: input, separation: nil)
    }

    /// An output directory can be absolute or relative to the external SSD root.
    public static func separate(
        input: URL, outputDirectory: String? = nil, id: String = UUID().uuidString,
        options: StemStudioOptions = .init()
    ) -> Self {
        Self(id: id, input: input, separation: Separation(outputDirectory: outputDirectory, options: options))
    }

    private enum CodingKeys: String, CodingKey {
        case action, id, input, preset, quality, tta, restore, delimit, bpm, dereverb, denoise, karaoke
        case outputDirectory = "output_dir"
        case invertClean = "invert_clean"
        case drumToMIDI = "drum_to_midi"
        case beatOffset = "beat_offset"
        case includeInstrumental = "include_instrumental"
        case sourceIsDrums = "source_is_drums"
        case keepIntermediateStems = "keep_intermediate_stems"
        case phaseFix = "phase_fix"
    }

    public func encode(to encoder: any Encoder) throws {
        var body = encoder.container(keyedBy: CodingKeys.self)
        try body.encode(id, forKey: .id)
        try body.encode(input.path(percentEncoded: false), forKey: .input)
        guard let separation else {
            try body.encode("inspect", forKey: .action)
            return
        }

        let options = separation.options
        let preset = options.preset
        let quality = preset == .fastPreview ? .balanced : options.quality
        try body.encode("separate", forKey: .action)
        try body.encodeIfPresent(separation.outputDirectory, forKey: .outputDirectory)
        try body.encode(preset, forKey: .preset)
        try body.encode(quality.mode, forKey: .quality)
        try body.encode(quality.tta, forKey: .tta)
        try body.encode(options.restoration.apollo && preset.supportsRestoration, forKey: .restore)
        try body.encode(options.restoration.delimit, forKey: .delimit)
        try body.encode(options.restoration.invertClean, forKey: .invertClean)
        try body.encode(preset == .cleanAcapella && options.includeInstrumental, forKey: .includeInstrumental)
        try body.encode(preset == .drumToMIDIOnly && options.sourceIsDrums, forKey: .sourceIsDrums)
        try body.encode(options.keepIntermediateStems, forKey: .keepIntermediateStems)
        try body.encode(options.phaseFix, forKey: .phaseFix)
        try body.encode(options.postFX.dereverb, forKey: .dereverb)
        try body.encode(options.postFX.denoise, forKey: .denoise)
        try body.encode(options.postFX.karaoke, forKey: .karaoke)
        let canWriteMIDI = preset == .proBeat || preset == .drumToMIDIOnly
        if canWriteMIDI, case .midi(let tempo) = options.drumOutput {
            try body.encode(true, forKey: .drumToMIDI)
            if case .measured(let bpm, let offset) = tempo {
                try body.encode(bpm, forKey: .bpm)
                try body.encode(offset, forKey: .beatOffset)
            }
        } else {
            try body.encode(preset == .drumToMIDIOnly, forKey: .drumToMIDI)
        }
    }
}
