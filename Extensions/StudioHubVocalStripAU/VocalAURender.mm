#import "VocalAURender.h"

#include "VocalPhaseMeter.hpp"

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstddef>
#include <memory>
#include <vector>
#if defined(__aarch64__)
#include <arm_neon.h>
#endif

namespace {

struct StereoBufferList {
    UInt32 mNumberBuffers = 0;
    AudioBuffer mBuffers[2]{};
};
static_assert(offsetof(StereoBufferList, mBuffers) == offsetof(AudioBufferList, mBuffers));

AudioBuffer *buffers(AudioBufferList *list) noexcept {
    return reinterpret_cast<AudioBuffer *>(reinterpret_cast<std::byte *>(list) + offsetof(AudioBufferList, mBuffers));
}

void deinterleave(const float *source, float *left, float *right, UInt32 frames) noexcept {
    UInt32 i = 0;
#if defined(__aarch64__)
    for (; i + 4 <= frames; i += 4) {
        const auto stereo = vld2q_f32(source + 2 * i);
        vst1q_f32(left + i, stereo.val[0]);
        vst1q_f32(right + i, stereo.val[1]);
    }
#endif
    for (; i < frames; ++i) {
        left[i] = source[2 * i];
        right[i] = source[2 * i + 1];
    }
}

void interleave(const float *left, const float *right, float *dest, UInt32 frames) noexcept {
    UInt32 i = 0;
#if defined(__aarch64__)
    for (; i + 4 <= frames; i += 4) {
        const float32x4x2_t stereo{vld1q_f32(left + i), vld1q_f32(right + i)};
        vst2q_f32(dest + 2 * i, stereo);
    }
#endif
    for (; i < frames; ++i) {
        dest[2 * i] = left[i];
        dest[2 * i + 1] = right[i];
    }
}

struct Layout {
    UInt32 buffers, width;

    Layout(UInt32 channels, bool interleaved)
        : buffers(interleaved ? 1 : channels), width(interleaved ? channels : 1) {}

    UInt32 byteSize(UInt32 frames) const noexcept { return frames * width * sizeof(float); }
};

struct Storage {
    const UInt32 channels, maximumFrames;
    const Layout input, output;
    StereoBufferList pullList;
    std::vector<float> inputMemory, outputMemory, planar;

    Storage(UInt32 channels, UInt32 frames, bool inputInterleaved, bool outputInterleaved)
        : channels(channels), maximumFrames(frames),
          input(channels, inputInterleaved), output(channels, outputInterleaved),
          inputMemory(size_t{channels} * frames), outputMemory(inputMemory.size()), planar(inputMemory.size()) {}

    float *left() noexcept { return planar.data(); }
    float *right() noexcept { return channels == 2 ? planar.data() + maximumFrames : nullptr; }

    OSStatus pull(AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time, UInt32 frames,
                  AURenderPullInputBlock __unsafe_unretained pullInput) noexcept {
        pullList.mNumberBuffers = input.buffers;
        for (UInt32 i = 0; i < input.buffers; ++i) {
            pullList.mBuffers[i] = {input.width, input.byteSize(frames), inputMemory.data() + size_t{i} * maximumFrames};
        }
        *flags &= ~kAudioUnitRenderAction_OutputIsSilence;
        const auto status = pullInput(flags, time, frames, 0, reinterpret_cast<AudioBufferList *>(&pullList));
        if (status != noErr) return status;
        if (*flags & kAudioUnitRenderAction_OutputIsSilence) {
            std::fill_n(left(), frames, 0.0f);
            if (right()) std::fill_n(right(), frames, 0.0f);
            return noErr;
        }
        if (pullList.mNumberBuffers != input.buffers) return kAudioUnitErr_FormatNotSupported;
        for (UInt32 i = 0; i < input.buffers; ++i) {
            const auto &buffer = pullList.mBuffers[i];
            if (!buffer.mData || buffer.mDataByteSize < input.byteSize(frames) || buffer.mNumberChannels != input.width) {
                return kAudio_ParamError;
            }
        }
        const auto *source = static_cast<const float *>(pullList.mBuffers[0].mData);
        if (input.width == 2) {
            deinterleave(source, left(), right(), frames);
        } else {
            std::copy_n(source, frames, left());
            if (right()) std::copy_n(static_cast<const float *>(pullList.mBuffers[1].mData), frames, right());
        }
        return noErr;
    }

