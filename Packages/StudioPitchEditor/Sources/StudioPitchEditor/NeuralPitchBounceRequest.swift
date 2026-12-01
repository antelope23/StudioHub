import Darwin
import Foundation
import StudioMLBridge

/// The staged input artifacts and the V3 worker request for a prepared bounce.
public struct NeuralPitchBounceRequest: Encodable, Sendable {
    public let id: String
    public let inputWAV: URL
    public let modifiedF0: URL
    public let pitchCurve: URL
    public let warpMap: URL
    public let key: String?
    public let commercialSafeOnly: Bool
    fileprivate let workspaceLease: SSDWorkspaceLease
    fileprivate let stagingDevice: dev_t
    fileprivate let stagingInode: ino_t

    private enum CodingKeys: String, CodingKey {
        case id, action, module, input, options
        case commercialSafeOnly = "commercial_safe_only"
    }

    private struct Options: Encodable {
        let pitch_curve: String
        let warp_map: String
        let modified_f0: String
        let key: String?
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encode("v3", forKey: .action)
        try values.encode("pitch_editor", forKey: .module)
        try values.encode(inputWAV.path, forKey: .input)
        try values.encode(Options(pitch_curve: pitchCurve.path, warp_map: warpMap.path,
                                  modified_f0: modifiedF0.path, key: key), forKey: .options)
        try values.encode(commercialSafeOnly, forKey: .commercialSafeOnly)
    }

    public func ndjsonLine() throws -> Data {
        var line = try JSONEncoder().encode(self)
        line.append(0x0A)
        return line
    }

    public func discardStaging() {
        withExtendedLifetime(workspaceLease) {
            let directory = inputWAV.deletingLastPathComponent()
            var attributes = stat()
            guard lstat(directory.path, &attributes) == 0, attributes.st_mode & S_IFMT == S_IFDIR,
                  attributes.st_dev == stagingDevice, attributes.st_ino == stagingInode else { return }
            try? FileManager.default.removeItem(at: directory)
        }
    }
}

extension PitchRenderEngine {
    /// Stages a byte-for-byte copy of the original WAV and the JSON inputs under the supplied SSD root.
    /// Call off the main actor. The returned request is ready for the host to submit to the Worker.
    public func exportNeuralBounce(
        _ snapshot: PitchEditorSnapshot, ssdRoot: URL, warpMap: WarpMap? = nil, commercialSafeOnly: Bool = false
    ) throws -> NeuralPitchBounceRequest {
        guard snapshot.requiresNeuralBounce else { throw PitchEditorError.neuralBounceNotNeeded }
        guard let source = snapshot.document.source else { throw PitchEditorError.missingSourceWAV }
        let plan = try makePlan(snapshot, warpMap: warpMap)
        try source.verifyUnchanged()
        let lease = try SSDWorkspaceLease(root: ssdRoot.resolvingSymlinksInPath())
        let root = try stagingRoot(on: ssdRoot)
        let id = UUID().uuidString.lowercased()
        let staging = root.appendingPathComponent("." + id, isDirectory: true)
        let published = root.appendingPathComponent(id, isDirectory: true)
        let manager = FileManager.default
        try manager.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: staging) }
        var attributes = stat()
        guard lstat(staging.path, &attributes) == 0 else { throw PitchEditorError.invalidBounceLocation }
        let request = NeuralPitchBounceRequest(
            id: id, inputWAV: published.appendingPathComponent("source.wav"),
            modifiedF0: published.appendingPathComponent("modified-f0.json"),
            pitchCurve: published.appendingPathComponent("pitch-curve.json"),
            warpMap: published.appendingPathComponent("warp-map.json"),
            key: snapshot.key.workerName,
            commercialSafeOnly: commercialSafeOnly,
            workspaceLease: lease, stagingDevice: attributes.st_dev, stagingInode: attributes.st_ino
        )
        try Task.checkCancellation()
        try manager.copyItem(at: source.url, to: staging.appendingPathComponent(request.inputWAV.lastPathComponent))
        try source.verifyUnchanged()

        let frames = snapshot.document.analysis.frames
        var frequencies: [Double] = []
        frequencies.reserveCapacity(frames.count)
        for (index, frame) in frames.enumerated() {
            if index.isMultiple(of: 256) { try Task.checkCancellation() }
            let shift = plan.pitchCurve.semitones(atSourceSeconds: frame.time)
            frequencies.append(frame.isVoiced ? frame.f0Hz * exp2(shift / 12) : 0)
        }
        let f0 = ModifiedF0(timestamps: frames.map(\.time), pitch_hz: frequencies, confidence: frames.map(\.confidence))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(f0).write(to: staging.appendingPathComponent(request.modifiedF0.lastPathComponent))
        try encoder.encode(plan.pitchCurve).write(to: staging.appendingPathComponent(request.pitchCurve.lastPathComponent))
        try encoder.encode(plan.warpMap).write(to: staging.appendingPathComponent(request.warpMap.lastPathComponent))
        try Task.checkCancellation()
        try manager.moveItem(at: staging, to: published)
        return request
    }

    private func stagingRoot(on ssd: URL) throws -> URL {
        guard ssd.isFileURL else { throw PitchEditorError.invalidBounceLocation }
        let root = ssd.standardizedFileURL.resolvingSymlinksInPath()
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .volumeIdentifierKey]
        let rootValues = try root.resourceValues(forKeys: keys)
        guard rootValues.isDirectory == true, let volume = rootValues.volumeIdentifier as? NSObject else {
            throw PitchEditorError.invalidBounceLocation
        }
        var folder = root
        for component in ["tmp", "pitch_editor"] {
            let child = folder.appendingPathComponent(component, isDirectory: true).resolvingSymlinksInPath()
            guard child.pathComponents.count > root.pathComponents.count,
                  child.pathComponents.starts(with: root.pathComponents) else {
                throw PitchEditorError.invalidBounceLocation
            }
            if !FileManager.default.fileExists(atPath: child.path) {
                do {
                    try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
                } catch {
                    guard FileManager.default.fileExists(atPath: child.path) else { throw error }
                }
            }
            let values = try child.resourceValues(forKeys: keys)
            guard values.isDirectory == true, volume.isEqual(values.volumeIdentifier) else {
                throw PitchEditorError.invalidBounceLocation
            }
            folder = child
        }
        return folder
    }
}

private struct ModifiedF0: Encodable {
    let timestamps: [Double]
    let pitch_hz: [Double]
    let confidence: [Double]
}
