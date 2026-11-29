import Darwin
import DiskArbitration
import Foundation
import Synchronization

public enum ShadowPlayError: Error, Equatable, Sendable {
    case noBufferedAudio
    case exportInProgress
    case ssdRootNotConfigured
    case ssdUnavailable
    case waveWriteFailed(Int32)
    case hotKeyRegistrationFailed(Int32)
}

public struct ShadowPlayMetadata: Sendable {
    public var key: String?
    public var bpm: Double?
    public var integratedLUFS: Double?

    public init(key: String? = nil, bpm: Double? = nil, integratedLUFS: Double? = nil) {
        self.key = key
        self.bpm = bpm
        self.integratedLUFS = integratedLUFS
    }
}

struct ShadowPlaySnapshot: Sendable {
    let sampleRate: Int
    let frameCount: Int
    let pcm: Data
}

final class ShadowHistory: PCMProcessor {
    private static let frameBytes = 2 * MemoryLayout<Float>.stride
    private let sampleRate: Int
    private let capacity: Int
    private let samples: UnsafeMutablePointer<Float>
    private var head = 0
    private var count = 0

    static func byteCapacity(for sampleRate: Int) -> Int {
        (sampleRate >= 88_200 ? 64 : 32) * 1_024 * 1_024
    }

    init(sampleRate: Int, byteCapacity: Int? = nil) {
        self.sampleRate = sampleRate
        capacity = (byteCapacity ?? Self.byteCapacity(for: sampleRate)) / Self.frameBytes
        precondition(capacity > 0)
        samples = .allocate(capacity: capacity * 2)
    }

    deinit { samples.deallocate() }

    func consume(_ pcm: UnsafeBufferPointer<Float>) {
        let frames = pcm.count / 2
        let kept = min(frames, capacity)
        guard kept > 0, let base = pcm.baseAddress else { return }
        let start = base + (frames - kept) * 2
        let first = min(kept, capacity - head)
        memcpy(samples + head * 2, start, first * Self.frameBytes)
        if first < kept {
            memcpy(samples, start + first * 2, (kept - first) * Self.frameBytes)
        }
        head = (head + kept) % capacity
        count = min(count + kept, capacity)
    }

    func reset() {
        head = 0
        count = 0
    }

    func snapshot() -> ShadowPlaySnapshot? {
        let frames = min(count, 60 * sampleRate)
        guard frames > 0 else { return nil }
        let start = (head + capacity - frames) % capacity
        let first = min(frames, capacity - start)
        var bytes = Data(capacity: frames * Self.frameBytes)
        bytes.append(UnsafeBufferPointer(start: samples + start * 2, count: first * 2))
        if first < frames {
            bytes.append(UnsafeBufferPointer(start: samples, count: (frames - first) * 2))
        }
        return ShadowPlaySnapshot(sampleRate: sampleRate, frameCount: frames, pcm: bytes)
    }
}

extension ProcessTapEngine {
    /// Saves the most recent uninterrupted capture to the configured external SSD.
    public func exportShadowPlay(to ssdRoot: URL? = nil, metadata: ShadowPlayMetadata = .init()) async throws -> URL {
        let root: URL
        if let ssdRoot {
            root = ssdRoot
        } else if let path = ProcessInfo.processInfo.environment["STUDIOHUB_SSD_ROOT"], !path.isEmpty {
            root = URL(fileURLWithPath: path, isDirectory: true)
        } else {
            throw ShadowPlayError.ssdRootNotConfigured
        }
        guard !shadowPlayExportInProgress.exchange(true, ordering: .acquiringAndReleasing) else {
            throw ShadowPlayError.exportInProgress
        }
        defer { shadowPlayExportInProgress.store(false, ordering: .releasing) }
        guard let snapshot = await shadowPlaySnapshot() else { throw ShadowPlayError.noBufferedAudio }
        let export = Task.detached(priority: .utility) {
            try Task.checkCancellation()
            let guardVolume = try ShadowPlaySSD(root: root)
            return try ShadowPlayWAV.write(
                snapshot, to: guardVolume.directory, expectedDevice: guardVolume.device, metadata: metadata
            ) {
                try Task.checkCancellation()
                try guardVolume.checkAvailable()
            }
        }
        return try await withTaskCancellationHandler {
            try await export.value
        } onCancel: {
            export.cancel()
        }
    }
}

