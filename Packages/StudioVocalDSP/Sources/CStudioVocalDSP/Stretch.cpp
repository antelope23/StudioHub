#include "StudioVocalStretch.h"
#include "Vendor/SignalsmithStretch/signalsmith-stretch.h"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <limits>
#include <random>

namespace {

constexpr size_t maxProcessFrames = 65'536;
constexpr size_t maxOfflineFrames = std::numeric_limits<int32_t>::max();
constexpr size_t offlineChunkFrames = 4'096;

using StretchEngine = signalsmith::stretch::SignalsmithStretch<float, std::mt19937_64>;

bool supportedFormat(double sampleRate, size_t channels) {
    return sampleRate >= 8'000 && sampleRate <= 384'000 && (channels == 1 || channels == 2);
}

bool validOptions(StudioVocalStretchOptions options, double sampleRate) {
    const double nyquist = sampleRate / 2;
    return options.pitch_semitones >= -36 && options.pitch_semitones <= 36
        && options.tonality_limit_hz >= 0 && options.tonality_limit_hz <= nyquist
        && options.formant_factor >= 0.25f && options.formant_factor <= 4
        && options.formant_base_hz >= 0 && options.formant_base_hz <= nyquist;
}

void configure(StretchEngine &engine, double sampleRate, size_t channels, bool splitComputation) {
    const auto block = static_cast<int>(std::lround(sampleRate * 0.05));
    const auto hop = static_cast<int>(std::lround(sampleRate * 0.015));
    engine.configure(static_cast<int>(channels), block, hop, splitComputation);
}

void applyOptions(StretchEngine &engine, double sampleRate, StudioVocalStretchOptions options) {
    engine.setTransposeSemitones(options.pitch_semitones, options.tonality_limit_hz / sampleRate);
    engine.setFormantFactor(options.formant_factor, options.compensate_formants);
    engine.setFormantBase(options.formant_base_hz / sampleRate);
}

bool validBuffers(const float *input, size_t inputFrames, const float *output, size_t outputFrames,
                  size_t channels) {
    if ((inputFrames && !input) || (outputFrames && !output)) return false;
    if (inputFrames == 0 || outputFrames == 0) return true;

    const auto inputAddress = reinterpret_cast<uintptr_t>(input);
    const auto outputAddress = reinterpret_cast<uintptr_t>(output);
    const size_t bytesPerFrame = channels * sizeof(float);
    if (inputAddress <= outputAddress) {
        return outputAddress - inputAddress >= inputFrames * bytesPerFrame;
    }
    return inputAddress - outputAddress >= outputFrames * bytesPerFrame;
}

struct InterleavedInput {
    const float *samples;
    size_t frames;
    size_t channels;
    size_t offset = 0;

    struct Channel {
        const InterleavedInput &input;
        size_t channel;

        float operator[](int index) const {
            const size_t frame = input.offset + static_cast<size_t>(index);
            if (frame >= input.frames) return 0;
            const float sample = input.samples[frame * input.channels + channel];
            return std::isfinite(sample) ? sample : 0;
        }
    };

    Channel operator[](int channel) const { return {*this, static_cast<size_t>(channel)}; }
};

struct InterleavedOutput {
    float *samples;
    size_t channels;

    struct Channel {
        float *samples;
        size_t stride;

        float &operator[](int frame) const { return samples[static_cast<size_t>(frame) * stride]; }
    };

    Channel operator[](int channel) const { return {samples + channel, channels}; }
};

} // namespace

struct StudioVocalStretch {
    StretchEngine engine{0x5368};
    double sampleRate;
    size_t channels;

    StudioVocalStretch(double sampleRate, size_t channels) : sampleRate(sampleRate), channels(channels) {
        configure(engine, sampleRate, channels, true);
        applyOptions(engine, sampleRate, studio_vocal_stretch_default_options());
    }
};

StudioVocalStretchOptions studio_vocal_stretch_default_options() {
    return {0, 0, 1, 0, false};
}

StudioVocalStretch *studio_vocal_stretch_create(double sampleRate, size_t channels) {
    if (!supportedFormat(sampleRate, channels)) return nullptr;
    try {
        return new StudioVocalStretch(sampleRate, channels);
    } catch (...) {
        return nullptr;
    }
}

void studio_vocal_stretch_destroy(StudioVocalStretch *stretch) {
    delete stretch;
}

