import CStudioVocalDSP
import Foundation
import Testing

private func opticalStrip(
    amount: Float = 80,
    channels: UInt32 = 1,
    sampleRate: Double = 48_000
) throws -> Strip {
    try Strip(channels: channels, sampleRate: sampleRate) {
        disabledDynamics($0)
        studio_vocal_set_parameter($0, UInt32(STUDIO_VOCAL_PEAK_REDUCTION.rawValue), amount)
        studio_vocal_set_parameter($0, UInt32(STUDIO_VOCAL_OPTO_GAIN.rawValue), 0)
        studio_vocal_set_parameter($0, UInt32(STUDIO_VOCAL_OPTO_MIX.rawValue), 100)
    }
}

private func opticalResponse(
    duration: Double,
    sampleRate: Double
) throws -> (onset: Double, attack: Double, sustained: Double, earlyRelease: Double, lateRelease: Double) {
    func frame(at seconds: Double) -> Int { Int((seconds * sampleRate).rounded()) }

    let wet = try opticalStrip(sampleRate: sampleRate)
    let dry = try opticalStrip(amount: 0, sampleRate: sampleRate)
    let input = tone(500, amplitude: 0.5, count: frame(at: duration), sampleRate: sampleRate)
        + tone(500, amplitude: 0.004, count: frame(at: 0.31), sampleRate: sampleRate)
    let processed = wet.render(input).0
    let reference = dry.render(input).0

    func reduction(centeredAt time: Double, width: Double = 0.004) -> Double {
        let start = wet.latency + frame(at: time - width / 2)
        let end = wet.latency + frame(at: time + width / 2)
        return 20 * log10(rms(reference[start..<end]) / rms(processed[start..<end]))
    }

    return (
        onset: reduction(centeredAt: 0.002),
        attack: reduction(centeredAt: 0.010),
        sustained: reduction(centeredAt: duration - 0.006),
        earlyRelease: reduction(centeredAt: duration + 0.060),
        lateRelease: reduction(centeredAt: duration + 0.250)
    )
}

@Test func opticalCompressionBuildsOverMillisecondsAndRetainsSustainedNotesLonger() throws {
    let short = try opticalResponse(duration: 0.076, sampleRate: 48_000)
    let sustained = try opticalResponse(duration: 0.900, sampleRate: 48_000)

    #expect(sustained.onset < 6)
    #expect(sustained.attack > sustained.onset + 3)
    #expect(sustained.sustained > sustained.attack + 3)
    #expect(sustained.sustained > 16)
    #expect(abs(sustained.sustained - short.sustained) < 1)
    let earlyFraction = sustained.earlyRelease / sustained.sustained
    #expect((0.35...0.68).contains(earlyFraction))
    #expect(sustained.lateRelease < sustained.earlyRelease)
    #expect(sustained.lateRelease > short.lateRelease + 2.5)
}

@Test func opticalTimingIsStableAcrossHostSampleRates() throws {
    let reference = try opticalResponse(duration: 0.600, sampleRate: 48_000)
    for sampleRate in [44_100.0, 96_000.0] {
        let response = try opticalResponse(duration: 0.600, sampleRate: sampleRate)
        #expect(abs(response.attack - reference.attack) < 0.5)
        #expect(abs(response.earlyRelease - reference.earlyRelease) < 0.5)
        #expect(abs(response.lateRelease - reference.lateRelease) < 0.5)
    }
}

@Test func opticalControlsChangeTheRunningStrip() throws {
    let strip = try opticalStrip(amount: 0)
    let input = tone(500, amplitude: 0.5, count: 19_200)
    func level() -> Double { rms(strip.render(input).0.suffix(4_800)) }

    let dry = level()
    strip.set(STUDIO_VOCAL_PEAK_REDUCTION, 30)
    let lightReduction = level()
    strip.set(STUDIO_VOCAL_PEAK_REDUCTION, 80)
    let heavyReduction = level()
    #expect(lightReduction < dry * 0.86)
    #expect(heavyReduction < lightReduction * 0.35)

    strip.set(STUDIO_VOCAL_OPTO_GAIN, 6)
    let makeup = level()
    #expect(abs(20 * log10(makeup / heavyReduction) - 6) < 0.12)

    strip.set(STUDIO_VOCAL_OPTO_MIX, 40)
    #expect(abs(level() - (0.6 * dry + 0.4 * makeup)) < dry * 0.005)
    strip.set(STUDIO_VOCAL_OPTO_MIX, 0)
    #expect(abs(level() - dry) < dry * 0.005)
}

@Test func stereoOpticalCompressionUsesTheLouderChannelForBothChannels() throws {
    let wet = try opticalStrip(channels: 2)
    let dry = try opticalStrip(amount: 0, channels: 2)
    let left = tone(500, amplitude: 0.5)
    let right = tone(500, amplitude: 0.05)
    let processed = wet.render(left, right: right)
    let reference = dry.render(left, right: right)
    let processedRight = try #require(processed.1)
    let referenceRight = try #require(reference.1)

    let leftGain = rms(processed.0.suffix(4_800)) / rms(reference.0.suffix(4_800))
    let rightGain = rms(processedRight.suffix(4_800)) / rms(referenceRight.suffix(4_800))
    #expect(rightGain < 0.25)
    #expect(abs(20 * log10(leftGain / rightGain)) < 0.15)
}
