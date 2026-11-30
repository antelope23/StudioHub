#pragma once

#include "NAM.hpp"
#include "PresetConfig.hpp"

#include <complex>
#include <cstdint>
#include <memory>
#include <span>
#include <vector>

namespace studio::vocal {

// Fixed-size after preparation. The state-space coefficients represent one
// causal, single-feature S4D layer applied independently to each audio channel.
class S4D {
public:
    using Complex = std::complex<double>;
    struct Mode { Complex a, b, c; std::array<Complex, 2> state{}; };

    S4D(std::vector<Mode> modes, double direct, double tail, bool tanh);
    float process(float input, uint32_t channel) noexcept;
    void reset() noexcept;
    double tail() const noexcept { return tailSeconds; }

private:
    std::vector<Mode> modes;
    double direct, tailSeconds;
    bool tanh;
};

struct PresetModel {
    std::unique_ptr<NAM> nam;
    std::unique_ptr<S4D> s4d;
    double tail() const noexcept;
    void process(float *left, float *right, uint32_t frames) noexcept;
    void reset() noexcept;
};

PresetModel preparePresetModel(const StudioVocalPreset &preset, const char *root, double rate,
                              uint32_t channels, uint32_t frames);

}
