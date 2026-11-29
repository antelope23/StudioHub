import Foundation

public struct CampBounceMetadata: Sendable {
    public var bpm: Double?
    public var key: String?
    public var lufs: Double?

    public init(bpm: Double? = nil, key: String? = nil, lufs: Double? = nil) {
        self.bpm = bpm
        self.key = key
        self.lufs = lufs
    }
}

public struct CampBounceDelivery: Sendable {
    public var chatID: String
    public var metadata: CampBounceMetadata
    public var note: String?

    public init(chatID: String, metadata: CampBounceMetadata = .init(), note: String? = nil) {
        self.chatID = chatID
        self.metadata = metadata
        self.note = note
    }

    func caption() throws -> String {
        let locale = Locale(identifier: "en_US_POSIX")
        var fields: [String] = []
        if let bpm = metadata.bpm, bpm.isFinite {
            fields.append(String(format: "%g BPM", locale: locale, bpm))
        }
        if let key = metadata.key?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
            fields.append(key)
        }
        if let lufs = metadata.lufs, lufs.isFinite {
            fields.append(String(format: "%.1f LUFS", locale: locale, lufs))
        }
        let metadataLine = fields.joined(separator: " · ")
        let note = note?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let caption = [metadataLine, note].filter { !$0.isEmpty }.joined(separator: "\n")
        guard caption.utf16.count <= 1024 else { throw CampBounceError.captionTooLong }
        return caption
    }
}

public struct CampBounceReceipt: Equatable, Sendable {
    public let bounce: URL
    public let messageID: Int64
}

public enum CampBounceError: LocalizedError, Equatable {
    case watchFailed
    case notWatching
    case noBounce
    case bounceStillWriting
    case bounceChanged
    case hotKeyRegistrationFailed(Int32)
    case sendInProgress
    case conversionFailed
    case audioTooLarge
    case invalidChatID
    case captionTooLong
    case invalidToken
    case tokenMissing
    case keychain(Int32)
    case telegramTransport(Int?)
    case telegramRejected(httpStatus: Int, errorCode: Int?)
    case invalidTelegramResponse

    public var errorDescription: String? {
        switch self {
        case .watchFailed: "Could not watch the Bounces folder."
        case .notWatching: "Start watching the Bounces folder first."
        case .noBounce: "No WAV bounce was found."
        case .bounceStillWriting: "Wait for Logic to finish writing the latest bounce."
        case .bounceChanged: "The bounce changed during encoding. Send it again after it settles."
        case .hotKeyRegistrationFailed(let status): "Could not register ⌘⇧B (\(status))."
        case .sendInProgress: "A bounce is already being sent."
        case .conversionFailed: "Could not encode the bounce as M4A."
        case .audioTooLarge: "The encoded bounce must be under 50 MB."
        case .invalidChatID: "Enter a Telegram chat ID."
        case .captionTooLong: "Shorten the Telegram caption to 1024 characters or fewer."
        case .invalidToken: "The Telegram bot token is invalid."
        case .tokenMissing: "Save the Telegram bot token in Keychain first."
        case .keychain(let status): "Could not access the Telegram bot token in Keychain (\(status))."
        case .telegramTransport(let code): "Telegram upload failed (\(code.map(String.init) ?? "network error"))."
        case .telegramRejected(let status, let code): "Telegram rejected the audio upload (\(code ?? status))."
        case .invalidTelegramResponse: "Telegram returned an invalid response."
        }
    }
}

/// Watches a Logic Bounces folder and sends the latest settled WAV on request.
@MainActor public final class CampBounceBot {
    private struct Preparation {
        let bounce: BounceFile
        let id = UUID()
        let task: Task<PreparedBounce, any Error>
    }

    private let watcher: BounceFolderWatcher
    private let encoder: AACBounceEncoder
    private let telegram: TelegramAudioClient
    private let temporaryDirectory: URL
    private let analyzeBounce: (@Sendable (URL) async -> CampBounceMetadata)?
    private var preparation: Preparation?
    private var deliveryTask: Task<CampBounceReceipt, any Error>?
    private var shortcut: BounceHotKey?
    private var shortcutID: UUID?

    public convenience init(
        bouncesFolder: URL, tokenStore: CampBounceTokenStore = .init(),
        analyzeBounce: (@Sendable (URL) async -> CampBounceMetadata)? = nil
    ) {
        self.init(
            watcher: BounceFolderWatcher(folder: bouncesFolder, quietPeriod: .seconds(2)),
            encoder: AACBounceEncoder(), telegram: TelegramAudioClient(tokenStore: tokenStore),
            temporaryDirectory: FileManager.default.temporaryDirectory, analyzeBounce: analyzeBounce
        )
    }

