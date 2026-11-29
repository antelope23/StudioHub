#ifndef CSTUDIOCAPTURE_H
#define CSTUDIOCAPTURE_H

#include <CoreAudio/AudioHardware.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct StudioCaptureSource StudioCaptureSource;

#pragma clang assume_nonnull begin
StudioCaptureSource * _Nullable studio_capture_source_create(uint32_t input_buffer_index);
void studio_capture_source_destroy(StudioCaptureSource *source);

// Register and retire on the control queue. The returned cookie is never dereferenced.
void * _Nullable studio_capture_source_attach(StudioCaptureSource *source);
void studio_capture_source_detach(StudioCaptureSource *source);

typedef struct {
    uint64_t received_frames;
    double measured_sample_rate;
    bool has_signal;
} StudioCaptureObservation;

StudioCaptureObservation studio_capture_source_observe(const StudioCaptureSource *source);
// Control queue only. Consumer reads drop all PCM published before this boundary.
void studio_capture_source_discard_buffered_pcm(StudioCaptureSource *source);

typedef struct {
    size_t frames_read;
    size_t prefix_to_skip;
    bool discontinuity;
} StudioCaptureRead;

// Serialize reads for each of the three reader indices.
StudioCaptureRead studio_capture_source_read(StudioCaptureSource *source, size_t reader,
                                             float *output, size_t frame_capacity);

// Control queue only. Applies and verifies the complete mask for one direction.
OSStatus studio_capture_set_stream_usage(AudioObjectID device, AudioDeviceIOProcID io_proc,
                                        AudioObjectPropertyScope scope, const bool *enabled,
                                        size_t stream_count);

OSStatus studio_capture_io_proc(AudioObjectID device, const AudioTimeStamp *now,
                               const AudioBufferList *input, const AudioTimeStamp *input_time,
                               AudioBufferList *output, const AudioTimeStamp *output_time,
                               void * _Nullable cookie);
#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif

#endif
