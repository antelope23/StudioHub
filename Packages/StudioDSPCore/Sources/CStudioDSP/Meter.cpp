#include "CStudioDSP.h"

#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <limits>
#include <memory>
#include <new>
#include <numbers>
#include <utility>

namespace {
constexpr double loudnessOffset = -0.691;
constexpr double absoluteGatePower = 1.1724653045822981e-7; // -70 LUFS in linear power.
constexpr double negativeInfinity = -std::numeric_limits<double>::infinity();
constexpr size_t maxChannels = 6;
constexpr size_t tapsPerPhase = 12;
static_assert(std::atomic<size_t>::is_always_lock_free);

struct Biquad {
    double b0, b1, b2;
    double a1, a2;
};

struct KWeighting {
    Biquad shelf;
    Biquad highPass;
};

struct SampleRate {
    uint32_t hz;
    KWeighting weighting;
};

// BS.1770-4 Annex 1 Tables 1–2 at 48 kHz. The other rates use the biquad
// coefficients derived with De Man's sample-rate conversion (AES paper 10064).
constexpr std::array supportedRates = {
    SampleRate{44100, {
        {1.530841230050348, -2.650979995154730, 1.169079079921587, -1.663655113256020, 0.712595428073225},
        {1.0, -2.0, 1.0, -1.989169673629796, 0.989199035787039},
    }},
    SampleRate{48000, {
        {1.53512485958697, -2.69169618940638, 1.19839281085285, -1.69065929318241, 0.73248077421585},
        {1.0, -2.0, 1.0, -1.99004745483398, 0.99007225036621},
    }},
    SampleRate{88200, {
        {1.557515375579654, -2.905627079926345, 1.361333977472212, -1.830919987962332, 0.844142261087853},
        {1.0, -2.0, 1.0, -1.994577515450344, 0.994584875878055},
    }},
    SampleRate{96000, {
        {1.559714228975797, -2.926741578251082, 1.378261202315819, -1.844609469890109, 0.855843322930641},
        {1.0, -2.0, 1.0, -1.995017544724716, 0.995023759040923},
    }},
};

// Bilinear transform of the De Man shelf and RLB filter for other host rates.
KWeighting weightingAt(uint32_t rate) {
    for (const auto &reference : supportedRates) {
        if (reference.hz == rate) {
            return reference.weighting;
        }
    }

    const auto poles = [rate](double frequency, double q) {
        const double k = std::tan(std::numbers::pi * frequency / rate);
        return std::pair{k * k, k / q};
    };
    const auto [shelfK2, shelfDamping] = poles(1681.974450955533, 0.7071752369554196);
    const double shelfScale = 1 / (1 + shelfDamping + shelfK2);
    const double highGain = std::pow(10.0, 3.999843853973347 / 20);
    const double midGain = std::pow(highGain, 0.4996667741545416);
    const auto [rlbK2, rlbDamping] = poles(38.13547087602444, 0.5003270373238773);
    const double rlbScale = 1 / (1 + rlbDamping + rlbK2);
    return {
        {(highGain + midGain * shelfDamping + shelfK2) * shelfScale,
         2 * (shelfK2 - highGain) * shelfScale,
         (highGain - midGain * shelfDamping + shelfK2) * shelfScale,
         2 * (shelfK2 - 1) * shelfScale, (1 - shelfDamping + shelfK2) * shelfScale},
        {1, -2, 1, 2 * (rlbK2 - 1) * rlbScale, (1 - rlbDamping + rlbK2) * rlbScale},
    };
}

// BS.1770-4 Annex 1 Table 3, in the channel order of StudioDSPMeterLayout.
struct Layout {
    size_t channels;
    double weights[maxChannels];
};

constexpr std::array layouts = {
    Layout{1, {1.0}},
    Layout{2, {1.0, 1.0}},
    Layout{5, {1.0, 1.0, 1.0, 1.41, 1.41}},
    Layout{6, {1.0, 1.0, 1.0, 0.0, 1.41, 1.41}},
};

// BS.1770-4 Annex 2. The four columns are stored as four 12-tap phases.
// Floating-point processing gives the same gain as the standard's prescale
// and restoration steps without reducing the available headroom.
constexpr double interpolator[4][tapsPerPhase] = {
    {0.0017089843750, 0.0109863281250, -0.0196533203125, 0.0332031250000,
     -0.0594482421875, 0.1373291015625, 0.9721679687500, -0.1022949218750,
     0.0476074218750, -0.0266113281250, 0.0148925781250, -0.0083007812500},
    {-0.0291748046875, 0.0292968750000, -0.0517578125000, 0.0891113281250,
     -0.1665039062500, 0.4650878906250, 0.7797851562500, -0.2003173828125,
     0.1015625000000, -0.0582275390625, 0.0330810546875, -0.0189208984375},
    {-0.0189208984375, 0.0330810546875, -0.0582275390625, 0.1015625000000,
     -0.2003173828125, 0.7797851562500, 0.4650878906250, -0.1665039062500,
     0.0891113281250, -0.0517578125000, 0.0292968750000, -0.0291748046875},
    {-0.0083007812500, 0.0148925781250, -0.0266113281250, 0.0476074218750,
     -0.1022949218750, 0.9721679687500, 0.1373291015625, -0.0594482421875,
     0.0332031250000, -0.0196533203125, 0.0109863281250, 0.0017089843750},
};

struct BiquadState {
    double first = 0;
    double second = 0;

