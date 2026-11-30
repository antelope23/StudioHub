import CStudioVocalDSP
import CryptoKit
import Foundation
import XCTest

final class PresetTests: XCTestCase {
    func testCanonicalPresetPreservesPhaseAndUsesExplicitGainAtTheReportedLatency() throws {
        var json = try fixture()
        json["input_gain_db"] = 6.020599913279624
        json["output_gain_db"] = -3.010299956639812
        try withPreset(json) { path in
            let definition = try XCTUnwrap(studio_vocal_preset_open(path.path, 48_000, nil, 0))
            defer { studio_vocal_preset_destroy(definition) }
            let preset = try XCTUnwrap(studio_vocal_preset_prepare(definition, nil, 48_000, 2, 256, nil, 0))
            defer { studio_vocal_preset_processor_destroy(preset) }
            let latency = Int(studio_vocal_preset_latency(preset))
            var left = [Float](repeating: 0, count: 256)
            var right = [Float](repeating: 0, count: 256)
            left[0] = 0.2
            right[0] = -0.1
            XCTAssertTrue(studio_vocal_preset_process(preset, &left, &right, 256, false))
            XCTAssertTrue(left.prefix(latency).allSatisfy { $0 == 0 })
            XCTAssertEqual(left[latency], 0.2828427, accuracy: 1e-6)
            XCTAssertEqual(right[latency], -0.14142135, accuracy: 1e-6)
            XCTAssertEqual(studio_vocal_preset_tail(preset), 0)
        }
    }

    func testPresetRejectsDuplicateKeysAndUnknownVersions() throws {
        var json = try fixture()
        json["schema_version"] = 2
        try withPreset(json) { path in
            XCTAssertNil(studio_vocal_preset_open(path.path, 48_000, nil, 0))
            json["schema_version"] = 1
            let bytes = try JSONSerialization.data(withJSONObject: json)
            let valid = String(decoding: bytes, as: UTF8.self)
            let duplicate = "{\"id\":\"other\"," + valid.dropFirst()
            try duplicate.write(to: path, atomically: true, encoding: .utf8)
            XCTAssertNil(studio_vocal_preset_open(path.path, 48_000, nil, 0))
        }
    }

    func testDelayTailMakesFirstStereoEchoAtTheSpecifiedFrame() throws {
        var json = try fixture()
        var delay = try XCTUnwrap(json["delay"] as? [String: Any])
        delay["enabled"] = true
        delay["time_ms"] = 10
        delay["feedback"] = 0
        delay["wet"] = 1
        json["delay"] = delay
        try withPreset(json) { path in
            let definition = try XCTUnwrap(studio_vocal_preset_open(path.path, 48_000, nil, 0))
            defer { studio_vocal_preset_destroy(definition) }
            let preset = try XCTUnwrap(studio_vocal_preset_prepare(definition, nil, 48_000, 2, 1_024, nil, 0))
            defer { studio_vocal_preset_processor_destroy(preset) }
            let echo = Int(studio_vocal_preset_latency(preset)) + 480
            var left = [Float](repeating: 0, count: 1_024)
            var right = left
            left[0] = 0.5
            XCTAssertTrue(studio_vocal_preset_process(preset, &left, &right, 1_024, false))
            XCTAssertTrue(left.prefix(echo).allSatisfy { $0 == 0 })
            XCTAssertGreaterThan(left[echo], 0.25)
            XCTAssertTrue(right.allSatisfy { $0 == 0 })
            XCTAssertEqual(studio_vocal_preset_tail(preset), 0.01, accuracy: 1e-12)
        }
    }

    func testRegisteredS4DExportRendersItsCausalImpulseResponseAndRejectsModifiedWeights() throws {
        let modelRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = modelRoot.appendingPathComponent("test-s4d")
        try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: modelRoot) }
        let weights = model.appendingPathComponent("weights.json")
        let decay = 8 * log(2.0)
        let export: [String: Any] = [
            "format": "s4d-kernel-v1", "log_dt": log(0.125), "direct": 0.2, "activation": "linear",
            "modes": [["log_a_real": log(decay), "a_imag": 0, "c_real": decay, "c_imag": 0]],
        ]
        let bytes = try JSONSerialization.data(withJSONObject: export)
        try bytes.write(to: weights)
        let sha = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let manifest: [String: Any] = [
            "id": "test-s4d", "mode": "rtneural_s4d", "sample_rate_hz": 48_000, "artifact": weights.lastPathComponent,
            "sha256": sha, "license": "MIT", "license_tier": "commercial_safe",
        ]
        try JSONSerialization.data(withJSONObject: manifest).write(to: model.appendingPathComponent("manifest.json"))
        var json = try fixture()
        json["saturation"] = ["enabled": true, "mode": "rtneural_s4d", "model_id": "test-s4d", "drive_db": 0, "wet": 1]

        try withPreset(json) { path in
            let definition = try XCTUnwrap(studio_vocal_preset_open(path.path, 48_000, nil, 0))
            defer { studio_vocal_preset_destroy(definition) }
            let preset = try XCTUnwrap(studio_vocal_preset_prepare(definition, modelRoot.path, 48_000, 1, 256, nil, 0))
            defer { studio_vocal_preset_processor_destroy(preset) }
            let latency = Int(studio_vocal_preset_latency(preset))
            var samples = [Float](repeating: 0, count: 256)
            samples[0] = 0.25
            XCTAssertTrue(studio_vocal_preset_process(preset, &samples, nil, 256, false))
            XCTAssertEqual(samples[latency], 0.3, accuracy: 1e-7)
            XCTAssertEqual(samples[latency + 1], 0.125, accuracy: 1e-7)
            XCTAssertEqual(samples[latency + 2], 0.0625, accuracy: 1e-7)
            XCTAssertEqual(ceil(studio_vocal_preset_tail(preset) * 48_000), 10)
            try Data("{}".utf8).write(to: weights)
            XCTAssertFalse(studio_vocal_preset_validate_model(definition, modelRoot.path, 48_000, nil, 0))
        }
    }

    private func fixture() throws -> [String: Any] {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: root.appendingPathComponent("SPEC_V3.md"), encoding: .utf8)
        let start = try XCTUnwrap(text.range(of: "```json\n")).upperBound
        let end = try XCTUnwrap(text[start...].range(of: "```")).lowerBound
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text[start..<end].utf8)) as? [String: Any])
    }

    private func withPreset(_ json: [String: Any], _ run: (URL) throws -> Void) throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: path) }
        try JSONSerialization.data(withJSONObject: json).write(to: path)
        try run(path)
    }
}
