import Foundation

public enum WorkerV3Module: String, Codable, Sendable {
    case sunoRescue = "vocal_rescue"
    case voiceLab = "voice_lab"
    case vocalAlign = "auto_aligner"
    case mixMatcher = "mix_matcher"
    case creativeAI = "creative_ai"
    case pitchEditor = "pitch_editor"
    case dawRemake = "daw_remake"

    public init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        let name = try value.decode(String.self)
        switch name {
        case "suno_rescue": self = .sunoRescue
        case "vocal_align": self = .vocalAlign
        default:
            guard let module = Self(rawValue: name) else {
                throw DecodingError.dataCorruptedError(in: value, debugDescription: "Unknown V3 module \(name).")
            }
            self = module
        }
    }
}

public enum SunoRescueMode: String, CaseIterable, Sendable {
    case spectral = "suno"
    case dryLead = "dirty_vocal"
    case dryRap = "dry_rap"
}

public enum SunoDeSand: Int, CaseIterable, Sendable {
    case standard = 24_000
    case heavy = 16_000
}

public enum SunoSpeechContent: String, CaseIterable, Sendable {
    case rap = "dry_rap"
    case speech
}

public struct SunoRescueOptions: Encodable, Sendable {
    public var mode: SunoRescueMode
    public var deSand: SunoDeSand
    public var sourceIsVocals: Bool
    public var deEffect: Bool
    public var speechContent: SunoSpeechContent
    public var enhanceSpeechBandwidth: Bool

    public init(
        mode: SunoRescueMode = .spectral, deSand: SunoDeSand = .standard,
        sourceIsVocals: Bool = false, deEffect: Bool = false,
        speechContent: SunoSpeechContent = .rap, enhanceSpeechBandwidth: Bool = false
    ) {
        self.mode = mode
        self.deSand = deSand
        self.sourceIsVocals = sourceIsVocals
        self.deEffect = deEffect
        self.speechContent = speechContent
        self.enhanceSpeechBandwidth = enhanceSpeechBandwidth
    }

    public func encode(to encoder: any Encoder) throws {
        struct Options: Encodable {
            let mode: String
            let input_sr: Int
            let source_is_vocals: Bool
            let deeffect: Bool
            let content: String?
            let universr: Bool?
        }
        try Options(
            mode: mode.rawValue, input_sr: deSand.rawValue, source_is_vocals: sourceIsVocals,
            deeffect: mode != .dryRap && deEffect,
            content: mode == .dryRap ? speechContent.rawValue : nil,
            universr: mode == .dryRap ? enhanceSpeechBandwidth : nil
        ).encode(to: encoder)
    }
}

public enum VoiceLabModel: String, CaseIterable, Sendable {
    case yingMusic = "yingmusic-svc"
    case soulX = "soulx-singer-svc"
    case rvc = "rvc-mlx-48k"
    case seedVC = "seed-vc"
}

public enum VoiceLabSource: Sendable {
    case reference(URL)
    case rvcVoice(checkpoint: URL)
}

public enum VoiceLabChoirPreset: String, CaseIterable, Sendable {
    case tightDoubles = "tight_doubles"
    case wideHarmonies = "wide_harmonies"
    case gospel = "gospel_choir"
    case folkCossack = "folk_cossack_choir"
}

public struct VoiceLabOptions: Encodable, Sendable {
    public var model: VoiceLabModel
    public var source: VoiceLabSource
    public var additionalChoirVoices: [VoiceLabSource]
    public var choirPreset: VoiceLabChoirPreset?
    public var layerCount: Int?
    public var key: String?
    public var fewShotInputs: [URL]
    public var applyStudioPostDSP: Bool
    public var exportIndividualDry: Bool

    public init(
        model: VoiceLabModel, source: VoiceLabSource, additionalChoirVoices: [VoiceLabSource] = [],
        choirPreset: VoiceLabChoirPreset? = nil,
        layerCount: Int? = nil, key: String? = nil, fewShotInputs: [URL] = [],
        applyStudioPostDSP: Bool = false, exportIndividualDry: Bool = true
    ) {
        self.model = model
        self.source = source
        self.additionalChoirVoices = additionalChoirVoices
        self.choirPreset = choirPreset
        self.layerCount = layerCount
        self.key = key
        self.fewShotInputs = fewShotInputs
        self.applyStudioPostDSP = applyStudioPostDSP
        self.exportIndividualDry = exportIndividualDry
    }

