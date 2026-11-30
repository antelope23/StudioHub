import CStudioVocalDSP
import Foundation
import XCTest

final class StretchTests: XCTestCase {
    func testOfflinePitchAndDurationAreIndependent() {
        let sampleRate = 24_000.0
        let input = tone(frequency: 440, sampleRate: sampleRate, frames: 24_000)
        var options = studio_vocal_stretch_default_options()
        options.pitch_semitones = 7

        let output = render(input, sampleRate: sampleRate, options: options, durationFactor: 1.25)

        XCTAssertEqual(output.count, 30_000)
        guard output.count == 30_000 else { return }
        let steadyState = Array(output[6_000..<24_000])
        let peak = strongestTone(steadyState, near: 659.255, sampleRate: sampleRate)
        XCTAssertEqual(peak.frequency, 659.255, accuracy: 6)
        XCTAssertGreaterThan(peak.magnitude, 0.15)
        XCTAssertLessThan(magnitude(steadyState, at: 440, sampleRate: sampleRate), 0.02)
    }

    func testTonalityLimitChangesTheFrequencyMapAboveItsThreshold() {
        let sampleRate = 24_000.0
        let input = tone(frequency: 3_200, sampleRate: sampleRate, frames: 24_000)
        var options = studio_vocal_stretch_default_options()
        options.pitch_semitones = 7
        options.tonality_limit_hz = 2_400

        let output = render(input, sampleRate: sampleRate, options: options)

        guard output.count == input.count else { return XCTFail("Expected one output frame per input frame") }
        let steadyState = Array(output[6_000..<18_000])
        let peak = strongestTone(steadyState, near: 4_177, sampleRate: sampleRate)
        XCTAssertEqual(peak.frequency, 4_177, accuracy: 4)
        XCTAssertGreaterThan(peak.magnitude, 0.25)
        XCTAssertLessThan(magnitude(steadyState, at: 4_795, sampleRate: sampleRate), 0.03)
    }

    func testFormantFactorMovesTheEnvelopeAcrossExistingHarmonics() {
        let sampleRate = 24_000.0
        let harmonics = (1...18).map { harmonic in
            let distance = (Double(harmonic) - 7) / 1.5
            return (harmonic, 0.015 + 0.1 * exp(-0.5 * distance * distance))
        }
        let input = (0..<24_000).map { frame in
            let angle = 2 * Double.pi * 100 * Double(frame) / sampleRate
            return Float(harmonics.reduce(0.0) { energy, partial in
                energy + partial.1 * cos(Double(partial.0) * (angle + 0.41))
            })
        }
        var options = studio_vocal_stretch_default_options()
        options.formant_factor = 1.5
        options.formant_base_hz = 100

        let output = render(input, sampleRate: sampleRate, options: options)

        guard output.count == input.count else { return XCTFail("Expected one output frame per input frame") }
        let steadyState = Array(output[6_000..<18_000])
        XCTAssertGreaterThan(magnitude(steadyState, at: 1_200, sampleRate: sampleRate), 0.075)
        XCTAssertLessThan(magnitude(steadyState, at: 700, sampleRate: sampleRate), 0.075)
    }

    func testOfflineRenderCompensatesLatencyAndKeepsTheEndOfTheClip() {
        let sampleRate = 48_000.0
        var input = [Float](repeating: 0, count: 12_000)
        input[250] = 0.75
        input[11_500] = -0.5

        let output = render(input, sampleRate: sampleRate)

        XCTAssertEqual(output.count, input.count)
        guard output.count == input.count else { return }
        XCTAssertEqual(output[250], 0.75, accuracy: 0.02)
        XCTAssertEqual(output[11_500], -0.5, accuracy: 0.06)
        XCTAssertLessThan(abs(output[3_000]), 0.01)
    }

    func testOfflineShortClipIsRenderedWithPaddedLookahead() {
        let sampleRate = 48_000.0
        var input = [Float](repeating: 0, count: 512)
        input[240] = 0.5

        let output = render(input, sampleRate: sampleRate)

        XCTAssertEqual(output.count, 512)
        guard output.count == 512 else { return }
        XCTAssertEqual(output[240], 0.5, accuracy: 0.05)
    }

