#include "NAM.hpp"
#include "StudioVocalNAM.h"
#include "Vendor/NAMCore/NAM/get_dsp.h"
#include "Vendor/NAMCore/NAM/wavenet/a2_fast.h"
#include "Vendor/NAMCore/NAM/wavenet/model.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cassert>
#include <cmath>
#include <cstdio>
#include <filesystem>
#include <numbers>
#include <optional>
#include <stdexcept>
#include <vector>

#if defined(__aarch64__)
#include <arm_neon.h>
#endif

namespace studio::vocal {
namespace {

using JSON = nlohmann::json;

constexpr int kMinimumHostRate = 8'000;
constexpr int kMinimumModelRate = 32'000;
constexpr int kMaximumRate = 384'000;
constexpr int kLegacyModelRate = 48'000;
constexpr int kFilterRadius = 32;
constexpr int kFilterPhases = 256;
constexpr int kMaximumHostChunk = 512;
constexpr int kModelChunk = 128;
constexpr int kMaximumLookback = 32'768;
constexpr uintmax_t kMaximumFileBytes = 16 * 1024 * 1024;

int integralRate(double rate, int minimum) noexcept
{
    if (rate >= minimum && rate <= kMaximumRate && std::trunc(rate) == rate) {
        return static_cast<int>(rate);
    }
    return 0;
}

int ceilDivide(int numerator, int denominator) noexcept
{
    return (numerator + denominator - 1) / denominator;
}

int filterRadius(int inputRate, int outputRate) noexcept
{
    return ceilDivide(kFilterRadius * std::max(inputRate, outputRate), outputRate);
}

float finiteOrZero(float sample) noexcept
{
    return std::isfinite(sample) ? sample : 0.0f;
}

void require(bool valid, const char* message)
{
    if (!valid) {
        throw std::runtime_error(message);
    }
}

int boundedInteger(const JSON& value, int minimum, int maximum)
{
    require(value.is_number_integer() && value >= minimum && value <= maximum,
            "NAM model has an unsupported WaveNet dimension or dilation");
    return value.get<int>();
}

std::optional<double> optionalNumber(const JSON& object, const char* key)
{
    if (!object.contains(key) || object.at(key).is_null()) {
        return std::nullopt;
    }
    const auto& value = object.at(key);
    require(value.is_number() && std::isfinite(value.get<double>()), "NAM metadata must contain finite numbers");
    return value.get<double>();
}

const JSON& selectWaveNet(const JSON& document, bool useLite)
{
    nam::verify_config_version(document.at("version").get<std::string>());
    const auto architecture = document.at("architecture").get<std::string>();
    if (architecture == "WaveNet") {
        return document;
    }
    require(architecture == "SlimmableContainer", "Use an A1 or A2 WaveNet .nam capture");
    const auto& submodels = document.at("config").at("submodels");
    require(submodels.is_array() && !submodels.empty(), "NAM capture has no submodels");
    double previousBreakpoint = 0.0;
    for (const auto& child : submodels) {
        const double breakpoint = child.at("max_value").get<double>();
        require(std::isfinite(breakpoint) && breakpoint > previousBreakpoint,
                "NAM capture has invalid submodel breakpoints");
        previousBreakpoint = breakpoint;
    }
    require(previousBreakpoint >= 1.0, "NAM capture has no full-size submodel");
    const auto& selected = (useLite ? submodels.front() : submodels.back()).at("model");
    nam::verify_config_version(selected.at("version").get<std::string>());
    require(selected.at("architecture") == "WaveNet", "NAM capture submodel must be a WaveNet");
    return selected;
}

struct WaveNetShape {
    size_t weightCount = 1; // The final weight scales the WaveNet head.
    int lookback = 0;
};

// The pinned WaveNet loader reads its flat weight stream through an unchecked iterator.
// Validate dimensions and the exact number of weights before entering the upstream constructor.
WaveNetShape validateWaveNet(const JSON& config)
{
    require((!config.contains("condition_dsp") || config.at("condition_dsp").is_null()) &&
                (!config.contains("head") || config.at("head").is_null()),
            "NAM WaveNet conditioning and post-stack heads are unsupported");
    require(config.value("in_channels", 1) == 1, "NAM capture must use a mono WaveNet");
    require(config.at("head_scale").is_number(), "NAM WaveNet head scale must be numeric");
    const auto& arrays = config.at("layers");
    require(arrays.is_array() && !arrays.empty() && arrays.size() <= 4, "Invalid NAM WaveNet layer array count");

    WaveNetShape shape;
    int inputChannels = 1;
    int previousHeadChannels = 0;
    for (const auto& layer : arrays) {
        const int channels = boundedInteger(layer.at("channels"), 1, 32);
        const int bottleneck = layer.contains("bottleneck") ? boundedInteger(layer.at("bottleneck"), 1, 32) : channels;
        require(layer.at("input_size") == inputChannels && layer.at("condition_size") == 1,
                "NAM WaveNet layer input sizes do not match their connections");
        require(layer.value("groups_input", 1) == 1 && layer.value("groups_input_mixin", 1) == 1 &&
                    (!layer.contains("gated") || layer.at("gated") == false),
                "NAM grouped or gated WaveNet layers are unsupported");
        if (layer.contains("gating_mode")) {
            const auto& gating = layer.at("gating_mode");
            require(gating == "none" || (gating.is_array() && std::all_of(gating.begin(), gating.end(),
                    [](const JSON& mode) { return mode == "none"; })), "NAM gated WaveNet layers are unsupported");
        }
        constexpr std::array filmKeys {"conv_pre_film", "conv_post_film", "input_mixin_pre_film", "input_mixin_post_film",
                                     "activation_pre_film", "activation_post_film", "layer1x1_post_film", "head1x1_post_film"};
        for (const auto* key : filmKeys) {
            if (layer.contains(key)) {
                const auto& film = layer.at(key);
                require(film == false || (film.is_object() && !film.value("active", true)),
                        "NAM WaveNet FiLM layers are unsupported");
            }
        }

        bool residual = true;
        if (layer.contains("layer1x1")) {
            const auto& residualConfig = layer.at("layer1x1");
            residual = residualConfig.at("active").get<bool>();
            require(residualConfig.at("groups") == 1, "NAM grouped WaveNet residual layers are unsupported");
        }
        if (layer.contains("head1x1")) {
            const auto& head1x1 = layer.at("head1x1");
            require(head1x1.at("active") == false && head1x1.at("out_channels").is_number_integer() &&
                        head1x1.at("groups").is_number_integer(), "NAM WaveNet 1x1 heads are unsupported");
        }
        require(previousHeadChannels == 0 || (previousHeadChannels == channels && previousHeadChannels == bottleneck),
                "NAM WaveNet head channels do not match their connections");
        inputChannels = channels;

        const auto& dilations = layer.at("dilations");
        require(dilations.is_array() && !dilations.empty() && dilations.size() <= 64,
                "Invalid NAM WaveNet dilation count");
        const bool hasKernelList = layer.contains("kernel_sizes");
        require(hasKernelList != layer.contains("kernel_size"), "Invalid NAM WaveNet kernel configuration");
        if (hasKernelList) {
            const auto& kernels = layer.at("kernel_sizes");
            require(kernels.is_array() && kernels.size() == dilations.size(), "Invalid NAM WaveNet kernel count");
        }
        const auto validateActivation = [](const JSON& activation) {
            require(activation.is_string() || (activation.is_object() && activation.at("type").is_string()),
                    "Invalid NAM WaveNet activation");
            require(!activation.contains("negative_slopes"), "NAM per-channel activation slopes are unsupported");
        };
        const auto& activation = layer.at("activation");
        if (activation.is_array()) {
            require(activation.size() == dilations.size(), "Invalid NAM WaveNet activation count");
            for (const auto& item : activation) {
                validateActivation(item);
            }
        } else {
            validateActivation(activation);
        }

        shape.weightCount += layer.at("input_size").get<int>() * channels;
        for (size_t index = 0; index < dilations.size(); ++index) {
            const auto& size = hasKernelList ? layer.at("kernel_sizes").at(index) : layer.at("kernel_size");
            const int kernel = boundedInteger(size, 1, 32);
            shape.lookback += (kernel - 1) * boundedInteger(dilations.at(index), 1, kMaximumLookback);
            shape.weightCount += channels * bottleneck * kernel + 2 * bottleneck;
            if (residual) {
                shape.weightCount += bottleneck * channels + channels;
            }
        }

        int headKernel = 1;
        int headDilation = 1;
        bool headBias;
        if (layer.contains("head") && !layer.at("head").is_null()) {
            const auto& head = layer.at("head");
            previousHeadChannels = boundedInteger(head.at("out_channels"), 1, 32);
            headKernel = boundedInteger(head.at("kernel_size"), 1, 32);
            if (head.contains("head_dilation")) {
                headDilation = boundedInteger(head.at("head_dilation"), 1, kMaximumLookback);
            }
            headBias = head.at("bias").get<bool>();
        } else {
            previousHeadChannels = boundedInteger(layer.at("head_size"), 1, 32);
            headBias = layer.at("head_bias").get<bool>();
        }
        shape.lookback += (headKernel - 1) * headDilation;
        require(shape.lookback <= kMaximumLookback, "NAM WaveNet receptive field exceeds the supported limit");
        shape.weightCount += bottleneck * previousHeadChannels * headKernel;
        if (headBias) {
            shape.weightCount += previousHeadChannels;
        }
    }
    require(previousHeadChannels == 1, "NAM capture must produce a mono output");
    return shape;
}

std::unique_ptr<nam::DSP> makeModel(const JSON& config, const std::vector<float>& weights, int sampleRate)
{
#if defined(NAM_ENABLE_A2_FAST)
    if (nam::wavenet::a2_fast::is_a2_shape(config, nullptr)) {
        return nam::wavenet::a2_fast::create_a2_fast_config(config, sampleRate)->create(weights, sampleRate);
    }
#endif
    // Build a fixed-width WaveNet. This also lets A1 WaveNet checkpoints with optional slimming
    // metadata run at their original width without runtime model switches.
    return nam::wavenet::parse_config_json(config, sampleRate).create(weights, sampleRate);
}

// Sample positions are represented exactly in units of 1 / outputRate input samples.
// The same stream therefore reaches the same filter phases for every callback partition.
struct SampleClock {
    int64_t center = 0;
    int phase = 0;
    int step = 0;
    int denominator = 1;

