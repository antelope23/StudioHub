#pragma once

#include <cstdint>
#include <memory>

namespace studio::vocal {

class NAM {
public:
    // Preparation reads the capture and warms an independent mono model for each channel.
    static std::unique_ptr<NAM> load(const char* path, double hostSampleRate, uint32_t channelCount,
                                     uint32_t maximumFrames, float referenceDBu, float inputTrimDB = 0,
                                     float outputTrimDB = 0, bool useLiteModel = false,
                                     bool requireNativeRateA2 = false);
    ~NAM();

    void process(float* const* channels, uint32_t frameCount) noexcept;
    void reset() noexcept;
    uint32_t latencyFrames() const noexcept;
    static uint32_t maximumLatencyFrames(double hostSampleRate) noexcept;
    double tailSeconds() const noexcept;

private:
    struct State;
    explicit NAM(std::unique_ptr<State> state);
    std::unique_ptr<State> state_;
};

} // namespace studio::vocal
