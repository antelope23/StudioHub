#ifndef STUDIO_VOCAL_STRETCH_H
#define STUDIO_VOCAL_STRETCH_H

#include <stdbool.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct StudioVocalStretch StudioVocalStretch;

typedef struct {
    float pitch_semitones;       // -36 to +36, independent of the time ratio.
    float tonality_limit_hz;     // 0 for linear transposition, or a limit up to Nyquist.
    float formant_factor;        // 0.25 to 4. Use 1 for no independent formant shift.
    float formant_base_hz;       // Approximate fundamental, up to Nyquist; 0 estimates it.
    bool compensate_formants;    // Keep the formant envelope independent of pitch shift.
} StudioVocalStretchOptions;

StudioVocalStretchOptions studio_vocal_stretch_default_options(void);

// Prepare for mono or stereo Float32 PCM at 8000 to 384000 Hz. Both channels
// share one analysis. The window and hop are 50 ms and 15 ms, rounded to frames.
// Create, reset and destroy off the audio thread, with processing stopped.
StudioVocalStretch *studio_vocal_stretch_create(double sample_rate, size_t channels);
void studio_vocal_stretch_destroy(StudioVocalStretch *stretch);
void studio_vocal_stretch_reset(StudioVocalStretch *stretch);

// Serialize all calls per instance. An invalid option leaves the old settings in place.
bool studio_vocal_stretch_set_options(StudioVocalStretch *stretch, StudioVocalStretchOptions options);
size_t studio_vocal_stretch_block_frames(const StudioVocalStretch *stretch);
size_t studio_vocal_stretch_hop_frames(const StudioVocalStretch *stretch);

// For a duration factor of output frames per input frame, the total output
// delay is output latency plus input latency scaled by that factor.
size_t studio_vocal_stretch_input_latency_frames(const StudioVocalStretch *stretch);
size_t studio_vocal_stretch_output_latency_frames(const StudioVocalStretch *stretch);

// Real-time safe with preallocated state. Buffers are interleaved, disjoint,
// and hold the specified frames (up to 65536 input and 65536 output per call).
// The caller supplies the desired long-term output/input frame ratio. Zero
// input frames are allowed. A nonempty input requires at least one output frame.
// Nonfinite input samples are treated as silence. Invalid calls write nothing.
bool studio_vocal_stretch_process(StudioVocalStretch *stretch, const float *input,
                                 size_t input_frames, float *output, size_t output_frames);

// A duration factor of 2 yields twice the duration. Supported factors are
// 0.25 to 4. Extreme compression can skip short transients between analysis
// windows. The result rounds to the nearest frame, with at least one frame
// for a nonempty clip. Returns 0 for an empty clip or invalid sizes (at most
// 2^31-1 input or output frames).
size_t studio_vocal_stretch_offline_frame_count(size_t input_frames, double duration_factor);

// Render the exact number of frames returned by the sizing helper, omitting
// latency and draining the end of the clip. Only the required output frames
// are written. Use disjoint interleaved buffers and call off the audio thread.
bool studio_vocal_stretch_render_offline(double sample_rate, size_t channels,
                                        StudioVocalStretchOptions options, const float *input,
                                        size_t input_frames, double duration_factor,
                                        float *output, size_t output_capacity_frames);

typedef enum {
    STUDIO_VOCAL_BREATH, STUDIO_VOCAL_CONSONANT, STUDIO_VOCAL_VOWEL
} StudioVocalWarpKind;

typedef struct {
    double src_sec, dst_sec;
    StudioVocalWarpKind kind;
} StudioVocalWarpAnchor;

typedef struct {
    double src_sec, semitones, formant_semitones;
} StudioVocalStretchPoint;

typedef struct {
    double pitch_semitones, tonality_limit_hz, formant_factor;
    bool vocal_mode;
} StudioVocalWarpOptions;

// Strictly parse the canonical JSON array. The returned anchors live until
// the map is destroyed. Call the frame-count helper to validate the sample grid.
typedef struct StudioVocalWarpMap StudioVocalWarpMap;
StudioVocalWarpMap *studio_vocal_warp_open(const char *path, char *error, size_t capacity);
const StudioVocalWarpAnchor *studio_vocal_warp_anchors(const StudioVocalWarpMap *map, size_t *count);
void studio_vocal_warp_destroy(StudioVocalWarpMap *map);

// Pass null anchors and a zero count for an identity map.
// Return zero when the map or sample rate is invalid.
size_t studio_vocal_warp_frame_count(double sample_rate, size_t input_frames,
                                    const StudioVocalWarpAnchor *anchors, size_t anchor_count);

// Offline render of an absolute destination range. A supplied trajectory is
// linear on the source axis. Its pitch and formant shifts are added to the
// scalar controls. A null callback disables cancellation.
bool studio_vocal_warp_render(double sample_rate, size_t channels, StudioVocalWarpOptions options,
                              const StudioVocalWarpAnchor *anchors, size_t anchor_count,
                              const StudioVocalStretchPoint *points, size_t point_count,
                              const float *input, size_t input_frames, float *output,
                              size_t output_start, size_t output_frames, bool (*cancelled)(void));

#ifdef __cplusplus
}
#endif

#endif
