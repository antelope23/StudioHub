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

#ifdef __cplusplus
}
#endif

#endif
