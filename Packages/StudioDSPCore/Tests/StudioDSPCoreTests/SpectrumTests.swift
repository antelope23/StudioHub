import CStudioDSP
import Darwin
import Testing

@Test(arguments: [2, 64])
func fftKeepsPackedDCAndNyquistSeparate(_ frames: Int) throws {
    let spectrum = try #require(studio_dsp_spectrum_create(frames))
    defer { studio_dsp_spectrum_destroy(spectrum) }
    let signal: [Float] = (0..<frames).map { $0.isMultiple(of: 2) ? -0.375 : -0.125 }
    let binCount = frames / 2 + 1
    var bins = [Float](repeating: .nan, count: binCount)

    let analyzed = studio_dsp_spectrum_analyze(spectrum, signal, frames, &bins, binCount)
    #expect(analyzed)
    #expect(abs(bins[0] - 0.25) <= 1e-6)
    #expect(abs(bins[frames / 2] - 0.125) <= 1e-6)
    #expect(bins.dropFirst().dropLast().allSatisfy { abs($0) <= 1e-6 })
}

@Test func fftReportsOneSidedAmplitudesAtInteriorBins() throws {
    let frames = 64
    let spectrum = try #require(studio_dsp_spectrum_create(frames))
    defer { studio_dsp_spectrum_destroy(spectrum) }
    let signal: [Float] = (0..<frames).map { frame in
        let phase = 2 * Double.pi * Double(frame) / Double(frames)
        return Float(0.4 * sin(3 * phase) + 0.2 * cos(7 * phase))
    }
    let binCount = frames / 2 + 1
    var bins = [Float](repeating: .nan, count: binCount)

    let analyzed = studio_dsp_spectrum_analyze(spectrum, signal, frames, &bins, binCount)
    #expect(analyzed)
    #expect(abs(bins[3] - 0.4) <= 1e-6)
    #expect(abs(bins[7] - 0.2) <= 1e-6)
    for bin in bins.indices where bin != 3 && bin != 7 {
        #expect(abs(bins[bin]) <= 1e-6)
    }
}

@Test func fftRejectsIncorrectBufferSizesWithoutWritingOutput() throws {
    #expect(studio_dsp_spectrum_create(0) == nil)
    #expect(studio_dsp_spectrum_create(1) == nil)
    #expect(studio_dsp_spectrum_create(6) == nil)
    let spectrum = try #require(studio_dsp_spectrum_create(4))
    defer { studio_dsp_spectrum_destroy(spectrum) }
    var bins: [Float] = [42, 42, 42]

    #expect(!studio_dsp_spectrum_analyze(spectrum, [0, 0], 2, &bins, 3))
    #expect(!studio_dsp_spectrum_analyze(spectrum, [0, 0, 0, 0], 4, &bins, 2))
    #expect(bins == [42, 42, 42])
}

@Test func stereoCorrelationMeasuresAlignmentIndependentlyOfChannelGain() {
    #expect(studio_dsp_stereo_correlation([1, 0.5, -2, -1, 1, 0.5], 3) == 1)
    #expect(studio_dsp_stereo_correlation([1, -0.5, -2, 1, 1, -0.5], 3) == -1)
    #expect(studio_dsp_stereo_correlation([1, 1, -1, 1], 2) == 0)
    #expect(studio_dsp_stereo_correlation([1, 0, -1, 0], 2) == 0)
    #expect(studio_dsp_stereo_correlation(nil, 0) == 0)
    let correlation = studio_dsp_stereo_correlation([1e-30, 1e30, 0, 1e30], 2)
    #expect(abs(correlation - 0.70710678) <= 1e-7)
}

@Test func stereoCorrelationReturnsZeroForNonfiniteInput() {
    #expect(studio_dsp_stereo_correlation([.nan, 1, 2, 1], 2) == 0)
    #expect(studio_dsp_stereo_correlation([1, .infinity, 1, -1], 2) == 0)
}
