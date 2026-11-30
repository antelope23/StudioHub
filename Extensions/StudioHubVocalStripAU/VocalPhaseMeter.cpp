#include "VocalPhaseMeter.hpp"

#include <StudioVocalDSP.h>
#include <fcntl.h>
#include <poll.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <bit>
#include <cerrno>
#include <chrono>
#include <cmath>
#include <cstddef>
#include <cstring>

namespace {

constexpr size_t mappingSize = 64;
constexpr size_t meterOffset = 16;
constexpr int handshakeTimeoutMs = 40;
constexpr std::array<uint8_t, 16> header{'S', 'H', 'V', '3', 1, 0, 0, 0, 64, 0, 0, 0, 0, 0, 0, 0};

static_assert(std::endian::native == std::endian::little);
static_assert(std::atomic<float>::is_always_lock_free && std::atomic<bool>::is_always_lock_free);
static_assert(std::atomic<uint64_t *>::is_always_lock_free && std::atomic_ref<uint64_t>::is_always_lock_free);
static_assert(meterOffset % std::atomic_ref<uint64_t>::required_alignment == 0);

struct FD {
    int fd = -1;
    ~FD() { if (fd >= 0) close(fd); }
    int take() noexcept { const int value = fd; fd = -1; return value; }
};

bool pollReady(int fd, short events) noexcept {
    pollfd p{fd, events, 0};
    return poll(&p, 1, handshakeTimeoutMs) == 1 && (p.revents & events) != 0;
}

int connectSocket(const char *path) noexcept {
    if (!path) return -1;
    sockaddr_un address{};
    const auto length = std::strlen(path);
    if (length == 0 || length >= sizeof(address.sun_path)) return -1;
    address.sun_family = AF_UNIX;
    address.sun_len = static_cast<uint8_t>(offsetof(sockaddr_un, sun_path) + length);
    std::memcpy(address.sun_path, path, length + 1);
    FD socketFD{socket(AF_UNIX, SOCK_STREAM, 0)};
    if (socketFD.fd < 0 || fcntl(socketFD.fd, F_SETFL, O_NONBLOCK) < 0 ||
        fcntl(socketFD.fd, F_SETFD, FD_CLOEXEC) < 0) return -1;
    const int one = 1;
    if (setsockopt(socketFD.fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one)) != 0) return -1;
    if (connect(socketFD.fd, reinterpret_cast<const sockaddr *>(&address), address.sun_len) != 0) {
        if (errno != EINPROGRESS || !pollReady(socketFD.fd, POLLOUT)) return -1;
        int error = 0;
        socklen_t size = sizeof(error);
        if (getsockopt(socketFD.fd, SOL_SOCKET, SO_ERROR, &error, &size) != 0 || error != 0) return -1;
    }
    uid_t user = 0;
    gid_t group = 0;
    if (getpeereid(socketFD.fd, &user, &group) != 0 || user != geteuid()) return -1;
    return socketFD.take();
}

int receiveFD(int socketFD, uint8_t request) noexcept {
    if (send(socketFD, &request, 1, 0) != 1 || !pollReady(socketFD, POLLIN)) return -1;
    uint8_t response = 0;
    iovec payload{&response, 1};
    alignas(cmsghdr) std::array<std::byte, CMSG_SPACE(sizeof(int) * 4)> control{};
    msghdr msg{};
    msg.msg_iov = &payload;
    msg.msg_iovlen = 1;
    msg.msg_control = control.data();
    msg.msg_controllen = static_cast<socklen_t>(control.size());
    const auto size = recvmsg(socketFD, &msg, 0);
    FD result;
    size_t received = 0;
    if (size > 0) {
        for (auto *cmsg = CMSG_FIRSTHDR(&msg); cmsg; cmsg = CMSG_NXTHDR(&msg, cmsg)) {
            if (cmsg->cmsg_level != SOL_SOCKET || cmsg->cmsg_type != SCM_RIGHTS || cmsg->cmsg_len < CMSG_LEN(sizeof(int))) continue;
            const size_t count = (cmsg->cmsg_len - CMSG_LEN(0)) / sizeof(int);
            for (size_t i = 0; i < count; ++i) {
                int fd = -1;
                std::memcpy(&fd, CMSG_DATA(cmsg) + i * sizeof(int), sizeof(fd));
                if (++received == 1) result.fd = fd;
                else close(fd);
            }
        }
    }
    if (size != 1 || response != request || msg.msg_flags & (MSG_TRUNC | MSG_CTRUNC) || received != 1) return -1;
    if (fcntl(result.fd, F_SETFD, FD_CLOEXEC) < 0) return -1;
    return result.take();
}

