import Foundation

public enum TelegramBeatSyncStatus: Sendable {
    case listening
    case downloaded(Int)
    case retrying
}

/// Maintains one Bot API polling session for a configured private channel.
public actor TelegramBeatSync {
    private let storage: BeatStorage
    private let channelID: Int64
    private let library: BeatLibrary
    private let indexer: BeatIndexer
    private let mode: BeatAnalysisMode
    private let remote: any TelegramBeatRemote
    private let loadCredential: @Sendable () throws -> TelegramBotCredential
    private var running = false

    public init(
        ssdRoot: URL, channelID: Int64, library: BeatLibrary, indexer: BeatIndexer,
        tokenStore: TelegramBotTokenStore = .init(), mode: BeatAnalysisMode = .balanced, beatsDirectory: URL? = nil
    ) {
        self.init(
            ssdRoot: ssdRoot, channelID: channelID, library: library, indexer: indexer,
            mode: mode, beatsDirectory: beatsDirectory, remote: TelegramBeatAPI(), credential: { try tokenStore.credential() })
    }

    init(
        ssdRoot: URL, channelID: Int64, library: BeatLibrary, indexer: BeatIndexer, mode: BeatAnalysisMode,
        beatsDirectory: URL? = nil, remote: any TelegramBeatRemote,
        credential: @escaping @Sendable () throws -> TelegramBotCredential
    ) {
        storage = BeatStorage(root: ssdRoot, beatsDirectory: beatsDirectory)
        self.channelID = channelID
        self.library = library
        self.indexer = indexer
        self.mode = mode
        self.remote = remote
        loadCredential = credential
    }

    /// Processes one page and returns the number of files handed to the indexer.
    public func syncOnce() async throws -> Int {
        try await synchronize(continuously: false, onStatus: { _ in })
    }

    /// Long polls until cancelled. Transient network and server failures are retried.
    public func run(onStatus: @escaping @Sendable (TelegramBeatSyncStatus) -> Void = { _ in }) async throws {
        _ = try await synchronize(continuously: true, onStatus: onStatus)
    }

    private func synchronize(
        continuously: Bool, onStatus: @escaping @Sendable (TelegramBeatSyncStatus) -> Void
    ) async throws -> Int {
        guard !running else { throw TelegramBeatSyncError.alreadyRunning }
        guard channelID < 0 else { throw TelegramBeatSyncError.invalidChannel }
        running = true
        defer { running = false }
        let credential = try loadCredential()
        return try await whileSSDIsMounted(root: storage.root) {
            let beats = try self.storage.prepareBeatsDirectory()
            onStatus(.listening)
            while true {
                try Task.checkCancellation()
                do {
                    let count = try await self.poll(credential: credential, beats: beats, timeout: continuously ? 25 : 0)
                    if !continuously { return count }
                    onStatus(count == 0 ? .listening : .downloaded(count))
                } catch let error as TelegramBeatSyncError {
                    guard continuously, let delay = error.retryDelay else { throw error }
                    onStatus(.retrying)
                    try await Task.sleep(for: delay)
                }
            }
        }
    }

    private func poll(credential: TelegramBotCredential, beats: URL, timeout: Int) async throws -> Int {
        var offset = try await library.telegramOffset(for: credential.id)
        let updates = try await remote.getUpdates(credential: credential, offset: offset, timeout: timeout)
        var downloaded = 0
        for update in updates.sorted(by: { $0.id < $1.id }) where update.id >= offset {
            try Task.checkCancellation()
            guard update.id < Int64.max else { throw TelegramBeatSyncError.invalidResponse }
            if let beat = update.beat(in: channelID) {
                do {
                    let file = try await download(beat, credential: credential, into: beats)
                    try await library.registerFiles([file])
                    await indexer.enqueue([file], mode: mode)
                    downloaded += 1
                } catch TelegramBeatSyncError.fileTooLarge {
                    // Keep large files on the Telegram Desktop import path.
                }
            }
            offset = update.id + 1
            // The next getUpdates request will acknowledge this ID to Telegram.
            try await library.saveTelegramOffset(offset, for: credential.id)
        }
        return downloaded
    }

    private func download(_ beat: TelegramBeatFile, credential: TelegramBotCredential, into beats: URL) async throws -> URL {
        let preferred = beats.appending(component: beat.destinationName(channelID: channelID))
        if let size = beat.size {
            let candidate = try storage.availableDestination(preferred) { _, version in version.size == size }
            if candidate.existing { return candidate.url }
        }

        let file = try await remote.getFile(credential: credential, fileID: beat.fileID)
        if let size = file.size, size > TelegramBeatFile.maximumSize {
            throw TelegramBeatSyncError.fileTooLarge
        }
        guard let path = file.path, !path.isEmpty else { throw TelegramBeatSyncError.invalidResponse }
        let expectedSize = file.size ?? beat.size
        if let size = expectedSize, beat.size != size {
            let candidate = try storage.availableDestination(preferred) { _, version in version.size == size }
            if candidate.existing { return candidate.url }
        }
        let staging = beats.appending(path: ".\(UUID().uuidString).part")
        defer { try? FileManager.default.removeItem(at: staging) }
        try await remote.download(credential: credential, path: path, to: staging)
        try Task.checkCancellation()
        let size = try BeatFileVersion(at: staging).size
        guard size <= TelegramBeatFile.maximumSize else { throw TelegramBeatSyncError.fileTooLarge }
        guard size > 0, (expectedSize ?? size) == size else {
            throw TelegramBeatSyncError.transportFailure
        }
        let (destination, existing) = try storage.availableDestination(preferred) { candidate, version in
            version.size == size &&
                FileManager.default.contentsEqual(atPath: candidate.path, andPath: staging.path)
        }
        if !existing {
            try FileManager.default.moveItem(at: staging, to: destination)
        }
        return destination
    }
}
