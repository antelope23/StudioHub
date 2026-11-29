import Foundation
import GRDB
@testable import StudioLibrary
import Testing

@Test func migratesExistingTracksAndBackfillsFTS() async throws {
    try await withTestDirectory { root in
        let url = root.appending(path: "Beats.sqlite")
        do {
            let pool = try DatabasePool(path: url.path)
            try BeatLibrary.makeMigrator().migrate(pool, upTo: "v1_core")
            try await pool.write { db in
                try db.execute(sql: """
                    INSERT INTO tracks (id, path, title) VALUES (17, '/beats/legacy.wav', 'Legacy')
                    """)
                try db.execute(sql: "INSERT INTO tags (trackID, name) VALUES (17, 'Vinyl')")
                try db.execute(sql: """
                    INSERT INTO segments (trackID, startSeconds, endSeconds, label)
                    VALUES (17, 0, 10, 'intro')
                    """)
            }
        }

        let library = try BeatLibrary(ssdRoot: root)
        let track = try #require(try await library.search("vin").first)
        #expect(track.id == 17)
        #expect(track.bitrateKbps == nil)
        #expect(track.isClipped == nil)
        #expect(try await library.segments(for: 17) == [
            BeatSegment(startSeconds: 0, endSeconds: 10, label: "intro"),
        ])

        let reopened = try BeatLibrary(ssdRoot: root)
        #expect(try await reopened.search("legacy").map(\.id) == [17])
        #expect(FileManager.default.fileExists(atPath: url.path))
    }
}

@Test func ftsFindsUnicodePrefixesAcrossTitleArtistAndTags() async throws {
    try await withTestDirectory { root in
        let library = try BeatLibrary(ssdRoot: root)
        let track = try await library.upsert(
            BeatTrack(path: "/beats/moon.mp3", title: "Лунный свет", artist: "Beyoncé"),
            tags: ["Drill"])
        _ = try await library.upsert(BeatTrack(path: "/beats/other.wav", title: "Лунный день"))

        #expect(try await library.search("ЛУН Beyonce dri").map(\.id) == [track.id])
        #expect(try await library.search("\" \"*").isEmpty)
        #expect(try await library.search("missing").isEmpty)
    }
}

@Test func reindexingUpdatesSearchAndDeletingRemovesChildRecords() async throws {
    try await withTestDirectory { root in
        let library = try BeatLibrary(ssdRoot: root)
        let verse = BeatSegment(startSeconds: 8, endSeconds: 16, label: "verse")
        let original = try await library.upsert(
            BeatTrack(path: "/beats/take.mp3", title: "Original"),
            segments: [verse], tags: ["Trap"])
        let updated = try await library.upsert(
            BeatTrack(path: original.path, title: "Remix", bitrateKbps: 192, isClipped: true),
            tags: ["Drill", "drill", "  "])
        let id = try #require(original.id)

        #expect(updated.id == id)
        #expect(try await library.search("original").isEmpty)
        #expect(try await library.search("trap").isEmpty)
        #expect(try await library.search("rmx OR drill").isEmpty)
        #expect(try await library.search("rem drill") == [updated])
        #expect(try await library.track(atPath: original.path)?.bitrateKbps == 192)
        #expect(try await library.track(atPath: original.path)?.isClipped == true)
        #expect(try await library.segments(for: id) == [verse])
        #expect(try await library.tags(for: id) == ["Drill"])

        try await library.delete(trackID: id)
        #expect(try await library.search("drill").isEmpty)
        #expect(try await library.segments(for: id).isEmpty)
        #expect(try await library.tags(for: id).isEmpty)
    }
}
