import Foundation
import GRDB
import StudioMLBridge
import ImageIO
import UniformTypeIdentifiers

public enum SessionPassportStoreError: LocalizedError, Equatable {
    case ssdUnavailable
    case projectFolderUnavailable
    case emptyTrackTitle
    case invalidBPM
    case invalidSampleRate
    case invalidPNG
    case exportLocationOccupied
    case alreadySaved
    case restoreFailed(String)

    public var errorDescription: String? {
        switch self {
        case .ssdUnavailable: "The StudioHub SSD is unavailable. Connect it and try again."
        case .projectFolderUnavailable: "The project folder is unavailable. Choose an existing project folder."
        case .emptyTrackTitle: "Enter a track title."
        case .invalidBPM: "Enter a tempo greater than zero in BPM."
        case .invalidSampleRate: "Enter a sample rate greater than zero in Hz."
        case .invalidPNG: "The screenshot is unreadable. Capture the window again."
        case .exportLocationOccupied: "A file or folder conflicts with the SessionPassport export in this project."
        case .alreadySaved: "This passport is already saved."
        case .restoreFailed(let path): "The previous passport export could not be restored. Its backup is at \(path)."
        }
    }
}

/// Keeps the newest export in each project and an immutable history on the StudioHub SSD.
public actor SessionPassportStore {
    // Independent views can open the same project. Keep rollback serialized after SQLite releases its write lock.
    private static let exportLock = NSLock()
    private let ssdRoot: URL

    public init(ssdRoot: URL) {
        self.ssdRoot = ssdRoot.standardizedFileURL
    }

    /// Exports to the existing folder in projectFolderPath. Use a new UUID for each take.
    @discardableResult
    public func save(_ passport: SessionPassport, assets: SessionPassportAssets = .init()) throws -> SessionPassport {
        try Task.checkCancellation()
        let title = Self.searchableTitle(passport.trackTitle)
        guard !title.isEmpty else { throw SessionPassportStoreError.emptyTrackTitle }
        if let bpm = passport.bpm, !bpm.isFinite || bpm <= 0 { throw SessionPassportStoreError.invalidBPM }
        if let rate = passport.sampleRate, !rate.isFinite || rate <= 0 { throw SessionPassportStoreError.invalidSampleRate }
        let project = URL(filePath: passport.projectFolderPath, directoryHint: .isDirectory).standardizedFileURL
        guard passport.projectFolderPath.hasPrefix("/"), Self.isDirectory(project) else {
            throw SessionPassportStoreError.projectFolderUnavailable
        }
        let temp = ssdRoot.appending(path: "tmp", directoryHint: .isDirectory)
        var relationship = FileManager.URLRelationship.other
        try? FileManager.default.getRelationship(&relationship, ofDirectoryAt: temp, toItemAt: project)
        let lease = relationship == .other ? nil : try SSDWorkspaceLease(root: ssdRoot)
        defer { withExtendedLifetime(lease) {} }
        if let png = assets.screenshotPNG {
            guard let source = CGImageSourceCreateWithData(png as CFData, nil),
                  CGImageSourceGetType(source) as String? == UTType.png.identifier,
                  CGImageSourceGetStatus(source) == .statusComplete else {
                throw SessionPassportStoreError.invalidPNG
            }
        }

        let lyrics = assets.lyricsText.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        let savedAssets = SessionPassportAssets(screenshotPNG: assets.screenshotPNG, lyricsText: lyrics)
        var saved = passport
        saved.screenshotFilename = savedAssets.screenshotPNG.map { _ in SessionPassportExport.screenshotName }
        saved.linkedLyricsFilename = savedAssets.lyricsText.map { _ in SessionPassportExport.lyricsName }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let manifest = try encoder.encode(saved)
        let export = SessionPassportExport(projectFolder: project)

        let index = try openIndex()
        try Self.exportLock.withLock {
            try index.writeWithoutTransaction { db in
                var replacedExisting: Bool?
                do {
                    try db.inTransaction(.immediate) {
                        try db.execute(sql: """
                            INSERT INTO session_passports (id, normalizedTitle, createdAt, manifest)
                            VALUES (?, ?, ?, ?) ON CONFLICT(id) DO NOTHING
                            """, arguments: [saved.id.uuidString, title, saved.createdAt.timeIntervalSinceReferenceDate, manifest])
                        guard db.changesCount == 1 else { throw SessionPassportStoreError.alreadySaved }
                        try db.execute(sql: """
                            INSERT INTO session_passport_assets (passportID, screenshotPNG, lyricsText) VALUES (?, ?, ?)
                            """, arguments: [saved.id.uuidString, savedAssets.screenshotPNG, savedAssets.lyricsText])
                        replacedExisting = try export.publish(saved, manifest: manifest, assets: savedAssets)
                        return .commit
                    }
                } catch {
                    if let replacedExisting { try export.restorePreviousExport(replacedExisting: replacedExisting) }
                    throw error
                }
                if replacedExisting == true { export.removeBackup() }
            }
        }
        return saved
    }

    /// Searches literal title substrings, case- and accent-insensitively. An empty query lists recent takes.
    public func search(_ query: String = "", limit: Int = 100, offset: Int = 0) throws -> [SessionPassport] {
        guard limit > 0, offset >= 0 else { return [] }
        try Task.checkCancellation()
        let title = Self.searchableTitle(query)
        return try openIndex().read { db in
            let source: String
            var arguments: StatementArguments = []
            if title.isEmpty {
                source = "session_passports AS passport"
            } else if title.unicodeScalars.count < 3 {
                // SQLite's trigram index cannot match one- or two-character queries.
                source = "session_passports AS passport WHERE instr(passport.normalizedTitle, ?) > 0"
                arguments += [title]
            } else {
                source = """
                    session_passport_titles JOIN session_passports AS passport ON session_passport_titles.rowid = passport.rowid
                    WHERE session_passport_titles MATCH ?
                    """
                let phrase = title.replacingOccurrences(of: "\"", with: "\"\"")
                arguments += ["\"\(phrase)\""]
            }
            arguments += [limit, offset]
            let manifests = try Data.fetchAll(db, sql: """
                SELECT passport.manifest FROM \(source)
                ORDER BY passport.createdAt DESC, passport.id DESC LIMIT ? OFFSET ?
                """, arguments: arguments)
            let decoder = JSONDecoder()
            return try manifests.map { try decoder.decode(SessionPassport.self, from: $0) }
        }
    }

    /// Loads the assets of a historical take independently of the project directory.
    public func assets(for passportID: UUID) throws -> SessionPassportAssets? {
        try Task.checkCancellation()
        return try openIndex().read { db in
            let row = try Row.fetchOne(db, sql: """
                SELECT screenshotPNG, lyricsText FROM session_passport_assets WHERE passportID = ?
                """, arguments: [passportID.uuidString])
            return row.map { SessionPassportAssets(screenshotPNG: $0["screenshotPNG"], lyricsText: $0["lyricsText"]) }
        }
    }

    func captureAndSave(
        _ passport: SessionPassport, window: SessionPassportWindow?, lyricsText: String?,
        using service: any SessionPassportWindowCapturing
    ) async throws -> SessionPassport {
        let png: Data?
        if let window {
            png = try await service.capturePNG(of: window)
        } else {
            png = nil
        }
        return try save(passport, assets: SessionPassportAssets(screenshotPNG: png, lyricsText: lyricsText))
    }

    private func openIndex() throws -> DatabaseQueue {
        guard Self.isDirectory(ssdRoot) else { throw SessionPassportStoreError.ssdUnavailable }
        // Reopen against the current mount on each operation, including after a disconnect.
        var configuration = Configuration()
        configuration.qos = .userInitiated
        configuration.busyMode = .timeout(5)
        let index = try DatabaseQueue(path: ssdRoot.appending(path: "SessionPassports.sqlite").path,
                                      configuration: configuration)
        var migrator = DatabaseMigrator()
        migrator.registerMigration("sessionPassports") { db in
            try db.execute(sql: """
                CREATE TABLE session_passports (
                    rowid INTEGER PRIMARY KEY,
                    id TEXT NOT NULL UNIQUE,
                    normalizedTitle TEXT NOT NULL,
                    createdAt REAL NOT NULL,
                    manifest BLOB NOT NULL
                );
                CREATE INDEX session_passports_recency ON session_passports (createdAt DESC, id DESC);
                CREATE TABLE session_passport_assets (
                    passportID TEXT NOT NULL PRIMARY KEY REFERENCES session_passports (id),
                    screenshotPNG BLOB,
                    lyricsText TEXT
                );
                """)
            try db.create(virtualTable: "session_passport_titles", using: FTS5()) { table in
                table.column("normalizedTitle")
                table.tokenizer = FTS5TokenizerDescriptor(components: ["trigram"])
                table.synchronize(withTable: "session_passports")
            }
        }
        if (try? index.read(migrator.hasCompletedMigrations)) != true {
            do {
                try migrator.migrate(index)
            } catch {
                // Another connection can finish the initial migration while this one waits for SQLite.
                guard (try? index.read(migrator.hasCompletedMigrations)) == true else { throw error }
            }
        }
        return index
    }

    private static func isDirectory(_ url: URL) -> Bool {
        url.isFileURL && (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    }

    private static func searchableTitle(_ title: String) -> String {
        title.replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .precomposedStringWithCanonicalMapping
    }
}
