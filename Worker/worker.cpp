#include "SharedLogging.hpp"
#include "SharedState.hpp"

#include <chrono>
#include <cstdlib>
#include <fcntl.h>
#include <iostream>
#include <semaphore.h>
#include <string>
#include <sys/mman.h>
#include <thread>
#include <unistd.h>

namespace {

int failBeforeMapping(const std::string& message) {
    IPCLog::appendLine("Worker", message);
    std::cerr << "[Worker] " << message << '\n';
    return 1;
}

bool notifyBroker(sem_t* semaphore, const std::string& context) {
    if (sem_post(semaphore) == -1) {
        IPCLog::appendLine("Worker", IPCLog::errnoMessage(("sem_post " + context).c_str()));
        return false;
    }
    return true;
}

void closeSemaphore(sem_t* semaphore) {
    if (semaphore != SEM_FAILED && sem_close(semaphore) == -1) {
        IPCLog::appendLine("Worker", IPCLog::errnoMessage("sem_close"));
    }
}

int failWithState(IPCShared::SharedState* state, sem_t* semaphore, uint32_t pid, const std::string& message) {
    IPCLog::appendLine("Worker", message);
    IPCShared::setError(state, pid, message.c_str());
    notifyBroker(semaphore, "failure");
    std::cerr << "[Worker] " << message << '\n';
    return 1;
}

}  // namespace

int main(int argc, char* argv[]) {
    if (argc < 3) {
        return failBeforeMapping("missing required arguments: <file-path> <message>");
    }

    const char* shmName = std::getenv("IPC_SHM_NAME");
    if (shmName == nullptr || shmName[0] == '\0') {
        return failBeforeMapping("missing IPC_SHM_NAME environment variable");
    }

    const char* semName = std::getenv("IPC_SEM_NAME");
    if (semName == nullptr || semName[0] == '\0') {
        return failBeforeMapping("missing IPC_SEM_NAME environment variable");
    }

    const std::string targetPath = argv[1];
    const std::string message = argv[2];
    const uint32_t myPid = static_cast<uint32_t>(getpid());

    IPCLog::appendLine("Worker", "start path=" + targetPath +
                                 " message=" + message +
                                 " shm=" + shmName +
                                 " sem=" + semName);

    sem_t* semaphore = sem_open(semName, 0);
    if (semaphore == SEM_FAILED) {
        return failBeforeMapping(IPCLog::errnoMessage("sem_open"));
    }

    int fd = shm_open(shmName, O_RDWR, 0);
    if (fd == -1) {
        closeSemaphore(semaphore);
        return failBeforeMapping(IPCLog::errnoMessage("shm_open"));
    }

    void* mapping = mmap(nullptr,
                         sizeof(IPCShared::SharedState),
                         PROT_READ | PROT_WRITE,
                         MAP_SHARED,
                         fd,
                         0);
    if (mapping == MAP_FAILED) {
        std::string error = IPCLog::errnoMessage("mmap");
        close(fd);
        closeSemaphore(semaphore);
        return failBeforeMapping(error);
    }

    auto* state = static_cast<IPCShared::SharedState*>(mapping);
    state->status.store(IPCShared::kStatusRunning, std::memory_order_release);
    state->progress.store(0, std::memory_order_relaxed);

    if (IPCShared::tryLock(state, myPid)) {
        IPCShared::copyCString(state->current_file, IPCShared::kCurrentFileCapacity, "starting");
        IPCShared::copyCString(state->error_message, IPCShared::kErrorMessageCapacity, "");
        IPCShared::unlock(state);
    }
    notifyBroker(semaphore, "initial state");

    if (message == "fail-worker") {
        int result = failWithState(state, semaphore, myPid, "worker received fail-worker test message");
        munmap(mapping, sizeof(IPCShared::SharedState));
        close(fd);
        closeSemaphore(semaphore);
        return result;
    }

    for (uint32_t percent = 1; percent <= 100; ++percent) {
        state->progress.store(percent, std::memory_order_relaxed);

        if (IPCShared::tryLock(state, myPid)) {
            std::string fileName = "Extracting_file_" + std::to_string(percent) + ".txt";
            IPCShared::copyCString(state->current_file, IPCShared::kCurrentFileCapacity, fileName.c_str());
            IPCShared::unlock(state);
        }

        notifyBroker(semaphore, "progress " + std::to_string(percent));

        if (percent == 1 || percent == 50 || percent == 100) {
            IPCLog::appendLine("Worker", "progress=" + std::to_string(percent));
        }

        std::this_thread::sleep_for(std::chrono::milliseconds(50));
    }

    if (IPCShared::tryLock(state, myPid)) {
        IPCShared::copyCString(state->current_file, IPCShared::kCurrentFileCapacity, "complete");
        IPCShared::unlock(state);
    }

    state->status.store(IPCShared::kStatusSucceeded, std::memory_order_release);
    notifyBroker(semaphore, "success");
    IPCLog::appendLine("Worker", "success path=" + targetPath);
    std::cout << "[Worker C++] Successfully processed: " << targetPath << " message=" << message << '\n';

    munmap(mapping, sizeof(IPCShared::SharedState));
    close(fd);
    closeSemaphore(semaphore);
    return 0;
}