    init(
        watcher: BounceFolderWatcher, encoder: AACBounceEncoder, telegram: TelegramAudioClient,
        temporaryDirectory: URL, analyzeBounce: (@Sendable (URL) async -> CampBounceMetadata)? = nil
    ) {
        self.watcher = watcher
        self.encoder = encoder
        self.telegram = telegram
        self.temporaryDirectory = temporaryDirectory
        self.analyzeBounce = analyzeBounce
        watcher.onReadyChange = { [weak self] bounce in
            guard let self else { return }
            if let bounce {
                _ = self.prepare(bounce)
            } else {
                self.preparation?.task.cancel()
                self.preparation = nil
            }
        }
    }

    public var readyBounce: URL? { watcher.ready?.url }

    public func start() throws {
        try watcher.start()
    }

    public func stop() {
        unregisterGlobalHotKey()
        deliveryTask?.cancel()
        watcher.stop()
    }

    /// Resolve the destination and metadata for this file when ⌘⇧B is released.
    /// Return nil to skip the send, for example when no camp chat is selected.
    public func registerGlobalHotKey(
        delivery: @escaping @MainActor (URL) -> CampBounceDelivery?,
        onResult: @escaping @MainActor (Result<CampBounceReceipt, any Error>) -> Void
    ) throws {
        unregisterGlobalHotKey()
        let id = UUID()
        shortcut = try BounceHotKey { [weak self] in
            Task { @MainActor in
                guard let self, self.shortcutID == id, self.deliveryTask == nil else { return }
                let result: Result<CampBounceReceipt, any Error>
                do {
                    let bounce = try self.watcher.latestStable()
                    guard let details = delivery(bounce.url), self.shortcutID == id else { return }
                    result = .success(try await self.send(bounce, delivery: details))
                } catch {
                    result = .failure(error)
                }
                if self.shortcutID == id { onResult(result) }
            }
        }
        shortcutID = id
    }

    public func unregisterGlobalHotKey() {
        shortcutID = nil
        shortcut?.cancel()
        shortcut = nil
    }

    public func sendLatest(_ delivery: CampBounceDelivery) async throws -> CampBounceReceipt {
        try await send(watcher.latestStable(), delivery: delivery)
    }

    private func send(_ bounce: BounceFile, delivery: CampBounceDelivery) async throws -> CampBounceReceipt {
        guard deliveryTask == nil else { throw CampBounceError.sendInProgress }
        try Task.checkCancellation()
        let pending = prepare(bounce)
        let task = Task { [weak self, telegram, analyzeBounce] in
            let prepared: PreparedBounce
            do {
                prepared = try await pending.task.value
            } catch {
                if self?.preparation?.id == pending.id { self?.preparation = nil }
                throw error
            }

            try Task.checkCancellation()
            var delivery = delivery
            if let analyzeBounce { delivery.metadata = await analyzeBounce(bounce.url) }
            try Task.checkCancellation()
            guard BounceFile.read(at: bounce.url) == bounce else { throw CampBounceError.bounceChanged }
            let title = bounce.url.deletingPathExtension().lastPathComponent
            let body = prepared.directory.appending(path: "telegram-body")
            defer { try? FileManager.default.removeItem(at: body) }
            let messageID = try await telegram.sendAudio(prepared.audio, title: title, delivery: delivery, bodyFile: body)
            return CampBounceReceipt(bounce: bounce.url, messageID: messageID)
        }
        deliveryTask = task
        defer { deliveryTask = nil }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func prepare(_ bounce: BounceFile) -> Preparation {
        if let preparation, preparation.bounce == bounce { return preparation }
        preparation?.task.cancel()
        let task = Task { [encoder, temporaryDirectory] in
            try Task.checkCancellation()
            let prepared = try PreparedBounce(in: temporaryDirectory)
            try await encoder.convert(bounce.url, to: prepared.audio)
            guard BounceFile.read(at: bounce.url) == bounce else { throw CampBounceError.bounceChanged }
            return prepared
        }
        let pending = Preparation(bounce: bounce, task: task)
        preparation = pending
        return pending
    }
}

private final class PreparedBounce: Sendable {
    let directory: URL
    var audio: URL { directory.appending(path: "bounce.m4a") }

    init(in temporaryDirectory: URL) throws {
        let directory = temporaryDirectory.appending(path: "StudioHub-Bounce-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        self.directory = directory
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }
}
