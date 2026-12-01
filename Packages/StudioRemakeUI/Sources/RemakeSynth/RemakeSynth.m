#import "RemakeSynth.h"
#include <math.h>
#include <stdatomic.h>

enum { MaxVoices = 64 };
static const float TwoPi = 6.28318530718f;
_Static_assert(ATOMIC_BOOL_LOCK_FREE == 2, "Completion flag must be lock-free.");

typedef struct {
    uint64_t startFrame;
    uint64_t releaseFrame;
    uint64_t endFrame;
    float phaseStep;
    float gain;
    float attackFrames;
    RemakeVoice voice;
} ScheduledNote;

typedef struct {
    const ScheduledNote *note;
    float phase;
    float previousNoise;
    uint32_t noise;
} Voice;

typedef struct {
    atomic_bool finished;
    uint64_t frame;
    size_t noteCount;
    size_t nextNote;
    size_t voiceCount;
    float sampleRate;
    Voice voices[MaxVoices];
    ScheduledNote notes[];
} SynthState;

static bool ScheduleNote(ScheduledNote *event, RemakeSynthNote note, double sampleRate) {
    const double limit = (double)(UINT64_MAX / 2) / sampleRate;
    if (!isfinite(note.startSeconds) || !isfinite(note.durationSeconds) ||
        note.startSeconds < 0 || note.durationSeconds < 0 ||
        note.startSeconds + note.durationSeconds >= limit) {
        return false;
    }

    double frequency = 440.0 * exp2(((double)note.pitch - 69) / 12);
    double gate = fmax(note.durationSeconds, 0.006);
    double attack = 0.004;
    double release = 0.15;
    float gain = 0.25f;
    switch (note.voice) {
        case RemakeVoicePiano: break;
        case RemakeVoiceSubBass: release = 0.06; attack = 0.008; gain = 0.46f; break;
        case RemakeVoiceKick: frequency = 48; gate = 0; release = 0.18; attack = 0.001; gain = 0.68f; break;
        case RemakeVoiceSnare: frequency = 178; gate = 0; release = 0.13; attack = 0.001; gain = 0.49f; break;
        case RemakeVoiceHiHat: gate = 0; release = 0.07; attack = 0.001; gain = 0.23f; break;
        case RemakeVoicePercussion: frequency = 290; gate = 0; release = 0.085; attack = 0.001; gain = 0.39f; break;
    }

    event->voice = note.voice;
    event->startFrame = (uint64_t)llround(note.startSeconds * sampleRate);
    event->releaseFrame = event->startFrame + (uint64_t)llround(gate * sampleRate);
    event->endFrame = event->releaseFrame + (uint64_t)ceil(release * sampleRate);
    event->phaseStep = (float)(TwoPi * frequency / sampleRate);
    event->attackFrames = (float)(attack * sampleRate);
    event->gain = gain * ((float)note.velocity / 127);
    return true;
}

static float Noise(Voice *voice) {
    uint32_t bits = voice->noise;
    bits ^= bits << 13;
    bits ^= bits >> 17;
    bits ^= bits << 5;
    voice->noise = bits;
    return (float)(bits >> 8) / 8388608.0f - 1.0f;
}

static float VoiceSample(Voice *voice, uint64_t frame, float sampleRate) {
    const ScheduledNote *note = voice->note;
    const float ageFrames = (float)(frame - note->startFrame);
    const float age = ageFrames / sampleRate;
    float envelope = fminf(1, ageFrames / note->attackFrames);
    if (frame >= note->releaseFrame) {
        float remaining = (float)(note->endFrame - frame) / (float)(note->endFrame - note->releaseFrame);
        envelope *= remaining * remaining;
    }

    const float phase = voice->phase;
    float step = note->phaseStep;
    float sample;
    switch (note->voice) {
        case RemakeVoicePiano: {
            float transient = 1 / (1 + 16 * age);
            sample = sinf(phase);
            if (step < TwoPi / 4) {
                sample += (0.10f + 0.17f * transient) * sinf(2 * phase);
            }
            if (step < TwoPi / 6) {
                sample += 0.10f * transient * sinf(3 * phase);
            }
            envelope *= 0.35f + 0.65f / (1 + 2.4f * age);
            break;
        }
        case RemakeVoiceSubBass:
            sample = sinf(phase);
            break;
        case RemakeVoiceKick: {
            float sweep = 1 / (1 + 180 * age);
            step *= 1 + 2.8f * sweep * sweep;
            sample = sinf(phase) + 0.1f * sweep * Noise(voice);
            break;
        }
        case RemakeVoiceSnare:
            sample = 0.73f * Noise(voice) + 0.27f * sinf(phase) / (1 + 45 * age);
            break;
        case RemakeVoiceHiHat: {
            float noise = Noise(voice);
            sample = 0.68f * (noise - voice->previousNoise);
            voice->previousNoise = noise;
            break;
        }
        case RemakeVoicePercussion:
            sample = 0.55f * sinf(phase) + 0.45f * Noise(voice);
            break;
    }

    voice->phase = phase + step;
    if (voice->phase >= TwoPi) { voice->phase -= TwoPi; }
    return sample * envelope * note->gain;
}

