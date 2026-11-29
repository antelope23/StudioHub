import CStudioDSP
import Dispatch
import Testing

@Test func ringWrapsWholeInterleavedFrames() throws {
    let ring = try #require(studio_dsp_ring_create(4, 2, 1))
    defer { studio_dsp_ring_destroy(ring) }

    #expect(studio_dsp_ring_write(ring, [0, 0, 1, -1, 2, -2], 3))
    var first = [Float](repeating: .nan, count: 4)
    let initial = studio_dsp_ring_read(ring, 0, &first, 2)
    #expect(initial.frames_read == 2)
    #expect(initial.frames_overrun == 0)
    #expect(first == [0, 0, 1, -1])

    #expect(studio_dsp_ring_write(ring, [3, -3, 4, -4, 5, -5], 3))
    var wrapped = [Float](repeating: .nan, count: 8)
    let next = studio_dsp_ring_read(ring, 0, &wrapped, 4)
    #expect(next.frames_read == 4)
    #expect(next.frames_overrun == 0)
    #expect(wrapped == [2, -2, 3, -3, 4, -4, 5, -5])
    #expect(studio_dsp_ring_read(ring, 0, &wrapped, 4).frames_read == 0)
}

@Test func ringReportsOverrunOnlyToTheReaderThatFellBehind() throws {
    let ring = try #require(studio_dsp_ring_create(4, 1, 2))
    defer { studio_dsp_ring_destroy(ring) }
    var output = [Float](repeating: .nan, count: 4)

    #expect(studio_dsp_ring_write(ring, [0, 1, 2, 3], 4))
    #expect(studio_dsp_ring_read(ring, 1, &output, 3).frames_read == 3)
    #expect(studio_dsp_ring_write(ring, [4, 5, 6], 3))

    let slowRead = studio_dsp_ring_read(ring, 0, &output, 2)
    #expect(slowRead.frames_read == 2)
    #expect(slowRead.frames_overrun == 3)
    #expect(Array(output.prefix(2)) == [3, 4])

    let fastRead = studio_dsp_ring_read(ring, 1, &output, 4)
    #expect(fastRead.frames_read == 4)
    #expect(fastRead.frames_overrun == 0)
    #expect(output == [3, 4, 5, 6])

    let recovered = studio_dsp_ring_read(ring, 0, &output, 4)
    #expect(recovered.frames_read == 2)
    #expect(recovered.frames_overrun == 0)
    #expect(Array(output.prefix(2)) == [5, 6])
}

@Test func ringKeepsNewestFramesOfAnOversizedWrite() throws {
    let ring = try #require(studio_dsp_ring_create(4, 1, 1))
    defer { studio_dsp_ring_destroy(ring) }

    #expect(studio_dsp_ring_write(ring, [0, 1, 2, 3, 4, 5, 6], 7))
    var output = [Float](repeating: .nan, count: 4)
    let result = studio_dsp_ring_read(ring, 0, &output, 4)
    #expect(result.frames_read == 4)
    #expect(result.frames_overrun == 3)
    #expect(output == [3, 4, 5, 6])
}

@Test func ringRejectsInvalidConfiguration() {
    #expect(studio_dsp_ring_create(0, 1, 1) == nil)
    #expect(studio_dsp_ring_create(3, 1, 1) == nil)
    #expect(studio_dsp_ring_create(4, 0, 1) == nil)
    #expect(studio_dsp_ring_create(4, 1, 0) == nil)
    #expect(studio_dsp_ring_create(4, 1, 64) == nil)
}

private struct SharedRing: @unchecked Sendable {
    let handle: OpaquePointer
}

@Test func ringDeliversIntactFramesToConcurrentReaders() throws {
    let handle = try #require(studio_dsp_ring_create(128, 2, 3))
    defer { studio_dsp_ring_destroy(handle) }
    let ring = SharedRing(handle: handle)
    let totalFrames = 32_768
    let writeSize = 47
    let readSize = 53
    DispatchQueue.concurrentPerform(iterations: 4) { participant in
        let deadline = DispatchTime.now() + .seconds(10)
        if participant == 0 {
            var samples = [Float](repeating: 0, count: 2 * writeSize)
            for first in stride(from: 0, to: totalFrames, by: writeSize) {
                let count = min(writeSize, totalFrames - first)
                for offset in 0..<count {
                    samples[2 * offset] = Float(first + offset)
                    samples[2 * offset + 1] = -Float(first + offset)
                }
                while !studio_dsp_ring_write(ring.handle, samples, count) {
                    guard DispatchTime.now() < deadline else {
                        Issue.record("The producer could not publish all blocks")
                        return
                    }
                }
            }
        } else {
            var samples = [Float](repeating: .nan, count: 2 * readSize)
            var nextFrame = 0
            while nextFrame < totalFrames && DispatchTime.now() < deadline {
                let result = studio_dsp_ring_read(ring.handle, participant - 1, &samples, readSize)
                nextFrame += Int(result.frames_overrun)
                for offset in 0..<result.frames_read {
                    let expected = Float(nextFrame + offset)
                    guard samples[2 * offset] == expected, samples[2 * offset + 1] == -expected else {
                        Issue.record("Reader \(participant) received a torn or out-of-order frame")
                        return
                    }
                }
                nextFrame += result.frames_read
            }
            #expect(nextFrame == totalFrames)
        }
    }
}
