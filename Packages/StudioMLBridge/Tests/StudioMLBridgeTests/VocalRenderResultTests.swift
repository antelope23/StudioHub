import Foundation
@testable import StudioMLBridge
import Testing

private let source = URL(fileURLWithPath: "/input/lead.wav")
private let reference = URL(fileURLWithPath: "/input/reference.wav")

private func result(_ operation: WorkerV3Operation, _ files: [(String, String)]) throws -> VocalRenderResult {
    let artifacts = files.map { role, name in
        ["role": role, "path": "/output/" + name, "media_type": name.hasSuffix(".wav") ? "audio/wav" : "application/json"]
    }
    let payload: [String: Any] = ["output_dir": "/output", "progress": 1, "artifacts": artifacts]
    let output = try JSONDecoder().decode(WorkerV3Result.self, from: JSONSerialization.data(withJSONObject: payload))
    return VocalRenderResult(result: output, request: .init(input: source, operation: operation))
}

@Test func vocalResultsPreferTheFinishedAudioRegardlessOfPublicationOrder() throws {
    let suno = try result(.sunoRescue(.init()), [("instrumental", "music.wav"), ("rescued_vocal", "lead.wav"),
                                               ("vocals_backing", "backing.wav")])
    #expect(suno.main.artifact.role == "rescued_vocal")
    #expect(suno.main.original == source)
    #expect(suno.layers.map(\.title) == ["Инструментал", "Бэк-вокал"])

    let choir = try result(.voiceLab(.init(model: .soulX, source: .reference(reference), choirPreset: .gospel)),
                           [("dry_voice", "voice_01.wav"), ("dry_voice", "voice_02.wav"),
                            ("voice_layout", "layout.json"), ("voice_mix", "choir.wav")])
    #expect(choir.main.title == "Сведённый хор")
    #expect(choir.layers.map(\.title) == ["Сухая партия 1", "Сухая партия 2"])
    let mixerTitles = choir.voiceLayerTitles()
    #expect(choir.layers.map { mixerTitles[$0.id] } == ["Сухая партия 1", "Сухая партия 2"])
    #expect(choir.documents.map(\.artifact.role) == ["voice_layout"])
}

@Test func alignedTakesKeepTheirOwnOriginalWithoutComparingAgainstTheLead() throws {
    let second = URL(fileURLWithPath: "/input/harmony.wav")
    let render = try result(.vocalAlign(.init(reference: reference, backings: [second])),
                            [("warp_map", "warp_01.json"), ("aligned_vocal", "aligned_02.wav"),
                             ("aligned_vocal", "aligned_01.wav"), ("warp_map", "warp_02.json")])
    #expect(render.main.artifact.url.lastPathComponent == "aligned_01.wav")
    #expect(render.main.original == source)
    #expect(render.layers.first?.original == second)
    #expect(render.layers.first?.title.contains("harmony") == true)
}

@Test func matcherSeparatesPresetAndReportFromThePreviewAndHandlesPresetOnlyResults() throws {
    let match = WorkerV3Operation.mixMatcher(.init(reference: reference, scope: .vocal))
    let docs = [("fit_report", "report.json"), ("preset", "preset.json")]
    let preview = try result(match, docs + [("mix_preview", "matched.wav")])
    #expect(preview.main.artifact.role == "mix_preview")
    #expect(preview.main.original == source)
    let presetOnly = try result(match, docs)
    #expect(presetOnly.main.artifact.role == "preset")
    #expect(presetOnly.main.original == nil)
    #expect(presetOnly.documents.count == 1)
}
