#import "StudioHubAURender.h"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <new>
#include <vector>

namespace {
struct StereoBufferList {
    UInt32 mNumberBuffers = 0;
    AudioBuffer mBuffers[2]{};
};
static_assert(offsetof(StereoBufferList, mBuffers) == offsetof(AudioBufferList, mBuffers));

AudioBuffer *buffers(AudioBufferList *list) {
    return reinterpret_cast<AudioBuffer *>(reinterpret_cast<std::byte *>(list) + offsetof(AudioBufferList, mBuffers));
}

struct BusFormat {
    UInt32 buffers;
    UInt32 channelsPerBuffer;

    BusFormat(UInt32 channels, bool interleaved)
        : buffers(interleaved ? 1 : channels), channelsPerBuffer(interleaved ? channels : 1) {}

    UInt32 bytes(UInt32 frames) const {
        return frames * channelsPerBuffer * static_cast<UInt32>(sizeof(float));
    }
};

struct AudioStorage {
    const UInt32 channels;
    const UInt32 maxFrames;
    const BusFormat input;
    const BusFormat output;
    StereoBufferList inputList;
    std::vector<float> inputSamples;
    std::vector<float> workingSamples;
    std::vector<float> outputSamples;

    AudioStorage(UInt32 channels, UInt32 maxFrames, bool inputInterleaved, bool outputInterleaved)
        : channels(channels), maxFrames(maxFrames), input(channels, inputInterleaved),
          output(channels, outputInterleaved), inputSamples(size_t{channels} * maxFrames),
          workingSamples(inputSamples.size()), outputSamples(inputSamples.size()) {}

    OSStatus pull(AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time, UInt32 frames,
                  AURenderPullInputBlock __unsafe_unretained pullInput) {
        inputList.mNumberBuffers = input.buffers;
        for (UInt32 index = 0; index < input.buffers; ++index) {
            inputList.mBuffers[index] = {
                input.channelsPerBuffer, input.bytes(frames), inputSamples.data() + size_t{index} * maxFrames,
            };
        }
        *flags &= ~kAudioUnitRenderAction_OutputIsSilence;
        const OSStatus status = pullInput(flags, time, frames, 0, reinterpret_cast<AudioBufferList *>(&inputList));
        if (status != noErr) {
            return status;
        }

        float *work = workingSamples.data();
        if (*flags & kAudioUnitRenderAction_OutputIsSilence) {
            std::fill_n(work, size_t{channels} * frames, 0.0f);
            return noErr;
        }
        if (inputList.mNumberBuffers != input.buffers) {
            return kAudioUnitErr_FormatNotSupported;
        }
        for (UInt32 index = 0; index < input.buffers; ++index) {
            const auto &buffer = inputList.mBuffers[index];
            if (!buffer.mData || buffer.mDataByteSize < input.bytes(frames)) {
                return kAudio_ParamError;
            }
        }
        const auto *left = static_cast<const float *>(inputList.mBuffers[0].mData);
        if (input.buffers == 1) {
            std::copy_n(left, size_t{channels} * frames, work);
        } else {
            const auto *right = static_cast<const float *>(inputList.mBuffers[1].mData);
            for (UInt32 frame = 0; frame < frames; ++frame) {
                work[2 * frame] = left[frame];
                work[2 * frame + 1] = right[frame];
            }
        }
        return noErr;
    }

    OSStatus write(AudioBufferList *list, UInt32 frames) {
        if (list->mNumberBuffers != output.buffers) {
            return kAudioUnitErr_FormatNotSupported;
        }
        AudioBuffer *out = buffers(list);
        for (UInt32 index = 0; index < output.buffers; ++index) {
            auto &buffer = out[index];
            if (!buffer.mData) {
                buffer.mData = outputSamples.data() + size_t{index} * maxFrames;
            } else if (buffer.mDataByteSize < output.bytes(frames)) {
                return kAudio_ParamError;
            }
            buffer.mNumberChannels = output.channelsPerBuffer;
            buffer.mDataByteSize = output.bytes(frames);
        }
        const float *work = workingSamples.data();
        auto *left = static_cast<float *>(out[0].mData);
        if (output.buffers == 1) {
            std::copy_n(work, size_t{channels} * frames, left);
        } else {
            auto *right = static_cast<float *>(out[1].mData);
            for (UInt32 frame = 0; frame < frames; ++frame) {
                left[frame] = work[2 * frame];
                right[frame] = work[2 * frame + 1];
            }
        }
        return noErr;
    }
};

struct Renderer {
    std::unique_ptr<StudioDSPEffect, decltype(&studio_dsp_effect_destroy)> effect{
        studio_dsp_effect_create(), studio_dsp_effect_destroy,
    };
    std::unique_ptr<AudioStorage> storage;

