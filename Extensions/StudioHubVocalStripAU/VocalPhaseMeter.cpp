#include "VocalPhaseMeter.hpp"

#include <StudioVocalDSP.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <os/object.h>
#include <os/workgroup.h>
#include <pthread.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <thread>

namespace {

template <typename T, uint32_t capacity>
class Mailbox {
    std::array<T, capacity> slots_{};
    std::atomic<uint32_t> head_{0}, tail_{0};

public:
    T *writable() noexcept {
        const auto tail = tail_.load(std::memory_order_relaxed);
        return tail - head_.load(std::memory_order_acquire) >= capacity ? nullptr : &slots_[tail % capacity];
    }

    void publish() noexcept { tail_.fetch_add(1, std::memory_order_release); }

    T *readable() noexcept {
        const auto head = head_.load(std::memory_order_relaxed);
        return head == tail_.load(std::memory_order_acquire) ? nullptr : &slots_[head % capacity];
    }

    void consume() noexcept { head_.fetch_add(1, std::memory_order_release); }
};

struct StereoSlice {
    static constexpr uint32_t capacity = 1024;
    std::array<float, capacity> left{}, right{};
    uint32_t frames = 0;
};

static_assert(std::atomic<float>::is_always_lock_free && std::atomic<mach_port_t>::is_always_lock_free);

bool setRealtimePolicy(thread_t thread) noexcept {
    mach_timebase_info_data_t timebase{};
    if (mach_timebase_info(&timebase) != KERN_SUCCESS || timebase.numer == 0) return false;
    const auto ticks = [&](uint64_t nanoseconds) {
        return static_cast<uint32_t>(nanoseconds * timebase.denom / timebase.numer);
    };
    thread_time_constraint_policy_data_t policy{
        .period = ticks(4'000'000),
        .computation = ticks(120'000),
        .constraint = ticks(1'000'000),
        .preemptible = true,
    };
    return thread_policy_set(thread, THREAD_TIME_CONSTRAINT_POLICY, reinterpret_cast<thread_policy_t>(&policy),
                             THREAD_TIME_CONSTRAINT_POLICY_COUNT) == KERN_SUCCESS;
}
}

struct VocalPhaseMeter::State {
    Mailbox<StereoSlice, 4> audio;
    // MACH_PORT_NULL means the host moved to a render context without a workgroup.
    std::atomic<mach_port_t> pendingGroup{MACH_PORT_DEAD};
    mach_port_t hostGroup = MACH_PORT_NULL; // Owned by the meter worker while running.
    std::atomic<float> phase{0.0f};
    std::atomic<bool> running{false};
    std::thread worker;

    ~State() {
        stop();
        releasePort(hostGroup);
        releasePort(pendingGroup.exchange(MACH_PORT_DEAD));
    }

    static void releasePort(mach_port_t port) noexcept {
        if (MACH_PORT_VALID(port)) mach_port_deallocate(mach_task_self(), port);
    }

    void run() noexcept {
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
        const thread_t thread = pthread_mach_thread_np(pthread_self());
        os_workgroup_join_token_s token{};
        os_workgroup_t group = nullptr;
        bool joined = false;
        bool realtime = false;

        auto leaveGroup = [&] {
            if (joined) os_workgroup_leave(group, &token);
            if (realtime) thread_policy_set(thread, THREAD_STANDARD_POLICY, nullptr, THREAD_STANDARD_POLICY_COUNT);
            if (group) os_release(group);
            group = nullptr;
            joined = realtime = false;
        };
        auto joinGroup = [&] {
            if (!MACH_PORT_VALID(hostGroup)) return;
            // Creating the group can allocate. Only request real-time scheduling
            // once the group object is ready, and leave that policy before releasing it.
            group = os_workgroup_create_with_port("StudioHub Vocal Phase", hostGroup);
            if (group && (realtime = setRealtimePolicy(thread))) {
                joined = os_workgroup_join(group, &token) == 0;
            }
            if (!joined) leaveGroup();
        };

        joinGroup();
        while (running.load(std::memory_order_acquire)) {
            const auto next = pendingGroup.exchange(MACH_PORT_DEAD, std::memory_order_acq_rel);
            if (next != MACH_PORT_DEAD) {
                leaveGroup();
                releasePort(hostGroup);
                hostGroup = next;
                joinGroup();
            }
            float average = phase.load(std::memory_order_relaxed);
            while (const auto *slot = audio.readable()) {
                const float measurement = studio_vocal_phase_correlation(slot->left.data(), slot->right.data(), slot->frames);
                average += 0.22f * (measurement - average);
                audio.consume();
            }
            phase.store(average, std::memory_order_relaxed);
            // Display telemetry can drop a busy slice. The render callback never waits
            // for this thread or performs a wakeup syscall.
            std::this_thread::sleep_for(std::chrono::milliseconds(4));
        }
        leaveGroup();
    }

    void stop() noexcept {
        running.store(false, std::memory_order_release);
        if (worker.joinable()) worker.join();
        while (audio.readable()) audio.consume();
        phase.store(0.0f, std::memory_order_relaxed);
    }
};

VocalPhaseMeter::VocalPhaseMeter() : state_(std::make_unique<State>()) {}
VocalPhaseMeter::~VocalPhaseMeter() = default;

void VocalPhaseMeter::start() {
    state_->running.store(true, std::memory_order_release);
    state_->worker = std::thread([state = state_.get()] { state->run(); });
}

void VocalPhaseMeter::stop() noexcept { state_->stop(); }

void VocalPhaseMeter::observe(void *workgroup) noexcept {
    // The observer is called only on context changes. Copy a Mach send right
    // while the host's group is valid. No OS-object/ARC retain is needed on
    // that thread, and the audio render block never handles workgroup objects.
    mach_port_t port = MACH_PORT_NULL;
    if (workgroup && os_workgroup_copy_port(static_cast<os_workgroup_t>(workgroup), &port) != 0) {
        port = MACH_PORT_NULL;
    }
    State::releasePort(state_->pendingGroup.exchange(port, std::memory_order_acq_rel));
}

void VocalPhaseMeter::submit(const float *left, const float *right, uint32_t frames) noexcept {
    if (!state_->running.load(std::memory_order_relaxed)) return;
    if (auto *slot = state_->audio.writable()) {
        const auto length = std::min(frames, StereoSlice::capacity);
        std::copy_n(left + frames - length, length, slot->left.data());
        std::copy_n(right + frames - length, length, slot->right.data());
        slot->frames = length;
        state_->audio.publish();
    }
}

float VocalPhaseMeter::correlation() const noexcept { return state_->phase.load(std::memory_order_relaxed); }
