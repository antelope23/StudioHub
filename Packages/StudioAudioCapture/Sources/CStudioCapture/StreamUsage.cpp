#include "CStudioCapture.h"

#include <cstdlib>
#include <limits>
#include <memory>

OSStatus studio_capture_set_stream_usage(AudioObjectID device, AudioDeviceIOProcID ioProc,
                                        AudioObjectPropertyScope scope, const bool *enabled,
                                        size_t streamCount) {
    constexpr size_t offset = offsetof(AudioHardwareIOProcStreamUsage, mStreamIsOn);
    constexpr size_t maxCount = (std::numeric_limits<UInt32>::max() - offset) / sizeof(UInt32);
    if (streamCount == 0 || streamCount > maxCount) return kAudioHardwareBadPropertySizeError;

    const auto size = static_cast<UInt32>(offset + streamCount * sizeof(UInt32));
    std::unique_ptr<void, decltype(&std::free)> storage(std::calloc(1, size), std::free);
    if (!storage) return kAudioHardwareUnspecifiedError;

    auto *usage = static_cast<AudioHardwareIOProcStreamUsage *>(storage.get());
    auto *states = reinterpret_cast<UInt32 *>(static_cast<char *>(storage.get()) + offset);
    usage->mIOProc = reinterpret_cast<void *>(ioProc);
    usage->mNumberStreams = static_cast<UInt32>(streamCount);
    for (size_t i = 0; i < streamCount; ++i) states[i] = enabled[i] ? 1 : 0;

    const AudioObjectPropertyAddress address{
        kAudioDevicePropertyIOProcStreamUsage, scope, kAudioObjectPropertyElementMain};
    const auto status = AudioObjectSetPropertyData(device, &address, 0, nullptr, size, usage);
    if (status != noErr) return status;

    // Clear the flags so a successful getter must actually return the applied mask.
    for (size_t i = 0; i < streamCount; ++i) states[i] = enabled[i] ? 0 : 1;
    UInt32 readSize = size;
    const auto readStatus = AudioObjectGetPropertyData(device, &address, 0, nullptr, &readSize, usage);
    if (readStatus != noErr) return readStatus;
    if (readSize != size || usage->mNumberStreams != streamCount) return kAudioHardwareBadPropertySizeError;
    for (size_t i = 0; i < streamCount; ++i) {
        if ((states[i] != 0) != enabled[i]) return kAudioHardwareIllegalOperationError;
    }
    return noErr;
}
