import DiskArbitration
import Foundation

final class SSDUnmountMonitor {
    private final class CallbackContext {
        let diskName: String
        let onUnmount: @Sendable () -> Void

        init(diskName: String, onUnmount: @escaping @Sendable () -> Void) {
            self.diskName = diskName
            self.onUnmount = onUnmount
        }

        static func notify(disk: DADisk, pointer: UnsafeMutableRawPointer?) {
            guard let pointer, let name = DADiskGetBSDName(disk) else { return }
            let context = Unmanaged<CallbackContext>.fromOpaque(pointer).takeUnretainedValue()
            if context.diskName == String(cString: name) {
                context.onUnmount()
            }
        }
    }

    private let session: DASession
    private let context: CallbackContext
    private let queue = DispatchQueue(label: "com.studiohub.library.disk-arbitration")

    init(root: URL, onUnmount: @escaping @Sendable () -> Void) throws {
        guard let volume = try root.resourceValues(forKeys: [.volumeURLKey]).volume,
              let session = DASessionCreate(kCFAllocatorDefault),
              let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, volume as CFURL),
              let name = DADiskGetBSDName(disk)
        else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        self.session = session
        context = CallbackContext(diskName: String(cString: name), onUnmount: onUnmount)
        let pointer = Unmanaged.passUnretained(context).toOpaque()
        DARegisterDiskUnmountApprovalCallback(session, nil, { disk, pointer in
            CallbackContext.notify(disk: disk, pointer: pointer)
            return nil
        }, pointer)
        DARegisterDiskDisappearedCallback(session, nil, { disk, pointer in
            CallbackContext.notify(disk: disk, pointer: pointer)
        }, pointer)
        DASessionSetDispatchQueue(session, queue)
    }

    deinit {
        DASessionSetDispatchQueue(session, nil)
        // Finish any callback already dispatched before releasing its context.
        queue.sync {}
    }
}

func whileSSDIsMounted<Result: Sendable>(
    root: URL, operation: @escaping @Sendable () async throws -> Result
) async throws -> Result {
    let (events, signal) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
    let monitor = try SSDUnmountMonitor(root: root) { signal.yield(()) }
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