    fileprivate var sourceURLs: [URL] {
        ([source] + additionalChoirVoices).map { voice in
            switch voice {
            case .reference(let url), .rvcVoice(let url): url
            }
        }
    }

    public func encode(to encoder: any Encoder) throws {
        struct Voice: Encodable {
            let reference: String?
            let checkpoint: String?

            init(_ source: VoiceLabSource) {
                switch source {
                case .reference(let url): (reference, checkpoint) = (url.path(percentEncoded: false), nil)
                case .rvcVoice(let url): (reference, checkpoint) = (nil, url.path(percentEncoded: false))
                }
            }
        }
        struct Options: Encodable {
            let model_id: String
            let reference: String?
            let checkpoint: String?
            let voices: [Voice]?
            let choir_preset: String?
            let layer_count: Int?
            let key: String?
            let few_shot_inputs: [String]?
            let render_mix: Bool
            let apply_studio_post_dsp: Bool
            let export_individual_dry: Bool
        }
        let primary = Voice(source)
        let voices = additionalChoirVoices.isEmpty ? nil : [primary] + additionalChoirVoices.map(Voice.init)
        try Options(
            model_id: model.rawValue, reference: primary.reference, checkpoint: primary.checkpoint, voices: voices,
            choir_preset: choirPreset?.rawValue, layer_count: layerCount, key: key,
            few_shot_inputs: fewShotInputs.isEmpty ? nil : fewShotInputs.map { $0.path(percentEncoded: false) },
            render_mix: true, apply_studio_post_dsp: applyStudioPostDSP, export_individual_dry: exportIndividualDry
        ).encode(to: encoder)
    }
}

public enum VocalAlignMode: String, CaseIterable, Sendable {
    case textless
    case hubert = "singing"
    case mms = "ctc"
}

public enum VocalAlignLanguage: String, CaseIterable, Sendable {
    case english = "en"
    case russian = "ru"
}

public struct VocalAlignOptions: Encodable, Sendable {
    public var reference: URL
    public var backings: [URL]
    public var mode: VocalAlignMode
    public var language: VocalAlignLanguage
    public var transcript: String
    public var tightness: Double
    public var protectBreaths: Bool
    public var protectConsonants: Bool

    public init(
        reference: URL, backings: [URL] = [], mode: VocalAlignMode = .textless,
        language: VocalAlignLanguage = .english, transcript: String = "", tightness: Double = 85,
        protectBreaths: Bool = true, protectConsonants: Bool = true
    ) {
        self.reference = reference
        self.backings = backings
        self.mode = mode
        self.language = language
        self.transcript = transcript
        self.tightness = tightness
        self.protectBreaths = protectBreaths
        self.protectConsonants = protectConsonants
    }

    public func encode(to encoder: any Encoder) throws {
        struct Options: Encodable {
            let reference: String
            let backings: [String]
            let mode: String
            let language: String
            let transcript: String
            let tightness: Double
            let protect_breaths: Bool
            let protect_consonants: Bool
        }
        try Options(
            reference: reference.path(percentEncoded: false), backings: backings.map { $0.path(percentEncoded: false) },
            mode: mode.rawValue, language: mode == .hubert ? "en" : language.rawValue,
            transcript: mode == .textless ? "" : transcript, tightness: tightness,
            protect_breaths: protectBreaths, protect_consonants: protectConsonants
        ).encode(to: encoder)
    }
}

public enum StudioPresetScope: String, CaseIterable, Codable, Sendable {
    case vocal, mix

    public var appGroupDirectory: String { self == .vocal ? "vocal_presets" : "presets" }
}

public struct MixMatcherOptions: Encodable, Sendable {
    public var reference: URL
    public var scope: StudioPresetScope
    public var targetLUFS: Double?
    public var preview: Bool

    public init(reference: URL, scope: StudioPresetScope, targetLUFS: Double? = nil, preview: Bool = true) {
        self.reference = reference
        self.scope = scope
        self.targetLUFS = targetLUFS
        self.preview = preview
    }

    public func encode(to encoder: any Encoder) throws {
        struct Options: Encodable {
            let reference: String
            let scope: StudioPresetScope
            let target_lufs: Double?
            let preview: Bool
        }
        try Options(reference: reference.path(percentEncoded: false), scope: scope,
                    target_lufs: targetLUFS, preview: preview).encode(to: encoder)
    }
}

