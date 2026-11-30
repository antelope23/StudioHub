#include "StudioVocalDSP.h"
#include "StudioVocalPreset.h"
#include "PresetConfig.hpp"
#include "PresetModels.hpp"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <numbers>
#include <stdexcept>
#include <vector>

namespace {

constexpr double pi = std::numbers::pi;
constexpr double butterworthQ = std::numbers::sqrt2 / 2;

float gain(double db) noexcept { return std::pow(10.0, db / 20.0); }
double envelopeStep(double ms, double rate) { return -std::expm1(-1000.0 / (ms * rate)); }
float finite(float sample) noexcept { return std::isfinite(sample) ? sample : 0.0f; }

struct Stereo {
    float left = 0, right = 0;
    Stereo operator*(float scale) const noexcept { return {left * scale, right * scale}; }
    Stereo operator+(Stereo v) const noexcept { return {left + v.left, right + v.right}; }
    float peak() const noexcept { return std::max(std::abs(left), std::abs(right)); }
};

template <class T> struct Ring {
    std::vector<T> samples;
    size_t head = 0, filled = 0;

    void prepare(size_t length) { samples.resize(length); }
    void reset() noexcept { head = filled = 0; }
    T previous() const noexcept { return filled == samples.size() ? samples[head] : T{}; }
    void push(T sample) noexcept {
        samples[head] = sample;
        if (++head == samples.size()) head = 0;
        if (filled < samples.size()) ++filled;
    }
    T delay(T sample) noexcept {
        if (samples.empty()) return sample;
        const auto prior = previous();
        push(sample);
        return prior;
    }
};

struct Coefficients {
    double b0 = 1, b1 = 0, b2 = 0, a1 = 0, a2 = 0;
};

struct Biquad {
    Coefficients c;
    std::array<std::array<double, 2>, 2> z{};

    float process(float x, size_t channel) noexcept {
        auto &s = z[channel];
        const double output = c.b0 * x + s[0];
        s[0] = c.b1 * x - c.a1 * output + s[1];
        s[1] = c.b2 * x - c.a2 * output;
        return static_cast<float>(output);
    }
    Stereo process(Stereo x, bool stereo) noexcept {
        return {process(x.left, 0), stereo ? process(x.right, 1) : 0.0f};
    }
    void reset() noexcept { z = {}; }
};

Coefficients normalized(double b0, double b1, double b2, double a0, double a1, double a2) {
    return {b0 / a0, b1 / a0, b2 / a0, a1 / a0, a2 / a0};
}

enum class Pass { low, high, band };

Coefficients pass(Pass kind, double hz, double q, double rate) {
    const double theta = 2 * pi * hz / rate;
    const double c = std::cos(theta), a = std::sin(theta) / (2 * q);
    if (kind == Pass::band) return normalized(a, 0, -a, 1 + a, -2 * c, 1 - a);
    const double b = (kind == Pass::low ? 1 - c : 1 + c) * 0.5;
    return normalized(b, (kind == Pass::low ? 2 : -2) * b, b, 1 + a, -2 * c, 1 - a);
}

Coefficients equalizer(PresetEQBand band, int shelf, double rate) {
    if (band.gain == 0) return {};
    const double theta = 2 * pi * band.frequency / rate;
    const double a = std::pow(10.0, band.gain / 40), c = std::cos(theta), alpha = std::sin(theta) / (2 * band.q);
    if (shelf == 0) return normalized(1 + alpha * a, -2 * c, 1 - alpha * a, 1 + alpha / a, -2 * c, 1 - alpha / a);
    const double edge = (a - 1) * c * shelf;
    const double b = a + 1 + edge, d = a + 1 - edge, damp = 2 * std::sqrt(a) * alpha;
    return normalized(a * (b + damp), -2 * a * (shelf * (a - 1) + (a + 1) * c), a * (b - damp),
                      d + damp, 2 * (shelf * (a - 1) - (a + 1) * c), d - damp);
}

std::array<Coefficients, 2> bandpass(double low, double high, double rate) {
    // Band-pass transform of a two-pole Butterworth prototype. The prewarped
    // frequencies divide out the 2*rate term of the bilinear transform.
    using Complex = std::complex<double>;
    const double lower = std::tan(pi * low / rate), upper = std::tan(pi * high / rate);
    const double center = std::sqrt(lower * upper);
    const Complex p = Complex{-butterworthQ, butterworthQ} * ((upper - lower) / 2);
    const auto branch = std::sqrt(p * p - center * center);
    const auto z = std::polar(1.0, -2 * std::atan(center));
    std::array<Coefficients, 2> result;
    double magnitude = 1;
    for (size_t i = 0; i < result.size(); ++i) {
        const auto pole = i == 0 ? p + branch : p - branch;
        const auto digital = (1.0 + pole) / (1.0 - pole);
        const double a1 = -2 * digital.real(), a2 = std::norm(digital);
        result[i] = {1, 0, -1, a1, a2};
        magnitude *= std::abs((1.0 - z * z) / (1.0 + a1 * z + a2 * z * z));
    }
    const double scale = 1 / std::sqrt(magnitude);
    for (auto &row : result) { row.b0 *= scale; row.b2 *= scale; }
    return result;
}

struct Dynamics {
    double threshold = 0, slope = 0, knee = 0, makeup = 0, limit = 1000;
    double attack = 0, release = 0, slow = 0, reduction = 0;

