#ifndef STUDIO_VOCAL_PRESET_H
#define STUDIO_VOCAL_PRESET_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct StudioVocalPreset StudioVocalPreset;
typedef struct StudioVocalPresetProcessor StudioVocalPresetProcessor;

// Strict Release 3 JSON validation. The caller decides the destination filename
// and checks the declared id and scope. Metadata strings live with the preset.
StudioVocalPreset *studio_vocal_preset_open(const char *path, double rate, char *error, size_t capacity);
void studio_vocal_preset_destroy(StudioVocalPreset *preset);
const char *studio_vocal_preset_id(const StudioVocalPreset *preset);
const char *studio_vocal_preset_name(const StudioVocalPreset *preset);
const char *studio_vocal_preset_scope(const StudioVocalPreset *preset);
bool studio_vocal_preset_validate_model(const StudioVocalPreset *preset, const char *model_root,
                                       double rate, char *error, size_t capacity);

// Prepare and destroy off the audio thread. The processor owns its configuration
// and model equally in the AU and CLI. Storage is fixed until destruction.
StudioVocalPresetProcessor *studio_vocal_preset_prepare(const StudioVocalPreset *preset, const char *model_root,
                                                       double rate, uint32_t channels, uint32_t maximum_frames,
                                                       char *error, size_t capacity);
void studio_vocal_preset_processor_destroy(StudioVocalPresetProcessor *processor);
uint32_t studio_vocal_preset_latency(const StudioVocalPresetProcessor *processor);
double studio_vocal_preset_tail(const StudioVocalPresetProcessor *processor);

// Single render producer, disjoint planar channels. Returns true if the block
// contains a nonzero output. Bypass keeps the same latency and advances DSP state.
bool studio_vocal_preset_process(StudioVocalPresetProcessor *processor, float *left, float *right,
                                 uint32_t frames, bool bypass);
void studio_vocal_preset_reset(StudioVocalPresetProcessor *processor);

#ifdef __cplusplus
}
#endif
#endif
