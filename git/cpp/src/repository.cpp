#include "repository.hpp"

#include <openssl/evp.h>
#include <zlib.h>

#include <cctype>
#include <fstream>
#include <iterator>
#include <stdexcept>
#include <utility>

#include <unistd.h>

namespace fs = std::filesystem;

namespace git {

Repository::Repository(fs::path work_tree)
    : work_tree_(std::move(work_tree)), git_directory_(work_tree_ / ".git") {}

void Repository::init(const std::string& branch) const {
    fs::create_directories(git_directory_ / "objects");
    fs::create_directories(git_directory_ / "refs" / "heads");
    fs::create_directories(git_directory_ / "refs" / "tags");
    write_file(git_directory_ / "HEAD", "ref: refs/heads/" + branch + "\n");
}

static std::string with_header(std::string_view type, std::string_view content) {
    std::string stored(type);
    stored += ' ';
    stored += std::to_string(content.size());
    stored += '\0';
    stored.append(content);
    return stored;
}

std::string Repository::write(std::string_view type, std::string_view content) const {
    const std::string stored = with_header(type, content);
    const std::string hash = to_hex(sha1(stored));
    const fs::path file = object_path(hash);
    if (!fs::exists(file)) {
        fs::create_directories(file.parent_path());
        // Write somewhere else first and move it into place, so a crash can't leave half an object behind.
        const fs::path temporary = file.parent_path() / ("tmp_obj_" + std::to_string(::getpid()) + "_" + hash.substr(2));
        write_file(temporary, zlib_deflate(stored));
        fs::rename(temporary, file);
    }
    return hash;
}

GitObject Repository::read(const std::string& hash) const {
    bool valid = hash.size() == 40;
    for (char c : hash) {
        valid = valid && std::isxdigit(static_cast<unsigned char>(c));
    }
    if (!valid || !fs::exists(object_path(hash))) {
        throw std::runtime_error("Not a valid object name " + hash);
    }
    const std::string stored = zlib_inflate(read_file(object_path(hash)));
    const auto space = stored.find(' ');
    const auto nul = stored.find('\0');
    if (space == std::string::npos || nul == std::string::npos || nul < space) {
        throw std::runtime_error("object " + hash + " is corrupt");
    }
    return GitObject{stored.substr(0, space), stored.substr(nul + 1)};
}

void Repository::write_ref(const std::string& name, const std::string& hash) const {
    const fs::path ref = git_directory_ / name;
    fs::create_directories(ref.parent_path());
    write_file(ref, hash + "\n");
}

fs::path Repository::object_path(const std::string& hash) const {
    // The first two hex digits become a directory, so no one directory ends up with millions of files.
    return git_directory_ / "objects" / hash.substr(0, 2) / hash.substr(2);
}

std::string hash_object(std::string_view type, std::string_view content) {
    return to_hex(sha1(with_header(type, content)));
}

std::string sha1(std::string_view data) {
    unsigned char digest[EVP_MAX_MD_SIZE];
    unsigned int length = 0;
    if (EVP_Digest(data.data(), data.size(), digest, &length, EVP_sha1(), nullptr) != 1) {
        throw std::runtime_error("SHA-1 failed");
    }
    return std::string(reinterpret_cast<const char*>(digest), length);
}

std::string to_hex(std::string_view raw) {
    static constexpr char digits[] = "0123456789abcdef";
    std::string hex;
    hex.reserve(raw.size() * 2);
    for (unsigned char byte : raw) {
        hex += digits[byte >> 4];
        hex += digits[byte & 0x0F];
    }
    return hex;
}

static int hex_value(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

std::string from_hex(std::string_view hex) {
    if (hex.size() % 2 != 0) {
        throw std::runtime_error("bad hash " + std::string(hex));
    }
    std::string raw;
    raw.reserve(hex.size() / 2);
    for (std::size_t i = 0; i < hex.size(); i += 2) {
        const int high = hex_value(hex[i]);
        const int low = hex_value(hex[i + 1]);
        if (high < 0 || low < 0) {
            throw std::runtime_error("bad hash " + std::string(hex));
        }
        raw += static_cast<char>((high << 4) | low);
    }
    return raw;
}

std::string zlib_deflate(std::string_view data) {
    uLongf size = compressBound(static_cast<uLong>(data.size()));
    std::string out(size, '\0');
    if (compress2(reinterpret_cast<Bytef*>(out.data()), &size, reinterpret_cast<const Bytef*>(data.data()),
                  static_cast<uLong>(data.size()), Z_DEFAULT_COMPRESSION) != Z_OK) {
        throw std::runtime_error("compression failed");
    }
    out.resize(size);
    return out;
}

std::string zlib_inflate(std::string_view data, std::size_t* consumed) {
    z_stream stream{};
    if (inflateInit(&stream) != Z_OK) {
        throw std::runtime_error("zlib couldn't start");
    }
    stream.next_in = reinterpret_cast<Bytef*>(const_cast<char*>(data.data()));
    stream.avail_in = static_cast<uInt>(data.size());

    std::string out;
    char buffer[16384];
    int status = Z_OK;
    while (status != Z_STREAM_END) {
        stream.next_out = reinterpret_cast<Bytef*>(buffer);
        stream.avail_out = sizeof buffer;
        status = inflate(&stream, Z_NO_FLUSH);
        if (status != Z_OK && status != Z_STREAM_END) {
            // Z_BUF_ERROR here means the input ran out before the stream ended.
            inflateEnd(&stream);
            throw std::runtime_error("compressed data is corrupt or truncated");
        }
        out.append(buffer, sizeof buffer - stream.avail_out);
    }
    if (consumed != nullptr) {
        *consumed = stream.total_in;
    }
    inflateEnd(&stream);
    return out;
}

std::string read_file(const fs::path& path) {
    std::ifstream in(path, std::ios::binary);
    if (!in) {
        throw std::runtime_error("couldn't read " + path.string());
    }
    return std::string(std::istreambuf_iterator<char>(in), std::istreambuf_iterator<char>());
}

void write_file(const fs::path& path, std::string_view data) {
    std::ofstream out(path, std::ios::binary | std::ios::trunc);
    out.write(data.data(), static_cast<std::streamsize>(data.size()));
    if (!out) {
        throw std::runtime_error("couldn't write " + path.string());
    }
}

}  // namespace git
