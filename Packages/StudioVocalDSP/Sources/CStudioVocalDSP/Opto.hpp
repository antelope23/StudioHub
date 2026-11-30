#pragma once

#include <array>

#define RTNEURAL_NAMESPACE StudioHubRTNeural
#define RTNEURAL_DEFAULT_ALIGNMENT 16
#include "Vendor/RTNeural/config.h"
#include "Vendor/RTNeural/lstm/lstm.h"
#include "Vendor/RTNeural/lstm/lstm.tpp"
#undef RTNEURAL_DEFAULT_ALIGNMENT
#undef RTNEURAL_NAMESPACE

namespace studio::vocal {

class Opto {
public:
    Opto();
    void prepare(double sampleRate) noexcept;
    void reset() noexcept;

    // Use the maximum absolute channel sample for stereo-linked attenuation.
    // Peak reduction and mix are normalized to [0, 1]. Makeup gain is in dB.
    float gain(float absolutePeak, float peakReduction, float makeupDB, float mix) noexcept;

private:
    enum Cell { fast, slow, exposure, cellCount };
    static constexpr int featureCount = 1 + cellCount;
    using LSTM = StudioHubRTNeural::LSTMLayerT<float, featureCount, cellCount>;

    void updateWetGain(float peakReduction, float makeupDB) noexcept;

    LSTM lstm_;
    std::array<float, cellCount> cells_ {};
    double sampleRate_ = 48000.0;
    double controlPhase_ = 0.0;
    float windowPeak_ = 0.0f;
    float outputGate_ = 1.0f;
    float gainSmoothing_ = 1.0f;
    float wetGain_ = 1.0f;
    float targetWetGain_ = 1.0f;
};

} // namespace studio::vocal