public enum CreativeAIOperation: String, CaseIterable, Encodable, Sendable {
    case vocalToBGM = "vocal_to_bgm"
    case samAudio = "sam_audio"
}

public enum SAMAudioMode: String, CaseIterable, Encodable, Sendable {
    case isolate, remove
}

public struct CreativeAIOptions: Encodable, Sendable {
    public var operation: CreativeAIOperation
    public var prompt: String
    public var bpm: Double?
    public var key: String?
    public var lyrics: String?
    public var mode: SAMAudioMode?

    public init(operation: CreativeAIOperation, prompt: String, bpm: Double? = nil,
                key: String? = nil, lyrics: String? = nil, mode: SAMAudioMode? = nil) {
        self.operation = operation
        self.prompt = prompt
        self.bpm = bpm
        self.key = key
        self.lyrics = lyrics
        self.mode = mode
    }
}

public struct PitchNeuralBounceOptions: Encodable, Sendable {
    public let pitchCurve: URL
    public let modifiedF0: URL
    public let warpMap: URL?
    public let key: String?

    public init(pitchCurve: URL, modifiedF0: URL, warpMap: URL? = nil, key: String? = nil) {
        self.pitchCurve = pitchCurve
        self.modifiedF0 = modifiedF0
        self.warpMap = warpMap
        self.key = key
    }

    public func encode(to encoder: any Encoder) throws {
        struct Options: Encodable {
            let pitch_curve: String
            let modified_f0: String
            let warp_map: String?
            let key: String?
        }
        try Options(pitch_curve: pitchCurve.path(percentEncoded: false),
                    modified_f0: modifiedF0.path(percentEncoded: false),
                    warp_map: warpMap?.path(percentEncoded: false), key: key).encode(to: encoder)
    }
}

public enum WorkerV3Operation: Encodable, Sendable {
    case sunoRescue(SunoRescueOptions)
    case voiceLab(VoiceLabOptions)
    case vocalAlign(VocalAlignOptions)
    case mixMatcher(MixMatcherOptions)
    case creativeAI(CreativeAIOptions)
    case pitchEditor(PitchNeuralBounceOptions)
    case dawRemake(RemakeOptions)

    public var module: WorkerV3Module {
        switch self {
        case .sunoRescue: .sunoRescue
        case .voiceLab: .voiceLab
        case .vocalAlign: .vocalAlign
        case .mixMatcher: .mixMatcher
        case .creativeAI: .creativeAI
        case .pitchEditor: .pitchEditor
        case .dawRemake: .dawRemake
        }
    }

    fileprivate var paths: [URL] {
        switch self {
        case .sunoRescue, .creativeAI, .dawRemake: []
        case .voiceLab(let options): options.sourceURLs + options.fewShotInputs
        case .vocalAlign(let options): [options.reference] + options.backings
        case .mixMatcher(let options): [options.reference]
        case .pitchEditor(let options): [options.pitchCurve, options.modifiedF0, options.warpMap].compactMap { $0 }
        }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .sunoRescue(let options): try options.encode(to: encoder)
        case .voiceLab(let options): try options.encode(to: encoder)
        case .vocalAlign(let options): try options.encode(to: encoder)
        case .mixMatcher(let options): try options.encode(to: encoder)
        case .creativeAI(let options): try options.encode(to: encoder)
        case .pitchEditor(let options): try options.encode(to: encoder)
        case .dawRemake(let options): try options.encode(to: encoder)
        }
    }
}

public struct WorkerV3Request: Encodable, Sendable {
    public let id: String
    public let input: URL
    public let operation: WorkerV3Operation
    public var commercialSafeOnly: Bool

    public init(input: URL, operation: WorkerV3Operation,
                commercialSafeOnly: Bool = false, id: String = UUID().uuidString) {
        self.id = id
        self.input = input
        self.operation = operation
        self.commercialSafeOnly = commercialSafeOnly
    }

    public func encode(to encoder: any Encoder) throws {
        struct Request: Encodable {
            let action = "v3"
            let id: String
            let module: WorkerV3Module
            let input: String
            let options: WorkerV3Operation
            let commercial_safe_only: Bool
        }
        guard ([input] + operation.paths).allSatisfy({ $0.isFileURL && $0.path.hasPrefix("/") }) else {
            throw StudioMLBridgeError.invalidInputURL
        }
        try Request(id: id, module: operation.module, input: input.path(percentEncoded: false),
                    options: operation, commercial_safe_only: commercialSafeOnly).encode(to: encoder)
    }
}
