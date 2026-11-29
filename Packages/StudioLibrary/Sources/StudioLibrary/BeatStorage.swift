import CryptoKit
import Foundation

struct BeatStorage: Sendable {
    let root: URL
    private let beatsDirectory: URL?

    init(root: URL, beatsDirectory: URL? = nil) {
        self.root = root.standardizedFileURL.resolvingSymlinksInPath()
        self.beatsDirectory = beatsDirectory?.standardizedFileURL
    }

    func prepareBeatsDirectory() throws -> URL {
        let beats = beatsDirectory ?? root.appending(path: "Beats", directoryHint: .isDirectory)
        try prepareDirectory(beats, createParents: false)
        guard try beats.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString ==
            root.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        return beats
    }

    func desktopImportDirectory(source: URL, beats: URL) -> URL {
        let digest = SHA256.hash(data: Data(source.path.utf8)).prefix(8)
        let folder = digest.map { String(format: "%02x", $0) }.joined()
        return beats.appending(path: "Telegram Desktop").appending(path: folder)
    }

    func importDesktopFile(
        _ file: URL, relativePath: String, version: BeatFileVersion, into directory: URL
    ) throws -> URL? {
        let preferred = directory.appending(path: relativePath)
        let (target, existing) = try availableDestination(preferred) { candidate, stamp in
            stamp == version || (stamp.size == version.size &&
                FileManager.default.contentsEqual(atPath: candidate.path, andPath: file.path))
        }
        if existing { return target }
        let parent = target.deletingLastPathComponent()
        try prepareDirectory(parent, createParents: true)
        let staging = parent.appending(path: ".\(UUID().uuidString).part")
        defer { try? FileManager.default.removeItem(at: staging) }
        try FileManager.default.copyItem(at: file, to: staging)
        try Task.checkCancellation()
        guard (try? BeatFileVersion(at: file)) == version else { return nil }
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceReferenceDate: version.modifiedAt)], ofItemAtPath: staging.path)

        try FileManager.default.moveItem(at: staging, to: target)
        return target
    }

    /// Reuses a matching copy or reserves a filename without replacing any existing audio.
    func availableDestination(
        _ preferred: URL, matches: (URL, BeatFileVersion) -> Bool
    ) throws -> (url: URL, existing: Bool) {
        let parent = preferred.deletingLastPathComponent()
        let stem = preferred.deletingPathExtension().lastPathComponent
        let shortened = String(decoding: stem.utf8.prefix(200), as: UTF8.self)
        var candidate = preferred
        var suffix = 2
        while true {
            try checkPath(candidate)
            if !FileManager.default.fileExists(atPath: candidate.path) {
                return (candidate, false)
            }
            if let version = try? BeatFileVersion(at: candidate), matches(candidate, version) {
                return (candidate, true)
            }
            candidate = parent.appending(component: "\(shortened) (\(suffix))")
                .appendingPathExtension(preferred.pathExtension)
            suffix += 1
        }
    }

    func checkPath(_ url: URL) throws {
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        guard url.isFileURL, url.standardizedFileURL.path.hasPrefix(prefix),
              url.resolvingSymlinksInPath().path == url.standardizedFileURL.path
        else { throw CocoaError(.fileWriteInvalidFileName) }
    }

    private func prepareDirectory(_ url: URL, createParents: Bool) throws {
        try checkPath(url)
        guard try root.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: createParents)
        } catch CocoaError.fileWriteFileExists {
            guard try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
                throw CocoaError(.fileWriteFileExists)
            }
        }
    }
}
