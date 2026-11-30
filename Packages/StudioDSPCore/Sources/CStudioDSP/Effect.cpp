#include "CStudioDSP.h"
#include "Convolution.hpp"

#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <limits>
#include <memory>
#include <new>

namespace {
using namespace studiohub;

constexpr size_t parameterCount = STUDIO_DSP_EFFECT_SIDE_SOLO + 1;
constexpr float silence = -std::numeric_limits<float>::infinity();
static_assert(std::atomic<float>::is_always_lock_free && std::atomic<bool>::is_always_lock_free);
static_assert(std::atomic<uint32_t>::is_always_lock_free && std::atomic<IRTransition>::is_always_lock_free);

using Meter = std::unique_ptr<StudioDSPMeter, decltype(&studio_dsp_meter_destroy)>;
}

struct StudioDSPEffect {
    std::array<std::atomic<float>, parameterCount> parameters{0, 0, 1, 0, 0, 0};
    std::atomic<bool> reset{false};
    std::atomic<bool> resetHold{false};
    std::atomic<float> shortTerm{silence};
    std::atomic<float> truePeak{silence};
    std::atomic<uint32_t> rate{0};
    std::array<std::atomic<uint32_t>, ProfileCount> tailFrames{};
    std::atomic<IRTransition> transition{};
    Meter meter{nullptr, studio_dsp_meter_destroy};
    std::unique_ptr<Convolution> convolution;
    size_t channels = 0;
};

StudioDSPEffect *studio_dsp_effect_create() { return new (std::nothrow) StudioDSPEffect; }
void studio_dsp_effect_destroy(StudioDSPEffect *effect) { delete effect; }

bool studio_dsp_effect_prepare(StudioDSPEffect *effect, uint32_t rate, size_t channels) {
    if (channels != 1 && channels != 2) {
        return false;
    }
    const auto layout = channels == 1 ? STUDIO_DSP_METER_MONO : STUDIO_DSP_METER_STEREO;
    Meter meter{studio_dsp_meter_create(rate, layout, 1), studio_dsp_meter_destroy};
    if (!meter) {
        return false;
    }
    std::unique_ptr<Convolution> convolution;
    try {
        convolution = std::make_unique<Convolution>(rate, channels);
    } catch (const std::bad_alloc &) {
        return false;
    }
    if (!convolution->isReady()) {
        return false;
    }
    for (uint32_t profile = Off; profile < ProfileCount; ++profile) {
        effect->tailFrames[profile].store(convolution->tailFrames(static_cast<IRProfile>(profile)),
                                          std::memory_order_relaxed);
    }
    effect->transition.store({}, std::memory_order_relaxed);
    effect->rate.store(rate, std::memory_order_release);
    effect->convolution = std::move(convolution);
    effect->meter = std::move(meter);
    effect->channels = channels;
    effect->shortTerm.store(silence, std::memory_order_relaxed);
    effect->truePeak.store(silence, std::memory_order_relaxed);
    return true;
}

void studio_dsp_effect_release(StudioDSPEffect *effect) {
    effect->rate.store(0, std::memory_order_release);
    effect->convolution.reset();
    effect->meter.reset();
    effect->shortTerm.store(silence, std::memory_order_relaxed);
    effect->truePeak.store(silence, std::memory_order_relaxed);
}

bool studio_dsp_effect_set_ir(StudioDSPEffect *effect, uint32_t profile, uint32_t responseRate,
                              const float *left, const float *right, size_t taps) {
    if (!effect->convolution || profile >= ProfileCount) {
        return false;
    }
    const auto ir = static_cast<IRProfile>(profile);
    try {
        if (!effect->convolution->setResponse(ir, responseRate, left, right, taps)) {
            return false;
        }
    } catch (const std::bad_alloc &) {
        return false;
    }
    effect->tailFrames[profile].store(effect->convolution->tailFrames(ir), std::memory_order_relaxed);
    return true;
}

double studio_dsp_effect_tail_time(const StudioDSPEffect *effect) {
    const auto rate = effect->rate.load(std::memory_order_acquire);
    if (rate == 0 || studio_dsp_effect_get_parameter(effect, STUDIO_DSP_EFFECT_BYPASS) != 0) {
        return 0;
    }
    const auto profile = static_cast<IRProfile>(studio_dsp_effect_get_parameter(effect, STUDIO_DSP_EFFECT_IR_PROFILE));
    const auto tail = [effect](uint32_t index) { return effect->tailFrames[index].load(std::memory_order_relaxed); };
    const auto transition = effect->transition.load(std::memory_order_relaxed);
    uint32_t frames = tail(profile);
    if (transition.active < ProfileCount && !effect->reset.load(std::memory_order_relaxed)) {
        const uint32_t remaining = transition.framesRemaining;
        const uint32_t fadeTail = Convolution::fadeFrames(rate) - 1;
        if (remaining != 0) {
            frames = std::max(frames, std::min(tail(transition.active), remaining - 1));
            if (transition.incoming != profile) {
                frames = std::max(frames, std::min(tail(transition.incoming), remaining + fadeTail));
            }
        } else if (transition.active != profile) {
            frames = std::max(frames, std::min(tail(transition.active), fadeTail));
        }
    }
    return static_cast<double>(frames) / rate;
}

