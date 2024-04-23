#include "aof.hpp"

#include <fcntl.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>

#include <cerrno>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iterator>
#include <optional>
#include <sstream>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>

#include "config.hpp"
#include "resp.hpp"
#include "resp_reader.hpp"
#include "util.hpp"

namespace fs = std::filesystem;

namespace {

std::string readWholeFile(const fs::path& file) {
    std::ifstream in(file, std::ios::binary);
    if (!in) {
        throw std::runtime_error("couldn't open " + file.string());
    }
    return std::string((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
}

void writeWholeFile(const fs::path& file, const std::string& contents) {
    std::ofstream out(file, std::ios::binary | std::ios::trunc);
    out << contents;
    if (!out) {
        throw std::runtime_error("couldn't write " + file.string());
    }
}

/// Manifest lines look like: file appendonly.aof.1.incr.aof seq 1 type i
std::string incrementalFileIn(const fs::path& manifest, const std::string& baseName) {
    std::optional<std::string> found;
    std::istringstream lines(readWholeFile(manifest));
    std::string line;
    while (std::getline(lines, line)) {
        std::vector<std::string> words = splitWords(line);
        std::optional<std::string> name;
        std::optional<std::string> type;
        for (std::size_t i = 0; i + 1 < words.size(); i += 2) {
            if (words[i] == "file") {
                name = words[i + 1];
            } else if (words[i] == "type") {
                type = words[i + 1];
            }
        }
        if (type == "i" && name) {
            found = name;  // if there are several, the last one is the newest
        }
    }
    return found ? *found : baseName + ".1.incr.aof";
}

void replayFrom(const fs::path& file, const std::function<void(const Args&)>& replay) {
    RespReader reader(readWholeFile(file));
    try {
        while (auto command = reader.readCommand()) {
            if (!command->empty()) {
                replay(*command);
            }
        }
    } catch (const EofError&) {
        // A crash can leave half a command at the end. Everything before it still counts.
    }
}

}  // namespace

Aof::Aof(int fd, bool syncEveryWrite) : fd_(fd), syncEveryWrite_(syncEveryWrite) {}

Aof::~Aof() {
    ::close(fd_);
}

std::unique_ptr<Aof> Aof::open(const Config& config, const std::function<void(const Args&)>& replay) {
    fs::path directory = fs::path(*config.get("dir")) / *config.get("appenddirname");
    std::string baseName = *config.get("appendfilename");
    fs::path manifest = directory / (baseName + ".manifest");

    std::string fileName;
    if (fs::exists(manifest)) {
        fileName = incrementalFileIn(manifest, baseName);
    } else {
        fs::create_directories(directory);
        fileName = baseName + ".1.incr.aof";
        writeWholeFile(directory / fileName, "");
        writeWholeFile(manifest, "file " + fileName + " seq 1 type i\n");
    }

    fs::path file = directory / fileName;
    if (fs::exists(file)) {
        replayFrom(file, replay);
    }
    int fd = ::open(file.c_str(), O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) {
        throw std::runtime_error("couldn't open " + file.string() + ": " + std::strerror(errno));
    }
    return std::unique_ptr<Aof>(new Aof(fd, equalsIgnoreCase(*config.get("appendfsync"), "always")));
}

void Aof::append(const Args& command) {
    std::string encoded = resp::bulkArray(command);
    const char* data = encoded.data();
    std::size_t left = encoded.size();
    while (left > 0) {
        ssize_t n = ::write(fd_, data, left);
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            throw std::runtime_error(std::string("couldn't write to the append-only file: ") + std::strerror(errno));
        }
        data += n;
        left -= static_cast<std::size_t>(n);
    }
    if (syncEveryWrite_) {
        // "always" means it must be on disk before the client hears back.
        ::fdatasync(fd_);
    }
}