    void prepare(PresetCompressor p, double rate) {
        threshold = p.detector.threshold;
        slope = 1 - 1 / p.detector.ratio;
        knee = p.knee;
        makeup = p.makeup;
        attack = envelopeStep(p.detector.attack, rate);
        release = envelopeStep(p.detector.release, rate);
        slow = envelopeStep(p.slowRelease, rate);
    }
    void prepare(PresetReduction p, double rate) {
        prepare({p.detector, 0, 0, p.detector.release}, rate);
        limit = p.maximum;
    }
    float scale(Stereo audio) noexcept {
        if (slope == 0) return gain(makeup);
        const double over = 20 * std::log10(std::max(audio.peak(), 1e-8f)) - threshold;
        const double transition = std::clamp(over + knee * 0.5, 0.0, knee);
        const double softened = std::max(0.0, over - knee * 0.5) + (knee > 0 ? transition * transition / (2 * knee) : 0);
        const double desired = std::min(limit, slope * softened);
        const double recovery = std::lerp(release, slow, std::min(reduction / 8, 1.0));
        reduction += (desired - reduction) * (desired > reduction ? attack : recovery);
        return gain(makeup - reduction);
    }
    void reset() noexcept { reduction = 0; }
};

struct SplitBand {
    std::array<Biquad, 2> filters;
    Dynamics dynamics;

    Stereo process(Stereo audio, bool stereo) noexcept {
        const auto band = filters[1].process(filters[0].process(audio, stereo), stereo);
        return audio + band * (dynamics.scale(band) - 1);
    }
    void reset() noexcept {
        for (auto &filter : filters) filter.reset();
        dynamics.reset();
    }
};

struct Crossover {
    std::array<Biquad, 2> low, high;
    void prepare(double hz, double rate) {
        for (auto &filter : low) filter.c = pass(Pass::low, hz, butterworthQ, rate);
        for (auto &filter : high) filter.c = pass(Pass::high, hz, butterworthQ, rate);
    }
    std::array<Stereo, 2> split(Stereo x, bool stereo) noexcept {
        return {low[1].process(low[0].process(x, stereo), stereo), high[1].process(high[0].process(x, stereo), stereo)};
    }
    void reset() noexcept {
        for (auto &filter : low) filter.reset();
        for (auto &filter : high) filter.reset();
    }
};

struct Multiband {
    Crossover splitLow, splitHigh;
    Biquad lowPhase;
    std::array<Dynamics, 3> dynamics;

