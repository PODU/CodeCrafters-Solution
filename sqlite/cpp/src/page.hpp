#pragma once

#include "cursor.hpp"

#include <cstddef>
#include <cstdint>
#include <utility>
#include <vector>

/**
 * One b-tree page. The page header comes first, then an array of 2-byte
 * pointers to the cells, which live at the far end of the page.
 * Page 1 is special: the 100-byte file header sits in front of its page header.
 */
class Page {
public:
    static constexpr std::uint8_t interior_index = 0x02;
    static constexpr std::uint8_t interior_table = 0x05;
    static constexpr std::uint8_t leaf_index = 0x0A;
    static constexpr std::uint8_t leaf_table = 0x0D;

    Page(std::uint32_t number, std::vector<std::uint8_t> data)
        : number_(number), data_(std::move(data)), header_(number == 1 ? 100 : 0) {}

    std::uint32_t number() const {
        return number_;
    }

    const std::vector<std::uint8_t>& data() const {
        return data_;
    }

    std::uint8_t type() const {
        return Cursor(data_, header_).u8();
    }

    bool is_leaf() const {
        return type() == leaf_table || type() == leaf_index;
    }

    int cell_count() const {
        return Cursor(data_, header_ + 3).u16();
    }

    /** Interior pages point at one more child than they have cells: the right-most one. */
    std::uint32_t right_most_pointer() const {
        return Cursor(data_, header_ + 8).u32();
    }

    /** Where cell i starts, counted from the start of the page (even on page 1). */
    std::size_t cell_offset(int i) const {
        std::size_t header_size = is_leaf() ? 8 : 12;
        return Cursor(data_, header_ + header_size + 2 * static_cast<std::size_t>(i)).u16();
    }

    /** A cursor over the page's bytes. It's only good for as long as the page is. */
    Cursor cell(int i) const {
        return Cursor(data_, cell_offset(i));
    }

private:
    std::uint32_t number_;
    std::vector<std::uint8_t> data_;
    std::size_t header_;
};
