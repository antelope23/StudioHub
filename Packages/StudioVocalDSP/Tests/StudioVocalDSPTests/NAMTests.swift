import CStudioVocalDSP
import Foundation
import XCTest

final class NAMTests: XCTestCase {
    func testA1CalibrationAndIndependentStereoState() throws {
        let fixture = a1Model(
            activation: "Tanh", metadata: ["input_level_dbu": 12.0, "output_level_dbu": 24.0]
        )
        try withModelFile(fixture) { path in
            let model = try load(path, rate: 48_000, channels: 2, inputTrim: -3, outputTrim: 2)
            defer { studio_vocal_nam_destroy(model) }
            XCTAssertEqual(studio_vocal_nam_latency_frames(model), 0)
            let input: Float = 0.25
            var left = Array(repeating: input, count: 128)
            var right = Array(repeating: Float.zero, count: 128)
            left.withUnsafeMutableBufferPointer { left in
                right.withUnsafeMutableBufferPointer { right in
                    let channels = [left.baseAddress, right.baseAddress]
                    channels.withUnsafeBufferPointer {
                        studio_vocal_nam_process(model, $0.baseAddress, 128)
                    }
                }
            }
            let expected = tanh(input * pow(10, 3.0 / 20)) * pow(10, 8.0 / 20)
            XCTAssertEqual(left[0], expected, accuracy: 0.00002)
            XCTAssertEqual(right.map(abs).max(), 0)
        }
    }

    func testA2ContainerSelectsFullAndLiteWaveNetModels() throws {
        let full = a2Model(channels: 8, gain: 1)
        let lite = a2Model(channels: 3, gain: 0.5)
        let fixture: [String: Any] = [
            "version": "0.7.0", "architecture": "SlimmableContainer", "weights": [Float](),
            "sample_rate": 48_000, "metadata": ["input_level_dbu": 18.0],
            "config": ["submodels": [["max_value": 0.5, "model": lite], ["max_value": 1.0, "model": full]]],
        ]
        try withModelFile(fixture) { path in
            let full = try load(path, rate: 48_000)
            defer { studio_vocal_nam_destroy(full) }
            let lite = try load(path, rate: 48_000, lite: true)
            defer { studio_vocal_nam_destroy(lite) }
            let input: [Float] = [0.4, -0.4, 0, 0.2]
            let fullOutput = render(full, input, chunks: [1, 3])
            let liteOutput = render(lite, input, chunks: [4])
            XCTAssertEqual(fullOutput[0], 0.4, accuracy: 0.000001)
            XCTAssertEqual(fullOutput[1], -0.004, accuracy: 0.000001)
            XCTAssertEqual(liteOutput[0], 0.2, accuracy: 0.000001)
            XCTAssertEqual(liteOutput[1], -0.002, accuracy: 0.000001)
            XCTAssertEqual(studio_vocal_nam_tail_seconds(full), studio_vocal_nam_tail_seconds(lite))
            XCTAssertGreaterThan(studio_vocal_nam_tail_seconds(full), 0.1)
        }
    }

    func testRateConversionHasStableLatencyAcrossCallbackSizesAndResets() throws {
        try withModelFile(a1Model()) { path in
            let model = try load(path, rate: 44_100)
            defer { studio_vocal_nam_destroy(model) }
            let latency = Int(studio_vocal_nam_latency_frames(model))
            XCTAssertGreaterThan(latency, 0)
            XCTAssertLessThanOrEqual(latency, Int(studio_vocal_nam_maximum_latency_frames(44_100)))
            var input = Array(repeating: Float.zero, count: 4_096)
            input[511] = 0.5
            let oneBlock = render(model, input, chunks: [input.count])
            studio_vocal_nam_reset(model)
            let irregular = render(model, input, chunks: [1, 63, 11, 257, 7, 128])
            let peak = try XCTUnwrap(irregular.indices.max { abs(irregular[$0]) < abs(irregular[$1]) })
            XCTAssertEqual(peak, 511 + latency)
            XCTAssertGreaterThan(irregular[peak], 0.35)
            XCTAssertLessThan(zip(oneBlock, irregular).map { abs($0 - $1) }.max() ?? .infinity, 0.000001)
        }
    }

    func testDownsamplingSuppressesFrequenciesAboveTheModelNyquistLimit() throws {
        try withModelFile(a1Model()) { path in
            let model = try load(path, rate: 96_000)
            defer { studio_vocal_nam_destroy(model) }
            let rms: (Double) -> Double = { frequency in
                studio_vocal_nam_reset(model)
                let tone = (0..<9_600).map { sample in
                    0.25 * Float(sin(2 * Double.pi * frequency * Double(sample) / 96_000))
                }
                let output = self.render(model, tone, chunks: [63, 256, 128])
                let steady = output.dropFirst(960)
                return sqrt(steady.reduce(0) { $0 + Double($1 * $1) } / Double(steady.count))
            }
            XCTAssertEqual(rms(1_000), 0.25 / sqrt(2), accuracy: 0.0005)
            XCTAssertLessThan(rms(30_000), 0.001)
        }
    }

    func testResetClearsSameRateModelHistory() throws {
        try withModelFile(a1Model(delayed: true)) { path in
            let model = try load(path, rate: 48_000)
            defer { studio_vocal_nam_destroy(model) }
            XCTAssertEqual(studio_vocal_nam_tail_seconds(model), 1.0 / 48_000, accuracy: 0.00000001)
            XCTAssertEqual(render(model, [0.25, 0], chunks: [1])[1], 0.25, accuracy: 0.000001)
            _ = render(model, [0.75], chunks: [1])
            studio_vocal_nam_reset(model)
            XCTAssertEqual(render(model, [0, 0], chunks: [1]), [0, 0])
        }
    }

