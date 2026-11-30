#ifndef CSTUDIODSP_H
#define CSTUDIODSP_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct StudioDSPRing StudioDSPRing;

typedef struct {
    size_t frames_read;
    uint64_t frames_overrun;
} StudioDSPRingReadResult;

// Allocates interleaved Float32 storage. Capacity must be a power of two, and
// reader_count must be in 1...63. Each reader index has its own cursor starting
// at frame zero. Create and destroy on a control thread with no I/O in flight.
StudioDSPRing *studio_dsp_ring_create(size_t capacity_frames, size_t channel_count,
                                     size_t reader_count);
void studio_dsp_ring_destroy(StudioDSPRing *ring);

// Call from the single producer. Oversized writes retain the newest frames.
// Returns false without publishing if the write would overlap frames reserved
// by a reader. The caller may drop that block or retry off the audio thread.
bool studio_dsp_ring_write(StudioDSPRing *ring, const float *input, size_t frame_count);

// Serialize calls for each reader index. Copies up to frame_capacity interleaved
// frames and reports how many older frames this reader missed since its last read.
// A write in progress or a contended reader registration returns {0, 0}
// without moving the cursor.
StudioDSPRingReadResult studio_dsp_ring_read(StudioDSPRing *ring, size_t reader_index,
                                           float *output, size_t frame_capacity);

typedef struct StudioDSPMeter StudioDSPMeter;

typedef enum {
    STUDIO_DSP_METER_MONO,
    STUDIO_DSP_METER_STEREO,
    STUDIO_DSP_METER_5_0, // L, R, C, Ls, Rs
    STUDIO_DSP_METER_5_1, // L, R, C, LFE, Ls, Rs
} StudioDSPMeterLayout;

typedef struct {
    double momentary_lufs;
    double short_term_lufs;
    double max_momentary_lufs;
    double max_short_term_lufs;
} StudioDSPLoudnessLevels;

typedef struct {
    double lufs;
    bool history_truncated;
} StudioDSPIntegratedLoudness;

// Supports integer rates from 8000 through 384000 Hz. Preallocates space for the specified
// positive number of 400 ms blocks, with one new block every 100 ms. Create,
// reset and destroy on the control thread with all processing and reads stopped.
StudioDSPMeter *studio_dsp_meter_create(uint32_t sample_rate, StudioDSPMeterLayout layout,
                                       size_t integrated_block_capacity);
void studio_dsp_meter_reset(StudioDSPMeter *meter);
// Starts new integrated and true-peak measurements, preserving the rolling
// loudness windows. Serialize with processing and all reads of this meter.
void studio_dsp_meter_reset_hold(StudioDSPMeter *meter);
void studio_dsp_meter_destroy(StudioDSPMeter *meter);

// Process interleaved Float32 PCM without allocating. Nonfinite values are
// treated as silence. Serialize processing with the window and true-peak reads.
void studio_dsp_meter_process(StudioDSPMeter *meter, const float *input, size_t frame_count);
// Update loudness without the true-peak FIR when only a matching target is needed.
void studio_dsp_meter_process_loudness(StudioDSPMeter *meter, const float *input, size_t frame_count);
double studio_dsp_meter_read_short_term_loudness(const StudioDSPMeter *meter);
// Silence and windows that have not filled yet return -infinity.
StudioDSPLoudnessLevels studio_dsp_meter_read_loudness(const StudioDSPMeter *meter);
// Linear in retained block count. Call off the audio thread, including during
// processing. If history_truncated is true, lufs describes the retained prefix.
StudioDSPIntegratedLoudness studio_dsp_meter_read_integrated_loudness(const StudioDSPMeter *meter);
// Maximum in dBTP since reset. Include the filter tail for an end-of-file reading
// without changing the live meter state. Silence returns -infinity.
double studio_dsp_meter_read_true_peak(const StudioDSPMeter *meter, bool include_filter_tail);

typedef struct StudioDSPSpectrum StudioDSPSpectrum;

// Prepares a real FFT for a power of two frame count of at least two.
// Create and destroy on the control thread. Serialize calls for each instance.
StudioDSPSpectrum *studio_dsp_spectrum_create(size_t frame_count);
void studio_dsp_spectrum_destroy(StudioDSPSpectrum *spectrum);

