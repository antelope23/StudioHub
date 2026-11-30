#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct StudioVocalNAM StudioVocalNAM;

// Load, prepare and destroy on a control thread. A mono model is driven independently on each channel.
StudioVocalNAM* studio_vocal_nam_load(const char* path, double host_sample_rate, uint32_t channel_count,
                                     uint32_t maximum_frames, float reference_dbu, float input_trim_db,
                                     float output_trim_db, bool use_lite_model,
                                     char* error_message, size_t error_message_capacity);
void studio_vocal_nam_destroy(StudioVocalNAM* model);

// Process and reset share one audio thread. The channel pointers refer to non-interleaved in-place audio.
void studio_vocal_nam_process(StudioVocalNAM* model, float* const* channels, uint32_t frame_count);
void studio_vocal_nam_reset(StudioVocalNAM* model);
uint32_t studio_vocal_nam_latency_frames(const StudioVocalNAM* model);
uint32_t studio_vocal_nam_maximum_latency_frames(double host_sample_rate);
double studio_vocal_nam_tail_seconds(const StudioVocalNAM* model);

#ifdef __cplusplus
}
#endif
