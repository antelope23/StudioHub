import Foundation
import GRDB

public struct BeatLibrary: Sendable {
    let pool: DatabasePool

    /// Opens the catalog on an existing SSD root. The database and its WAL live together.
    public init(ssdRoot: URL) throws {
        guard ssdRoot.isFileURL,
              try ssdRoot.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
        else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        let root = ssdRoot.resolvingSymlinksInPath().standardizedFileURL
        var configuration = Configuration()
        configuration.qos = .userInitiated
        pool = try DatabasePool(path: root.appending(path: "Beats.sqlite").path, configuration: configuration)
        try Self.makeMigrator().migrate(pool)
        try Self.updateCatalogRoot(root, in: pool)
    }

    /// Upserts by path and preserves the existing children when their arguments are nil.
    @discardableResult
    public func upsert(
        _ track: BeatTrack,
        segments: [BeatSegment]? = nil,
        tags: [String]? = nil
    ) async throws -> BeatTrack {
        try await pool.write { db in
            var track = track
            track.id = try Self.track(atPath: track.path, in: db)?.id
            let id = try Self.save(&track, in: db)
            if let segments {
                try Self.replaceSegments(segments, trackID: id, in: db)
            }
            if let tags {
                try Self.replaceTags(tags, trackID: id, in: db)
            }
            return track
        }
    }

    public func track(atPath path: String) async throws -> BeatTrack? {
        try await pool.read { db in try Self.track(atPath: path, in: db) }
    }

    public func search(_ query: String, limit: Int = 100) async throws -> [BeatTrack] {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        return try await browse(search: query, limit: limit)
    }

    /// Lists visible tracks or searches FTS5, applying the filters before the result limit.
    public func browse(
        search query: String = "", keys: [String] = [], bpm: ClosedRange<Double>? = nil,
        in folder: URL? = nil, limit: Int = 100
    ) async throws -> [BeatTrack] {
        guard limit > 0 else { return [] }
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return try await pool.read { db in
            var source = "tracks"
            var order = "tracks.title COLLATE NOCASE, tracks.id"
            var filters = ["tracks.fileMissing IS NOT 1"]
            var arguments = StatementArguments()
            if !query.isEmpty {
                guard let pattern = FTS5Pattern(matchingAllPrefixesIn: query) else { return [] }
                source = "tracks_fts JOIN tracks ON tracks.id = tracks_fts.rowid"
                order = "tracks_fts.rank, tracks.id"
                filters.append("tracks_fts MATCH ?")
                arguments += [pattern]
            }
            if !keys.isEmpty {
                let placeholders = Array(repeating: "?", count: keys.count).joined(separator: ", ")
                filters.append("lower(tracks.musicalKey) IN (\(placeholders))")
                arguments += StatementArguments(keys.map { $0.lowercased() })
            }
            if let bpm {
                filters.append("tracks.bpm BETWEEN ? AND ?")
                arguments += [bpm.lowerBound, bpm.upperBound]
            }
            if let folder {
                let path = folder.standardizedFileURL.path
                let prefix = path.hasSuffix("/") ? path : path + "/"
                filters.append("substr(tracks.path, 1, length(?)) = ?")
                arguments += [prefix, prefix]
            }
            arguments += [limit]
            return try BeatTrack.fetchAll(db, sql: """
                SELECT tracks.* FROM \(source)
                WHERE \(filters.joined(separator: " AND "))
                ORDER BY \(order) LIMIT ?
                """, arguments: arguments)
        }
    }

    public func segments(for trackID: Int64) async throws -> [BeatSegment] {
        try await pool.read { db in
            let segments = try BeatSegment.fetchAll(db, sql: """
                SELECT startSeconds, endSeconds, label FROM segments
                WHERE trackID = ? ORDER BY startSeconds, id
                """, arguments: [trackID])
            return BeatSegment.coalesced(segments)
        }
    }

