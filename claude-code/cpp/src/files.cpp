#include "files.hpp"

#include <cerrno>
#include <cstring>
#include <system_error>

#include <fcntl.h>
#include <unistd.h>

#include "text.hpp"

namespace fs = std::filesystem;

namespace files {
namespace {

/** How Java turns an errno into an exception message for a file operation. */
[[noreturn]] void fail(const fs::path& file, int error) {
    std::string path = file.string();
    switch (error) {
        case ENOENT: throw NotFound(path);
        case EACCES:  // AccessDeniedException
        case EEXIST:  // FileAlreadyExistsException
            throw std::runtime_error(path);
        default: throw std::runtime_error(path + ": " + std::strerror(error));
    }
}

}  // namespace

std::string readUtf8(const fs::path& file) {
    int fd;
    do {
        fd = ::open(file.c_str(), O_RDONLY | O_CLOEXEC);
    } while (fd < 0 && errno == EINTR);
    if (fd < 0) {
        fail(file, errno);
    }
    std::string bytes;
    char buffer[65536];
    while (true) {
        ssize_t n = ::read(fd, buffer, sizeof buffer);
        if (n < 0 && errno == EINTR) {
            continue;
        }
        if (n < 0) {
            int error = errno;
            ::close(fd);
            // Java reports a directory without naming it.
            throw std::runtime_error(error == EISDIR ? std::string("Is a directory") : std::strerror(error));
        }
        if (n == 0) {
            break;
        }
        bytes.append(buffer, static_cast<std::size_t>(n));
    }
    ::close(fd);
    if (!text::isValidUtf8(bytes)) {
        throw std::runtime_error("Input length = 1");  // Java's MalformedInputException
    }
    return bytes;
}

void createDirectories(const fs::path& dir) {
    std::error_code error;
    fs::create_directories(dir, error);
    if (error) {
        fail(dir, error.value());
    }
}

void write(const fs::path& file, const std::string& contents) {
    int fd;
    do {
        fd = ::open(file.c_str(), O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0666);
    } while (fd < 0 && errno == EINTR);
    if (fd < 0) {
        fail(file, errno);
    }
    std::size_t written = 0;
    while (written < contents.size()) {
        ssize_t n = ::write(fd, contents.data() + written, contents.size() - written);
        if (n < 0 && errno == EINTR) {
            continue;
        }
        if (n < 0) {
            int error = errno;
            ::close(fd);
            fail(file, error);
        }
        written += static_cast<std::size_t>(n);
    }
    if (::close(fd) != 0 && errno != EINTR) {
        fail(file, errno);
    }
}

}  // namespace files
