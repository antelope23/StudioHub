#ifndef STUDIO_HUB_VOCAL_PHASE_METER_HPP
#define STUDIO_HUB_VOCAL_PHASE_METER_HPP

#include <cstdint>
#include <memory>

class VocalPhaseMeter {
public:
    VocalPhaseMeter();
    ~VocalPhaseMeter();

    void start();
    void stop() noexcept;

    // These run in the host's render context. The workgroup pointer is borrowed.
    void observe(void *workgroup) noexcept;
    void submit(const float *left, const float *right, uint32_t frames) noexcept;

    float correlation() const noexcept;

private:
    struct State;
    std::unique_ptr<State> state_;
};

#endif
