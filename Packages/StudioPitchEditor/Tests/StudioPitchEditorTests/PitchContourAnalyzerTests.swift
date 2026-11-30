import Foundation
import Testing
import StudioPitchEditor

struct PitchContourAnalyzerTests {
    @Test func shortPitchExcursionStaysInNoteAndHeldChangeSplitsAtOnset() throws {
        let pitches = Array(repeating: 60.1, count: 6) + [62, 62] +
            Array(repeating: 60.1, count: 4) + Array(repeating: 64.2, count: 8)
        let frames = pitches.enumerated().map { frame($0.offset, $0.element) }
        let notes = try PitchContourAnalyzer(pitchHoldMilliseconds: 40)
            .segment(frames, duration: 0.20).notes

        #expect(notes.map(\.midiNote) == [60, 64])
        #expect(abs(notes[0].duration - 0.12) < 1e-9)
        #expect(abs(notes[1].startTime - 0.12) < 1e-9)
        #expect(abs(notes[1].duration - 0.08) < 1e-9)
        #expect(abs(notes[1].centsOffset - 20) < 1e-8)
    }

    @Test func lowConfidenceBreaksEvenIdenticalNotesAndClearsPitchedSibilants() throws {
        var frames = (0..<12).map { frame($0, 69) }
        frames[5] = frame(5, 78, confidence: 0.49)
        frames[6] = frame(6, 69, confidence: 0.5)
        let analysis = try PitchContourAnalyzer().segment(frames, duration: 0.12)

        #expect(analysis.frames[5].f0Hz == 0)
        #expect(analysis.frames[6].isVoiced)
        #expect(analysis.notes.map(\.midiNote) == [69, 69])
        #expect(abs(analysis.notes[0].endTime - 0.05) < 1e-9)
        #expect(abs(analysis.notes[1].startTime - 0.06) < 1e-9)
    }

    @Test func contourGapWithoutPredictionsIsNotFilledWithANote() throws {
        let frames = [0, 1, 2, 20, 21, 22].map { frame($0, 69) }
        let notes = try PitchContourAnalyzer().segment(frames, duration: 0.23).notes
        #expect(notes.count == 2)
        #expect(abs(notes[0].endTime - 0.03) < 1e-9)
        #expect(abs(notes[1].startTime - 0.20) < 1e-9)
    }

    @Test func decodesSwiftF0PitchResultArraysAndAppliesConfidenceGate() throws {
        let json = """
        {"timestamps":[0,0.01,0.02],"pitch_hz":[439,550,442],
         "confidence":[0.9,0.49,0.5],"loudness_db":[-20,-30,-20]}
        """
        let frames = try PitchContourAnalyzer.loadSwiftF0(Data(json.utf8))
        #expect(frames.map(\.f0Hz) == [439, 0, 442])
        #expect(frames.map(\.time) == [0, 0.01, 0.02])
        #expect(throws: PitchEditorError.self) {
            try PitchContourAnalyzer.loadSwiftF0(
                Data(#"{"timestamps":[0.02,0.01],"pitch_hz":[430,430],"confidence":[1,1]}"#.utf8)
            )
        }
        #expect(throws: PitchEditorError.self) {
            try PitchContourAnalyzer.loadSwiftF0(
                Data(#"{"timestamps":[0],"pitch_hz":[430,431],"confidence":[1]}"#.utf8)
            )
        }
    }

    @Test func localYINTracksAToneAndLeavesSilenceUnvoiced() throws {
        let sampleRate = 48_000.0
        let samples = (0..<24_000).map {
            $0 < 12_000 ? Float(0.4 * sin(Double($0) * 2 * .pi * 220 / sampleRate)) : 0
        }
        let audio = try PitchAudio(samples: samples, sampleRate: sampleRate)
        let result = try PitchContourAnalyzer().analyze(audio)
        let tone = result.frames.filter { (0.06...0.18).contains($0.time) }
        let silence = result.frames.filter { $0.time > 0.32 }

        #expect(!tone.isEmpty)
        #expect(tone.allSatisfy { $0.isVoiced && abs($0.f0Hz - 220) < 2 })
        #expect(!silence.isEmpty)
        #expect(silence.allSatisfy { !$0.isVoiced && $0.f0Hz == 0 })
    }

    @Test func beatFinderKeyAndModalIntervalsQuantizeToDifferentNotes() throws {
        let beatFinder = try #require(PitchKey(beatFinderKey: "F♯ minor"))
        #expect(beatFinder == PitchKey(tonic: 6, scale: .minor))
        #expect(PitchKey(beatFinderKey: "Db minor") == PitchKey(tonic: 1, scale: .minor))
        #expect(PitchKey(beatFinderKey: "unknown") == nil)

        let major = PitchKey(tonic: 0, scale: .major)
        let minor = PitchKey(tonic: 0, scale: .minor)
        let harmonicMinor = PitchKey(tonic: 0, scale: .harmonicMinor)
        let dorian = PitchKey(tonic: 0, scale: .dorian)
        let phrygian = PitchKey(tonic: 0, scale: .phrygian)
        #expect(major.nearestNote(to: 63.3) == 64)
        #expect(minor.nearestNote(to: 63.3) == 63)
        #expect(!minor.contains(71) && harmonicMinor.contains(71))
        #expect(dorian.contains(69) && !minor.contains(69))
        #expect(phrygian.nearestNote(to: 60.8) == 61)
        #expect(major.nearestNote(to: 61) == 60)
    }
}

func frame(_ hundredths: Int, _ midi: Double, confidence: Double = 1) -> PitchFrame {
    PitchFrame(time: Double(hundredths) / 100, f0Hz: midiFrequency(midi), confidence: confidence)
}

func midiFrequency(_ midi: Double) -> Double {
    440 * pow(2, (midi - 69) / 12)
}
