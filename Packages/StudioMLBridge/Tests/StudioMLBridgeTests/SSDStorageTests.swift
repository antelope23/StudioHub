import Darwin
import Foundation
@testable import StudioMLBridge
import Testing

@Test func ssdInventoryFindsNestedVoiceCheckpointsAndNAMProfiles() throws {
    try withSSDFixture { root in
        let voices = root.appending(path: "models/rvc_voices")
        try writeFixture(voices.appending(path: "choir/bass.PTH"))
        try writeFixture(voices.appending(path: "choir/manifest.json"))
        try writeFixture(voices.appending(path: "archived/choir/deep.pth"))
        let nam = root.appending(path: "models/vocal_strip_rt/preamp/capture.nam")
        try writeFixture(nam)
        try writeFixture(root.appending(path: "outputs/result.wav"))
        try FileManager.default.createSymbolicLink(at: voices.appending(path: "outside.pth"),
                                                   withDestinationURL: nam)

        let inventory = try SSDStorageInventory.read(root: root)

        #expect(inventory.rvcVoices.map(\.lastPathComponent) == ["bass.PTH"])
        #expect(inventory.namProfiles.map(\.lastPathComponent) == ["capture.nam"])
        #expect(inventory.rvcVoicesDirectory?.path == voices.path)
        #expect(inventory.folders[.models]?.bytes ?? 0 >= 8192)
        #expect(inventory.folders[.outputs]?.bytes ?? 0 >= 4096)
        #expect(inventory.folders[.temp] == nil)
    }
}

@Test func cacheCleanupKeepsItsDirectoryAndLockAndDoesNotFollowLinks() throws {
    try withSSDFixture { root in
        let temp = root.appending(path: "tmp", directoryHint: .isDirectory)
        let cacheFile = temp.appending(path: "old session/chunks.dat")
        let output = root.appending(path: "outputs/finished.wav")
        try writeFixture(cacheFile)
        try writeFixture(output)
        try FileManager.default.createSymbolicLink(at: temp.appending(path: "old session/outputs"),
                                                   withDestinationURL: output.deletingLastPathComponent())
        let lock = temp.appending(path: "studiohub-model.lock")
        try Data().write(to: lock)
        var originalLock = stat()
        try #require(lstat(lock.path, &originalLock) == 0)

        try SSDTempCache.clean(root: root)

        #expect(!FileManager.default.fileExists(atPath: cacheFile.path))
        #expect(FileManager.default.fileExists(atPath: output.path))
        var currentLock = stat()
        try #require(lstat(lock.path, &currentLock) == 0)
        #expect(originalLock.st_ino == currentLock.st_ino)
        #expect(try SSDStorageInventory.read(root: root).folders[.temp]?.bytes == 0)
    }
}

@Test func cacheCleanupRejectsALinkInPlaceOfTheTempDirectory() throws {
    try withSSDFixture { root in
        let output = root.appending(path: "outputs/finished.wav")
        try writeFixture(output)
        try FileManager.default.createSymbolicLink(at: root.appending(path: "tmp"),
                                                   withDestinationURL: output.deletingLastPathComponent())

        #expect(throws: POSIXError(.ELOOP)) { try SSDTempCache.clean(root: root) }
        #expect(FileManager.default.fileExists(atPath: output.path))
    }
}

@Test func cacheCleanupRespectsBothWorkerLocks() throws {
    try withSSDFixture { root in
        let input = root.appending(path: "tmp/chunks.dat")
        try writeFixture(input)
        for path in ["tmp/studiohub-model.lock", ".studiohub-inference.lock", ".studiohub-temp.lock"] {
            let fd = open(root.appending(path: path).path, O_WRONLY | O_CREAT, 0o600)
            try #require(fd != -1)
            defer { close(fd) }
            try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)

            #expect(throws: StudioMLBridgeError.busy) { try SSDTempCache.clean(root: root) }
            #expect(FileManager.default.fileExists(atPath: input.path))
        }
    }
}

@Test func cacheCleanupPreservesAProjectWithASavedSessionPassport() throws {
    try withSSDFixture { root in
        let passport = root.appending(path: "tmp/recording/SessionPassport/passport.json")
        let cacheFile = root.appending(path: "tmp/inference/chunks.dat")
        try writeFixture(passport)
        try writeFixture(cacheFile)

        #expect(throws: StudioMLBridgeError.tempContainsSessionPassport) { try SSDTempCache.clean(root: root) }
        #expect(FileManager.default.fileExists(atPath: passport.path))
        #expect(FileManager.default.fileExists(atPath: cacheFile.path))
    }
}

private func withSSDFixture(_ body: (URL) throws -> Void) throws {
    let manager = FileManager.default
    let fixture = manager.temporaryDirectory.appending(path: "StudioHub-\(UUID())", directoryHint: .isDirectory)
    try manager.createDirectory(at: fixture, withIntermediateDirectories: false)
    defer { try? manager.removeItem(at: fixture) }
    // Foundation uses /var for user temp URLs, which still contains a symlink.
    let path = try #require(realpath(fixture.path, nil))
    defer { free(path) }
    let root = URL(fileURLWithPath: String(cString: path), isDirectory: true)
    try body(root)
}

private func writeFixture(_ file: URL) throws {
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(repeating: 0xA7, count: 8192).write(to: file)
}
