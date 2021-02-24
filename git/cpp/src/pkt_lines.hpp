#pragma once

// Git's pkt-line framing: four hex digits giving the length (including those
// four digits), then the data. "0000" is a flush packet that marks the end of
// a section, and it carries no data.

#include <cstddef>
#include <optional>
#include <string>
#include <string_view>

namespace git {

class PktLines {
public:
    explicit PktLines(std::string_view data) : data_(data) {}

    bool has_more() const { return position_ + 4 <= data_.size(); }

    // The next line's data, or nothing for a flush packet.
    std::optional<std::string_view> next();

    // Whatever comes after the lines read so far. The packfile, after the upload-pack NAK.
    std::string_view rest() const { return data_.substr(position_); }

    static void write(std::string& out, std::string_view line);
    static void write_flush(std::string& out) { out += "0000"; }

private:
    std::string_view data_;
    std::size_t position_ = 0;
};

}  // namespace git