    func testPreparedProfileIsAppliedAtTheStartOfEveryRenderPass() throws {
        let halfLevel = 18.0 + 20 * log10(0.5)
        try withModelFile(a1Model(metadata: ["output_level_dbu": halfLevel])) { path in
            let plain = try Strip(configure: disabledDynamics)
            let modeled = try Strip {
                disabledDynamics($0)
                studio_vocal_set_parameter($0, UInt32(STUDIO_VOCAL_NAM_PROFILE.rawValue), 1)
            }
            var error = Array(repeating: CChar.zero, count: 256)
            XCTAssertTrue(studio_vocal_load_nam(modeled.state, 1, path, 18, 0, 0, &error, error.count),
                          errorText(error))
            var impulse = Array(repeating: Float.zero, count: 512)
            impulse[0] = 0.25
            let firstAudible = plain.latency
            let expected = 0.5 * plain.render(impulse, stride: 19).0[firstAudible]
            XCTAssertGreaterThan(abs(expected), 0.1)
            XCTAssertEqual(modeled.render(impulse, stride: 19).0[firstAudible], expected, accuracy: 0.00001)

            studio_vocal_request_reset(modeled.state)
            XCTAssertEqual(modeled.render(impulse, stride: 19).0[firstAudible], expected, accuracy: 0.00001)
        }
    }

    func testMalformedWeightsAreRejected() throws {
        var fixture = a1Model()
        fixture["weights"] = [0.0]
        try withModelFile(fixture) { path in
            var error = Array(repeating: CChar.zero, count: 256)
            let model = studio_vocal_nam_load(path, 48_000, 1, 256, 18, 0, 0, false, &error, error.count)
            defer { studio_vocal_nam_destroy(model) }
            XCTAssertNil(model)
            XCTAssertTrue(errorText(error).localizedCaseInsensitiveContains("weight"))
        }
    }

    private func a1Model(
        activation: String = "Hardtanh", metadata: [String: Double] = [:], delayed: Bool = false
    ) -> [String: Any] {
        // The first convolution tap looks one sample back. The direct-input mixin supplies an undelayed path.
        let weights: [Float] = [1, delayed ? 1 : 0, 0, 0, delayed ? 0 : 1, 0, 0, 1, 0.2, 1]
        return [
            "version": "0.5.0", "architecture": "WaveNet", "metadata": metadata, "weights": weights,
            "config": ["head": NSNull(), "head_scale": 1, "layers": [[
                "input_size": 1, "condition_size": 1, "channels": 1, "kernel_size": 2, "dilations": [1],
                "activation": activation, "gated": false, "head_size": 1, "head_bias": true,
            ]]],
        ]
    }

    private func a2Model(channels: Int, gain: Float) -> [String: Any] {
        let dilations = [1, 3, 7, 17, 41, 101, 239, 1, 3, 7, 17, 41, 101, 239, 1, 13, 1, 3, 7, 17, 41, 101, 239]
        let kernels = Array(repeating: 6, count: 14) + [15, 15] + Array(repeating: 6, count: 7)
        let layer: [String: Any] = [
            "input_size": 1, "condition_size": 1, "channels": channels, "bottleneck": channels,
            "dilations": dilations, "kernel_sizes": kernels,
            "activation": Array(repeating: ["type": "LeakyReLU", "negative_slope": 0.01], count: dilations.count),
            "layer1x1": ["active": true, "groups": 1],
            "head": ["out_channels": 1, "kernel_size": 16, "bias": true],
        ]
        var weights = Array(repeating: Float.zero, count: channels)
        for (index, kernel) in kernels.enumerated() {
            weights += Array(repeating: 0, count: channels * channels * kernel + channels)
            // Drive the first bottleneck channel in the first layer directly from the input.
            weights += [index == 0 ? gain : 0] + Array(repeating: 0, count: channels - 1)
            weights += Array(repeating: 0, count: channels * channels + channels)
        }
        let headIndex = weights.count
        weights += Array(repeating: 0, count: channels * 16)
        weights[headIndex + 15] = 1
        weights += [0.2, 1]
        return [
            "version": "0.7.0", "architecture": "WaveNet", "sample_rate": 48_000, "weights": weights,
            "metadata": ["input_level_dbu": 8.0],
            "config": ["head": NSNull(), "head_scale": 1, "layers": [layer]],
        ]
    }

    private func withModelFile(_ fixture: [String: Any], _ body: (String) throws -> Void) throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).nam")
        try JSONSerialization.data(withJSONObject: fixture).write(to: url, options: .atomic)
        defer { try? FileManager.default.removeItem(at: url) }
        try body(url.path)
    }

    private func load(
        _ path: String, rate: Double, channels: UInt32 = 1, inputTrim: Float = 0, outputTrim: Float = 0, lite: Bool = false
    ) throws -> OpaquePointer {
        var error = Array(repeating: CChar.zero, count: 512)
        let model = studio_vocal_nam_load(path, rate, channels, 256, 18, inputTrim, outputTrim, lite, &error, error.count)
        return try XCTUnwrap(model, errorText(error))
    }

    private func errorText(_ error: [CChar]) -> String {
        String(decoding: error.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private func render(_ model: OpaquePointer, _ input: [Float], chunks: [Int]) -> [Float] {
        var output = input
        output.withUnsafeMutableBufferPointer { buffer in
            var offset = 0
            var chunk = 0
            while offset < buffer.count {
                let count = min(chunks[chunk % chunks.count], buffer.count - offset)
                var channel = buffer.baseAddress?.advanced(by: offset)
                studio_vocal_nam_process(model, &channel, UInt32(count))
                offset += count
                chunk += 1
            }
        }
        return output
    }
}
