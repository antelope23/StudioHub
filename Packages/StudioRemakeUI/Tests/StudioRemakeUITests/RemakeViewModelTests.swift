import Foundation
import Testing
@testable import StudioRemakeUI

@MainActor
@Test func selectingAudioRequiresARegularLocalFile() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let audio = directory.appendingPathComponent("Вокал.wav")
    let model = RemakeViewModel { _, _ in try loadManifestFixture() }

    model.selectSource(directory)
    #expect(!model.canBuild)
    model.selectSource(audio)
    #expect(!model.canBuild)
    try Data().write(to: audio)
    model.selectSource(audio)
    #expect(model.canBuild)
    #expect(model.sourceURL == audio)
    #expect(model.errorMessage == nil)
}

@MainActor
@Test func buildReportsProgressThenPublishesManifest() async throws {
    let manifest = try loadManifestFixture()
    let finish = AsyncStream<Void>.makeStream()
    let requests = AsyncStream<RemakeRequestConfig>.makeStream()
    let model = RemakeViewModel(sourceURL: manifest.sourceURL, dawTarget: .flStudio, hookBars: .sixteen) {
        request, report in
        requests.continuation.yield(request)
        requests.continuation.finish()
        await report(RemakeBuildProgress(fractionCompleted: 0.5, estimatedTimeRemaining: 12))
        for await _ in finish.stream {}
        return manifest
    }

    model.startBuild()
    await assertEventually { model.progress?.fractionCompleted == 0.5 }
    #expect(model.progress?.estimatedTimeRemaining == 12)
    #expect(model.isBuilding)
    finish.continuation.finish()
    var iterator = requests.stream.makeAsyncIterator()
    let request = try #require(await iterator.next())
    #expect(request.sourceURL == manifest.sourceURL)
    #expect(request.scope == .hookLoop)
    #expect(request.hookBars == .sixteen)
    #expect(request.dawTarget == .flStudio)
    await assertEventually { model.manifest == manifest && !model.isBuilding }
}

@MainActor
@Test func cancellationWaitsForBuilderAndDiscardsItsLateResult() async throws {
    let manifest = try loadManifestFixture()
    let gate = RenderGate()
    let model = RemakeViewModel(sourceURL: manifest.sourceURL, scope: .fullTrack, hookBars: .eight) {
        request, report in
        #expect(request.hookBars == nil)
        await gate.wait()
        #expect(Task.isCancelled)
        await report(RemakeBuildProgress(fractionCompleted: 1))
        return manifest
    }

    model.startBuild()
    await assertEventually { await gate.calls == 1 }
    model.cancelBuild()
    model.startBuild()
    #expect(model.isCancelling)
    #expect(!model.canBuild)
    await gate.release()
    await assertEventually { !model.isBuilding }
    #expect(await gate.calls == 1)
    #expect(model.manifest == nil)
    #expect(model.errorMessage == nil)
    #expect(model.canBuild)
}

@MainActor
@Test func clearingSSDResultsPreventsAnInFlightBuildFromRestoringTheKit() async throws {
    let manifest = try loadManifestFixture()
    let gate = RenderGate()
    let model = RemakeViewModel(sourceURL: manifest.sourceURL) { _, _ in
        await gate.wait()
        return manifest
    }
    model.startBuild()
    await assertEventually { await gate.calls == 1 }
    model.clearResult()
    await gate.release()
    await model.waitForBuild()
    #expect(model.manifest == nil)
    #expect(model.canBuild)
}

private actor RenderGate {
    private(set) var calls = 0
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
        calls += 1
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        continuation?.resume()
        continuation = nil
    }
}

@MainActor
func assertEventually(
    _ condition: () async -> Bool,
    sourceLocation: SourceLocation = #_sourceLocation
) async {
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    while ContinuousClock.now < deadline {
        if await condition() { return }
        try? await Task.sleep(for: .milliseconds(5))
    }
    Issue.record("Condition was not satisfied within two seconds", sourceLocation: sourceLocation)
}

@MainActor
@Test func failedRebuildDoesNotPresentThePreviousKitAsItsResult() async throws {
    let previous = try loadManifestFixture()
    let model = RemakeViewModel(manifest: previous) { _, _ in
        throw CocoaError(.fileReadCorruptFile)
    }

    model.startBuild()
    #expect(model.manifest == nil)
    await model.waitForBuild()

    #expect(!model.isBuilding)
    #expect(model.canBuild)
    #expect(model.manifest == nil)
    #expect(model.errorMessage == "Не удалось собрать Remake Kit.")
    #expect(model.errorDetails == CocoaError(.fileReadCorruptFile).localizedDescription)
}
