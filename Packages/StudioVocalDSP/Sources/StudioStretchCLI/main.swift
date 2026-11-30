import AVFoundation
import CStudioVocalDSP
import Darwin
import Foundation

private let usage = """
Usage
  studio-stretch-cli INPUT OUTPUT.wav [options]

Options
  --time FACTOR           Duration multiplier from 0.25 to 4 (default 1)
  --semitones SHIFT       Pitch shift from -36 to 36 semitones (default 0)
  --tonality-hz HZ        Tonality limit in Hz (default 0 for linear transposition)
  --formant-factor FACTOR Formant multiplier from 0.25 to 4 (default 1)
  --formant-base-hz HZ    Approximate fundamental in Hz (default 0 for automatic)
  --compensate-formants   Compensate for pitch changes when adjusting formants
  -h, --help              Show this help

Reads mono or stereo audio through AVFoundation and writes a 32-bit float WAV
at the input sample rate. Successful renders are silent on stdout.
"""

private struct CLIError: LocalizedError {
    let message: String
    var errorDescription: String? { message }

    init(_ message: String) {
        self.message = message
    }
}

private struct Command {
    private enum NumericOption: String {
        case time = "--time"
        case semitones = "--semitones"
        case tonality = "--tonality-hz"
        case formantFactor = "--formant-factor"
        case formantBase = "--formant-base-hz"
    }

    let input: URL
    let output: URL
    var durationFactor = 1.0
    var options = studio_vocal_stretch_default_options()

    init(arguments: [String]) throws {
        guard arguments.count >= 2 else { throw CLIError("Supply an input file and an output WAV path.") }
        input = URL(fileURLWithPath: arguments[0])
        output = URL(fileURLWithPath: arguments[1])
        guard output.pathExtension.lowercased() == "wav" else {
            throw CLIError("The output path must end in .wav.")
        }

        var iterator = arguments.dropFirst(2).makeIterator()
        while let flag = iterator.next() {
            if flag == "--compensate-formants" {
                options.compensate_formants = true
                continue
            }
            guard let option = NumericOption(rawValue: flag) else {
                throw CLIError("Unknown option \(flag).")
            }
            guard let text = iterator.next(), let value = Double(text), value.isFinite else {
                throw CLIError("Supply a finite number after \(flag).")
            }
            switch option {
            case .time: durationFactor = value
            case .semitones: options.pitch_semitones = Float(value)
            case .tonality: options.tonality_limit_hz = Float(value)
            case .formantFactor: options.formant_factor = Float(value)
            case .formantBase: options.formant_base_hz = Float(value)
            }
        }
        guard studio_vocal_stretch_offline_frame_count(1, durationFactor) > 0 else {
            throw CLIError("Duration multiplier must be between 0.25 and 4.")
        }
        guard (-36...36).contains(options.pitch_semitones), (0.25...4).contains(options.formant_factor) else {
            throw CLIError("Pitch shift must be between -36 and 36 semitones and formant factor must be between 0.25 and 4.")
        }
    }
}

private func render(_ command: Command) throws {
    let inputURL = command.input.resolvingSymlinksInPath().standardizedFileURL
    let outputURL = command.output.resolvingSymlinksInPath().standardizedFileURL
    let sourceID = try? inputURL.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
    let targetID = try? outputURL.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
    guard inputURL != outputURL, (sourceID as? NSObject)?.isEqual(targetID) != true else {
        throw CLIError("Choose an output path different from the input file.")
    }

    let inputFile = try AVAudioFile(forReading: inputURL, commonFormat: .pcmFormatFloat32, interleaved: true)
    let format = inputFile.processingFormat
    let channels = Int(format.channelCount)
    guard channels == 1 || channels == 2 else { throw CLIError("The input must be mono or stereo.") }
    guard (8_000...384_000).contains(format.sampleRate) else {
        throw CLIError("The input sample rate must be between 8000 and 384000 Hz.")
    }
    let nyquist = Float(format.sampleRate / 2)
    guard (0...nyquist).contains(command.options.tonality_limit_hz),
          (0...nyquist).contains(command.options.formant_base_hz) else {
        throw CLIError("Tonality limit and formant base must be between zero and half the input sample rate.")
    }
    let inputLength = inputFile.length
    guard inputLength > 0, inputLength <= Int32.max,
          let inputBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(inputLength)) else {
        throw CLIError("The input is empty or too large to read into memory.")
    }
    try inputFile.read(into: inputBuffer)

    let inputFrames = Int(inputBuffer.frameLength)
    let outputFrames = studio_vocal_stretch_offline_frame_count(inputFrames, command.durationFactor)
    guard outputFrames > 0,
          let outputBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(outputFrames)),
          let inputSamples = inputBuffer.floatChannelData?[0],
          let outputSamples = outputBuffer.floatChannelData?[0] else {
        throw CLIError("The render is empty or too large to fit in memory.")
    }
    outputBuffer.frameLength = AVAudioFrameCount(outputFrames)
    guard studio_vocal_stretch_render_offline(
        format.sampleRate, channels, command.options, inputSamples, inputFrames,
        command.durationFactor, outputSamples, outputFrames
    ) else {
        throw CLIError("Signalsmith Stretch could not render the requested audio.")
    }

    try writeWave(outputBuffer, to: command.output.standardizedFileURL)
}

private func writeWave(_ buffer: AVAudioPCMBuffer, to destination: URL) throws {
    let temporary = destination.deletingLastPathComponent().appendingPathComponent(".stretch-\(UUID().uuidString).wav")
    defer { try? FileManager.default.removeItem(at: temporary) }

    let settings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVSampleRateKey: buffer.format.sampleRate,
        AVNumberOfChannelsKey: buffer.format.channelCount,
        AVLinearPCMBitDepthKey: 32,
        AVLinearPCMIsFloatKey: true,
        AVLinearPCMIsBigEndianKey: false,
        AVLinearPCMIsNonInterleaved: false,
    ]
    let file = try AVAudioFile(forWriting: temporary, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: true)
    try file.write(from: buffer)
    file.close()

    guard rename(temporary.path, destination.path) == 0 else {
        let error = String(cString: strerror(errno))
        throw CLIError("Could not save the rendered WAV to \(destination.path). \(error)")
    }
}

private func reportError(_ error: Error) {
    FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
}

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments == ["--help"] || arguments == ["-h"] {
    print(usage)
} else {
    let command: Command
    do {
        command = try Command(arguments: arguments)
    } catch {
        reportError(error)
        FileHandle.standardError.write(Data("Run studio-stretch-cli --help for usage.\n".utf8))
        exit(2)
    }
    do {
        try render(command)
    } catch {
        reportError(error)
        exit(1)
    }
}
