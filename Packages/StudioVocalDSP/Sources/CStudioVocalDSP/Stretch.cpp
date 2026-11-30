#include "StudioVocalStretch.h"
#include "Vendor/SignalsmithStretch/signalsmith-stretch.h"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <limits>
#include <random>
#include <vector>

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

namespace {

struct SampleAnchor {
    size_t source, destination;
};

bool sampleMap(double rate, size_t frames, const StudioVocalWarpAnchor *anchors, size_t count,
               std::vector<SampleAnchor> *samples, size_t &length) {
    if (!supportedFormat(rate, 1) || frames == 0 || frames > maxOfflineFrames) return false;
    if (count == 0) {
        if (samples) *samples = {{0, 0}, {frames, frames}};
        length = frames;
        return true;
    }
    if (!anchors || count < 2 || anchors[count - 1].kind != anchors[count - 2].kind) return false;
    if (samples) samples->reserve(count);
    const double duration = frames / rate;
    double sourceSeconds = -1, destinationSeconds = -1;
    SampleAnchor previous{};
    for (size_t i = 0; i < count; ++i) {
        const auto &anchor = anchors[i];
        if (!(anchor.src_sec >= 0 && anchor.src_sec <= duration && anchor.src_sec > sourceSeconds
              && anchor.dst_sec >= 0 && anchor.dst_sec > destinationSeconds
              && anchor.kind >= STUDIO_VOCAL_BREATH && anchor.kind <= STUDIO_VOCAL_VOWEL)) return false;
        const double destination = std::round(anchor.dst_sec * rate);
        if (destination > maxOfflineFrames) return false;
        const SampleAnchor next{static_cast<size_t>(std::round(anchor.src_sec * rate)),
                                static_cast<size_t>(destination)};
        if (next.source > frames || (i != 0 && (next.source <= previous.source ||
                                                next.destination <= previous.destination))) return false;
        if (samples) samples->push_back(next);
        sourceSeconds = anchor.src_sec;
        destinationSeconds = anchor.dst_sec;
        previous = next;
    }
    length = previous.destination;
    return true;
}

bool validPoints(const StudioVocalStretchPoint *points, size_t count, double duration) {
    if (count == 0) return true;
    if (!points || points[0].src_sec != 0) return false;
    double preceding = -1;
    for (size_t i = 0; i < count; ++i) {
        const auto &point = points[i];
        if (!(point.src_sec > preceding && point.src_sec <= duration
              && std::isfinite(point.semitones) && std::isfinite(point.formant_semitones))) return false;
        preceding = point.src_sec;
    }
    return true;
}

void applyCurve(StretchEngine &engine, StudioVocalWarpOptions options, const StudioVocalStretchPoint *points,
                size_t count, size_t &current, double sourceSeconds, double rate) {
    double pitch = 0, formants = 0;
    if (count > 0) {
        while (current + 1 < count && points[current + 1].src_sec <= sourceSeconds) ++current;
        const auto &left = points[current];
        pitch = left.semitones;
        formants = left.formant_semitones;
        if (current + 1 < count) {
            const auto &right = points[current + 1];
            const double fraction = (sourceSeconds - left.src_sec) / (right.src_sec - left.src_sec);
            pitch = std::lerp(pitch, right.semitones, fraction);
            formants = std::lerp(formants, right.formant_semitones, fraction);
        }
    }
    // Outside the FFT's usable range a larger shift cannot resolve another
    // frequency bin. Keep the library's internal bin-to-int casts representable.
    const double semitones = std::clamp(options.pitch_semitones + pitch, -180.0, 180.0);
    const double formantOctaves = std::clamp(std::log2(options.formant_factor) + formants / 12, -20.0, 20.0);
    engine.setTransposeSemitones(static_cast<float>(semitones), static_cast<float>(options.tonality_limit_hz / rate));
    engine.setFormantFactor(static_cast<float>(std::exp2(formantOctaves)), true);
}

}

size_t studio_vocal_warp_frame_count(double rate, size_t frames, const StudioVocalWarpAnchor *anchors, size_t count) {
    size_t length = 0;
    return sampleMap(rate, frames, anchors, count, nullptr, length) ? length : 0;
}

