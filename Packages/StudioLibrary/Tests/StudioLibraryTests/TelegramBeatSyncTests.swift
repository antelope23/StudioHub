import Foundation
@testable import StudioLibrary
import Testing

@Test func parsesOnlyEligibleMP3PostsFromTheConfiguredChannel() throws {
    let data = Data(
        #"""
        {"ok":true,"result":[
          {"update_id":31,"channel_post":{"message_id":1,"chat":{"id":-1000000000123,"type":"channel"},
            "audio":{"file_id":"track-a","file_unique_id":"a","mime_type":"audio/mpeg","file_size":20971520}}},
          {"update_id":32,"channel_post":{"message_id":2,"chat":{"id":-1000000000123,"type":"channel"},
            "document":{"file_id":"track-b","file_unique_id":"b","file_name":"808.MP3","mime_type":"application/octet-stream"}}},
          {"update_id":33,"channel_post":{"message_id":3,"chat":{"id":-1000000000123,"type":"channel"},
            "audio":{"file_id":"oversize","file_unique_id":"c","file_name":"huge.mp3","file_size":20971521}}},
          {"update_id":34,"channel_post":{"message_id":4,"chat":{"id":-1000000000123,"type":"channel"},
            "document":{"file_id":"wav","file_unique_id":"d","file_name":"export.wav","mime_type":"audio/wav"}}},
          {"update_id":35,"channel_post":{"message_id":5,"chat":{"id":-1000000000999,"type":"channel"},
            "audio":{"file_id":"other","file_unique_id":"e","file_name":"other.mp3"}}},
          {"update_id":36,"message":{"message_id":6,"chat":{"id":-1000000000123,"type":"channel"},
            "audio":{"file_id":"direct","file_unique_id":"f","file_name":"direct.mp3"}}},
          {"update_id":37,"edited_channel_post":{"message_id":1,"chat":{"id":-1000000000123,"type":"channel"}}},
          {"update_id":38,"channel_post":{"message_id":8,"chat":{"id":-1000000000123,"type":"channel"},"text":"no audio"}}
        ]}
        """#.utf8)

    let updates = try TelegramResponse<[TelegramBeatUpdate]>.result(from: data, status: 200)
    #expect(updates.map(\.id) == [31, 32, 33, 34, 35, 36, 37, 38])
    let posts = updates.compactMap { $0.beat(in: -1_000_000_000_123) }
    #expect(posts.map(\.fileID) == ["track-a", "track-b"])
    #expect(posts.map(\.messageID) == [1, 2])
    #expect(posts.first?.size == 20_971_520)
    #expect(posts.last?.fileName == "808.MP3")
}

@Test func telegramRateLimitKeepsTheRetryInterval() {
    let data = Data(#"{"ok":false,"error_code":429,"parameters":{"retry_after":12}}"#.utf8)
    #expect(throws: TelegramBeatSyncError.requestFailed(code: 429, retryAfter: 12)) {
        try TelegramResponse<[TelegramBeatUpdate]>.result(from: data, status: 429)
    }
}

@Test(.timeLimit(.minutes(1)), arguments: ["Beats", "Camp Library"])
func syncResumesAtTheFailedPostAfterRestart(folder: String) async throws {
    try await withTestDirectory { root in
        let library = try BeatLibrary(ssdRoot: root)
        let indexer = BeatIndexer(library: library, analyzer: IngestFixtureAnalyzer())
        await indexer.setRecordingActive(true)
        let api = try FixtureTelegramRemote()
        let beats = root.appending(path: folder)
        try FileManager.default.createDirectory(at: beats, withIntermediateDirectories: false)
        let incomplete = beats.appending(path: "First [-100123-1].mp3")
        try Data([9]).write(to: incomplete)
        let alreadyDownloaded = beats.appending(path: "Second [-100123-2].mp3")
        try Data([1, 2, 3]).write(to: alreadyDownloaded)
        func sync(_ library: BeatLibrary) -> TelegramBeatSync {
            TelegramBeatSync(
                ssdRoot: root, channelID: -100_123, library: library, indexer: indexer,
                mode: .balanced, beatsDirectory: folder == "Beats" ? nil : beats,
                remote: api, credential: { try TelegramBotCredential("7:fixture") })
        }
        await #expect(throws: TelegramBeatSyncError.transportFailure) {
            try await sync(library).syncOnce()
        }
        let afterFailure = try FileManager.default.contentsOfDirectory(atPath: beats.path)
        #expect(afterFailure.count == 3)
        let firstCopies = afterFailure.filter { $0.hasPrefix("First ") && $0.hasSuffix(".mp3") }
        #expect(firstCopies.count == 2)
        #expect(try Data(contentsOf: incomplete) == Data([9]))
        let completed = try #require(firstCopies.first { $0 != incomplete.lastPathComponent })
        #expect(try Data(contentsOf: beats.appending(path: completed)) == Data([1, 2, 3]))

        let reopened = try BeatLibrary(ssdRoot: root)
        #expect(try await sync(reopened).syncOnce() == 1)
        #expect(try await sync(reopened).syncOnce() == 0)
        let afterRetry = try FileManager.default.contentsOfDirectory(atPath: beats.path).sorted()
        #expect(afterRetry.count == 3)
        #expect(afterRetry.last?.hasPrefix("Second ") == true)
        #expect(afterRetry.allSatisfy { $0.hasSuffix(".mp3") })
        #expect(await api.requestedOffsets == [0, 101, 102])
    }
}

@Test(.timeLimit(.minutes(1)), arguments: ["Beats", "Camp Library"])
func folderWatcherImportsInitialExportAndIndexesNewBeats(folder: String) async throws {
    try await withTestDirectory { root in
        let downloads = root.appending(path: "Desktop Export")
        let album = downloads.appending(path: "Camp 1")
        try FileManager.default.createDirectory(at: album, withIntermediateDirectories: true)
        let export = album.appending(path: "Existing.WAV")
        try Data([1, 2, 3]).write(to: export)

        let library = try BeatLibrary(ssdRoot: root)
        let (events, continuation) = AsyncStream.makeStream(of: BeatIndexEvent.self)
        defer { continuation.finish() }
        let indexer = BeatIndexer(library: library, analyzer: IngestFixtureAnalyzer()) {
            continuation.yield($0)
        }
        await indexer.setRecordingActive(true)
        let beats = root.appending(path: folder)
        let watcher = BeatFolderWatcher(ssdRoot: root, telegramDownloads: downloads, indexer: indexer,
                                       beatsDirectory: folder == "Beats" ? nil : beats, settleTime: .milliseconds(100))
        let task = Task {
            do {
                try await watcher.run()
            } catch is CancellationError {
                return
            } catch {
                continuation.yield(.failed(downloads, error))
            }
        }
        defer { task.cancel() }
        let deadline = ContinuousClock.now + .seconds(4)
        var provisional = try await library.search("existing").first
        while provisional == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
            provisional = try await library.search("existing").first
        }
        let visible = try #require(provisional, "The WAV is available before background analysis")
        #expect(visible.analysisMode == nil)
        await indexer.setRecordingActive(false)
        var iterator = events.makeAsyncIterator()
        let first = try #require(await iterator.next())
        guard case let .indexed(track) = first else {
            Issue.record("Initial import failed: \(first)")
            return
        }
        let copy = URL(fileURLWithPath: track.path)
        #expect(track.id == visible.id)
        #expect(copy.path.hasPrefix(beats.path + "/"))
        #expect(copy.lastPathComponent == "Existing.WAV")
        #expect(try Data(contentsOf: copy) == Data([1, 2, 3]))
        #expect(try Data(contentsOf: export) == Data([1, 2, 3]))

        let incoming = beats.appending(path: "New.mp3")
        try Data([7]).write(to: incoming, options: .atomic)
        let second = try #require(await iterator.next())
        guard case let .indexed(newTrack) = second else {
            Issue.record("Indexing a new file failed: \(second)")
            return
        }
        #expect(newTrack.path == incoming.path)

        let renamed = beats.appending(path: "Renamed.mp3")
        try FileManager.default.moveItem(at: incoming, to: renamed)
        let third = try #require(await iterator.next())
        guard case let .indexed(renamedTrack) = third else {
            Issue.record("Indexing the renamed file failed: \(third)")
            return
        }
        #expect(renamedTrack.path == renamed.path)
        #expect(try await library.search("new").isEmpty)

        task.cancel()
        await task.value
    }
}

@Test func reimportKeepsAnIndependentlyEditedSSDCopy() async throws {
    try await withTestDirectory { root in
        let storage = BeatStorage(root: root)
        let source = root.appending(path: "source")
        let sourceFile = source.appending(path: "Camp.wav")
        let data = Data([1, 2, 3])
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        try data.write(to: sourceFile)
        let beats = try storage.prepareBeatsDirectory()
        let imports = storage.desktopImportDirectory(source: source, beats: beats)
        let version = try BeatFileVersion(at: sourceFile)
        let original = try #require(try storage.importDesktopFile(
            sourceFile, relativePath: "Camp.wav", version: version, into: imports))

        let edited = Data([9, 8, 7, 6])
        try edited.write(to: original, options: .atomic)
        let recovered = try #require(try storage.importDesktopFile(
            sourceFile, relativePath: "Camp.wav", version: version, into: imports))
        #expect(original != recovered)
        #expect(try Data(contentsOf: original) == edited)
        #expect(try Data(contentsOf: recovered) == data)
        #expect(try storage.importDesktopFile(
            sourceFile, relativePath: "Camp.wav", version: version, into: imports) == recovered)
    }
}

private struct IngestFixtureAnalyzer: BeatAnalyzing {
    func analyze(_ url: URL, mode: BeatAnalysisMode) async throws -> BeatAnalysis {
        BeatAnalysis(
            structure: BeatStructure(bpm: 140, beats: [], downbeats: [], segments: []),
            audio: BeatAudioAnalysis(
                durationSeconds: 3, musicalKey: nil, keyStrength: nil, bitrateKbps: nil, isClipped: false))
    }
}

private actor FixtureTelegramRemote: TelegramBeatRemote {
    private let updates: [TelegramBeatUpdate]
    private var failSecondDownload = true
    private(set) var requestedOffsets: [Int64] = []

    init() throws {
        let data = Data(
            #"""
            {"ok":true,"result":[
              {"update_id":100,"channel_post":{"message_id":1,"chat":{"id":-100123,"type":"channel"},
                "audio":{"file_id":"first","file_name":"First.mp3","file_size":3}}},
              {"update_id":101,"channel_post":{"message_id":2,"chat":{"id":-100123,"type":"channel"},
                "audio":{"file_id":"second","file_name":"Second.mp3"}}}
            ]}
            """#.utf8)
        updates = try TelegramResponse<[TelegramBeatUpdate]>.result(from: data, status: 200)
    }

    func getUpdates(
        credential: TelegramBotCredential, offset: Int64, timeout: Int
    ) async throws -> [TelegramBeatUpdate] {
        requestedOffsets.append(offset)
        return updates.filter { $0.id >= offset }
    }

    func getFile(credential: TelegramBotCredential, fileID: String) async throws -> TelegramRemoteFile {
        TelegramRemoteFile(path: "music/\(fileID).mp3", size: fileID == "first" ? 3 : nil)
    }

    func download(credential: TelegramBotCredential, path: String, to url: URL) async throws {
        if path == "music/second.mp3", failSecondDownload {
            failSecondDownload = false
            try Data([1]).write(to: url)
            throw TelegramBeatSyncError.transportFailure
        }
        try Data([1, 2, 3]).write(to: url)
    }
}
