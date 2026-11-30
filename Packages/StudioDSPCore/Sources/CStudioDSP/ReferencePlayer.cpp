#include "CStudioDSP.h"
#include "ReferencePlayer.hpp"

#include <algorithm>
#include <cmath>
#include <limits>
#include <new>

namespace {
constexpr size_t maximumReferenceSamples = 64 * 1024 * 1024;
constexpr float minimumMatchLUFS = -70;
constexpr float maximumMatchDB = 12;
}

StudioDSPReference *studio_dsp_reference_create(size_t capacity, size_t channels, double hop,
                                               const float *loudness, size_t pointCount) {
    if ((channels != 1 && channels != 2) || capacity == 0 || capacity > maximumReferenceSamples / channels
        || !std::isfinite(hop) || hop <= 0 || !loudness || pointCount == 0
        || pointCount > maximumReferenceSamples) {
        return nullptr;
    }
    try {
        return new StudioDSPReference{
            capacity, channels, hop, std::make_unique_for_overwrite<float[]>(capacity * channels),
            std::vector<float>(loudness, loudness + pointCount),
        };
    } catch (const std::bad_alloc &) {
        return nullptr;
    }
}

float *studio_dsp_reference_samples(StudioDSPReference *reference) { return reference->pcm.get(); }
void studio_dsp_reference_destroy(StudioDSPReference *reference) { delete reference; }

bool studio_dsp_reference_analyze_mono(StudioDSPReference *reference, uint32_t rate, size_t frames) {
    if (reference->channels != 1 || frames == 0 || frames > reference->capacity) {
        return false;
    }
    std::unique_ptr<StudioDSPMeter, decltype(&studio_dsp_meter_destroy)> meter{
        studio_dsp_meter_create(rate, STUDIO_DSP_METER_MONO, 1), studio_dsp_meter_destroy,
    };
    if (!meter) {
        return false;
    }
    const size_t hop = rate / 10;
    try {
        std::vector<float> points;
        points.reserve((frames - 1) / hop + 1);
        points.push_back(-std::numeric_limits<float>::infinity());
        for (size_t position = hop; position < frames; position += hop) {
            studio_dsp_meter_process_loudness(meter.get(), reference->pcm.get() + position - hop, hop);
            points.push_back(static_cast<float>(studio_dsp_meter_read_short_term_loudness(meter.get())));
        }
        reference->loudness = std::move(points);
        reference->analysisHop = static_cast<double>(hop);
        return true;
    } catch (const std::bad_alloc &) {
        return false;
    }
}

