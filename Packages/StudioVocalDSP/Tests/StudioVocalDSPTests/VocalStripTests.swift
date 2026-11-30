import CStudioVocalDSP
import Foundation
import Testing

private let rate = 48_000.0

final class Strip {
    let state: OpaquePointer

    init(channels: UInt32 = 1, maxFrames: UInt32 = 257, sampleRate: Double = 48_000,
         configure: (OpaquePointer) -> Void = { _ in }) throws {
        state = try #require(studio_vocal_create())
        configure(state)
        guard studio_vocal_prepare(state, sampleRate, channels, maxFrames) else {
            studio_vocal_destroy(state)
            throw CocoaError(.featureUnsupported)
        }
    }

    deinit { studio_vocal_destroy(state) }

    var latency: Int { Int(studio_vocal_latency_frames(state)) }

    func set(_ parameter: StudioVocalParameter, _ value: Float) {
        studio_vocal_set_parameter(state, UInt32(parameter.rawValue), value)
    }

    func render(_ input: [Float], right: [Float]? = nil, stride: Int = 257) -> ([Float], [Float]?) {
        var l = input
        var r = right ?? []
        l.withUnsafeMutableBufferPointer { left in
            r.withUnsafeMutableBufferPointer { right in
                var cursor = 0
                while cursor < left.count {
                    let count = min(stride, left.count - cursor)
                    _ = studio_vocal_process(state, left.baseAddress! + cursor,
                                             right.baseAddress.map { right.isEmpty ? nil : $0 + cursor } ?? nil,
                                             UInt32(count))
                    cursor += count
                }
            }
        }
        return (l, right == nil ? nil : r)
    }
}

func tone(_ frequency: Double, amplitude: Float = 0.65, count: Int = 24_000, sampleRate: Double = 48_000) -> [Float] {
    (0..<count).map { amplitude * Float(sin(2 * .pi * frequency * Double($0) / sampleRate)) }
}

func rms<S: Collection>(_ samples: S) -> Double where S.Element == Float {
    sqrt(samples.reduce(0) { $0 + Double($1) * Double($1) } / Double(samples.count))
}

func disabledDynamics(_ strip: OpaquePointer) {
    for parameter in [STUDIO_VOCAL_DYN_EQ, STUDIO_VOCAL_DE_ESSER, STUDIO_VOCAL_PEAK_REDUCTION] {
        studio_vocal_set_parameter(strip, UInt32(parameter.rawValue), 0)
    }
}

@Test func bypassKeepsExactlyTheReportedDelay() throws {
    let strip = try Strip { studio_vocal_set_parameter($0, UInt32(STUDIO_VOCAL_BYPASS.rawValue), 1) }
    let signal = tone(441)
    let output = strip.render(signal, stride: 19).0
    #expect(output.prefix(strip.latency).allSatisfy { $0 == 0 })
    #expect(output.dropFirst(strip.latency).elementsEqual(signal.dropLast(strip.latency)))
}

@Test func vocalHighPassHasFourthOrderSlope() throws {
    let low = try Strip(configure: disabledDynamics).render(tone(20)).0
    let higher = try Strip(configure: disabledDynamics).render(tone(40)).0
    let pass = try Strip(configure: disabledDynamics).render(tone(400)).0
    #expect(rms(low.suffix(12_000)) / rms(higher.suffix(12_000)) < 0.075)
    #expect(rms(pass.suffix(12_000)) > 0.44)
}

@Test func dynamicEQTargetsTheWhistleBand() throws {
    func response(_ frequency: Double, amount: Float) throws -> Double {
        let strip = try Strip {
            disabledDynamics($0)
            studio_vocal_set_parameter($0, UInt32(STUDIO_VOCAL_DYN_EQ.rawValue), amount)
        }
        return rms(strip.render(tone(frequency)).0.suffix(12_000))
    }
    let whistle = try response(3500, amount: 100) / response(3500, amount: 0)
    let vocal = try response(600, amount: 100) / response(600, amount: 0)
    #expect(whistle < 0.45)
    #expect(vocal > 0.96)
}