    void prepare(const PresetMultiband &p, double rate) {
        splitLow.prepare(p.frequencies[0], rate);
        splitHigh.prepare(p.frequencies[1], rate);
        const auto c = splitHigh.low[0].c;
        lowPhase.c = {c.a2, c.a1, 1, c.a1, c.a2};
        for (size_t i = 0; i < dynamics.size(); ++i) dynamics[i].prepare(p.bands[i], rate);
    }
    Stereo process(Stereo audio, bool stereo) noexcept {
        const auto [low, upper] = splitLow.split(audio, stereo);
        const auto [mid, high] = splitHigh.split(upper, stereo);
        const std::array bands{lowPhase.process(low, stereo), mid, high};
        Stereo result;
        for (size_t i = 0; i < bands.size(); ++i) result = result + bands[i] * dynamics[i].scale(bands[i]);
        return result;
    }
    void reset() noexcept {
        splitLow.reset();
        splitHigh.reset();
        lowPhase.reset();
        for (auto &d : dynamics) d.reset();
    }
};

struct Transient {
    double attackStep = 0, releaseStep = 0, fast = 0, slow = 0, punch = 0, sustain = 0;

    void prepare(PresetTransient p, double rate) {
        attackStep = envelopeStep(p.attackMS, rate);
        releaseStep = envelopeStep(p.releaseMS, rate);
        punch = p.attackDB;
        sustain = p.sustainDB;
    }
    Stereo process(Stereo audio) noexcept {
        const double peak = audio.peak();
        fast += (peak - fast) * (peak > fast ? attackStep : releaseStep);
        slow += (peak - slow) * releaseStep;
        const double attack = std::clamp((fast - slow) / std::max(1e-6, fast), 0.0, 1.0);
        const double release = std::clamp(slow / std::max(1e-6, fast), 0.0, 1.0);
        return audio * gain(punch * attack + sustain * release);
    }
    void reset() noexcept { fast = slow = 0; }
};

struct Reverb {
    Ring<Stereo> predelay;
    std::array<Ring<float>, 4> lines;
    std::array<float, 4> feedback{}, low{};
    float damping = 0, wet = 0;
    double tail = 0;

    void prepare(PresetReverb p, double rate) {
        constexpr std::array lengths{0.0297, 0.0371, 0.0411, 0.0437};
        predelay.prepare(std::lround(p.predelay * rate / 1000));
        for (size_t i = 0; i < lines.size(); ++i) {
            const auto delay = std::lround(lengths[i] * rate);
            lines[i].prepare(delay);
            feedback[i] = std::pow(10.0, -3.0 * delay / (rate * p.decay));
        }
        damping = -std::expm1(-2 * pi * p.damping / rate);
        wet = p.wet;
        tail = p.predelay / 1000 + p.decay + 0.044;
    }
    Stereo process(Stereo input, bool stereo) noexcept {
        const auto audio = predelay.delay(input);
        for (size_t i = 0; i < lines.size(); ++i) low[i] += damping * (lines[i].previous() - low[i]);
        const auto [a, b, c, d] = low;
        const float right = stereo ? audio.right : audio.left;
        lines[0].push(0.5f * ((a + b + c + d) * feedback[0] + audio.left));
        lines[1].push(0.5f * ((a - b + c - d) * feedback[1] + right));
        lines[2].push(0.5f * ((a + b - c - d) * feedback[2] - audio.left));
        lines[3].push(0.5f * ((a - b - c + d) * feedback[3] - right));
        return input * (1 - wet) + Stereo{a + b - c + d, stereo ? a - b + c + d : 0} * (0.5f * wet);
    }
    void reset() noexcept {
        predelay.reset();
        for (auto &line : lines) line.reset();
        low = {};
    }
};

struct Delay {
    Ring<Stereo> ring;
    Stereo highState, lowState;
    float highStep = 0, lowStep = 0, feedback = 0, wet = 0;
    double tail = 0;

