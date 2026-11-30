import CStudioDSP
import Darwin
import Testing

func feedMeterTone(
    _ meter: OpaquePointer,
    frames: Int,
    sampleRate: UInt32 = 48_000,
    frequency: Double = 1_000,
    amplitudes: [Double],
    phase: Double = 0,
    fadeFrames: Int = 0
) {
    let phaseStep = 2 * Double.pi * frequency / Double(sampleRate)
    var interleaved = [Float](repeating: 0, count: frames * amplitudes.count)
    for frame in 0..<frames {
        let fade = fadeFrames > 0 ? Double(min(frame, frames - 1 - frame, fadeFrames)) / Double(fadeFrames) : 1
        let sample = fade * sin(Double(frame) * phaseStep + phase)
        for (channel, amplitude) in amplitudes.enumerated() {
            interleaved[frame * amplitudes.count + channel] = Float(sample * amplitude)
        }
    }
    studio_dsp_meter_process(meter, interleaved, frames)
}

private struct KWeightingCase: Sendable {
    let rate: UInt32
    let bassLUFS: Double
    let trebleLUFS: Double
}

// Steady-state values from the product of the two biquad frequency responses
// for a stereo sine with a -23 dBFS peak on each channel.
@Test(arguments: [
    KWeightingCase(rate: 44_100, bassLUFS: -27.62123, trebleLUFS: -19.64419),
    KWeightingCase(rate: 48_000, bassLUFS: -27.62505, trebleLUFS: -19.64805),
    KWeightingCase(rate: 88_200, bassLUFS: -27.64477, trebleLUFS: -19.66804),
    KWeightingCase(rate: 96_000, bassLUFS: -27.64669, trebleLUFS: -19.66998),
])
private func meterMatchesKWeightingAtEachSampleRate(_ reference: KWeightingCase) throws {
    let meter = try #require(studio_dsp_meter_create(reference.rate, STUDIO_DSP_METER_STEREO, 16))
    defer { studio_dsp_meter_destroy(meter) }
    let amplitude = pow(10, -23.0 / 20)

    for (frequency, expected) in [(50.0, reference.bassLUFS), (14_000.0, reference.trebleLUFS)] {
        studio_dsp_meter_reset(meter)
        feedMeterTone(meter, frames: Int(reference.rate), sampleRate: reference.rate,
                      frequency: frequency, amplitudes: [amplitude, amplitude])
        let level = studio_dsp_meter_read_loudness(meter).momentary_lufs
        #expect(abs(level - expected) <= 0.0005)
    }
}

@Test func integratedLoudnessUsesCompleteBlocksAtHundredMillisecondHops() throws {
    let meter = try #require(studio_dsp_meter_create(48_000, STUDIO_DSP_METER_STEREO, 2))
    defer { studio_dsp_meter_destroy(meter) }

    feedMeterTone(meter, frames: 19_152, amplitudes: [0.1, 0.1])
    #expect(studio_dsp_meter_read_integrated_loudness(meter).lufs == -.infinity)
    feedMeterTone(meter, frames: 48, amplitudes: [0.1, 0.1])
    let first = studio_dsp_meter_read_integrated_loudness(meter).lufs
    #expect(abs(first - (-19.9933)) <= 0.01)

    feedMeterTone(meter, frames: 4_752, amplitudes: [0.4, 0.4])
    #expect(studio_dsp_meter_read_integrated_loudness(meter).lufs == first)
    feedMeterTone(meter, frames: 48, amplitudes: [0.4, 0.4])
    let second = studio_dsp_meter_read_integrated_loudness(meter)
    #expect(abs(second.lufs - (-15.407)) <= 0.02)
    #expect(!second.history_truncated)

    feedMeterTone(meter, frames: 4_800, amplitudes: [0.4, 0.4])
    let truncated = studio_dsp_meter_read_integrated_loudness(meter)
    #expect(truncated.lufs == second.lufs)
    #expect(truncated.history_truncated)
}