@Test func deEsserControlsBothSibilanceBands() throws {
    for frequency in [4900.0, 9300.0] {
        let dry = try Strip(configure: disabledDynamics)
        let wet = try Strip {
            disabledDynamics($0)
            studio_vocal_set_parameter($0, UInt32(STUDIO_VOCAL_DE_ESSER.rawValue), 100)
        }
        let signal = tone(frequency)
        #expect(rms(wet.render(signal).0.suffix(12_000)) < 0.55 * rms(dry.render(signal).0.suffix(12_000)))
    }
}

@Test func transientsCanBeRaisedAndSoftened() throws {
    let burst = Array(repeating: Float.zero, count: 1024) + tone(3000, amplitude: 0.3, count: 1024)
    func attack(_ value: Float) throws -> Double {
        let strip = try Strip {
            disabledDynamics($0)
            studio_vocal_set_parameter($0, UInt32(STUDIO_VOCAL_TRANSIENT.rawValue), value)
        }
        let start = 1024 + strip.latency
        return rms(strip.render(burst).0[start..<(start + 180)])
    }
    let plain = try attack(0)
    #expect(try attack(100) > plain * 1.1)
    #expect(try attack(-100) < plain * 0.90)
}

@Test func sideHighPassAndPhaseCorrelation() throws {
    let signal = tone(110)
    let mid = try Strip(channels: 2, configure: disabledDynamics).render(signal, right: signal).0
    let side = try Strip(channels: 2, configure: disabledDynamics).render(signal, right: signal.map(-))
    #expect(rms(side.0.suffix(12_000)) < rms(mid.suffix(12_000)) * 0.32)
    let right = try #require(side.1)
    let correlation = studio_vocal_phase_correlation(side.0, right, UInt32(signal.count))
    #expect(abs(correlation + 1) < 0.0001)
    #expect(studio_vocal_phase_correlation(signal, nil, UInt32(signal.count)) == 0)
    #expect(abs(studio_vocal_phase_correlation(signal, signal, UInt32(signal.count)) - 1) < 0.0001)
}

@Test func presetUpdatesOnlyItsSpecifiedControls() throws {
    let strip = try Strip {
        let address = Int(STUDIO_VOCAL_DE_ESSER.rawValue)
        var values = [Float](repeating: 0, count: Int(STUDIO_VOCAL_PARAMETER_COUNT.rawValue))
        values[address] = 63
        #expect(studio_vocal_register_preset($0, 1, 1 << address, values))
    }
    strip.set(STUDIO_VOCAL_OUTPUT_GAIN, 4)
    strip.set(STUDIO_VOCAL_PRESET, 1)
    #expect(studio_vocal_get_parameter(strip.state, UInt32(STUDIO_VOCAL_DE_ESSER.rawValue)) == 63)
    #expect(studio_vocal_get_parameter(strip.state, UInt32(STUDIO_VOCAL_OUTPUT_GAIN.rawValue)) == 4)
}

@Test func renderSegmentationDoesNotChangeTheSignal() throws {
    func configure(_ strip: OpaquePointer) {
        studio_vocal_set_parameter(strip, UInt32(STUDIO_VOCAL_PEAK_REDUCTION.rawValue), 80)
    }
    let whole = try Strip(configure: configure)
    let split = try Strip(configure: configure)
    let signal = tone(750)
    let a = whole.render(signal).0
    let b = split.render(signal, stride: 13).0
    #expect(zip(a, b).allSatisfy { abs($0.0 - $0.1) < 5e-5 })
}

@Test func resetClearsDelayAndTheReportedTailEndsAtSilence() throws {
    let strip = try Strip()
    _ = strip.render(tone(250))
    let tail = Int(ceil(studio_vocal_tail_time(strip.state) * rate))
    let silence = strip.render(Array(repeating: 0, count: tail + strip.latency + 128)).0
    #expect(silence.suffix(128).allSatisfy { $0 == 0 })
    _ = strip.render(tone(250))
    studio_vocal_request_reset(strip.state)
    #expect(strip.render(Array(repeating: 0, count: 512)).0.allSatisfy { $0 == 0 })
}
