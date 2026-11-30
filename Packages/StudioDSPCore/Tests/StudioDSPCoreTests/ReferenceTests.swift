import CStudioDSP
import Darwin
import Testing

@Test func referenceLoudnessMatchesTheThreeSecondLiveMix() throws {
    let rate: UInt32 = 48_000
    let effect = try #require(studio_dsp_effect_create())
    defer { studio_dsp_effect_destroy(effect) }
    #expect(studio_dsp_effect_prepare(effect, rate, 1))

    let count = Int(rate) / 10
    let mix = (0..<count).map { 0.1 * Float(sin(2 * .pi * Double($0) / 48)) }
    for _ in 0..<31 {
        var block = mix
        _ = studio_dsp_effect_process(effect, &block, count)
    }
    let mixLUFS = studio_dsp_effect_read_levels(effect).short_term_lufs
    #expect(mixLUFS.isFinite)

    let reference = mix.map { $0 * 2 }
    try enqueueReference(effect, reference, levels: [mixLUFS + 20 * log10f(2)])
    studio_dsp_effect_set_parameter(effect, 1, 1)
    var matched = mix
    for _ in 0..<8 {
        matched = mix
        _ = studio_dsp_effect_process(effect, &matched, count)
    }
    #expect(abs(rms(matched) - rms(mix)) < 0.0001)

    studio_dsp_effect_set_parameter(effect, 2, 0)
    var unmatched = mix
    for _ in 0..<8 {
        unmatched = mix
        _ = studio_dsp_effect_process(effect, &unmatched, count)
    }
    #expect(abs(rms(unmatched) - rms(reference)) < 0.0001)
}

@Test func referencePublishesLatestBufferAndKeepsOfflineOutputOnMix() throws {
    let effect = try #require(studio_dsp_effect_create())
    defer { studio_dsp_effect_destroy(effect) }
    #expect(studio_dsp_effect_prepare(effect, 48_000, 1))
    studio_dsp_effect_set_parameter(effect, 1, 1)

    try enqueueReference(effect, [0.25], levels: [.nan])
    try enqueueReference(effect, [0.5], levels: [.nan])
    #expect(studio_dsp_effect_tail_time(effect) == .infinity)
    var block = [Float](repeating: 0.125, count: 512)
    _ = studio_dsp_effect_process(effect, &block, block.count)
    #expect(block[0] > 0.125 && block[0] < 0.5)
    #expect(block[239...].allSatisfy { $0 == 0.5 })

    try enqueueReference(effect, [0.75], levels: [.nan])
    block = [Float](repeating: 0.125, count: 512)
    _ = studio_dsp_effect_process(effect, &block, block.count)
    #expect(block[0] > 0.125 && block[0] < 0.5)
    #expect(block[239] == 0.125)
    #expect(block[479...].allSatisfy { $0 == 0.75 })

    studio_dsp_effect_set_offline(effect, true)
    #expect(studio_dsp_effect_tail_time(effect) == 0)
    block = [Float](repeating: 0.125, count: 512)
    _ = studio_dsp_effect_process(effect, &block, block.count)
    #expect(block.allSatisfy { $0 == 0.125 })
}

private func enqueueReference(_ effect: OpaquePointer, _ pcm: [Float], levels: [Float]) throws {
    let prepared = studio_dsp_reference_create(pcm.count, 1, 4800, levels, levels.count)
    let reference = try #require(prepared)
    var published = false
    defer { if !published { studio_dsp_reference_destroy(reference) } }
    let samples = studio_dsp_reference_samples(reference)!
    pcm.withUnsafeBufferPointer { samples.update(from: $0.baseAddress!, count: pcm.count) }
    published = studio_dsp_effect_publish_reference(effect, reference, pcm.count)
    try #require(published)
}

private func rms(_ samples: [Float]) -> Float {
    sqrtf(samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count))
}
