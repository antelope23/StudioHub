#include "StudioVocalMeterBroker.h"

#include <atomic>
#include <bit>
#include <cerrno>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <fcntl.h>
#include <filesystem>
#include <memory>
#include <poll.h>
#include <string>
#include <sys/file.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <thread>
#include <unistd.h>
#include <uuid/uuid.h>
#include <vector>

namespace {
constexpr size_t segmentSize = 64;
constexpr size_t snapshotOffset = 16;
constexpr unsigned char posixSegment = 1;
constexpr unsigned char fileSegment = 2;
constexpr int maxClients = 64;
static_assert(std::atomic_ref<uint64_t>::is_always_lock_free);
static_assert(std::endian::native == std::endian::little);

struct FileDescriptor {
    int fd;
    explicit FileDescriptor(int value = -1) : fd(value) {}
    ~FileDescriptor() { if (fd >= 0) close(fd); }
    FileDescriptor(const FileDescriptor&) = delete;
    FileDescriptor& operator=(const FileDescriptor&) = delete;
};

std::string randomBase32() {
    uuid_t bytes;
    uuid_generate_random(bytes);
    constexpr char alphabet[] = "abcdefghijklmnopqrstuvwxyz234567";
    std::string name;
    name.reserve(26);
    uint32_t bits = 0;
    int count = 0;
    for (const uint8_t byte : bytes) {
        bits = (bits << 8) | byte;
        count += 8;
        while (count >= 5) {
            count -= 5;
            name.push_back(alphabet[(bits >> count) & 31]);
        }
    }
    name.push_back(alphabet[(bits << (5 - count)) & 31]);
    return name;
}

void configureSocket(int fd) {
    fcntl(fd, F_SETFD, FD_CLOEXEC);
    fcntl(fd, F_SETFL, O_NONBLOCK);
    int enabled = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, sizeof enabled);
}

bool sendSegment(int peer, unsigned char type, int fd) {
    iovec payload {&type, 1};
    alignas(cmsghdr) unsigned char control[CMSG_SPACE(sizeof(fd))]{};
    msghdr message{};
    message.msg_iov = &payload;
    message.msg_iovlen = 1;
    message.msg_control = control;
    message.msg_controllen = sizeof control;
    cmsghdr* header = CMSG_FIRSTHDR(&message);
    header->cmsg_level = SOL_SOCKET;
    header->cmsg_type = SCM_RIGHTS;
    header->cmsg_len = CMSG_LEN(sizeof(fd));
    std::memcpy(CMSG_DATA(header), &fd, sizeof(fd));
    return sendmsg(peer, &message, 0) == 1;
}

struct Client {
    FileDescriptor socket;
    void* segment = MAP_FAILED;
    std::string filePath;
    explicit Client(int fd) : socket(fd) {}

    ~Client() {
        if (segment != MAP_FAILED) munmap(segment, segmentSize);
        if (!filePath.empty()) unlink(filePath.c_str());
    }

    bool openSegment(unsigned char type, const std::filesystem::path& container) {
        const auto name = randomBase32();
        int fd;
        if (type == posixSegment) {
            const auto key = "shv3." + name;
            fd = shm_open(key.c_str(), O_CREAT | O_EXCL | O_RDWR, 0600);
            if (fd >= 0) {
                if (shm_unlink(key.c_str()) != 0) {
                    close(fd);
                    return false;
                }
                fcntl(fd, F_SETFD, FD_CLOEXEC);
            }
        } else if (type == fileSegment) {
            auto parent = container;
            for (const char* name : {"ipc", "v3"}) {
                parent /= name;
                std::error_code error;
                std::filesystem::create_directory(parent, error);
                if (error || !std::filesystem::is_directory(std::filesystem::symlink_status(parent, error)) || error) {
                    return false;
                }
            }
            const auto path = parent / (name + ".shm");
            fd = open(path.c_str(), O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0600);
            if (fd >= 0) filePath = path.string();
        } else {
            return false;
        }
        FileDescriptor backing(fd);
        if (fd < 0 || ftruncate(fd, segmentSize) != 0) return false;
        segment = mmap(nullptr, segmentSize, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
        if (segment == MAP_FAILED) return false;
        const uint32_t header[] = {0x33564853, 1, segmentSize, 0};
        std::memcpy(segment, header, sizeof header);
        auto* word = reinterpret_cast<uint64_t*>(static_cast<unsigned char*>(segment) + snapshotOffset);
        std::construct_at(word, 0);
        return sendSegment(socket.fd, type, fd);
    }

    uint64_t snapshot() const {
        auto* word = reinterpret_cast<uint64_t*>(static_cast<unsigned char*>(segment) + snapshotOffset);
        return std::atomic_ref<uint64_t>(*word).load(std::memory_order_relaxed);
    }
};
} // namespace

struct StudioVocalMeterBroker {
    const std::filesystem::path container;
    const std::string socketPath;
    FileDescriptor lock;
    FileDescriptor listener;
    bool ownsSocket = false;
    std::atomic<uint64_t> lastSnapshot {0};
    std::atomic<bool> connected {false};
    std::jthread thread;

