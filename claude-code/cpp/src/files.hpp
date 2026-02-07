#pragma once

#include <filesystem>
#include <stdexcept>
#include <string>

/**
 * Whole-file reads and writes, failing with the same messages Java's Files
 * methods give, since those messages are what the model sees when a tool fails.
 */
namespace files {

/** The file doesn't exist. Like Java's NoSuchFileException, the message is the path. */
struct NotFound : std::runtime_error {
    explicit NotFound(const std::string& path) : std::runtime_error(path) {}
};

/** Files.readString(file, UTF_8): the contents, which must be valid UTF-8. */
std::string readUtf8(const std::filesystem::path& file);

void createDirectories(const std::filesystem::path& dir);

/** Files.writeString(file, contents, UTF_8): creates or truncates the file. */
void write(const std::filesystem::path& file, const std::string& contents);

}  // namespace files
