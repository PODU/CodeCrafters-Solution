#pragma once

// The .git directory, and the object database inside it. Every object is stored
// as its own zlib-compressed file, named after the SHA-1 of "<type> <size>\0<content>".
//
// Byte buffers are kept in std::string: it holds arbitrary bytes, NULs included.

#include <cstddef>
#include <filesystem>
#include <string>
#include <string_view>

namespace git {

struct GitObject {
    std::string type;
    std::string content;
};

class Repository {
public:
    explicit Repository(std::filesystem::path work_tree);

    void init(const std::string& branch) const;

    // Stores an object, if it isn't already there, and returns its hash in hex.
    std::string write(std::string_view type, std::string_view content) const;

    GitObject read(const std::string& hash) const;

    void write_ref(const std::string& name, const std::string& hash) const;

    const std::filesystem::path& work_tree() const { return work_tree_; }
    const std::filesystem::path& git_directory() const { return git_directory_; }

private:
    std::filesystem::path object_path(const std::string& hash) const;

    std::filesystem::path work_tree_;
    std::filesystem::path git_directory_;
};

// The hash an object would get, without storing it.
std::string hash_object(std::string_view type, std::string_view content);

// SHA-1 of the data, as 20 raw bytes.
std::string sha1(std::string_view data);

std::string to_hex(std::string_view raw);
std::string from_hex(std::string_view hex);

std::string zlib_deflate(std::string_view data);

// Inflates one zlib stream from the start of `data`. Anything after the stream is
// left alone; if `consumed` is given, it receives how many input bytes the stream used.
std::string zlib_inflate(std::string_view data, std::size_t* consumed = nullptr);

std::string read_file(const std::filesystem::path& path);
void write_file(const std::filesystem::path& path, std::string_view data);

}  // namespace git
