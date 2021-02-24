#pragma once

#include "database.hpp"
#include "values.hpp"

#include <cstdint>
#include <functional>
#include <optional>
#include <span>
#include <vector>

/**
 * Walks the b-trees that hold tables and indexes.
 *
 * Tables are b+trees keyed by rowid: the rows live in the leaves, and interior
 * cells hold a child page plus the largest rowid in that child. Index entries
 * live in interior cells as well as leaves, so a search has to look at both.
 */
class BTree {
public:
    /** The payload is only good until the visitor returns. */
    using RowVisitor = std::function<void(std::int64_t rowid, std::span<const std::uint8_t> payload)>;

    explicit BTree(Database& database) : database_(database) {}

    /** Visits every row of a table, in rowid order. */
    void scan_table(std::uint32_t root_page, const RowVisitor& visitor);

    /** Counts rows without decoding any of them. */
    std::int64_t count_rows(std::uint32_t root_page);

    std::optional<std::vector<std::uint8_t>> find_row(std::uint32_t root_page, std::int64_t rowid);

    /**
     * Hands over the rowid of every index entry whose first column equals key.
     * Entries are sorted, so whole subtrees that are all too small or all too
     * big get skipped without being read.
     */
    void search_index(std::uint32_t root_page, const Value& key, const std::function<void(std::int64_t)>& rowids);

private:
    std::vector<std::uint8_t> read_payload(Cursor& cell, std::int64_t size, bool table_leaf);

    Database& database_;
};