namespace studiohub {

ReferencePlayer::ReferencePlayer(uint32_t rate, size_t channels)
    : channels_(channels), fadeFrames_((rate + 100) / 200), gainHop_(rate / 100),
      gainSmoothing_(static_cast<float>(-std::expm1(-1.0 / (0.04 * rate)))),
      mixLUFS_(-std::numeric_limits<float>::infinity()) {}

bool ReferencePlayer::publish(StudioDSPReference *reference, size_t frames) {
    if (reference && (frames == 0 || frames > reference->capacity)) {
        return false;
    }
    // Replace an unconsumed publication first, so the renderer only sees the latest
    // selection. The active slot remains immutable until the renderer releases it.
    for (const State writable : {State::Ready, State::Available}) {
        for (auto &slot : slots_) {
            State expected = writable;
            if (slot.state.compare_exchange_strong(expected, State::Writing, std::memory_order_acq_rel)) {
                if (reference) {
                    reference->frames = frames;
                }
                slot.reference.reset(reference);
                slot.state.store(State::Ready, std::memory_order_release);
                return true;
            }
        }
    }
    return false;
}

void ReferencePlayer::reset() {
    cursor_ = wetFrames_ = untilGainUpdate_ = 0;
    gain_ = targetGain_ = 1;
    mixLUFS_ = -std::numeric_limits<float>::infinity();
}

void ReferencePlayer::startBlock(bool audition, bool match, bool forceMix) {
    enabled_ = audition;
    if (match_ != match) {
        untilGainUpdate_ = 0;
        match_ = match;
    }
    forceMix_ = forceMix;
    for (const auto &slot : slots_) {
        switching_ |= slot.state.load(std::memory_order_acquire) == State::Ready;
    }
    if (forceMix_) {
        wetFrames_ = 0;
    }
    if (switching_ && wetFrames_ == 0) {
        takePending();
    }
}

void ReferencePlayer::setMixLoudness(float lufs) {
    mixLUFS_ = lufs;
    untilGainUpdate_ = 0;
}

void ReferencePlayer::takePending() {
    if (activeSlot_ >= 0) {
        slots_[activeSlot_].state.store(State::Available, std::memory_order_release);
        activeSlot_ = -1;
    }
    for (size_t i = 0; i < slots_.size(); ++i) {
        State expected = State::Ready;
        if (slots_[i].state.compare_exchange_strong(expected, State::Reading, std::memory_order_acquire)) {
            activeSlot_ = static_cast<int>(i);
            break;
        }
    }
    switching_ = false;
    cursor_ = untilGainUpdate_ = 0;
    gain_ = targetGain_ = 1;
}

float ReferencePlayer::matchGain(const StudioDSPReference &reference) const {
    if (!match_ || !std::isfinite(mixLUFS_) || mixLUFS_ < minimumMatchLUFS) {
        return 1;
    }
    const auto &points = reference.loudness;
    const double position = std::min(cursor_ / reference.analysisHop, static_cast<double>(points.size() - 1));
    const auto lower = static_cast<size_t>(position);
    float lufs = points[lower];
    if (!std::isfinite(lufs) || lufs < minimumMatchLUFS) {
        return 1;
    }
    if (lower + 1 < points.size() && std::isfinite(points[lower + 1]) && points[lower + 1] >= minimumMatchLUFS) {
        lufs = std::lerp(lufs, points[lower + 1], static_cast<float>(position - lower));
    }
    if (reference.channels == 1 && channels_ == 2) {
        lufs += 3.0103f; // Identical mono samples in two equally weighted BS.1770 channels.
    }
    const float correction = std::clamp(mixLUFS_ - lufs, -maximumMatchDB, maximumMatchDB);
    return std::pow(10.0f, correction / 20);
}

StereoFrame ReferencePlayer::process(StereoFrame mix) {
    if (forceMix_ || activeSlot_ < 0) {
        return mix;
    }
    const auto *reference = slots_[activeSlot_].reference.get();
    if (!reference) {
        return mix;
    }

    const bool audition = enabled_ && !switching_;
    if (audition && wetFrames_ < fadeFrames_) {
        ++wetFrames_;
    } else if (!audition && wetFrames_ != 0) {
        --wetFrames_;
    }
    if (wetFrames_ == 0) {
        if (switching_) {
            takePending();
        }
        return mix;
    }

    if (untilGainUpdate_ == 0) {
        targetGain_ = matchGain(*reference);
        untilGainUpdate_ = gainHop_;
        if (audition && wetFrames_ == 1) {
            gain_ = targetGain_;
        }
    }
    --untilGainUpdate_;
    gain_ += gainSmoothing_ * (targetGain_ - gain_);

    const float *sample = reference->pcm.get() + cursor_ * reference->channels;
    const float left = std::isfinite(sample[0]) ? sample[0] : 0;
    const float rawRight = sample[reference->channels - 1];
    const float right = std::isfinite(rawRight) ? rawRight : 0;
    const float fade = static_cast<float>(wetFrames_) / static_cast<float>(fadeFrames_);
    mix[0] = std::lerp(mix[0], (channels_ == 1 ? 0.5f * left + 0.5f * right : left) * gain_, fade);
    if (channels_ == 2) {
        mix[1] = std::lerp(mix[1], right * gain_, fade);
    }
    if (++cursor_ == reference->frames) {
        cursor_ = 0;
    }
    return mix;
}

}  // namespace studiohub