    double process(double input, const Biquad &coefficients) {
        const double output = coefficients.b0 * input + first;
        first = coefficients.b1 * input - coefficients.a1 * output + second;
        second = coefficients.b2 * input - coefficients.a2 * output;
        return output;
    }
};

struct TruePeakState {
    // Mirror the delay line so all 12 samples are contiguous at every position.
    double history[2 * tapsPerPhase]{};
    size_t next = 0;

    double process(double sample) {
        history[next] = history[next + tapsPerPhase] = sample;
        const double *newest = history + next + tapsPerPhase;
        next = next + 1 == tapsPerPhase ? 0 : next + 1;

        double peak = std::abs(sample);
        for (const auto &phase : interpolator) {
            double output = 0;
            for (size_t tap = 0; tap < tapsPerPhase; ++tap) {
                output += phase[tap] * *(newest - tap);
            }
            peak = std::max(peak, std::abs(output));
        }
        return peak;
    }
};

struct ChannelState {
    BiquadState shelf;
    BiquadState highPass;
    TruePeakState peak;
};

struct SlidingPower {
    size_t frames;
    double sum = 0;
    double freshSum = 0;
    double maxSum = 0;
    size_t framesSinceRebase = 0;
    bool full = false;

    void push(double incoming, double outgoing) {
        sum += incoming - outgoing;
        freshSum += incoming;
        if (++framesSinceRebase == frames) {
            // Rebuild the rolling sum once per window to limit numerical drift.
            sum = freshSum;
            freshSum = 0;
            framesSinceRebase = 0;
            full = true;
        }
        if (full) {
            maxSum = std::max(maxSum, sum);
        }
    }

    double mean() const {
        return full ? std::max(0.0, sum) / frames : 0;
    }
};

double lufs(double power) {
    return power > 0 ? loudnessOffset + 10 * std::log10(power) : negativeInfinity;
}
}  // namespace

struct StudioDSPMeter {
    const KWeighting weighting;
    const Layout &layout;
    const size_t gateHop;
    const size_t integratedCapacity;
    const std::unique_ptr<double[]> energyHistory;
    const std::unique_ptr<double[]> blocks;
    std::array<ChannelState, maxChannels> channels{};
    SlidingPower momentary;
    SlidingPower shortTerm;
    size_t historyIndex = 0;
    size_t bufferedFrames = 0;
    size_t framesUntilGate;
    double peak = 0;
    alignas(64) std::atomic<size_t> publishedBlocks{0};

    void pushPower(double power) {
        const size_t momentaryIndex = historyIndex >= momentary.frames
            ? historyIndex - momentary.frames
            : historyIndex + shortTerm.frames - momentary.frames;
        momentary.push(power, bufferedFrames >= momentary.frames ? energyHistory[momentaryIndex] : 0);
        shortTerm.push(power, bufferedFrames == shortTerm.frames ? energyHistory[historyIndex] : 0);
        if (bufferedFrames < shortTerm.frames) {
            ++bufferedFrames;
        }
        energyHistory[historyIndex] = power;
        if (++historyIndex == shortTerm.frames) {
            historyIndex = 0;
        }

        if (--framesUntilGate == 0) {
            framesUntilGate = gateHop;
            const size_t count = publishedBlocks.load(std::memory_order_relaxed);
            if (count < integratedCapacity) {
                blocks[count] = momentary.mean();
                publishedBlocks.store(count + 1, std::memory_order_release);
            } else if (count == integratedCapacity) {
                // The first extra complete block marks the retained prefix as truncated.
                publishedBlocks.store(count + 1, std::memory_order_release);
            }
        }
    }
};

StudioDSPMeter *studio_dsp_meter_create(uint32_t rate, StudioDSPMeterLayout layout,
                                       size_t blockCapacity) {
    const auto layoutIndex = static_cast<size_t>(layout);
    constexpr size_t maxBlocks = std::numeric_limits<ptrdiff_t>::max() / sizeof(double);
    if (rate < 8000 || rate > 384000 || layoutIndex >= layouts.size()
        || blockCapacity == 0 || blockCapacity > maxBlocks) {
        return nullptr;
    }

    const size_t gateHop = rate / 10;
    const size_t momentaryFrames = 4 * gateHop;
    const size_t shortTermFrames = 3 * rate;
    std::unique_ptr<double[]> energy(new (std::nothrow) double[shortTermFrames]{});
    std::unique_ptr<double[]> blocks(new (std::nothrow) double[blockCapacity]);
    if (!energy || !blocks) {
        return nullptr;
    }
    return new (std::nothrow) StudioDSPMeter{
        weightingAt(rate), layouts[layoutIndex], gateHop, blockCapacity,
        std::move(energy), std::move(blocks), {}, {momentaryFrames}, {shortTermFrames},
        0, 0, momentaryFrames,
    };
}

