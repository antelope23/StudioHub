import Darwin
import DiskArbitration
import Foundation
import IOKit

/// Identifies the same external volume across reconnects and mount-point changes.
public struct SSDConfiguration: Sendable {
    public let volumeUUID: UUID
    public let relativeRootPath: String
    fileprivate let initialMountURL: URL?

    public init(volumeUUID: UUID, relativeRootPath: String = "") throws {
        let components = relativeRootPath.split(separator: "/")
        guard !relativeRootPath.hasPrefix("/"), !relativeRootPath.utf8.contains(0),
              !components.contains("."), !components.contains("..") else {
            throw StudioMLBridgeError.invalidSSDLocation(relativeRootPath)
        }
        self.volumeUUID = volumeUUID
        self.relativeRootPath = components.joined(separator: "/")
        initialMountURL = nil
    }

    /// Resolves an existing STUDIOHUB_SSD_ROOT to a volume UUID and path on it.
    public init(mountedRoot: URL) throws {
        let root = mountedRoot.resolvingSymlinksInPath().standardizedFileURL
        let keys: Set<URLResourceKey> = [
            .volumeURLKey, .volumeUUIDStringKey, .volumeIsInternalKey, .volumeIsLocalKey, .isDirectoryKey
        ]
        guard root.isFileURL, let values = try? root.resourceValues(forKeys: keys),
              values.isDirectory == true, values.volumeIsLocal == true, values.volumeIsInternal == false,
              let mount = values.volume?.resolvingSymlinksInPath().standardizedFileURL,
              let identifier = values.volumeUUIDString, let uuid = UUID(uuidString: identifier),
              root.pathComponents.starts(with: mount.pathComponents) else {
            throw StudioMLBridgeError.invalidSSDLocation(mountedRoot.path)
        }
        volumeUUID = uuid
        relativeRootPath = root.pathComponents.dropFirst(mount.pathComponents.count).joined(separator: "/")
        initialMountURL = mount
    }

    fileprivate func root(on mount: URL) -> URL? {
        let mount = mount.resolvingSymlinksInPath().standardizedFileURL
        let root = relativeRootPath.isEmpty ? mount : mount.appendingPathComponent(relativeRootPath, isDirectory: true)
        let resolved = root.resolvingSymlinksInPath().standardizedFileURL
        let keys: Set<URLResourceKey> = [.volumeUUIDStringKey, .isDirectoryKey]
        guard resolved.pathComponents.starts(with: mount.pathComponents),
              let values = try? resolved.resourceValues(forKeys: keys),
              values.isDirectory == true, values.volumeUUIDString.flatMap(UUID.init(uuidString:)) == volumeUUID else {
            return nil
        }
        return resolved
    }

    func matchesCacheRoot(_ root: URL) throws -> Bool {
        let fresh = URL(filePath: root.path(percentEncoded: false), directoryHint: .isDirectory)
        let values = try fresh.resourceValues(forKeys: [.volumeURLKey, .volumeUUIDStringKey])
        guard values.volumeUUIDString.flatMap(UUID.init(uuidString:)) == volumeUUID,
              let mount = values.volume?.resolvingSymlinksInPath().standardizedFileURL else { return false }
        let expected = relativeRootPath.isEmpty ? mount : mount.appending(path: relativeRootPath, directoryHint: .isDirectory)
        return fresh.pathComponents == expected.pathComponents
    }
}

// DiskArbitration delivers every callback on the bridge's serial queue.
final class SSDArbitration {
    private final class CallbackContext: @unchecked Sendable {
        weak var owner: SSDArbitration?
    }

    private let session: DASession
    private let queue: DispatchQueue
    let configuration: SSDConfiguration
    private let context = CallbackContext()
    private weak var bridge: StudioMLBridge?
    private var mountContinuation: CheckedContinuation<Void, any Error>?

    init(configuration: SSDConfiguration, bridge: StudioMLBridge) throws {
        guard let session = DASessionCreate(kCFAllocatorDefault) else {
            throw StudioMLBridgeError.diskArbitrationUnavailable
        }
        self.session = session
        self.queue = bridge.queue
        self.configuration = configuration
        self.bridge = bridge
        context.owner = self
    }

    deinit {
        DASessionSetDispatchQueue(session, nil)
        mountContinuation?.resume(throwing: CancellationError())
        // Keep the weak callback context alive for callbacks already enqueued.
        queue.async { [context] in withExtendedLifetime(context) {} }
    }

