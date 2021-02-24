#pragma once

#include "page.hpp"
#include "records.hpp"

#include <cstdint>
#include <filesystem>
#include <fstream>
#include <list>
#include <memory>
#include <optional>
#include <string>
#include <unordered_map>
#include <utility>
#include <vector>

/** A SQLite database file, opened read-only. See https://www.sqlite.org/fileformat.html */
class Database {
public:
    /** A row of sqlite_schema: one table, index, view or trigger. */
    struct SchemaEntry {
        std::string type;
        std::string name;
        std::string table_name;
        std::uint32_t root_page = 0;
        std::optional<std::string> sql; // nullopt for SQLite's own indexes
    };

    /** Throws std::runtime_error if the file can't be read, or isn't a database. */
    explicit Database(const std::filesystem::path& path);

    Database(const Database&) = delete;
    Database& operator=(const Database&) = delete;

    std::uint32_t page_size() const {
        return page_size_;
    }

    /** The page size minus the bytes some extensions reserve at the end of each page. */
    std::uint32_t usable_size() const {
        return usable_size_;
    }

    TextEncoding text_encoding() const {
        return text_encoding_;
    }

    /**
     * Pages are numbered from 1. The page stays alive for as long as someone
     * holds on to it, even after it drops out of the cache.
     */
    std::shared_ptr<const Page> page(std::uint32_t number);

    /** sqlite_schema is an ordinary table whose b-tree is rooted at page 1. */
    std::vector<SchemaEntry> schema();

private:
    static constexpr std::size_t cache_capacity = 256;

    std::ifstream file_;
    std::uint32_t page_size_ = 0;
    std::uint32_t usable_size_ = 0;
    TextEncoding text_encoding_ = TextEncoding::utf8;

    // Lookups by rowid keep coming back to the same few interior pages, so keep
    // the most recently used pages around.
    std::list<std::uint32_t> recently_used_; // most recent first
    std::unordered_map<std::uint32_t, std::pair<std::shared_ptr<const Page>, std::list<std::uint32_t>::iterator>>
        cache_;
};