    func testStereoPitchShiftPreservesInterchannelPhase() {
        let sampleRate = 24_000.0
        let phase = Double.pi / 3
        var stereo = [Float]()
        for frame in 0..<24_000 {
            let angle = 2 * Double.pi * 440 * Double(frame) / sampleRate
            stereo.append(0.4 * Float(sin(angle)))
            stereo.append(0.25 * Float(sin(angle + phase)))
        }
        var options = studio_vocal_stretch_default_options()
        options.pitch_semitones = 12
        options.formant_factor = 1.1
        options.formant_base_hz = 440

        let output = render(stereo, sampleRate: sampleRate, channels: 2, options: options)

        XCTAssertEqual(output.count, stereo.count)
        guard output.count == stereo.count else { return }
        let left = (6_000..<18_000).map { output[2 * $0] }
        let right = (6_000..<18_000).map { output[2 * $0 + 1] }
        let peak = strongestTone(left, near: 880, sampleRate: sampleRate)
        XCTAssertEqual(peak.frequency, 880, accuracy: 6)
        let leftQuadrature = project(left, at: peak.frequency, sampleRate: sampleRate)
        let rightQuadrature = project(right, at: peak.frequency, sampleRate: sampleRate)
        XCTAssertGreaterThan(hypot(leftQuadrature.0, leftQuadrature.1), 0.09)
        XCTAssertGreaterThan(hypot(rightQuadrature.0, rightQuadrature.1), 0.05)
        let phaseDifference = atan2(
            leftQuadrature.0 * rightQuadrature.1 - leftQuadrature.1 * rightQuadrature.0,
            leftQuadrature.0 * rightQuadrature.0 + leftQuadrature.1 * rightQuadrature.1
        )
        XCTAssertEqual(phaseDifference, phase, accuracy: 0.08)
    }

    func testStreamingLatencyMatchesTheObservedUnityDelay() throws {
        let stretch = try XCTUnwrap(studio_vocal_stretch_create(48_000, 1))
        defer { studio_vocal_stretch_destroy(stretch) }
        XCTAssertEqual(studio_vocal_stretch_block_frames(stretch), 2_400)
        XCTAssertEqual(studio_vocal_stretch_hop_frames(stretch), 720)
        let latency = studio_vocal_stretch_input_latency_frames(stretch) +
            studio_vocal_stretch_output_latency_frames(stretch)
        XCTAssertGreaterThan(latency, 0)

        var input = [Float](repeating: 0, count: 8_192)
        input[1_500] = 0.75
        var output = [Float](repeating: 0, count: input.count)
        for offset in stride(from: 0, to: input.count, by: 128) {
            input.withUnsafeBufferPointer { input in
                output.withUnsafeMutableBufferPointer { output in
                    XCTAssertTrue(studio_vocal_stretch_process(
                        stretch, input.baseAddress! + offset, 128, output.baseAddress! + offset, 128
                    ))
                }
            }
        }

        XCTAssertEqual(output.indices.max(by: { abs(output[$0]) < abs(output[$1]) }), 1_500 + latency)
        guard output.indices.contains(1_500 + latency) else { return }
        XCTAssertEqual(output[1_500 + latency], 0.75, accuracy: 0.02)
    }

    func testStreamingUsesTheCallerSuppliedTimeRatioAcrossIrregularBlocks() throws {
        let sampleRate = 24_000.0
        let stretch = try XCTUnwrap(studio_vocal_stretch_create(sampleRate, 1))
        defer { studio_vocal_stretch_destroy(stretch) }
        var options = studio_vocal_stretch_default_options()
        options.pitch_semitones = 12
        XCTAssertTrue(studio_vocal_stretch_set_options(stretch, options))
        let input = tone(frequency: 300, sampleRate: sampleRate, frames: 12_000)
        var output = [Float](repeating: 0, count: 18_000)

        let blockLengths = [40, 220, 68, 184]
        var inputOffset = 0
        var outputOffset = 0
        var blockIndex = 0
        while inputOffset < input.count {
            let inputFrames = min(blockLengths[blockIndex % blockLengths.count], input.count - inputOffset)
            let outputFrames = inputFrames * 3 / 2
            input.withUnsafeBufferPointer { input in
                output.withUnsafeMutableBufferPointer { output in
                    XCTAssertTrue(studio_vocal_stretch_process(
                        stretch, input.baseAddress! + inputOffset, inputFrames,
                        output.baseAddress! + outputOffset, outputFrames
                    ))
                }
            }
            inputOffset += inputFrames
            outputOffset += outputFrames
            blockIndex += 1
        }

        XCTAssertEqual(outputOffset, output.count)
        let steadyState = Array(output[4_000..<14_000])
        XCTAssertGreaterThan(magnitude(steadyState, at: 600, sampleRate: sampleRate), 0.12)
        XCTAssertLessThan(magnitude(steadyState, at: 300, sampleRate: sampleRate), 0.02)
    }