bool studio_vocal_warp_render(double rate, size_t channels, StudioVocalWarpOptions options,
                              const StudioVocalWarpAnchor *anchors, size_t anchorCount,
                              const StudioVocalStretchPoint *points, size_t pointCount,
                              const float *input, size_t inputFrames, float *output,
                              size_t outputStart, size_t outputFrames, bool (*cancelled)(void)) {
    if (!supportedFormat(rate, channels) || !std::isfinite(options.pitch_semitones)
        || !(options.tonality_limit_hz >= 0 && options.tonality_limit_hz <= rate / 2)
        || !(options.formant_factor > 0 && std::isfinite(options.formant_factor))
        || outputFrames == 0 || outputFrames > maxOfflineFrames ||
        !validBuffers(input, inputFrames, output, outputFrames, channels)
        || !validPoints(points, pointCount, inputFrames / rate)) return false;

    try {
        size_t length = 0;
        std::vector<SampleAnchor> samples;
        if (!sampleMap(rate, inputFrames, anchors, anchorCount, &samples, length)
            || outputStart > length || outputFrames > length - outputStart) return false;

        const auto first = samples.front();
        const auto last = samples.back();
        const size_t end = outputStart + outputFrames;
        const size_t start = std::max(first.destination, outputStart);
        if (cancelled && cancelled()) return false;
        std::fill_n(output, (std::min(start, end) - outputStart) * channels, 0.0f);
        if (end <= start) return true;

        const bool unitWarp = std::all_of(samples.begin(), samples.end(), [first](SampleAnchor anchor) {
            return anchor.source - first.source == anchor.destination - first.destination;
        });
        const bool unshifted = options.pitch_semitones == 0 && options.formant_factor == 1
            && (pointCount == 0 || std::all_of(points, points + pointCount, [](StudioVocalStretchPoint point) {
                return point.semitones == 0 && point.formant_semitones == 0;
            }));
        if (unitWarp && unshifted) {
            for (size_t dst = start; dst < end; ++dst) {
                if (cancelled && dst % offlineChunkFrames == 0 && cancelled()) return false;
                const size_t src = first.source + dst - first.destination;
                for (size_t channel = 0; channel < channels; ++channel) {
                    const float sample = input[src * channels + channel];
                    output[(dst - outputStart) * channels + channel] = std::isfinite(sample) ? sample : 0;
                }
            }
            return true;
        }

        StretchEngine engine{0x5368};
        if (options.vocal_mode) configure(engine, rate, channels, false);
        else engine.presetDefault(static_cast<int>(channels), static_cast<float>(rate));
        const size_t hop = engine.intervalSamples();
        const size_t delay = engine.outputLatency();
        const size_t inputLookahead = engine.inputLatency();
        const size_t sampleLimit = last.source - first.source + inputLookahead + engine.seekLength();
        std::vector<float> scratch(hop * channels);
        InterleavedInput source{input + first.source * channels, last.source - first.source, channels};

        const auto playbackRate = [](SampleAnchor left, SampleAnchor right) {
            return static_cast<double>(right.source - left.source) / (right.destination - left.destination);
        };
        // Seed the first analysis window with its input lookahead. After that,
        // move its center along the piecewise-linear source map and discard the
        // synthesis latency. The model sees one continuous signal at each anchor.
        engine.seek(source, engine.inputLatency(), playbackRate(first, samples[1]));
        source.offset = inputLookahead;
        size_t segment = 0, control = 0;
        for (size_t at = first.destination; at < end + delay;) {
            if (cancelled && cancelled()) return false;
            while (segment + 2 < samples.size() && at >= samples[segment + 1].destination) ++segment;
            const auto left = samples[segment];
            const auto right = samples[segment + 1];
            const double speed = playbackRate(left, right);
            const size_t next = std::min(at + hop, at < right.destination ? right.destination : last.destination + delay);
            const size_t count = next - at;
            const double sourceFrame = left.source + (at - left.destination) * speed;
            applyCurve(engine, options, points, pointCount, control, std::min(sourceFrame, double(last.source)) / rate, rate);
            const double nextSource = (left.source - first.source) + (next - left.destination) * speed;
            const size_t consumed = static_cast<size_t>(std::min<double>(sampleLimit, inputLookahead + std::round(nextSource)));
            engine.process(source, static_cast<int>(consumed - source.offset),
                           InterleavedOutput{scratch.data(), channels}, static_cast<int>(count));
            source.offset = consumed;
            const size_t copyStart = std::max(at, start + delay);
            const size_t copyEnd = std::min(next, end + delay);
            if (copyStart < copyEnd) {
                const size_t copied = (copyEnd - copyStart) * channels;
                const float *from = scratch.data() + (copyStart - at) * channels;
                if (!std::all_of(from, from + copied, [](float value) { return std::isfinite(value); })) return false;
                std::copy_n(from, copied, output + (copyStart - delay - outputStart) * channels);
            }
            at = next;
        }
        return true;
    } catch (...) {
        return false;
    }
}