    OSStatus write(AudioBufferList *list, UInt32 frames) noexcept {
        if (list->mNumberBuffers != output.buffers) return kAudioUnitErr_FormatNotSupported;
        auto *out = buffers(list);
        for (UInt32 i = 0; i < output.buffers; ++i) {
            auto &buffer = out[i];
            if (!buffer.mData) buffer.mData = outputMemory.data() + size_t{i} * maximumFrames;
            else if (buffer.mDataByteSize < output.byteSize(frames)) return kAudio_ParamError;
            buffer.mNumberChannels = output.width;
            buffer.mDataByteSize = output.byteSize(frames);
        }
        auto *destination = static_cast<float *>(out[0].mData);
        if (output.width == 2) {
            interleave(left(), right(), destination, frames);
        } else {
            std::copy_n(left(), frames, destination);
            if (right()) std::copy_n(right(), frames, static_cast<float *>(out[1].mData));
        }
        return noErr;
    }
};

struct Renderer {
    struct PreparedPreset {
        std::unique_ptr<StudioVocalPresetProcessor, decltype(&studio_vocal_preset_processor_destroy)>
            processor{nullptr, studio_vocal_preset_processor_destroy};
    };

    static_assert(std::atomic<PreparedPreset *>::is_always_lock_free &&
                  std::atomic<double>::is_always_lock_free && std::atomic<bool>::is_always_lock_free);
    std::unique_ptr<StudioVocalStrip, decltype(&studio_vocal_destroy)> strip{studio_vocal_create(), studio_vocal_destroy};
    std::unique_ptr<Storage> storage;
    VocalPhaseMeter meter;
    std::atomic<PreparedPreset *> pendingPreset{nullptr}, retiredPreset{nullptr};
    PreparedPreset *activePreset = nullptr;
    std::atomic<double> presetTail{-1};
    std::atomic<bool> resetPreset{false};

    ~Renderer() { releasePresets(); }

    void publish(std::unique_ptr<PreparedPreset> preset) noexcept {
        delete retiredPreset.exchange(nullptr, std::memory_order_acq_rel);
        const auto *processor = preset->processor.get();
        const double tail = processor ? studio_vocal_preset_tail(processor) : -1;
        delete pendingPreset.exchange(preset.release(), std::memory_order_acq_rel);
        presetTail.store(tail, std::memory_order_release);
    }

    void releasePresets() noexcept {
        delete pendingPreset.exchange(nullptr);
        delete retiredPreset.exchange(nullptr);
        delete activePreset;
        activePreset = nullptr;
        presetTail.store(-1, std::memory_order_relaxed);
        resetPreset.store(false, std::memory_order_relaxed);
    }

    void beginPresetBlock() noexcept {
        if (!retiredPreset.load(std::memory_order_acquire)) {
            if (auto *next = pendingPreset.exchange(nullptr, std::memory_order_acq_rel)) {
                if (activePreset) retiredPreset.store(activePreset, std::memory_order_release);
                activePreset = next;
                if (!next->processor) studio_vocal_request_reset(strip.get());
            }
        }
        if (resetPreset.exchange(false, std::memory_order_acq_rel) && activePreset) {
            studio_vocal_preset_reset(activePreset->processor.get());
        }
    }

