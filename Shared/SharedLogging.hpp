#pragma once

#include <cerrno>
#include <cstdio>
#include <cstring>
#include <ctime>
#include <fcntl.h>
#include <string>
#include <sys/types.h>
#include <unistd.h>

namespace IPCLog {

static constexpr const char* kLogPath = "/tmp/ipc-xpc-example.log";

inline void appendLine(const std::string& component, const std::string& message) noexcept {
    int fd = open(kLogPath, O_CREAT | O_WRONLY | O_APPEND, 0644);
    if (fd == -1) {
        return;
    }

    std::time_t now = std::time(nullptr);
    char line[4096];
    int count = std::snprintf(line,
                              sizeof(line),
                              "%lld pid=%d [%s] %s\n",
                              static_cast<long long>(now),
                              static_cast<int>(getpid()),
                              component.c_str(),
                              message.c_str());
    if (count > 0) {
        std::size_t length = static_cast<std::size_t>(count);
        if (length >= sizeof(line)) {
            length = sizeof(line) - 1;
            line[length - 1] = '\n';
        }
        (void)write(fd, line, length);
    }

    close(fd);
}

inline std::string errnoMessage(const char* operation) {
    std::string result(operation ? operation : "operation");
    result += " failed: ";
    result += std::strerror(errno);
    return result;
}

}  // namespace IPCLog