    SampleClock() = default;

    SampleClock(int inputRate, int outputRate, int outputDelay = 0) noexcept
        : step(inputRate), denominator(outputRate)
    {
        const int64_t initial = -static_cast<int64_t>(outputDelay) * inputRate;
        center = initial / denominator;
        phase = static_cast<int>(initial % denominator);
        if (phase < 0) {
            --center;
            phase += denominator;
        }
    }

    void advance() noexcept
    {
        const int position = phase + step;
        center += position / denominator;
        phase = position % denominator;
    }
};

// Mirrored storage keeps each window contiguous, including a window that crosses the ring boundary.
struct SampleHistory {
    std::vector<float> storage;
    size_t capacity = 0;
    int64_t written = 0;

    void prepare(size_t required)
    {
        capacity = std::bit_ceil(required);
        storage.resize(2 * capacity);
    }

    void reset() noexcept
    {
        std::fill(storage.begin(), storage.end(), 0.0f);
        written = 0;
    }

    void push(const float* samples, int count) noexcept
    {
        for (int index = 0; index < count; ++index) {
            const size_t slot = static_cast<size_t>(written++) & (capacity - 1);
            storage[slot] = storage[slot + capacity] = finiteOrZero(samples[index]);
        }
    }

    const float* window(int64_t start, int count) const noexcept
    {
        assert(start >= written - static_cast<int64_t>(capacity) && start + count <= written);
        return storage.data() + (static_cast<size_t>(start) & (capacity - 1));
    }
};

struct SincFilter {
    int radius = 0;
    std::vector<float> coefficients;

