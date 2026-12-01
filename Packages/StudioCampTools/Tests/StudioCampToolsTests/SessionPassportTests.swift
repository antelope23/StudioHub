import CoreGraphics
import Foundation
import GRDB
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import StudioCampTools

@Test func passportRoundTripsEveryFieldAndSupportsMissingMetadata() throws {
    let passport = SessionPassport(
        id: try #require(UUID(uuidString: "FF990385-A023-40C1-8862-07A7F0AFC930")),
        trackTitle: "Ночной дубль", createdAt: Date(timeIntervalSinceReferenceDate: 827_320_125.125),
        key: "F♯ minor", bpm: 145.75, sampleRate: 48_000,
        micModel: "Neumann U87", preampGain: "+34 dB", uadChainNotes: "Unison → 1176",
        dawChainNotes: "Pitch correction → de-esser", deliveryNotes: "Quiet verse\nDouble the hook",
        linkedLyricsFilename: "lyrics.txt", screenshotFilename: "chain.png",
        projectFolderPath: "/Volumes/Camp SSD/Night Take"
    )
    let minimal = SessionPassport(trackTitle: "Untitled", projectFolderPath: "/Volumes/Camp SSD/Draft")

    for original in [passport, minimal] {
        let data = try JSONEncoder().encode(original)
        #expect(try JSONDecoder().decode(SessionPassport.self, from: data) == original)
    }
}

@Test func passportExportsTheManifestScreenshotLyricsAndMarkdown() async throws {
    let fixture = try PassportFixture()
    defer { fixture.remove() }
    let store = SessionPassportStore(ssdRoot: fixture.ssd)
    let passport = fixture.passport("Night Take", notes: "Double the hook")
    let png = try passportPNG(red: 1)
    let lyrics = "Куплет\nПрипев 🎙️"

    let saved = try await store.save(passport, assets: .init(screenshotPNG: png, lyricsText: lyrics))
    let json = try Data(contentsOf: fixture.export.appending(path: "passport.json"))
    #expect(try JSONDecoder().decode(SessionPassport.self, from: json) == saved)
    #expect(saved.id == passport.id)
    #expect(saved.screenshotFilename == "chain.png")
    #expect(saved.linkedLyricsFilename == "lyrics.txt")
    #expect(try Data(contentsOf: fixture.export.appending(path: "chain.png")) == png)
    #expect(try String(contentsOf: fixture.export.appending(path: "lyrics.txt"), encoding: .utf8) == lyrics)
    let readme = try String(contentsOf: fixture.export.appending(path: "README.md"), encoding: .utf8)
    for item in ["Night Take", "Neumann U87", "+34 dB", "1176", "De-esser",
                 "48000 Гц", "Double the hook", "![Снимок цепочки плагинов](chain.png)", "[Текст сессии](lyrics.txt)"] {
        #expect(readme.contains(item))
    }
    #expect(FileManager.default.fileExists(atPath: fixture.ssd.appending(path: "SessionPassports.sqlite").path))
}

@Test func reopeningFindsTitleSubstringsOnSSDAndKeepsEarlierSnapshots() async throws {
    let fixture = try PassportFixture()
    defer { fixture.remove() }
    let store = SessionPassportStore(ssdRoot: fixture.ssd)
    let earlierPNG = try passportPNG(red: 0)
    let first = try await store.save(
        fixture.passport("Ночной Café Take", at: 100),
        assets: .init(screenshotPNG: earlierPNG, lyricsText: "Original hook")
    )
    let extra = fixture.export.appending(path: "Engineer.txt")
    try Data("Keep this".utf8).write(to: extra)
    let second = try await store.save(fixture.passport("Night \"A\" 100%", at: 200, notes: "cafe"))

    #expect(!FileManager.default.fileExists(atPath: fixture.export.appending(path: "chain.png").path))
    #expect(!FileManager.default.fileExists(atPath: fixture.export.appending(path: "lyrics.txt").path))
    #expect(try String(contentsOf: extra, encoding: .utf8) == "Keep this")
    let latest = try Data(contentsOf: fixture.export.appending(path: "passport.json"))
    #expect(try JSONDecoder().decode(SessionPassport.self, from: latest) == second)
    #expect(second.screenshotFilename == nil)
    #expect(second.linkedLyricsFilename == nil)

    let reopened = SessionPassportStore(ssdRoot: fixture.ssd)
    #expect(try await reopened.search().map(\.id) == [second.id, first.id])
    #expect(try await reopened.search("  ЧНОЙ CAFE ").map(\.id) == [first.id])
    #expect(try await reopened.search("fe").map(\.id) == [first.id])
    #expect(try await reopened.search("\"A\" 100%").map(\.id) == [second.id])
    #expect(try await reopened.search("%").map(\.id) == [second.id])
    #expect(try await reopened.search("missing").isEmpty)
    #expect(try await reopened.search(limit: 1).map(\.id) == [second.id])
    #expect(try await reopened.assets(for: first.id) == .init(screenshotPNG: earlierPNG, lyricsText: "Original hook"))
}

