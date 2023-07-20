#include "regex.hpp"

#include <climits>
#include <functional>
#include <stdexcept>
#include <utility>
#include <vector>

// The state of one matching attempt: the text, plus what each group captured.
struct Regex::Attempt {
    const std::u32string& text;
    std::vector<long> group_start; // -1 while the group hasn't matched
    std::vector<long> group_end;
};

// What to do once a piece has matched, given the position it stopped at.
using Next = std::function<bool(std::size_t)>;

struct Regex::Node {
    virtual ~Node() = default;
    virtual bool match(Attempt& attempt, std::size_t position, const Next& next) const = 0;
};

namespace {

using Attempt = Regex::Attempt;
using Node = Regex::Node;
using NodePtr = std::unique_ptr<Node>;
using CharPredicate = std::function<bool(char32_t)>;

// Anything that consumes exactly one character.
class CharTest : public Node {
public:
    explicit CharTest(CharPredicate accepts) : accepts_(std::move(accepts)) {}

    bool match(Attempt& attempt, std::size_t position, const Next& next) const override {
        return position < attempt.text.size() && accepts_(attempt.text[position]) && next(position + 1);
    }

private:
    CharPredicate accepts_;
};

class StartOfLine : public Node {
public:
    bool match(Attempt&, std::size_t position, const Next& next) const override {
        return position == 0 && next(position);
    }
};

class EndOfLine : public Node {
public:
    bool match(Attempt& attempt, std::size_t position, const Next& next) const override {
        return position == attempt.text.size() && next(position);
    }
};

class Sequence : public Node {
public:
    explicit Sequence(std::vector<NodePtr> parts) : parts_(std::move(parts)) {}

    bool match(Attempt& attempt, std::size_t position, const Next& next) const override {
        return match_from(0, attempt, position, next);
    }

private:
    bool match_from(std::size_t index, Attempt& attempt, std::size_t position, const Next& next) const {
        if (index == parts_.size()) {
            return next(position);
        }
        return parts_[index]->match(attempt, position, [&](std::size_t after) {
            return match_from(index + 1, attempt, after, next);
        });
    }

    std::vector<NodePtr> parts_;
};

class Alternation : public Node {
public:
    explicit Alternation(std::vector<NodePtr> options) : options_(std::move(options)) {}

    bool match(Attempt& attempt, std::size_t position, const Next& next) const override {
        for (const auto& option : options_) {
            if (option->match(attempt, position, next)) {
                return true;
            }
        }
        return false;
    }

private:
    std::vector<NodePtr> options_;
};

// A (...) group, which remembers what it matched for backreferences.
class Group : public Node {
public:
    Group(int number, NodePtr body) : number_(number), body_(std::move(body)) {}

    bool match(Attempt& attempt, std::size_t position, const Next& next) const override {
        const long previous_start = attempt.group_start[number_];
        const long previous_end = attempt.group_end[number_];
        return body_->match(attempt, position, [&](std::size_t after) {
            attempt.group_start[number_] = static_cast<long>(position);
            attempt.group_end[number_] = static_cast<long>(after);
            if (next(after)) {
                return true;
            }
            // This path failed, so what it captured mustn't leak into the next one we try.
            attempt.group_start[number_] = previous_start;
            attempt.group_end[number_] = previous_end;
            return false;
        });
    }

private:
    int number_;
    NodePtr body_;
};

// \1, \2 and so on: the exact text a group matched earlier.
class Backreference : public Node {
public:
    explicit Backreference(std::size_t number) : number_(number) {}

    bool match(Attempt& attempt, std::size_t position, const Next& next) const override {
        if (number_ >= attempt.group_start.size() || attempt.group_start[number_] < 0) {
            return false; // the group hasn't matched anything yet
        }
        const auto start = static_cast<std::size_t>(attempt.group_start[number_]);
        const auto length = static_cast<std::size_t>(attempt.group_end[number_]) - start;
        if (length > attempt.text.size() - position ||
            attempt.text.compare(position, length, attempt.text, start, length) != 0) {
            return false;
        }
        return next(position + length);
    }

private:
    std::size_t number_;
};

// body{min,max}, greedy: take as many as possible, then give them back one at a time.
class Repeat : public Node {
public:
    Repeat(NodePtr body, int min, int max) : body_(std::move(body)), min_(min), max_(max) {}

