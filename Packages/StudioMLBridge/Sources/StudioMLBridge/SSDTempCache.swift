import Darwin
import Foundation

/// Held while a producer stages temporary files that must survive cache cleanup.
public final class SSDWorkspaceLease: Sendable {
    private let descriptor: Int32

    public convenience init(root: URL) throws {
        guard root.isFileURL else { throw StudioMLBridgeError.invalidSSDLocation(root.path) }
        let directory = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory != -1 else { throw SSDTempCache.posixError() }
        defer { close(directory) }
        var attributes = stat()
        guard fstat(directory, &attributes) == 0 else { throw SSDTempCache.posixError() }
        try self.init(directory: directory, device: attributes.st_dev, operation: LOCK_SH)
    }

    fileprivate init(directory: Int32, device: dev_t, operation: Int32) throws {
        descriptor = try SSDTempCache.lock(".studiohub-temp.lock", in: directory, device: device, operation: operation)
    }

    deinit { close(descriptor) }
}

enum SSDTempCache {
    // Both names match the worker's shared lock files (studio_worker/storage.py).
    private static let modelLock = "studiohub-model.lock"
    private static let legacyLock = ".studiohub-inference.lock"
    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC

    static func clean(root: URL, expectedDeviceName: String? = nil, configuration: SSDConfiguration? = nil) throws {
        guard root.isFileURL else { throw StudioMLBridgeError.invalidSSDLocation(root.path) }
        let rootFD = open(root.path, directoryFlags)
        guard rootFD != -1 else { throw posixError() }
        defer { close(rootFD) }

        if let expectedDeviceName {
            var filesystem = statfs()
            guard fstatfs(rootFD, &filesystem) == 0 else { throw posixError() }
            let mountedDevice = withUnsafeBytes(of: filesystem.f_mntfromname) {
                String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
            }
            guard mountedDevice == "/dev/\(expectedDeviceName)" else { throw StudioMLBridgeError.ssdOffline }
        }

        var rootAttributes = stat()
        guard fstat(rootFD, &rootAttributes) == 0 else { throw posixError() }
        if let configuration {
            guard try configuration.matchesCacheRoot(root) else { throw StudioMLBridgeError.invalidSSDLocation(root.path) }
            var current = stat()
            guard lstat(root.path, &current) == 0, current.st_dev == rootAttributes.st_dev,
                  current.st_ino == rootAttributes.st_ino else { throw StudioMLBridgeError.ssdOffline }
        }
        let tempFD = openat(rootFD, "tmp", directoryFlags)
        if tempFD == -1, errno == ENOENT { return }
        guard tempFD != -1 else { throw posixError() }
        defer { close(tempFD) }
        var tempAttributes = stat()
        guard fstat(tempFD, &tempAttributes) == 0 else { throw posixError() }
        guard tempAttributes.st_dev == rootAttributes.st_dev else {
            throw StudioMLBridgeError.invalidSSDLocation(root.appending(path: "tmp").path)
        }

        try Task.checkCancellation()
        let workspace = try SSDWorkspaceLease(directory: rootFD, device: rootAttributes.st_dev, operation: LOCK_EX)
        defer { withExtendedLifetime(workspace) {} }
        let model = try lock(modelLock, in: tempFD, device: tempAttributes.st_dev)
        defer { close(model) }
        let legacy = try lock(legacyLock, in: rootFD, device: rootAttributes.st_dev)
        defer { close(legacy) }

        var heldLock = stat()
        guard fstat(model, &heldLock) == 0 else { throw posixError() }
        try visitContents(of: tempFD, device: tempAttributes.st_dev, keeping: heldLock.st_ino, remove: false)
        try visitContents(of: tempFD, device: tempAttributes.st_dev, keeping: heldLock.st_ino, remove: true)
    }

    private static func visitContents(of directory: Int32, device: dev_t, keeping inode: ino_t? = nil,
                                      remove: Bool) throws {
        var passport = stat()
        if fstatat(directory, "SessionPassport/passport.json", &passport, AT_SYMLINK_NOFOLLOW_ANY) == 0,
           passport.st_mode & S_IFMT == S_IFREG {
            throw StudioMLBridgeError.tempContainsSessionPassport
        }
        for name in try names(in: directory) {
            try Task.checkCancellation()
            var attributes = stat()
            if fstatat(directory, name, &attributes, AT_SYMLINK_NOFOLLOW) == -1 {
                if errno != ENOENT { throw posixError() }
                continue
            }
            guard attributes.st_dev == device else { throw POSIXError(.EXDEV) }
            if attributes.st_ino == inode { continue }
            if attributes.st_mode & S_IFMT == S_IFDIR {
                let child = openat(directory, name, directoryFlags)
                if child == -1, errno == ENOENT { continue }
                guard child != -1 else { throw posixError() }
                defer { close(child) }
                var opened = stat()
                guard fstat(child, &opened) == 0 else { throw posixError() }
                guard opened.st_dev == device, opened.st_ino == attributes.st_ino else { throw POSIXError(.ESTALE) }
                try visitContents(of: child, device: device, remove: remove)
                guard remove else { continue }

                var current = stat()
                if fstatat(directory, name, &current, AT_SYMLINK_NOFOLLOW) == -1, errno == ENOENT { continue }
                guard current.st_dev == device, current.st_ino == opened.st_ino else { throw POSIXError(.ESTALE) }
                if unlinkat(directory, name, AT_REMOVEDIR) == -1, errno != ENOENT { throw posixError() }
            } else if remove, unlinkat(directory, name, 0) == -1, errno != ENOENT {
                throw posixError()
            }
        }
    }

    private static func names(in directory: Int32) throws -> [[CChar]] {
        let scanFD = openat(directory, ".", directoryFlags)
        guard scanFD != -1 else { throw posixError() }
        guard let entries = fdopendir(scanFD) else {
            let error = posixError()
            close(scanFD)
            throw error
        }
        defer { closedir(entries) }
        var names: [[CChar]] = []
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let entry = readdir(entries) else {
                if errno != 0 { throw posixError() }
                break
            }
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: &entry.pointee.d_name) { buffer in
                Array(buffer.bindMemory(to: CChar.self).prefix(length + 1))
            }
            if strcmp(name, ".") != 0, strcmp(name, "..") != 0 {
                names.append(name)
            }
        }
        return names
    }

    fileprivate static func lock(_ name: String, in directory: Int32, device: dev_t, operation: Int32 = LOCK_EX) throws -> Int32 {
        let fd = openat(directory, name, O_WRONLY | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd != -1 else { throw posixError() }
        do {
            var attributes = stat()
            guard fstat(fd, &attributes) == 0 else { throw posixError() }
            guard attributes.st_mode & S_IFMT == S_IFREG, attributes.st_dev == device else {
                throw POSIXError(.EINVAL)
            }
            guard flock(fd, operation | LOCK_NB) == 0 else {
                if errno == EWOULDBLOCK { throw StudioMLBridgeError.busy }
                throw posixError()
            }
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    fileprivate static func posixError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}
