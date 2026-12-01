import AVFoundation
import Foundation
import StudioAudioCLI
import XCTest

final class AudioCLITests: XCTestCase {
    func testReadsTheFinalFramesOfALongFloatWAV() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                                 channels: 1, interleaved: true))
        let length: AVAudioFrameCount = 172_800
        let audio = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: length))
        audio.frameLength = length
        let data = try XCTUnwrap(audio.floatChannelData?.pointee)
        data.initialize(repeating: 0, count: Int(length))
        data[0] = 0.125
        data[Int(length) - 1] = 0.625
        try writeWave(audio, to: url)

        let source = try WaveSource(url)
        // Two GB of decoded output fits in a Core Audio buffer.
        XCTAssertEqual(try source.frameCapacity(for: 500_000_000), 500_000_000)
        let maximumFrames = Int(UInt32.max) / MemoryLayout<Float>.size
        XCTAssertEqual(try source.frameCapacity(for: maximumFrames), AVAudioFrameCount(maximumFrames))
        XCTAssertThrowsError(try source.frameCapacity(for: maximumFrames + 1))
        let read = try source.read()
        let result = try XCTUnwrap(read.floatChannelData?.pointee)
        XCTAssertEqual(read.frameLength, length)
        XCTAssertEqual(result[0], 0.125)
        XCTAssertEqual(result[Int(length) - 1], 0.625)
    }
}
