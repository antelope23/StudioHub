#ifndef STUDIO_VOCAL_DSP_H
#define STUDIO_VOCAL_DSP_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct StudioVocalStrip StudioVocalStrip;

typedef enum StudioVocalParameter {
    STUDIO_VOCAL_BYPASS,
    STUDIO_VOCAL_INPUT_GAIN,
    STUDIO_VOCAL_OUTPUT_GAIN,
    STUDIO_VOCAL_NAM_PROFILE,
    STUDIO_VOCAL_PEAK_REDUCTION,
    STUDIO_VOCAL_OPTO_GAIN,
    STUDIO_VOCAL_OPTO_MIX,
    STUDIO_VOCAL_DYN_EQ,
    STUDIO_VOCAL_DE_ESSER,
    STUDIO_VOCAL_TRANSIENT,
    STUDIO_VOCAL_PRESET,
    STUDIO_VOCAL_PARAMETER_COUNT
} StudioVocalParameter;

enum { STUDIO_VOCAL_MAX_PRESETS = 64, STUDIO_VOCAL_MAX_PROFILES = 64 };

typedef struct StudioVocalParameterInfo {
    const char *identifier;
    float minimum;
    float maximum;
    float initial;
} StudioVocalParameterInfo;

StudioVocalParameterInfo studio_vocal_parameter_info(uint32_t address);

// Control thread only. Serialize lifecycle, preset registration and model publication.
// Prepare/release/destroy require the render thread to be stopped.
StudioVocalStrip *studio_vocal_create(void);
void studio_vocal_destroy(StudioVocalStrip *strip);
bool studio_vocal_prepare(StudioVocalStrip *strip, double sampleRate, uint32_t channels, uint32_t maxFrames);
void studio_vocal_release(StudioVocalStrip *strip);

// Slots start at 1. Register presets before exposing the strip to the render thread.
// values is indexed by StudioVocalParameter; mask selects the continuous controls to update.
bool studio_vocal_register_preset(StudioVocalStrip *strip, uint32_t slot, uint32_t mask, const float *values);

// Prepares a .nam file for the current render format and publishes it without blocking render.
// The two trims are optional offsets from the file's level calibration. Pass 0 to use the
// file's calibration alone. The caller owns the optional UTF-8 error buffer.
bool studio_vocal_load_nam(StudioVocalStrip *strip, uint32_t slot, const char *path, float referenceDBu,
                           float inputTrimDB, float outputTrimDB, char *error, size_t errorCapacity);
void studio_vocal_reclaim_nam(StudioVocalStrip *strip);

uint32_t studio_vocal_latency_for_rate(double sampleRate);
uint32_t studio_vocal_latency_frames(const StudioVocalStrip *strip);
double studio_vocal_tail_time(const StudioVocalStrip *strip);

// Lock-free control-to-render handoff. Ordinary changes smooth over 5 ms.
void studio_vocal_set_parameter(StudioVocalStrip *strip, uint32_t address, float value);
float studio_vocal_get_parameter(const StudioVocalStrip *strip, uint32_t address);
void studio_vocal_request_reset(StudioVocalStrip *strip);

// Render thread only. Apply an event at its sample offset, then process the remaining frames.
// Discrete selectors switch at the event. The other controls support sample-accurate ramps.
void studio_vocal_schedule_parameter(StudioVocalStrip *strip, uint32_t address, float value, uint32_t duration);
bool studio_vocal_process(StudioVocalStrip *strip, float *left, float *right, uint32_t frames);

// Post-strip stereo correlation in [-1, 1]. A silent or missing channel returns zero.
float studio_vocal_phase_correlation(const float *left, const float *right, uint32_t frames);

#ifdef __cplusplus
}
#endif
#endif