    func testCompressedStreamingRendersATransientFollowedBySilence() throws {
        let stretch = try XCTUnwrap(studio_vocal_stretch_create(48_000, 1))
        defer { studio_vocal_stretch_destroy(stretch) }
        var input = [Float](repeating: 0, count: 24_000)
        for index in 6_000..<6_120 {
            input[index] = 0.6 * Float(sin(0.21 * Double(index)))
        }
        var output = [Float](repeating: 0, count: 8_000)

        input.withUnsafeBufferPointer { input in
            output.withUnsafeMutableBufferPointer { output in
                for offset in stride(from: 0, to: input.count, by: 120) {
                    XCTAssertTrue(studio_vocal_stretch_process(
                        stretch, input.baseAddress! + offset, 120, output.baseAddress! + offset / 3, 40
                    ))
                }
            }
        }

        XCTAssertGreaterThan(output[3_700..<5_000].map(abs).max() ?? 0, 0.08)
    }

    func testInvalidArgumentsLeaveTheOutputBufferUntouched() throws {
        XCTAssertNil(studio_vocal_stretch_create(.nan, 1))
        XCTAssertNil(studio_vocal_stretch_create(48_000, 3))
        XCTAssertEqual(studio_vocal_stretch_offline_frame_count(1_000, .infinity), 0)
        XCTAssertEqual(studio_vocal_stretch_offline_frame_count(1_000, 0), 0)
        let stretch = try XCTUnwrap(studio_vocal_stretch_create(48_000, 1))
        defer { studio_vocal_stretch_destroy(stretch) }
        var options = studio_vocal_stretch_default_options()
        options.formant_factor = 0
        XCTAssertFalse(studio_vocal_stretch_set_options(stretch, options))
        options = studio_vocal_stretch_default_options()
        options.tonality_limit_hz = 24_001
        XCTAssertFalse(studio_vocal_stretch_set_options(stretch, options))

        var output = [Float](repeating: 99, count: 3)
        output.withUnsafeMutableBufferPointer { output in
            let buffer = output.baseAddress!
            XCTAssertFalse(studio_vocal_stretch_process(stretch, buffer, 2, buffer + 1, 2))
            XCTAssertFalse(studio_vocal_stretch_process(stretch, nil, 2, buffer, 3))
            let input: [Float] = [0.1, 0.2, 0.3]
            input.withUnsafeBufferPointer { input in
                XCTAssertFalse(studio_vocal_stretch_render_offline(
                    48_000, 1, studio_vocal_stretch_default_options(), input.baseAddress, 3,
                    2, buffer, 3
                ))
            }
        }
        XCTAssertEqual(output, [99, 99, 99])
    }

    private func render(
        _ input: [Float], sampleRate: Double, channels: Int = 1,
        options: StudioVocalStretchOptions = studio_vocal_stretch_default_options(),
        durationFactor: Double = 1, file: StaticString = #filePath, line: UInt = #line
    ) -> [Float] {
        let inputFrames = input.count / channels
        let outputFrames = studio_vocal_stretch_offline_frame_count(inputFrames, durationFactor)
        XCTAssertGreaterThan(outputFrames, 0, file: file, line: line)
        guard outputFrames > 0 else { return [] }
        var output = [Float](repeating: 0, count: outputFrames * channels)
        let succeeded = input.withUnsafeBufferPointer { input in
            output.withUnsafeMutableBufferPointer { output in
                studio_vocal_stretch_render_offline(
                    sampleRate, channels, options, input.baseAddress, inputFrames, durationFactor,
                    output.baseAddress, outputFrames
                )
            }
        }
        XCTAssertTrue(succeeded, file: file, line: line)
        return output
    }

    private func tone(frequency: Double, sampleRate: Double, frames: Int) -> [Float] {
        (0..<frames).map { 0.4 * Float(sin(2 * .pi * frequency * Double($0) / sampleRate)) }
    }

    private func project(_ signal: [Float], at frequency: Double, sampleRate: Double) -> (Double, Double) {
        var inPhase = 0.0
        var quadrature = 0.0
        for (index, sample) in signal.enumerated() {
            let angle = 2 * Double.pi * frequency * Double(index) / sampleRate
            inPhase += Double(sample) * sin(angle)
            quadrature += Double(sample) * cos(angle)
        }
        let normalization = 2 / Double(signal.count)
        return (inPhase * normalization, quadrature * normalization)
    }

    private func magnitude(_ signal: [Float], at frequency: Double, sampleRate: Double) -> Double {
        let (inPhase, quadrature) = project(signal, at: frequency, sampleRate: sampleRate)
        return hypot(inPhase, quadrature)
    }

    private func strongestTone(_ signal: [Float], near target: Double, sampleRate: Double)
        -> (frequency: Double, magnitude: Double) {
        stride(from: target - 12, through: target + 12, by: 0.5)
            .map { (frequency: $0, magnitude: magnitude(signal, at: $0, sampleRate: sampleRate)) }
            .max(by: { $0.magnitude < $1.magnitude })!
    }
}
