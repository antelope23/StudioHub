import Foundation
import Testing
@testable import StudioRemakeUI

func loadManifestFixture() throws -> RemakeManifest {
    let url = try #require(Bundle.module.url(forResource: "remake_manifest", withExtension: "json"))
    return try JSONDecoder().decode(RemakeManifest.self, from: Data(contentsOf: url))
}

@Test func manifestUsesTheWorkerJSONContract() throws {
    let manifest = try loadManifestFixture()
    #expect(manifest.schemaVersion == 1)
    #expect(manifest.trackTitle == "Ночной луп")
    #expect(manifest.sourceURL.path == "/remake/Оригинал.wav")
    #expect(manifest.scope == .hookLoop)
    #expect(manifest.bpm == 140)
    #expect(manifest.isVariableTempo)
    #expect(manifest.key == "G# minor")
    #expect(manifest.barsCount == 8)
    #expect(manifest.downbeatOffsetSec == 0.142)
    #expect(manifest.chordProgression.first == RemakeChordBar(bar: 4, beat: 1, chord: "F#", durationBeats: 4))
    #expect(manifest.masterMIDIURL.lastPathComponent == "Master_ALL.mid")
    #expect(manifest.outputDirectoryURL.path == "/remake/kit")
    #expect(!manifest.cacheHit)

    let kick = try #require(manifest.chips.first)
    #expect(kick.id == "kick-shot")
    #expect(kick.category == .oneShot)
    #expect(kick.role == .kickShot)
    #expect(kick.label == "Kick Shot")
    #expect(kick.subtitle == "WAV")
    #expect(kick.fileURL.path == "/remake/kit/Kick Shot.wav")
    #expect(kick.dawHint == .both)
    #expect(kick.durationSec == 0.27)
    #expect(kick.noteHint == "G1 · 49 Hz")
    #expect(manifest.chips[1].durationSec == nil)
    #expect(manifest.chips[1].noteHint == nil)
    #expect(manifest.chips[4].durationSec == nil)

    let encoded = try JSONEncoder().encode(manifest)
    let json = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    #expect(json["master_midi_path"] as? String == "/remake/kit/Master_ALL.mid")
    #expect(try JSONDecoder().decode(RemakeManifest.self, from: encoded) == manifest)
    #expect(try JSONDecoder().decode(RemakeScope.self, from: Data(#""full_track""#.utf8)) == .fullTrack)
}

@Test func chordsAreGroupedByBarAndOrderedByBeat() throws {
    let manifest = try loadManifestFixture()
    #expect(manifest.chordProgressionText == "| G#m | E | B B7 | F# |")
    #expect(manifest.summaryText == "140 BPM · G# minor · 8 тактов")
}

@Test func sparseChordTextKeepsTheOriginalBarNumbers() throws {
    let data = try JSONEncoder().encode(loadManifestFixture())
    var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    json["chord_progression"] = [
        ["bar": 1, "beat": 1, "chord": "G#m", "duration_beats": 4.0],
        ["bar": 4, "beat": 1, "chord": "F#", "duration_beats": 4.0],
    ]
    let manifest = try JSONDecoder().decode(RemakeManifest.self, from: JSONSerialization.data(withJSONObject: json))
    #expect(manifest.chordProgressionText == "| 1: G#m | 4: F# |")
}

@Test func dawPriorityFiltersHintsAndKeepsSharedFiles() throws {
    let manifest = try loadManifestFixture()
    let logic = manifest.chipGroups(for: .logicPro)
    #expect(logic.map(\.category) == [.masterMIDI, .midi, .audioGuide, .oneShot])
    #expect(logic.filter(\.isPreferred).map(\.category) == [.masterMIDI])
    #expect(logic.flatMap(\.chips).map(\.id) == ["master", "chords", "vocal-bar1", "vocal-raw", "kick-shot"])

    let flStudio = manifest.chipGroups(for: .flStudio)
    #expect(flStudio.map(\.category) == [.midi, .masterMIDI, .audioGuide, .oneShot])
    #expect(flStudio.filter(\.isPreferred).map(\.category) == [.midi])
    #expect(flStudio.flatMap(\.chips).map(\.id) == ["chords", "hihat-midi", "master", "vocal-bar1", "kick-shot"])
    #expect(manifest.vocalBridgeURL?.lastPathComponent == "Vocal Bar 1.wav")
}
