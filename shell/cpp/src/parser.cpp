// Turns a line into commands: quotes, escapes, $VAR expansion and the |, & and >
// operators, in one pass. Expansion happens here because word splitting depends on
// the quotes around a value.

#include <cctype>

#include "shell.hpp"

namespace {

bool is_name_char(char c) { return c == '_' || std::isalnum(static_cast<unsigned char>(c)); }
bool is_space(char c) { return std::isspace(static_cast<unsigned char>(c)); }

class Parser {
public:
    Parser(const std::string& input, const Shell& shell) : input_(input), shell_(shell) {}

    ParsedLine run() {
        while (pos_ < input_.size()) {
            char c = input_[pos_];
            switch (c) {
            case '\'': single_quoted(); break;
            case '"': double_quoted(); break;
            case '\\': escape(); break;
            case '$': expansion(false); break;
            case '|': pipe(); break;
            case '&': ampersand(); break;
            case '>': redirection(); break;
            case '~': tilde(); break;
            default:
                if (is_space(c)) {
                    end_word();
                } else {
                    start_word();
                    word_ += c;
                }
                pos_++;
            }
        }
        end_word();
        if (expecting_target_) throw SyntaxError{"newline"};
        if (has_content_) {
            end_command();
        } else if (!result_.commands.empty()) {
            throw SyntaxError{"newline"};  // the line ended right after a |
        }
        return std::move(result_);
    }

private:
    char at(std::size_t i) const { return i < input_.size() ? input_[i] : '\0'; }

    void single_quoted() {
        start_quoted_word();
        auto close = input_.find('\'', pos_ + 1);
        auto end = close == std::string::npos ? input_.size() : close;
        word_.append(input_, pos_ + 1, end - pos_ - 1);
        pos_ = end + 1;
    }

    void double_quoted() {
        start_quoted_word();
        pos_++;
        while (pos_ < input_.size() && input_[pos_] != '"') {
            char c = input_[pos_];
            if (c == '\\' && pos_ + 1 < input_.size() && std::string_view("\"\\$`\n").find(input_[pos_ + 1]) != std::string_view::npos) {
                word_ += input_[pos_ + 1];
                pos_ += 2;
            } else if (c == '$') {
                expansion(true);
            } else {
                word_ += c;
                pos_++;
            }
        }
        pos_++;
    }

    void escape() {
        start_quoted_word();
        if (pos_ + 1 < input_.size()) word_ += input_[pos_ + 1];
        pos_ += 2;
    }

    // $NAME and ${NAME}. Anything else starting with $ is just a dollar sign.
    void expansion(bool quoted) {
        std::size_t start, end, next;
        bool closed = true;
        if (at(pos_ + 1) == '{') {
            start = pos_ + 2;
            end = input_.find('}', start);
            closed = end != std::string::npos;
            if (!closed) end = start;
            next = end + 1;
        } else {
            start = end = pos_ + 1;
            while (end < input_.size() && is_name_char(input_[end])) end++;
            next = end;
        }
        std::string name = input_.substr(start, end - start);
        if (!closed || !is_valid_name(name)) {
            if (!quoted) start_word();
            word_ += '$';
            pos_++;
            return;
        }

        auto value = shell_.variable(name);
        pos_ = next;
        plain_ = false;
        has_content_ = true;
        if (!value) return;  // an unset name adds nothing, not even an empty word
        if (quoted) {
            word_ += *value;
            return;
        }
        for (char c : *value) {  // unquoted values are split into words
            if (is_space(c)) {
                end_word();
            } else {
                start_word();
                word_ += c;
            }
        }
        plain_ = false;
    }

    void pipe() {
        end_word();
        if (expecting_target_ || !has_content_) throw SyntaxError{"|"};
        end_command();
        pos_++;
    }

    void ampersand() {
        end_word();
        // There's no && or mid-line &, so the only legal place is the very end.
        bool rest_blank = input_.find_first_not_of(" \t\n\r\f\v", pos_ + 1) == std::string::npos;
        if (expecting_target_ || !has_content_ || !rest_blank) throw SyntaxError{"&"};
        result_.background = true;
        pos_ = input_.size();
    }

    void redirection() {
        int fd = 1;
        // The 2 in `cmd 2> file` arrives as an ordinary word, so claim it here.
        // `cmd "2"> file` and `cmd a2> file` stay as normal arguments.
        if (in_word_ && plain_ && (word_ == "1" || word_ == "2")) {
            fd = word_[0] - '0';
            word_.clear();
            in_word_ = false;
        }
        end_word();
        if (expecting_target_) throw SyntaxError{">"};
        bool append = at(pos_ + 1) == '>';
        pos_ += append ? 2 : 1;
        expecting_target_ = true;
        target_fd_ = fd;
        target_append_ = append;
        has_content_ = true;
    }

    void tilde() {
        char next = at(pos_ + 1);
        bool stands_alone = next == '\0' || next == '/' || is_space(next);
        auto home = shell_.variable("HOME");
        if (!in_word_ && stands_alone && home) {
            start_quoted_word();
            word_ += *home;
        } else {
            start_word();
            word_ += '~';
        }
        pos_++;
    }

    void start_word() {
        if (!in_word_) {
            in_word_ = true;
            plain_ = true;
        }
        has_content_ = true;
    }

    void start_quoted_word() {
        start_word();
        plain_ = false;
    }

    void end_word() {
        if (!in_word_) return;
        if (expecting_target_) {
            current_.redirections.push_back({target_fd_, std::move(word_), target_append_});
            expecting_target_ = false;
        } else {
            current_.argv.push_back(std::move(word_));
        }
        word_.clear();
        in_word_ = false;
    }

    void end_command() {
        result_.commands.push_back(std::move(current_));
        current_ = Command{};
        has_content_ = false;
    }

    const std::string& input_;
    const Shell& shell_;
    std::size_t pos_ = 0;
    std::string word_;
    bool in_word_ = false;
    bool plain_ = true;  // the current word has no quotes, escapes or expansions
    ParsedLine result_;
    Command current_;
    bool has_content_ = false;
    bool expecting_target_ = false;
    int target_fd_ = 1;
    bool target_append_ = false;
};

}  // namespace

bool is_valid_name(std::string_view name) {
    if (name.empty() || !(name[0] == '_' || std::isalpha(static_cast<unsigned char>(name[0])))) return false;
    for (char c : name) {
        if (!is_name_char(c)) return false;
    }
    return true;
}

ParsedLine parse_line(const std::string& line, const Shell& shell) { return Parser(line, shell).run(); }
