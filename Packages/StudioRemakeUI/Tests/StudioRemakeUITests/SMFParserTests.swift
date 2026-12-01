import Foundation
import Testing
@testable import StudioRemakeUI

func smf(format: UInt8 = 0, division: [UInt8] = [0x01, 0xE0], tracks: [[UInt8]]) -> Data {
    let header: [UInt8] = [
        0x4D, 0x54, 0x68, 0x64, 0, 0, 0, 6, 0, format, 0, UInt8(tracks.count),
    ] + division
    var file = Data(header)
    for track in tracks {
        let length = UInt32(track.count).bigEndian
        file.append(contentsOf: [0x4D, 0x54, 0x72, 0x6B])
        withUnsafeBytes(of: length) { file.append(contentsOf: $0) }
        file.append(contentsOf: track)
    }
    return file
}

@Test func notesUseRunningStatusAndZeroVelocityNoteOff() throws {
    let sequence = try SMFParser.parse(smf(tracks: [[
        0, 0xC0, 33,
        0, 0x90, 60, 100,
        0, 64, 80,
        0x83, 0x60, 60, 0,
        0, 0x80, 64, 64,
        0, 0xFF, 0x2F, 0,
    ]]))

    #expect(sequence.notes.map(\.pitch) == [60, 64])
    #expect(sequence.notes.map(\.velocity) == [100, 80])
    #expect(sequence.notes.map(\.program) == [33, 33])
    #expect(sequence.notes.map(\.startSeconds) == [0, 0])
    #expect(sequence.notes.map(\.durationSeconds) == [0.5, 0.5])
}

@Test func multitrackNotesFollowTheChangingTempoMap() throws {
    let tempo: [UInt8] = [
        0, 0xFF, 0x51, 3, 0x07, 0xA1, 0x20,
        0x83, 0x60, 0xFF, 0x51, 3, 0x0F, 0x42, 0x40,
        0, 0xFF, 0x2F, 0,
    ]
    let melody: [UInt8] = [
        0, 0xF0, 2, 0x7D, 0xF7,
        0x81, 0x70, 0x92, 63, 90,
        0x83, 0x60, 0x82, 63, 0,
        0, 0xFF, 0x2F, 0,
    ]
    let sequence = try SMFParser.parse(smf(format: 1, tracks: [tempo, melody]))
    let note = try #require(sequence.notes.first)
    #expect(note.trackIndex == 1)
    #expect(note.channel == 2)
    #expect(note.startSeconds == 0.25)
    #expect(note.durationSeconds == 0.75)
    #expect(sequence.durationSeconds == 1)
}

@Test func formatTwoPlaysIndependentPatternsWithLocalTempos() throws {
    let note: [UInt8] = [0, 0x90, 60, 100, 0x83, 0x60, 0x80, 60, 0, 0, 0xFF, 0x2F, 0]
    let slowTempo: [UInt8] = [0, 0xFF, 0x51, 3, 0x0F, 0x42, 0x40]
    let sequence = try SMFParser.parse(smf(format: 2, tracks: [note, slowTempo + note]))
    #expect(sequence.notes.map(\.startSeconds) == [0, 0.5])
    #expect(sequence.notes.map(\.durationSeconds) == [0.5, 1])
    #expect(sequence.durationSeconds == 1.5)
}

@Test func smpteDivisionUsesFramesEvenInPresenceOfTempoEvents() throws {
    let sequence = try SMFParser.parse(smf(division: [0xE7, 40], tracks: [[
        0, 0xFF, 0x51, 3, 0x0F, 0x42, 0x40,
        0, 0x90, 60, 90,
        0x87, 0x68, 0x80, 60, 0,
        0, 0xFF, 0x2F, 0,
    ]]))
    let note = try #require(sequence.notes.first)
    #expect(note.durationSeconds == 1)
}

@Test func truncatedChunksAndInvalidVariableLengthsAreRejected() throws {
    let track: [UInt8] = [0, 0xFF, 0x2F, 0]
    let short = Data(smf(tracks: [track]).dropLast())
    #expect(throws: SMFParser.ParseError.truncated) { try SMFParser.parse(short) }
    #expect(throws: SMFParser.ParseError.invalidVariableLength) {
        try SMFParser.parse(smf(tracks: [[0x81, 0x80, 0x80, 0x80, 0] + track]))
    }
    #expect(throws: SMFParser.ParseError.invalidEvent) {
        try SMFParser.parse(smf(tracks: [[0, 0x90, 60, 100, 0, 0xFF, 0x01, 0, 0, 60, 0] + track]))
    }
}