@Test func aBlockedExportRollsBackTheIndexAndCanBeRetried() async throws {
    let fixture = try PassportFixture()
    defer { fixture.remove() }
    let store = SessionPassportStore(ssdRoot: fixture.ssd)
    let passport = fixture.passport("Retry")
    let blocker = Data("Existing file".utf8)
    try blocker.write(to: fixture.export)

    await #expect(throws: SessionPassportStoreError.exportLocationOccupied) {
        try await store.save(passport)
    }
    #expect(try await store.search().isEmpty)
    #expect(try Data(contentsOf: fixture.export) == blocker)
    try FileManager.default.removeItem(at: fixture.export)

    #expect(try await store.save(passport) == passport)
    #expect(try await store.search().map(\.id) == [passport.id])
}

@Test func aMissingSSDLeavesTheProjectUnmodified() async throws {
    let fixture = try PassportFixture()
    defer { fixture.remove() }
    let store = SessionPassportStore(ssdRoot: fixture.ssd)
    try FileManager.default.removeItem(at: fixture.ssd)

    await #expect(throws: SessionPassportStoreError.ssdUnavailable) {
        try await store.save(fixture.passport("Missing SSD"))
    }
    #expect(!FileManager.default.fileExists(atPath: fixture.export.path))
    #expect(!FileManager.default.fileExists(atPath: fixture.ssd.path))
}

@Test func anExistingUnmanagedPassportReadmeIsPreserved() async throws {
    let fixture = try PassportFixture()
    defer { fixture.remove() }
    let store = SessionPassportStore(ssdRoot: fixture.ssd)
    try FileManager.default.createDirectory(at: fixture.export, withIntermediateDirectories: false)
    let readme = fixture.export.appending(path: "README.md")
    try "Engineer notes".write(to: readme, atomically: false, encoding: .utf8)

    await #expect(throws: SessionPassportStoreError.exportLocationOccupied) {
        try await store.save(fixture.passport("Protect existing notes"))
    }
    #expect(try String(contentsOf: readme, encoding: .utf8) == "Engineer notes")
    #expect(try await store.search().isEmpty)
}

@Test func aCommitFailureRestoresThePreviousProjectExport() async throws {
    let fixture = try PassportFixture()
    defer { fixture.remove() }
    let store = SessionPassportStore(ssdRoot: fixture.ssd)
    let png = try passportPNG(red: 0)
    let first = try await store.save(fixture.passport("First take"), assets: .init(screenshotPNG: png, lyricsText: "Old lyrics"))
    let rejected = fixture.passport("Rejected take")

    let database = try DatabaseQueue(path: fixture.ssd.appending(path: "SessionPassports.sqlite").path)
    try await database.write { db in
        try db.execute(sql: """
            CREATE TABLE test_parent (id TEXT PRIMARY KEY);
            CREATE TABLE test_child (id TEXT REFERENCES test_parent (id) DEFERRABLE INITIALLY DEFERRED);
            CREATE TRIGGER reject_passport_at_commit AFTER INSERT ON session_passports
            WHEN new.id = '\(rejected.id.uuidString)' BEGIN
                INSERT INTO test_child (id) VALUES (new.id);
            END;
            """)
    }
    await #expect(throws: DatabaseError.self) {
        try await store.save(rejected)
    }
    let manifest = try Data(contentsOf: fixture.export.appending(path: "passport.json"))
    #expect(try JSONDecoder().decode(SessionPassport.self, from: manifest) == first)
    #expect(try Data(contentsOf: fixture.export.appending(path: "chain.png")) == png)
    #expect(try String(contentsOf: fixture.export.appending(path: "lyrics.txt"), encoding: .utf8) == "Old lyrics")
    #expect(try await store.search().map(\.id) == [first.id])
    #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.project.path) == ["SessionPassport"])
}

