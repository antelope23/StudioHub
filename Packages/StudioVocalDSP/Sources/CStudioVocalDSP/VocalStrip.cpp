#include "StudioVocalDSP.h"
#include "NAM.hpp"
#include "Opto.hpp"
#include "VocalFilters.hpp"

#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <exception>
#include <limits>
#include <memory>
#include <utility>
#include <vector>

namespace {

using studio::vocal::Biquad;
using studio::vocal::DynamicBand;
using studio::vocal::FilterType;
using studio::vocal::HighPass;
using studio::vocal::NAM;
using studio::vocal::Opto;
using studio::vocal::TransientShaper;

constexpr double filterTail = 0.32;
constexpr uint32_t maxFramesLimit = 1 << 20;

constexpr std::array<StudioVocalParameterInfo, STUDIO_VOCAL_PARAMETER_COUNT> parameters{{
    {"bypass",         0,  1, 0},
    {"inputGain",    -24, 24, 0},
    {"outputGain",   -24, 24, 0},
    {"namProfile",     0, STUDIO_VOCAL_MAX_PROFILES, 0},
    {"peakReduction",  0, 100, 0},
    {"optoGain",     -12, 24, 0},
    {"optoMix",        0, 100, 100},
    {"dynEQ",          0, 100, 35},
    {"deEsser",        0, 100, 35},
    {"transient",   -100, 100, 0},
    {"preset",         0, STUDIO_VOCAL_MAX_PRESETS, 0},
}};

bool discrete(uint32_t address) {
    return address == STUDIO_VOCAL_BYPASS || address == STUDIO_VOCAL_NAM_PROFILE || address == STUDIO_VOCAL_PRESET;
}

float bounded(uint32_t address, float value) {
    const auto &parameter = parameters[address];
    const auto clamped = std::isfinite(value) ? std::clamp(value, parameter.minimum, parameter.maximum) : parameter.initial;
    return discrete(address) ? std::round(clamped) : clamped;
}

bool supportedRate(double rate) {
    return std::isfinite(rate) && rate >= 8000 && rate <= 384000;
}

float gain(float decibels) noexcept { return std::exp2(decibels / 6.020599913f); }

uint32_t tailLength(double rate, double modelTail = 0) noexcept {
    return static_cast<uint32_t>(std::ceil((filterTail + modelTail) * rate));
}

struct Ramp {
    float target = 0, current = 0, step = 0;
    uint32_t remaining = 0;

    void set(float value, uint32_t duration, bool exponential = false) noexcept {
        target = value;
        remaining = value == current ? 0 : duration;
        if (remaining == 0) {
            current = value;
        } else if (exponential) {
            step = std::pow(value / current, 1.0f / remaining);
        } else {
            step = (value - current) / remaining;
        }
    }

    float next(bool exponential = false) noexcept {
        const float value = current;
        if (remaining != 0 && --remaining == 0) current = target;
        else if (remaining != 0) current = exponential ? current * step : current + step;
        return value;
    }
};

class Delay {
    std::vector<float> history;
    uint32_t frames;
    uint32_t cursor = 0;

public:
    explicit Delay(uint32_t size) : history(2 * size), frames(size) {}

    void process(float &left, float &right) noexcept {
        if (frames == 0) return;
        std::swap(left, history[cursor]);
        std::swap(right, history[cursor + frames]);
        if (++cursor == frames) cursor = 0;
    }

    void reset() noexcept {
        std::fill(history.begin(), history.end(), 0);
        cursor = 0;
    }
};

struct Model {
    std::unique_ptr<NAM> nam;
    uint32_t slot;
    Delay alignment;

    Model(std::unique_ptr<NAM> model, uint32_t index, uint32_t extraDelay)
        : nam(std::move(model)), slot(index), alignment(extraDelay) {}

    void reset() noexcept {
        nam->reset();
        alignment.reset();
    }
};

struct Preset {
    uint32_t mask = 0;
    std::array<float, parameters.size()> values{};
};

struct AudioState {
    const double rate;
    const uint32_t channels, maxFrames, latency, smoothing;
    HighPass hpf;
    DynamicBand whistle, sibilanceLow, sibilanceHigh;
    TransientShaper transient;
    Biquad sideHPF;
    Opto opto;
    Delay bypassDelay, dryModelDelay;
    std::array<std::vector<float>, 2> bypass, wet;
    std::array<Ramp, parameters.size()> ramps{};
    std::array<float, parameters.size()> lastTarget{};
    std::unique_ptr<Model> active;
    float wetMix = 0;
    uint32_t wetWarmup = 0;
    bool hasRendered = false;
    bool modelPaused = false;
    uint32_t silent = std::numeric_limits<uint32_t>::max();
    uint32_t tailFrames;

