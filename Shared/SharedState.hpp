#pragma once

#include <atomic>
#include <cstddef>
#include <cstdint>
#include <cstring>

namespace IPCShared {

static constexpr uint32_t kStatusIdle = 0;
static constexpr uint32_t kStatusRunning = 1;
static constexpr uint32_t kStatusSucceeded = 2;
static constexpr uint32_t kStatusFailed = 3;

static constexpr std::size_t kCurrentFileCapacity = 1024;
static constexpr std::size_t kErrorMessageCapacity = 1024;

struct alignas(64) SharedState {
    std::atomic<uint32_t> locker_pid;
    std::atomic<uint32_t> status;
    std::atomic<uint32_t> progress;
    char current_file[kCurrentFileCapacity];
    char error_message[kErrorMessageCapacity];

    SharedState() noexcept
        : locker_pid(0), status(kStatusIdle), progress(0), current_file{}, error_message{} {}
};

static_assert(std::atomic<uint32_t>::is_always_lock_free,
              "SharedState requires lock-free 32-bit atomics for cross-process use.");
static_assert(alignof(SharedState) >= alignof(std::atomic<uint32_t>),
              "SharedState must preserve atomic alignment.");
static_assert(offsetof(SharedState, locker_pid) == 0, "Unexpected locker_pid offset.");
static_assert(offsetof(SharedState, status) == 4, "Unexpected status offset.");
static_assert(offsetof(SharedState, progress) == 8, "Unexpected progress offset.");
static_assert(offsetof(SharedState, current_file) == 12, "Unexpected current_file offset.");
static_assert(offsetof(SharedState, error_message) == 12 + kCurrentFileCapacity,
              "Unexpected error_message offset.");

inline bool tryLock(SharedState* state, uint32_t myPid) noexcept {
    uint32_t expected = 0;
    return state->locker_pid.compare_exchange_strong(
        expected, myPid, std::memory_order_acquire, std::memory_order_relaxed);
}

inline void unlock(SharedState* state) noexcept {
    state->locker_pid.store(0, std::memory_order_release);
}

inline void copyCString(char* destination, std::size_t capacity, const char* source) noexcept {
    if (capacity == 0) {
        return;
    }
    if (source == nullptr) {
        destination[0] = '\0';
        return;
    }
    std::strncpy(destination, source, capacity - 1);
    destination[capacity - 1] = '\0';
}

inline void setError(SharedState* state, uint32_t myPid, const char* message) noexcept {
    if (tryLock(state, myPid)) {
        copyCString(state->error_message, kErrorMessageCapacity, message);
        unlock(state);
    }
    state->status.store(kStatusFailed, std::memory_order_release);
}

}  // namespace IPCShared
