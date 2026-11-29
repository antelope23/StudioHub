import CoreServices
import Foundation

public enum BeatFolderWatcherError: Error, Equatable {
    case alreadyRunning
    case cannotStartFSEvents
    case folderUnavailable(URL)
}

/// Watches the SSD Beats folder and an existing Telegram Desktop download or export folder.
public actor BeatFolderWatcher {
    private static let audioExtensions: Set<String> = ["mp3", "wav", "aif", "aiff", "flac", "m4a"]
    private let storage: BeatStorage
    private let downloads: URL?
    private let indexer: BeatIndexer
    private let mode: BeatAnalysisMode
    private let settleTime: Duration
    private let onScan: @Sendable () -> Void
    private var running = false

    public init(
        ssdRoot: URL, telegramDownloads: URL? = nil, indexer: BeatIndexer, mode: BeatAnalysisMode = .balanced,
        beatsDirectory: URL? = nil,
        settleTime: Duration = .seconds(1), onScan: @escaping @Sendable () -> Void = {}
    ) {
        storage = BeatStorage(root: ssdRoot, beatsDirectory: beatsDirectory)
        downloads = telegramDownloads?.standardizedFileURL.resolvingSymlinksInPath()
        self.indexer = indexer
        self.mode = mode
        self.settleTime = max(settleTime, .milliseconds(100))
        self.onScan = onScan
    }

    /// Starts with a scan of both folders, then watches for changes until cancelled.
    public func run() async throws {
        guard !running else { throw BeatFolderWatcherError.alreadyRunning }
        running = true
        defer { running = false }
        try await whileSSDIsMounted(root: storage.root) {
            try await self.watch()
        }
    }

    private func watch() async throws {
        let beats = try storage.prepareBeatsDirectory()
        let downloads = downloads ?? beats
        guard downloads.isFileURL,
              try downloads.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
        else { throw BeatFolderWatcherError.folderUnavailable(downloads) }
        let beatsPrefix = beats.path + "/"
        let downloadsPrefix = downloads.path.hasSuffix("/") ? downloads.path : downloads.path + "/"
        let importDesktop = downloads.path != beats.path && !downloads.path.hasPrefix(beatsPrefix)
        let importDirectory = storage.desktopImportDirectory(source: downloads, beats: beats)
        let roots = importDesktop ? [beats, downloads] : [beats]
        let (events, signal) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let stream = try BeatFolderEventStream(roots: roots, signal: signal)
        defer {
            signal.finish()
            withExtendedLifetime(stream) {}
        }
        signal.yield(())

        var delivered: [URL: BeatFileVersion] = [:]
        for await _ in events {
            try Task.checkCancellation()
            var current = try Self.scan(beats)
            try await indexer.library.reconcileWatchedFiles(in: beats, present: Set(current.keys.map(\.path)))
            onScan()
            if importDesktop {
                current.merge(try Self.scan(downloads, excluding: beats)) { local, _ in local }
            }
            delivered = delivered.filter { current[$0.key] != nil }
            let pending = current.filter { delivered[$0.key] != $0.value }
            guard !pending.isEmpty else { continue }
            try await Task.sleep(for: settleTime)

            var ready: [URL] = []
            var rescan = false
            for (file, version) in pending.sorted(by: { $0.key.path < $1.key.path }) {
                try Task.checkCancellation()
                guard let latest = try? BeatFileVersion(at: file) else { continue }
                guard version == latest else {
                    rescan = true
                    continue
                }
                if file.path.hasPrefix(beatsPrefix) {
                    ready.append(file)
                } else {
                    let relative = String(file.path.dropFirst(downloadsPrefix.count))
                    guard let copy = try storage.importDesktopFile(
                        file, relativePath: relative, version: version, into: importDirectory)
                    else {
                        rescan = true
                        continue
                    }
                    delivered[copy] = try BeatFileVersion(at: copy)
                    ready.append(copy)
                }
                delivered[file] = version
            }
            try await indexer.library.registerFiles(ready)
            await indexer.enqueue(ready, mode: mode)
            if !ready.isEmpty { onScan() }
            if rescan { signal.yield(()) }
        }
        try Task.checkCancellation()
    }

    private static func scan(_ directory: URL, excluding excluded: URL? = nil) throws -> [URL: BeatFileVersion] {
        guard let items = FileManager.default.enumerator(
            at: directory, includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants])
        else { throw BeatFolderWatcherError.folderUnavailable(directory) }
        var files: [URL: BeatFileVersion] = [:]
        for case let file as URL in items {
            try Task.checkCancellation()
            if file.path == excluded?.path {
                items.skipDescendants()
                continue
            }
            guard audioExtensions.contains(file.pathExtension.lowercased()),
                  let version = try? BeatFileVersion(at: file), version.size > 0
            else { continue }
            files[file] = version
        }
        return files
    }
}

private final class BeatFolderEventStream {
    private final class CallbackContext {
        let signal: AsyncStream<Void>.Continuation

        init(_ signal: AsyncStream<Void>.Continuation) {
            self.signal = signal
        }
    }

    private let stream: FSEventStreamRef

    init(roots: [URL], signal: AsyncStream<Void>.Continuation) throws {
        let callback = CallbackContext(signal)
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(callback).toOpaque(),
            retain: { pointer in
                guard let pointer else { return nil }
                _ = Unmanaged<CallbackContext>.fromOpaque(pointer).retain()
                return pointer
            },
            release: { pointer in
                guard let pointer else { return }
                Unmanaged<CallbackContext>.fromOpaque(pointer).release()
            },
            copyDescription: nil)
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagWatchRoot)
        let eventStream = withExtendedLifetime(callback) {
            FSEventStreamCreate(
                kCFAllocatorDefault,
                { _, pointer, _, _, _, _ in
                    guard let pointer else { return }
                    let callback = Unmanaged<CallbackContext>.fromOpaque(pointer).takeUnretainedValue()
                    callback.signal.yield(())
                }, &context, roots.map(\.path) as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                0.25, flags)
        }
        guard let stream = eventStream else { throw BeatFolderWatcherError.cannotStartFSEvents }
        FSEventStreamSetDispatchQueue(stream, DispatchQueue(label: "com.studiohub.library.fsevents"))
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            throw BeatFolderWatcherError.cannotStartFSEvents
        }
        self.stream = stream
    }

    deinit {
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }
}
