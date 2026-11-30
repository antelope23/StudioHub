import CStudioDSP
import Darwin
import Testing

@Test func convolutionMatchesDirectFIRAcrossIrregularBlocks() throws {
    let effect = try #require(studio_dsp_effect_create())
    defer { studio_dsp_effect_destroy(effect) }
    #expect(studio_dsp_effect_prepare(effect, 48_000, 1))

    let taps = (0...513).map { Float(sin(0.15 * Double($0) + 1)) / Float(1 + $0) }
    let installed = studio_dsp_effect_set_ir(effect, 1, 48_000, taps, nil, taps.count)
    #expect(installed)
    studio_dsp_effect_set_parameter(effect, 3, 1)
    #expect(studio_dsp_effect_tail_time(effect) == 513.0 / 48_000)

    var input = (0..<701).map { Float(0.2 * cos(0.7 * Double($0)) + 0.1) }
    input.append(contentsOf: repeatElement(0, count: 600))
    var rendered = input
    let blockSizes = [1, 21, 137, 511, 7, 512, 112]
    var offset = 0
    for count in blockSizes {
        let chunk = min(count, input.count - offset)
        rendered.withUnsafeMutableBufferPointer { buffer in
            _ = studio_dsp_effect_process(effect, buffer.baseAddress! + offset, chunk)
        }
        offset += chunk
    }
    #expect(offset == input.count)

    var maximumError: Float = 0
    for frame in input.indices {
        var direct: Float = 0
        for tap in 0...min(frame, taps.count - 1) {
            direct += input[frame - tap] * taps[tap]
        }
        maximumError = max(maximumError, abs(rendered[frame] - direct))
    }
    #expect(abs(rendered[0] - input[0] * taps[0]) < 1e-6)
    #expect(maximumError < 1e-5)
    #expect(rendered[1214...].allSatisfy { $0 == 0 })
}

@Test(arguments: [44_100, 96_000])
func convolutionSwitchesProfilesInExactlyTwentyMilliseconds(_ sampleRate: UInt32) throws {
    let effect = try #require(studio_dsp_effect_create())
    defer { studio_dsp_effect_destroy(effect) }
    #expect(studio_dsp_effect_prepare(effect, sampleRate, 1))
    var tap: Float = 0.25
    let installed = studio_dsp_effect_set_ir(effect, 1, sampleRate, &tap, nil, 1)
    #expect(installed)
    var prefix = [Float](repeating: 1, count: 173)
    _ = studio_dsp_effect_process(effect, &prefix, prefix.count)
    #expect(prefix.allSatisfy { $0 == 1 })

    studio_dsp_effect_set_parameter(effect, 3, 1)
    let fadeFrames = Int(sampleRate) / 50
    var fade = [Float](repeating: 1, count: fadeFrames + 17)
    _ = studio_dsp_effect_process(effect, &fade, fade.count)
    let largestStep = zip([1] + fade, fade).map { abs($0 - $1) }.max() ?? 0
    #expect(largestStep <= 0.75 / Float(fadeFrames) + 1e-6)
    #expect(fade[fadeFrames - 2] > 0.25)
    #expect(fade[(fadeFrames - 1)...].allSatisfy { $0 == 0.25 })
}

@Test func convolutionHasFiveDistinctBuiltInResponsesAndThePhoneClipsSoftly() throws {
    let effect = try #require(studio_dsp_effect_create())
    defer { studio_dsp_effect_destroy(effect) }
    #expect(studio_dsp_effect_prepare(effect, 48_000, 1))

    func response(profile: Float, amplitude: Float = 1) -> [Float] {
        studio_dsp_effect_set_parameter(effect, 3, profile)
        studio_dsp_effect_request_reset(effect)
        var signal = [amplitude] + [Float](repeating: 0, count: 4095)
        _ = studio_dsp_effect_process(effect, &signal, signal.count)
        return signal
    }
    let responses = (1...5).map { response(profile: Float($0)) }
    #expect(Set(responses).count == 5)
    #expect(responses.allSatisfy { $0[0] != 0 && $0.suffix(1).allSatisfy { $0 == 0 } })

    let phoneQuiet = response(profile: 2, amplitude: 0.05)
    let phoneLoud = response(profile: 2, amplitude: 20)
    #expect(abs(phoneLoud[0]) > abs(phoneQuiet[0]))
    #expect(abs(phoneLoud[0]) < 1)
    #expect(abs(phoneLoud[0]) < 400 * abs(phoneQuiet[0]))
}

@Test(arguments: [[Float(0), 1, 0], [1, 0, 0]])
func convolutionResamplesIRWithoutDroppingOrChangingImpulseGain(_ taps: [Float]) throws {
    let effect = try #require(studio_dsp_effect_create())
    defer { studio_dsp_effect_destroy(effect) }
    #expect(studio_dsp_effect_prepare(effect, 48_000, 1))
    let installed = studio_dsp_effect_set_ir(effect, 1, 96_000, taps, nil, taps.count)
    #expect(installed)
    studio_dsp_effect_set_parameter(effect, 3, 1)

    var pulse: [Float] = [1, 0, 0]
    _ = studio_dsp_effect_process(effect, &pulse, pulse.count)
    #expect(abs(pulse.reduce(0, +) - 1) < 1e-6)
    #expect(pulse[0] > 0)
    #expect(pulse[2] == 0)
}
