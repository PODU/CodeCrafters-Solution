#include "index.hpp"

#include <algorithm>
#include <string_view>

namespace git::index {

static void put32(std::string& out, std::uint32_t value) {
    out += static_cast<char>((value >> 24) & 0xFF);
    out += static_cast<char>((value >> 16) & 0xFF);
    out += static_cast<char>((value >> 8) & 0xFF);
    out += static_cast<char>(value & 0xFF);
}

static void put16(std::string& out, std::uint16_t value) {
    out += static_cast<char>((value >> 8) & 0xFF);
    out += static_cast<char>(value & 0xFF);
}

void write(const Repository& repository, std::vector<Entry> entries) {
    std::sort(entries.begin(), entries.end(), [](const Entry& a, const Entry& b) {
        return std::lexicographical_compare(a.path.begin(), a.path.end(), b.path.begin(), b.path.end(),
                                            [](char x, char y) {
                                                return static_cast<unsigned char>(x) < static_cast<unsigned char>(y);
                                            });
    });

    std::string out = "DIRC";
    put32(out, 2);
    put32(out, static_cast<std::uint32_t>(entries.size()));

    for (const Entry& entry : entries) {
        // ctime, mtime, device, inode, owner and group are left at zero. Git sees
        // the stat data doesn't match, checks the contents instead, and fills it in.
        out.append(24, '\0');
        put32(out, static_cast<std::uint32_t>(std::stoul(entry.mode, nullptr, 8)));
        put32(out, 0);  // uid
        put32(out, 0);  // gid
        put32(out, static_cast<std::uint32_t>(entry.size));
        out += from_hex(entry.hash);
        put16(out, static_cast<std::uint16_t>(std::min<std::size_t>(entry.path.size(), 0xFFF)));
        out += entry.path;
        // Each entry is NUL-padded to a multiple of 8 bytes, with at least one NUL.
        out.append(8 - ((62 + entry.path.size()) % 8), '\0');
    }

    out += sha1(out);  // the file ends with a checksum of everything before it
    write_file(repository.git_directory() / "index", out);
}

}  // namespace git::index
