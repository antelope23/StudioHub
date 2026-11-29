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

@Test func beatFinderAppliesKeyTempoAndFolderFiltersBeforeLimitingFTSResults() async throws {
    try await withTestDirectory { root in
        let library = try BeatLibrary(ssdRoot: root)
        let folder = root.appending(path: "Camp Beats", directoryHint: .isDirectory)
        let matching = try await library.upsert(BeatTrack(path: folder.appending(path: "beat.wav").path,
            title: "Matching Beat", bpm: 142, musicalKey: "Db minor"))
        _ = try await library.upsert(BeatTrack(path: folder.appending(path: "slow.wav").path,
            title: "Beat", bpm: 80, musicalKey: "C# minor"))
        _ = try await library.upsert(BeatTrack(path: folder.appending(path: "major.wav").path,
            title: "Beat", bpm: 142, musicalKey: "C# major"))
        _ = try await library.upsert(BeatTrack(path: folder.path + " Backup/beat.wav",
            title: "Beat", bpm: 142, musicalKey: "Db minor"))

        #expect(try await library.browse(search: "bea", keys: ["C# minor", "Db minor"],
                                        bpm: 140...150, in: folder, limit: 1) == [matching])
        #expect(try await library.browse(in: folder).count == 3)
        #expect(try await library.browse(search: "*", in: folder).isEmpty)
    }
}

@Test func reopeningAtANewMountPathKeepsTrackIdentityAndTempo() async throws {
    try await withTestDirectory { root in
        let original = root.appending(path: "Old Mount")
        let relocated = root.appending(path: "New Mount")
        try FileManager.default.createDirectory(at: original, withIntermediateDirectories: false)
        let segment = BeatSegment(startSeconds: 2, endSeconds: 6, label: "chorus")
        let id: Int64
        do {
            let library = try BeatLibrary(ssdRoot: original)
            var beat = BeatTrack(path: original.appending(path: "Beats/Take.wav").path,
                                 title: "Take", bpm: 72, musicalKey: "F minor")
            beat.halfTimeCandidate = true
            beat.halfSpeedOverride = true
            beat.detectedBPM = 72
            let stored = try await library.upsert(beat, segments: [segment], tags: ["Camp"])
            id = try #require(stored.id)
        }
        try FileManager.default.moveItem(at: original, to: relocated)
        let library = try BeatLibrary(ssdRoot: relocated)
        let tracks = try await library.browse(search: "Camp", in: relocated.appending(path: "Beats"))
        let track = try #require(tracks.first)
        #expect(tracks.count == 1)
        #expect(track.id == id)
        #expect(track.usesHalfSpeed && track.bpm == 72)
        #expect(track.path == relocated.appending(path: "Beats/Take.wav").path)
        #expect(try await library.segments(for: id) == [segment])
    }
}