void studio_vocal_stretch_reset(StudioVocalStretch *stretch) {
    if (stretch) stretch->engine.reset();
}

bool studio_vocal_stretch_set_options(StudioVocalStretch *stretch, StudioVocalStretchOptions options) {
    if (!stretch || !validOptions(options, stretch->sampleRate)) return false;
    applyOptions(stretch->engine, stretch->sampleRate, options);
    return true;
}

size_t studio_vocal_stretch_block_frames(const StudioVocalStretch *stretch) {
    return stretch ? stretch->engine.blockSamples() : 0;
}

size_t studio_vocal_stretch_hop_frames(const StudioVocalStretch *stretch) {
    return stretch ? stretch->engine.intervalSamples() : 0;
}

size_t studio_vocal_stretch_input_latency_frames(const StudioVocalStretch *stretch) {
    return stretch ? stretch->engine.inputLatency() : 0;
}

size_t studio_vocal_stretch_output_latency_frames(const StudioVocalStretch *stretch) {
    return stretch ? stretch->engine.outputLatency() : 0;
}

bool studio_vocal_stretch_process(StudioVocalStretch *stretch, const float *input, size_t inputFrames,
                                 float *output, size_t outputFrames) {
    if (!stretch || inputFrames > maxProcessFrames || outputFrames > maxProcessFrames
        || !validBuffers(input, inputFrames, output, outputFrames, stretch->channels)) {
        return false;
    }
    if (outputFrames == 0) return inputFrames == 0;

    stretch->engine.process(InterleavedInput{input, inputFrames, stretch->channels},
                            static_cast<int>(inputFrames), InterleavedOutput{output, stretch->channels},
                            static_cast<int>(outputFrames));
    return true;
}

size_t studio_vocal_stretch_offline_frame_count(size_t inputFrames, double durationFactor) {
    if (inputFrames == 0 || inputFrames > maxOfflineFrames
        || !(durationFactor >= 0.25 && durationFactor <= 4)) {
        return 0;
    }
    const double length = std::round(inputFrames * durationFactor);
    if (length > maxOfflineFrames) return 0;
    return std::max(size_t{1}, static_cast<size_t>(length));
}

bool studio_vocal_stretch_render_offline(double sampleRate, size_t channels,
                                        StudioVocalStretchOptions options, const float *input,
                                        size_t inputFrames, double durationFactor, float *output,
                                        size_t outputCapacityFrames) {
    const size_t outputFrames = studio_vocal_stretch_offline_frame_count(inputFrames, durationFactor);
    if (!supportedFormat(sampleRate, channels) || !validOptions(options, sampleRate)
        || outputFrames == 0 || outputCapacityFrames < outputFrames
        || !validBuffers(input, inputFrames, output, outputFrames, channels)) {
        return false;
    }

    try {
        StretchEngine engine{0x5368};
        configure(engine, sampleRate, channels, false);
        applyOptions(engine, sampleRate, options);

        // Prime the analysis and synthesis windows. The input view supplies any
        // missing lookahead as zero, including for clips shorter than one window.
        const double playbackRate = static_cast<double>(inputFrames) / outputFrames;
        const auto preroll = static_cast<size_t>(engine.inputLatency()
            + std::lround(playbackRate * engine.outputLatency()));
        InterleavedInput paddedInput{input, inputFrames, channels};
        engine.outputSeek(paddedInput, static_cast<int>(preroll));
        paddedInput.offset = preroll;

        // End processing one hop before the clip ends. The engine finishes the
        // overlap-add in flush(), using the zero-padded input already supplied.
        const size_t tailFrames = std::min(outputFrames, static_cast<size_t>(engine.intervalSamples()));
        const size_t bodyFrames = outputFrames - tailFrames;
        for (size_t written = 0; written < bodyFrames;) {
            const size_t count = std::min(bodyFrames - written, offlineChunkFrames);
            const size_t nextInput = preroll + std::lround((written + count) * playbackRate);
            engine.process(paddedInput, static_cast<int>(nextInput - paddedInput.offset),
                           InterleavedOutput{output + written * channels, channels}, static_cast<int>(count));
            paddedInput.offset = nextInput;
            written += count;
        }
        engine.flush(InterleavedOutput{output + bodyFrames * channels, channels}, static_cast<int>(tailFrames));
        return true;
    } catch (...) {
        return false;
    }
}
