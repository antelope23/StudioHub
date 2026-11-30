#include "Opto.hpp"

#include <algorithm>
#include <cmath>
#include <vector>

namespace studio::vocal {
namespace {

constexpr double controlRateHz = 1000.0;
constexpr double smoothingSeconds = 0.0015;
constexpr float cellScale = 0.5f;
constexpr float outputGateBias = 8.0f;
constexpr float maximumPeak = 4.0f;
constexpr float maximumReductionDB = 32.0f;

float updateLogit(float seconds) noexcept
{
    const float update = -std::expm1(-1.0f / (static_cast<float>(controlRateHz) * seconds));
    return std::log(update / (1.0f - update));
}

float normalizedReduction(float peak, float amount) noexcept
{
    const float thresholdPosition = 1.0f - amount;
    const float thresholdDB = -38.0f + 54.0f * thresholdPosition * thresholdPosition;
    const float excessDB = 20.0f * std::log10(std::max(peak, 1.0e-6f)) - thresholdDB;

    constexpr float halfKneeDB = 3.0f;
    const float kneePosition = std::max(0.0f, excessDB + halfKneeDB);
    const float kneeDB = excessDB > halfKneeDB
        ? excessDB
        : (kneePosition * kneePosition) / (4.0f * halfKneeDB);
    constexpr float compressionSlope = 2.0f / 3.0f;
    return std::min(1.0f, kneeDB * compressionSlope / maximumReductionDB);
}

float unitInterval(float value) noexcept
{
    return std::isfinite(value) ? std::clamp(value, 0.0f, 1.0f) : 0.0f;
}

} // namespace

Opto::Opto()
{
    // The LSTM gates are calibrated against an optical envelope in dB. With
    // opposite input/forget logits, the cell follows a one-pole recurrence.
    constexpr std::array<float, cellCount> attackSeconds { 0.009f, 0.009f, 0.240f };
    constexpr std::array<float, cellCount> releaseSeconds { 0.033f, 0.550f, 1.700f };
    constexpr int gateWidth = 4 * cellCount;
    std::vector<std::vector<float>> kernel(featureCount, std::vector<float>(gateWidth));
    std::vector<std::vector<float>> recurrent(cellCount, std::vector<float>(gateWidth));
    std::vector<float> bias(gateWidth);

    // RTNeural expects input, forget, candidate, and output gate blocks.
    for (int cell = 0; cell < cellCount; ++cell) {
        const float release = updateLogit(releaseSeconds[cell]);
        const float attackOffset = updateLogit(attackSeconds[cell]) - release;
        kernel[1 + cell][cell] = attackOffset;
        kernel[1 + cell][cellCount + cell] = -attackOffset;
        kernel[0][2 * cellCount + cell] = 1.0f;
        bias[cell] = release;
        bias[cellCount + cell] = -release;
        bias[3 * cellCount + cell] = outputGateBias;
    }

    // Strong, sustained light exposure makes the slow memory retain longer.
    constexpr float exposureCoupling = 2.0f / cellScale;
    recurrent[exposure][slow] = -exposureCoupling;
    recurrent[exposure][cellCount + slow] = exposureCoupling;

    lstm_.setWVals(kernel);
    lstm_.setUVals(recurrent);
    lstm_.setBVals(bias);
    outputGate_ = StudioHubRTNeural::DefaultMathsProvider::sigmoid(outputGateBias);
}

void Opto::prepare(double sampleRate) noexcept
{
    sampleRate_ = std::isfinite(sampleRate) && sampleRate >= controlRateHz ? sampleRate : 48000.0;
    gainSmoothing_ = static_cast<float>(-std::expm1(-1.0 / (sampleRate_ * smoothingSeconds)));
    reset();
}

void Opto::reset() noexcept
{
    lstm_.reset();
    cells_.fill(0.0f);
    controlPhase_ = 0.0;
    windowPeak_ = 0.0f;
    wetGain_ = 1.0f;
    targetWetGain_ = 1.0f;
}

float Opto::gain(float absolutePeak, float peakReduction, float makeupDB, float mix) noexcept
{
    if (absolutePeak > windowPeak_)
        windowPeak_ = std::min(absolutePeak, maximumPeak);

    // A fractional phase accumulator keeps the network at 1 kHz, including
    // at host rates such as 44.1 kHz. Update the gain without buffering audio.
    controlPhase_ += controlRateHz;
    if (controlPhase_ >= sampleRate_) {
        controlPhase_ -= sampleRate_;
        updateWetGain(peakReduction, makeupDB);
        windowPeak_ = 0.0f;
    }

    wetGain_ += gainSmoothing_ * (targetWetGain_ - wetGain_);
    return std::lerp(1.0f, wetGain_, unitInterval(mix));
}

void Opto::updateWetGain(float peakReduction, float makeupDB) noexcept
{
    const float demand = normalizedReduction(windowPeak_, unitInterval(peakReduction));
    constexpr float silenceFloor = 1.0e-6f;
    if (demand > 0.0f || std::max({ cells_[fast], cells_[slow], cells_[exposure] }) > silenceFloor) {
        // Warp the drive into the LSTM candidate activation and select the
        // attack or release gate from each cell's current attenuation.
        float features[featureCount] { std::atanh(cellScale * demand) };
        for (int cell = 0; cell < cellCount; ++cell)
            features[1 + cell] = demand > cells_[cell] ? 1.0f : 0.0f;

        lstm_.forward(features);
        for (int cell = 0; cell < cellCount; ++cell)
            cells_[cell] = std::atanh(lstm_.outs[cell] / outputGate_) / cellScale;
    } else {
        lstm_.reset();
        cells_.fill(0.0f);
    }

    constexpr float maximumSlowWeight = 0.48f;
    const float slowWeight = maximumSlowWeight * std::min(1.0f, 2.5f * cells_[exposure]);
    const float reductionDB = maximumReductionDB * std::lerp(cells_[fast], cells_[slow], slowWeight);
    const float makeup = std::isfinite(makeupDB) ? std::clamp(makeupDB, -60.0f, 60.0f) : 0.0f;
    targetWetGain_ = std::pow(10.0f, 0.05f * (makeup - reductionDB));
}

} // namespace studio::vocal