    AudioState(double rate, uint32_t channels, uint32_t maximum, uint32_t latency)
        : rate(rate), channels(channels), maxFrames(maximum), latency(latency),
          smoothing(static_cast<uint32_t>(std::ceil(rate * 0.005))), hpf(rate, maximum),
          bypassDelay(latency), dryModelDelay(latency),
          tailFrames(tailLength(rate) + latency) {
        for (uint32_t i = 0; i < channels; ++i) {
            bypass[i].resize(maximum);
            wet[i].resize(maximum);
        }
        whistle.prepare(rate, 3500, 2.0, -26, 3, 0.0018, 0.065);
        sibilanceLow.prepare(rate, 4900, 2.45, -24, 4, 0.0007, 0.055);
        sibilanceHigh.prepare(rate, 9400, 3.13, -26, 4, 0.0005, 0.045);
        transient.prepare(rate);
        sideHPF.prepare(FilterType::highPass, 220, std::numbers::sqrt2 / 2, rate);
        opto.prepare(rate);
    }

    static bool gainParameter(uint32_t address) noexcept {
        return address == STUDIO_VOCAL_INPUT_GAIN || address == STUDIO_VOCAL_OUTPUT_GAIN;
    }

    void schedule(uint32_t address, float target, uint32_t duration) noexcept {
        lastTarget[address] = target;
        const bool db = gainParameter(address);
        ramps[address].set(db ? gain(target) : target, duration, db);
    }

    void reset() noexcept {
        hpf.reset();
        whistle.reset();
        sibilanceLow.reset();
        sibilanceHigh.reset();
        transient.reset();
        sideHPF.reset();
        opto.reset();
        bypassDelay.reset();
        dryModelDelay.reset();
        if (active) active->reset();
        wetMix = 0;
        wetWarmup = 0;
        hasRendered = false;
        modelPaused = false;
        silent = std::numeric_limits<uint32_t>::max();
    }
};

#if defined(__aarch64__)
struct ScopedFlushToZero {
    uint64_t previous = 0;
    ScopedFlushToZero() noexcept {
        asm volatile("mrs %0, fpcr" : "=r"(previous));
        const auto flags = previous | (uint64_t{1} << 24);
        asm volatile("msr fpcr, %0" :: "r"(flags));
    }
    ~ScopedFlushToZero() { asm volatile("msr fpcr, %0" :: "r"(previous)); }
};
#else
struct ScopedFlushToZero {};
#endif

float finiteSample(float value) noexcept { return std::isfinite(value) ? value : 0; }

}

struct StudioVocalStrip {
    static_assert(std::atomic<float>::is_always_lock_free && std::atomic<double>::is_always_lock_free);
    static_assert(std::atomic<Model *>::is_always_lock_free && std::atomic<bool>::is_always_lock_free);
    std::array<std::atomic<float>, parameters.size()> targets{};
    std::array<Preset, STUDIO_VOCAL_MAX_PRESETS + 1> presets{};
    std::atomic<bool> resetRequested{false};
    std::atomic<bool> started{false};
    std::unique_ptr<AudioState> audio;
    std::atomic<uint32_t> latency{0};
    std::atomic<double> tail{filterTail};

    // Control owns pending until a render exchanges it into active. Render hands
    // the previously active model back through retired. Only control deletes it.
    std::atomic<Model *> pending{nullptr};
    std::atomic<Model *> retired{nullptr};

    StudioVocalStrip() {
        for (uint32_t i = 0; i < parameters.size(); ++i) targets[i] = parameters[i].initial;
    }

    ~StudioVocalStrip() { release(); }

    void release() noexcept {
        delete pending.exchange(nullptr);
        delete retired.exchange(nullptr);
        audio.reset();
        latency.store(0, std::memory_order_relaxed);
        started.store(false, std::memory_order_relaxed);
        tail.store(filterTail, std::memory_order_relaxed);
    }

    float target(uint32_t address) const noexcept { return targets[address].load(std::memory_order_relaxed); }