    bool match(Attempt& attempt, std::size_t position, const Next& next) const override {
        return match_count(0, attempt, position, next);
    }

private:
    bool match_count(int count, Attempt& attempt, std::size_t position, const Next& next) const {
        if (count < max_ && body_->match(attempt, position, [&](std::size_t after) {
                // A repetition that matched nothing would loop forever, so it only
                // counts while we still owe the minimum.
                return (after != position || count < min_) && match_count(count + 1, attempt, after, next);
            })) {
            return true;
        }
        return count >= min_ && next(position);
    }

    NodePtr body_;
    int min_;
    int max_;
};

// ASCII only, like grep in the C locale: \w doesn't cover accented letters.
bool shorthand_class(char32_t letter, CharPredicate& out) {
    const auto digit = [](char32_t ch) { return ch >= U'0' && ch <= U'9'; };
    const auto word = [digit](char32_t ch) {
        return ch == U'_' || digit(ch) || (ch >= U'a' && ch <= U'z') || (ch >= U'A' && ch <= U'Z');
    };
    const auto space = [](char32_t ch) { return ch == U' ' || (ch >= 0x09 && ch <= 0x0D); };
    switch (letter) {
    case U'd': out = digit; return true;
    case U'D': out = [digit](char32_t ch) { return !digit(ch); }; return true;
    case U'w': out = word; return true;
    case U'W': out = [word](char32_t ch) { return !word(ch); }; return true;
    case U's': out = space; return true;
    case U'S': out = [space](char32_t ch) { return !space(ch); }; return true;
    default: return false;
    }
}

CharPredicate is(char32_t expected) {
    return [expected](char32_t ch) { return ch == expected; };
}

class Parser {
public:
    explicit Parser(const std::u32string& pattern) : pattern_(pattern) {}

    std::size_t position() const { return position_; }
    int group_count() const { return group_count_; }

    // a|b|c, up to a closing ) or the end of the pattern.
    NodePtr parse_alternation() {
        std::vector<NodePtr> options;
        options.push_back(parse_sequence());
        while (peek() == U'|') {
            ++position_;
            options.push_back(parse_sequence());
        }
        if (options.size() == 1) {
            return std::move(options.front());
        }
        return NodePtr(new Alternation(std::move(options)));
    }

private:
    NodePtr parse_sequence() {
        std::vector<NodePtr> parts;
        while (position_ < pattern_.size() && peek() != U'|' && peek() != U')') {
            parts.push_back(parse_quantifiers(parse_atom()));
        }
        if (parts.size() == 1) {
            return std::move(parts.front());
        }
        return NodePtr(new Sequence(std::move(parts)));
    }

    NodePtr parse_quantifiers(NodePtr atom) {
        while (position_ < pattern_.size()) {
            const char32_t c = peek();
            int min = 0;
            int max = 0;
            if (c == U'*') {
                min = 0, max = INT_MAX;
            } else if (c == U'+') {
                min = 1, max = INT_MAX;
            } else if (c == U'?') {
                min = 0, max = 1;
            } else if (c == U'{') {
                if (!parse_braces(min, max)) {
                    return atom; // not a real quantifier, so the { stays an ordinary character
                }
                atom = NodePtr(new Repeat(std::move(atom), min, max));
                continue;
            } else {
                return atom;
            }
            atom = NodePtr(new Repeat(std::move(atom), min, max));
            ++position_;
        }
        return atom;
    }

    // {n}, {n,} or {n,m}. Leaves the position alone and returns false if it's none of those.
    bool parse_braces(int& min, int& max) {
        std::size_t cursor = position_ + 1;
        const auto number = [&](int& value) {
            int digits = 0;
            value = 0;
            while (cursor < pattern_.size() && pattern_[cursor] >= U'0' && pattern_[cursor] <= U'9') {
                if (value < 100000000) {
                    value = value * 10 + static_cast<int>(pattern_[cursor] - U'0');
                }
                ++cursor;
                ++digits;
            }
            return digits > 0;
        };
        if (!number(min)) {
            return false;
        }
        max = min;
        if (cursor < pattern_.size() && pattern_[cursor] == U',') {
            ++cursor;
            if (!number(max)) {
                max = INT_MAX; // {n,} has no upper limit
            }
        }
        if (cursor >= pattern_.size() || pattern_[cursor] != U'}') {
            return false;
        }
        if (max < min) {
            throw std::invalid_argument("Invalid content of \\{\\}");
        }
        position_ = cursor + 1;
        return true;
    }