    public func tags(for trackID: Int64) async throws -> [String] {
        try await pool.read { db in
            try String.fetchAll(db, sql: """
                SELECT name FROM tags WHERE trackID = ? ORDER BY name COLLATE NOCASE
                """, arguments: [trackID])
        }
    }

    public func delete(trackID: Int64) async throws {
        try await pool.write { db in
            try db.execute(sql: "DELETE FROM tracks WHERE id = ?", arguments: [trackID])
        }
    }

    /// Stores the selected tempo octave without changing the detected tempo.
    @discardableResult
    public func setHalfSpeed(_ enabled: Bool, for trackID: Int64) async throws -> BeatTrack? {
        try await pool.write { db in
            guard var track = try BeatTrack.fetchOne(db, key: trackID) else { return nil }
            guard let tempo = track.tempo else { return track }
            track.detectedBPM = tempo.detectedBPM
            track.halfSpeedOverride = enabled
            track.bpm = tempo.bpm(useHalfSpeed: enabled)
            try track.update(db)
            return track
        }
    }

    func telegramOffset(for botID: Int64) async throws -> Int64 {
        // Telegram retains updates for 24 hours and can randomize IDs after a week of inactivity.
        let expiration = Date.now.timeIntervalSinceReferenceDate - 86_400
        return try await pool.read { db in
            try Int64.fetchOne(db, sql: """
                SELECT nextUpdateID FROM telegram_offsets WHERE botID = ? AND processedAt >= ?
                """, arguments: [botID, expiration]) ?? 0
        }
    }

    func saveTelegramOffset(_ offset: Int64, for botID: Int64) async throws {
        let now = Date.now.timeIntervalSinceReferenceDate
        try await pool.write { db in
            try db.execute(sql: """
                INSERT INTO telegram_offsets (botID, nextUpdateID, processedAt) VALUES (?, ?, ?)
                ON CONFLICT(botID) DO UPDATE SET nextUpdateID = excluded.nextUpdateID,
                    processedAt = excluded.processedAt
                """, arguments: [botID, offset, now])
        }
    }

    // The file is playable while its analysis waits in the background queue.
    func registerFiles(_ files: [URL]) async throws {
        guard !files.isEmpty else { return }
        let knownVersions = try await pool.read { db in
            let statement = try db.cachedStatement(sql: """
                SELECT registeredFileSize, registeredModificationTime FROM tracks WHERE path = ?
                """)
            var versions: [String: BeatFileVersion] = [:]
            for url in files {
                if let row = try Row.fetchOne(statement, arguments: [url.path]),
                   let size: Int64 = row["registeredFileSize"], let modifiedAt: Double = row["registeredModificationTime"] {
                    versions[url.path] = BeatFileVersion(size: size, modifiedAt: modifiedAt)
                }
            }
            return versions
        }
        let registrations = try files.compactMap { url -> (URL, BeatFileVersion, BeatFileMetadata?)? in
            try Task.checkCancellation()
            guard let version = try? BeatFileVersion(at: url) else { return nil }
            let metadata = knownVersions[url.path] == version ? nil : BeatFileMetadata.read(url)
            return (url, version, metadata)
        }
        try await pool.write { db in
            for (url, version, metadata) in registrations {
                if knownVersions[url.path] == version {
                    try db.execute(sql: "UPDATE tracks SET fileMissing = NULL WHERE path = ? AND fileMissing = 1",
                                   arguments: [url.path])
                    continue
                }
                guard (try? BeatFileVersion(at: url)) == version else { continue }
                try db.execute(sql: """
                    INSERT INTO tracks (path, title, registeredFileSize, registeredModificationTime,
                                        fileFormat, fileIsLossless, bitrateKbps) VALUES (?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(path) DO UPDATE SET fileMissing = NULL, registeredFileSize = excluded.registeredFileSize,
                        registeredModificationTime = excluded.registeredModificationTime,
                        fileFormat = excluded.fileFormat, fileIsLossless = excluded.fileIsLossless,
                        bitrateKbps = COALESCE(excluded.bitrateKbps,
                            CASE WHEN tracks.indexedFileSize = excluded.registeredFileSize
                                AND tracks.indexedModificationTime = excluded.registeredModificationTime
                            THEN tracks.bitrateKbps END)
                    """, arguments: [url.path, url.deletingPathExtension().lastPathComponent, version.size,
                                     version.modifiedAt, metadata?.format?.rawValue, metadata?.isLossless, metadata?.bitrateKbps])
            }
        }
    }

