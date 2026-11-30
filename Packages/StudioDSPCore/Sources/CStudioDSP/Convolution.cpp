#include "Convolution.hpp"

#include <algorithm>
#include <cmath>
#include <numbers>

namespace studiohub {
namespace {
struct Biquad {
    double b0, b1, b2, a1, a2;
    double first = 0, second = 0;

    float process(float sample) {
        const double output = b0 * sample + first;
        first = b1 * sample - a1 * output + second;
        second = b2 * sample - a2 * output;
        return static_cast<float>(output);
    }
};

Biquad cut(double rate, double hz, double q, bool highPass) {
    const double angle = 2 * std::numbers::pi * std::min(hz, 0.45 * rate) / rate;
    const double cosine = std::cos(angle);
    const double alpha = std::sin(angle) / (2 * q);
    const double gain = 0.5 * (highPass ? 1 + cosine : 1 - cosine) / (1 + alpha);
    return {gain, highPass ? -2 * gain : 2 * gain, gain,
            -2 * cosine / (1 + alpha), (1 - alpha) / (1 + alpha)};
}

struct Speaker {
    double length;
    double highPassHz;
    double highPassQ;
    double lowPassHz;
    double lowPassQ;
};

// Procedural responses tuned to approximate typical monitoring bandwidths.
constexpr std::array speakers = {
    Speaker{0,     0,    0,    0,      0},    // Off
    Speaker{0.065, 46,   1.2,  9800,   0.70}, // Car Cabin
    Speaker{0.034, 520,  1.35, 7400,   0.69}, // iPhone Speaker
    Speaker{0.030, 38,   0.86, 12000,  0.91}, // AirPods
    Speaker{0.075, 24,   0.72, 110,    0.80}, // Club Sub
    Speaker{0.027, 180,  0.85, 4200,   0.73}, // Mono Cube
};

std::vector<float> speakerResponse(IRProfile profile, uint32_t rate, size_t channel) {
    const auto &speaker = speakers[profile];
    const size_t count = static_cast<size_t>(std::round(speaker.length * rate)) + 1;
    std::vector<float> response(count);
    auto highPass = cut(rate, speaker.highPassHz, speaker.highPassQ, true);
    auto lowPass = cut(rate, speaker.lowPassHz, speaker.lowPassQ, false);
    for (size_t i = 0; i < count; ++i) {
        response[i] = lowPass.process(highPass.process(i == 0 ? 1.0f : 0.0f));
    }

    if (profile == CarCabin) {
        // The near and far sides of a cabin have different early reflections.
        constexpr double delays[2][3] = {{0.004, 0.013, 0.029}, {0.006, 0.016, 0.027}};
        constexpr float gains[2][3] = {{0.23f, -0.13f, 0.09f}, {0.20f, -0.16f, 0.08f}};
        const auto direct = response;
        for (size_t reflection = 0; reflection < 3; ++reflection) {
            const auto delay = static_cast<size_t>(std::round(delays[channel][reflection] * rate));
            for (size_t i = delay; i < count; ++i) {
                response[i] += gains[channel][reflection] * direct[i - delay];
            }
        }
    }

    // Taper the finite impulse response to silence before its reported end.
    const size_t taper = std::max<size_t>(2, count / 8);
    for (size_t i = 0; i < taper; ++i) {
        response[count - 1 - i] *= static_cast<float>(i) / static_cast<float>(taper);
    }
    return response;
}

std::vector<float> changeRate(std::span<const float> input, double ratio, size_t length) {
    // Distribute each source tap over a Hann-windowed sinc at its fractional
    // output position. Cap bandwidth at the lower Nyquist limit, and preserve
    // each tap's area even at the endpoints of the causal response.
    constexpr double lobes = 12;
    const double cutoff = std::min(1.0, 1 / ratio);
    const double halfWidth = lobes / cutoff;
    std::vector<double> result(length);
    std::vector<double> weights(std::min(length, 2 * static_cast<size_t>(std::ceil(halfWidth)) + 1));
    for (size_t tap = 0; tap < input.size(); ++tap) {
        if (input[tap] == 0) {
            continue;
        }
        const double position = tap * ratio;
        const size_t start = static_cast<size_t>(std::max(0.0, std::ceil(position - halfWidth)));
        const size_t end = std::min(length - 1, static_cast<size_t>(std::floor(position + halfWidth)));
        double total = 0;
        for (size_t frame = start; frame <= end; ++frame) {
            const double phase = (frame - position) * cutoff;
            const double angle = std::numbers::pi * phase;
            const double sinc = phase == 0 ? 1 : (phase == std::round(phase) ? 0 : std::sin(angle) / angle);
            const double weight = sinc * (0.5 + 0.5 * std::cos(angle / lobes));
            weights[frame - start] = weight;
            total += weight;
        }
        const double gain = input[tap] / total;
        for (size_t frame = start; frame <= end; ++frame) {
            result[frame] += weights[frame - start] * gain;
        }
    }
    return {result.begin(), result.end()};
}
}  // namespace

DSPSplitComplex Convolution::Spectrum::split(size_t offset) const {
    // vDSP's split type has mutable pointers even for read-only function arguments.
    return {const_cast<float *>(real.data()) + offset, const_cast<float *>(imag.data()) + offset};
}

Convolution::Convolution(uint32_t rate, size_t channels)
    : rate_(rate), channelCount_(channels), maxTaps_(rate / 4 + 1),
      spectrumCount_((maxTaps_ - 1) / partition), fadeFrames_(fadeFrames(rate)),
      fft_(vDSP_create_fftsetup(log2FFT, kFFTRadix2), vDSP_destroy_fftsetup) {
    if (!fft_) {
        return;
    }
    for (size_t channel = 0; channel < channelCount_; ++channel) {
        channels_[channel].spectra.resize(spectrumCount_);
    }
    for (uint32_t index = CarCabin; index < ProfileCount; ++index) {
        const auto profile = static_cast<IRProfile>(index);
        for (size_t channel = 0; channel < channelCount_; ++channel) {
            kernels_[profile][channel] = buildKernel(speakerResponse(profile, rate, channel));
        }
    }
    // Start the vDSP paths during allocation, before the first host render.
    select(CarCabin);
    for (size_t i = 0; i < partition; ++i) {
        process({0.1f, 0.1f});
    }
    reset();
}

Convolution::Kernel Convolution::buildKernel(std::span<const float> response) const {
    while (!response.empty() && response.back() == 0) {
        response = response.first(response.size() - 1);
    }
    Kernel kernel;
    kernel.tapCount = response.size();
    const size_t headCount = std::min(response.size(), partition);
    std::reverse_copy(response.begin(), response.begin() + headCount, kernel.head.end() - headCount);
    if (response.size() <= partition) {
        return kernel;
    }
    kernel.tail.resize((response.size() - 1) / partition);
    for (size_t i = 0; i < kernel.tail.size(); ++i) {
        auto &spectrum = kernel.tail[i];
        const size_t start = (i + 1) * partition;
        const size_t length = std::min(response.size() - start, partition);
        for (size_t tap = 0; tap < length; ++tap) {
            // The real forward transform scales by two. Store H at unity scale.
            auto &bins = tap % 2 == 0 ? spectrum.real : spectrum.imag;
            bins[tap / 2] = 0.5f * response[start + tap];
        }
        auto bins = spectrum.split();
        vDSP_fft_zrip(fft_.get(), &bins, 1, log2FFT, FFT_FORWARD);
    }
    return kernel;
}

bool Convolution::setResponse(IRProfile profile, uint32_t responseRate, const float *left,
                              const float *right, size_t taps) {
    if (profile == Off || profile >= ProfileCount || responseRate < 8000 || responseRate > 384000
        || !left || taps == 0 || taps > responseRate / 4 + 1) {
        return false;
    }
    const size_t length = (size_t{rate_} * (taps - 1) + responseRate - 1) / responseRate + 1;
    const double ratio = static_cast<double>(rate_) / responseRate;
    std::array<Kernel, 2> updated;
    for (size_t channel = 0; channel < channelCount_; ++channel) {
        const std::span<const float> input(channel == 0 || !right ? left : right, taps);
        if (!std::all_of(input.begin(), input.end(), [](float sample) { return std::isfinite(sample); })) {
            return false;
        }
        if (rate_ == responseRate || taps == 1) {
            updated[channel] = buildKernel(input);
        } else {
            updated[channel] = buildKernel(changeRate(input, ratio, std::min(length, maxTaps_)));
        }
    }
    kernels_[profile] = std::move(updated);
    return true;
}

uint32_t Convolution::tailFrames(IRProfile profile) const {
    const auto &kernels = kernels_[profile];
    const auto count = std::max(kernels[0].tapCount, kernels[1].tapCount);
    return count > 0 ? static_cast<uint32_t>(count - 1) : 0;
}

void Convolution::reset() {
    position_ = blocksWritten_ = activeBank_ = 0;
    // The next completed block writes slot zero. Older spectra are ignored.
    spectrumIndex_ = spectrumCount_ - 1;
    fadeRemaining_ = 0;
    started_ = false;
    for (size_t i = 0; i < channelCount_; ++i) {
        auto &channel = channels_[i];
        channel.delay.fill(0);
        channel.previous.fill(0);
        channel.tail[0].fill(0);
        channel.tail[1].fill(0);
        channel.silentFrames = maxTaps_;
    }
}

void Convolution::select(IRProfile profile) {
    requested_ = profile;
    if (!started_) {
        started_ = true;
        active_ = next_ = profile;
    }
}

IRTransition Convolution::transition() const {
    if (!started_) {
        return {};
    }
    return {static_cast<uint16_t>(fadeRemaining_), static_cast<uint8_t>(active_), static_cast<uint8_t>(next_)};
}

void Convolution::fftBlock(Channel &channel) {
    auto &spectrum = channel.spectra[spectrumIndex_];
    for (size_t pair = 0; pair < partition / 2; ++pair) {
        spectrum.real[pair] = channel.previous[pair * 2];
        spectrum.imag[pair] = channel.previous[pair * 2 + 1];
        spectrum.real[partition / 2 + pair] = channel.delay[pair * 2];
        spectrum.imag[partition / 2 + pair] = channel.delay[pair * 2 + 1];
    }
    std::copy_n(channel.delay.data(), partition, channel.previous.data());
    auto bins = spectrum.split();
    vDSP_fft_zrip(fft_.get(), &bins, 1, log2FFT, FFT_FORWARD);
}

void Convolution::renderTail(Channel &channel, const Kernel &kernel, size_t bank) const {
    auto &output = channel.tail[bank];
    const size_t count = std::min(blocksWritten_, kernel.tail.size());
    if (count == 0 || channel.silentFrames >= kernel.tapCount) {
        output.fill(0);
        return;
    }

    Spectrum sum;
    auto interior = sum.split(1);
    size_t index = spectrumIndex_;
    for (size_t i = 0; i < count; ++i) {
        const auto &input = channel.spectra[index];
        const auto &filter = kernel.tail[i];
        // DC and Nyquist share packed element zero but are independent real bins.
        sum.real[0] += input.real[0] * filter.real[0];
        sum.imag[0] += input.imag[0] * filter.imag[0];
        auto x = input.split(1);
        auto h = filter.split(1);
        vDSP_zvma(&x, 1, &h, 1, &interior, 1, &interior, 1, partition - 1);
        index = index == 0 ? spectrumCount_ - 1 : index - 1;
    }
    auto bins = sum.split();
    vDSP_fft_zrip(fft_.get(), &bins, 1, log2FFT, FFT_INVERSE);
    constexpr float scale = 1.0f / (2 * fftFrames);
    // Overlap-save: discard the first half. This tail starts in the next block.
    for (size_t pair = 0; pair < partition / 2; ++pair) {
        output[2 * pair] = sum.real[partition / 2 + pair] * scale;
        output[2 * pair + 1] = sum.imag[partition / 2 + pair] * scale;
    }
}

StereoFrame Convolution::renderProfile(IRProfile profile, size_t bank, StereoFrame input) {
    if (profile == Off) {
        return input;
    }

    StereoFrame output{};
    for (size_t i = 0; i < channelCount_; ++i) {
        auto &channel = channels_[i];
        const auto &kernel = kernels_[profile][i];
        if (channel.silentFrames < kernel.tapCount) {
            const float *history = channel.delay.data() + position_ + 1;
            vDSP_dotpr(history, 1, kernel.head.data(), 1, &output[i], partition);
            output[i] += channel.tail[bank][position_];
        }
    }
    if ((profile == IPhoneSpeaker || profile == MonoCube) && channelCount_ == 2) {
        output[0] = 0.5f * output[0] + 0.5f * output[1];
        output[1] = output[0];
    }
    if (profile == IPhoneSpeaker) {
        for (auto &sample : output) {
            sample = std::tanh(1.5f * sample) / 1.5f;
        }
    }
    return output;
}

StereoFrame Convolution::process(StereoFrame input) {
    if (fadeRemaining_ == 0 && requested_ != active_) {
        next_ = requested_;
        fadeRemaining_ = fadeFrames_;
        for (size_t i = 0; i < channelCount_; ++i) {
            renderTail(channels_[i], kernels_[next_][i], 1 - activeBank_);
        }
    }

    for (size_t i = 0; i < channelCount_; ++i) {
        auto &channel = channels_[i];
        channel.delay[position_] = channel.delay[position_ + partition] = input[i];
        channel.silentFrames = input[i] != 0 ? 0 : std::min(channel.silentFrames + 1, maxTaps_);
    }
    auto output = renderProfile(active_, activeBank_, input);
    if (fadeRemaining_ != 0) {
        const auto incoming = renderProfile(next_, 1 - activeBank_, input);
        const float fade = static_cast<float>(fadeFrames_ - --fadeRemaining_) / static_cast<float>(fadeFrames_);
        for (size_t i = 0; i < channelCount_; ++i) {
            output[i] = std::lerp(output[i], incoming[i], fade);
        }
        if (fadeRemaining_ == 0) {
            active_ = next_;
            activeBank_ = 1 - activeBank_;
        }
    }

    if (++position_ == partition) {
        position_ = 0;
        spectrumIndex_ = (spectrumIndex_ + 1) % spectrumCount_;
        blocksWritten_ = std::min(blocksWritten_ + 1, spectrumCount_);
        for (size_t i = 0; i < channelCount_; ++i) {
            auto &channel = channels_[i];
            fftBlock(channel);
            renderTail(channel, kernels_[active_][i], activeBank_);
            if (fadeRemaining_ != 0) {
                renderTail(channel, kernels_[next_][i], 1 - activeBank_);
            }
        }
    }
    return output;
}

}  // namespace studiohub
