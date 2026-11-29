import Foundation
@testable import StudioMLBridge
import Testing

@Test func ndjsonPreservesSplitUTF8AndDecodesEventsInOrder() throws {
    var parser = WorkerNDJSONParser()
    let prefix = Data("""
        {"id":"job","event":"source","codec":"mp3","bitrate_bps":192000,"lossless":false,"restoration_available":true}
        {"id":"job","event":"progress","stage":"vocals","model":"viperx-1297","completed_models":1,"total_models":2,"progress":0.15}
        {"id":"job","event":"warning","code":"source_probe_failed","message":"caf
        """.utf8)
    let events = try parser.append(prefix + Data([0xC3]))
    #expect(events.map(\.id) == ["job", "job"])
    guard case .source(let source) = try #require(events.first).payload,
          case .progress(let progress) = try #require(events.last).payload else {
        Issue.record("Expected source metadata followed by stage progress")
        return
    }
    #expect(source.codec == "mp3")
    #expect(source.bitrateBPS == 192_000)
    #expect(source.restorationAvailable)
    #expect(progress.stage == .vocals)
    #expect(progress.model == "viperx-1297")
    #expect(progress.completedModels == 1)
    #expect(progress.totalModels == 2)
    #expect(progress.fraction == 0.15)

    let tail = try parser.append(Data([0xA9]) + Data("\"}\r\n \t\n".utf8))
    #expect(tail.first?.payload == .warning(.init(code: "source_probe_failed", message: "café")))
    #expect(tail.count == 1)
    #expect(try parser.finish().isEmpty)
}

@Test func ndjsonDecodesBothResultShapesAndStartupError() throws {
    var parser = WorkerNDJSONParser()
    let events = try parser.append(Data("""
        {"id":null,"event":"error","message":"SSD not found"}
        {"id":"inspect","event":"result","progress":1.0,"source":{"codec":"pcm_s24le","bitrate_bps":null,"lossless":true,"restoration_available":false}}
        {"id":"render","event":"result","progress":1.0,"output_dir":"/Volumes/SSD/stems","quality":"ultra","source":null,"restored_mix":null,"stems":{"drums":"/Volumes/SSD/stems/drums.wav"},"drum_stems":{},"drums_midi":"/Volumes/SSD/stems/drumsep/drums.mid","bpm":143.5}
        """.utf8))
    #expect(events.count == 2)
    #expect(events.first?.id == nil)
    #expect(events.first?.payload == .error("SSD not found"))
    guard case .result(.inspection(let source)) = try #require(events.last).payload else {
        Issue.record("Expected an inspection result")
        return
    }
    #expect(source.lossless)
    #expect(source.bitrateBPS == nil)

    let finalEvent = try #require(parser.finish().first)
    #expect(finalEvent.id == "render")
    guard case .result(.separation(let result)) = finalEvent.payload else {
        Issue.record("Expected a separation result")
        return
    }
    #expect(result.quality == .ultra)
    #expect(result.stems["drums"] == "/Volumes/SSD/stems/drums.wav")
    #expect(result.drumsMIDI == "/Volumes/SSD/stems/drumsep/drums.mid")
    #expect(result.bpm == 143.5)
}

@Test func ndjsonRejectsMalformedAndTruncatedRecords() throws {
    var parser = WorkerNDJSONParser()
    #expect(throws: DecodingError.self) {
        try parser.append(Data("{bad json}\n".utf8))
    }

    var truncated = WorkerNDJSONParser()
    #expect(try truncated.append(Data("{\"id\":".utf8)).isEmpty)
    #expect(throws: DecodingError.self) { try truncated.finish() }
}

@Test(arguments: [
    (StemStudioPreset.bsRoFormerSW, nil as String?, nil as String?),
    (.becruilyDeux, "becruily-deux", nil),
    (.instV7n, "instv7n", nil),
    (.hyperACEVocals, "hyperace-v2-voc", nil),
    (.viperx1297, "viperx-1297", nil),
    (.scnetXLIHF, nil, "scnet-xl-ihf")
])
func presetEncodesOnlyTheSupportedWorkerModelOverrides(
    preset: StemStudioPreset, vocals: String?, drums: String?
) throws {
    let body = try requestJSON(.separate(
        input: URL(fileURLWithPath: "/Volumes/SSD/My beat.wav"),
        options: .init(preset: preset)
    ))
    #expect(StemStudioPreset.allCases.count == 6)
    #expect(body["vocal_models"] as? [String] == vocals.map { [$0] })
    #expect(body["drum_models"] as? [String] == drums.map { [$0] })
    #expect(body["quality"] as? String == "balanced")
    #expect(body["tta"] as? Bool == false)
    #expect(body["restore"] as? Bool == false)
    #expect(body["invert_clean"] as? Bool == true)
    #expect(body["preset"] == nil)
}

@Test func workerRequestsEncodeInspectionAndRenderOptions() throws {
    let input = URL(fileURLWithPath: "/Volumes/SSD/Beat 50%.mp3")
    let inspection = try requestJSON(.inspect(input: input, id: "inspect"))
    #expect(Set(inspection.keys) == ["action", "id", "input"])
    #expect(inspection["action"] as? String == "inspect")
    #expect(inspection["input"] as? String == "/Volumes/SSD/Beat 50%.mp3")

    let body = try requestJSON(.separate(
        input: input, outputDirectory: "outputs/beat", id: "render",
        options: .init(
            quality: .ultra(tta: true),
            restoration: .init(apollo: true, delimit: true, invertClean: false),
            drumOutput: .midi(tempo: .measured(bpm: 141, beatOffset: 0.25))
        )
    ))
    #expect(body["action"] as? String == "separate")
    #expect(body["quality"] as? String == "ultra")
    #expect(body["tta"] as? Bool == true)
    #expect(body["restore"] as? Bool == true)
    #expect(body["delimit"] as? Bool == true)
    #expect(body["invert_clean"] as? Bool == false)
    #expect(body["drumsep"] as? Bool == true)
    #expect(body["drum_to_midi"] as? Bool == true)
    #expect(body["bpm"] as? Double == 141)
    #expect(body["beat_offset"] as? Double == 0.25)
    #expect(body["output_dir"] as? String == "outputs/beat")
}

private func requestJSON(_ request: WorkerRequest) throws -> [String: Any] {
    let data = try JSONEncoder().encode(request)
    return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
}
