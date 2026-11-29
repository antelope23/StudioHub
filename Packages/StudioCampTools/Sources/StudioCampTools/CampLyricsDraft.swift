import CryptoKit
import Foundation

public struct CampLyricsProject: Hashable, Sendable {
    public let folder: URL
    public let title: String
    public let beatID: String?
    public let beatTitle: String?

    /// Pass a stable beat ID to keep separate drafts for beats in the same project folder.
    public init(folder: URL, title: String, beatID: String? = nil, beatTitle: String? = nil) {
        self.folder = folder.standardizedFileURL
        self.title = title
        self.beatID = beatID
        self.beatTitle = beatTitle
    }

    fileprivate var lyricsFile: URL {
        if let beatID, !beatID.isEmpty {
            let digest = SHA256.hash(data: Data(beatID.utf8)).map { String(format: "%02x", $0) }.joined()
            return folder.appending(path: "CampLyrics-\(digest).json")
        }
        return folder.appending(path: "CampLyrics.json")
    }
}

struct CampLyricsDraft: Codable, Equatable, Sendable {
    let text: String
    let punchInLine: Int?

    init(text: String = "", punchInLine: Int? = nil) {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let lineCount = normalized.components(separatedBy: "\n").count
        self.text = normalized
        self.punchInLine = punchInLine.flatMap { (0..<lineCount).contains($0) && !normalized.isEmpty ? $0 : nil }
    }

    var lines: [String] {
        text.isEmpty ? [] : text.components(separatedBy: "\n")
    }

    static func load(for project: CampLyricsProject) throws -> Self {
        guard project.folder.isFileURL,
              (try? project.folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            throw CampLyricsError.projectFolderUnavailable
        }
        do {
            let data = try Data(contentsOf: project.lyricsFile)
            let draft = try JSONDecoder().decode(Self.self, from: data)
            return Self(text: draft.text, punchInLine: draft.punchInLine)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return Self()
        }
    }

    func save(for project: CampLyricsProject) throws {
        try JSONEncoder().encode(self).write(to: project.lyricsFile, options: .atomic)
    }
}