    void prepare(int inputRate, int outputRate)
    {
        radius = filterRadius(inputRate, outputRate);
        const int taps = 2 * radius;
        coefficients.resize((kFilterPhases + 1) * taps);
        // Use a Blackman window and scale the cutoff and width for downsampling.
        const double cutoff = 0.90 * std::min(1.0, static_cast<double>(outputRate) / inputRate);
        for (int phase = 0; phase <= kFilterPhases; ++phase) {
            const double fraction = static_cast<double>(phase) / kFilterPhases;
            float* row = coefficients.data() + phase * taps;
            double sum = 0;
            for (int tap = 0; tap < taps; ++tap) {
                const double distance = tap + 1 - radius - fraction;
                const double windowAngle = std::numbers::pi * distance / radius;
                const double window = 0.42 + 0.5 * std::cos(windowAngle) + 0.08 * std::cos(2 * windowAngle);
                const double angle = std::numbers::pi * cutoff * distance;
                const double sinc = angle == 0 ? 1.0 : std::sin(angle) / angle;
                row[tap] = static_cast<float>(cutoff * window * sinc);
                sum += row[tap];
            }
            for (int tap = 0; tap < taps; ++tap) {
                row[tap] = static_cast<float>(row[tap] / sum);
            }
        }
    }

    float read(const SampleHistory& history, const SampleClock& clock) const noexcept
    {
        const int taps = 2 * radius;
        const float* samples = history.window(clock.center + 1 - radius, taps);
        const int phasePosition = clock.phase * kFilterPhases;
        const int phase = phasePosition / clock.denominator;
        const float blend = static_cast<float>(phasePosition % clock.denominator) / clock.denominator;
        const float* lower = coefficients.data() + phase * taps;
        const float* upper = lower + taps;
        int tap = 0;
        float a = 0.0f;
        float b = 0.0f;
#if defined(__aarch64__)
        float32x4_t a4 = vdupq_n_f32(0);
        float32x4_t b4 = vdupq_n_f32(0);
        for (; tap + 4 <= taps; tap += 4) {
            const auto signal = vld1q_f32(samples + tap);
            a4 = vfmaq_f32(a4, signal, vld1q_f32(lower + tap));
            b4 = vfmaq_f32(b4, signal, vld1q_f32(upper + tap));
        }
        a = vaddvq_f32(a4);
        b = vaddvq_f32(b4);
#endif
        for (; tap < taps; ++tap) {
            a += samples[tap] * lower[tap];
            b += samples[tap] * upper[tap];
        }
        return a + blend * (b - a);
    }
};

struct Channel {
    std::unique_ptr<nam::DSP> model;
    SampleHistory hostHistory;
    SampleHistory modelHistory;
    SampleClock modelClock;
    SampleClock hostClock;
    float quietOutput = 0.0f;
};

} // namespace

struct NAM::State {
    int hostRate = 0;
    int modelRate = 0;
    int maxHostFrames = 0;
    int latency = 0;
    uint32_t channelCount = 0;
    float inputGain = 1.0f;
    float outputGain = 1.0f;
    double tail = 0.0;
    SincFilter inputFilter;
    SincFilter outputFilter;
    std::vector<float> modelInput;
    std::vector<float> modelOutput;
    std::array<Channel, 2> channels;

