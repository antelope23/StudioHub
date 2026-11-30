#include "PresetModels.hpp"
#include "StrictJSON.hpp"
#include "StudioVocalPreset.h"
#define RTNEURAL_NAMESPACE StudioHubRTNeural
#include "Vendor/RTNeural/maths/maths_stl.h"
#undef RTNEURAL_NAMESPACE

#include <CommonCrypto/CommonDigest.h>
#include <algorithm>
#include <numbers>
#include <string_view>

namespace studio::vocal {
namespace {

using Path = std::filesystem::path;

bool pathComponent(std::string_view name) {
    return !name.empty() && name != "." && name != ".." && name.find_first_of("/\\") == std::string_view::npos
        && name.find('\0') == std::string_view::npos;
}

std::string sha256(const std::string &bytes) {
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(bytes.data(), static_cast<CC_LONG>(bytes.size()), digest);
    constexpr auto *hex = "0123456789abcdef";
    std::string result;
    result.reserve(sizeof(digest) * 2);
    for (auto byte : digest) {
        result += hex[byte >> 4];
        result += hex[byte & 15];
    }
    return result;
}

std::unique_ptr<S4D> decodeS4D(const std::string &bytes, double rate) {
    const auto json = strictJSONText(bytes);
    requireFields(json, {"format", "log_dt", "direct", "activation", "modes"});
    if (json.at("format") != "s4d-kernel-v1" || (json.at("activation") != "linear" && json.at("activation") != "tanh")) {
        throw std::invalid_argument("Expected an s4d-kernel-v1 export with linear or tanh output.");
    }
    const double step = std::exp(number(json, "log_dt"));
    const double direct = number(json, "direct");
    const auto &weights = json.at("modes");
    if (!weights.is_array() || weights.empty() || weights.size() > 64 || !(step > 0 && step <= 1) || std::abs(direct) > 64) {
        throw std::invalid_argument("S4D weights exceed the supported real-time dimensions or range.");
    }
    std::vector<S4D::Mode> modes;
    modes.reserve(weights.size());
    double tail = 0;
    for (const auto &weight : weights) {
        requireFields(weight, {"log_a_real", "a_imag", "c_real", "c_imag"});
        const S4D::Complex a{-std::exp(number(weight, "log_a_real")), number(weight, "a_imag")};
        const S4D::Complex c{number(weight, "c_real"), number(weight, "c_imag")};
        const double logMagnitude = step * a.real();
        const double modeTail = -std::log(1000.0) / (logMagnitude * rate);
        if (!(logMagnitude >= -64 && logMagnitude < 0 && modeTail <= 12) || std::abs(c) > 64 ||
            std::abs(step * a.imag()) > std::numbers::pi) {
            throw std::invalid_argument("S4D mode is unstable or outside the supported bandwidth and tail.");
        }
        const auto discrete = std::exp(step * a);
        modes.push_back({discrete, (discrete - 1.0) / a, 2.0 * c});
        tail = std::max(tail, modeTail);
    }
    return std::make_unique<S4D>(std::move(modes), direct, tail, json.at("activation") == "tanh");
}

}

S4D::S4D(std::vector<Mode> modes, double direct, double tail, bool tanh)
    : modes(std::move(modes)), direct(direct), tailSeconds(tail), tanh(tanh) {}

float S4D::process(float input, uint32_t channel) noexcept {
    double output = direct * input;
    for (auto &mode : modes) {
        auto &state = mode.state[channel];
        state = mode.a * state + mode.b * static_cast<double>(input);
        output += (mode.c * state).real();
    }
    return static_cast<float>(tanh ? StudioHubRTNeural::DefaultMathsProvider::tanh(output) : output);
}

void S4D::reset() noexcept {
    for (auto &mode : modes) mode.state = {};
}

double PresetModel::tail() const noexcept {
    if (nam) return nam->tailSeconds();
    if (s4d) return s4d->tail();
    return 0;
}

void PresetModel::process(float *left, float *right, uint32_t frames) noexcept {
    if (nam) {
        float *const channels[] = {left, right};
        nam->process(channels, frames);
    } else if (s4d) {
        for (uint32_t i = 0; i < frames; ++i) {
            left[i] = s4d->process(left[i], 0);
            if (right) right[i] = s4d->process(right[i], 1);
        }
    }
}

void PresetModel::reset() noexcept {
    if (nam) nam->reset();
    if (s4d) s4d->reset();
}

PresetModel preparePresetModel(const StudioVocalPreset &preset, const char *root, double rate,
                              uint32_t channels, uint32_t frames) {
    const auto &saturation = preset.saturation.settings;
    if (saturation.mode == PresetSaturationMode::softClip) return {};
    if (!root || !*root) throw std::invalid_argument("Provide the registered saturation model directory.");
    const auto directory = Path(root) / saturation.model;
    const auto manifestPath = directory / "manifest.json";
    if (!std::filesystem::is_directory(std::filesystem::symlink_status(directory)) ||
        !std::filesystem::is_regular_file(std::filesystem::symlink_status(manifestPath))) {
        throw std::invalid_argument("Saturation model manifest is missing or outside its directory.");
    }
    const auto manifest = strictJSON(manifestPath, 64 * 1024);
    const auto *mode = saturation.mode == PresetSaturationMode::nam ? "nam_a2" : "rtneural_s4d";
    const auto &tier = manifest.at("license_tier");
    const auto &sampleRate = manifest.at("sample_rate_hz");
    const auto license = manifest.at("license").get<std::string>();
    if (manifest.at("id") != saturation.model || manifest.at("mode") != mode ||
        !sampleRate.is_number_integer() || sampleRate.get<double>() != rate || license.empty() ||
        (tier != "commercial_safe" && tier != "personal_research_only")) {
        throw std::invalid_argument("Saturation model manifest does not match its id, mode, rate or license tier.");
    }
    const auto artifact = manifest.at("artifact").get<std::string>();
    const auto path = directory / artifact;
    if (!pathComponent(artifact) || !std::filesystem::is_regular_file(std::filesystem::symlink_status(path))) {
        throw std::invalid_argument("Saturation model artifact must be a regular file in its registered directory.");
    }
    const auto bytes = readFile(path, 16 * 1024 * 1024);
    auto expected = manifest.at("sha256").get<std::string>();
    for (auto &c : expected) if (c >= 'A' && c <= 'F') c += 'a' - 'A';
    if (sha256(bytes) != expected) throw std::invalid_argument("Saturation model artifact SHA-256 does not match.");

    PresetModel model;
    if (saturation.mode == PresetSaturationMode::nam) {
        // The legacy capture control can resample and load A1 as well. A v1
        // slot explicitly requires an A2 whose native rate matches the manifest.
        model.nam = NAM::load(path.c_str(), rate, channels, frames, 18, 0, 0, false, true);
    } else {
        model.s4d = decodeS4D(bytes, rate);
    }
    if (!preset.saturation.enabled || saturation.wet == 0) return {};
    return model;
}

}

bool studio_vocal_preset_validate_model(const StudioVocalPreset *preset, const char *root,
                                       double rate, char *error, size_t capacity) {
    try {
        if (!preset || !validPresetRate(*preset, rate)) throw std::invalid_argument("Invalid preset sample rate.");
        (void)studio::vocal::preparePresetModel(*preset, root, rate, 1, 512);
        return true;
    } catch (const std::exception &e) {
        studio::vocal::setError(error, capacity, e.what());
        return false;
    }
}