@Test func concurrentSavesOnAFreshIndexKeepEachTakeAndOneCompleteProjectExport() async throws {
    let fixture = try PassportFixture()
    defer { fixture.remove() }
    let passports = (1...8).map { fixture.passport("Take \($0)", at: TimeInterval($0)) }
    let png = try passportPNG(red: 1)

    try await withThrowingTaskGroup(of: Void.self) { group in
        for passport in passports {
            group.addTask {
                let store = SessionPassportStore(ssdRoot: fixture.ssd)
                try await store.save(passport, assets: .init(screenshotPNG: png, lyricsText: passport.trackTitle))
            }
        }
        try await group.waitForAll()
    }

    let store = SessionPassportStore(ssdRoot: fixture.ssd)
    #expect(Set(try await store.search("take").map(\.id)) == Set(passports.map(\.id)))
    let manifest = try Data(contentsOf: fixture.export.appending(path: "passport.json"))
    let exported = try JSONDecoder().decode(SessionPassport.self, from: manifest)
    let lyrics = try String(contentsOf: fixture.export.appending(path: "lyrics.txt"), encoding: .utf8)
    #expect(lyrics == exported.trackTitle)
    #expect(try await store.assets(for: exported.id) == .init(screenshotPNG: png, lyricsText: lyrics))
    #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.project.path) == ["SessionPassport"])
}

@Test func savingCapturesOnlyTheSelectedWindowAndCanProceedWithoutPermission() async throws {
    let fixture = try PassportFixture()
    defer { fixture.remove() }
    let store = SessionPassportStore(ssdRoot: fixture.ssd)
    let window = SessionPassportWindow(id: 42, processID: 512, applicationName: "Logic Pro", title: "Vocal Chain")
    let denied = PassportCaptureStub(window: window, result: .failure(.permissionDenied))
    let passport = fixture.passport("Vocal Take")

    await #expect(throws: SessionPassportCaptureError.permissionDenied) {
        try await store.captureAndSave(passport, window: window, lyricsText: nil, using: denied)
    }
    #expect(!FileManager.default.fileExists(atPath: fixture.export.path))
    let withoutScreenshot = try await store.captureAndSave(passport, window: nil, lyricsText: nil, using: denied)
    #expect(withoutScreenshot.screenshotFilename == nil)

    let png = try passportPNG(red: 1)
    let permitted = PassportCaptureStub(window: window, result: .success(png))
    let captured = try await store.captureAndSave(
        fixture.passport("Vocal Take Two"), window: window, lyricsText: nil, using: permitted
    )
    #expect(try await store.assets(for: captured.id)?.screenshotPNG == png)
}

private struct PassportFixture {
    let base: URL
    let ssd: URL
    let project: URL

    init() throws {
        base = try makeCampTestDirectory()
        ssd = base.appending(path: "Studio SSD", directoryHint: .isDirectory)
        project = base.appending(path: "Logic Project", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: ssd, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
    }

    var export: URL { project.appending(path: "SessionPassport", directoryHint: .isDirectory) }

    func passport(_ title: String, at timestamp: TimeInterval = 300, notes: String = "") -> SessionPassport {
        SessionPassport(
            trackTitle: title, createdAt: Date(timeIntervalSinceReferenceDate: timestamp),
            key: "F♯ minor", bpm: 145.75, sampleRate: 48_000,
            micModel: "Neumann U87", preampGain: "+34 dB", uadChainNotes: "1176",
            dawChainNotes: "De-esser", deliveryNotes: notes, projectFolderPath: project.path
        )
    }

    func remove() { try? FileManager.default.removeItem(at: base) }
}

private struct PassportCaptureStub: SessionPassportWindowCapturing {
    let window: SessionPassportWindow
    let result: Result<Data, SessionPassportCaptureError>

    @MainActor func requestPermission() -> Bool {
        if case .success = result { return true }
        return false
    }

    func availableWindows() async throws -> [SessionPassportWindow] { [window] }

    func capturePNG(of selected: SessionPassportWindow) async throws -> Data {
        #expect(selected == window)
        return try result.get()
    }
}

private func passportPNG(red: CGFloat) throws -> Data {
    let context = try #require(CGContext(
        data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    context.setFillColor(red: red, green: 0, blue: 0, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
    let image = try #require(context.makeImage())
    let data = NSMutableData()
    let output = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(output, image, nil)
    try #require(CGImageDestinationFinalize(output))
    return data as Data
}