    AUAudioUnitStatus render(AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time,
                             UInt32 frames, NSInteger outputBus, AudioBufferList *output,
                             const AURenderEvent *event, AURenderPullInputBlock __unsafe_unretained pullInput) {
        if (!storage) {
            return kAudioUnitErr_Uninitialized;
        }
        if (outputBus != 0) {
            return kAudioUnitErr_InvalidElement;
        }
        if (frames > storage->maxFrames) {
            return kAudioUnitErr_TooManyFramesToProcess;
        }
        if (frames != 0) {
            if (!pullInput) {
                return kAudioUnitErr_NoConnection;
            }
            const auto status = storage->pull(flags, time, frames, pullInput);
            if (status != noErr) {
                return status;
            }
        }

        float *audio = storage->workingSamples.data();
        size_t position = 0;
        bool hasOutput = false;
        for (; event; event = event->head.next) {
            if (event->head.eventType != AURenderEventParameter
                && event->head.eventType != AURenderEventParameterRamp) {
                continue;
            }
            const auto sampleTime = event->head.eventSampleTime;
            const bool immediate = sampleTime >= AUEventSampleTimeImmediate
                && sampleTime < AUEventSampleTimeImmediate + frames;
            const double relativeTime = static_cast<double>(sampleTime) - time->mSampleTime;
            const double offset = immediate ? static_cast<double>(sampleTime - AUEventSampleTimeImmediate)
                                            : (std::isfinite(relativeTime) ? relativeTime : 0);
            const auto next = static_cast<size_t>(std::clamp(offset, static_cast<double>(position),
                                                             static_cast<double>(frames)));
            hasOutput |= studio_dsp_effect_process(effect.get(), audio + position * storage->channels, next - position);
            position = next;
            // All six parameters are discrete. Apply the target at the event timestamp.
            studio_dsp_effect_set_parameter(effect.get(), event->parameter.parameterAddress, event->parameter.value);
        }
        hasOutput |= studio_dsp_effect_process(effect.get(), audio + position * storage->channels, frames - position);
        if (hasOutput) {
            *flags &= ~kAudioUnitRenderAction_OutputIsSilence;
        } else {
            *flags |= kAudioUnitRenderAction_OutputIsSilence;
        }
        return storage->write(output, frames);
    }
};
}

struct StudioHubAURender {
    std::shared_ptr<Renderer> renderer;
};

static StudioHubAURender *createRender() {
    try {
        auto renderer = std::make_shared<Renderer>();
        return renderer->effect ? new StudioHubAURender{std::move(renderer)} : nullptr;
    } catch (const std::bad_alloc &) {
        return nullptr;
    }
}

StudioDSPEffect *StudioHubAUEffect(StudioHubAURender *render) { return render->renderer->effect.get(); }

bool StudioHubAUPrepare(StudioHubAURender *render, uint32_t rate, uint32_t channels, uint32_t maxFrames,
                        bool inputInterleaved, bool outputInterleaved) {
    if ((channels != 1 && channels != 2) || maxFrames == 0 || maxFrames > UINT32_MAX / (channels * sizeof(float))) {
        return false;
    }
    try {
        auto storage = std::make_unique<AudioStorage>(channels, maxFrames, inputInterleaved, outputInterleaved);
        if (!studio_dsp_effect_prepare(StudioHubAUEffect(render), rate, channels)) {
            return false;
        }
        render->renderer->storage = std::move(storage);
        return true;
    } catch (const std::bad_alloc &) {
        return false;
    }
}

void StudioHubAURelease(StudioHubAURender *render) {
    render->renderer->storage.reset();
    studio_dsp_effect_release(StudioHubAUEffect(render));
}

static AUInternalRenderBlock makeRenderBlock(StudioHubAURender *render) {
    const auto renderer = render->renderer;
    return ^AUAudioUnitStatus(AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time, AUAudioFrameCount frames,
                              NSInteger outputBus, AudioBufferList *output, const AURenderEvent *event,
                              AURenderPullInputBlock __unsafe_unretained pullInput) {
        // The block owns the renderer. Invoking it performs no reference counting.
        return renderer->render(flags, time, frames, outputBus, output, event, pullInput);
    };
}

@implementation StudioHubNativeAudioUnit {
    StudioHubAURender *_studioRender;
    AUInternalRenderBlock _nativeBlock;
}

- (instancetype)initWithComponentDescription:(AudioComponentDescription)description
                                     options:(AudioComponentInstantiationOptions)options
                                       error:(NSError **)error {
    self = [super initWithComponentDescription:description options:options error:error];
    if (!self) {
        return nil;
    }
    _studioRender = createRender();
    if (!_studioRender) {
        if (error) {
            *error = [NSError errorWithDomain:NSOSStatusErrorDomain code:kAudio_MemFullError userInfo:nil];
        }
        return nil;
    }
    _nativeBlock = makeRenderBlock(_studioRender);
    return self;
}

- (StudioHubAURender *)studioRender { return _studioRender; }

- (AUInternalRenderBlock)internalRenderBlock { return _nativeBlock; }

- (void)dealloc { delete _studioRender; }

@end

void StudioHubAUConnectParameters(StudioHubAURender *render, AUParameterTree *tree) {
    const auto renderer = render->renderer;
    tree.implementorValueObserver = ^(AUParameter * __unsafe_unretained parameter, AUValue value) {
        studio_dsp_effect_set_parameter(renderer->effect.get(), parameter.address, value);
    };
    tree.implementorValueProvider = ^AUValue(AUParameter * __unsafe_unretained parameter) {
        return studio_dsp_effect_get_parameter(renderer->effect.get(), parameter.address);
    };
}
