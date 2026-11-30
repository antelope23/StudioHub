#include "StudioVocalPreset.h"
#include "PresetConfig.hpp"
#include "StrictJSON.hpp"

#include <algorithm>
#include <memory>
#include <string_view>

namespace {
using namespace studio::vocal;

bool validID(std::string_view id) {
    const auto alphanumeric = [](char c) { return (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9'); };
    return !id.empty() && id.size() <= 64 && id != "state" && alphanumeric(id.front()) &&
        std::all_of(id.begin() + 1, id.end(), [&](char c) { return alphanumeric(c) || c == '-' || c == '_'; });
}

bool containsText(std::string_view name) {
    while (!name.empty()) {
        // JSON already validated UTF-8. Match Unicode whitespace used by the producer's strip().
        const unsigned char first = name.front();
        uint32_t scalar = first;
        const size_t bytes = first < 0x80 ? 1 : (first < 0xe0 ? 2 : (first < 0xf0 ? 3 : 4));
        if (bytes > 1) {
            scalar &= 0xffu >> (bytes + 1);
            for (size_t i = 1; i < bytes; ++i) scalar = (scalar << 6) | (name[i] & 63);
        }
        if (!(scalar == 32 || (scalar >= 9 && scalar <= 13) || (scalar >= 28 && scalar <= 31)
              || scalar == 133 || scalar == 160 || scalar == 0x1680 || (scalar >= 0x2000 && scalar <= 0x200a)
              || scalar == 0x2028 || scalar == 0x2029 || scalar == 0x202f || scalar == 0x205f || scalar == 0x3000)) {
            return true;
        }
        name.remove_prefix(bytes);
    }
    return false;
}

double ranged(double value, const char *key, double minimum, double maximum) {
    if (!std::isfinite(value) || value < minimum || value > maximum) {
        throw std::invalid_argument(std::string("Value out of range: ") + key);
    }
    return value;
}

double range(const JSON &j, const char *key, double minimum, double maximum) {
    return ranged(number(j, key), key, minimum, maximum);
}

double exact(const JSON &j, const char *key, double value) { return range(j, key, value, value); }
double frequency(const JSON &j, const char *key) { return range(j, key, 20, 20'000); }
double gain(const JSON &j, const char *key) { return range(j, key, -24, 24); }
double attack(const JSON &j) { return range(j, "attack_ms", 0.1, 1000); }
double release(const JSON &j) { return range(j, "release_ms", 1, 5000); }
double wet(const JSON &j) { return range(j, "wet", 0, 1); }
bool enabled(const JSON &j) { return j.at("enabled").get<bool>(); }

PresetDetector detector(const JSON &j) {
    return {range(j, "threshold_dbfs", -80, 0), range(j, "ratio", 1, 20), attack(j), release(j)};
}

PresetCompressor compressor(const JSON &j, bool opto) {
    const auto control = detector(j);
    const double slow = opto ? range(j, "slow_release_ms", control.release, 5000) : control.release;
    return {control, range(j, "knee_db", 0, 24), gain(j, "makeup_db"), slow};
}

PresetReduction reduction(const JSON &j) { return {detector(j), range(j, "max_reduction_db", 0, 24)}; }

StudioVocalPreset decode(const JSON &json) {
    requireFields(json, {"schema_version", "id", "name", "scope", "input_gain_db", "output_gain_db", "eq",
                         "dynamic_eq", "deesser", "multiband_compressor", "saturation", "opto_compressor",
                         "transient_shaper", "ms_imager", "reverb", "delay", "target_lufs"});
    const auto &version = json.at("schema_version");
    if (!version.is_number_integer() || version != 1) throw std::invalid_argument("Unsupported preset schema version.");
    StudioVocalPreset preset{};
    preset.id = json.at("id").get<std::string>();
    preset.name = json.at("name").get<std::string>();
    preset.scope = json.at("scope").get<std::string>();
    if (!validID(preset.id) || !containsText(preset.name) || preset.name.find('\0') != std::string::npos ||
        (preset.scope != "vocal" && preset.scope != "mix")) throw std::invalid_argument("Invalid preset id, name or scope.");
    preset.inputGain = gain(json, "input_gain_db");
    preset.outputGain = gain(json, "output_gain_db");
    preset.targetLUFS = range(json, "target_lufs", -70, 0);

    const auto &eq = json.at("eq");
    requireFields(eq, {"enabled", "bands"});
    preset.eq.enabled = enabled(eq);
    const auto &eqBands = requireArray(eq.at("bands"), preset.eq.settings.size());
    constexpr std::array eqTypes{"low_shelf", "peaking", "peaking", "peaking", "peaking", "high_shelf"};
    for (size_t i = 0; i < eqBands.size(); ++i) {
        const auto &band = eqBands.at(i);
        requireFields(band, {"type", "frequency_hz", "gain_db", "q"});
        if (band.at("type") != eqTypes[i]) throw std::invalid_argument("Preset EQ bands are out of order.");
        preset.eq.settings[i] = {frequency(band, "frequency_hz"), gain(band, "gain_db"), range(band, "q", 0.1, 18)};
    }

    const auto &dynamic = json.at("dynamic_eq");
    requireFields(dynamic, {"enabled", "frequency_hz", "q", "threshold_dbfs", "ratio", "max_reduction_db", "attack_ms", "release_ms"});
    preset.dynamicEQ = {enabled(dynamic), {reduction(dynamic), exact(dynamic, "frequency_hz", 3500), range(dynamic, "q", 0.1, 18)}};

    const auto &deesser = json.at("deesser");
    requireFields(deesser, {"enabled", "stages"});
    preset.deesser.enabled = enabled(deesser);
    const auto &stages = requireArray(deesser.at("stages"), 2);
    for (size_t i = 0; i < stages.size(); ++i) {
        const auto &stage = stages.at(i);
        requireFields(stage, {"band_low_hz", "band_high_hz", "threshold_dbfs", "ratio", "max_reduction_db", "attack_ms", "release_ms"});
        preset.deesser.settings[i] = {reduction(stage), exact(stage, "band_low_hz", i == 0 ? 4000 : 8000),
                                     exact(stage, "band_high_hz", i == 0 ? 6000 : 11000)};
    }

    const auto &multiband = json.at("multiband_compressor");
    requireFields(multiband, {"enabled", "crossover_hz", "bands"});
    preset.multiband.enabled = enabled(multiband);
    const auto &crossover = requireArray(multiband.at("crossover_hz"), 2);
    for (size_t i = 0; i < crossover.size(); ++i) {
        const auto &value = crossover.at(i);
        if (!value.is_number()) throw std::invalid_argument("Crossover frequencies must be numbers.");
        preset.multiband.settings.frequencies[i] = ranged(value.get<double>(), "crossover_hz", 20, 20'000);
    }
    const auto &[low, high] = preset.multiband.settings.frequencies;
    if (low >= high) throw std::invalid_argument("Crossover frequencies must strictly increase.");
    const auto &compressors = requireArray(multiband.at("bands"), 3);
    for (size_t i = 0; i < compressors.size(); ++i) {
        const auto &band = compressors.at(i);
        requireFields(band, {"threshold_dbfs", "ratio", "knee_db", "attack_ms", "release_ms", "makeup_db"});
        preset.multiband.settings.bands[i] = compressor(band, false);
    }

    const auto &saturation = json.at("saturation");
    requireFields(saturation, {"enabled", "mode", "model_id", "drive_db", "wet"});
    const auto &mode = saturation.at("mode");
    const auto &model = saturation.at("model_id");
    PresetSaturationMode choice;
    std::string modelID;
    if (mode == "soft_clip" && model.is_null()) choice = PresetSaturationMode::softClip;
    else if (mode == "nam_a2" || mode == "rtneural_s4d") {
        choice = mode == "nam_a2" ? PresetSaturationMode::nam : PresetSaturationMode::s4d;
        modelID = model.get<std::string>();
        if (modelID.empty() || modelID == "." || modelID == ".." ||
            modelID.find_first_of("/\\") != std::string::npos || modelID.find('\0') != std::string::npos) {
            throw std::invalid_argument("Invalid saturation model id.");
        }
    } else throw std::invalid_argument("Invalid saturation mode or model id.");
    preset.saturation = {enabled(saturation), {choice, std::move(modelID), range(saturation, "drive_db", 0, 24), wet(saturation)}};

    const auto &opto = json.at("opto_compressor");
    requireFields(opto, {"enabled", "threshold_dbfs", "ratio", "knee_db", "attack_ms", "release_ms", "slow_release_ms", "makeup_db"});
    preset.opto = {enabled(opto), compressor(opto, true)};

    const auto &transient = json.at("transient_shaper");
    requireFields(transient, {"enabled", "attack_db", "sustain_db", "attack_ms", "release_ms"});
    preset.transient = {enabled(transient), {range(transient, "attack_db", -12, 12), range(transient, "sustain_db", -12, 12),
                                          attack(transient), release(transient)}};

    const auto &imager = json.at("ms_imager");
    requireFields(imager, {"enabled", "width", "side_hpf_hz"});
    preset.imager = {enabled(imager), {range(imager, "width", 0, 2), exact(imager, "side_hpf_hz", 220)}};

    const auto &reverb = json.at("reverb");
    requireFields(reverb, {"enabled", "pre_delay_ms", "decay_s", "damping_hz", "wet"});
    preset.reverb = {enabled(reverb), {range(reverb, "pre_delay_ms", 0, 250), range(reverb, "decay_s", 0.1, 12),
                                     frequency(reverb, "damping_hz"), wet(reverb)}};

    const auto &delay = json.at("delay");
    requireFields(delay, {"enabled", "time_ms", "feedback", "low_cut_hz", "high_cut_hz", "wet"});
    preset.delay = {enabled(delay), {range(delay, "time_ms", 1, 2000), range(delay, "feedback", 0, 0.95),
                                   frequency(delay, "low_cut_hz"), frequency(delay, "high_cut_hz"), wet(delay)}};
    if (preset.delay.settings.low >= preset.delay.settings.high) throw std::invalid_argument("Delay cuts must strictly increase.");
    return preset;
}
}

bool validPresetRate(const StudioVocalPreset &preset, double rate) noexcept {
    const double nyquist = rate * 0.5;
    return rate > 22'000 && rate <= 384'000 && std::trunc(rate) == rate &&
        std::all_of(preset.eq.settings.begin(), preset.eq.settings.end(), [&](auto band) { return band.frequency < nyquist; }) &&
        preset.multiband.settings.frequencies.back() < nyquist && preset.reverb.settings.damping < nyquist &&
        preset.delay.settings.high < nyquist;
}

StudioVocalPreset *studio_vocal_preset_open(const char *path, double rate, char *error, size_t capacity) {
    try {
        if (!path) throw std::invalid_argument("Provide a preset JSON path.");
        auto preset = std::make_unique<StudioVocalPreset>(decode(studio::vocal::strictJSON(path, 64 * 1024)));
        if (!validPresetRate(*preset, rate)) throw std::invalid_argument("All preset frequencies must be below Nyquist.");
        return preset.release();
    } catch (const std::exception &e) {
        studio::vocal::setError(error, capacity, e.what());
        return nullptr;
    }
}

void studio_vocal_preset_destroy(StudioVocalPreset *preset) { delete preset; }
const char *studio_vocal_preset_id(const StudioVocalPreset *preset) { return preset ? preset->id.c_str() : nullptr; }
const char *studio_vocal_preset_name(const StudioVocalPreset *preset) { return preset ? preset->name.c_str() : nullptr; }
const char *studio_vocal_preset_scope(const StudioVocalPreset *preset) { return preset ? preset->scope.c_str() : nullptr; }