    void set(uint32_t address, float value) noexcept {
        if (address != STUDIO_VOCAL_PRESET) {
            targets[address].store(value, std::memory_order_relaxed);
            return;
        }
        const float old = targets[address].exchange(value, std::memory_order_relaxed);
        if (old == value || value == 0) return;
        const auto &preset = presets[static_cast<size_t>(value)];
        for (uint32_t i = 0; i < parameters.size(); ++i) {
            if (preset.mask & (1u << i)) targets[i].store(preset.values[i], std::memory_order_relaxed);
        }
    }

    void applyTargets(AudioState &state) noexcept {
        for (uint32_t i = 0; i < parameters.size(); ++i) {
            const float value = target(i);
            if (state.lastTarget[i] != value) {
                const auto duration = (i == STUDIO_VOCAL_NAM_PROFILE || i == STUDIO_VOCAL_PRESET) ? 0 : state.smoothing;
                state.schedule(i, value, duration);
            }
        }
    }

    void updateModel(AudioState &state) noexcept {
        if (state.wetMix > 0 || retired.load(std::memory_order_acquire)) return;
        if (auto *next = pending.exchange(nullptr, std::memory_order_acq_rel)) {
            if (auto *old = state.active.release()) retired.store(old, std::memory_order_release);
            state.active.reset(next);
            state.wetWarmup = state.latency;
            state.modelPaused = false;
        }
    }

    void processModel(AudioState &state, float *const* channels, uint32_t frames) noexcept {
        updateModel(state);
        const auto slot = static_cast<uint32_t>(state.lastTarget[STUDIO_VOCAL_NAM_PROFILE]);
        const bool selected = state.active && state.active->slot == slot && !pending.load(std::memory_order_acquire);
        if (selected && !state.hasRendered) {
            // An allocation or host reset starts with aligned, empty histories.
            // The saved model must be audible from the first output sample.
            state.wetMix = 1;
            state.wetWarmup = 0;
        }
        const bool process = state.active && (selected || state.wetMix > 0);
        const auto tailSamples = tailLength(state.rate, process ? state.active->nam->tailSeconds() : 0);
        state.tailFrames = tailSamples + state.latency;
        const double seconds = tailSamples / state.rate;
        if (seconds != tail.load(std::memory_order_relaxed)) tail.store(seconds, std::memory_order_relaxed);
        if (process) {
            if (state.modelPaused) {
                state.active->reset();
                state.wetWarmup = state.latency;
                state.modelPaused = false;
            }
            float *wet[]{state.wet[0].data(), state.wet[1].data()};
            for (uint32_t i = 0; i < state.channels; ++i) std::copy_n(channels[i], frames, wet[i]);
            state.active->nam->process(wet, frames);
            const float step = 1.0f / state.smoothing;
            for (uint32_t i = 0; i < frames; ++i) {
                const bool warming = state.wetWarmup != 0;
                if (warming) --state.wetWarmup;
                const float mix = state.wetMix;
                state.wetMix = std::clamp(mix + (selected && !warming ? step : -step), 0.0f, 1.0f);
                float dryLeft = channels[0][i];
                float dryRight = state.channels == 2 ? channels[1][i] : 0.0f;
                float wetLeft = finiteSample(wet[0][i]);
                float wetRight = state.channels == 2 ? finiteSample(wet[1][i]) : 0.0f;
                state.active->alignment.process(wetLeft, wetRight);
                state.dryModelDelay.process(dryLeft, dryRight);
                channels[0][i] = std::lerp(dryLeft, wetLeft, mix);
                if (state.channels == 2) channels[1][i] = std::lerp(dryRight, wetRight, mix);
            }
        } else {
            state.modelPaused = state.active != nullptr;
            for (uint32_t i = 0; i < frames; ++i) {
                float unused = 0;
                state.dryModelDelay.process(channels[0][i], state.channels == 2 ? channels[1][i] : unused);
            }
        }
    }