static void StartVoice(SynthState *state, const ScheduledNote *note) {
    size_t slot;
    if (state->voiceCount < MaxVoices) {
        slot = state->voiceCount++;
    } else {
        // Prefer reusing the voice closest to the end of its envelope.
        slot = 0;
        for (size_t i = 1; i < MaxVoices; ++i) {
            if (state->voices[i].note->endFrame < state->voices[slot].note->endFrame) { slot = i; }
        }
    }
    const uint32_t seed = (uint32_t)(note - state->notes) + 1;
    state->voices[slot] = (Voice){.note = note, .noise = seed * 2654435761u};
}

static bool Render(SynthState *state, float *output, uint32_t frameCount) {
    bool audible = false;
    for (uint32_t i = 0; i < frameCount; ++i) {
        const uint64_t frame = state->frame;
        while (state->nextNote < state->noteCount && state->notes[state->nextNote].startFrame <= frame) {
            StartVoice(state, &state->notes[state->nextNote++]);
        }

        float mix = 0;
        for (size_t v = 0; v < state->voiceCount;) {
            Voice *voice = &state->voices[v];
            if (frame >= voice->note->endFrame) {
                *voice = state->voices[--state->voiceCount];
            } else {
                mix += VoiceSample(voice, frame, state->sampleRate);
                ++v;
            }
        }
        if (state->nextNote == state->noteCount && state->voiceCount == 0) {
            memset(output + i, 0, (frameCount - i) * sizeof(*output));
            atomic_store_explicit(&state->finished, true, memory_order_relaxed);
            break;
        }
        output[i] = mix / (1 + fabsf(mix));
        audible |= mix != 0;
        ++state->frame;
    }
    return audible;
}

@implementation RemakeMIDIRenderer {
    SynthState *_state;
    AVAudioFormat *_format;
}

- (nullable instancetype)initWithNotes:(const RemakeSynthNote *)notes
                                 count:(NSUInteger)count
                                format:(AVAudioFormat *)format {
    self = [super init];
    if (!self) { return nil; }
    if (count > (SIZE_MAX - sizeof(SynthState)) / sizeof(ScheduledNote)) {
#if !__has_feature(objc_arc)
        [self release];
#endif
        return nil;
    }
    _state = calloc(1, sizeof(SynthState) + count * sizeof(ScheduledNote));
    if (!_state) {
#if !__has_feature(objc_arc)
        [self release];
#endif
        return nil;
    }
    atomic_init(&_state->finished, false);
    _state->sampleRate = (float)format.sampleRate;
    uint64_t currentFrame = UINT64_MAX;
    size_t startsAtFrame = 0;
    for (size_t i = 0; i < count; ++i) {
        ScheduledNote event;
        if (!ScheduleNote(&event, notes[i], format.sampleRate)) {
#if !__has_feature(objc_arc)
            [self release];
#endif
            return nil;
        }
        if (event.startFrame != currentFrame) {
            currentFrame = event.startFrame;
            startsAtFrame = 0;
        }
        // Bound callback work for unusually dense MIDI at a single sample.
        if (startsAtFrame == MaxVoices) { continue; }
        _state->notes[_state->noteCount++] = event;
        ++startsAtFrame;
    }
#if __has_feature(objc_arc)
    _format = format;
#else
    _format = [format retain];
#endif
    return self;
}

- (AVAudioSourceNode *)sourceNode {
    // The block owns the renderer. Its invocation only dereferences the C state.
    AVAudioSourceNode *node = [[AVAudioSourceNode alloc] initWithFormat:_format
        renderBlock:^OSStatus(BOOL *silence, const AudioTimeStamp *time, AVAudioFrameCount count, AudioBufferList *output) {
            if (output->mNumberBuffers != 1 || !output->mBuffers[0].mData) { return kAudio_ParamError; }
            *silence = !Render(self->_state, output->mBuffers[0].mData, count);
            return noErr;
        }];
#if __has_feature(objc_arc)
    return node;
#else
    return [node autorelease];
#endif
}

- (BOOL)isFinished {
    return atomic_load_explicit(&_state->finished, memory_order_relaxed);
}

- (void)dealloc {
    free(_state);
#if !__has_feature(objc_arc)
    [_format release];
    [super dealloc];
#endif
}

@end
