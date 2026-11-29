import AVFAudio
import CStudioDSP
import Darwin
import Foundation
import Testing

// EBU Tech 3341 Table 1: https://tech.ebu.ch/docs/tech/tech3341.pdf
private func expectLoudness(_ value: Double, _ expected: Double, context: String) {
    #expect(abs(value - expected) <= 0.1, "\(context) measured \(value) LUFS, expected \(expected)")
}

private func expectTruePeak(_ value: Double, _ expected: Double, context: String) {
    #expect((expected - 0.4...expected + 0.2).contains(value),
            "\(context) measured \(value) dBTP, expected \(expected)")
}

@Test(arguments: [-23.0, -33.0])
func ebuTech3341ReferenceToneLevels(_ expected: Double) throws {
    let meter = try #require(studio_dsp_meter_create(48_000, STUDIO_DSP_METER_STEREO, 32))
    defer { studio_dsp_meter_destroy(meter) }
    let amplitude = pow(10, expected / 20)
    feedMeterTone(meter, frames: 144_000, amplitudes: [amplitude, amplitude])
    let levels = studio_dsp_meter_read_loudness(meter)

    expectLoudness(levels.momentary_lufs, expected, context: "Momentary reference tone")
    expectLoudness(levels.short_term_lufs, expected, context: "Short-term reference tone")
    expectLoudness(studio_dsp_meter_read_integrated_loudness(meter).lufs, expected,
                   context: "Integrated reference tone")
}

private struct PhaseTone: Sendable {
    let caseNumber: Int
    let divisor: Double
    let amplitude: Double
    let phaseDegrees: Double
    let expected: Double
}

@Test(arguments: [
    PhaseTone(caseNumber: 15, divisor: 4, amplitude: 0.50, phaseDegrees: 0, expected: -6),
    PhaseTone(caseNumber: 16, divisor: 4, amplitude: 0.50, phaseDegrees: 45, expected: -6),
    PhaseTone(caseNumber: 17, divisor: 6, amplitude: 0.50, phaseDegrees: 60, expected: -6),
    PhaseTone(caseNumber: 18, divisor: 8, amplitude: 0.50, phaseDegrees: 67.5, expected: -6),
    PhaseTone(caseNumber: 19, divisor: 4, amplitude: 1.41, phaseDegrees: 45, expected: 3),
])
private func ebuTech3341PhaseShiftedTruePeaks(_ tone: PhaseTone) throws {
    let meter = try #require(studio_dsp_meter_create(48_000, STUDIO_DSP_METER_STEREO, 1))
    defer { studio_dsp_meter_destroy(meter) }
    feedMeterTone(meter, frames: 4_800, frequency: 48_000 / tone.divisor,
                  amplitudes: [tone.amplitude, tone.amplitude], phase: tone.phaseDegrees * .pi / 180,
                  fadeFrames: 480)

    expectTruePeak(studio_dsp_meter_read_true_peak(meter, true), tone.expected,
                   context: "Synthesized EBU case \(tone.caseNumber)")
}

// Point STUDIO_DSP_EBU_FIXTURES at the unpacked EBU Loudness Test Set v5.0.
// https://tech.ebu.ch/publications/ebu_loudness_test_set (official audio © EBU)
private let ebuFixtureDirectory = ProcessInfo.processInfo.environment["STUDIO_DSP_EBU_FIXTURES"]
    .map { URL(fileURLWithPath: $0, isDirectory: true) }

private final class EBUFileMeter {
    let handle: OpaquePointer
    let frames: AVAudioFramePosition
    let name: String
    private let file: AVAudioFile
    private let pcm: AVAudioPCMBuffer
    private var position: AVAudioFramePosition = 0

    init(prefix: String) throws {
        let directory = try #require(ebuFixtureDirectory)
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let matches = files.filter { $0.lastPathComponent.hasPrefix(prefix) && $0.pathExtension == "wav" }
        try #require(matches.count == 1, "Expected one EBU WAV beginning with \(prefix)")
        let url = try #require(matches.first)
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: true)
        let format = file.processingFormat
        try #require(format.sampleRate == 48_000 && format.isInterleaved)
        let layout: StudioDSPMeterLayout
        switch format.channelCount {
        case 2: layout = STUDIO_DSP_METER_STEREO
        case 5: layout = STUDIO_DSP_METER_5_0
        case 6: layout = STUDIO_DSP_METER_5_1
        default:
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSURLErrorKey: url])
        }

        self.file = file
        frames = file.length
        name = url.lastPathComponent
        pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_093))
        handle = try #require(studio_dsp_meter_create(48_000, layout, Int(frames / 4_800) + 1))
    }

    deinit { studio_dsp_meter_destroy(handle) }

    func feed(until end: AVAudioFramePosition? = nil) throws {
        let end = end ?? frames
        try #require(end >= position && end <= frames)
        while position < end {
            let chunk = AVAudioFrameCount(min(end - position, AVAudioFramePosition(pcm.frameCapacity)))
            try file.read(into: pcm, frameCount: chunk)
            try #require(pcm.frameLength == chunk, "Unexpected end of \(name)")
            let channels = try #require(pcm.floatChannelData)
            studio_dsp_meter_process(handle, channels[0], Int(chunk))
            position += AVAudioFramePosition(chunk)
        }
    }
}

