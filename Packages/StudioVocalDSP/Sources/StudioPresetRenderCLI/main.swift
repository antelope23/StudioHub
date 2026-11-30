import AVFoundation
import CStudioVocalDSP
import Foundation
import StudioAudioCLI

private let usage = """
Usage
  studio-preset-render-cli --input INPUT.wav --preset PRESET.json --output OUTPUT.wav

Renders a StudioHub v1 preset as latency-compensated IEEE float32 WAV.
Model slots use STUDIOHUB_SSD_ROOT/models/vocal_strip_rt.
"""

private func render(_ arguments: [String]) throws {
    let flags = ["--input", "--preset", "--output"]
    var paths: [String: URL] = [:]
    var iterator = arguments.makeIterator()
    while let flag = iterator.next() {
        guard flags.contains(flag), paths[flag] == nil, let value = iterator.next(),
              !value.isEmpty, !value.hasPrefix("--") else {
            throw CLIError("Use one path per required flag. Run studio-preset-render-cli --help for usage.")
        }
        paths[flag] = URL(fileURLWithPath: value)
    }
    guard let input = paths["--input"], let presetFile = paths["--preset"], let output = paths["--output"] else {
        throw CLIError("Supply --input, --preset and --output.")
    }
    let destination = output.standardizedFileURL
    try requireVacantOutput(destination)
    let wav = try WaveSource(input)
    let presetHandle = try FileHandle(forReadingFrom: presetFile)
    try presetHandle.close()
    var message = [CChar](repeating: 0, count: 512)
    guard let preset = studio_vocal_preset_open(presetFile.path, wav.sampleRate, &message, message.count) else {
        throw CLIError(nativeDiagnostic(message))
    }
    defer { studio_vocal_preset_destroy(preset) }
    let models = ProcessInfo.processInfo.environment["STUDIOHUB_SSD_ROOT"].flatMap { root in
        root.isEmpty ? nil : URL(fileURLWithPath: root).appendingPathComponent("models/vocal_strip_rt").path
    }
    let chunk = 4_096
    guard let processor = studio_vocal_preset_prepare(
        preset, models, wav.sampleRate, UInt32(wav.channels), UInt32(chunk), &message, message.count
    ) else { throw CLIError(nativeDiagnostic(message)) }
    defer { studio_vocal_preset_processor_destroy(processor) }
    let latency = Int(studio_vocal_preset_latency(processor))
    let tail = studio_vocal_preset_tail(processor)
    let length = wav.frames + Int(ceil(tail * wav.sampleRate))
    try wav.checkMemory(outputFrames: length)
    let source = try wav.read()
    let rendered = try wav.makeBuffer(frames: length)
    guard let inputSamples = source.floatChannelData?.pointee, let outputSamples = rendered.floatChannelData?.pointee else {
        throw CLIError("Could not access float PCM buffers.", status: 1)
    }

    let stereo = wav.channels == 2
    var left = [Float](repeating: 0, count: chunk)
    var right = [Float](repeating: 0, count: chunk)
    let total = length + latency
    for first in stride(from: 0, to: total, by: chunk) {
        let count = min(total - first, chunk)
        for i in 0..<count {
            let frame = first + i
            left[i] = frame < wav.frames ? inputSamples[frame * wav.channels] : 0
            if stereo { right[i] = frame < wav.frames ? inputSamples[frame * 2 + 1] : 0 }
        }
        if stereo {
            _ = studio_vocal_preset_process(processor, &left, &right, UInt32(count), false)
        } else {
            _ = studio_vocal_preset_process(processor, &left, nil, UInt32(count), false)
        }
        let skip = min(count, max(0, latency - first))
        for i in skip..<count {
            let target = (first + i - latency) * wav.channels
            outputSamples[target] = left[i]
            if stereo { outputSamples[target + 1] = right[i] }
        }
    }
    try writeWave(rendered, to: destination)
}

runCLI(usage, render)
