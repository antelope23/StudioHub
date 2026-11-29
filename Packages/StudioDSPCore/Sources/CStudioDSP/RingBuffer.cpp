#include "CStudioDSP.h"

#include <algorithm>
#include <atomic>
#include <bit>
#include <cstring>
#include <limits>
#include <memory>
#include <new>
#include <utility>

namespace {
constexpr uint64_t writerBit = uint64_t{1} << 63;
constexpr size_t maxReaders = 63;
constexpr size_t maxSamples = std::numeric_limits<ptrdiff_t>::max() / sizeof(float);
static_assert(std::atomic<uint64_t>::is_always_lock_free);

struct alignas(64) Reader {
    uint64_t position = 0;
    std::atomic<uint64_t> pinnedStart{0};
};

struct SampleSegments {
    size_t offset;
    size_t first;
    size_t second;
};
}  // namespace

struct StudioDSPRing {
    const size_t capacity;
    const size_t channels;
    const size_t readerCount;
    const std::unique_ptr<float[]> samples;
    const std::unique_ptr<Reader[]> readers;
    alignas(64) std::atomic<uint64_t> publishedEnd{0};
    alignas(64) std::atomic<uint64_t> active{0};

    SampleSegments segments(uint64_t start, size_t frames) const {
        const size_t offset = start & (capacity - 1);
        const size_t first = std::min(frames, capacity - offset);
        return {offset * channels, first * channels, (frames - first) * channels};
    }
};

StudioDSPRing *studio_dsp_ring_create(size_t capacity, size_t channels, size_t readerCount) {
    if (!std::has_single_bit(capacity) || channels == 0 || capacity > maxSamples / channels ||
        readerCount == 0 || readerCount > maxReaders) {
        return nullptr;
    }

    std::unique_ptr<float[]> samples(new (std::nothrow) float[capacity * channels]{});
    std::unique_ptr<Reader[]> readers(new (std::nothrow) Reader[readerCount]);
    if (!samples || !readers) {
        return nullptr;
    }
    return new (std::nothrow) StudioDSPRing{
        capacity, channels, readerCount, std::move(samples), std::move(readers),
    };
}

void studio_dsp_ring_destroy(StudioDSPRing *ring) {
    delete ring;
}

bool studio_dsp_ring_write(StudioDSPRing *ring, const float *input, size_t frames) {
    if (!ring || frames > maxSamples / ring->channels || (frames != 0 && !input)) {
        return false;
    }
    if (frames == 0) {
        return true;
    }

    const size_t kept = std::min(frames, ring->capacity);
    const uint64_t end = ring->publishedEnd.load(std::memory_order_relaxed);
    // The RMW orders reader registration against this write. Earlier readers
    // have published their pins; newer readers see writerBit and skip the copy.
    uint64_t pinned = ring->active.fetch_or(writerBit, std::memory_order_acq_rel);
    while (pinned != 0) {
        const auto index = std::countr_zero(pinned);
        const uint64_t start = ring->readers[index].pinnedStart.load(std::memory_order_acquire);
        if (end - start > ring->capacity - kept) {
            ring->active.fetch_and(~writerBit, std::memory_order_release);
            return false;
        }
        pinned &= pinned - 1;
    }

    const uint64_t nextEnd = end + frames;
    const float *source = input + (frames - kept) * ring->channels;
    const auto segments = ring->segments(nextEnd - kept, kept);
    std::memcpy(ring->samples.get() + segments.offset, source, segments.first * sizeof(float));
    if (segments.second != 0) {
        std::memcpy(ring->samples.get(), source + segments.first, segments.second * sizeof(float));
    }
    ring->publishedEnd.store(nextEnd, std::memory_order_release);
    ring->active.fetch_and(~writerBit, std::memory_order_release);
    return true;
}

StudioDSPRingReadResult studio_dsp_ring_read(StudioDSPRing *ring, size_t index,
                                           float *output, size_t limit) {
    if (!ring || index >= ring->readerCount || !output || limit == 0) {
        return {};
    }

    uint64_t active = ring->active.load(std::memory_order_relaxed);
    if ((active & writerBit) != 0) {
        return {};
    }

    auto &reader = ring->readers[index];
    const uint64_t bit = uint64_t{1} << index;
    // Pin the earliest frame this call can read. A newer snapshot can only
    // move the actual start forward. A new pin also releases any prior copy
    // by this reader if the writer observes the slot after it was reused.
    const uint64_t previousEnd = ring->publishedEnd.load(std::memory_order_acquire);
    const uint64_t availableBeforePin = std::min(previousEnd - reader.position, uint64_t{ring->capacity});
    reader.pinnedStart.store(previousEnd - availableBeforePin, std::memory_order_release);
    // A failed claim leaves no active pin for a later producer to encounter.
    if (!ring->active.compare_exchange_weak(active, active | bit,
                                            std::memory_order_acq_rel, std::memory_order_relaxed)) {
        return {};
    }

    const uint64_t end = ring->publishedEnd.load(std::memory_order_acquire);
    const uint64_t unread = end - reader.position;
    const size_t available = std::min(unread, uint64_t{ring->capacity});
    const uint64_t overrun = unread - available;
    const size_t frames = std::min(available, limit);
    if (frames != 0) {
        const uint64_t start = reader.position + overrun;
        const auto segments = ring->segments(start, frames);
        std::memcpy(output, ring->samples.get() + segments.offset, segments.first * sizeof(float));
        if (segments.second != 0) {
            std::memcpy(output + segments.first, ring->samples.get(), segments.second * sizeof(float));
        }
        reader.position = start + frames;
    }
    ring->active.fetch_and(~bit, std::memory_order_release);
    return {frames, overrun};
}
