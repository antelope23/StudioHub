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