    func start() {
        let pointer = Unmanaged.passUnretained(context).toOpaque()
        DARegisterDiskAppearedCallback(session, nil, { disk, context in
            SSDArbitration.owner(context)?.observe(disk)
        }, pointer)
        DARegisterDiskDescriptionChangedCallback(session, nil, [kDADiskDescriptionVolumePathKey] as CFArray, { disk, _, context in
            SSDArbitration.owner(context)?.observe(disk)
        }, pointer)
        DARegisterDiskDisappearedCallback(session, nil, { disk, context in
            guard let name = SSDArbitration.deviceName(disk) else { return }
            SSDArbitration.owner(context)?.bridge?.disappearSSD(name)
        }, pointer)
        DARegisterDiskUnmountApprovalCallback(session, nil, { disk, context in
            guard let name = SSDArbitration.deviceName(disk),
                  SSDArbitration.owner(context)?.bridge?.allowsSSDUnmount(name) == false else { return nil }
            return SSDArbitration.busy()
        }, pointer)
        DARegisterDiskEjectApprovalCallback(session, nil, { disk, context in
            guard let name = SSDArbitration.deviceName(disk),
                  SSDArbitration.owner(context)?.bridge?.allowsSSDEject(name) == false else { return nil }
            return SSDArbitration.busy()
        }, pointer)
        DASessionSetDispatchQueue(session, queue)

        if let url = configuration.initialMountURL,
           let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, url as CFURL),
           let volume = snapshot(disk) {
            bridge?.observeSSD(volume)
        } else if let (_, volume) = findVolume() {
            bridge?.observeSSD(volume)
        }
    }

    func mount(deviceName: String?, continuation: CheckedContinuation<Void, any Error>) {
        guard mountContinuation == nil else {
            continuation.resume(throwing: StudioMLBridgeError.mountInProgress)
            return
        }
        guard let (disk, volume) = lookupVolume(deviceName) ?? findVolume() else {
            continuation.resume(throwing: StudioMLBridgeError.ssdOffline)
            return
        }
        bridge?.observeSSD(volume)
        if volume.isMounted {
            if volume.rootURL != nil {
                continuation.resume()
            } else {
                continuation.resume(throwing: StudioMLBridgeError.ssdOffline)
            }
            return
        }
        mountContinuation = continuation
        DADiskMount(disk, nil, DADiskMountOptions(kDADiskMountOptionDefault), { disk, dissenter, context in
            SSDArbitration.owner(context)?.mountFinished(disk, dissenter: dissenter)
        }, Unmanaged.passUnretained(context).toOpaque())
    }

    // Keep a regular file open so an ordinary unmount approved just before
    // launch still has to pass the filesystem's busy check.
    func retainMount(_ volume: SSDStateMachine.Volume, root: URL) throws -> FileHandle {
        let path = root.appendingPathComponent(".venv/bin/python").path(percentEncoded: false)
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard fd != -1 else {
            guard lookupVolume(volume.deviceName)?.1.rootURL == root else {
                throw StudioMLBridgeError.ssdOffline
            }
            throw StudioMLBridgeError.workerUnavailable(path)
        }

        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var filesystem = statfs()
        guard fstatfs(fd, &filesystem) == 0 else { throw StudioMLBridgeError.ssdOffline }
        let mountedDevice = withUnsafeBytes(of: filesystem.f_mntfromname) { bytes in
            String(decoding: bytes.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        guard mountedDevice == "/dev/\(volume.deviceName)" else {
            throw StudioMLBridgeError.invalidSSDLocation(path)
        }
        var attributes = stat()
        guard fstat(fd, &attributes) == 0, attributes.st_mode & S_IFMT == S_IFREG else {
            throw StudioMLBridgeError.workerUnavailable(path)
        }
        return file
    }

    private func mountFinished(_ disk: DADisk, dissenter: DADissenter?) {
        let continuation = mountContinuation
        mountContinuation = nil
        let volume = lookupVolume(Self.deviceName(disk))?.1
        if let volume { bridge?.observeSSD(volume) }
        if volume?.rootURL != nil {
            // Another client may have completed the mount in the meantime.
            continuation?.resume()
        } else if let dissenter {
            continuation?.resume(throwing: StudioMLBridgeError.mountFailed(
                status: DADissenterGetStatus(dissenter),
                message: DADissenterGetStatusString(dissenter) as String?
            ))
        } else {
            continuation?.resume(throwing: StudioMLBridgeError.ssdOffline)
        }
    }

    private func lookupVolume(_ deviceName: String?) -> (DADisk, SSDStateMachine.Volume)? {
        guard let deviceName,
              let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, deviceName),
              let volume = snapshot(disk) else { return nil }
        return (disk, volume)
    }

    // Initial appeared notifications may not have reached the dispatch queue yet.
    private func findVolume() -> (DADisk, SSDStateMachine.Volume)? {
        var iterator: io_iterator_t = 0
        guard let match = IOServiceMatching("IOMedia"),
              IOServiceGetMatchingServices(kIOMainPortDefault, match, &iterator) == KERN_SUCCESS,
              iterator != 0 else { return nil }
        defer { IOObjectRelease(iterator) }
        while case let media = IOIteratorNext(iterator), media != 0 {
            defer { IOObjectRelease(media) }
            if let disk = DADiskCreateFromIOMedia(kCFAllocatorDefault, session, media),
               let volume = snapshot(disk) {
                return (disk, volume)
            }
        }
        return nil
    }

    private func observe(_ disk: DADisk) {
        // The callback can be queued with an older description than a mount lookup.
        guard let description = DADiskCopyDescription(disk) as? [String: Any],
              matchesVolume(description),
              let (_, volume) = lookupVolume(Self.deviceName(disk)) else { return }
        bridge?.observeSSD(volume)
    }

    private func snapshot(_ disk: DADisk) -> SSDStateMachine.Volume? {
        guard let description = DADiskCopyDescription(disk) as? [String: Any],
              matchesVolume(description),
              let deviceName = Self.deviceName(disk) else { return nil }

        let mount = description[kDADiskDescriptionVolumePathKey as String] as? URL
        let whole = DADiskCopyWholeDisk(disk)
        let wholeNames = Self.wholeDiskNames(disk, fallback: whole.flatMap(Self.deviceName))
        let internalKey = kDADiskDescriptionDeviceInternalKey as String
        let isInternal = description[internalKey] as? Bool ??
            wholeNames.lazy.compactMap { name -> Bool? in
                guard let media = DADiskCreateFromBSDName(kCFAllocatorDefault, self.session, name),
                      let info = DADiskCopyDescription(media) as? [String: Any] else { return nil }
                return info[internalKey] as? Bool
            }.first ??
            (try? mount?.resourceValues(forKeys: [.volumeIsInternalKey]).volumeIsInternal)
        guard isInternal == false else { return nil }
        return .init(
            deviceName: deviceName,
            wholeDiskNames: Set(wholeNames),
            isMounted: mount != nil,
            rootURL: mount.flatMap(configuration.root(on:))
        )
    }

    private func matchesVolume(_ description: [String: Any]) -> Bool {
        guard let identifier = description[kDADiskDescriptionVolumeUUIDKey as String],
              CFGetTypeID(identifier as CFTypeRef) == CFUUIDGetTypeID(),
              let uuid = CFUUIDCreateString(kCFAllocatorDefault, (identifier as! CFUUID)) as String?,
              description[kDADiskDescriptionVolumeNetworkKey as String] as? Bool != true else { return false }
        return UUID(uuidString: uuid) == configuration.volumeUUID
    }

    private static func wholeDiskNames(_ disk: DADisk, fallback: String?) -> [String] {
        // DA's whole disk for APFS can be the synthesized container. Walk
        // through it to include the physical device used by eject callbacks.
        var names: [String] = []
        var media = DADiskCopyIOMedia(disk)
        while media != 0 {
            let entry = media
            defer { IOObjectRelease(entry) }
            if IORegistryEntryCreateCFProperty(entry, "Whole" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? Bool == true,
               let name = IORegistryEntryCreateCFProperty(entry, "BSD Name" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? String {
                names.append(name)
            }
            var parent: io_registry_entry_t = 0
            guard IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent) == KERN_SUCCESS else { break }
            media = parent
        }
        if let fallback, !names.contains(fallback) { names.insert(fallback, at: 0) }
        return names
    }

    private static func owner(_ context: UnsafeMutableRawPointer?) -> SSDArbitration? {
        context.flatMap { Unmanaged<CallbackContext>.fromOpaque($0).takeUnretainedValue().owner }
    }

    private static func deviceName(_ disk: DADisk) -> String? {
        DADiskGetBSDName(disk).map { String(cString: $0) }
    }

    private static func busy() -> Unmanaged<DADissenter> {
        let dissenter = DADissenterCreate(
            kCFAllocatorDefault, Int32(truncatingIfNeeded: kDAReturnBusy), "StudioHub render in progress" as CFString
        )
        return .passRetained(dissenter)
    }
}
