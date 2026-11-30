import DiskArbitration
import Foundation

final class SSDUnmountMonitor {
    private final class CallbackContext: Sendable {
        let diskName: String
        let mount: URL
        let onUnmount: @Sendable () -> Void

        init(diskName: String, mount: URL, onUnmount: @escaping @Sendable () -> Void) {
            self.diskName = diskName
            self.mount = mount
            self.onUnmount = onUnmount
        }

        static func notify(disk: DADisk, pointer: UnsafeMutableRawPointer?) {
            guard let pointer, let name = DADiskGetBSDName(disk) else { return }
            let context = Unmanaged<CallbackContext>.fromOpaque(pointer).takeUnretainedValue()
            if context.diskName == String(cString: name) {
                context.onUnmount()
            }
        }

        static func mountChanged(disk: DADisk, pointer: UnsafeMutableRawPointer?) {
            guard let pointer, let name = DADiskGetBSDName(disk) else { return }
            let context = Unmanaged<CallbackContext>.fromOpaque(pointer).takeUnretainedValue()
            guard context.diskName == String(cString: name),
                  let info = DADiskCopyDescription(disk) as? [String: Any] else { return }
            let mount = info[kDADiskDescriptionVolumePathKey as String] as? URL
            if mount?.standardizedFileURL.path != context.mount.path { context.onUnmount() }
        }
    }

    private let session: DASession
    private let context: CallbackContext
    private let queue = DispatchQueue(label: "com.studiohub.library.disk-arbitration")

    init(root: URL, stopOnUnmountRequest: Bool = true, onUnmount: @escaping @Sendable () -> Void) throws {
        guard let volume = try root.resourceValues(forKeys: [.volumeURLKey]).volume,
              let session = DASessionCreate(kCFAllocatorDefault),
              let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, volume as CFURL),
              let name = DADiskGetBSDName(disk)
        else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        self.session = session
        context = CallbackContext(diskName: String(cString: name), mount: volume.standardizedFileURL, onUnmount: onUnmount)
        let pointer = Unmanaged.passUnretained(context).toOpaque()
        if stopOnUnmountRequest {
            DARegisterDiskUnmountApprovalCallback(session, nil, { disk, pointer in
                CallbackContext.notify(disk: disk, pointer: pointer)
                return nil
            }, pointer)
        }
        DARegisterDiskDescriptionChangedCallback(session, nil, [kDADiskDescriptionVolumePathKey] as CFArray, { disk, _, pointer in
            CallbackContext.mountChanged(disk: disk, pointer: pointer)
        }, pointer)
        DARegisterDiskDisappearedCallback(session, nil, { disk, pointer in
            CallbackContext.notify(disk: disk, pointer: pointer)
        }, pointer)
        DASessionSetDispatchQueue(session, queue)
    }

    deinit {
        DASessionSetDispatchQueue(session, nil)
        // Release the callback context after any already-dispatched callbacks.
        queue.async { [context] in withExtendedLifetime(context) {} }
    }
}

func whileSSDIsMounted<Result: Sendable>(
    root: URL, operation: @escaping @Sendable () async throws -> Result
) async throws -> Result {
    let (events, signal) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
    // Watchers and polling have no process to release during approval. An
    // attempted eject can be vetoed while Stem Studio is still rendering.
    let monitor = try SSDUnmountMonitor(root: root, stopOnUnmountRequest: false) { signal.yield(()) }
    defer {
        signal.finish()
        withExtendedLifetime(monitor) {}
    }
    return try await withThrowingTaskGroup(of: Result.self) { group in
        group.addTask {
            for await _ in events { throw SSDBeatAnalysisError.volumeUnavailable }
            throw CancellationError()
        }
        group.addTask(operation: operation)
        defer { group.cancelAll() }
        guard let result = try await group.next() else { throw CancellationError() }
        return result
    }
}
