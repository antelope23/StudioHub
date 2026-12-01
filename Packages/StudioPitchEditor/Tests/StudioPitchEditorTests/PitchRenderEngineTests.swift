import AVFoundation
import Foundation
import Testing
import StudioPitchEditor

@MainActor
struct PitchRenderEngineTests {
    @Test func bounceRequiresOverTwoSemitonesAndKeepsF0OnTheSourceAxis() throws {
        try withTestDirectory { directory in
            let wav = directory.appendingPathComponent("take.wav")
            let rate = 48_000.0
            try writeTestTone(to: wav, rate: rate)
            var frames = (0..<24).map { frame($0, 57) }
            frames[12] = frame(12, 78, confidence: 0.49)
            let f0JSON = directory.appendingPathComponent("swiftf0.json")
            try JSONEncoder().encode(frames).write(to: f0JSON)
            let document = try PitchEditorDocument.openWAV(at: wav, swiftF0JSON: f0JSON)
            let session = PitchEditorSession(document: document)
            session.setKey(try #require(PitchKey(beatFinderKey: " A♭   Phrygian ")))
            let id = session.notes[0].id
            let engine = PitchRenderEngine()
            session.setPitch(of: id, to: 59)
            #expect(!session.requiresNeuralBounce)
            #expect(throws: PitchEditorError.neuralBounceNotNeeded) {
                try engine.exportNeuralBounce(session.snapshot(), ssdRoot: directory)
            }

            session.setPitch(of: id, to: 60)
            session.setBoundary(of: id, edge: .end, to: 0.10)
            #expect(session.requiresNeuralBounce)
            let request = try engine.exportNeuralBounce(
                session.snapshot(), ssdRoot: directory, commercialSafeOnly: true
            )
            #expect(try Data(contentsOf: request.inputWAV) == Data(contentsOf: wav))
            let result = try PitchContourAnalyzer.loadSwiftF0(Data(contentsOf: request.modifiedF0))
            #expect(result.map(\.time) == frames.map(\.time))
            #expect(abs(result[5].f0Hz - midiFrequency(60)) < 1e-8)
            #expect(result[12].f0Hz == 0 && result[12].confidence == 0.49)
            #expect(abs(result[17].f0Hz - midiFrequency(57)) < 1e-8)

            let record = try #require(JSONSerialization.jsonObject(with: request.ndjsonLine()) as? [String: Any])
            #expect(Set(record.keys) == ["id", "action", "module", "input", "options", "commercial_safe_only"])
            #expect(record["action"] as? String == "v3")
            #expect(record["module"] as? String == "pitch_editor")
            #expect(record["input"] as? String == request.inputWAV.path)
            #expect(record["commercial_safe_only"] as? Bool == true)
            let options = try #require(record["options"] as? [String: String])
            #expect(Set(options.keys) == ["pitch_curve", "warp_map", "modified_f0", "key"])
            #expect(options["key"] == "G# phrygian")
            #expect(options["modified_f0"] == request.modifiedF0.path)
            let pitchCurve = try JSONDecoder().decode(PitchCurve.self, from: Data(contentsOf: request.pitchCurve))
            #expect(abs(pitchCurve.semitones(atSourceSeconds: 0.05) - 3) < 1e-9)
            #expect(pitchCurve.semitones(atSourceSeconds: 0.12) == 0)
            let map = try JSONDecoder().decode(WarpMap.self, from: Data(contentsOf: request.warpMap))
            #expect(map.anchors.contains { $0.sourceSeconds == 0.12 && $0.destinationSeconds == 0.10 })
        }
    }

    @Test func nativePreviewChangesFrequencyWithoutChangingFrameCount() throws {
        let rate = 48_000.0
        let samples = (0..<24_000).map { Float(0.4 * sin(Double($0) * 2 * .pi * 220 / rate)) }
        let input = try PitchAudio(samples: samples, sampleRate: rate)
        let doc = try PitchEditorDocument(audio: input, frames: (0..<50).map { frame($0, 57) })
        let session = PitchEditorSession(document: doc)
        let engine = PitchRenderEngine()
        #expect(try engine.renderPreview(session.snapshot()).samples == samples)
        session.setPitch(of: session.notes[0].id, to: 59)
        let edited = try engine.renderPreview(session.snapshot())
        #expect(edited.samples.count == samples.count)
        let result = try PitchContourAnalyzer().analyze(edited)
        let voiced = result.frames.filter { (0.10...0.39).contains($0.time) && $0.isVoiced }
        #expect(voiced.count >= 25)
        #expect(voiced.allSatisfy { abs($0.f0Hz - midiFrequency(59)) < 4 })
    }

    @Test func backendGetsValidatedWarpAndExcerptIsInDestinationFrames() throws {
        let session = try makeSession()
        let map = try WarpMap([
            .init(sourceSeconds: 0, destinationSeconds: 0.01, kind: .vowel),
            .init(sourceSeconds: 0.24, destinationSeconds: 0.4, kind: .vowel),
        ])
        let engine = PitchRenderEngine(backend: ContractTestBackend())
        let edited = try engine.renderPreview(session.snapshot(), warpMap: map, outputFrames: 960..<1_440)
        #expect(edited.samples.count == 480)
    }

    @Test func signalsmithExcerptMatchesFullWarpedPreviewIncludingTrimAndLeadingSilence() throws {
        let session = try makeSession()
        session.setPitch(of: session.notes[0].id, to: 59)
        let map = try WarpMap([
            .init(sourceSeconds: 0.01, destinationSeconds: 0.015, kind: .consonant),
            .init(sourceSeconds: 0.1, destinationSeconds: 0.08, kind: .vowel),
            .init(sourceSeconds: 0.2, destinationSeconds: 0.22, kind: .vowel),
        ])
        let engine = PitchRenderEngine(backend: SignalsmithPitchTimeStretchBackend())
        let snapshot = session.snapshot()
        let full = try engine.renderPreview(snapshot, warpMap: map).samples
        let range = 704..<4_096
        let excerpt = try engine.renderPreview(snapshot, warpMap: map, outputFrames: range).samples
        #expect(full.count == 10_560)
        #expect(full.prefix(720).allSatisfy { $0 == 0 })
        #expect(excerpt == Array(full[range]))
    }
}

private struct ContractTestBackend: PitchTimeStretchBackend {
    func render(_ audio: PitchAudio, plan: PitchRenderPlan, outputFrames: Range<Int>) throws -> [Float] {
        #expect(audio.samples.count == 11_520)
        #expect(plan.timing.outputFrameCount == 19_200)
        #expect(plan.timing.sourceFrame(atDestinationFrame: 479) == nil)
        #expect(plan.timing.sourceFrame(atDestinationFrame: 480) == 0)
        #expect(outputFrames == 960..<1_440)
        return [Float](repeating: 0, count: outputFrames.count)
    }
}

func withTestDirectory(_ body: (URL) throws -> Void) throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    try body(directory)
}

func writeTestTone(to url: URL, rate: Double) throws {
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1))
    let length = AVAudioFrameCount((0.24 * rate).rounded())
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: length))
    buffer.frameLength = length
    let channel = try #require(buffer.floatChannelData?.pointee)
    for index in 0..<Int(length) { channel[index] = Float(0.3 * sin(Double(index) * 2 * .pi * 220 / rate)) }
    let file = try AVAudioFile(forWriting: url, settings: format.settings)
    try file.write(from: buffer)
}
