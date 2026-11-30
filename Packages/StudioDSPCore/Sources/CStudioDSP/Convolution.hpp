#ifndef STUDIO_DSP_CONVOLUTION_HPP
#define STUDIO_DSP_CONVOLUTION_HPP

#include <Accelerate/Accelerate.h>

#include <array>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <span>
#include <type_traits>
#include <vector>

namespace studiohub {

enum IRProfile : uint32_t { Off, CarCabin, IPhoneSpeaker, AirPods, ClubSub, MonoCube, ProfileCount };
using StereoFrame = std::array<float, 2>;

struct IRTransition {
    uint16_t framesRemaining = 0;
    uint8_t active = ProfileCount;
    uint8_t incoming = ProfileCount;
};

class Convolution {
public:
    Convolution(uint32_t rate, size_t channels);
    bool isReady() const { return fft_ != nullptr; }

    // Builds the head and the partition spectra. Call with rendering stopped.
    bool setResponse(IRProfile profile, uint32_t responseRate, const float *left, const float *right, size_t taps);
    uint32_t tailFrames(IRProfile profile) const;

    void reset();
    void select(IRProfile profile);
    StereoFrame process(StereoFrame input);

    // A coherent snapshot of the active, incoming and fading responses.
    IRTransition transition() const;
    static uint32_t fadeFrames(uint32_t rate) { return (rate + 25) / 50; }

private:
    static constexpr size_t partition = 128;
    static constexpr size_t fftFrames = 2 * partition;
    static constexpr auto log2FFT = 8;

    struct alignas(32) Spectrum {
        std::array<float, partition> real{};
        std::array<float, partition> imag{};
        DSPSplitComplex split(size_t offset = 0) const;
    };

    struct Kernel {
        std::array<float, partition> head{};
        std::vector<Spectrum> tail;
        size_t tapCount = 0;
    };

    struct Channel {
        std::array<float, 2 * partition> delay{};
        std::array<float, partition> previous{};
        std::vector<Spectrum> spectra;
        std::array<std::array<float, partition>, 2> tail{};
        size_t silentFrames = 0;
    };

    Kernel buildKernel(std::span<const float> response) const;
    void fftBlock(Channel &channel);
    void renderTail(Channel &channel, const Kernel &kernel, size_t bank) const;
    StereoFrame renderProfile(IRProfile profile, size_t bank, StereoFrame input);

    const uint32_t rate_;
    const size_t channelCount_;
    const size_t maxTaps_;
    const size_t spectrumCount_;
    const uint32_t fadeFrames_;
    const std::unique_ptr<std::remove_pointer_t<FFTSetup>, decltype(&vDSP_destroy_fftsetup)> fft_;
    std::array<std::array<Kernel, 2>, ProfileCount> kernels_;
    std::array<Channel, 2> channels_;
    size_t position_ = 0;
    size_t spectrumIndex_ = 0;
    size_t blocksWritten_ = 0;
    size_t activeBank_ = 0;
    IRProfile active_ = Off;
    IRProfile next_ = Off;
    IRProfile requested_ = Off;
    uint32_t fadeRemaining_ = 0;
    bool started_ = false;
};

}  // namespace studiohub
#endif