@Suite("EBU Tech 3341 official audio",
       .enabled(if: ebuFixtureDirectory != nil, "Set STUDIO_DSP_EBU_FIXTURES to the unpacked v5.0 archive"))
private struct EBUOfficialTests {
    @Test(arguments: [1, 2, 3, 4, 5, 6, 7, 8])
    func integratedLoudness(_ caseNumber: Int) throws {
        let prefix: String
        switch caseNumber {
        case 6: prefix = "seq-3341-6-5channels-"
        case 7: prefix = "seq-3341-7_"
        case 8: prefix = "seq-3341-2011-8_"
        default: prefix = "seq-3341-\(caseNumber)-"
        }
        let signal = try EBUFileMeter(prefix: prefix)
        try signal.feed()
        let expected = caseNumber == 2 ? -33.0 : -23.0
        let integrated = studio_dsp_meter_read_integrated_loudness(signal.handle)
        #expect(!integrated.history_truncated)
        expectLoudness(integrated.lufs, expected, context: signal.name)
        if caseNumber == 1 || caseNumber == 2 {
            let levels = studio_dsp_meter_read_loudness(signal.handle)
            expectLoudness(levels.momentary_lufs, expected, context: "\(signal.name) momentary")
            expectLoudness(levels.short_term_lufs, expected, context: "\(signal.name) short-term")
        }
    }

    @Test func integratedLoudnessForWaveExtensibleSurround() throws {
        let signal = try EBUFileMeter(prefix: "seq-3341-6-6channels-")
        try signal.feed()
        expectLoudness(studio_dsp_meter_read_integrated_loudness(signal.handle).lufs, -23, context: signal.name)
    }

    @Test(arguments: [9, 12])
    func steadySlidingWindows(_ caseNumber: Int) throws {
        let signal = try EBUFileMeter(prefix: "seq-3341-\(caseNumber)-")
        let firstFrame: AVAudioFramePosition = caseNumber == 9 ? 144_000 : 48_000
        for frame in stride(from: firstFrame, through: signal.frames, by: 3_983) {
            try signal.feed(until: frame)
            let levels = studio_dsp_meter_read_loudness(signal.handle)
            let value = caseNumber == 9 ? levels.short_term_lufs : levels.momentary_lufs
            expectLoudness(value, -23, context: "\(signal.name) at frame \(frame)")
        }
    }

    @Test(arguments: [10, 13], 1...20)
    func fileWindowMaxima(_ caseNumber: Int, _ segment: Int) throws {
        let signal = try EBUFileMeter(prefix: "seq-3341-\(caseNumber)-\(segment)-")
        try signal.feed()
        let levels = studio_dsp_meter_read_loudness(signal.handle)
        let maximum = caseNumber == 10 ? levels.max_short_term_lufs : levels.max_momentary_lufs
        expectLoudness(maximum, -23, context: signal.name)
    }

    @Test(arguments: [11, 14])
    func liveWindowMaxima(_ caseNumber: Int) throws {
        let signal = try EBUFileMeter(prefix: "seq-3341-\(caseNumber)-")
        let segmentFrames: AVAudioFramePosition = caseNumber == 11 ? 288_000 : 38_400
        for segment in 0..<20 {
            try signal.feed(until: AVAudioFramePosition(segment + 1) * segmentFrames)
            let levels = studio_dsp_meter_read_loudness(signal.handle)
            let maximum = caseNumber == 11 ? levels.max_short_term_lufs : levels.max_momentary_lufs
            expectLoudness(maximum, Double(-38 + segment), context: "\(signal.name) segment \(segment + 1)")
        }
    }

    @Test(arguments: 15...23)
    func truePeak(_ caseNumber: Int) throws {
        let signal = try EBUFileMeter(prefix: "seq-3341-\(caseNumber)-")
        try signal.feed()
        let expected = caseNumber < 19 ? -6.0 : (caseNumber == 19 ? 3 : 0)
        expectTruePeak(studio_dsp_meter_read_true_peak(signal.handle, true), expected, context: signal.name)
    }
}
