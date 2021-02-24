#include "database.hpp"

#include "btree.hpp"

#include <algorithm>
#include <array>
#include <stdexcept>
#include <string_view>

namespace {

constexpr std::string_view magic("SQLite format 3\0", 16);

} // namespace

Database::Database(const std::filesystem::path& path) : file_(path, std::ios::binary) {
    if (!file_) {
        throw std::runtime_error("unable to open database \"" + path.string() + "\"");
    }
    std::array<std::uint8_t, 100> header{};
    file_.read(reinterpret_cast<char*>(header.data()), header.size());
    if (file_.gcount() != static_cast<std::streamsize>(header.size())
        || !std::equal(magic.begin(), magic.end(), header.begin())) {
        throw std::runtime_error("file is not a database");
    }

    std::uint32_t size = Cursor(header, 16).u16();
    page_size_ = size == 1 ? 65536 : size; // 65536 doesn't fit in two bytes, so it's stored as 1
    usable_size_ = page_size_ - header[20];
    switch (Cursor(header, 56).u32()) {
    case 2:
        text_encoding_ = TextEncoding::utf16le;
        break;
    case 3:
        text_encoding_ = TextEncoding::utf16be;
        break;
    default:
        text_encoding_ = TextEncoding::utf8;
    }
}

std::shared_ptr<const Page> Database::page(std::uint32_t number) {
    if (auto cached = cache_.find(number); cached != cache_.end()) {
        recently_used_.splice(recently_used_.begin(), recently_used_, cached->second.second);
        return cached->second.first;
    }
    if (number == 0) {
        throw std::runtime_error("there's no page 0");
    }

    std::vector<std::uint8_t> data(page_size_);
    file_.clear();
    file_.seekg(static_cast<std::streamoff>(number - 1) * page_size_);
    file_.read(reinterpret_cast<char*>(data.data()), page_size_);
    if (file_.gcount() != static_cast<std::streamsize>(page_size_)) {
        throw std::runtime_error("page " + std::to_string(number) + " is past the end of the file");
    }

    auto page = std::make_shared<const Page>(number, std::move(data));
    recently_used_.push_front(number);
    cache_.emplace(number, std::pair{page, recently_used_.begin()});
    if (cache_.size() > cache_capacity) {
        cache_.erase(recently_used_.back());
        recently_used_.pop_back();
    }
    return page;
}

std::vector<Database::SchemaEntry> Database::schema() {
    std::vector<SchemaEntry> entries;
    BTree(*this).scan_table(1, [&](std::int64_t, std::span<const std::uint8_t> payload) {
        std::vector<Value> row = records::decode(payload, text_encoding_);
        row.resize(std::max<std::size_t>(row.size(), 5));
        const auto* root_page = std::get_if<std::int64_t>(&row[3]);
        const auto* sql = std::get_if<std::string>(&row[4]);
        entries.push_back(SchemaEntry{
            .type = std::get<std::string>(row[0]),
            .name = std::get<std::string>(row[1]),
            .table_name = std::get<std::string>(row[2]),
            .root_page = root_page == nullptr ? 0 : static_cast<std::uint32_t>(*root_page),
            .sql = sql == nullptr ? std::nullopt : std::optional<std::string>(*sql),
        });
    });
    return entries;
}
