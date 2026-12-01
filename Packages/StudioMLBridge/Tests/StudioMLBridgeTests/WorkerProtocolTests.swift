import Foundation
@testable import StudioMLBridge
import Testing

@Test func ndjsonPreservesSplitUTF8AndDecodesEventsInOrder() throws {
    var parser = WorkerNDJSONParser()
    let prefix = Data("""
        {"id":"job","event":"source","codec":"mp3","bitrate_bps":192000,"lossless":false,"lossy":true,"restoration_available":true,"format_name":"mp3","sample_rate_hz":48000}
        {"id":"job","event":"download_progress","model_id":"viperx-1297","model_name":"Viperx 1297","downloaded_bytes":240000000,"total_bytes":666000000,"speed_bps":22000000,"eta_sec":19.36}
        {"id":"job","event":"progress","stage":"vocals","model":"viperx-1297","completed_models":1,"total_models":2,"completed_chunks":9,"total_chunks":20,"eta_sec":38,"progress":0.15}
        {"id":"job","event":"warning","code":"source_probe_failed","message":"caf
        """.utf8)
    let events = try parser.append(prefix + Data([0xC3]))
    #expect(events.map(\.id) == ["job", "job", "job"])
    guard case .source(let source) = try #require(events.first).payload,
          case .downloadProgress(let download) = events[1].payload,
          case .progress(let progress) = try #require(events.last).payload else {
        Issue.record("Expected source metadata followed by stage progress")
        return
    }
    #expect(source.codec == "mp3")
    #expect(source.bitrateBPS == 192_000)
    #expect(source.restorationAvailable)
    #expect(source.formatName == "mp3")
    #expect(source.sampleRateHz == 48_000)
    #expect(source.lossy == true)
    #expect(ApolloMode.auto.disposition(for: source) == .run)
    #expect(download.modelID == "viperx-1297")
    #expect(download.downloadedBytes == 240_000_000)
    #expect(download.totalBytes == 666_000_000)
    #expect(download.speedBPS == 22_000_000)
    #expect(download.etaSeconds == 19.36)
    #expect(progress.stage == .vocals)
    #expect(progress.effect == nil)
    #expect(progress.model == "viperx-1297")
    #expect(progress.completedModels == 1)
    #expect(progress.totalModels == 2)
    #expect(progress.completedChunks == 9)
    #expect(progress.totalChunks == 20)
    #expect(progress.etaSeconds == 38)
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
    #expect(source.sampleRateHz == nil)
    #expect(source.lossy == nil)
    #expect(ApolloMode.on.disposition(for: source) == .lossless)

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

@Test func remakeRequestCarriesBeatFinderMetadataAndPrefillsOnlyTheAutomaticHook() throws {
    let input = URL(fileURLWithPath: "/Volumes/Z Slim/Beat.mp3")
    let metadata = RemakeSourceMetadata(title: "Beat", bpm: 142.5, key: "G# minor", segments: [
        .init(startSeconds: 0, endSeconds: 16, label: "Intro"),
        .init(startSeconds: 16, endSeconds: 32, label: "Chorus"),
    ])
    let selections: [(RemakeScope, RemakeHookBars?)] = [(.hookLoop, nil), (.hookLoop, .eight), (.fullTrack, .sixteen)]
    for (scope, bars) in selections {
        let request = WorkerV3Request(input: input, operation: .dawRemake(.init(scope: scope, hookBars: bars, metadata: metadata)))
        let json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
        let options = try #require(json["options"] as? [String: Any])
        #expect(json["module"] as? String == "daw_remake")
        #expect(json["input"] as? String == input.path)
        #expect(options["bpm"] as? Double == 142.5)
        #expect(options["key"] as? String == "G# minor")
        #expect((options["segments"] as? [[String: Any]])?.count == 2)
        #expect(options["use_chorus_range"] as? Bool == (scope == .hookLoop && bars == nil ? true : nil))
        #expect(options["bars"] as? Int == (scope == .hookLoop ? bars?.rawValue : nil))
    }
}

@Test(arguments: [
    ("mp3", Optional(320_000), true, ApolloMode.Disposition.aboveAutoLimit, ApolloMode.Disposition.run),
    ("opus", nil as Int?, true, .unknownBitrate, .run),
    ("unknown_codec", Optional(64_000), false, .unknownSource, .unknownSource),
])
func apolloModeMatchesSourcePolicy(
    codec: String, bitrate: Int?, lossy: Bool, auto: ApolloMode.Disposition, on: ApolloMode.Disposition
) {
    let source = WorkerSource(
        codec: codec, bitrateBPS: bitrate, formatName: nil, sampleRateHz: nil,
        lossless: false, lossy: lossy, restorationAvailable: false
    )
    #expect(ApolloMode.off.disposition(for: source) == .off)
    #expect(ApolloMode.auto.disposition(for: source) == auto)
    #expect(ApolloMode.on.disposition(for: source) == on)
}

