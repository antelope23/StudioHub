import CoreServices
import Foundation

struct BounceFile: Equatable, Sendable {
    let url: URL
    let size: Int64
    let modifiedAt: Date
    let inode: UInt64

    static func read(at url: URL) -> Self? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber,
              let modifiedAt = attributes[.modificationDate] as? Date,
              let inode = attributes[.systemFileNumber] as? NSNumber else { return nil }
        return Self(url: url, size: size.int64Value, modifiedAt: modifiedAt, inode: inode.uint64Value)
    }
}

struct BounceStability {
    let quietPeriod: Duration
    private var observation: (file: BounceFile, since: ContinuousClock.Instant)?

    init(quietPeriod: Duration) {
        self.quietPeriod = quietPeriod
    }

    mutating func observe(_ file: BounceFile?, at time: ContinuousClock.Instant) -> Bool {
        guard let file, file.size > 0 else {
            observation = nil
            return false
        }
        if let observation, observation.file == file {
            return time - observation.since >= quietPeriod
        }
        observation = (file, time)
        return quietPeriod <= .zero
    }
}

@MainActor final class BounceFolderWatcher {
    private let folder: URL
    private let clock = ContinuousClock()
    private var stability: BounceStability
    private var events: BounceFolderEvents?
    private var recheck: Task<Void, Never>?
    var onReadyChange: ((BounceFile?) -> Void)?
    private(set) var ready: BounceFile? {
        didSet {
            if oldValue != ready { onReadyChange?(ready) }
        }
    }

    init(folder: URL, quietPeriod: Duration) {
        self.folder = folder.standardizedFileURL.resolvingSymlinksInPath()
        stability = BounceStability(quietPeriod: quietPeriod)
    }

    func start() throws {
        guard events == nil else { return }
        guard folder.isFileURL else { throw CampBounceError.watchFailed }
        events = try BounceFolderEvents(folder: folder) { [weak self] in
            Task { @MainActor in self?.refresh() }
        }
        do {
            _ = try scan()
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        events = nil
        recheck?.cancel()
        recheck = nil
        ready = nil
        _ = stability.observe(nil, at: clock.now)
    }

    func latestStable() throws -> BounceFile {
        guard events != nil else { throw CampBounceError.notWatching }
        guard try scan() != nil else { throw CampBounceError.noBounce }
        guard let ready else { throw CampBounceError.bounceStillWriting }
        return ready
    }

    private func refresh() {
        guard events != nil else { return }
        _ = try? scan()
    }

    private func scan() throws -> BounceFile? {
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        } catch {
            ready = nil
            _ = stability.observe(nil, at: clock.now)
            throw error
        }
        let latest = files.lazy
            .filter { $0.pathExtension.lowercased() == "wav" }
            .compactMap { BounceFile.read(at: $0) }
            .max { left, right in
                (left.modifiedAt, left.url.path) < (right.modifiedAt, right.url.path)
            }
        ready = stability.observe(latest, at: clock.now) ? latest : nil

        if let latest, latest.size > 0, ready == nil, recheck == nil {
            recheck = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(250))
                } catch {
                    return
                }
                guard !Task.isCancelled, let self else { return }
                self.recheck = nil
                self.refresh()
            }
        }
        return latest
    }
}

private final class BounceFolderEvents {
    private final class Callback: Sendable {
        let changed: @Sendable () -> Void

        init(_ changed: @escaping @Sendable () -> Void) {
            self.changed = changed
        }
    }

    private let stream: FSEventStreamRef

    init(folder: URL, changed: @escaping @Sendable () -> Void) throws {
        let callback = Callback(changed)
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(callback).toOpaque(),
            retain: { info in
                guard let info else { return nil }
                return UnsafeRawPointer(Unmanaged<Callback>.fromOpaque(info).retain().toOpaque())
            },
            release: { info in
                if let info { Unmanaged<Callback>.fromOpaque(info).release() }
            },
            copyDescription: nil
        )
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot)
        let created = withExtendedLifetime(callback) {
            FSEventStreamCreate(
                nil,
                { _, info, _, _, _, _ in
                    guard let info else { return }
                    Unmanaged<Callback>.fromOpaque(info).takeUnretainedValue().changed()
                },
                &context, [folder.path] as CFArray,
                FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.15, flags
            )
        }
        guard let stream = created else { throw CampBounceError.watchFailed }
        FSEventStreamSetDispatchQueue(stream, .main)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            throw CampBounceError.watchFailed
        }
        self.stream = stream
    }

    deinit {
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }
}