void studio_dsp_effect_set_parameter(StudioDSPEffect *effect, uint64_t address, float value) {
    if (address < parameterCount && std::isfinite(value)) {
        const float maximum = address == STUDIO_DSP_EFFECT_IR_PROFILE ? ProfileCount - 1 : 1;
        effect->parameters[address].store(std::round(std::clamp(value, 0.0f, maximum)), std::memory_order_relaxed);
    }
}

float studio_dsp_effect_get_parameter(const StudioDSPEffect *effect, uint64_t address) {
    return address < parameterCount ? effect->parameters[address].load(std::memory_order_relaxed) : 0;
}

void studio_dsp_effect_request_reset(StudioDSPEffect *effect) {
    effect->reset.store(true, std::memory_order_relaxed);
}

void studio_dsp_effect_request_meter_reset(StudioDSPEffect *effect) {
    effect->resetHold.store(true, std::memory_order_relaxed);
    effect->truePeak.store(silence, std::memory_order_relaxed);
}

StudioDSPEffectLevels studio_dsp_effect_read_levels(const StudioDSPEffect *effect) {
    return {effect->shortTerm.load(std::memory_order_relaxed), effect->truePeak.load(std::memory_order_relaxed)};
}

bool studio_dsp_effect_process(StudioDSPEffect *effect, float *audio, size_t frames) {
    if (!effect->meter || frames == 0) {
        return false;
    }
    if (effect->reset.exchange(false, std::memory_order_relaxed)) {
        studio_dsp_meter_reset(effect->meter.get());
        effect->convolution->reset();
    }
    if (effect->resetHold.exchange(false, std::memory_order_relaxed)) {
        studio_dsp_meter_reset_hold(effect->meter.get());
    }

    const bool bypass = studio_dsp_effect_get_parameter(effect, STUDIO_DSP_EFFECT_BYPASS) != 0;
    const bool mono = studio_dsp_effect_get_parameter(effect, STUDIO_DSP_EFFECT_MONO) != 0;
    const bool sideSolo = studio_dsp_effect_get_parameter(effect, STUDIO_DSP_EFFECT_SIDE_SOLO) != 0;
    const auto profile = static_cast<IRProfile>(studio_dsp_effect_get_parameter(effect, STUDIO_DSP_EFFECT_IR_PROFILE));
    effect->convolution->select(profile);
    bool hasOutput = false;
    for (size_t frame = 0; frame < frames; ++frame) {
        float *samples = audio + effect->channels * frame;
        StereoFrame dry{};
        for (size_t channel = 0; channel < effect->channels; ++channel) {
            dry[channel] = std::isfinite(samples[channel]) ? samples[channel] : 0;
        }
        StereoFrame audition = dry;
        if (sideSolo) {
            const float side = effect->channels == 2 ? 0.5f * dry[0] - 0.5f * dry[1] : 0;
            audition = {side, side};
        } else if (mono && effect->channels == 2) {
            const float mid = 0.5f * dry[0] + 0.5f * dry[1];
            audition = {mid, mid};
        }
        auto processed = effect->convolution->process(audition);
        if ((mono || sideSolo) && effect->channels == 2) {
            processed[0] = 0.5f * processed[0] + 0.5f * processed[1];
            processed[1] = processed[0];
        }
        const auto &output = bypass ? dry : processed;
        for (size_t channel = 0; channel < effect->channels; ++channel) {
            samples[channel] = output[channel];
            hasOutput |= output[channel] != 0;
        }
    }

    effect->transition.store(effect->convolution->transition(), std::memory_order_relaxed);
    studio_dsp_meter_process(effect->meter.get(), audio, frames);
    effect->shortTerm.store(static_cast<float>(studio_dsp_meter_read_loudness(effect->meter.get()).short_term_lufs),
                            std::memory_order_relaxed);
    effect->truePeak.store(static_cast<float>(studio_dsp_meter_read_true_peak(effect->meter.get(), false)),
                           std::memory_order_relaxed);
    return hasOutput;
}