    static UInt32 offsetFor(const AudioTimeStamp *time, AUEventSampleTime requested,
                           UInt32 previous, UInt32 frames) noexcept {
        const bool immediate = requested >= AUEventSampleTimeImmediate
            && requested <= AUEventSampleTimeImmediate + frames;
        double offset = immediate ? static_cast<double>(requested - AUEventSampleTimeImmediate) : 0.0;
        if (!immediate && (time->mFlags & kAudioTimeStampSampleTimeValid)) {
            offset = static_cast<double>(requested) - time->mSampleTime;
        }
        return static_cast<UInt32>(std::clamp(std::isfinite(offset) ? offset : 0.0,
                                              static_cast<double>(previous), static_cast<double>(frames)));
    }

    AUAudioUnitStatus render(AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time,
                             UInt32 frames, NSInteger bus, AudioBufferList *output,
                             const AURenderEvent *event,
                             AURenderPullInputBlock __unsafe_unretained pullInput) noexcept {
        if (!storage) return kAudioUnitErr_Uninitialized;
        if (bus != 0) return kAudioUnitErr_InvalidElement;
        if (frames > storage->maximumFrames) return kAudioUnitErr_TooManyFramesToProcess;
        if (frames != 0) {
            if (!pullInput) return kAudioUnitErr_NoConnection;
            const auto status = storage->pull(flags, time, frames, pullInput);
            if (status != noErr) return status;
        }

        float *const left = storage->left();
        float *const right = storage->right();
        const float inputPeak = VocalPhaseMeter::peak(left, right, frames);
        beginPresetBlock();
        auto *processor = activePreset ? activePreset->processor.get() : nullptr;
        auto renderSlice = [&](UInt32 start, UInt32 end) {
            if (processor) {
                const bool bypass = studio_vocal_get_parameter(strip.get(), STUDIO_VOCAL_BYPASS) > 0;
                return studio_vocal_preset_process(processor, left + start, right ? right + start : nullptr, end - start, bypass);
            }
            return studio_vocal_process(strip.get(), left + start, right ? right + start : nullptr, end - start);
        };
        UInt32 position = 0;
        bool hasOutput = false;
        for (; event; event = event->head.next) {
            const bool ramp = event->head.eventType == AURenderEventParameterRamp;
            if ((!ramp && event->head.eventType != AURenderEventParameter) ||
                event->parameter.parameterAddress >= STUDIO_VOCAL_PARAMETER_COUNT) continue;
            const UInt32 next = offsetFor(time, event->head.eventSampleTime, position, frames);
            hasOutput |= renderSlice(position, next);
            position = next;
            studio_vocal_schedule_parameter(strip.get(), static_cast<uint32_t>(event->parameter.parameterAddress),
                                            event->parameter.value, ramp ? event->parameter.rampDurationSampleFrames : 0);
        }
        hasOutput |= renderSlice(position, frames);
        meter.submit(inputPeak, left, right, frames);
        if (hasOutput) *flags &= ~kAudioUnitRenderAction_OutputIsSilence;
        else *flags |= kAudioUnitRenderAction_OutputIsSilence;
        return storage->write(output, frames);
    }
};
}

struct VocalAURender {
    std::shared_ptr<Renderer> renderer;
};

StudioVocalStrip *VocalAUStrip(VocalAURender *render) { return render->renderer->strip.get(); }
float VocalAUCorrelation(VocalAURender *render) { return render->renderer->meter.correlation(); }
void VocalAUPollIPC(VocalAURender *render, const char *socketPath) { render->renderer->meter.pollIPC(socketPath); }

bool VocalAULoadPreset(VocalAURender *render, const StudioVocalPreset *preset, const char *modelRoot,
                      double rate, char *error, size_t capacity) {
    auto &renderer = *render->renderer;
    if (!renderer.storage) return false;
    try {
        auto prepared = std::make_unique<Renderer::PreparedPreset>();
        auto *processor = studio_vocal_preset_prepare(preset, modelRoot, rate, renderer.storage->channels,
                                                      renderer.storage->maximumFrames, error, capacity);
        if (!processor) return false;
        prepared->processor.reset(processor);
        renderer.publish(std::move(prepared));
        return true;
    } catch (...) {
        return false;
    }
}