void studio_dsp_meter_destroy(StudioDSPMeter *meter) {
    delete meter;
}

void studio_dsp_meter_reset(StudioDSPMeter *meter) {
    if (!meter) {
        return;
    }
    meter->channels = {};
    meter->momentary = {meter->momentary.frames};
    meter->shortTerm = {meter->shortTerm.frames};
    meter->historyIndex = 0;
    meter->bufferedFrames = 0;
    studio_dsp_meter_reset_hold(meter);
}

void studio_dsp_meter_reset_hold(StudioDSPMeter *meter) {
    if (!meter) {
        return;
    }
    for (size_t channel = 0; channel < meter->layout.channels; ++channel) {
        meter->channels[channel].peak = {};
    }
    // The first gated block must contain 400 ms of audio after this reset.
    meter->framesUntilGate = meter->momentary.frames;
    meter->peak = 0;
    meter->publishedBlocks.store(0, std::memory_order_relaxed);
}

template <bool measurePeak>
static void processMeter(StudioDSPMeter *meter, const float *input, size_t frames) {
    if (!meter || !input) {
        return;
    }

    for (size_t frame = 0; frame < frames; ++frame) {
        double power = 0;
        for (size_t channel = 0; channel < meter->layout.channels; ++channel) {
            auto &state = meter->channels[channel];
            const float raw = *input++;
            const double sample = std::isfinite(raw) ? raw : 0;
            if constexpr (measurePeak) {
                meter->peak = std::max(meter->peak, state.peak.process(sample));
            }

            const double weight = meter->layout.weights[channel];
            if (weight != 0) {
                const double shelf = state.shelf.process(sample, meter->weighting.shelf);
                const double filtered = state.highPass.process(shelf, meter->weighting.highPass);
                power += weight * filtered * filtered;
            }
        }
        meter->pushPower(power);
    }
}

void studio_dsp_meter_process(StudioDSPMeter *meter, const float *input, size_t frames) {
    processMeter<true>(meter, input, frames);
}

void studio_dsp_meter_process_loudness(StudioDSPMeter *meter, const float *input, size_t frames) {
    processMeter<false>(meter, input, frames);
}

double studio_dsp_meter_read_short_term_loudness(const StudioDSPMeter *meter) {
    return meter ? lufs(meter->shortTerm.mean()) : negativeInfinity;
}

StudioDSPLoudnessLevels studio_dsp_meter_read_loudness(const StudioDSPMeter *meter) {
    if (!meter) {
        return {negativeInfinity, negativeInfinity, negativeInfinity, negativeInfinity};
    }
    return {
        lufs(meter->momentary.mean()),
        lufs(meter->shortTerm.mean()),
        lufs(meter->momentary.maxSum / meter->momentary.frames),
        lufs(meter->shortTerm.maxSum / meter->shortTerm.frames),
    };
}

StudioDSPIntegratedLoudness studio_dsp_meter_read_integrated_loudness(const StudioDSPMeter *meter) {
    if (!meter) {
        return {negativeInfinity, false};
    }

    // A published block never changes until reset. The acquire makes the
    // whole prefix visible even while the producer is filling the next slot.
    const size_t published = meter->publishedBlocks.load(std::memory_order_acquire);
    const size_t count = std::min(published, meter->integratedCapacity);
    const bool truncated = published > count;
    double absoluteSum = 0;
    size_t absoluteCount = 0;
    for (size_t block = 0; block < count; ++block) {
        const double power = meter->blocks[block];
        if (power > absoluteGatePower) {
            absoluteSum += power;
            ++absoluteCount;
        }
    }
    if (absoluteCount == 0) {
        return {negativeInfinity, truncated};
    }

    const double gate = std::max(absoluteGatePower, 0.1 * absoluteSum / absoluteCount);
    double gatedSum = 0;
    size_t gatedCount = 0;
    for (size_t block = 0; block < count; ++block) {
        const double power = meter->blocks[block];
        if (power > gate) {
            gatedSum += power;
            ++gatedCount;
        }
    }
    return {gatedCount != 0 ? lufs(gatedSum / gatedCount) : negativeInfinity, truncated};
}

double studio_dsp_meter_read_true_peak(const StudioDSPMeter *meter, bool includeTail) {
    if (!meter) {
        return negativeInfinity;
    }
    double peak = meter->peak;
    if (includeTail) {
        for (size_t channel = 0; channel < meter->layout.channels; ++channel) {
            auto tail = meter->channels[channel].peak;
            for (size_t sample = 1; sample < tapsPerPhase; ++sample) {
                peak = std::max(peak, tail.process(0));
            }
        }
    }
    return peak > 0 ? 20 * std::log10(peak) : negativeInfinity;
}