    void prepare(PresetDelay p, double rate) {
        ring.prepare(std::lround(p.time * rate / 1000));
        highStep = -std::expm1(-2 * pi * p.low / rate);
        lowStep = -std::expm1(-2 * pi * p.high / rate);
        feedback = p.feedback;
        wet = p.wet;
        const double echoes = p.feedback > 0 ? 1 + std::ceil(std::log(0.001) / std::log(p.feedback)) : 1;
        tail = echoes * p.time / 1000;
    }
    Stereo process(Stereo input, bool stereo) noexcept {
        const auto echo = ring.previous();
        const Stereo returnPath = stereo ? Stereo{echo.right, echo.left} : echo;
        const auto loop = input + returnPath * feedback;
        highState = highState + (loop + highState * -1) * highStep;
        lowState = lowState + (loop + highState * -1 + lowState * -1) * lowStep;
        ring.push(lowState);
        return input * (1 - wet) + echo * wet;
    }
    void reset() noexcept { ring.reset(); highState = lowState = {}; }
};

#if defined(__aarch64__)
struct FlushSubnormals {
    uint64_t previous;
    FlushSubnormals() noexcept {
        asm volatile("mrs %0, fpcr" : "=r"(previous));
        const auto flags = previous | (uint64_t{1} << 24);
        asm volatile("msr fpcr, %0" :: "r"(flags));
    }
    ~FlushSubnormals() { asm volatile("msr fpcr, %0" :: "r"(previous)); }
};
#else
struct FlushSubnormals {};
#endif

}

struct StudioVocalPresetProcessor {
    const StudioVocalPreset preset;
    const uint32_t maxFrames, latency;
    const bool stereo;
    const float inputGain, outputGain, drive, wet;
    studio::vocal::PresetModel model;
    std::array<Biquad, 6> equalizer;
    SplitBand dynamicEQ;
    std::array<SplitBand, 2> deesser;
    Multiband multiband;
    Dynamics opto;
    Transient transient;
    Biquad sideHPF;
    Reverb reverb;
    Delay delay;
    Ring<Stereo> alignedWet, alignedDry;
    std::vector<Stereo> bypassBlock, dryModel;

    StudioVocalPresetProcessor(const StudioVocalPreset &p, const char *root, double rate, uint32_t channels, uint32_t frames)
        : preset(p), maxFrames(frames), latency(studio_vocal_latency_for_rate(rate)), stereo(channels == 2),
          inputGain(gain(p.inputGain)), outputGain(gain(p.outputGain)), drive(gain(p.saturation.settings.drive)),
          wet(p.saturation.enabled ? p.saturation.settings.wet : 0),
          model(studio::vocal::preparePresetModel(p, root, rate, channels, frames)), bypassBlock(frames) {
        alignedDry.prepare(latency);
        alignedWet.prepare(latency);
        if (model.nam || model.s4d) dryModel.resize(frames);
        if (p.eq.enabled) {
            for (size_t i = 0; i < equalizer.size(); ++i) {
                const int shelf = i == 0 ? -1 : (i == equalizer.size() - 1 ? 1 : 0);
                equalizer[i].c = ::equalizer(p.eq.settings[i], shelf, rate);
            }
        }
        if (p.dynamicEQ.enabled) {
            const auto d = p.dynamicEQ.settings;
            dynamicEQ.filters[0].c = pass(Pass::band, d.frequency, d.q, rate);
            dynamicEQ.dynamics.prepare(d.reduction, rate);
        }
        if (p.deesser.enabled) {
            for (size_t i = 0; i < deesser.size(); ++i) {
                const auto d = p.deesser.settings[i];
                const auto filters = bandpass(d.low, d.high, rate);
                for (size_t j = 0; j < filters.size(); ++j) deesser[i].filters[j].c = filters[j];
                deesser[i].dynamics.prepare(d.reduction, rate);
            }
        }
        if (p.multiband.enabled) multiband.prepare(p.multiband.settings, rate);
        if (p.opto.enabled) opto.prepare(p.opto.settings, rate);
        if (p.transient.enabled) transient.prepare(p.transient.settings, rate);
        if (p.imager.enabled && stereo) sideHPF.c = pass(Pass::high, p.imager.settings.sideHPF, butterworthQ, rate);
        if (p.reverb.enabled && p.reverb.settings.wet > 0) reverb.prepare(p.reverb.settings, rate);
        if (p.delay.enabled && p.delay.settings.wet > 0) delay.prepare(p.delay.settings, rate);
    }

    double tail() const noexcept { return reverb.tail + delay.tail + model.tail(); }