@Test func integratedLoudnessAppliesAbsoluteAndRelativeGates() throws {
    let meter = try #require(studio_dsp_meter_create(48_000, STUDIO_DSP_METER_STEREO, 32))
    defer { studio_dsp_meter_destroy(meter) }

    let belowGate = pow(10, -72.0 / 20)
    feedMeterTone(meter, frames: 48_000, amplitudes: [belowGate, belowGate])
    #expect(studio_dsp_meter_read_integrated_loudness(meter).lufs == -.infinity)

    studio_dsp_meter_reset(meter)
    let quiet = pow(10, -46.0 / 20)
    feedMeterTone(meter, frames: 48_000, amplitudes: [quiet, quiet])
    #expect(abs(studio_dsp_meter_read_integrated_loudness(meter).lufs - (-46)) <= 0.02)

    // The gate drops the quiet-only blocks. Seven full loud blocks and the
    // three overlapping transition blocks contribute to the expected mean.
    feedMeterTone(meter, frames: 48_000, amplitudes: [0.1, 0.1])
    #expect(abs(studio_dsp_meter_read_integrated_loudness(meter).lufs - (-20.70)) <= 0.03)
}

@Test func truePeakIncludesFinalFilterTailAndLeavesLiveStateIntact() throws {
    let meter = try #require(studio_dsp_meter_create(48_000, STUDIO_DSP_METER_MONO, 1))
    defer { studio_dsp_meter_destroy(meter) }

    studio_dsp_meter_process(meter, [1, 1], 2)
    #expect(studio_dsp_meter_read_true_peak(meter, false) == 0)
    let finalPeak = studio_dsp_meter_read_true_peak(meter, true)
    #expect(abs(finalPeak - 1.90250) <= 0.0001)
    #expect(studio_dsp_meter_read_true_peak(meter, false) == 0)

    studio_dsp_meter_reset(meter)
    #expect(studio_dsp_meter_read_true_peak(meter, true) == -.infinity)
    #expect(studio_dsp_meter_read_loudness(meter).max_momentary_lufs == -.infinity)
}

@Test func resetHoldStartsANewMeasurementWhileShortTermKeepsRunning() throws {
    let meter = try #require(studio_dsp_meter_create(48_000, STUDIO_DSP_METER_STEREO, 30))
    defer { studio_dsp_meter_destroy(meter) }
    feedMeterTone(meter, frames: 144_000, amplitudes: [0.5, 0.5])
    let shortTerm = studio_dsp_meter_read_loudness(meter).short_term_lufs

    studio_dsp_meter_reset_hold(meter)
    #expect(studio_dsp_meter_read_loudness(meter).short_term_lufs == shortTerm)
    #expect(studio_dsp_meter_read_integrated_loudness(meter).lufs == -.infinity)
    #expect(studio_dsp_meter_read_true_peak(meter, true) == -.infinity)

    feedMeterTone(meter, frames: 19_152, amplitudes: [0.1, 0.1])
    #expect(studio_dsp_meter_read_integrated_loudness(meter).lufs == -.infinity)
    feedMeterTone(meter, frames: 48, amplitudes: [0.1, 0.1])
    #expect(abs(studio_dsp_meter_read_integrated_loudness(meter).lufs - (-20)) < 0.1)
    #expect(abs(studio_dsp_meter_read_true_peak(meter, false) - (-20)) < 0.3)
}

@Test func lfeContributesToTruePeakAndIsExcludedFromLoudness() throws {
    let meter = try #require(studio_dsp_meter_create(48_000, STUDIO_DSP_METER_5_1, 16))
    defer { studio_dsp_meter_destroy(meter) }

    feedMeterTone(meter, frames: 48_000, amplitudes: [0, 0, 0, 0.5, 0, 0])
    #expect(studio_dsp_meter_read_integrated_loudness(meter).lufs == -.infinity)
    #expect(studio_dsp_meter_read_loudness(meter).momentary_lufs == -.infinity)
    #expect(abs(studio_dsp_meter_read_true_peak(meter, true) - (-6.0206)) <= 0.2)
}
