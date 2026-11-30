import Foundation

/// File exchange between the host and the AU. All operations belong on a control thread.
public struct StudioHubSharedStore: Sendable {
    public enum StoreError: LocalizedError, Equatable {
        case missingAppGroupIdentifier
        case unavailableContainer
        case invalidIdentifier
        case invalidReference
        case unsupportedReferenceFormat
        case invalidImpulseResponse

        public var errorDescription: String? {
            switch self {
            case .missingAppGroupIdentifier, .unavailableContainer:
                "The StudioHub App Group is unavailable. Open a signed StudioHub build."
            case .invalidIdentifier: "Invalid shared item identifier."
            case .invalidReference: "Invalid A/B reference or loudness measurements."
            case .unsupportedReferenceFormat: "Choose readable mono or stereo audio with a sample rate from 8 to 384 kHz."
            case .invalidImpulseResponse: "The impulse response contains invalid samples."
            }
        }
    }

    public struct Reference: Codable, Identifiable, Sendable {
        public let id: String
        public let name: String
        /// Interval between measurements, with the first at audio time zero.
        public let shortTermHopSeconds: Double
        /// Trailing 3-second BS.1770 measurements. `nil` marks silence or an unfilled window.
        public let shortTermLUFS: [Double?]
        /// Full-file gated BS.1770 loudness, when available. Older manifests omit it.
        public let integratedLUFS: Double?
        fileprivate let audioFilename: String

        fileprivate var isValid: Bool {
            !name.isEmpty
                && ReferenceLoudness(hopSeconds: shortTermHopSeconds, shortTerm: shortTermLUFS,
                                    integrated: integratedLUFS).isValid
                && StudioHubSharedStore.isAudioFilename(audioFilename)
        }
    }

    public struct ImpulseResponse: Codable, Equatable, Sendable {
        public let sampleRate: Double
        public let left: [Float]
        public let right: [Float]?

        public init(sampleRate: Double, left: [Float], right: [Float]? = nil) {
            self.sampleRate = sampleRate
            self.left = left
            self.right = right
        }

        fileprivate var isValid: Bool {
            sampleRate.isFinite && sampleRate > 0 && !left.isEmpty && left.allSatisfy(\.isFinite)
                && (right.map { $0.count == left.count && $0.allSatisfy(\.isFinite) } ?? true)
        }
    }

    public struct State: Codable, Equatable, Sendable {
        public var bypass = false
        public var auditionReference = false
        public var loudnessMatch = true
        public var irProfile = 0
        public var mono = false
        public var sideSolo = false
        public var referenceID: String?

        public init() {}
    }

    private let referencesDirectory: URL
    private let responsesDirectory: URL
    private let stateFile: URL

    /// Pass the AU bundle explicitly when the plug-in is loaded by another application.
    public init(bundle: Bundle = .main) throws {
        try self.init(containerURL: Self.appGroupContainerURL(bundle: bundle))
    }