@Test(arguments: [
    (StemStudioPreset.fastPreview, "fast-preview"),
    (.cleanInstrumental, "clean-instrumental"),
    (.studioInstrumental, "studio-instrumental"),
    (.cleanAcapella, "clean-acapella"),
    (.fullBeat, "full-beat-6-stem"),
    (.proBeat, "pro-beat-drum-kit-10-stem"),
    (.drumToMIDIOnly, "drum-to-midi-only"),
    (.restoreOnly, "restore-only"),
])
func presetSelectsTheWorkerPipeline(preset: StemStudioPreset, pipeline: String) throws {
    let body = try requestJSON(.separate(
        input: URL(fileURLWithPath: "/Volumes/SSD/My beat.wav"),
        options: .init(preset: preset, includeInstrumental: true, sourceIsDrums: true,
                       keepIntermediateStems: true)
    ))
    #expect(StemStudioPreset.allCases.count == 8)
    #expect(body["preset"] as? String == pipeline)
    #expect(body["drum_to_midi"] as? Bool == (preset == .drumToMIDIOnly))
    #expect(body["source_is_drums"] as? Bool == (preset == .drumToMIDIOnly))
    #expect(body["include_instrumental"] as? Bool == (preset == .cleanAcapella))
    #expect(body["keep_intermediate_stems"] as? Bool == true)
    #expect(body["quality"] as? String == "balanced")
    #expect(body["tta"] as? Bool == false)
    #expect(body["apollo"] as? String == "auto")
    #expect(body["delimit"] as? Bool == false)
    #expect(body["invert_clean"] as? Bool == false)
    #expect(body["phase_fix"] as? Bool == false)
    #expect(body["dereverb"] as? Bool == false)
    #expect(body["denoise"] as? Bool == false)
    #expect(body["karaoke"] as? Bool == false)
}

@Test func phaseFixCanBeRequestedAndItsProgressDecodes() throws {
    let body = try requestJSON(.separate(
        input: URL(fileURLWithPath: "/Volumes/SSD/Track.wav"),
        options: .init(preset: .studioInstrumental, phaseFix: true)
    ))
    #expect(body["phase_fix"] as? Bool == true)
    #expect(StemStudioPreset.allCases.filter(\.supportsPhaseFix) == [
        .cleanInstrumental, .studioInstrumental, .cleanAcapella, .proBeat,
    ])

    let data = Data(#"{"id":"job","event":"progress","stage":"instrumental","effect":"phase_fix","progress":0.9}"#.utf8)
    let event = try JSONDecoder().decode(WorkerEvent.self, from: data)
    guard case .progress(let progress) = event.payload else {
        Issue.record("Expected Phase Fix progress")
        return
    }
    #expect(progress.stage == .instrumental)
    #expect(progress.effect == .phaseFix)
    #expect(progress.fraction == 0.9)
}

@Test func vocalPostFXFlagsAreIndependentAndProgressIsTyped() throws {
    let options = StemStudioOptions(preset: .cleanAcapella, phaseFix: true,
                                    postFX: .init(dereverb: true, karaoke: true))
    let body = try requestJSON(.separate(input: URL(fileURLWithPath: "/Volumes/SSD/Track.wav"), options: options))
    #expect(body["phase_fix"] as? Bool == true)
    #expect(body["dereverb"] as? Bool == true)
    #expect(body["denoise"] as? Bool == false)
    #expect(body["karaoke"] as? Bool == true)
    #expect(StemStudioPreset.allCases.filter(\.supportsVocalPostFX) == [.fastPreview, .cleanAcapella, .fullBeat, .proBeat])
    #expect(StemStudioPreset.studioInstrumental.supportsDenoise)
    #expect(!StemStudioPreset.drumToMIDIOnly.supportsDenoise)

    var parser = WorkerNDJSONParser()
    let events = try parser.append(Data(("""
        {"id":"job","event":"progress","stage":"vocals","effect":"dereverb","model":"dereverb-anvuew","progress":0.7}
        {"id":"job","event":"progress","stage":"vocals","effect":"denoise","model":"denoise-gabox","progress":0.8}
        {"id":"job","event":"progress","stage":"vocals","effect":"karaoke","model":"karaoke-anvuew","progress":0.9}
        """ + "\n").utf8))
    let stages: [WorkerEffect] = events.compactMap { event in
        if case .progress(let progress) = event.payload { return progress.effect }
        return nil
    }
    #expect(stages == [.dereverb, .denoise, .karaoke])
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
            preset: .proBeat,
            quality: .ultra(tta: true),
            restoration: .init(apollo: .on, delimit: true, invertClean: false),
            drumOutput: .midi(tempo: .measured(bpm: 141, beatOffset: 0.25))
        )
    ))
    #expect(body["action"] as? String == "separate")
    #expect(body["quality"] as? String == "ultra")
    #expect(body["tta"] as? Bool == true)
    #expect(body["apollo"] as? String == "on")
    #expect(body["delimit"] as? Bool == true)
    #expect(body["invert_clean"] as? Bool == false)
    #expect(body["drum_to_midi"] as? Bool == true)
    #expect(body["bpm"] as? Double == 141)
    #expect(body["beat_offset"] as? Double == 0.25)
    #expect(body["output_dir"] as? String == "outputs/beat")
}

