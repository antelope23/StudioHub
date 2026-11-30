import CStudioDSP
import Testing

@Test func effectRoutesMidAndSideAndKeepsBypassDry() throws {
    let effect = try #require(studio_dsp_effect_create())
    defer { studio_dsp_effect_destroy(effect) }
    #expect(studio_dsp_effect_prepare(effect, 48_000, 2))

    var audio: [Float] = [0.75, 0.25, 0.5, -0.5]
    studio_dsp_effect_set_parameter(effect, 4, 1)
    #expect(studio_dsp_effect_process(effect, &audio, 2))
    #expect(audio == [0.5, 0.5, 0, 0])

    audio = [0.75, 0.25, 0.5, -0.5]
    studio_dsp_effect_set_parameter(effect, 5, 1)
    #expect(studio_dsp_effect_process(effect, &audio, 2))
    #expect(audio == [0.25, 0.25, 0.5, 0.5])

    audio = [0.75, 0.25, 0.5, -0.5]
    studio_dsp_effect_set_parameter(effect, 0, 1)
    #expect(studio_dsp_effect_process(effect, &audio, 2))
    #expect(audio == [0.75, 0.25, 0.5, -0.5])
}

@Test func effectPublishesTruePeakAndResetsItsHold() throws {
    let effect = try #require(studio_dsp_effect_create())
    defer { studio_dsp_effect_destroy(effect) }
    #expect(studio_dsp_effect_prepare(effect, 192_000, 1))

    var pulse: [Float] = [0.5]
    #expect(studio_dsp_effect_process(effect, &pulse, 1))
    #expect(abs(studio_dsp_effect_read_levels(effect).true_peak_dbtp + 6.02) <= 0.01)
    studio_dsp_effect_request_meter_reset(effect)
    var silence: [Float] = [0]
    #expect(!studio_dsp_effect_process(effect, &silence, 1))
    #expect(studio_dsp_effect_read_levels(effect).true_peak_dbtp == -.infinity)
}
