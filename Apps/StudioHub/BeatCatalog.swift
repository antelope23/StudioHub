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
    private(set) var telegramStatus = "Укажите канал в Settings"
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
        opening = root != nil && folder != nil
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

    func reportUnavailableAudio(_ url: URL) {
        notice = StudioNotice(text: "Не удалось открыть «\(url.lastPathComponent)». Проверьте файл на диске.", isError: true)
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
            if generation == self.generation {
                notice = .init(text: "Не удалось сохранить темп бита.", isError: true, details: error.localizedDescription)
            }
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
                    notice = .init(text: "Не удалось отслеживать папку битов.", isError: true, details: error.localizedDescription)
                }
            }
            startTelegram()
        } catch {
            guard generation == self.generation, !Task.isCancelled else { return }
            opening = false
            notice = .init(text: "Не удалось открыть каталог битов. Проверьте папку на SSD.", isError: true, details: error.localizedDescription)
            if channel != nil { telegramStatus = "Синхронизация ожидает открытия каталога" }
        }
    }

    private func didIndex(_ event: BeatIndexEvent, generation: UUID) {
        guard generation == self.generation else { return }
        switch event {
        case .indexed:
            revision += 1
        case .failed(let url, let error):
            let reason = switch error as? SSDBeatAnalysisError {
            case .pythonUnavailable: "Настройте окружение Python на SSD перед индексацией."
            case .volumeUnavailable: "Подключите SSD для анализа битов."
            default: "Не удалось проанализировать бит «\(url.lastPathComponent)»."
            }
            notice = .init(text: reason, isError: true, details: error.localizedDescription)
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
            telegramStatus = "Укажите канал в Settings"
            return
        }
        guard let root, let library, let indexer else {
            if opening {
                telegramStatus = "Открываем каталог…"
            } else {
                telegramStatus = self.root == nil ? "Ожидаем SSD" : "Синхронизация ожидает открытия каталога"
            }
            return
        }
        telegramStatus = "Подключаемся к каналу…"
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
                        case .listening: self.telegramStatus = "Ожидаем публикации"
                        case .downloaded(let count):
                            self.telegramStatus = "Загружено: \(count) · индексация"
                            self.revision += 1
                        case .retrying: self.telegramStatus = "Связь прервана · переподключение"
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
    case .invalidChannel: return "Введите отрицательный числовой ID канала."
    case .invalidToken: return "Токен Telegram-бота недействителен."
    case .keychain(errSecItemNotFound): return "Сохраните токен бота в Settings."
    case .keychain(let status): return "Не удалось прочитать токен из Связки ключей (код \(status))."
    case .alreadyRunning: return "Синхронизация канала уже запущена."
    case .transportFailure: return "Не удалось подключиться к Telegram."
    case .invalidResponse: return "Telegram вернул некорректный ответ."
    case .requestFailed(code: 401, retryAfter: _): return "Telegram отклонил токен. Обновите его в Settings."
    case .requestFailed(code: 409, retryAfter: _): return "Бота уже опрашивает другой сервис или настроен вебхук."
    case .requestFailed(let code, _): return "Telegram отклонил синхронизацию (код \(code))."
    case .fileTooLarge: return "Для аудиофайлов больше 20 МБ используйте папку загрузок Telegram."
    }
}
