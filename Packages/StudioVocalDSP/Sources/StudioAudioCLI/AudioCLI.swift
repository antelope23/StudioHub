import AudioToolbox
import AVFoundation
import Darwin
import Foundation

package struct CLIError: LocalizedError {
    package let status: Int32
    package let message: String
    package var errorDescription: String? { message }

    package init(_ message: String, status: Int32 = 2) {
        self.message = message
        self.status = status
    }
}

package func runCLI(_ usage: String, _ run: ([String]) throws -> Void) {
    let arguments = Array(CommandLine.arguments.dropFirst())
    if arguments == ["--help"] || arguments == ["-h"] {
        FileHandle.standardError.write(Data((usage + "\n").utf8))
        return
    }
    do {
        try run(arguments)
    } catch {
        FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
        exit((error as? CLIError)?.status ?? 1)
    }
}

package struct WaveSource {
    private let file: AVAudioFile
    package var format: AVAudioFormat { file.processingFormat }
    package var frames: Int { Int(file.length) }
    package var channels: Int { Int(format.channelCount) }
    package var sampleRate: Double { format.sampleRate }

    package init(_ url: URL, canonical: Bool = true) throws {
        // Resolve access errors before reporting a malformed container as invalid data.
        let handle = try FileHandle(forReadingFrom: url)
        try handle.close()
        if canonical {
            var audioFile: AudioFileID?
            guard AudioFileOpenURL(url as CFURL, .readPermission, 0, &audioFile) == noErr,
                  let audioFile else { throw CLIError("Provide a nonempty mono or stereo PCM WAV.") }
            defer { AudioFileClose(audioFile) }
            var type: AudioFileTypeID = 0
            var size = UInt32(MemoryLayout<AudioFileTypeID>.size)
            guard AudioFileGetProperty(audioFile, kAudioFilePropertyFileFormat, &size, &type) == noErr,
                  type == kAudioFileWAVEType || type == kAudioFileRF64Type else {
                throw CLIError("Provide WAV or RF64 input audio.")
            }
        }
        file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: true)
        let encoded = file.fileFormat.streamDescription.pointee
        if canonical {
            guard encoded.mFormatID == kAudioFormatLinearPCM,
                  (encoded.mFormatFlags & kAudioFormatFlagIsFloat == 0 || encoded.mBitsPerChannel == 32) else {
                throw CLIError("WAV input must contain integer PCM or IEEE float32.")
            }
        }
        guard (1...2).contains(channels), (8_000...384_000).contains(sampleRate),
              frames > 0, frames <= Int32.max else {
            throw CLIError("Provide nonempty mono or stereo audio at 8–384 kHz.")
        }
    }

    package func frameCapacity(for frames: Int) throws -> AVAudioFrameCount {
        let bytesPerFrame = Int(format.streamDescription.pointee.mBytesPerFrame)
        // Core Audio represents the byte size of each interleaved buffer as UInt32.
        guard let length = AVAudioFrameCount(exactly: frames), length > 0, bytesPerFrame > 0,
              frames <= Int(UInt32.max) / bytesPerFrame else {
            throw CLIError("The PCM frame count is outside the range supported by Core Audio.")
        }
        return length
    }

    package func read() throws -> AVAudioPCMBuffer {
        let buffer = try makeBuffer(frames: frames)
        let chunk = try makeBuffer(frames: min(65_536, frames))
        guard let target = buffer.floatChannelData?.pointee, let source = chunk.floatChannelData?.pointee else {
            throw CLIError("Could not access float PCM buffers.", status: 1)
        }
        var loaded = 0
        while loaded < frames {
            try file.read(into: chunk, frameCount: min(chunk.frameCapacity, UInt32(frames - loaded)))
            let count = Int(chunk.frameLength)
            guard count > 0 else { throw CLIError("WAV ended before its declared frame count.") }
            (target + loaded * channels).update(from: source, count: count * channels)
            loaded += count
        }
        return buffer
    }

    package func makeBuffer(frames: Int) throws -> AVAudioPCMBuffer {
        let length = try frameCapacity(for: frames)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: length),
              buffer.floatChannelData != nil else { throw CLIError("Could not allocate the audio buffer.", status: 1) }
        buffer.frameLength = length
        return buffer
    }
}

package func requireVacantOutput(_ url: URL) throws {
    var existing = stat()
    guard lstat(url.path, &existing) != 0 else { throw CLIError("Output already exists: \(url.path)", status: 1) }
    guard errno == ENOENT else { throw CLIError("Could not access output: \(url.path)", status: 1) }
}

package func writeWave(_ buffer: AVAudioPCMBuffer, to destination: URL) throws {
    let temporary = destination.deletingLastPathComponent().appendingPathComponent(".studiohub-\(UUID().uuidString).wav")
    var file: ExtAudioFileRef?
    let created = ExtAudioFileCreateWithURL(temporary as CFURL, kAudioFileWAVEType, buffer.format.streamDescription,
                                           nil, 0, &file)
    guard created == noErr, let file else { throw audioIOError("create output WAV", created) }
    defer { try? FileManager.default.removeItem(at: temporary) }
    let written = ExtAudioFileWrite(file, buffer.frameLength, buffer.audioBufferList)
    let closed = ExtAudioFileDispose(file)
    guard written == noErr else { throw audioIOError("write output WAV", written) }
    guard closed == noErr else { throw audioIOError("finalize output WAV", closed) }
    guard renamex_np(temporary.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
        throw CLIError("Could not publish the WAV at \(destination.path): \(String(cString: strerror(errno)))", status: 1)
    }
}

private func audioIOError(_ operation: String, _ status: OSStatus) -> CLIError {
    CLIError("Could not \(operation). Core Audio returned \(status).", status: 1)
}

package func nativeDiagnostic(_ bytes: [CChar]) -> String {
    String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
}