bool VocalAUUseManualPreset(VocalAURender *render) {
    try {
        render->renderer->publish(std::make_unique<Renderer::PreparedPreset>());
        return true;
    } catch (...) {
        return false;
    }
}

void VocalAUReclaimPreset(VocalAURender *render) {
    delete render->renderer->retiredPreset.exchange(nullptr, std::memory_order_acq_rel);
}

double VocalAUTailTime(VocalAURender *render) {
    auto &renderer = *render->renderer;
    const double tail = renderer.presetTail.load(std::memory_order_acquire);
    return tail >= 0 ? tail : studio_vocal_tail_time(renderer.strip.get());
}

bool VocalAUPrepare(VocalAURender *render, double rate, UInt32 channels, UInt32 maxFrames,
                    bool interleavedInput, bool interleavedOutput) {
    if ((channels != 1 && channels != 2) || maxFrames == 0 || maxFrames > (1 << 20)) return false;
    auto &renderer = *render->renderer;
    if (renderer.storage) return false;
    try {
        auto storage = std::make_unique<Storage>(channels, maxFrames, interleavedInput, interleavedOutput);
        if (!studio_vocal_prepare(renderer.strip.get(), rate, channels, maxFrames)) return false;
        renderer.storage = std::move(storage);
        return true;
    } catch (...) {
        VocalAURelease(render);
        return false;
    }
}

void VocalAURelease(VocalAURender *render) {
    auto &renderer = *render->renderer;
    renderer.meter.stop();
    renderer.releasePresets();
    renderer.storage.reset();
    studio_vocal_release(renderer.strip.get());
}

void VocalAUConnectParameters(VocalAURender *render, AUParameterTree *tree) {
    const auto owner = render->renderer;
    tree.implementorValueObserver = ^(AUParameter * __unsafe_unretained parameter, AUValue value) {
        studio_vocal_set_parameter(owner->strip.get(), static_cast<uint32_t>(parameter.address), value);
    };
    tree.implementorValueProvider = ^AUValue(AUParameter * __unsafe_unretained parameter) {
        return studio_vocal_get_parameter(owner->strip.get(), static_cast<uint32_t>(parameter.address));
    };
}

@implementation StudioHubVocalNativeUnit {
    VocalAURender *_vocalRender;
    AUInternalRenderBlock _nativeRender;
}

- (instancetype)initWithComponentDescription:(AudioComponentDescription)description
                                     options:(AudioComponentInstantiationOptions)options
                                       error:(NSError **)error {
    self = [super initWithComponentDescription:description options:options error:error];
    if (!self) return nil;
    try {
        auto owner = std::make_shared<Renderer>();
        if (!owner->strip) throw std::bad_alloc();
        _vocalRender = new VocalAURender{owner};
        // Only copying/destroying these blocks changes ownership. Calls use raw native state.
        _nativeRender = ^AUAudioUnitStatus(AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time,
                                          AUAudioFrameCount frames, NSInteger bus, AudioBufferList *output,
                                          const AURenderEvent *event, AURenderPullInputBlock __unsafe_unretained pullInput) {
            return owner->render(flags, time, frames, bus, output, event, pullInput);
        };
    } catch (...) {
        if (error) *error = [NSError errorWithDomain:NSOSStatusErrorDomain code:kAudio_MemFullError userInfo:nil];
        return nil;
    }
    return self;
}

- (VocalAURender *)vocalRender { return _vocalRender; }
- (AUInternalRenderBlock)internalRenderBlock { return _nativeRender; }
- (void)reset {
    [super reset];
    studio_vocal_request_reset(VocalAUStrip(_vocalRender));
    _vocalRender->renderer->resetPreset.store(true, std::memory_order_release);
}
- (void)dealloc { delete _vocalRender; }

@end