enum ShadowPlayWAV {
    static func write(
        _ snapshot: ShadowPlaySnapshot, to directory: URL, expectedDevice: dev_t? = nil,
        metadata: ShadowPlayMetadata = .init(),
        checkAvailable: () throws -> Void = {}
    ) throws -> URL {
        try checkAvailable()
        let directoryFD = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directoryFD >= 0 else { throw ShadowPlayError.waveWriteFailed(errno) }
        defer { close(directoryFD) }
        if let expectedDevice {
            var metadata = stat()
            guard fstat(directoryFD, &metadata) == 0, metadata.st_dev == expectedDevice else {
                throw ShadowPlayError.ssdUnavailable
            }
        }

        let time = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let name = "ShadowPlay-\(time)-\(UUID().uuidString).wav"
        let partial = ".\(name).partial"
        let file = openat(directoryFD, partial, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard file >= 0 else { throw ShadowPlayError.waveWriteFailed(errno) }
        var published = false
        defer {
            close(file)
            if !published { unlinkat(directoryFD, partial, 0) }
        }

        let info = infoChunk(metadata)
        try writeBytes(header(for: snapshot, trailingBytes: info.count), to: file, checkAvailable: checkAvailable)
        try writeBytes(snapshot.pcm, to: file, checkAvailable: checkAvailable)
        try writeBytes(info, to: file, checkAvailable: checkAvailable)
        guard fsync(file) == 0 else { throw ShadowPlayError.waveWriteFailed(errno) }
        try checkAvailable()
        guard renameatx_np(directoryFD, partial, directoryFD, name, UInt32(RENAME_EXCL)) == 0 else {
            throw ShadowPlayError.waveWriteFailed(errno)
        }
        published = true
        return directory.appendingPathComponent(name)
    }

    private static func header(for snapshot: ShadowPlaySnapshot, trailingBytes: Int) -> Data {
        let rate = UInt32(snapshot.sampleRate)
        let bytes = UInt32(snapshot.pcm.count)
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: "RIFF".utf8)
        append(bytes + 50 + UInt32(trailingBytes))
        data.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(18))
        append(UInt16(3)) // WAVE_FORMAT_IEEE_FLOAT
        append(UInt16(2))
        append(rate)
        append(rate * 8)
        append(UInt16(8))
        append(UInt16(32))
        append(UInt16(0))
        data.append(contentsOf: "fact".utf8)
        append(UInt32(4))
        append(UInt32(snapshot.frameCount))
        data.append(contentsOf: "data".utf8)
        append(bytes)
        return data
    }

    private static func infoChunk(_ metadata: ShadowPlayMetadata) -> Data {
        var fields: [String] = []
        if let key = metadata.key?.split(whereSeparator: { $0.isNewline || $0 == "\0" }).first,
           !key.isEmpty {
            fields.append("Key \(key.prefix(64))")
        }
        let locale = Locale(identifier: "en_US_POSIX")
        if let bpm = metadata.bpm, bpm.isFinite, bpm > 0 {
            fields.append(String(format: "%.4g BPM", locale: locale, bpm))
        }
        if let lufs = metadata.integratedLUFS, lufs.isFinite {
            fields.append(String(format: "Capture %.1f LUFS", locale: locale, lufs))
        }
        guard !fields.isEmpty else { return Data() }

        var comment = Data(fields.joined(separator: "\n").utf8)
        comment.append(0)
        var list = Data("INFOICMT".utf8)
        withUnsafeBytes(of: UInt32(comment.count).littleEndian) { list.append(contentsOf: $0) }
        list.append(comment)
        if comment.count % 2 != 0 { list.append(0) }
        var chunk = Data("LIST".utf8)
        withUnsafeBytes(of: UInt32(list.count).littleEndian) { chunk.append(contentsOf: $0) }
        chunk.append(list)
        return chunk
    }

    private static func writeBytes(_ data: Data, to fd: Int32, checkAvailable: () throws -> Void) throws {
        try data.withUnsafeBytes { bytes in
            guard let start = bytes.baseAddress else { return }
            var written = 0
            while written < bytes.count {
                try checkAvailable()
                let count = min(1_024 * 1_024, bytes.count - written)
                let result = Darwin.write(fd, start + written, count)
                if result < 0, errno == EINTR { continue }
                guard result > 0 else { throw ShadowPlayError.waveWriteFailed(result == 0 ? EIO : errno) }
                written += result
            }
        }
    }
}

