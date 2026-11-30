import Foundation

public struct WorkerSource: Decodable, Equatable, Sendable {
    public let codec: String
    public let bitrateBPS: Int?
    public let formatName: String?
    public let sampleRateHz: Int?
    public let lossless: Bool
    public let lossy: Bool?
    public let restorationAvailable: Bool

    private enum CodingKeys: String, CodingKey {
        case codec, lossless, lossy
        case bitrateBPS = "bitrate_bps"
        case formatName = "format_name"
        case sampleRateHz = "sample_rate_hz"
        case restorationAvailable = "restoration_available"
    }
}

public enum WorkerStage: String, Decodable, Sendable {
    case decode, restoration, vocals, drums, remaining, instrumental, drumsep
    case fullMix = "full_mix"
    case drumToMIDI = "drum_to_midi"
}

public enum WorkerEffect: String, Decodable, Sendable {
    case phaseFix = "phase_fix"
    case invertClean = "invert_clean"
    case apollo, delimit
    case dereverb, denoise, karaoke
}

public struct WorkerProgress: Decodable, Equatable, Sendable {
    public let stage: WorkerStage
    public let effect: WorkerEffect?
    public let model: String?
    public let modelName: String?
    public let completedModels: Int?
    public let totalModels: Int?
    public let completedChunks: Int?
    public let totalChunks: Int?
    public let etaSeconds: Double?
    public let fraction: Double

    private enum CodingKeys: String, CodingKey {
        case stage, effect, model
        case modelName = "model_name"
        case completedModels = "completed_models"
        case totalModels = "total_models"
        case completedChunks = "completed_chunks"
        case totalChunks = "total_chunks"
        case etaSeconds = "eta_sec"
        case fraction = "progress"
    }
}

public struct WorkerDownloadProgress: Decodable, Equatable, Sendable {
    public let modelID: String
    public let modelName: String?
    public let downloadedBytes: Int64
    public let totalBytes: Int64?
    public let speedBPS: Double
    public let etaSeconds: Double?

    private enum CodingKeys: String, CodingKey {
        case modelID = "model_id"
        case modelName = "model_name"
        case downloadedBytes = "downloaded_bytes"
        case totalBytes = "total_bytes"
        case speedBPS = "speed_bps"
        case etaSeconds = "eta_sec"
    }
}

public struct WorkerWarning: Decodable, Equatable, Sendable {
    public let code: String
    public let message: String
}

public struct WorkerSeparation: Decodable, Equatable, Sendable {
    public let outputDirectory: String
    public let quality: StemQuality.Mode
    public let source: WorkerSource?
    public let restoredMix: String?
    public let stems: [String: String]
    public let drumStems: [String: String]
    public let drumsMIDI: String?
    public let bpm: Double?

    private enum CodingKeys: String, CodingKey {
        case outputDirectory = "output_dir"
        case quality, source, stems, bpm
        case restoredMix = "restored_mix"
        case drumStems = "drum_stems"
        case drumsMIDI = "drums_midi"
    }
}

public enum WorkerResult: Equatable, Sendable {
    case inspection(WorkerSource)
    case separation(WorkerSeparation)
    case v3(WorkerV3Result)
}

public struct WorkerEvent: Decodable, Equatable, Sendable {
    public enum Payload: Equatable, Sendable {
        case source(WorkerSource)
        case progress(WorkerProgress)
        case v3Progress(WorkerV3Progress)
        case downloadProgress(WorkerDownloadProgress)
        case warning(WorkerWarning)
        case result(WorkerResult)
        case error(String)
    }

    public let id: String?
    public let v3Module: WorkerV3Module?
    public let errorCode: String?
    public let payload: Payload

    private enum Kind: String, Decodable {
        case source, progress, warning, result, error
        case downloadProgress = "download_progress"
    }

    private enum CodingKeys: String, CodingKey {
        case id, event, source, message, action, module, code
        case outputDirectory = "output_dir"
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decodeIfPresent(String.self, forKey: .id)
        let kind = try fields.decode(Kind.self, forKey: .event)
        if try fields.decodeIfPresent(String.self, forKey: .action) == "v3" {
            v3Module = try fields.decode(WorkerV3Module.self, forKey: .module)
        } else {
            v3Module = nil
        }
        errorCode = kind == .error ? try fields.decodeIfPresent(String.self, forKey: .code) : nil
        switch kind {
        case .source:
            payload = .source(try WorkerSource(from: decoder))
        case .progress:
            if v3Module != nil {
                payload = .v3Progress(try WorkerV3Progress(from: decoder))
            } else {
                payload = .progress(try WorkerProgress(from: decoder))
            }
        case .downloadProgress:
            payload = .downloadProgress(try WorkerDownloadProgress(from: decoder))
        case .warning:
            payload = .warning(try WorkerWarning(from: decoder))
        case .result:
            if v3Module != nil {
                payload = .result(.v3(try WorkerV3Result(from: decoder)))
            } else if fields.contains(.outputDirectory) {
                payload = .result(.separation(try WorkerSeparation(from: decoder)))
            } else {
                payload = .result(.inspection(try fields.decode(WorkerSource.self, forKey: .source)))
            }
        case .error:
            payload = .error(try fields.decode(String.self, forKey: .message))
        }
    }
}

struct WorkerNDJSONParser {
    private var pending = Data()
    private let decoder = JSONDecoder()

    mutating func append(_ bytes: Data) throws -> [WorkerEvent] {
        pending.append(bytes)
        var events: [WorkerEvent] = []
        var start = pending.startIndex
        while let newline = pending[start...].firstIndex(of: 0x0A) {
            if let event = try decode(pending[start..<newline]) {
                events.append(event)
            }
            start = newline + 1
        }
        pending.removeSubrange(..<start)
        return events
    }

    mutating func finish() throws -> [WorkerEvent] {
        defer { pending.removeAll() }
        if let event = try decode(pending) { return [event] }
        return []
    }

    private func decode(_ line: Data) throws -> WorkerEvent? {
        if line.allSatisfy({ $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }) { return nil }
        return try decoder.decode(WorkerEvent.self, from: line)
    }
}
