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
        pool = try DatabasePool(path: ssdRoot.appending(path: "Beats.sqlite").path)
        try Self.makeMigrator().migrate(pool)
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
        guard limit > 0, let pattern = FTS5Pattern(matchingAllPrefixesIn: query) else {
            return []
        }
        return try await pool.read { db in
            try BeatTrack.fetchAll(db, sql: """
                SELECT tracks.*
                FROM tracks_fts JOIN tracks ON tracks.id = tracks_fts.rowid
                WHERE tracks_fts MATCH ? AND tracks.fileMissing IS NOT 1
                ORDER BY tracks_fts.rank, tracks.id
                LIMIT ?
                """, arguments: [pattern, limit])
        }
    }

    public func segments(for trackID: Int64) async throws -> [BeatSegment] {
        try await pool.read { db in
            try BeatSegment.fetchAll(db, sql: """
                SELECT startSeconds, endSeconds, label FROM segments
                WHERE trackID = ? ORDER BY startSeconds, id
                """, arguments: [trackID])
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

    /// Applies the Beat Finder's ½× control to a half-time candidate.
    @discardableResult
    public func setHalfSpeed(_ enabled: Bool, for trackID: Int64) async throws -> BeatTrack? {
        try await pool.write { db in
            guard var track = try BeatTrack.fetchOne(db, key: trackID) else { return nil }
            guard let tempo = track.tempo, tempo.isHalfTimeCandidate else { return track }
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

    func reconcileWatchedFiles(in directory: URL, present: Set<String>) async throws {
        let prefix = directory.path + "/"
        try await pool.write { db in
            let currentDirectory = URL(fileURLWithPath: directory.path, isDirectory: true)
            guard try currentDirectory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
                throw BeatFolderWatcherError.folderUnavailable(directory)
            }
            let rows = try Row.fetchAll(db, sql: """
                SELECT id, path, fileMissing FROM tracks
                WHERE analysisMode IS NOT NULL AND substr(path, 1, length(?)) = ?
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
        for segment in segments {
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
