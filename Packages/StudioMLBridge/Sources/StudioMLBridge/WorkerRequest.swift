import Foundation

public enum StemStudioPreset: String, CaseIterable, Codable, Sendable {
    case bsRoFormerSW = "bs-roformer-sw"
    case becruilyDeux = "becruily-deux"
    case instV7n = "instv7n"
    case hyperACEVocals = "hyperace-v2-voc"
    case viperx1297 = "viperx-1297"
    case scnetXLIHF = "scnet-xl-ihf"

    public var title: String {
        switch self {
        case .bsRoFormerSW: "BS-RoFormer-SW"
        case .becruilyDeux: "Becruily Deux"
        case .instV7n: "InstV7n"
        case .hyperACEVocals: "HyperACE v2 vocals"
        case .viperx1297: "Viperx 1297"
        case .scnetXLIHF: "SCNet XL IHF"
        }
    }

    // Omitted overrides select the worker's quality-specific defaults.
    fileprivate var vocalModels: [String]? {
        switch self {
        case .bsRoFormerSW, .scnetXLIHF: nil
        case .becruilyDeux, .instV7n, .hyperACEVocals, .viperx1297: [rawValue]
        }
    }

    fileprivate var drumModels: [String]? {
        self == .scnetXLIHF ? [rawValue] : nil
    }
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

    public init(
        preset: StemStudioPreset = .bsRoFormerSW,
        quality: StemQuality = .balanced,
        restoration: MP3Restoration = .init(),
        drumOutput: DrumOutput = .none
    ) {
        self.preset = preset
        self.quality = quality
        self.restoration = restoration
        self.drumOutput = drumOutput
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
        case action, id, input, quality, tta, restore, delimit, drumsep, bpm
        case outputDirectory = "output_dir"
        case vocalModels = "vocal_models"
        case drumModels = "drum_models"
        case invertClean = "invert_clean"
        case drumToMIDI = "drum_to_midi"
        case beatOffset = "beat_offset"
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
        try body.encode("separate", forKey: .action)
        try body.encodeIfPresent(separation.outputDirectory, forKey: .outputDirectory)
        try body.encode(options.quality.mode, forKey: .quality)
        try body.encode(options.quality.tta, forKey: .tta)
        try body.encodeIfPresent(options.preset.vocalModels, forKey: .vocalModels)
        try body.encodeIfPresent(options.preset.drumModels, forKey: .drumModels)
        try body.encode(options.restoration.apollo, forKey: .restore)
        try body.encode(options.restoration.delimit, forKey: .delimit)
        try body.encode(options.restoration.invertClean, forKey: .invertClean)
        try body.encode(options.drumOutput != .none, forKey: .drumsep)
        if case .midi(let tempo) = options.drumOutput {
            try body.encode(true, forKey: .drumToMIDI)
            if case .measured(let bpm, let offset) = tempo {
                try body.encode(bpm, forKey: .bpm)
                try body.encode(offset, forKey: .beatOffset)
            }
        } else {
            try body.encode(false, forKey: .drumToMIDI)
        }
    }
}
