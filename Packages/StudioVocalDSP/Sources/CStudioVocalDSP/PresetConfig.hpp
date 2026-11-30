#pragma once

#include <array>
#include <string>

template <class T> struct PresetStage {
    bool enabled = false;
    T settings{};
};

struct PresetEQBand { double frequency, gain, q; };
struct PresetDetector { double threshold, ratio, attack, release; };
struct PresetCompressor { PresetDetector detector; double knee, makeup, slowRelease; };
struct PresetReduction { PresetDetector detector; double maximum; };
struct PresetDynamicEQ { PresetReduction reduction; double frequency, q; };
struct PresetDeesser { PresetReduction reduction; double low, high; };
struct PresetMultiband { std::array<double, 2> frequencies; std::array<PresetCompressor, 3> bands; };
enum class PresetSaturationMode { softClip, nam, s4d };
struct PresetSaturation { PresetSaturationMode mode; std::string model; double drive, wet; };
struct PresetTransient { double attackDB, sustainDB, attackMS, releaseMS; };
struct PresetImager { double width, sideHPF; };
struct PresetReverb { double predelay, decay, damping, wet; };
struct PresetDelay { double time, feedback, low, high, wet; };

struct StudioVocalPreset {
    std::string id, name, scope;
    double inputGain, outputGain, targetLUFS;
    PresetStage<std::array<PresetEQBand, 6>> eq;
    PresetStage<PresetDynamicEQ> dynamicEQ;
    PresetStage<std::array<PresetDeesser, 2>> deesser;
    PresetStage<PresetMultiband> multiband;
    PresetStage<PresetSaturation> saturation;
    PresetStage<PresetCompressor> opto;
    PresetStage<PresetTransient> transient;
    PresetStage<PresetImager> imager;
    PresetStage<PresetReverb> reverb;
    PresetStage<PresetDelay> delay;
};

bool validPresetRate(const StudioVocalPreset &preset, double rate) noexcept;
