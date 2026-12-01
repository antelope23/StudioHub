import Foundation

public struct SSDStorageInventory: Sendable {
    public enum Folder: String, CaseIterable, Sendable {
        case models, outputs, temp = "tmp", bin
    }

    public struct Usage: Sendable {
        public let directory: URL
        public let bytes: Int64
    }

    public let folders: [Folder: Usage]
    public let issues: [Folder: String]
    public let rvcVoicesDirectory: URL?
    public let rvcVoices: [URL]
    public let namProfiles: [URL]

    public static func read(root: URL) throws -> Self {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .volumeIdentifierKey]
        let rootValues = try root.resourceValues(forKeys: keys)
        guard rootValues.isDirectory == true, rootValues.isSymbolicLink == false,
              let volume = rootValues.volumeIdentifier as? NSObject else {
            throw StudioMLBridgeError.invalidSSDLocation(root.path)
        }

        var folders: [Folder: Usage] = [:]
        var issues: [Folder: String] = [:]
        var voices: [URL] = []
        var profiles: [URL] = []
        var voicesDirectory: URL?
        for folder in Folder.allCases {
            try Task.checkCancellation()
            let directory = root.appending(path: folder.rawValue, directoryHint: .isDirectory)
            do {
                guard try isDirectory(directory, on: volume, keys: keys) else { continue }
                let voiceFolder = directory.appending(path: "rvc_voices", directoryHint: .isDirectory)
                if folder == .models, (try? isDirectory(voiceFolder, on: volume, keys: keys)) == true {
                    voicesDirectory = voiceFolder
                }
                let voiceComponents = voiceFolder.resolvingSymlinksInPath().pathComponents
                let bytes = try scan(directory, volume: volume) { file in
                    guard folder == .models else { return }
                    switch file.pathExtension.lowercased() {
                    case "pth" where voicesDirectory != nil:
                        let voice = file.resolvingSymlinksInPath()
                        let components = voice.pathComponents
                        if components.starts(with: voiceComponents),
                           (1...2).contains(components.count - voiceComponents.count) {
                            voices.append(voice)
                        }
                    case "nam": profiles.append(file.resolvingSymlinksInPath())
                    default: break
                    }
                }
                folders[folder] = Usage(directory: directory, bytes: bytes)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                issues[folder] = error.localizedDescription
            }
        }
        return Self(folders: folders, issues: issues, rvcVoicesDirectory: voicesDirectory,
                    rvcVoices: voices.sorted(by: pathOrder), namProfiles: profiles.sorted(by: pathOrder))
    }

    private static func isDirectory(_ url: URL, on volume: NSObject, keys: Set<URLResourceKey>) throws -> Bool {
        do {
            let values = try url.resourceValues(forKeys: keys)
            guard values.isDirectory == true, values.isSymbolicLink == false,
                  volume.isEqual(values.volumeIdentifier) else {
                throw StudioMLBridgeError.invalidSSDLocation(url.path)
            }
            return true
        } catch CocoaError.fileReadNoSuchFile {
            return false
        }
    }

    private static func scan(_ directory: URL, volume: NSObject, file: (URL) -> Void) throws -> Int64 {
        let keys: Set<URLResourceKey> = [
            .isSymbolicLinkKey, .isRegularFileKey, .volumeIdentifierKey,
            .fileResourceIdentifierKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey
        ]
        var failure: (any Error)?
        guard let entries = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: Array(keys),
                                                           errorHandler: { _, error in
            if (error as? CocoaError)?.code == .fileReadNoSuchFile { return true }
            failure = error
            return false
        }) else { throw CocoaError(.fileReadUnknown) }

        var bytes: Int64 = 0
        var countedFiles: Set<AnyHashable> = []
        for case let url as URL in entries {
            try Task.checkCancellation()
            let values: URLResourceValues
            do { values = try url.resourceValues(forKeys: keys) }
            catch CocoaError.fileReadNoSuchFile { continue }
            guard values.isSymbolicLink == false, volume.isEqual(values.volumeIdentifier) else {
                entries.skipDescendants()
                continue
            }
            guard values.isRegularFile == true else { continue }
            file(url)
            if let identifier = values.fileResourceIdentifier as? AnyHashable,
               !countedFiles.insert(identifier).inserted { continue }
            guard let allocated = values.totalFileAllocatedSize ?? values.fileAllocatedSize else {
                throw CocoaError(.fileReadUnknown, userInfo: [NSURLErrorKey: url])
            }
            bytes += Int64(allocated)
        }
        if let failure { throw failure }
        return bytes
    }

    private static func pathOrder(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.path.localizedStandardCompare(rhs.path) == .orderedAscending
    }
}
