#include "files.hpp"

#include <algorithm>

#if defined(__has_include)
#if __has_include(<filesystem>) && __cplusplus >= 201703L
#define GREP_HAVE_FILESYSTEM 1
#endif
#endif

#ifdef GREP_HAVE_FILESYSTEM

#include <filesystem>
#include <system_error>

namespace files {

Kind kind_of(const std::string& path) {
    std::error_code ec;
    const auto status = std::filesystem::status(path, ec);
    if (ec || !std::filesystem::exists(status)) {
        return Kind::Missing;
    }
    if (std::filesystem::is_directory(status)) {
        return Kind::Directory;
    }
    return std::filesystem::is_regular_file(status) ? Kind::Regular : Kind::Other;
}

bool list_directory(const std::string& path, std::vector<std::string>& names, std::string& error) {
    std::error_code ec;
    std::filesystem::directory_iterator it(path, ec);
    for (; !ec && it != std::filesystem::directory_iterator(); it.increment(ec)) {
        names.push_back(it->path().filename().string());
    }
    if (ec) {
        error = ec.message();
        return false;
    }
    std::sort(names.begin(), names.end());
    return true;
}

} // namespace files

#else // POSIX fallback, for compilers without <filesystem>

#include <cerrno>
#include <cstring>
#include <dirent.h>
#include <sys/stat.h>

namespace files {

Kind kind_of(const std::string& path) {
    struct stat info;
    if (stat(path.c_str(), &info) != 0) {
        return Kind::Missing;
    }
    if (S_ISDIR(info.st_mode)) {
        return Kind::Directory;
    }
    return S_ISREG(info.st_mode) ? Kind::Regular : Kind::Other;
}

bool list_directory(const std::string& path, std::vector<std::string>& names, std::string& error) {
    DIR* directory = opendir(path.c_str());
    if (directory == nullptr) {
        error = std::strerror(errno);
        return false;
    }
    while (const dirent* entry = readdir(directory)) {
        const std::string name = entry->d_name;
        if (name != "." && name != "..") {
            names.push_back(name);
        }
    }
    closedir(directory);
    std::sort(names.begin(), names.end());
    return true;
}

} // namespace files

#endif
