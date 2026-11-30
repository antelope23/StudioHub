#include "CStudioDSP.h"

#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <limits>
#include <memory>
#include <new>

namespace {
constexpr size_t parameterCount = STUDIO_DSP_EFFECT_SIDE_SOLO + 1;
constexpr float silence = -std::numeric_limits<float>::infinity();
static_assert(std::atomic<float>::is_always_lock_free && std::atomic<bool>::is_always_lock_free);

using Meter = std::unique_ptr<StudioDSPMeter, decltype(&studio_dsp_meter_destroy)>;
}

struct StudioDSPEffect {
    std::array<std::atomic<float>, parameterCount> parameters{0, 0, 1, 0, 0, 0};
    std::atomic<bool> reset{false};
    std::atomic<bool> resetHold{false};
    std::atomic<float> shortTerm{silence};
    std::atomic<float> truePeak{silence};
    Meter meter{nullptr, studio_dsp_meter_destroy};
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
    effect->meter = std::move(meter);
    effect->channels = channels;
    effect->shortTerm.store(silence, std::memory_order_relaxed);
    effect->truePeak.store(silence, std::memory_order_relaxed);
    return true;
}

void studio_dsp_effect_release(StudioDSPEffect *effect) {
    effect->meter.reset();
    effect->shortTerm.store(silence, std::memory_order_relaxed);
    effect->truePeak.store(silence, std::memory_order_relaxed);
}

void studio_dsp_effect_set_parameter(StudioDSPEffect *effect, uint64_t address, float value) {
    if (address < parameterCount && std::isfinite(value)) {
        const float maximum = address == STUDIO_DSP_EFFECT_IR_PROFILE ? 5 : 1;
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
    }
    if (effect->resetHold.exchange(false, std::memory_order_relaxed)) {
        studio_dsp_meter_reset_hold(effect->meter.get());
    }

    const bool bypass = studio_dsp_effect_get_parameter(effect, STUDIO_DSP_EFFECT_BYPASS) != 0;
    const bool mono = studio_dsp_effect_get_parameter(effect, STUDIO_DSP_EFFECT_MONO) != 0;
    const bool sideSolo = studio_dsp_effect_get_parameter(effect, STUDIO_DSP_EFFECT_SIDE_SOLO) != 0;
    bool hasOutput = false;
    for (size_t frame = 0; frame < frames; ++frame) {
        float *samples = audio + effect->channels * frame;
        for (size_t channel = 0; channel < effect->channels; ++channel) {
            if (!std::isfinite(samples[channel])) {
                samples[channel] = 0;
            }
        }
        if (!bypass && sideSolo) {
            const float side = effect->channels == 2 ? 0.5f * samples[0] - 0.5f * samples[1] : 0;
            std::fill_n(samples, effect->channels, side);
        } else if (!bypass && mono && effect->channels == 2) {
            samples[0] = samples[1] = 0.5f * samples[0] + 0.5f * samples[1];
        }
        for (size_t channel = 0; channel < effect->channels; ++channel) {
            hasOutput |= samples[channel] != 0;
        }
    }

    studio_dsp_meter_process(effect->meter.get(), audio, frames);
    effect->shortTerm.store(static_cast<float>(studio_dsp_meter_read_loudness(effect->meter.get()).short_term_lufs),
                            std::memory_order_relaxed);
    effect->truePeak.store(static_cast<float>(studio_dsp_meter_read_true_peak(effect->meter.get(), false)),
                           std::memory_order_relaxed);
    return hasOutput;
}