    public static func appGroupContainerURL(bundle: Bundle = .main) throws -> URL {
        guard let id = bundle.object(forInfoDictionaryKey: "StudioHubAppGroupID") as? String,
              id.hasSuffix(".com.studiohub.shared"), !id.hasPrefix("$("), id != ".com.studiohub.shared" else {
            throw StoreError.missingAppGroupIdentifier
        }
        guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: id) else {
            throw StoreError.unavailableContainer
        }
        return container
    }

    // The App Group resolver creates the root. Keeping this entry point internal also
    // allows tests to use isolated directories without entitlements.
    init(containerURL: URL) throws {
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: containerURL.path, isDirectory: &directory),
              directory.boolValue else {
            throw StoreError.unavailableContainer
        }
        referencesDirectory = containerURL.appending(path: "references", directoryHint: .isDirectory)
        responsesDirectory = containerURL.appending(path: "ir_profiles", directoryHint: .isDirectory)
        let presets = containerURL.appending(path: "presets", directoryHint: .isDirectory)
        stateFile = presets.appending(path: "state.json")
        for directory in [referencesDirectory, responsesDirectory, presets] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }

    /// Publishes the manifest after copying the audio to a new, immutable filename so a
    /// concurrent reader always opens the audio that matches its analysis.
    /// Previous audio generations stay available to readers holding an older manifest.
    public func writeReference(id: String, name: String, audioAt source: URL,
                               shortTermHopSeconds: Double, shortTermLUFS: [Double?]) throws {
        let loudness = ReferenceLoudness(hopSeconds: shortTermHopSeconds, shortTerm: shortTermLUFS, integrated: nil)
        _ = try publishReference(id: id, name: name, audioAt: source, loudness: loudness)
    }

    /// Copies the source and analyzes the copy before making it visible to the AU.
    public func importReference(name: String, audioAt source: URL) throws -> Reference {
        guard source.isFileURL,
              try source.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw StoreError.unsupportedReferenceFormat
        }
        return try publishReference(id: UUID().uuidString, name: name, audioAt: source, loudness: nil)
    }

    private func publishReference(id: String, name: String, audioAt source: URL,
                                  loudness: ReferenceLoudness?) throws -> Reference {
        let manifest = try Self.jsonFile(id: id, in: referencesDirectory)
        let filename = "\(UUID().uuidString).\(source.pathExtension)"
        guard !name.isEmpty, Self.isAudioFilename(filename), loudness?.isValid ?? true else {
            throw StoreError.invalidReference
        }
        let audio = referencesDirectory.appending(path: filename)
        do {
            try FileManager.default.copyItem(at: source.resolvingSymlinksInPath(), to: audio)
            let measured = try loudness ?? ReferenceLoudness.measure(audio)
            let reference = Reference(id: id, name: name, shortTermHopSeconds: measured.hopSeconds,
                                      shortTermLUFS: measured.shortTerm, integratedLUFS: measured.integrated,
                                      audioFilename: filename)
            try Self.write(reference, to: manifest)
            return reference
        } catch {
            try? FileManager.default.removeItem(at: audio)
            throw error
        }
    }

    public func readReference(id: String) throws -> Reference? {
        let manifest = try Self.jsonFile(id: id, in: referencesDirectory)
        guard let reference = try Self.read(Reference.self, from: manifest) else { return nil }
        guard reference.id == id, reference.isValid else { throw StoreError.invalidReference }
        return reference
    }

    public func references() throws -> [Reference] {
        let files = try FileManager.default.contentsOfDirectory(at: referencesDirectory,
                                                               includingPropertiesForKeys: nil,
                                                               options: .skipsHiddenFiles)
        return files.filter { $0.pathExtension == "json" }
            .compactMap { try? readReference(id: $0.deletingPathExtension().lastPathComponent) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public func audioURL(for reference: Reference) throws -> URL {
        guard reference.isValid else { throw StoreError.invalidReference }
        return referencesDirectory.appending(path: reference.audioFilename)
    }

    public func writeImpulseResponse(_ response: ImpulseResponse, id: String) throws {
        guard response.isValid else { throw StoreError.invalidImpulseResponse }
        try Self.write(response, to: Self.jsonFile(id: id, in: responsesDirectory))
    }

    public func readImpulseResponse(id: String) throws -> ImpulseResponse? {
        let file = try Self.jsonFile(id: id, in: responsesDirectory)
        guard let response = try Self.read(ImpulseResponse.self, from: file) else { return nil }
        guard response.isValid else { throw StoreError.invalidImpulseResponse }
        return response
    }

    public func readState() throws -> State? { try Self.read(State.self, from: stateFile) }
    public func writeState(_ state: State) throws { try Self.write(state, to: stateFile) }

    private static func jsonFile(id: String, in directory: URL) throws -> URL {
        guard isIdentifier(id) else { throw StoreError.invalidIdentifier }
        return directory.appending(path: "\(id).json")
    }

    private static func isIdentifier(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 128 && value.utf8.allSatisfy { byte in
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
                || byte == 45 || byte == 95
        }
    }

    private static func isAudioFilename(_ filename: String) -> Bool {
        let components = filename.split(separator: ".", omittingEmptySubsequences: false)
        return components.count == 2 && components.allSatisfy { isIdentifier(String($0)) }
            && components[1].lowercased() != "json"
    }

    private static func read<T: Decodable>(_ type: T.Type, from file: URL) throws -> T? {
        do {
            return try JSONDecoder().decode(type, from: Data(contentsOf: file))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
    }

    private static func write<T: Encodable>(_ value: T, to file: URL) throws {
        try JSONEncoder().encode(value).write(to: file, options: .atomic)
    }
}