    func reconcileWatchedFiles(in directory: URL, present: Set<String>) async throws {
        let prefix = directory.path + "/"
        try await pool.write { db in
            let currentDirectory = URL(fileURLWithPath: directory.path, isDirectory: true)
            guard try currentDirectory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
                throw BeatFolderWatcherError.folderUnavailable(directory)
            }
            let rows = try Row.fetchAll(db, sql: """
                SELECT id, path, fileMissing FROM tracks
                WHERE substr(path, 1, length(?)) = ?
                """, arguments: [prefix, prefix])
            for row in rows {
                let path: String = row["path"]
                let wasMissing: Bool = (row["fileMissing"] as Bool?) == true
                let missing: Bool
                if present.contains(path) {
                    missing = false
                } else {
                    do {
                        let info = try FileManager.default.attributesOfItem(atPath: path)
                        missing = (info[.type] as? FileAttributeType) != .typeRegular
                    } catch CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile {
                        missing = true
                    } catch {
                        continue
                    }
                }
                if missing != wasMissing {
                    let id: Int64 = row["id"]
                    try db.execute(sql: "UPDATE tracks SET fileMissing = ? WHERE id = ?", arguments: [missing, id])
                }
            }
        }
    }

    private static func updateCatalogRoot(_ root: URL, in pool: DatabasePool) throws {
        let path = root.path
        try pool.write { db in
            let previous = try String.fetchOne(db, sql: "SELECT path FROM catalog_root WHERE id = 1")
            guard previous != path else { return }
            if let previous {
                let oldPrefix = previous.hasSuffix("/") ? previous : previous + "/"
                let newPrefix = path.hasSuffix("/") ? path : path + "/"
                // A legacy duplicate at the new path keeps its own record.
                try db.execute(sql: """
                    UPDATE OR IGNORE tracks
                    SET path = ? || substr(path, length(?) + 1)
                    WHERE substr(path, 1, length(?)) = ?
                    """, arguments: [newPrefix, oldPrefix, oldPrefix, oldPrefix])
            }
            try db.execute(sql: "INSERT OR REPLACE INTO catalog_root (id, path) VALUES (1, ?)", arguments: [path])
        }
    }

    static func track(atPath path: String, in db: Database) throws -> BeatTrack? {
        try BeatTrack.filter(Column("path") == path).fetchOne(db)
    }

    static func save(_ track: inout BeatTrack, in db: Database) throws -> Int64 {
        if let id = track.id {
            try track.update(db)
            return id
        }
        try track.insert(db)
        return db.lastInsertedRowID
    }

    static func replaceSegments(_ segments: [BeatSegment], trackID: Int64, in db: Database) throws {
        try db.execute(sql: "DELETE FROM segments WHERE trackID = ?", arguments: [trackID])
        for segment in BeatSegment.coalesced(segments) {
            try db.execute(sql: """
                INSERT INTO segments (trackID, startSeconds, endSeconds, label) VALUES (?, ?, ?, ?)
                """, arguments: [trackID, segment.startSeconds, segment.endSeconds, segment.label])
        }
    }

    private static func replaceTags(_ tags: [String], trackID: Int64, in db: Database) throws {
        try db.execute(sql: "DELETE FROM tags WHERE trackID = ?", arguments: [trackID])
        var seen: Set<String> = []
        for name in tags.map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }) {
            guard !name.isEmpty, seen.insert(name.lowercased()).inserted else { continue }
            try db.execute(sql: "INSERT INTO tags (trackID, name) VALUES (?, ?)", arguments: [trackID, name])
        }
    }
}
