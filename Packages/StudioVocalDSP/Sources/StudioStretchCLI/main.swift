import AVFoundation
import CStudioVocalDSP
import Foundation
import StudioAudioCLI

private let usage = """
Usage
  studio-stretch-cli --input INPUT.wav --output OUTPUT.wav [options]
  studio-stretch-cli INPUT OUTPUT.wav [legacy options]

Options
  --warp-map FILE.json       Source and destination anchors (default identity)
  --pitch-semitones SHIFT    Pitch shift in semitones (default 0)
  --formant-factor FACTOR    Positive, pitch-compensated formant multiplier (default 1)
  --vocal-mode               Use a 50 ms window and 15 ms hop
  --tonality-limit HZ        Tonality limit in Hz (default 0)

Legacy options
  --time FACTOR              Duration multiplier from 0.25 to 4 (default 1)
  --semitones SHIFT          Pitch shift from -36 to 36 semitones (default 0)
  --tonality-hz HZ           Tonality limit in Hz (default 0)
  --formant-factor FACTOR    Formant multiplier from 0.25 to 4 (default 1)
  --formant-base-hz HZ       Approximate fundamental (default 0 for automatic)
  --compensate-formants      Keep the formant envelope independent of pitch shift
"""

private struct Command {
    let legacy: Bool
    let input: URL
    let output: URL
    var map: URL?
    var durationFactor = 1.0
    var options = StudioVocalWarpOptions(pitch_semitones: 0, tonality_limit_hz: 0, formant_factor: 1, vocal_mode: false)
    var legacyOptions = studio_vocal_stretch_default_options()

    init(_ arguments: [String]) throws {
        legacy = arguments.first.map { !$0.hasPrefix("--") } ?? false
        var inputPath: String?, outputPath: String?
        var iterator = arguments[...].makeIterator()
        if legacy {
            inputPath = iterator.next()
            outputPath = iterator.next()
        }
        var seen = Set<String>()
        while let flag = iterator.next() {
            guard legacy || seen.insert(flag).inserted else { throw CLIError("Repeated option \(flag).") }
            if flag == "--vocal-mode", !legacy {
                options.vocal_mode = true
                continue
            }
            if flag == "--compensate-formants", legacy {
                legacyOptions.compensate_formants = true
                continue
            }
            guard let value = iterator.next(), !value.isEmpty, !value.hasPrefix("--") else {
                throw CLIError("Supply a value after \(flag).")
            }
            if !legacy {
                switch flag {
                case "--input": inputPath = value
                case "--output": outputPath = value
                case "--warp-map": map = URL(fileURLWithPath: value)
                case "--pitch-semitones": options.pitch_semitones = try finite(value, flag)
                case "--formant-factor": options.formant_factor = try finite(value, flag)
                case "--tonality-limit": options.tonality_limit_hz = try finite(value, flag)
                default: throw CLIError("Unknown option \(flag).")
                }
            } else {
                switch flag {
                case "--time": durationFactor = try finite(value, flag)
                case "--semitones": legacyOptions.pitch_semitones = Float(try finite(value, flag))
                case "--formant-factor": legacyOptions.formant_factor = Float(try finite(value, flag))
                case "--tonality-hz": legacyOptions.tonality_limit_hz = Float(try finite(value, flag))
                case "--formant-base-hz": legacyOptions.formant_base_hz = Float(try finite(value, flag))
                default: throw CLIError("Unknown option \(flag).")
                }
            }
        }
        guard let inputPath, !inputPath.isEmpty, let outputPath, !outputPath.isEmpty else {
            throw CLIError("Supply both an input and an output path. Run studio-stretch-cli --help for usage.")
        }
        input = URL(fileURLWithPath: inputPath)
        output = URL(fileURLWithPath: outputPath).standardizedFileURL
        if legacy {
            guard output.pathExtension.lowercased() == "wav", (0.25...4).contains(durationFactor),
                  (-36...36).contains(legacyOptions.pitch_semitones), (0.25...4).contains(legacyOptions.formant_factor) else {
                throw CLIError("Use a .wav output, duration and formant factors in 0.25–4 and pitch in −36–36 semitones.")
            }
        } else if options.formant_factor <= 0 {
            throw CLIError("Formant factor must be positive.")
        }
    }
}

private func finite(_ value: String, _ flag: String) throws -> Double {
    guard let number = Double(value), number.isFinite else { throw CLIError("Supply a finite number for \(flag).") }
    return number
}

private func render(_ command: Command) throws {
    try requireVacantOutput(command.output)
    let wav = try WaveSource(command.input, canonical: !command.legacy)
    let nyquist = wav.sampleRate / 2
    guard (0...nyquist).contains(command.options.tonality_limit_hz),
          (0...Float(nyquist)).contains(command.legacyOptions.tonality_limit_hz),
          (0...Float(nyquist)).contains(command.legacyOptions.formant_base_hz) else {
        throw CLIError("Tonality limit and legacy formant base must be between zero and Nyquist.")
    }
    var map: OpaquePointer?
    if let path = command.map {
        let file = try FileHandle(forReadingFrom: path)
        try file.close()
        var message = [CChar](repeating: 0, count: 512)
        map = studio_vocal_warp_open(path.path, &message, message.count)
        guard map != nil else { throw CLIError(nativeDiagnostic(message)) }
    }
    defer { studio_vocal_warp_destroy(map) }
    var anchorCount = 0
    let anchors = studio_vocal_warp_anchors(map, &anchorCount)
    let length = command.legacy ? studio_vocal_stretch_offline_frame_count(wav.frames, command.durationFactor)
        : studio_vocal_warp_frame_count(wav.sampleRate, wav.frames, anchors, anchorCount)
    guard length > 0 else { throw CLIError("WarpMap anchors must strictly increase before and after rounding to frames and stay within the source.") }
    try wav.checkMemory(outputFrames: length)
    let input = try wav.read()
    let output = try wav.makeBuffer(frames: length)
    guard let source = input.floatChannelData?.pointee, let target = output.floatChannelData?.pointee else {
        throw CLIError("Float PCM buffers are unavailable.", status: 1)
    }
    let succeeded = command.legacy ? studio_vocal_stretch_render_offline(
        wav.sampleRate, wav.channels, command.legacyOptions, source, wav.frames, command.durationFactor, target, length
    ) : studio_vocal_warp_render(
        wav.sampleRate, wav.channels, command.options, anchors, anchorCount, nil, 0, source, wav.frames, target, 0, length, nil
    )
    guard succeeded else { throw CLIError("Signalsmith Stretch could not render the audio.", status: 1) }
    try writeWave(output, to: command.output)
}

runCLI(usage) { try render(Command($0)) }