    explicit StudioVocalMeterBroker(const char* path)
        : container(std::filesystem::canonical(path)),
          socketPath((container / "shv3.sock").string()),
          lock(open((container / ".shv3.lock").c_str(), O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0600)),
          listener(socket(AF_UNIX, SOCK_STREAM, 0)) {}

    ~StudioVocalMeterBroker() {
        if (thread.joinable()) {
            thread.request_stop();
            thread.join();
        }
        if (ownsSocket) unlink(socketPath.c_str());
    }

    bool start() {
        sockaddr_un address{};
        if (listener.fd < 0 || lock.fd < 0 || flock(lock.fd, LOCK_EX | LOCK_NB) != 0 ||
            socketPath.size() >= sizeof address.sun_path) return false;

        struct stat stale{};
        if (lstat(socketPath.c_str(), &stale) == 0) {
            if (!S_ISSOCK(stale.st_mode) || stale.st_uid != geteuid() || unlink(socketPath.c_str()) != 0) {
                return false;
            }
        } else if (errno != ENOENT) {
            return false;
        }
        configureSocket(listener.fd);
        address.sun_family = AF_UNIX;
        address.sun_len = static_cast<uint8_t>(offsetof(sockaddr_un, sun_path) + socketPath.size() + 1);
        std::memcpy(address.sun_path, socketPath.c_str(), socketPath.size() + 1);
        if (bind(listener.fd, reinterpret_cast<sockaddr*>(&address), address.sun_len) != 0) return false;
        ownsSocket = true;
        if (chmod(socketPath.c_str(), 0600) != 0 || listen(listener.fd, 8) != 0) return false;
        thread = std::jthread([this](std::stop_token stop) { run(stop); });
        return true;
    }

    void run(std::stop_token stop) noexcept {
        try {
            std::vector<std::unique_ptr<Client>> clients;
            clients.reserve(maxClients);
            while (!stop.stop_requested()) {
                pollfd descriptors[maxClients + 1] {{listener.fd, POLLIN, 0}};
                for (size_t i = 0; i < clients.size(); ++i) {
                    descriptors[i + 1] = {clients[i]->socket.fd, POLLIN, 0};
                }
                const auto count = static_cast<nfds_t>(clients.size() + 1);
                if (poll(descriptors, count, 40) < 0) {
                    if (errno == EINTR) continue;
                    break;
                }

                for (size_t i = clients.size(); i > 0; --i) {
                    const short event = descriptors[i].revents;
                    if (event == 0) continue;
                    auto& client = *clients[i - 1];
                    unsigned char type = 0;
                    const bool ready = (event & (POLLERR | POLLHUP | POLLNVAL)) == 0 &&
                        recv(client.socket.fd, &type, 1, 0) == 1 &&
                        client.segment == MAP_FAILED && client.openSegment(type, container);
                    if (!ready) clients.erase(clients.begin() + (i - 1));
                }
                if (descriptors[0].revents & POLLIN) {
                    const int peer = accept(listener.fd, nullptr, nullptr);
                    if (peer >= 0) {
                        auto client = std::make_unique<Client>(peer);
                        uid_t uid;
                        gid_t gid;
                        if (clients.size() < maxClients && getpeereid(peer, &uid, &gid) == 0 && uid == geteuid()) {
                            configureSocket(peer);
                            clients.push_back(std::move(client));
                        }
                    }
                }
                bool hasSnapshot = false;
                for (auto client = clients.rbegin(); client != clients.rend(); ++client) {
                    if ((*client)->segment == MAP_FAILED) continue;
                    lastSnapshot.store((*client)->snapshot(), std::memory_order_relaxed);
                    hasSnapshot = true;
                    break;
                }
                connected.store(hasSnapshot, std::memory_order_release);
            }
        } catch (...) {
            // Local meters remain available if IPC fails.
        }
        connected.store(false, std::memory_order_release);
    }
};

StudioVocalMeterBroker* studio_vocal_meter_broker_start(const char* container_path) {
    if (container_path == nullptr) return nullptr;
    try {
        auto broker = std::make_unique<StudioVocalMeterBroker>(container_path);
        if (broker->start()) return broker.release();
    } catch (...) {}
    return nullptr;
}

void studio_vocal_meter_broker_stop(StudioVocalMeterBroker* broker) { delete broker; }

bool studio_vocal_meter_broker_snapshot(const StudioVocalMeterBroker* broker, float* input_peak, float* output_peak) {
    if (broker == nullptr || input_peak == nullptr || output_peak == nullptr ||
        !broker->connected.load(std::memory_order_acquire)) return false;
    const uint64_t value = broker->lastSnapshot.load(std::memory_order_relaxed);
    *input_peak = std::bit_cast<float>(static_cast<uint32_t>(value));
    *output_peak = std::bit_cast<float>(static_cast<uint32_t>(value >> 32));
    return true;
}
