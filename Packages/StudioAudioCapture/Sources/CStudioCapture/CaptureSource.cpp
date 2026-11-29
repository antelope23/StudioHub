#include "CStudioCapture.h"
#include "CStudioDSP.h"

#include <CoreAudio/HostTime.h>
#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <new>
#include <thread>

namespace {
constexpr size_t channelCount = 2;
constexpr size_t readerCount = 3;

struct alignas(64) ReaderPosition {
    uint64_t nextFrame = 0;
    uint64_t lossBoundary = 0;
};
}  // namespace

struct StudioCaptureSource {
    const uint32_t inputBufferIndex;
    StudioDSPRing *const pcm;
    const double secondsPerHostTick;
    uint64_t referenceHostTime = 0;
    double referenceSampleTime = 0;
    double previousRate = 0;
    double expectedSampleTime = 0;
    bool hasExpectedSampleTime = false;
    std::atomic<uint64_t> receivedFrames{0};
    std::atomic<double> measuredRate{0};
    std::atomic<bool> hasSignal{false};
    uintptr_t cookie = 0;
    std::atomic<uint64_t> publishedFrames{0};
    std::atomic<uint64_t> lossBoundary{0};
    std::atomic<uint64_t> watchdogBoundary{0};
    std::array<ReaderPosition, readerCount> readers{};

    void observeTimestamp(const AudioTimeStamp &timestamp) {
        if (!std::isfinite(timestamp.mSampleTime) || timestamp.mHostTime == 0) return;
        if (referenceHostTime == 0 || timestamp.mHostTime <= referenceHostTime ||
            timestamp.mSampleTime <= referenceSampleTime) {
            referenceHostTime = timestamp.mHostTime;
            referenceSampleTime = timestamp.mSampleTime;
            previousRate = 0;
            return;
        }

        const double seconds = static_cast<double>(timestamp.mHostTime - referenceHostTime) * secondsPerHostTick;
        if (seconds < 0.10) return;
        const double rate = (timestamp.mSampleTime - referenceSampleTime) / seconds;
        referenceHostTime = timestamp.mHostTime;
        referenceSampleTime = timestamp.mSampleTime;
        if (seconds > 1 || rate < 8'000 || rate > 384'000) {
            previousRate = 0;
            return;
        }
        // Confirm two intervals before publishing the input clock. A startup
        // timestamp jump must not determine the meter and WAV sample rate.
        if (std::abs(rate - previousRate) <= rate * 0.003) {
            measuredRate.store(0.5 * (rate + previousRate), std::memory_order_release);
        }
        previousRate = rate;
    }

    void markGap() {
        lossBoundary.store(publishedFrames.load(std::memory_order_relaxed), std::memory_order_release);
        hasExpectedSampleTime = false;
        referenceHostTime = 0;
        previousRate = 0;
    }

    void receive(const AudioBuffer &buffer, const AudioTimeStamp &timestamp) {
        constexpr size_t frameBytes = channelCount * sizeof(float);
        if (buffer.mData == nullptr || buffer.mNumberChannels != channelCount ||
            buffer.mDataByteSize == 0 || buffer.mDataByteSize % frameBytes != 0) {
            markGap();
            return;
        }

        const auto *samples = static_cast<const float *>(buffer.mData);
        const size_t frames = buffer.mDataByteSize / frameBytes;
        const bool hasSampleTime = (timestamp.mFlags & kAudioTimeStampSampleTimeValid) != 0 &&
            std::isfinite(timestamp.mSampleTime);
        if (hasSampleTime && hasExpectedSampleTime && std::abs(timestamp.mSampleTime - expectedSampleTime) > 1) {
            markGap();
        }
        hasExpectedSampleTime = hasSampleTime;
        if (hasSampleTime) expectedSampleTime = timestamp.mSampleTime + static_cast<double>(frames);

        if (!hasSignal.load(std::memory_order_relaxed)) {
            for (size_t i = 0; i < frames * channelCount; ++i) {
                if (samples[i] == 0 || !std::isfinite(samples[i])) continue;
                hasSignal.store(true, std::memory_order_release);
                break;
            }
        }
        if ((timestamp.mFlags & kAudioTimeStampSampleHostTimeValid) == kAudioTimeStampSampleHostTimeValid) {
            observeTimestamp(timestamp);
        }
        if (studio_dsp_ring_write(pcm, samples, frames)) {
            const auto position = publishedFrames.load(std::memory_order_relaxed);
            publishedFrames.store(position + frames, std::memory_order_release);
        } else {
            lossBoundary.store(publishedFrames.load(std::memory_order_relaxed), std::memory_order_release);
        }
        receivedFrames.fetch_add(frames, std::memory_order_release);
    }
};

namespace {
constexpr size_t ringFrames = 1 << 15;
constexpr size_t slotBits = 6;
constexpr size_t slotCount = size_t{1} << slotBits;
constexpr uintptr_t inCallback = 1;
constexpr uintptr_t retired = 2;

static_assert(std::atomic<uintptr_t>::is_always_lock_free);
static_assert(std::atomic<uint64_t>::is_always_lock_free);
static_assert(std::atomic<double>::is_always_lock_free);
static_assert(std::atomic<bool>::is_always_lock_free);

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
    auto *source = new (std::nothrow) StudioCaptureSource{inputBufferIndex, pcm, 1 / AudioGetHostClockFrequency()};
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

StudioCaptureObservation studio_capture_source_observe(const StudioCaptureSource *source) {
    return {source->receivedFrames.load(std::memory_order_acquire),
            source->measuredRate.load(std::memory_order_acquire),
            source->hasSignal.load(std::memory_order_acquire)};
}

void studio_capture_source_discard_buffered_pcm(StudioCaptureSource *source) {
    source->watchdogBoundary.store(source->publishedFrames.load(std::memory_order_acquire), std::memory_order_release);
}

StudioCaptureRead studio_capture_source_read(StudioCaptureSource *source, size_t index,
                                             float *output, size_t frameCapacity) {
    if (index >= readerCount) return {};
    auto &reader = source->readers[index];
    const auto result = studio_dsp_ring_read(source->pcm, index, output, frameCapacity);
    const uint64_t start = reader.nextFrame + result.frames_overrun;
    const uint64_t boundary = std::max(source->lossBoundary.load(std::memory_order_acquire),
                                       source->watchdogBoundary.load(std::memory_order_acquire));
    const auto skip = boundary > start ? std::min<uint64_t>(boundary - start, result.frames_read) : 0;
    const bool discontinuity = result.frames_overrun > 0 || boundary != reader.lossBoundary;
    reader.nextFrame = start + result.frames_read;
    reader.lossBoundary = boundary;
    return {result.frames_read, static_cast<size_t>(skip), discontinuity};
}

OSStatus studio_capture_io_proc(AudioObjectID, const AudioTimeStamp *, const AudioBufferList *input,
                               const AudioTimeStamp *inputTime, AudioBufferList *, const AudioTimeStamp *,
                               void *clientData) {
    if (clientData == nullptr) return noErr;
    const auto cookie = reinterpret_cast<uintptr_t>(clientData);
    auto &slot = slotFor(cookie);
    auto expected = cookie;
    if (!slot.state.compare_exchange_strong(expected, cookie | inCallback, std::memory_order_acquire)) {
        return noErr;
    }

    auto &source = *slot.source;
    if (source.inputBufferIndex < input->mNumberBuffers) {
        const auto &buffer = input->mBuffers[source.inputBufferIndex];
        source.receive(buffer, *inputTime);
    } else {
        source.markGap();
    }
    slot.state.fetch_and(~inCallback, std::memory_order_release);
    return noErr;
}
