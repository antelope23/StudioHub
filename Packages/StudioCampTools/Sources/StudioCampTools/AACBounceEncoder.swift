import AVFoundation
import Foundation
import Synchronization

struct AACBounceEncoder: Sendable {
    static let uploadLimit: Int64 = 50_000_000
    private static let bitRates = [320_000, 256_000, 192_000, 128_000, 96_000, 64_000]
    private let encode: @Sendable (URL, URL, Int) async throws -> Void

    init(encode: @escaping @Sendable (URL, URL, Int) async throws -> Void = Self.runAFConvert) {
        self.encode = encode
    }

    func convert(_ input: URL, to output: URL) async throws {
        try Task.checkCancellation()
        guard let source = try? AVAudioFile(forReading: input), source.length > 0 else {
            throw CampBounceError.conversionFailed
        }
        // The 48 kHz system AAC encoder accepts 320 kbps for stereo and 256 kbps for mono.
        let rates = source.fileFormat.channelCount == 1 ? Self.bitRates.dropFirst() : Self.bitRates[...]
        for rate in rates {
            try Task.checkCancellation()
            try await encode(input, output, rate)
            try Task.checkCancellation()
            guard let file = BounceFile.read(at: output), file.size > 0 else {
                throw CampBounceError.conversionFailed
            }
            if file.size < Self.uploadLimit { return }
            try FileManager.default.removeItem(at: output)
        }
        throw CampBounceError.audioTooLarge
    }

    private static func runAFConvert(_ input: URL, _ output: URL, _ bitRate: Int) async throws {
        let flight = Mutex<(cancelled: Bool, process: Process?)>((false, nil))
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (completion: CheckedContinuation<Void, any Error>) in
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: "/usr/bin/afconvert")
                    process.arguments = [
                        "-f", "m4af", "-d", "aac@48000", "-s", "0", "-b", String(bitRate), "-q", "127",
                        input.path, output.path
                    ]
                    process.standardOutput = FileHandle.nullDevice
                    process.standardError = FileHandle.nullDevice
                    process.terminationHandler = { process in
                        if process.terminationReason == .exit, process.terminationStatus == 0 {
                            completion.resume()
                        } else {
                            completion.resume(throwing: CampBounceError.conversionFailed)
                        }
                    }
                    flight.withLock { state in
                        guard !state.cancelled else {
                            completion.resume(throwing: CancellationError())
                            return
                        }
                        do {
                            try process.run()
                            state.process = process
                        } catch {
                            completion.resume(throwing: CampBounceError.conversionFailed)
                        }
                    }
                }
            } onCancel: {
                flight.withLock { state in
                    state.cancelled = true
                    if let process = state.process, process.isRunning { process.terminate() }
                }
            }
        } catch {
            try Task.checkCancellation()
            throw error
        }
    }
}
