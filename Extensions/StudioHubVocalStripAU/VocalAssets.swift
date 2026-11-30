import Foundation

struct VocalAssets: Sendable {
    struct Capture: Sendable {
        let id: String
        let url: URL
        var title: String { url.deletingPathExtension().lastPathComponent }
    }

    struct Preset: Sendable {
        let id: String
        let title: String
        let mask: UInt32
        let values: [Float]
    }

    private struct PresetFile: Decodable {
        let version: Int
        let name: String?
        let parameters: [String: Float]
    }

    let captures: [Capture]
    let presets: [Preset]
    let sharedFolderAvailable: Bool

    init(bundle: Bundle) {
        let group = bundle.object(forInfoDictionaryKey: "StudioHubAppGroupID") as? String
        let root = group.flatMap { FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) }
        sharedFolderAvailable = root != nil
        captures = Self.files(in: root, folder: "nam_profiles", suffix: "nam", sizeLimit: 16 * 1024 * 1024)
            .prefix(Int(STUDIO_VOCAL_MAX_PROFILES))
            .map { Capture(id: $0.lastPathComponent, url: $0) }
        presets = Array(Self.files(in: root, folder: "vocal_presets", suffix: "json", sizeLimit: 64 * 1024)
            .lazy.compactMap(Self.decodePreset).prefix(Int(STUDIO_VOCAL_MAX_PRESETS)))
    }

    private static func files(in root: URL?, folder: String, suffix: String, sizeLimit: Int) -> [URL] {
        guard let directory = root?.appendingPathComponent(folder, isDirectory: true),
              let location = try? directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              location.isDirectory == true, location.isSymbolicLink == false else { return [] }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey]
        let entries = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles
        )
        return (entries ?? []).filter { url in
            guard url.pathExtension.lowercased() == suffix,
                  let info = try? url.resourceValues(forKeys: keys),
                  let size = info.fileSize else { return false }
            return info.isRegularFile == true && info.isSymbolicLink == false && (1...sizeLimit).contains(size)
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private static func decodePreset(at url: URL) -> Preset? {
        guard let data = try? Data(contentsOf: url), data.count <= 64 * 1024,
              let file = try? JSONDecoder().decode(PresetFile.self, from: data),
              file.version == 1, !file.parameters.isEmpty else { return nil }

        let editable = StudioHubVocalAudioUnit.Control.allCases.filter(\.continuous)
        var mask: UInt32 = 0
        var values = [Float](repeating: 0, count: Int(STUDIO_VOCAL_PARAMETER_COUNT.rawValue))
        for (key, value) in file.parameters {
            guard let control = editable.first(where: { $0.identifier == key }),
                  control.range.contains(value) else { return nil }
            let address = Int(control.address)
            values[address] = value
            mask |= 1 << address
        }
        let name = file.name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = name.flatMap { $0.isEmpty ? nil : String($0.prefix(80)) }
            ?? url.deletingPathExtension().lastPathComponent
        return Preset(id: url.lastPathComponent, title: title, mask: mask, values: values)
    }
}
