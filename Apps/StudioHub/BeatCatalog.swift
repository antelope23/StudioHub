import Foundation
import Observation
import Security
import StudioLibrary

@MainActor @Observable
final class BeatCatalog {
    private(set) var library: BeatLibrary?
    private(set) var folder: URL?
    var selectedBeat: BeatTrack?
    private(set) var revision = 0
    private(set) var opening = false
    private(set) var notice: StudioNotice?
    private(set) var telegramStatus = "Configure a beats channel in Settings"
    private(set) var telegramHasError = false

    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var syncGeneration = UUID()
    @ObservationIgnored private var openingTask: Task<Void, Never>?
    @ObservationIgnored private var watcherTask: Task<Void, Never>?
    @ObservationIgnored private var telegramTask: Task<Void, Never>?
    @ObservationIgnored private var indexer: BeatIndexer?
    @ObservationIgnored private var root: URL?
    @ObservationIgnored private var channel: Int64?
    @ObservationIgnored private var tokenStore = TelegramBotTokenStore()
    @ObservationIgnored private var recording = false
    @ObservationIgnored private var separating = false
    @ObservationIgnored private var mode: BeatAnalysisMode = .balanced

    func connect(root: URL?, folder: URL?, downloads: URL?, mode: BeatAnalysisMode = .balanced, recording: Bool) {
        let generation = UUID()
        self.generation = generation
        let oldOpening = openingTask
        let oldWatcher = watcherTask
        let oldSync = stopTelegram()
        let oldIndexer = indexer
        oldOpening?.cancel()
        oldWatcher?.cancel()
        indexer = nil
        watcherTask = nil
        library = nil
        if self.root != root || self.folder != folder { selectedBeat = nil }
        self.root = root
        self.folder = folder
        self.recording = recording
        self.mode = mode
        opening = root != nil
        notice = nil
        revision += 1
        openingTask = Task { [weak self] in
            await oldIndexer?.shutdown()
            await oldOpening?.value
            await oldWatcher?.value
            await oldSync?.value
            guard let self, self.generation == generation, !Task.isCancelled, let root, let folder else { return }
            await open(root: root, folder: folder, downloads: downloads, generation: generation)
        }
    }

    func setRecordingActive(_ active: Bool) async {
        recording = active
        await indexer?.setRecordingActive(active)
    }

    func waitForConnection() async { await openingTask?.value }

    func setSeparationActive(_ active: Bool) async {
        separating = active
        if active { await openingTask?.value }
        await indexer?.setSeparationActive(active)
    }

    func setTelegramChannel(_ channel: Int64?, tokenStore: TelegramBotTokenStore) {
        self.channel = channel
        self.tokenStore = tokenStore
        startTelegram()
    }

    func promote(_ track: BeatTrack) {
        guard let indexer else { return }
        let mode = mode
        Task {
            await indexer.enqueue([URL(fileURLWithPath: track.path)], mode: mode, priority: .interactive)
        }
    }

    func changeHalfSpeed(_ enabled: Bool, track: BeatTrack) async -> BeatTrack? {
        guard let library, let id = track.id else { return nil }
        let generation = generation
        do {
            let updated = try await library.setHalfSpeed(enabled, for: id)
            guard generation == self.generation else { return nil }
            revision += 1
            return updated
        } catch {
            if generation == self.generation { notice = StudioNotice(text: error.localizedDescription, isError: true) }
            return nil
        }
    }

