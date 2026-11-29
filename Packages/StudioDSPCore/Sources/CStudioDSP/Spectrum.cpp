#include "CStudioDSP.h"

#include <Accelerate/Accelerate.h>

#include <algorithm>
#include <bit>
#include <cmath>
#include <limits>
#include <memory>
#include <new>
#include <utility>

struct StudioDSPSpectrum {
    const size_t frames;
    const vDSP_Length log2Frames;
    const std::unique_ptr<float[]> storage;
    FFTSetup setup = nullptr;

    ~StudioDSPSpectrum() { vDSP_destroy_fftsetup(setup); }
};

StudioDSPSpectrum *studio_dsp_spectrum_create(size_t frames) {
    constexpr size_t maxFrames = std::numeric_limits<ptrdiff_t>::max() / sizeof(float);
    if (frames < 2 || !std::has_single_bit(frames) || frames > maxFrames) {
        return nullptr;
    }

    const auto log2Frames = static_cast<vDSP_Length>(std::countr_zero(frames));
    std::unique_ptr<float[]> storage(new (std::nothrow) float[frames]);
    if (!storage) {
        return nullptr;
    }
    std::unique_ptr<StudioDSPSpectrum> spectrum(new (std::nothrow) StudioDSPSpectrum{
        frames, log2Frames, std::move(storage),
    });
    if (!spectrum) {
        return nullptr;
    }
    spectrum->setup = vDSP_create_fftsetup(log2Frames, kFFTRadix2);
    return spectrum->setup ? spectrum.release() : nullptr;
}

void studio_dsp_spectrum_destroy(StudioDSPSpectrum *spectrum) {
    delete spectrum;
}

bool studio_dsp_spectrum_analyze(StudioDSPSpectrum *spectrum, const float *input,
                                 size_t frames, float *magnitudes, size_t binCapacity) {
    if (!spectrum || !input || !magnitudes || frames != spectrum->frames || binCapacity <= frames / 2) {
        return false;
    }

    const size_t half = frames / 2;
    DSPSplitComplex split{spectrum->storage.get(), spectrum->storage.get() + half};
    for (size_t bin = 0; bin < half; ++bin) {
        split.realp[bin] = input[2 * bin];
        split.imagp[bin] = input[2 * bin + 1];
    }
    vDSP_fft_zrip(spectrum->setup, &split, 1, spectrum->log2Frames, kFFTDirection_Forward);

    // The forward real FFT returns 2 * DFT. DC and Nyquist have no mirrored
    // bin and are packed into the two components at index zero.
    const float scale = 1.0f / static_cast<float>(frames);
    magnitudes[0] = std::abs(split.realp[0]) * (0.5f * scale);
    magnitudes[half] = std::abs(split.imagp[0]) * (0.5f * scale);
    if (half > 1) {
        const DSPSplitComplex interior{split.realp + 1, split.imagp + 1};
        vDSP_zvabs(&interior, 1, magnitudes + 1, 1, half - 1);
        vDSP_vsmul(magnitudes + 1, 1, &scale, magnitudes + 1, 1, half - 1);
    }
    return true;
}

double studio_dsp_stereo_correlation(const float *input, size_t frames) {
    if (!input) {
        return 0;
    }
    double cross = 0;
    double leftPower = 0;
    double rightPower = 0;
    for (size_t frame = 0; frame < frames; ++frame) {
        const double left = *input++;
        const double right = *input++;
        cross += left * right;
        leftPower += left * left;
        rightPower += right * right;
    }
    if (leftPower == 0 || rightPower == 0) {
        return 0;
    }
    const double correlation = cross / std::sqrt(leftPower * rightPower);
    return std::isfinite(correlation) ? std::clamp(correlation, -1.0, 1.0) : 0;
}
