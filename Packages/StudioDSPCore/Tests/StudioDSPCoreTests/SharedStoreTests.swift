import AVFAudio
import Foundation
@testable import StudioDSPCore
import Testing

@Test func sharedStoreRoundTripsReferenceIRAndState() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let source = root.appending(path: "original.wav")
    let audio = Data([1, 2, 3])
    try audio.write(to: source)
    let writer = try StudioHubSharedStore(containerURL: root)
    let reader = try StudioHubSharedStore(containerURL: root)
    #expect(try reader.readState() == nil)

    try writer.writeReference(id: "demo", name: "Demo", audioAt: source,
                              shortTermHopSeconds: 0.1, shortTermLUFS: [nil, -17.1, -16.9])
    let reference = try #require(try reader.references().first)
    #expect(reference.id == "demo")
    #expect(reference.name == "Demo")
    #expect(reference.shortTermHopSeconds == 0.1)
    #expect(reference.shortTermLUFS == [nil, -17.1, -16.9])
    #expect(reference.integratedLUFS == nil)
    #expect(try Data(contentsOf: reader.audioURL(for: reference)) == audio)

    let ir = StudioHubSharedStore.ImpulseResponse(sampleRate: 48_000, left: [0.9, 0.1], right: [1, 0.2])
    try writer.writeImpulseResponse(ir, id: "car-cabin")
    #expect(try reader.readImpulseResponse(id: "car-cabin") == ir)

    var state = StudioHubSharedStore.State()
    state.referenceID = reference.id
    state.irProfile = 1
    state.mono = true
    try writer.writeState(state)
    #expect(try reader.readState() == state)
    #expect(FileManager.default.fileExists(atPath: root.appending(path: "presets/state.json").path))
}

@Test func referenceImportMeasuresAndPublishesTheCopiedAudio() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let source = root.appending(path: "tone.WAV")
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 192_000))
    let channels = try #require(buffer.floatChannelData)
    buffer.frameLength = buffer.frameCapacity
    for frame in 0..<Int(buffer.frameLength) {
        let sample = Float(0.1 * sin(Double(frame) * 2 * .pi / 48))
        channels[0][frame] = sample
        channels[1][frame] = sample
    }
    do {
        let file = try AVAudioFile(forWriting: source, settings: format.settings)
        try file.write(from: buffer)
    }

    let writer = try StudioHubSharedStore(containerURL: root)
    let imported = try writer.importReference(name: "Stereo tone", audioAt: source)
    let reader = try StudioHubSharedStore(containerURL: root)
    let reference = try #require(try reader.readReference(id: imported.id))
    #expect(reference.name == "Stereo tone")
    #expect(reference.shortTermHopSeconds == 0.1)
    #expect(reference.shortTermLUFS.count == 40)
    #expect(reference.shortTermLUFS.prefix(30).allSatisfy { $0 == nil })
    #expect(abs(try #require(reference.shortTermLUFS[30]) + 20) < 0.02)
    #expect(abs(try #require(reference.integratedLUFS) + 20) < 0.02)
    #expect(try Data(contentsOf: reader.audioURL(for: reference)) == Data(contentsOf: source))
}

@Test func undecodableReferenceImportLeavesNoFilesInTheStore() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let source = root.appending(path: "broken.flac")
    try Data([1, 2, 3]).write(to: source)
    let store = try StudioHubSharedStore(containerURL: root)
    #expect(throws: (any Error).self) {
        try store.importReference(name: "Broken", audioAt: source)
    }
    let references = root.appending(path: "references")
    #expect(try FileManager.default.contentsOfDirectory(atPath: references.path).isEmpty)
}

@Test func sharedStoreRejectsPathsAndInvalidAnalysis() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let store = try StudioHubSharedStore(containerURL: root)
    #expect(throws: StudioHubSharedStore.StoreError.invalidIdentifier) {
        try store.readReference(id: "../presets/state")
    }
    #expect(throws: StudioHubSharedStore.StoreError.invalidImpulseResponse) {
        try store.writeImpulseResponse(.init(sampleRate: 48_000, left: [1], right: [1, 0]), id: "bad")
    }
    #expect(throws: StudioHubSharedStore.StoreError.invalidReference) {
        try store.writeReference(id: "demo", name: "Demo", audioAt: root.appending(path: "demo.wav"),
                                 shortTermHopSeconds: 0, shortTermLUFS: [.infinity])
    }
    #expect(try store.references().isEmpty)
}
