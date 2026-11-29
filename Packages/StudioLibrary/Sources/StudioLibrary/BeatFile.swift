import Foundation

struct BeatFileVersion: Equatable, Sendable {
    let size: Int64
    let modifiedAt: Double

    init(at url: URL) throws {
        // A new URL avoids any metadata cached by a previous stat or directory enumeration.
        let file = URL(fileURLWithPath: url.path)
        let values = try file.resourceValues(forKeys: [
            .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey,
        ])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, let modifiedAt = values.contentModificationDate
        else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        self.size = Int64(size)
        self.modifiedAt = modifiedAt.timeIntervalSinceReferenceDate
    }
}
