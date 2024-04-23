#include "sorted_set.hpp"

#include <bit>
#include <iterator>

namespace {

/// Total order on doubles, with -0.0 before 0.0 (scores are never NaN).
int compareScores(double a, double b) {
    if (a < b) {
        return -1;
    }
    if (a > b) {
        return 1;
    }
    auto bitsA = std::bit_cast<std::int64_t>(a);
    auto bitsB = std::bit_cast<std::int64_t>(b);
    return bitsA == bitsB ? 0 : (bitsA < bitsB ? -1 : 1);
}

}  // namespace

bool SortedSet::Order::operator()(const Member& a, const Member& b) const {
    int byScore = compareScores(a.score, b.score);
    if (byScore != 0) {
        return byScore < 0;
    }
    return a.name < b.name;  // std::string compares bytes as unsigned
}

bool SortedSet::add(const std::string& name, double score) {
    auto it = scores_.find(name);
    bool isNew = it == scores_.end();
    if (isNew) {
        scores_.emplace(name, score);
    } else {
        ordered_.erase(Member{it->second, name});
        it->second = score;
    }
    ordered_.insert(Member{score, name});
    return isNew;
}

bool SortedSet::remove(const std::string& name) {
    auto it = scores_.find(name);
    if (it == scores_.end()) {
        return false;
    }
    ordered_.erase(Member{it->second, name});
    scores_.erase(it);
    return true;
}

std::optional<double> SortedSet::score(const std::string& name) const {
    auto it = scores_.find(name);
    if (it == scores_.end()) {
        return std::nullopt;
    }
    return it->second;
}

std::optional<std::int64_t> SortedSet::rank(const std::string& name) const {
    auto it = scores_.find(name);
    if (it == scores_.end()) {
        return std::nullopt;
    }
    auto position = ordered_.find(Member{it->second, name});
    return static_cast<std::int64_t>(std::distance(ordered_.begin(), position));
}

std::vector<std::string> SortedSet::range(std::int64_t start, std::int64_t stop) const {
    std::vector<std::string> names;
    std::int64_t position = 0;
    for (const Member& member : ordered_) {
        if (position > stop) {
            break;
        }
        if (position >= start) {
            names.push_back(member.name);
        }
        position++;
    }
    return names;
}
