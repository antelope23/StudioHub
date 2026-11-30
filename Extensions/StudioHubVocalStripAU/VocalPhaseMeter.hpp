#ifndef STUDIO_HUB_VOCAL_PHASE_METER_HPP
#define STUDIO_HUB_VOCAL_PHASE_METER_HPP

#include <cstdint>
#include <memory>

class VocalPhaseMeter {
public:
    VocalPhaseMeter();
    ~VocalPhaseMeter();

    // Single audio producer. Publish the latest input/output peak and stereo phase.
    void submit(float inputPeak, const float *left, const float *right, uint32_t frames) noexcept;
    static float peak(const float *left, const float *right, uint32_t frames) noexcept;
    float correlation() const noexcept;

    // Control queue only. Call stop with rendering suspended.
    void pollIPC(const char *socketPath) noexcept;
    void stop() noexcept;

private:
    struct State;
    std::unique_ptr<State> state_;
};

#endif
