#ifndef STUDIO_DSP_REFERENCE_PLAYER_HPP
#define STUDIO_DSP_REFERENCE_PLAYER_HPP

#include "Convolution.hpp"

#include <atomic>
#include <memory>
#include <vector>

struct StudioDSPReference {
    size_t capacity;
    size_t channels;
    double analysisHop;
    std::unique_ptr<float[]> pcm;
    std::vector<float> loudness;
    size_t frames = 0;
};

namespace studiohub {

class ReferencePlayer {
public:
    ReferencePlayer(uint32_t rate, size_t channels);

    // One control-thread producer. A successful publication takes ownership of reference.
    bool publish(StudioDSPReference *reference, size_t frames);

    void reset();
    void startBlock(bool audition, bool match, bool forceMix);
    void setMixLoudness(float lufs);
    StereoFrame process(StereoFrame mix);
    uint32_t fadeTailFrames() const { return wetFrames_ == 0 ? 0 : static_cast<uint32_t>(wetFrames_ - 1); }

private:
    enum class State : uint8_t { Available, Writing, Ready, Reading };
    static_assert(std::atomic<State>::is_always_lock_free);

    struct Slot {
        std::atomic<State> state{State::Available};
        std::unique_ptr<const StudioDSPReference> reference;
    };

    void takePending();
    float matchGain(const StudioDSPReference &reference) const;

    std::array<Slot, 2> slots_;
    const size_t channels_;
    const size_t fadeFrames_;
    const size_t gainHop_;
    const float gainSmoothing_;
    int activeSlot_ = -1;
    size_t cursor_ = 0;
    size_t wetFrames_ = 0;
    size_t untilGainUpdate_ = 0;
    bool switching_ = false;
    bool enabled_ = false;
    bool match_ = false;
    bool forceMix_ = false;
    float mixLUFS_ = 0;
    float gain_ = 1;
    float targetGain_ = 1;
};

}  // namespace studiohub
#endif