    bool process(float *left, float *right, uint32_t frames) noexcept {
        if (!audio || !left || frames == 0 || frames > audio->maxFrames || (audio->channels == 2 && !right)) return false;
        const ScopedFlushToZero flushToZero;
        auto &state = *audio;
        const bool stereo = state.channels == 2;
        if (resetRequested.exchange(false, std::memory_order_relaxed)) state.reset();
        if (!state.hasRendered) started.store(true, std::memory_order_relaxed);
        applyTargets(state);

        auto &ramps = state.ramps;
        for (uint32_t i = 0; i < frames; ++i) {
            const float inGain = ramps[STUDIO_VOCAL_INPUT_GAIN].next(true);
            state.bypass[0][i] = finiteSample(left[i]);
            left[i] = std::clamp(state.bypass[0][i], -16.0f, 16.0f) * inGain;
            if (stereo) {
                state.bypass[1][i] = finiteSample(right[i]);
                right[i] = std::clamp(state.bypass[1][i], -16.0f, 16.0f) * inGain;
            }
        }

        float *channels[]{left, right};
        state.hpf.process(channels, state.channels, frames);
        processModel(state, channels, frames);

        bool hasOutput = false;
        for (uint32_t i = 0; i < frames; ++i) {
            float wetLeft = left[i], wetRight = stereo ? right[i] : 0.0f;
            state.whistle.process(wetLeft, wetRight, stereo, ramps[STUDIO_VOCAL_DYN_EQ].next() * 0.01f);
            const float deEss = ramps[STUDIO_VOCAL_DE_ESSER].next() * 0.01f;
            if (state.rate > 11'000) state.sibilanceLow.process(wetLeft, wetRight, stereo, deEss);
            if (state.rate > 22'000) state.sibilanceHigh.process(wetLeft, wetRight, stereo, deEss);
            const float optoGain = state.opto.gain(
                std::max(std::abs(wetLeft), std::abs(wetRight)),
                ramps[STUDIO_VOCAL_PEAK_REDUCTION].next() * 0.01f,
                ramps[STUDIO_VOCAL_OPTO_GAIN].next(),
                ramps[STUDIO_VOCAL_OPTO_MIX].next() * 0.01f
            );
            wetLeft *= optoGain;
            wetRight *= optoGain;
            state.transient.process(wetLeft, wetRight, stereo, ramps[STUDIO_VOCAL_TRANSIENT].next() * 0.01f);
            if (stereo) {
                const float mid = 0.5f * (wetLeft + wetRight);
                const float side = state.sideHPF.process(0.5f * (wetLeft - wetRight));
                wetLeft = mid + side;
                wetRight = mid - side;
            }
            const float outGain = ramps[STUDIO_VOCAL_OUTPUT_GAIN].next(true);
            float dryLeft = state.bypass[0][i];
            float dryRight = stereo ? state.bypass[1][i] : 0.0f;
            if (dryLeft != 0 || dryRight != 0) state.silent = 0;
            else if (state.silent < std::numeric_limits<uint32_t>::max()) ++state.silent;
            state.bypassDelay.process(dryLeft, dryRight);
            const float bypass = ramps[STUDIO_VOCAL_BYPASS].next();
            if (state.silent > state.tailFrames) wetLeft = wetRight = 0;
            left[i] = std::lerp(finiteSample(wetLeft * outGain), dryLeft, bypass);
            if (stereo) right[i] = std::lerp(finiteSample(wetRight * outGain), dryRight, bypass);
            hasOutput |= left[i] != 0 || (stereo && right[i] != 0);
        }
        state.hasRendered = true;
        return hasOutput;
    }
};

StudioVocalParameterInfo studio_vocal_parameter_info(uint32_t address) {
    return address < parameters.size() ? parameters[address] : StudioVocalParameterInfo{};
}

StudioVocalStrip *studio_vocal_create() {
    try { return new StudioVocalStrip; }
    catch (...) { return nullptr; }
}

void studio_vocal_destroy(StudioVocalStrip *strip) { delete strip; }
void studio_vocal_release(StudioVocalStrip *strip) { if (strip) strip->release(); }

uint32_t studio_vocal_latency_for_rate(double rate) {
    return supportedRate(rate) ? NAM::maximumLatencyFrames(rate) : 0;
}

bool studio_vocal_prepare(StudioVocalStrip *strip, double rate, uint32_t channels, uint32_t maximumFrames) {
    if (!strip || !supportedRate(rate) || channels < 1 || channels > 2 ||
        maximumFrames == 0 || maximumFrames > maxFramesLimit) return false;
    try {
        const auto latency = studio_vocal_latency_for_rate(rate);
        auto audio = std::make_unique<AudioState>(rate, channels, maximumFrames, latency);
        if (!audio->hpf.setup) return false;
        for (uint32_t i = 0; i < parameters.size(); ++i) audio->schedule(i, strip->target(i), 0);
        strip->release();
        strip->audio = std::move(audio);
        strip->latency.store(latency, std::memory_order_relaxed);
        strip->tail.store(tailLength(rate) / rate, std::memory_order_relaxed);
        strip->resetRequested.store(false, std::memory_order_relaxed);
        return true;
    } catch (...) {
        return false;
    }
}

bool studio_vocal_register_preset(StudioVocalStrip *strip, uint32_t slot, uint32_t mask, const float *values) {
    if (!strip || !values || slot == 0 || slot > STUDIO_VOCAL_MAX_PRESETS || strip->audio) return false;
    auto &preset = strip->presets[slot];
    preset.mask = 0;
    for (uint32_t i = 0; i < parameters.size(); ++i) {
        if (!discrete(i) && (mask & (1u << i))) {
            preset.mask |= 1u << i;
            preset.values[i] = bounded(i, values[i]);
        }
    }
    return preset.mask != 0;
}

void studio_vocal_reclaim_nam(StudioVocalStrip *strip) {
    if (strip) delete strip->retired.exchange(nullptr, std::memory_order_acq_rel);
}

bool studio_vocal_load_nam(StudioVocalStrip *strip, uint32_t slot, const char *path, float referenceDBu,
                           float inputTrimDB, float outputTrimDB, char *error, size_t errorCapacity) {
    auto fail = [=](const char *message) {
        if (error && errorCapacity != 0) std::snprintf(error, errorCapacity, "%s", message);
        return false;
    };
    if (!strip || !strip->audio || slot == 0 || slot > STUDIO_VOCAL_MAX_PROFILES || !path || !*path) {
        return fail("The NAM slot or render format is unavailable.");
    }
    auto &audio = *strip->audio;
    try {
        auto nam = NAM::load(path, audio.rate, audio.channels, audio.maxFrames, referenceDBu, inputTrimDB, outputTrimDB);
        const auto modelLatency = nam->latencyFrames();
        const double modelTail = nam->tailSeconds();
        if (modelLatency > audio.latency || !std::isfinite(modelTail) || modelTail < 0 || modelTail > 60) {
            return fail("The NAM model exceeds the vocal strip's render bounds.");
        }
        auto model = std::make_unique<Model>(std::move(nam), slot, audio.latency - modelLatency);
        studio_vocal_reclaim_nam(strip);
        if (!strip->started.load(std::memory_order_relaxed) && strip->target(STUDIO_VOCAL_NAM_PROFILE) == slot) {
            // Hosts querying tail time immediately after allocation get the prepared route's length.
            strip->tail.store(tailLength(audio.rate, modelTail) / audio.rate, std::memory_order_relaxed);
        }
        delete strip->pending.exchange(model.release(), std::memory_order_acq_rel);
        if (error && errorCapacity != 0) error[0] = 0;
        return true;
    } catch (const std::exception &exception) {
        return fail(exception.what());
    } catch (...) {
        return fail("Could not prepare this NAM model.");
    }
}

uint32_t studio_vocal_latency_frames(const StudioVocalStrip *strip) {
    return strip ? strip->latency.load(std::memory_order_relaxed) : 0;
}

double studio_vocal_tail_time(const StudioVocalStrip *strip) {
    return strip ? strip->tail.load(std::memory_order_relaxed) : 0;
}

void studio_vocal_set_parameter(StudioVocalStrip *strip, uint32_t address, float value) {
    if (strip && address < parameters.size()) strip->set(address, bounded(address, value));
}

float studio_vocal_get_parameter(const StudioVocalStrip *strip, uint32_t address) {
    return strip && address < parameters.size() ? strip->target(address) : 0.0f;
}

void studio_vocal_request_reset(StudioVocalStrip *strip) {
    if (strip) strip->resetRequested.store(true, std::memory_order_relaxed);
}

void studio_vocal_schedule_parameter(StudioVocalStrip *strip, uint32_t address, float value, uint32_t duration) {
    if (!strip || address >= parameters.size()) return;
    value = bounded(address, value);
    strip->set(address, value);
    if (strip->audio) {
        strip->audio->schedule(address, value, discrete(address) ? 0 : duration);
    }
}

bool studio_vocal_process(StudioVocalStrip *strip, float *left, float *right, uint32_t frames) {
    return strip && strip->process(left, right, frames);
}

float studio_vocal_phase_correlation(const float *left, const float *right, uint32_t frames) {
    if (!left || !right || frames == 0) return 0;
    float l, r, product;
    vDSP_svesq(left, 1, &l, frames);
    vDSP_svesq(right, 1, &r, frames);
    vDSP_dotpr(left, 1, right, 1, &product, frames);
    const double norm = std::sqrt(static_cast<double>(l) * r);
    return std::isfinite(norm) && norm > 0 ? std::clamp(static_cast<float>(product / norm), -1.0f, 1.0f) : 0.0f;
}