bool validMapping(const void *mapping) noexcept {
    const auto *bytes = static_cast<const uint8_t *>(mapping);
    return std::equal(header.begin(), header.end(), bytes) &&
        std::all_of(bytes + 24, bytes + mappingSize, [](uint8_t value) { return value == 0; });
}

}

struct VocalPhaseMeter::State {
    std::atomic<float> phase{0};
    std::atomic<uint64_t *> current{nullptr};
    // One RT producer. The SC edge orders entry into the short write section
    // against removing the mapped pointer, even when the client reconnects.
    std::atomic<bool> publishing{false};
    void *mapping = nullptr;
    void *retired = nullptr;
    int connection = -1;
    std::chrono::steady_clock::time_point retry{};

    ~State() { stop(); }

    void retireMapping() noexcept {
        current.store(nullptr);
        if (connection >= 0) close(connection);
        connection = -1;
        retired = mapping;
        mapping = nullptr;
    }

    void stop() noexcept {
        if (mapping) retireMapping();
        if (retired) munmap(retired, mappingSize);
        retired = nullptr;
        phase.store(0, std::memory_order_relaxed);
        retry = {};
    }

    enum class ConnectResult { unavailable, mapped, denied };

    ConnectResult connect(const char *path, uint8_t request) noexcept {
        FD socketFD{connectSocket(path)};
        if (socketFD.fd < 0) return ConnectResult::unavailable;
        FD segment{receiveFD(socketFD.fd, request)};
        if (segment.fd < 0) return ConnectResult::unavailable;
        const auto error = [&] { return errno == EACCES || errno == EPERM ? ConnectResult::denied : ConnectResult::unavailable; };
        struct stat status{};
        if (fstat(segment.fd, &status) != 0) return error();
        if (status.st_size < mappingSize || (status.st_mode & 0777) != 0600 ||
            status.st_uid != geteuid() || (request == 2 && !S_ISREG(status.st_mode))) return ConnectResult::unavailable;
        void *next = mmap(nullptr, mappingSize, PROT_READ | PROT_WRITE, MAP_SHARED, segment.fd, 0);
        if (next == MAP_FAILED) return error();
        if (!validMapping(next)) {
            munmap(next, mappingSize);
            return ConnectResult::unavailable;
        }
        mapping = next;
        connection = socketFD.take();
        current.store(reinterpret_cast<uint64_t *>(static_cast<uint8_t *>(next) + meterOffset));
        return ConnectResult::mapped;
    }

    void pollIPC(const char *path) noexcept {
        if (connection >= 0) {
            pollfd p{connection, POLLIN, 0};
            if (poll(&p, 1, 0) <= 0) return;
            // A live broker sends only the handshake. Readability or an error
            // means that the control connection can no longer own the segment.
            retireMapping();
        }
        if (retired) {
            if (publishing.load()) return;
            munmap(retired, mappingSize);
            retired = nullptr;
        }
        const auto now = std::chrono::steady_clock::now();
        if (now < retry) return;
        retry = now + std::chrono::milliseconds(250);
        if (connect(path, 1) == ConnectResult::denied) (void)connect(path, 2);
    }

    void publish(float input, float output) noexcept {
        publishing.store(true);
        if (auto *destination = current.load()) {
            const uint64_t snapshot = uint64_t{std::bit_cast<uint32_t>(input)} |
                (uint64_t{std::bit_cast<uint32_t>(output)} << 32);
            std::atomic_ref(*destination).store(snapshot, std::memory_order_relaxed);
        }
        publishing.store(false);
    }
};

VocalPhaseMeter::VocalPhaseMeter() : state_(std::make_unique<State>()) {}
VocalPhaseMeter::~VocalPhaseMeter() = default;

float VocalPhaseMeter::peak(const float *left, const float *right, uint32_t frames) noexcept {
    float maximum = 0;
    for (uint32_t i = 0; i < frames; ++i) {
        maximum = std::max(maximum, std::abs(left[i]));
        if (right) maximum = std::max(maximum, std::abs(right[i]));
    }
    return std::isfinite(maximum) ? maximum : 0;
}

void VocalPhaseMeter::submit(float inputPeak, const float *left, const float *right, uint32_t frames) noexcept {
    if (right && frames > 0) {
        const float prior = state_->phase.load(std::memory_order_relaxed);
        const float measured = studio_vocal_phase_correlation(left, right, frames);
        state_->phase.store(prior + 0.22f * (measured - prior), std::memory_order_relaxed);
    }
    state_->publish(inputPeak, peak(left, right, frames));
}

float VocalPhaseMeter::correlation() const noexcept { return state_->phase.load(std::memory_order_relaxed); }
void VocalPhaseMeter::pollIPC(const char *path) noexcept { state_->pollIPC(path); }
void VocalPhaseMeter::stop() noexcept { state_->stop(); }
