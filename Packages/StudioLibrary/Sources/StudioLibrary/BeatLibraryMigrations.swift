import GRDB

extension BeatLibrary {
    static func makeMigrator() -> DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1_core") { db in
            try db.create(table: "tracks") { table in
                table.autoIncrementedPrimaryKey("id")
                table.column("path", .text).notNull().unique()
                table.column("title", .text).notNull()
                table.column("artist", .text)
                table.column("durationSeconds", .double)
                table.column("bpm", .double)
                table.column("musicalKey", .text)
            }
            try db.create(table: "segments") { table in
                table.autoIncrementedPrimaryKey("id")
                table.column("trackID", .integer).notNull().indexed().references("tracks", onDelete: .cascade)
                table.column("startSeconds", .double).notNull()
                table.column("endSeconds", .double).notNull()
                table.column("label", .text).notNull()
            }
            try db.create(table: "tags") { table in
                table.column("trackID", .integer).notNull().references("tracks", onDelete: .cascade)
                table.column("name", .text).notNull().collate(.nocase)
                table.primaryKey(["trackID", "name"])
            }
        }
        migrator.registerMigration("v2_track_metadata_and_search") { db in
            try db.alter(table: "tracks") { table in
                table.add(column: "bitrateKbps", .integer)
                table.add(column: "isClipped", .boolean)
                table.add(column: "tagText", .text).notNull().defaults(to: "")
            }
            // Keep the external-content FTS table in sync when tags are edited.
            let triggers = [
                ("INSERT", "new.trackID"),
                ("DELETE", "old.trackID"),
                ("UPDATE", "old.trackID, new.trackID"),
            ]
            for (operation, ids) in triggers {
                try db.execute(sql: """
                    CREATE TRIGGER tags_\(operation.lowercased()) AFTER \(operation) ON tags BEGIN
                        UPDATE tracks SET tagText = COALESCE(
                            (SELECT group_concat(name, ' ') FROM tags WHERE trackID = tracks.id), '')
                        WHERE id IN (\(ids));
                    END;
                    """)
            }
            try db.execute(sql: """
                UPDATE tracks SET tagText = COALESCE(
                    (SELECT group_concat(name, ' ') FROM tags WHERE trackID = tracks.id), '')
                """)
            try db.create(virtualTable: "tracks_fts", using: FTS5()) { table in
                table.synchronize(withTable: "tracks")
                table.column("title")
                table.column("artist")
                table.column("tagText")
            }
        }
        migrator.registerMigration("v3_indexing") { db in
            try db.alter(table: "tracks") { table in
                table.add(column: "keyStrength", .double)
                table.add(column: "analysisMode", .text)
                table.add(column: "indexedFileSize", .integer)
                table.add(column: "indexedModificationTime", .double)
            }
        }
        migrator.registerMigration("v4_tempo_and_drop") { db in
            try db.alter(table: "tracks") { table in
                table.add(column: "detectedBPM", .double)
                table.add(column: "halfTimeCandidate", .boolean)
                table.add(column: "halfSpeedOverride", .boolean)
                table.add(column: "dropSeconds", .double)
            }
            // Revisit previously indexed files to compute the new onset and sub-bass features.
            try db.execute(sql: """
                UPDATE tracks SET detectedBPM = bpm, indexedModificationTime = NULL
                WHERE analysisMode IS NOT NULL
                """)
        }
        migrator.registerMigration("v5_telegram_offsets") { db in
            try db.create(table: "telegram_offsets") { table in
                table.primaryKey("botID", .integer)
                table.column("nextUpdateID", .integer).notNull()
                table.column("processedAt", .double).notNull()
            }
        }
        migrator.registerMigration("v6_file_availability") { db in
            try db.alter(table: "tracks") { $0.add(column: "fileMissing", .boolean) }
        }
        migrator.registerMigration("v7_catalog_root") { db in
            try db.create(table: "catalog_root") { table in
                table.primaryKey("id", .integer)
                table.column("path", .text).notNull()
            }
        }
        migrator.registerMigration("v8_beat_preview") { db in
            try db.alter(table: "tracks") { table in
                table.add(column: "registeredFileSize", .integer)
                table.add(column: "registeredModificationTime", .double)
                table.add(column: "fileFormat", .text)
                table.add(column: "fileIsLossless", .boolean)
            }
            try db.create(table: "beat_preview") { table in
                table.primaryKey("trackID", .integer).references("tracks", onDelete: .cascade)
                table.column("fileSize", .integer).notNull()
                table.column("modifiedAt", .double).notNull()
                table.column("integratedLUFS", .double)
                table.column("truePeakDBTP", .double)
            }
        }
        return migrator
    }
}
