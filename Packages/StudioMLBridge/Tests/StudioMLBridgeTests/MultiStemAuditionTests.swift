import AVFAudio
import Foundation
@testable import StudioMLBridge
import Testing

@MainActor
@Test func auditionFindsNestedWAVsAndUsesTheLongestDuration() throws {
    let directory = try fixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let drums = directory.appending(path: "drumsep", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: drums, withIntermediateDirectories: false)
    let vocals = directory.appending(path: "vocals.wav")
    try writeWAV(vocals, frames: 1024) { _ in (0.1, 0.1) }
    try writeWAV(drums.appending(path: "kick.WAV"), frames: 2048) { _ in (0.1, 0.1) }
    try Data().write(to: drums.appending(path: "drums.mid"))
    try FileManager.default.createSymbolicLink(at: directory.appending(path: "alias.wav"), withDestinationURL: vocals)

    let player = MultiStemAuditionPlayer()
    try player.load(directory: directory)

    #expect(player.stems.map(\.name) == ["kick", "vocals"])
    #expect(player.duration == 2048 / testSampleRate)
    player.unload()
    #expect(player.stems.isEmpty)
    #expect(player.duration == 0)
}

@MainActor
@Test func auditionPlaysAndSeeksAllStemsOnTheSameSample() throws {
    let directory = try fixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try writeWAV(directory.appending(path: "bass.wav"), frames: 2048) { index in
        ([79, 545].contains(index) ? 0.4 : 0, 0)
    }
    try writeWAV(directory.appending(path: "piano.wav"), frames: 1536) { index in
        (0, [79, 545].contains(index) ? 0.2 : 0)
    }
    let engine = try offlineEngine()
    let player = MultiStemAuditionPlayer(engine: engine)
    defer { player.unload() }
    try player.load(directory: directory)
    try player.seek(to: 15 / testSampleRate)
    try player.play()
    #expect(player.isPlaying)

    let start = try render(engine)
    expectImpulse(in: start.left, at: 64, level: 0.4)
    expectImpulse(in: start.right, at: 64, level: 0.2)

    try player.seek(to: 512 / testSampleRate)
    #expect(player.isPlaying)
    let seek = try render(engine)
    expectImpulse(in: seek.left, at: 33, level: 0.4)
    expectImpulse(in: seek.right, at: 33, level: 0.2)

    _ = try render(engine)
    player.pause()
    #expect(!player.isPlaying)
    #expect(player.position > 512 / testSampleRate)
}

@MainActor
@Test func auditionAppliesGainAndMasterVolumeAndKeepsMutedTracksSilentWhenSoloed() throws {
    let directory = try fixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try writeWAV(directory.appending(path: "bass.wav"), frames: Int(testSampleRate)) { _ in (0.4, 0) }
    try writeWAV(directory.appending(path: "drums.wav"), frames: Int(testSampleRate)) { _ in (0, 0.2) }
    let engine = try offlineEngine()
    let player = MultiStemAuditionPlayer(engine: engine)
    defer { player.unload() }
    try player.load(directory: directory)
    let bass = try #require(player.stems.first).id
    let drums = try #require(player.stems.last).id

    player.setGain(0.5, for: bass)
    player.setVolume(0.5)
    try player.play()
    try expectLevel(engine, left: 0.1, right: 0.1)

    player.setGain(0.25, for: bass)
    player.setVolume(0.75)
    try expectLevel(engine, left: 0.075, right: 0.15)
    player.setSolo(true, for: bass)
    try expectLevel(engine, left: 0.075, right: 0)
    player.setMute(true, for: bass)
    try expectLevel(engine, left: 0, right: 0)
    player.setSolo(true, for: drums)
    try expectLevel(engine, left: 0, right: 0.15)
    player.setMute(false, for: bass)
    try expectLevel(engine, left: 0.075, right: 0.15)
}

@MainActor
@Test func auditionSkipsEndedStemsAndCanRestartAfterTheLongestOneEnds() throws {
    let directory = try fixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try writeWAV(directory.appending(path: "bass.wav"), frames: 128) { _ in (0.4, 0) }
    try writeWAV(directory.appending(path: "drums.wav"), frames: 1024) { _ in (0, 0.2) }
    let engine = try offlineEngine()
    let player = MultiStemAuditionPlayer(engine: engine)
    defer { player.unload() }
    try player.load(directory: directory)
    try player.seek(to: 768 / testSampleRate)
    try player.play()
    let tail = try render(engine)
    #expect(tail.left.allSatisfy { abs($0) < 0.0001 })
    #expect(abs(tail.right[128] - 0.2) < 0.0001)
    _ = try render(engine)
    player.refreshPosition()
    #expect(player.position == player.duration)
    #expect(!player.isPlaying)

    try player.play()
    #expect(player.position == 0)
    let start = try render(engine)
    #expect(abs(start.left[64] - 0.4) < 0.0001)
    #expect(abs(start.right[64] - 0.2) < 0.0001)

    try player.seek(to: (1024 - 0.25) / testSampleRate)
    let finalFrame = try render(engine)
    expectImpulse(in: finalFrame.right, at: 0, level: 0.2)
}

@MainActor
@Test func auditionPreservesTheLoadedProjectIfReplacementContainsAnInvalidWAV() throws {
    let directory = try fixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let vocals = directory.appending(path: "vocals.wav")
    try writeWAV(vocals, frames: 1024) { _ in (0.1, 0.1) }
    let player = MultiStemAuditionPlayer()
    try player.load(directory: directory)
    let snapshot = player.stems

    try Data("invalid".utf8).write(to: directory.appending(path: "bad.wav"))
    #expect(throws: (any Error).self) { try player.load(directory: directory) }
    #expect(player.stems == snapshot)
}

