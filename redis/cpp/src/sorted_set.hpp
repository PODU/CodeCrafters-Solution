#pragma once

#include <cstddef>
#include <cstdint>
#include <optional>
#include <set>
#include <string>
#include <unordered_map>
#include <vector>

/// Members ordered by score, with ties broken by comparing the member bytes.
class SortedSet {
public:
    struct Member {
        double score;
        std::string name;
    };

    struct Order {
        bool operator()(const Member& a, const Member& b) const;
    };

    /// True when the member is new, false when only its score changed.
    bool add(const std::string& name, double score);
    bool remove(const std::string& name);
    std::optional<double> score(const std::string& name) const;

    /// Zero-based position, or nullopt when the member isn't here.
    std::optional<std::int64_t> rank(const std::string& name) const;

    std::size_t size() const { return scores_.size(); }

    /// Names from position start to stop, both included.
    std::vector<std::string> range(std::int64_t start, std::int64_t stop) const;

    const std::set<Member, Order>& ordered() const { return ordered_; }

private:
    // Two views of the same members: one to look up a score, one to keep the order.
    std::unordered_map<std::string, double> scores_;
    std::set<Member, Order> ordered_;
};