    Stereo beforeModel(Stereo audio, uint32_t frame) noexcept {
        audio = audio * inputGain;
        if (preset.eq.enabled) for (auto &filter : equalizer) audio = filter.process(audio, stereo);
        if (preset.dynamicEQ.enabled) audio = dynamicEQ.process(audio, stereo);
        if (preset.deesser.enabled) for (auto &stage : deesser) audio = stage.process(audio, stereo);
        if (preset.multiband.enabled) audio = multiband.process(audio, stereo);
        if (wet > 0) {
            if (!dryModel.empty()) {
                dryModel[frame] = audio;
                audio = audio * drive;
            } else {
                const Stereo clipped{std::tanh(audio.left * drive), std::tanh(audio.right * drive)};
                audio = audio * (1 - wet) + clipped * (wet / drive);
            }
        }
        return audio;
    }

    Stereo afterModel(Stereo audio, uint32_t frame) noexcept {
        if (!dryModel.empty()) audio = dryModel[frame] * (1 - wet) + audio * wet;
        if (preset.opto.enabled) audio = audio * opto.scale(audio);
        if (preset.transient.enabled) audio = transient.process(audio);
        if (preset.imager.enabled && stereo) {
            const float mid = (audio.left + audio.right) * 0.5f;
            const float side = sideHPF.process((audio.left - audio.right) * 0.5f, 0) * preset.imager.settings.width;
            audio = {mid + side, mid - side};
        }
        if (reverb.wet > 0) audio = reverb.process(audio, stereo);
        if (delay.wet > 0) audio = delay.process(audio, stereo);
        return alignedWet.delay(audio * outputGain);
    }

    bool process(float *left, float *right, uint32_t frames, bool bypass) noexcept {
        if (!left || (stereo && !right) || frames > maxFrames) return false;
        [[maybe_unused]] FlushSubnormals flush;
        for (uint32_t i = 0; i < frames; ++i) {
            const Stereo input{finite(left[i]), stereo ? finite(right[i]) : 0};
            bypassBlock[i] = alignedDry.delay(input);
            const auto audio = beforeModel(input, i);
            left[i] = audio.left;
            if (stereo) right[i] = audio.right;
        }
        model.process(left, stereo ? right : nullptr, frames);
        bool signal = false;
        for (uint32_t i = 0; i < frames; ++i) {
            const auto wetAudio = afterModel({finite(left[i]), stereo ? finite(right[i]) : 0}, i);
            const auto audio = bypass ? bypassBlock[i] : wetAudio;
            left[i] = finite(audio.left);
            if (stereo) right[i] = finite(audio.right);
            signal |= left[i] != 0 || (stereo && right[i] != 0);
        }
        return signal;
    }

    void reset() noexcept {
        for (auto &filter : equalizer) filter.reset();
        dynamicEQ.reset();
        for (auto &stage : deesser) stage.reset();
        multiband.reset();
        model.reset();
        opto.reset();
        transient.reset();
        sideHPF.reset();
        reverb.reset();
        delay.reset();
        alignedDry.reset();
        alignedWet.reset();
    }
};

StudioVocalPresetProcessor *studio_vocal_preset_prepare(const StudioVocalPreset *preset, const char *root, double rate,
                                                       uint32_t channels, uint32_t frames, char *error, size_t capacity) {
    try {
        if (!preset || !validPresetRate(*preset, rate) || (channels != 1 && channels != 2) || frames == 0 || frames > (1U << 20)) {
            throw std::invalid_argument("Unsupported preset sample rate, channels or maximum block size.");
        }
        return new StudioVocalPresetProcessor(*preset, root, rate, channels, frames);
    } catch (const std::exception &e) {
        if (error && capacity > 0) std::snprintf(error, capacity, "%s", e.what());
        return nullptr;
    }
}

void studio_vocal_preset_processor_destroy(StudioVocalPresetProcessor *processor) { delete processor; }
uint32_t studio_vocal_preset_latency(const StudioVocalPresetProcessor *processor) { return processor ? processor->latency : 0; }
double studio_vocal_preset_tail(const StudioVocalPresetProcessor *processor) { return processor ? processor->tail() : 0; }

bool studio_vocal_preset_process(StudioVocalPresetProcessor *processor, float *left, float *right,
                                 uint32_t frames, bool bypass) {
    return processor && processor->process(left, right, frames, bypass);
}

void studio_vocal_preset_reset(StudioVocalPresetProcessor *processor) { if (processor) processor->reset(); }
