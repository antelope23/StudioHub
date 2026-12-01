import Testing
import Foundation
import StudioPitchEditor

@Test func autoKeyAppliesOnlyToTheAnalyzedTake() {
    let first = URL(fileURLWithPath: "/studio/lead.wav")
    let second = URL(fileURLWithPath: "/studio/double.wav")
    let key = PitchKey(tonic: 8, scale: .minor)
    let detected = KeyScaleSelection.detected(key, source: first, confidence: 0.78)
    #expect(detected.forInput(first)?.key.workerName == "G# minor")
    #expect(detected.forInput(second) == nil)
    #expect(detected.forInput(nil) == nil)
    #expect(KeyScaleSelection.chosen(key).forInput(second)?.key == key)
}

@MainActor
struct PitchEditorSessionTests {
    @Test func undoCoalescesInteractiveEditsAndNewEditClearsRedo() throws {
        let session = try makeSession()
        let start = session.notes[0]
        let id = start.id
        session.beginEdit()
        session.setPitch(of: id, to: 70)
        session.setPitch(of: id, to: 70.25)
        session.setVibratoScale(0.5, for: id)
        session.endEdit()

        let edited = session.notes[0]
        #expect(abs(session.centerPitch(of: edited) - 70.25) < 1e-9)
        #expect(edited.vibratoScale == 0.5)
        session.undo()
        #expect(session.notes[0] == start)
        #expect(!session.canUndo && session.canRedo)
        session.redo()
        #expect(session.notes[0] == edited)
        session.undo()
        session.setFormantShift(-1, for: id)
        #expect(!session.canRedo)
    }

    @Test func snapUsesAudibleCenterAndPreservesLockedNotes() throws {
        let pitches = (0..<12).map { frame($0, 61.3) } + (12..<24).map { frame($0, 66.1) }
        let session = try makeSession(frames: pitches, key: PitchKey(tonic: 0, scale: .major))
        let otherID = session.notes[1].id
        session.setLocked(true, for: otherID)
        let locked = session.notes[1]
        session.snapToKey()

        #expect(session.centerPitch(of: session.notes[0]) == 62)
        #expect(session.notes[1] == locked)
        session.undo()
        #expect(abs(session.centerPitch(of: session.notes[0]) - 61.3) < 1e-8)
    }

    @Test func adjacentResizeMovesSharedAnchorAndUndoRestoresIt() throws {
        let pitches = (0..<12).map { frame($0, 57) } + (12..<24).map { frame($0, 60) }
        let session = try makeSession(frames: pitches)
        let id = session.notes[0].id
        session.setBoundary(of: id, edge: .end, to: 0.16)
        #expect(abs(session.notes[0].endTime - 0.16) < 1e-9)
        #expect(abs(session.notes[1].startTime - 0.16) < 1e-9)
        let map = try session.snapshot().makeWarpMap()
        #expect(map.anchors.count == 3)
        #expect(map.anchors[1].sourceSeconds == 0.12)
        #expect(map.anchors[1].destinationSeconds == 0.16)
        session.undo()
        #expect(session.notes[1].startTime == 0.12)
        session.setLocked(true, for: session.notes[1].id)
        session.setBoundary(of: id, edge: .end, to: 0.16)
        #expect(session.notes[0].endTime == 0.12)
    }

    @Test func cancelEditRestoresStateWithoutCreatingUndoHistory() throws {
        let session = try makeSession()
        let start = session.notes[0]
        session.beginEdit()
        session.setPitch(of: start.id, to: 71)
        session.cancelEdit()
        #expect(session.notes[0] == start)
        #expect(!session.canUndo)
    }

    @Test func exactSemitoneTranspositionsRespectTheNeuralThresholdAcrossOctaves() throws {
        for pitch in [30.37, 31.11, 32.27, 62.37, 63.31, 64.77] {
            let session = try makeSession(frames: (0..<24).map { frame($0, pitch) })
            let note = session.notes[0]
            let center = session.centerPitch(of: note)
            for shift in [-2.0, 2.0] {
                session.setPitch(of: note.id, to: center + shift)
                let requiresBounce = session.requiresNeuralBounce
                #expect(!requiresBounce, "Pitch \(pitch), shift \(shift)")
            }
            session.setPitch(of: note.id, to: center - 2.001)
            #expect(session.requiresNeuralBounce)
        }
    }
}

@MainActor
func makeSession(
    frames: [PitchFrame] = (0..<24).map { frame($0, 69) },
    key: PitchKey = .chromatic
) throws -> PitchEditorSession {
    let audio = try PitchAudio(samples: [Float](repeating: 0, count: 11_520), sampleRate: 48_000)
    let document = try PitchEditorDocument(audio: audio, frames: frames)
    return PitchEditorSession(document: document, key: key)
}