private final class ShadowPlaySSD {
    private final class MountSignal {
        let name: String
        let unmounting = Atomic(false)

        init(name: String) { self.name = name }

        static func signal(_ disk: DADisk, _ pointer: UnsafeMutableRawPointer?) {
            guard let pointer, let name = DADiskGetBSDName(disk) else { return }
            let context = Unmanaged<MountSignal>.fromOpaque(pointer).takeUnretainedValue()
            if context.name == String(cString: name) { context.unmounting.store(true, ordering: .releasing) }
        }
    }

    let directory: URL
    let device: dev_t
    private let session: DASession
    private let mountSignal: MountSignal
    private let queue = DispatchQueue(label: "com.studiohub.capture.shadowplay-disk")

    init(root: URL) throws {
        let directory = root.resolvingSymlinksInPath().standardizedFileURL
        guard directory.isFileURL,
              let values = try? directory.resourceValues(forKeys: [.isDirectoryKey, .volumeURLKey,
                                                                  .volumeIsLocalKey, .volumeIsInternalKey]),
              values.isDirectory == true, values.volumeIsLocal == true, values.volumeIsInternal == false,
              let volume = values.volume, let session = DASessionCreate(kCFAllocatorDefault),
              let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, volume as CFURL),
              let diskName = DADiskGetBSDName(disk) else {
            throw ShadowPlayError.ssdUnavailable
        }
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw ShadowPlayError.ssdUnavailable }
        defer { close(fd) }
        var filesystem = statfs()
        var details = stat()
        guard fstatfs(fd, &filesystem) == 0, fstat(fd, &details) == 0 else {
            throw ShadowPlayError.ssdUnavailable
        }
        let mountedAt = withUnsafeBytes(of: &filesystem.f_mntonname) {
            String(cString: $0.baseAddress!.assumingMemoryBound(to: CChar.self))
        }
        guard URL(fileURLWithPath: mountedAt).standardizedFileURL.path == volume.standardizedFileURL.path else {
            throw ShadowPlayError.ssdUnavailable
        }
        self.directory = directory
        device = details.st_dev
        self.session = session
        mountSignal = MountSignal(name: String(cString: diskName))

        let pointer = Unmanaged.passUnretained(mountSignal).toOpaque()
        DARegisterDiskUnmountApprovalCallback(session, nil, { disk, context in
            MountSignal.signal(disk, context)
            return nil
        }, pointer)
        DARegisterDiskDisappearedCallback(session, nil, { disk, context in MountSignal.signal(disk, context) }, pointer)
        DASessionSetDispatchQueue(session, queue)
    }

    deinit {
        DASessionSetDispatchQueue(session, nil)
        queue.sync {}
    }

    func checkAvailable() throws {
        guard !mountSignal.unmounting.load(ordering: .acquiring) else { throw ShadowPlayError.ssdUnavailable }
    }
}
