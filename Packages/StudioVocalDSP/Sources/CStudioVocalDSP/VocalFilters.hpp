#ifndef STUDIO_VOCAL_FILTERS_HPP
#define STUDIO_VOCAL_FILTERS_HPP

#include <Accelerate/Accelerate.h>
#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <numbers>
#include <vector>

namespace studio::vocal {

enum class FilterType { highPass, lowPass, bandPass };

inline std::array<double, 5> coefficients(FilterType type, double frequency, double q, double rate) {
    // Keep the filter defined when a host runs below the center frequency.
    const double angle = 2 * std::numbers::pi * std::min(frequency, rate * 0.45) / rate;
    const double c = std::cos(angle);
    const double a = std::sin(angle) / (2 * q);
    const double scale = 1 / (1 + a);
    double b0 = a, b1 = 0, b2 = -a;
    if (type == FilterType::highPass) {
        b0 = b2 = (1 + c) / 2;
        b1 = -(1 + c);
    } else if (type == FilterType::lowPass) {
        b0 = b2 = (1 - c) / 2;
        b1 = 1 - c;
    }
    return {b0 * scale, b1 * scale, b2 * scale, -2 * c * scale, (1 - a) * scale};
}

struct Biquad {
    std::array<float, 5> c{};
    float z1 = 0, z2 = 0;

    void prepare(FilterType type, double frequency, double q, double rate) {
        const auto values = coefficients(type, frequency, q, rate);
        std::copy(values.begin(), values.end(), c.begin());
    }

    float process(float input) noexcept {
        const float output = c[0] * input + z1;
        z1 = c[1] * input - c[3] * output + z2;
        z2 = c[2] * input - c[4] * output;
        return output;
    }

    void reset() noexcept { z1 = z2 = 0; }
};

struct HighPass {
    vDSP_biquad_SetupD setup;
    // Two cascaded Butterworth sections. vDSP needs 2 * sections + 2 history samples.
    std::array<std::array<double, 6>, 2> history{};
    std::vector<double> scratch;

    HighPass(double rate, uint32_t maxFrames) : scratch(maxFrames) {
        std::array<double, 10> cascade;
        const auto lowQ = coefficients(FilterType::highPass, 80, 0.5411961001, rate);
        const auto highQ = coefficients(FilterType::highPass, 80, 1.306562965, rate);
        std::copy(lowQ.begin(), lowQ.end(), cascade.begin());
        std::copy(highQ.begin(), highQ.end(), cascade.begin() + lowQ.size());
        setup = vDSP_biquad_CreateSetupD(cascade.data(), 2);
    }

    ~HighPass() { if (setup) vDSP_biquad_DestroySetupD(setup); }

    void process(float *const* channels, uint32_t channelCount, uint32_t frames) noexcept {
        for (uint32_t i = 0; i < channelCount; ++i) {
            // At 80 Hz, single-precision feedback makes the output depend on
            // the host's slice boundaries. Keep the recursion in double precision.
            vDSP_vspdp(channels[i], 1, scratch.data(), 1, frames);
            vDSP_biquadD(setup, history[i].data(), scratch.data(), 1, scratch.data(), 1, frames);
            vDSP_vdpsp(scratch.data(), 1, channels[i], 1, frames);
        }
    }

    void reset() noexcept { history = {}; }
};

inline float envelopeStep(double seconds, double rate) {
    return static_cast<float>(-std::expm1(-1 / (seconds * rate)));
}

struct Envelope {
    float attack = 0, release = 0, value = 0;

    void prepare(double attackSeconds, double releaseSeconds, double rate) {
        attack = envelopeStep(attackSeconds, rate);
        release = envelopeStep(releaseSeconds, rate);
    }

    float process(float peak) noexcept {
        value += (peak - value) * (peak > value ? attack : release);
        return value;
    }
};

struct DynamicBand {
    std::array<Biquad, 2> filters;
    Envelope detector;
    float threshold = 0;
    float exponent = 0;
    float cut = 0;
    float smoothing = 0;
    unsigned divider = 0;

    void prepare(double rate, double frequency, double q, float thresholdDB, float ratio,
                 double attack, double release) {
        for (auto &filter : filters) filter.prepare(FilterType::bandPass, frequency, q, rate);
        detector.prepare(attack, release, rate);
        threshold = std::pow(10.0f, thresholdDB / 20);
        exponent = 1 / ratio - 1;
        smoothing = envelopeStep(0.0015, rate * 0.125);
    }

    void process(float &left, float &right, bool stereo, float amount) noexcept {
        const float l = filters[0].process(left);
        const float r = stereo ? filters[1].process(right) : 0;
        const float envelope = detector.process(std::max(std::abs(l), std::abs(r)));
        if (divider++ % 8 == 0) {
            const float over = envelope / threshold;
            const float reduction = over > 1 ? 1 - std::pow(over, exponent) : 0;
            cut += (reduction - cut) * smoothing;
        }
        left -= amount * cut * l;
        right -= amount * cut * r;
    }

    void reset() noexcept {
        for (auto &filter : filters) filter.reset();
        detector.value = cut = 0;
        divider = 0;
    }
};

struct TransientShaper {
    std::array<Biquad, 2> high, low;
    Envelope fast, slow;

    void prepare(double rate) {
        for (auto &filter : high) filter.prepare(FilterType::highPass, 1500, std::numbers::sqrt2 / 2, rate);
        for (auto &filter : low) filter.prepare(FilterType::lowPass, 6000, std::numbers::sqrt2 / 2, rate);
        fast.prepare(0.0006, 0.008, rate);
        slow.prepare(0.020, 0.045, rate);
    }

    void process(float &left, float &right, bool stereo, float amount) noexcept {
        const float l = low[0].process(high[0].process(left));
        const float r = stereo ? low[1].process(high[1].process(right)) : 0;
        const float peak = std::max(std::abs(l), std::abs(r));
        const float quick = fast.process(peak);
        const float average = slow.process(peak);
        const float attack = std::clamp((quick - average) / std::max(quick, 0.004f), 0.0f, 1.0f);
        left += 0.65f * amount * attack * l;
        right += 0.65f * amount * attack * r;
    }

    void reset() noexcept {
        for (auto &filter : high) filter.reset();
        for (auto &filter : low) filter.reset();
        fast.value = slow.value = 0;
    }
};

}
#endif
