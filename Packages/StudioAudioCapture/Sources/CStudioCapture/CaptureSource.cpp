#include "CStudioCapture.h"
#include "CStudioDSP.h"

#include <array>
#include <atomic>
#include <new>
#include <thread>

struct StudioCaptureSource {
    const uint32_t inputBufferIndex;
    StudioDSPRing *const pcm;
    uintptr_t cookie = 0;
};

namespace {
constexpr size_t channelCount = 2;
constexpr size_t readerCount = 3;
constexpr size_t ringFrames = 1 << 15;
constexpr size_t slotBits = 6;
constexpr size_t slotCount = size_t{1} << slotBits;
constexpr uintptr_t inCallback = 1;
constexpr uintptr_t retired = 2;

static_assert(std::atomic<uintptr_t>::is_always_lock_free);

// A stale HAL callback can outlive its AudioObjectID during a service reset.
// The cookie identifies a generation of a permanent slot, without holding an
// owning pointer or doing any lifetime work on the audio thread.
struct alignas(64) CallbackSlot {
    std::atomic<uintptr_t> state{0};
    StudioCaptureSource *source = nullptr;
};
constinit std::array<CallbackSlot, slotCount> slots{};
constinit std::atomic<uintptr_t> nextGeneration{1};

CallbackSlot &slotFor(uintptr_t cookie) {
    return slots[(cookie >> 2) & (slotCount - 1)];
}
}  // namespace

StudioCaptureSource *studio_capture_source_create(uint32_t inputBufferIndex) {
    auto *pcm = studio_dsp_ring_create(ringFrames, channelCount, readerCount);
    if (pcm == nullptr) return nullptr;
    auto *source = new (std::nothrow) StudioCaptureSource{inputBufferIndex, pcm};
    if (source == nullptr) studio_dsp_ring_destroy(pcm);
    return source;
}

void studio_capture_source_destroy(StudioCaptureSource *source) {
    studio_capture_source_detach(source);
    studio_dsp_ring_destroy(source->pcm);
    delete source;
}

void *studio_capture_source_attach(StudioCaptureSource *source) {
    if (source->cookie != 0) return reinterpret_cast<void *>(source->cookie);
    for (size_t index = 0; index < slots.size(); ++index) {
        auto &slot = slots[index];
        uintptr_t empty = 0;
        if (!slot.state.compare_exchange_strong(empty, retired, std::memory_order_acquire)) continue;
        const auto generation = nextGeneration.fetch_add(1, std::memory_order_relaxed);
        const auto cookie = (generation << (slotBits + 2)) | (index << 2);
        slot.source = source;
        slot.state.store(cookie, std::memory_order_release);
        source->cookie = cookie;
        return reinterpret_cast<void *>(cookie);
    }
    return nullptr;
}

void studio_capture_source_detach(StudioCaptureSource *source) {
    if (source->cookie == 0) return;
    auto &slot = slotFor(source->cookie);
    slot.state.fetch_or(retired, std::memory_order_acq_rel);
    while ((slot.state.load(std::memory_order_acquire) & inCallback) != 0) {
        std::this_thread::yield();
    }
    slot.source = nullptr;
    slot.state.store(0, std::memory_order_release);
    source->cookie = 0;
}

OSStatus studio_capture_io_proc(AudioObjectID, const AudioTimeStamp *, const AudioBufferList *input,
                               const AudioTimeStamp *, AudioBufferList *, const AudioTimeStamp *,
                               void *clientData) {
    if (clientData == nullptr) return noErr;
    const auto cookie = reinterpret_cast<uintptr_t>(clientData);
    auto &slot = slotFor(cookie);
    auto expected = cookie;
    if (!slot.state.compare_exchange_strong(expected, cookie | inCallback, std::memory_order_acquire)) {
        return noErr;
    }

    const auto &source = *slot.source;
    if (source.inputBufferIndex < input->mNumberBuffers) {
        const auto &buffer = input->mBuffers[source.inputBufferIndex];
        constexpr size_t frameBytes = channelCount * sizeof(float);
        if (buffer.mData != nullptr && buffer.mNumberChannels == channelCount &&
            buffer.mDataByteSize > 0 && buffer.mDataByteSize % frameBytes == 0) {
            studio_dsp_ring_write(source.pcm, static_cast<const float *>(buffer.mData),
                                  buffer.mDataByteSize / frameBytes);
        }
    }
    slot.state.fetch_and(~inCallback, std::memory_order_release);
    return noErr;
}