// Transforms one mono block of the configured length into frame_count/2 + 1
// linear peak amplitudes, from DC through Nyquist, using preallocated storage.
// Apply any desired window before calling. Invalid buffers leave output intact.
bool studio_dsp_spectrum_analyze(StudioDSPSpectrum *spectrum, const float *input,
                                 size_t frame_count, float *magnitudes, size_t bin_capacity);

// Normalized zero-lag correlation of interleaved stereo PCM in [-1, 1].
// Empty blocks, silent channels and nonfinite input yield zero.
double studio_dsp_stereo_correlation(const float *interleaved, size_t frame_count);

typedef struct StudioDSPEffect StudioDSPEffect;
typedef struct StudioDSPReference StudioDSPReference;

typedef enum {
    STUDIO_DSP_EFFECT_BYPASS,
    STUDIO_DSP_EFFECT_AB,
    STUDIO_DSP_EFFECT_LOUDNESS_MATCH,
    STUDIO_DSP_EFFECT_IR_PROFILE,
    STUDIO_DSP_EFFECT_MONO,
    STUDIO_DSP_EFFECT_SIDE_SOLO,
} StudioDSPEffectParameter;

typedef struct {
    float short_term_lufs;
    float true_peak_dbtp;
} StudioDSPEffectLevels;

// Create, configure and release resources off the render thread, with no rendering in flight.
StudioDSPEffect *studio_dsp_effect_create(void);
void studio_dsp_effect_destroy(StudioDSPEffect *effect);
bool studio_dsp_effect_prepare(StudioDSPEffect *effect, uint32_t sample_rate, size_t channels);
void studio_dsp_effect_release(StudioDSPEffect *effect);

// Replace one device response (profile indices 1–5). Pass NULL for right to use
// the left impulse on both channels. Supports up to 250 ms. Call after prepare,
// before rendering. Invalid responses leave the profile unchanged.
bool studio_dsp_effect_set_ir(StudioDSPEffect *effect, uint32_t profile, uint32_t response_rate,
                              const float *left, const float *right, size_t taps);
double studio_dsp_effect_tail_time(const StudioDSPEffect *effect);

// Prepare PCM and its pre-analyzed short-term LUFS at the host's sample rate.
// The caller fills the interleaved storage before publication. Nonfinite analysis
// points represent missing measurements, with the first point at frame zero.
StudioDSPReference *studio_dsp_reference_create(size_t capacity_frames, size_t channels, double analysis_hop_frames,
                                               const float *short_term_lufs, size_t point_count);
float *studio_dsp_reference_samples(StudioDSPReference *reference);
void studio_dsp_reference_destroy(StudioDSPReference *reference);
// Reanalyze a stereo file after decoding it to mono, since channel phase affects LUFS.
bool studio_dsp_reference_analyze_mono(StudioDSPReference *reference, uint32_t sample_rate, size_t frames);
// Off render, with one publisher and no concurrent prepare/release. Transfers ownership
// on success. Pass NULL and zero frames to clear the currently selected reference.
bool studio_dsp_effect_publish_reference(StudioDSPEffect *effect, StudioDSPReference *reference, size_t frames);

// Lock-free controls and meter reads. Reset requests take effect in the next render.
void studio_dsp_effect_set_parameter(StudioDSPEffect *effect, uint64_t address, float value);
float studio_dsp_effect_get_parameter(const StudioDSPEffect *effect, uint64_t address);
void studio_dsp_effect_request_reset(StudioDSPEffect *effect);
void studio_dsp_effect_request_meter_reset(StudioDSPEffect *effect);
void studio_dsp_effect_set_offline(StudioDSPEffect *effect, bool offline);
StudioDSPEffectLevels studio_dsp_effect_read_levels(const StudioDSPEffect *effect);

// Processes interleaved mono or stereo audio in place. Returns whether any output is nonzero.
bool studio_dsp_effect_process(StudioDSPEffect *effect, float *interleaved, size_t frames);

#ifdef __cplusplus
}
#endif

#endif
