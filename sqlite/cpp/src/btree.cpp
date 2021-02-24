#include "btree.hpp"

#include "records.hpp"

#include <algorithm>
#include <stdexcept>

void BTree::scan_table(std::uint32_t root_page, const RowVisitor& visitor) {
    auto page = database_.page(root_page);
    for (int i = 0; i < page->cell_count(); ++i) {
        Cursor cell = page->cell(i);
        if (page->is_leaf()) {
            std::int64_t size = cell.varint();
            std::int64_t rowid = cell.varint();
            visitor(rowid, read_payload(cell, size, true));
        } else {
            scan_table(cell.u32(), visitor);
        }
    }
    if (!page->is_leaf()) {
        scan_table(page->right_most_pointer(), visitor);
    }
}

std::int64_t BTree::count_rows(std::uint32_t root_page) {
    auto page = database_.page(root_page);
    if (page->is_leaf()) {
        return page->cell_count();
    }
    std::int64_t count = count_rows(page->right_most_pointer());
    for (int i = 0; i < page->cell_count(); ++i) {
        count += count_rows(page->cell(i).u32());
    }
    return count;
}

std::optional<std::vector<std::uint8_t>> BTree::find_row(std::uint32_t root_page, std::int64_t rowid) {
    auto page = database_.page(root_page);
    while (!page->is_leaf()) {
        // The row is under the first cell whose key is at least the rowid,
        // or under the right-most pointer if every key is smaller.
        std::uint32_t child = page->right_most_pointer();
        int low = 0;
        int high = page->cell_count() - 1;
        while (low <= high) {
            int middle = low + (high - low) / 2;
            Cursor cell = page->cell(middle);
            std::uint32_t left_child = cell.u32();
            if (cell.varint() >= rowid) {
                child = left_child;
                high = middle - 1;
            } else {
                low = middle + 1;
            }
        }
        page = database_.page(child);
    }

    int low = 0;
    int high = page->cell_count() - 1;
    while (low <= high) {
        int middle = low + (high - low) / 2;
        Cursor cell = page->cell(middle);
        std::int64_t size = cell.varint();
        std::int64_t key = cell.varint();
        if (key == rowid) {
            return read_payload(cell, size, true);
        }
        if (key < rowid) {
            low = middle + 1;
        } else {
            high = middle - 1;
        }
    }
    return std::nullopt;
}

void BTree::search_index(std::uint32_t root_page, const Value& key,
                         const std::function<void(std::int64_t)>& rowids) {
    auto page = database_.page(root_page);
    for (int i = 0; i < page->cell_count(); ++i) {
        Cursor cell = page->cell(i);
        std::uint32_t left_child = page->is_leaf() ? 0 : cell.u32();
        std::int64_t size = cell.varint();
        std::vector<Value> entry = records::decode(read_payload(cell, size, false), database_.text_encoding());
        if (entry.empty()) {
            throw std::runtime_error("empty index entry");
        }
        int comparison = values::compare(entry.front(), key);
        if (comparison < 0) {
            continue; // this entry, and everything to its left, is too small
        }
        if (!page->is_leaf()) {
            search_index(left_child, key, rowids);
        }
        if (comparison > 0) {
            return; // everything from here on is too big
        }
        rowids(std::get<std::int64_t>(entry.back())); // the last column of an index entry is the rowid
    }
    if (!page->is_leaf()) {
        search_index(page->right_most_pointer(), key, rowids);
    }
}

/**
 * Reads a cell's payload. A payload too big for its page keeps only its
 * first part here. The rest goes in a chain of overflow pages, each of
 * which starts with the number of the next one.
 */
std::vector<std::uint8_t> BTree::read_payload(Cursor& cell, std::int64_t size, bool table_leaf) {
    std::int64_t usable = database_.usable_size();
    std::int64_t max_local = table_leaf ? usable - 35 : (usable - 12) * 64 / 255 - 23;
    if (size < 0) {
        throw std::runtime_error("database disk image is malformed");
    }
    if (size <= max_local) {
        auto bytes = cell.take(static_cast<std::size_t>(size));
        return {bytes.begin(), bytes.end()};
    }

    // How much stays on the page comes from this formula in the file format docs.
    std::int64_t min_local = (usable - 12) * 32 / 255 - 23;
    std::int64_t local = min_local + (size - min_local) % (usable - 4);
    if (local > max_local) {
        local = min_local;
    }

    auto first = cell.take(static_cast<std::size_t>(local));
    std::vector<std::uint8_t> payload(first.begin(), first.end());
    payload.reserve(static_cast<std::size_t>(size));
    std::uint32_t overflow_page = cell.u32();
    while (static_cast<std::int64_t>(payload.size()) < size) {
        auto overflow = database_.page(overflow_page);
        Cursor cursor(overflow->data(), 0);
        overflow_page = cursor.u32();
        auto chunk = std::min(size - static_cast<std::int64_t>(payload.size()), usable - 4);
        auto bytes = cursor.take(static_cast<std::size_t>(chunk));
        payload.insert(payload.end(), bytes.begin(), bytes.end());
    }
    return payload;
}
