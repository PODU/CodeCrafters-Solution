#pragma once

#include <cstddef>
#include <memory>
#include <string>

// A small backtracking regex engine. It understands literals, ., \d, \w, \s
// (and \D, \W, \S), [classes], ^ and $, groups with |, the quantifiers
// * + ? {n} {n,} {n,m}, and backreferences \1 to \9.
//
// Matching is continuation-passing: each piece of the pattern matches what it
// can and then hands the rest of the line to "whatever comes next". When that
// fails, the piece tries its next option. That gets greedy quantifiers and
// backreferences right without any special cases.
class Regex {
public:
    struct Node;
    struct Attempt;

    // Throws std::invalid_argument for a malformed pattern.
    static Regex compile(const std::u32string& pattern);

    // Finds the leftmost match that starts at or after from. Among matches
    // starting at the same place, the first one the pattern reaches wins.
    bool find(const std::u32string& text, std::size_t from, std::size_t& start, std::size_t& end) const;

private:
    Regex(std::shared_ptr<const Node> root, int group_count);

    std::shared_ptr<const Node> root_;
    int group_count_;
};
