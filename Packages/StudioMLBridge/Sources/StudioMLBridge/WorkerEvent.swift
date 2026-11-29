import Foundation

public struct WorkerSource: Decodable, Equatable, Sendable {
    public let codec: String
    public let bitrateBPS: Int?
    public let lossless: Bool
    public let restorationAvailable: Bool

    private enum CodingKeys: String, CodingKey {
        case codec, lossless
        case bitrateBPS = "bitrate_bps"
        case restorationAvailable = "restoration_available"
    }
}

public enum WorkerStage: String, Decodable, Sendable {
    case decode, restoration, vocals, drums, remaining, drumsep
    case drumToMIDI = "drum_to_midi"
}

public struct WorkerProgress: Decodable, Equatable, Sendable {
    public let stage: WorkerStage
    public let model: String?
    public let completedModels: Int?
    public let totalModels: Int?
    public let fraction: Double

    private enum CodingKeys: String, CodingKey {
        case stage, model
        case completedModels = "completed_models"
        case totalModels = "total_models"
        case fraction = "progress"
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
}

public struct WorkerEvent: Decodable, Equatable, Sendable {
    public enum Payload: Equatable, Sendable {
        case source(WorkerSource)
        case progress(WorkerProgress)
        case warning(WorkerWarning)
        case result(WorkerResult)
        case error(String)
    }

    public let id: String?
    public let payload: Payload

    private enum Kind: String, Decodable {
        case source, progress, warning, result, error
    }

    private enum CodingKeys: String, CodingKey {
        case id, event, source, message
        case outputDirectory = "output_dir"
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decodeIfPresent(String.self, forKey: .id)
        switch try fields.decode(Kind.self, forKey: .event) {
        case .source:
            payload = .source(try WorkerSource(from: decoder))
        case .progress:
            payload = .progress(try WorkerProgress(from: decoder))
        case .warning:
            payload = .warning(try WorkerWarning(from: decoder))
        case .result:
            if fields.contains(.outputDirectory) {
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
