import Foundation

struct VocalAssets: Sendable {
    struct Capture: Sendable {
        let id: String
        let url: URL
        var title: String { url.deletingPathExtension().lastPathComponent }
    }

    struct Preset: Sendable {
        enum Settings: Sendable {
            case legacy(mask: UInt32, values: [Float])
            case v1(URL, scope: String)
        }

        let id: String
        let title: String
        let settings: Settings
    }

    private struct PresetFile: Decodable {
        let version: Int
        let name: String?
        let parameters: [String: Float]
    }

    let captures: [Capture]
    let presets: [Preset]
    let root: URL?
    var sharedFolderAvailable: Bool { root != nil }
    var modelDirectory: URL? { root?.appendingPathComponent("vocal_models", isDirectory: true) }
    var ipcSocket: URL? { root?.appendingPathComponent("shv3.sock") }

    init(bundle: Bundle) {
        let group = bundle.object(forInfoDictionaryKey: "StudioHubAppGroupID") as? String
        root = group.flatMap { FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) }
        captures = Self.files(in: root, folder: "nam_profiles", suffix: "nam", sizeLimit: 16 * 1024 * 1024)
            .prefix(Int(STUDIO_VOCAL_MAX_PROFILES))
            .map { Capture(id: $0.lastPathComponent, url: $0) }
        let vocalFiles = Self.files(in: root, folder: "vocal_presets", suffix: "json", sizeLimit: 64 * 1024)
        let mixFiles = Self.files(in: root, folder: "presets", suffix: "json", sizeLimit: 64 * 1024)
        let vocal = vocalFiles.lazy.compactMap { Self.decodePreset(at: $0, scope: "vocal", folder: "vocal_presets") }
        let mix = mixFiles.lazy.compactMap { Self.decodePreset(at: $0, scope: "mix", folder: "presets") }
        let limit = Int(STUDIO_VOCAL_MAX_PRESETS)
        let vocalPresets = Array(vocal.prefix(limit))
        presets = vocalPresets + Array(mix.prefix(limit - vocalPresets.count))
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

    private static func decodePreset(at url: URL, scope: String, folder: String) -> Preset? {
        let name = url.deletingPathExtension().lastPathComponent
        guard scope != "mix" || name.lowercased() != "state",
              let data = try? Data(contentsOf: url), data.count <= 64 * 1024,
              let fields = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        if fields["schema_version"] != nil {
            guard let preset = studio_vocal_preset_open(url.path, 384_000, nil, 0) else { return nil }
            defer { studio_vocal_preset_destroy(preset) }
            guard matches(preset, file: url, scope: scope),
                  let title = studio_vocal_preset_name(preset) else { return nil }
            return Preset(id: "\(folder)/\(url.lastPathComponent)", title: String(cString: title), settings: .v1(url, scope: scope))
        }
        guard scope == "vocal", let file = try? JSONDecoder().decode(PresetFile.self, from: data),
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
        let fileTitle = file.name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = fileTitle.flatMap { $0.isEmpty ? nil : String($0.prefix(80)) } ?? name
        return Preset(id: url.lastPathComponent, title: title, settings: .legacy(mask: mask, values: values))
    }

    static func matches(_ preset: OpaquePointer, file: URL, scope: String) -> Bool {
        guard let identifier = studio_vocal_preset_id(preset), let actualScope = studio_vocal_preset_scope(preset) else {
            return false
        }
        return "\(String(cString: identifier)).json" == file.lastPathComponent && String(cString: actualScope) == scope
    }
}