private let testSampleRate = 44_100.0
private let renderFrames: AVAudioFrameCount = 256

private func fixtureDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    return directory
}

private func writeWAV(_ url: URL, frames: Int, sample: (Int) -> (Float, Float)) throws {
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: testSampleRate, channels: 2))
    var settings = format.settings
    settings[AVLinearPCMIsNonInterleaved] = false
    let file = try AVAudioFile(forWriting: url, settings: settings)
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
    let channels = try #require(buffer.floatChannelData)
    buffer.frameLength = AVAudioFrameCount(frames)
    for index in 0..<frames {
        (channels[0][index], channels[1][index]) = sample(index)
    }
    try file.write(from: buffer)
}

private func offlineEngine() throws -> AVAudioEngine {
    let engine = AVAudioEngine()
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: testSampleRate, channels: 2))
    try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: renderFrames)
    return engine
}

private func render(_ engine: AVAudioEngine) throws -> (left: [Float], right: [Float]) {
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: renderFrames))
    let status = try engine.renderOffline(renderFrames, to: buffer)
    try #require(status == .success)
    let channels = try #require(buffer.floatChannelData)
    let count = Int(buffer.frameLength)
    return (Array(UnsafeBufferPointer(start: channels[0], count: count)),
            Array(UnsafeBufferPointer(start: channels[1], count: count)))
}

private func expectImpulse(in samples: [Float], at frame: Int, level: Float) {
    #expect(samples.indices.filter { abs(samples[$0]) > 0.0001 } == [frame])
    #expect(abs(samples[frame] - level) < 0.0001)
}

private func expectLevel(_ engine: AVAudioEngine, left: Float, right: Float) throws {
    // The mixer ramps changes in volume. Give it up to 4096 rendered frames to settle.
    var actual: (left: Float, right: Float) = (0, 0)
    for _ in 0..<(4096 / renderFrames) {
        let audio = try render(engine)
        actual = (try #require(audio.left.last), try #require(audio.right.last))
        if abs(actual.left - left) < 0.0001 && abs(actual.right - right) < 0.0001 { return }
    }
    Issue.record("Rendered levels \(actual), expected (\(left), \(right))")
}

@MainActor
@Test func comparisonKeepsBothTakesOnTheSameSampleAcrossAnABSwitch() throws {
    let directory = try fixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let original = directory.appending(path: "Original.wav")
    let processed = directory.appending(path: "Final.wav")
    try writeWAV(original, frames: 40_000) { ($0 == 200 + 6144 ? 0.4 : 0, 0) }
    try writeWAV(processed, frames: 8192) { (0, $0 == 79 ? 0.3 : 0) }

    let engine = try offlineEngine()
    let player = MultiStemAuditionPlayer(engine: engine)
    defer { player.unload() }
    try player.loadComparison(original: original, result: processed, originalFrames: 200..<8392)
    #expect(player.duration == 8192 / testSampleRate)
    try player.play()
    let first = try render(engine)
    expectImpulse(in: first.right, at: 79, level: 0.3)
    player.soloOnly(original)
    #expect(player.isPlaying)
    for _ in 1..<24 { _ = try render(engine) }
    let switched = try render(engine)
    expectImpulse(in: switched.left, at: 0, level: 0.4)
}

@Test func matcherFindsTheSameTwentySecondPhraseInLongInputs() throws {
    let directory = try fixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appending(path: "verse.wav")
    let rate = Int(testSampleRate)
    try writeWAV(file, frames: rate * 30) { frame in
        let amplitude: Float = (5 * rate ..< 25 * rate).contains(frame) ? 0.5 : 0.01
        return (amplitude, amplitude)
    }
    #expect(try MatcherExcerpt.frames(in: file) == Int64(5 * rate)..<Int64(25 * rate))
}

@MainActor
@Test func matcherStillPlaysThePublishedWAVWhenTheOriginalHasMoved() async throws {
    let directory = try fixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let processed = directory.appending(path: "preview.wav")
    let original = directory.appending(path: "moved.wav")
    try writeWAV(processed, frames: 2048) { _ in (0.25, 0.1) }
    let object: [String: Any] = [
        "output_dir": directory.path, "progress": 1,
        "artifacts": [["role": "mix_preview", "path": processed.path, "media_type": "audio/wav"]]
    ]
    let output = try JSONDecoder().decode(WorkerV3Result.self, from: JSONSerialization.data(withJSONObject: object))
    let render = VocalRenderResult(result: output, request: .init(input: original,
        operation: .mixMatcher(.init(reference: original, scope: .vocal))))
    let engine = try offlineEngine()
    let player = MultiStemAuditionPlayer(engine: engine)
    defer { player.unload() }
    let diagnostic = try await render.prepareAudition(player)
    #expect(diagnostic?.isEmpty == false)
    #expect(render.main.id == processed)
    #expect(player.stems.map(\.id) == [processed])
    try player.play()
    try expectLevel(engine, left: 0.25, right: 0.1)
}

@MainActor
@Test func auditionWaitsForItsFirstValidRenderTimestamp() throws {
    let directory = try fixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appending(path: "preview.wav")
    try writeWAV(file, frames: 4096) { _ in (0.25, 0) }
    let engine = try offlineEngine()
    let player = MultiStemAuditionPlayer(engine: engine)
    defer { player.unload() }
    try player.load(files: [file])
    try player.play()
    player.refreshPosition()
    #expect(player.isPlaying)
    #expect(player.position == 0)
    _ = try render(engine)
    _ = try render(engine)
    player.refreshPosition()
    #expect(player.position > 0)
}
