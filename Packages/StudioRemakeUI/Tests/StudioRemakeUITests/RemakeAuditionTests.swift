import AppKit
import AVFoundation
import Foundation
import Testing
@testable import StudioRemakeUI

@MainActor
@Test func wavAuditionProducesAudioThenStopsOnSecondClick() throws {
    let directory = try makeAuditionDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("Vocal Bar 1.wav")
    try writeWAV(to: url)
    let (engine, buffer) = try makeOfflineEngine()
    let player = RemakeChipAuditionPlayer(engine: engine)
    let chip = auditionChip(url, role: .vocalBar1, category: .audioGuide)

    player.toggle(chip)
    #expect(player.activeChipID == chip.id)
    #expect(try renderedPeak(engine, buffer) > 0.1)
    player.toggle(chip)
    #expect(player.activeChipID == nil)
    #expect(!engine.isRunning)
}

@MainActor
@Test func switchingFromWAVToMIDIRendersAChordAndClearsAtEnd() async throws {
    let directory = try makeAuditionDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let wavURL = directory.appendingPathComponent("Kick Shot.wav")
    let midiURL = directory.appendingPathComponent("Chords.mid")
    try writeWAV(to: wavURL)
    try smf(tracks: [[
        0, 0x90, 60, 100, 0, 64, 100, 0, 67, 100,
        96, 60, 0, 0, 64, 0, 0, 67, 0, 0, 0xFF, 0x2F, 0,
    ]]).write(to: midiURL)
    let (engine, buffer) = try makeOfflineEngine()
    let player = RemakeChipAuditionPlayer(engine: engine)
    let wav = auditionChip(wavURL, role: .kickShot, category: .oneShot)
    let midi = auditionChip(midiURL, role: .chords, category: .midi)

    player.toggle(wav)
    player.toggle(midi)
    #expect(player.activeChipID == midi.id)
    await assertEventually { engine.isRunning && player.activeChipID == midi.id }
    #expect(try renderedPeak(engine, buffer) > 0.06)
    for _ in 0..<32 { _ = try renderedPeak(engine, buffer) }
    await assertEventually { player.activeChipID == nil && !engine.isRunning }
    #expect(player.errorMessage == nil)
}

@MainActor
@Test func stoppingWhileMIDILoadsPreventsLatePlayback() async throws {
    let directory = try makeAuditionDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("808 Bass.mid")
    try smf(tracks: [[0, 0x90, 31, 100, 96, 31, 0, 0, 0xFF, 0x2F, 0]]).write(to: url)
    let (engine, _) = try makeOfflineEngine()
    let player = RemakeChipAuditionPlayer(engine: engine)
    let chip = auditionChip(url, role: .bass808, category: .midi)

    player.toggle(chip)
    player.toggle(chip)
    try await Task.sleep(for: .milliseconds(50))
    #expect(player.activeChipID == nil)
    #expect(!engine.isRunning)
    #expect(player.errorMessage == nil)
}

@MainActor
@Test func invalidAudioFileLeavesThePlayerIdle() throws {
    let directory = try makeAuditionDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let (engine, _) = try makeOfflineEngine()
    let player = RemakeChipAuditionPlayer(engine: engine)
    player.toggle(auditionChip(directory.appendingPathComponent("missing.wav"), role: .snareShot, category: .oneShot))
    #expect(player.activeChipID == nil)
    #expect(player.errorMessage != nil)
    #expect(!engine.isRunning)
}

@MainActor
@Test func closingTheFloatingPaletteStopsItsPreviewAndItCanReopen() throws {
    _ = NSApplication.shared
    let manifest = try loadManifestFixture()
    let model = RemakeViewModel(manifest: manifest) { _, _ in manifest }
    let directory = try makeAuditionDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("Preview.wav")
    try writeWAV(to: url)
    let (engine, _) = try makeOfflineEngine()
    let player = RemakeChipAuditionPlayer(engine: engine)
    let palette = RemakeFloatingPaletteController()
    defer { palette.close() }

    palette.show(viewModel: model, auditionPlayer: player)
    let panel = try #require(NSApplication.shared.windows.first { $0.delegate === palette })
    #expect(palette.isVisible)
    player.toggle(auditionChip(url, role: .vocalBar1, category: .audioGuide))
    #expect(engine.isRunning)
    panel.performClose(nil)
    #expect(!palette.isVisible)
    #expect(player.activeChipID == nil)
    #expect(!engine.isRunning)

    palette.show(viewModel: model, auditionPlayer: player)
    #expect(palette.isVisible)
}

private func makeAuditionDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    return directory
}

private func auditionChip(_ url: URL, role: RemakeChip.Role, category: RemakeChip.Category) -> RemakeChip {
    RemakeChip(id: url.lastPathComponent, category: category, role: role, label: url.lastPathComponent,
               subtitle: "", filePath: url.path, dawHint: .both)
}

private func makeOfflineEngine() throws -> (AVAudioEngine, AVAudioPCMBuffer) {
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
    let engine = AVAudioEngine()
    try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
    return (engine, try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)))
}

private func renderedPeak(_ engine: AVAudioEngine, _ buffer: AVAudioPCMBuffer) throws -> Float {
    let status = try engine.renderOffline(buffer.frameCapacity, to: buffer)
    #expect(status == .success)
    let samples = try #require(buffer.floatChannelData?[0])
    return (0..<Int(buffer.frameLength)).map { abs(samples[$0]) }.max() ?? 0
}

private func writeWAV(to url: URL) throws {
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800))
    buffer.frameLength = buffer.frameCapacity
    let samples = try #require(buffer.floatChannelData?[0])
    for frame in 0..<Int(buffer.frameLength) {
        samples[frame] = Float(0.25 * sin(2 * Double.pi * 440 * Double(frame) / 48_000))
    }
    let file = try AVAudioFile(forWriting: url, settings: format.settings)
    try file.write(from: buffer)
}