    void runModel(Channel& channel, int frames) noexcept
    {
        for (int offset = 0; offset < frames; offset += kModelChunk) {
            const int count = std::min(kModelChunk, frames - offset);
            float* input = modelInput.data() + offset;
            float* output = modelOutput.data() + offset;
            channel.model->process(&input, &output, count);
            for (int index = 0; index < count; ++index) {
                output[index] = finiteOrZero((output[index] - channel.quietOutput) * outputGain);
            }
        }
    }

    void render(Channel& channel, float* samples, int frames) noexcept
    {
        if (latency == 0) {
            for (int index = 0; index < frames; ++index) {
                modelInput[index] = finiteOrZero(samples[index] * inputGain);
            }
            runModel(channel, frames);
            std::copy_n(modelOutput.data(), frames, samples);
            return;
        }

        channel.hostHistory.push(samples, frames);
        int modelFrames = 0;
        while (channel.modelClock.center + inputFilter.radius < channel.hostHistory.written) {
            assert(modelFrames < static_cast<int>(modelInput.size()));
            const float sample = inputFilter.read(channel.hostHistory, channel.modelClock);
            modelInput[modelFrames++] = finiteOrZero(sample * inputGain);
            channel.modelClock.advance();
        }
        runModel(channel, modelFrames);
        channel.modelHistory.push(modelOutput.data(), modelFrames);
        for (int index = 0; index < frames; ++index) {
            samples[index] = outputFilter.read(channel.modelHistory, channel.hostClock);
            channel.hostClock.advance();
        }
    }
};

NAM::NAM(std::unique_ptr<State> state) : state_(std::move(state)) {}
NAM::~NAM() = default;

std::unique_ptr<NAM> NAM::load(const char* path, double hostSampleRate, uint32_t channelCount,
                               uint32_t maximumFrames, float referenceDBu, float inputTrimDB,
                               float outputTrimDB, bool useLiteModel, bool requireNativeRateA2)
{
    require(path && *path, "Choose a .nam capture file");
    require(channelCount == 1 || channelCount == 2, "NAM requires mono or stereo audio");
    require(maximumFrames > 0, "NAM requires a positive maximum block size");
    require(std::isfinite(referenceDBu) && std::isfinite(inputTrimDB) && std::isfinite(outputTrimDB),
            "NAM calibration must be finite");
    const int hostRate = integralRate(hostSampleRate, kMinimumHostRate);
    require(hostRate > 0, "NAM host rate must be an integer between 8 and 384 kHz");

    const std::filesystem::path modelPath(path);
    require(std::filesystem::file_size(modelPath) <= kMaximumFileBytes, "NAM capture exceeds 16 MiB");
    const auto document = nam::validate_nam_file(modelPath);
    const auto& selected = selectWaveNet(document, useLiteModel);
    const auto captureRate = [](const JSON& model) {
        const auto rate = optionalNumber(model, "sample_rate");
        return rate == -1 ? std::nullopt : rate;
    };
    const auto selectedRate = captureRate(selected);
    const auto outerRate = captureRate(document);
    if (outerRate && selectedRate) {
        require(*outerRate == *selectedRate, "NAM capture and submodel sample rates differ");
    }
    const int modelRate = integralRate(selectedRate.value_or(outerRate.value_or(kLegacyModelRate)), kMinimumModelRate);
    require(modelRate > 0, "NAM model rate must be an integer between 32 and 384 kHz");

    const auto& config = selected.at("config");
    if (requireNativeRateA2) {
        require(modelRate == hostRate, "NAM A2 capture rate does not match the preset sample rate");
#if defined(NAM_ENABLE_A2_FAST)
        require(nam::wavenet::a2_fast::is_a2_shape(config, nullptr), "Preset saturation requires a NAM A2 capture");
#else
        throw std::invalid_argument("This build does not include the NAM A2 fast path");
#endif
    }
    const auto shape = validateWaveNet(config);
    const auto& rawWeights = selected.at("weights");
    require(rawWeights.is_array() && rawWeights.size() == shape.weightCount, "NAM WaveNet weight count does not match its configuration");
    std::vector<float> weights;
    weights.reserve(shape.weightCount);
    for (const auto& weight : rawWeights) {
        require(weight.is_number() && std::isfinite(weight.get<float>()), "NAM WaveNet weights must be finite numbers");
        weights.push_back(weight.get<float>());
    }

    const auto level = [&](const char* key) {
        const auto captureLevel = document.contains("metadata") ? optionalNumber(document.at("metadata"), key) : std::nullopt;
        if (captureLevel || &document == &selected || !selected.contains("metadata")) {
            return captureLevel.value_or(referenceDBu);
        }
        return optionalNumber(selected.at("metadata"), key).value_or(referenceDBu);
    };

    auto state = std::make_unique<State>();
    state->hostRate = hostRate;
    state->modelRate = modelRate;
    state->channelCount = channelCount;
    state->maxHostFrames = static_cast<int>(std::min(maximumFrames, static_cast<uint32_t>(kMaximumHostChunk)));
    state->inputGain = static_cast<float>(std::pow(10.0, (referenceDBu - level("input_level_dbu") + inputTrimDB) / 20.0));
    state->outputGain = static_cast<float>(std::pow(10.0, (level("output_level_dbu") - referenceDBu + outputTrimDB) / 20.0));
    require(std::isfinite(state->inputGain) && state->inputGain > 0 && std::isfinite(state->outputGain) && state->outputGain > 0,
            "NAM calibration gain is out of range");
    state->tail = static_cast<double>(shape.lookback) / modelRate;

    int modelCapacity = state->maxHostFrames;
    int hostHistorySize = 0;
    int modelHistorySize = 0;
    if (hostRate != modelRate) {
        state->inputFilter.prepare(hostRate, modelRate);
        state->outputFilter.prepare(modelRate, hostRate);
        const int inputRadius = state->inputFilter.radius;
        const int outputRadius = state->outputFilter.radius;
        // The input side needs inputRadius host samples of lookahead. The return filter's
        // lookahead is converted into host samples and rounded up to the next whole sample.
        state->latency = inputRadius + ceilDivide(outputRadius * hostRate, modelRate);
        state->tail += static_cast<double>(inputRadius) / hostRate + static_cast<double>(outputRadius) / modelRate;
        modelCapacity = ceilDivide(state->maxHostFrames * modelRate, hostRate) + 1;
        hostHistorySize = state->maxHostFrames + 2 * inputRadius + 1;
        modelHistorySize = modelCapacity + 2 * outputRadius + ceilDivide((state->latency + 1) * modelRate, hostRate);
    }

    state->modelInput.resize(modelCapacity);
    state->modelOutput.resize(modelCapacity);
    for (uint32_t index = 0; index < channelCount; ++index) {
        auto& channel = state->channels[index];
        channel.model = makeModel(config, weights, modelRate);
        channel.model->Reset(modelRate, std::min(kModelChunk, modelCapacity));
        if (state->latency > 0) {
            channel.hostHistory.prepare(hostHistorySize);
            channel.modelHistory.prepare(modelHistorySize);
        }
        // WaveNet can settle to a nonzero output for zero input. Remove this steady bias so that
        // silence stays silent and the capture has a finite tail after the receptive field drains.
        float zero = 0.0f;
        float* input = &zero;
        float* output = &channel.quietOutput;
        channel.model->process(&input, &output, 1);
        require(std::isfinite(channel.quietOutput), "NAM model produces non-finite output for silence");
    }

    auto result = std::unique_ptr<NAM>(new NAM(std::move(state)));
    result->reset();
    return result;
}

void NAM::reset() noexcept
{
    for (uint32_t index = 0; index < state_->channelCount; ++index) {
        auto& channel = state_->channels[index];
        // The control-side Reset already populated the convolution history caches. For the two
        // supported implementations prewarm() now only fills existing storage and resets indices.
        channel.model->prewarm();
        channel.hostHistory.reset();
        channel.modelHistory.reset();
        channel.modelClock = SampleClock(state_->hostRate, state_->modelRate);
        channel.hostClock = SampleClock(state_->modelRate, state_->hostRate, state_->latency);
    }
}

void NAM::process(float* const* channels, uint32_t frameCount) noexcept
{
    if (!channels) {
        return;
    }
    for (uint32_t channel = 0; channel < state_->channelCount; ++channel) {
        if (!channels[channel]) {
            return;
        }
    }
    for (uint32_t offset = 0; offset < frameCount;) {
        const auto frames = std::min(frameCount - offset, static_cast<uint32_t>(state_->maxHostFrames));
        for (uint32_t channel = 0; channel < state_->channelCount; ++channel) {
            state_->render(state_->channels[channel], channels[channel] + offset, static_cast<int>(frames));
        }
        offset += frames;
    }
}

uint32_t NAM::latencyFrames() const noexcept
{
    return static_cast<uint32_t>(state_->latency);
}

uint32_t NAM::maximumLatencyFrames(double hostSampleRate) noexcept
{
    const int hostRate = integralRate(hostSampleRate, kMinimumHostRate);
    return hostRate > 0 ? 2 * filterRadius(hostRate, kMinimumModelRate) + 1 : 0;
}

double NAM::tailSeconds() const noexcept
{
    return state_->tail;
}

} // namespace studio::vocal