    private func open(root: URL, folder: URL, downloads: URL?, generation: UUID) async {
        do {
            let library = try await Task.detached(priority: .utility) {
                try Task.checkCancellation()
                return try BeatLibrary(ssdRoot: root)
            }.value
            guard generation == self.generation, !Task.isCancelled else { return }
            let indexer = BeatIndexer(library: library,
                                      analyzer: SSDBeatAnalyzer(ssdRoot: root, environment: StudioWorkerEnvironment.values)) {
                [weak self] event in
                Task { @MainActor in self?.didIndex(event, generation: generation) }
            }
            self.indexer = indexer
            // No files are queued until both pause reasons have been applied.
            await indexer.setRecordingActive(recording)
            await indexer.setSeparationActive(separating)
            guard generation == self.generation, !Task.isCancelled else {
                await indexer.shutdown()
                return
            }
            self.library = library
            opening = false
            revision += 1
            let watcher = BeatFolderWatcher(ssdRoot: root, telegramDownloads: downloads, indexer: indexer,
                                            mode: mode, beatsDirectory: folder) { [weak self] in
                Task { @MainActor in
                    guard let self, self.generation == generation else { return }
                    self.revision += 1
                }
            }
            watcherTask = Task { [weak self] in
                do {
                    try await watcher.run()
                } catch {
                    guard !Task.isCancelled, let self, self.generation == generation else { return }
                    notice = StudioNotice(text: "Beat folder watch failed. \(error.localizedDescription)", isError: true)
                }
            }
            startTelegram()
        } catch {
            guard generation == self.generation, !Task.isCancelled else { return }
            opening = false
            notice = StudioNotice(text: "Could not open the Beat Finder catalog. \(error.localizedDescription)", isError: true)
        }
    }

    private func didIndex(_ event: BeatIndexEvent, generation: UUID) {
        guard generation == self.generation else { return }
        switch event {
        case .indexed:
            revision += 1
        case .failed(let url, let error):
            let reason = (error as? SSDBeatAnalysisError) == .pythonUnavailable
                ? "Set up the SSD Python environment before indexing." : error.localizedDescription
            notice = StudioNotice(text: "\(url.lastPathComponent) · \(reason)", isError: true)
        }
    }

    @discardableResult private func stopTelegram() -> Task<Void, Never>? {
        syncGeneration = UUID()
        let previous = telegramTask
        previous?.cancel()
        telegramHasError = false
        return previous
    }

    private func startTelegram() {
        let previous = stopTelegram()
        let generation = syncGeneration
        guard let channel else {
            telegramStatus = "Configure a beats channel in Settings"
            return
        }
        guard let root, let library, let indexer else {
            telegramStatus = opening ? "Opening beat library…" : "Waiting for the SSD"
            return
        }
        telegramStatus = "Connecting to channel…"
        let sync = TelegramBeatSync(ssdRoot: root, channelID: channel, library: library, indexer: indexer,
                                    tokenStore: tokenStore, mode: mode, beatsDirectory: folder)
        telegramTask = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled else { return }
            do {
                try await sync.run { [weak self] status in
                    Task { @MainActor in
                        guard let self, self.syncGeneration == generation else { return }
                        switch status {
                        case .listening: self.telegramStatus = "Listening for channel posts"
                        case .downloaded(let count):
                            self.telegramStatus = "Downloaded \(count) · indexing"
                            self.revision += 1
                        case .retrying: self.telegramStatus = "Connection interrupted · retrying"
                        }
                    }
                }
            } catch {
                guard !Task.isCancelled, let self, syncGeneration == generation else { return }
                telegramHasError = true
                telegramStatus = telegramError(error)
            }
        }
    }
}

func telegramError(_ error: any Error) -> String {
    guard let error = error as? TelegramBeatSyncError else { return error.localizedDescription }
    switch error {
    case .invalidChannel: return "Enter the channel’s negative numeric chat ID."
    case .invalidToken: return "The Telegram bot token is invalid."
    case .keychain(errSecItemNotFound): return "Save the bot token in Settings."
    case .keychain(let status): return "Keychain could not access the bot token (\(status))."
    case .alreadyRunning: return "Channel sync is already running."
    case .transportFailure: return "Telegram could not be reached."
    case .invalidResponse: return "Telegram returned an invalid response."
    case .requestFailed(code: 401, retryAfter: _): return "Telegram rejected the token. Update it in Settings."
    case .requestFailed(code: 409, retryAfter: _): return "Another service is polling this bot or using a webhook."
    case .requestFailed(let code, _): return "Telegram rejected channel sync (\(code))."
    case .fileTooLarge: return "Use Telegram Downloads for audio files larger than 20 MB."
    }
}