@Test(arguments: StemStudioPreset.allCases, [false, true])
func incompatibleOptionsAreMaskedWithoutAffectingDelimit(preset: StemStudioPreset, includeInstrumental: Bool) throws {
    let options = StemStudioOptions(
        preset: preset, restoration: .init(apollo: .off, delimit: true, invertClean: true),
        includeInstrumental: includeInstrumental, phaseFix: true,
        postFX: .init(dereverb: true, denoise: true, karaoke: true)
    )
    let body = try requestJSON(.separate(input: URL(fileURLWithPath: "/Volumes/SSD/Test.wav"), options: options))
    #expect(body["apollo"] as? String == "off")
    #expect(body["delimit"] as? Bool == true)
    #expect(body["invert_clean"] as? Bool ==
            (preset == .cleanInstrumental || preset == .proBeat || (preset == .cleanAcapella && includeInstrumental)))
    #expect(body["phase_fix"] as? Bool == preset.supportsPhaseFix)
    #expect(body["dereverb"] as? Bool == preset.supportsVocalPostFX)
    #expect(body["denoise"] as? Bool == preset.supportsDenoise)
    #expect(body["karaoke"] as? Bool == preset.supportsVocalPostFX)
}

private func requestJSON(_ request: WorkerRequest) throws -> [String: Any] {
    let data = try JSONEncoder().encode(request)
    return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
}

@Test func v3PitchBounceEncodesAbsoluteF0AndWarpPaths() throws {
    let root = URL(fileURLWithPath: "/Volumes/Z Slim/StudioHub/tmp/pitch_editor/take")
    let request = WorkerV3Request(
        input: root.appendingPathComponent("lead 50%.wav"),
        operation: .pitchEditor(.init(
            pitchCurve: root.appendingPathComponent("pitch-curve.json"),
            modifiedF0: root.appendingPathComponent("modified-f0.json"),
            warpMap: root.appendingPathComponent("warp-map.json"),
            key: "G# phrygian"
        ))
    )
    let json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
    let options = try #require(json["options"] as? [String: String])
    #expect(json["action"] as? String == "v3")
    #expect(json["module"] as? String == "pitch_editor")
    #expect(json["input"] as? String == root.path + "/lead 50%.wav")
    #expect(options["pitch_curve"] == root.path + "/pitch-curve.json")
    #expect(options["modified_f0"] == root.path + "/modified-f0.json")
    #expect(options["warp_map"] == root.path + "/warp-map.json")
    #expect(options["key"] == "G# phrygian")
}

@Test func v3NDJSONUsesTheActionBeforeDecodingWorkerPayload() throws {
    var parser = WorkerNDJSONParser()
    let events = try parser.append(Data(("""
        {"id":"match","action":"v3","module":"mix_matcher","event":"progress","stage":"mix_matcher.fit","progress":0.42,"completed_chunks":3,"total_chunks":8}
        {"id":"match","action":"v3","module":"mix_matcher","event":"result","output_dir":"/Volumes/Z Slim/StudioHub/outputs/v3/job","progress":1.0,"artifacts":[{"role":"preset","path":"/Volumes/Z Slim/StudioHub/outputs/v3/job/reference.json","media_type":"application/json"}]}
        {"id":"other","action":"v3","module":"vocal_rescue","event":"error","code":"license_tier_blocked","message":"The model is restricted."}
        """ + "\n").utf8))
    #expect(events.count == 3)
    guard case .v3Progress(let progress) = events[0].payload,
          case .result(.v3(let result)) = events[1].payload else {
        Issue.record("Expected V3 progress and artifacts")
        return
    }
    #expect(events[0].v3Module == .mixMatcher)
    #expect(progress.stage == "mix_matcher.fit")
    #expect(progress.completedChunks == 3)
    #expect(result.artifacts.first?.role == "preset")
    #expect(result.artifacts.first?.mediaType == .json)
    #expect(events[2].v3Module == .sunoRescue)
    #expect(events[2].errorCode == "license_tier_blocked")
}