struct StudioVocalNAM {
    std::unique_ptr<studio::vocal::NAM> model;
};

StudioVocalNAM* studio_vocal_nam_load(const char* path, double host_sample_rate, uint32_t channel_count,
                                     uint32_t maximum_frames, float reference_dbu, float input_trim_db,
                                     float output_trim_db, bool use_lite_model,
                                     char* error_message, size_t error_message_capacity)
{
    try {
        auto model = studio::vocal::NAM::load(path, host_sample_rate, channel_count, maximum_frames, reference_dbu,
                                              input_trim_db, output_trim_db, use_lite_model);
        if (error_message && error_message_capacity > 0) {
            *error_message = '\0';
        }
        return new StudioVocalNAM{std::move(model)};
    } catch (const std::exception& error) {
        if (error_message && error_message_capacity > 0) {
            std::snprintf(error_message, error_message_capacity, "%s", error.what());
        }
        return nullptr;
    }
}

void studio_vocal_nam_destroy(StudioVocalNAM* model)
{
    delete model;
}

void studio_vocal_nam_process(StudioVocalNAM* model, float* const* channels, uint32_t frame_count)
{
    if (model) {
        model->model->process(channels, frame_count);
    }
}

void studio_vocal_nam_reset(StudioVocalNAM* model)
{
    if (model) {
        model->model->reset();
    }
}

uint32_t studio_vocal_nam_latency_frames(const StudioVocalNAM* model)
{
    return model ? model->model->latencyFrames() : 0;
}

uint32_t studio_vocal_nam_maximum_latency_frames(double host_sample_rate)
{
    return studio::vocal::NAM::maximumLatencyFrames(host_sample_rate);
}

double studio_vocal_nam_tail_seconds(const StudioVocalNAM* model)
{
    return model ? model->model->tailSeconds() : 0.0;
}
