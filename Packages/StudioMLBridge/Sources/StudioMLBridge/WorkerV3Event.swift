import Foundation

public struct WorkerV3Progress: Decodable, Equatable, Sendable {
    public let stage: String
    public let fraction: Double
    public let effect: String?
    public let model: String?
    public let modelName: String?
    public let completedModels: Int?
    public let totalModels: Int?
    public let completedChunks: Int?
    public let totalChunks: Int?
    public let etaSeconds: Double?

    private enum CodingKeys: String, CodingKey {
        case stage, effect, model
        case fraction = "progress"
        case modelName = "model_name"
        case completedModels = "completed_models"
        case totalModels = "total_models"
        case completedChunks = "completed_chunks"
        case totalChunks = "total_chunks"
        case etaSeconds = "eta_sec"
    }
}

public struct WorkerV3Artifact: Decodable, Equatable, Identifiable, Sendable {
    public enum MediaType: String, Decodable, Sendable {
        case wav = "audio/wav"
        case json = "application/json"
    }

    public let role: String
    public let url: URL
    public let mediaType: MediaType
    public var id: URL { url }

    private enum CodingKeys: String, CodingKey {
        case role, path
        case mediaType = "media_type"
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let path = try values.decode(String.self, forKey: .path)
        guard path.hasPrefix("/") else {
            throw DecodingError.dataCorruptedError(forKey: .path, in: values, debugDescription: "Expected an absolute path.")
        }
        url = URL(fileURLWithPath: path).standardizedFileURL
        role = try values.decode(String.self, forKey: .role)
        mediaType = try values.decode(MediaType.self, forKey: .mediaType)
    }
}

public struct WorkerV3Result: Decodable, Equatable, Sendable {
    public let outputDirectory: URL
    public let artifacts: [WorkerV3Artifact]

    private enum CodingKeys: String, CodingKey {
        case artifacts
        case outputDirectory = "output_dir"
        case progress
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let path = try values.decode(String.self, forKey: .outputDirectory)
        guard path.hasPrefix("/"), try values.decode(Double.self, forKey: .progress) == 1 else {
            throw DecodingError.dataCorruptedError(forKey: .outputDirectory, in: values,
                                                   debugDescription: "Expected a completed result in an absolute directory.")
        }
        let directory = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        let artifacts = try values.decode([WorkerV3Artifact].self, forKey: .artifacts)
        guard !artifacts.isEmpty, Set(artifacts.map(\.url)).count == artifacts.count,
              artifacts.allSatisfy({ !$0.role.isEmpty && Self.isInside($0.url, directory: directory) }) else {
            throw DecodingError.dataCorruptedError(forKey: .artifacts, in: values,
                                                   debugDescription: "Expected unique artifacts inside the output directory.")
        }
        outputDirectory = directory
        self.artifacts = artifacts
    }

    func verifyPublished(on root: URL) throws {
        let resolvedRoot = root.resolvingSymlinksInPath()
        let destination = resolvedRoot.appending(path: "outputs/v3", directoryHint: .isDirectory)
        let output = outputDirectory.resolvingSymlinksInPath()
        let volumeKey: Set<URLResourceKey> = [.volumeIdentifierKey, .isRegularFileKey]
        let volume = try resolvedRoot.resourceValues(forKeys: volumeKey).volumeIdentifier as? NSObject
        guard let volume, Self.isInside(output, directory: destination) else {
            throw StudioMLBridgeError.invalidProtocol("V3 output is outside the SSD output directory.")
        }
        for artifact in artifacts {
            let url = artifact.url.resolvingSymlinksInPath()
            let values = try url.resourceValues(forKeys: volumeKey)
            guard Self.isInside(url, directory: output), values.isRegularFile == true,
                  volume.isEqual(values.volumeIdentifier as? NSObject) else {
                throw StudioMLBridgeError.invalidProtocol("V3 artifact is outside the published SSD job.")
            }
        }
    }

    private static func isInside(_ url: URL, directory: URL) -> Bool {
        let parent = directory.pathComponents
        let path = url.pathComponents
        return path.count > parent.count && path.starts(with: parent)
    }
}