    NodePtr parse_atom() {
        const char32_t c = pattern_[position_++];
        switch (c) {
        case U'(': {
            const int number = ++group_count_; // numbered by where the ( is, so outer groups come first
            NodePtr body = parse_alternation();
            if (peek() != U')') {
                throw std::invalid_argument("Unmatched ( or \\(");
            }
            ++position_;
            return NodePtr(new Group(number, std::move(body)));
        }
        case U'[':
            return parse_class();
        case U'.':
            return NodePtr(new CharTest([](char32_t ch) { return ch != U'\n'; }));
        case U'^':
            return NodePtr(new StartOfLine());
        case U'$':
            return NodePtr(new EndOfLine());
        case U'\\': {
            if (position_ >= pattern_.size()) {
                throw std::invalid_argument("Trailing backslash");
            }
            const char32_t escaped = pattern_[position_++];
            if (escaped >= U'1' && escaped <= U'9') {
                return NodePtr(new Backreference(escaped - U'0'));
            }
            CharPredicate shorthand;
            // Anything else escaped, \b included, is just that character.
            return NodePtr(new CharTest(shorthand_class(escaped, shorthand) ? shorthand : is(escaped)));
        }
        default:
            return NodePtr(new CharTest(is(c)));
        }
    }

    // [abc], [^abc], [a-z0-9_], and \d or \w inside the brackets.
    NodePtr parse_class() {
        const bool negated = peek() == U'^';
        if (negated) {
            ++position_;
        }

        std::vector<CharPredicate> members;
        bool first = true;
        while (true) {
            if (position_ >= pattern_.size()) {
                throw std::invalid_argument("Unmatched [, [^, [:, [., or [=");
            }
            const char32_t c = pattern_[position_++];
            if (c == U']' && !first) {
                break; // a ] straight after [ or [^ is just a character
            }
            first = false;

            if (c == U'\\' && position_ < pattern_.size()) {
                const char32_t escaped = pattern_[position_++];
                CharPredicate shorthand;
                members.push_back(shorthand_class(escaped, shorthand) ? shorthand : is(escaped));
            } else if (peek() == U'-' && position_ + 1 < pattern_.size() && pattern_[position_ + 1] != U']') {
                const char32_t to = pattern_[position_ + 1];
                position_ += 2;
                members.push_back([c, to](char32_t ch) { return ch >= c && ch <= to; });
            } else {
                members.push_back(is(c));
            }
        }

        return NodePtr(new CharTest([members, negated](char32_t ch) {
            bool inside = false;
            for (const auto& member : members) {
                if (member(ch)) {
                    inside = true;
                    break;
                }
            }
            return inside != negated;
        }));
    }

    char32_t peek() const { return position_ < pattern_.size() ? pattern_[position_] : U'\0'; }

    const std::u32string& pattern_;
    std::size_t position_ = 0;
    int group_count_ = 0;
};

} // namespace

Regex::Regex(std::shared_ptr<const Node> root, int group_count)
    : root_(std::move(root)), group_count_(group_count) {}

Regex Regex::compile(const std::u32string& pattern) {
    Parser parser(pattern);
    NodePtr root = parser.parse_alternation();
    if (parser.position() < pattern.size()) {
        throw std::invalid_argument("Unmatched ) or \\)");
    }
    return Regex(std::shared_ptr<const Node>(std::move(root)), parser.group_count());
}

bool Regex::find(const std::u32string& text, std::size_t from, std::size_t& start, std::size_t& end) const {
    const auto groups = static_cast<std::size_t>(group_count_) + 1;
    for (std::size_t position = from; position <= text.size(); ++position) {
        Attempt attempt{text, std::vector<long>(groups, -1), std::vector<long>(groups, -1)};
        std::size_t stop = position;
        if (root_->match(attempt, position, [&stop](std::size_t after) {
                stop = after;
                return true;
            })) {
            start = position;
            end = stop;
            return true;
        }
    }
    return false;
}
