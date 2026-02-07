#include "frontmatter.hpp"

#include <algorithm>
#include <climits>
#include <cstddef>
#include <cstdint>
#include <vector>

#include "text.hpp"

namespace {

using Lines = std::vector<std::string>;

std::map<std::string, std::string> parseYaml(const Lines& lines, std::size_t from, std::size_t to);
std::string joinFolded(const std::string& first, const Lines& lines, std::size_t from, std::size_t to);
std::string blockScalar(bool literal, const Lines& lines, std::size_t from, std::size_t to);
std::string doubleQuoted(const std::string& raw);
std::string singleQuoted(const std::string& raw);
std::string stripComment(const std::string& value);

std::map<std::string, std::string> parseYaml(const Lines& lines, std::size_t from, std::size_t to) {
    std::map<std::string, std::string> fields;
    std::size_t i = from;
    while (i < to) {
        const std::string& line = lines[i];
        if (text::isBlank(line) || text::stripLeading(line).starts_with("#") || text::startsWithWhitespace(line)) {
            i++;  // blank, a comment, or stray indentation that belongs to nothing
            continue;
        }
        std::size_t colon = line.find(':');
        if (colon == std::string::npos || colon == 0) {
            i++;
            continue;
        }
        std::string key = text::strip(line.substr(0, colon));
        std::string value = text::strip(line.substr(colon + 1));
        i++;

        // Gather the indented lines that continue this key.
        std::size_t start = i;
        while (i < to && (text::isBlank(lines[i]) || text::startsWithWhitespace(lines[i]))) {
            i++;
        }

        if (value.starts_with("|") || value.starts_with(">")) {
            fields[key] = blockScalar(value.starts_with("|"), lines, start, i);
        } else if (value.starts_with("\"")) {
            fields[key] = doubleQuoted(joinFolded(value, lines, start, i));
        } else if (value.starts_with("'")) {
            fields[key] = singleQuoted(joinFolded(value, lines, start, i));
        } else {
            fields[key] = stripComment(joinFolded(value, lines, start, i));
        }
    }
    return fields;
}

/** Plain and quoted values can wrap; the line breaks fold into single spaces. */
std::string joinFolded(const std::string& first, const Lines& lines, std::size_t from, std::size_t to) {
    std::string value = first;
    for (std::size_t i = from; i < to; i++) {
        if (!text::isBlank(lines[i])) {
            value += (value.empty() ? "" : " ") + text::strip(lines[i]);
        }
    }
    return value;
}

/** "|" keeps line breaks, ">" folds them into spaces. Either way, indentation is removed. */
std::string blockScalar(bool literal, const Lines& lines, std::size_t from, std::size_t to) {
    std::size_t indent = SIZE_MAX;
    for (std::size_t i = from; i < to; i++) {
        if (!text::isBlank(lines[i])) {
            indent = std::min(indent, lines[i].size() - text::stripLeading(lines[i]).size());
        }
    }
    std::string value;
    for (std::size_t i = from; i < to; i++) {
        std::string content = text::isBlank(lines[i]) ? "" : lines[i].substr(indent);
        if (!value.empty()) {
            value += (literal || content.empty()) ? "\n" : " ";
        }
        value += content;
    }
    return text::strip(value);
}

std::string doubleQuoted(const std::string& raw) {
    std::string value;
    for (std::size_t i = 1; i < raw.size(); i++) {
        char c = raw[i];
        if (c == '"') {
            break;
        }
        if (c == '\\' && i + 1 < raw.size()) {
            char escaped = raw[++i];
            switch (escaped) {
                case 'n': value += '\n'; break;
                case 't': value += '\t'; break;
                case '0': value += '\0'; break;
                default: value += escaped; break;  // \" \\ \/ and anything else stand for themselves
            }
        } else {
            value += c;
        }
    }
    return value;
}

std::string singleQuoted(const std::string& raw) {
    std::string value;
    for (std::size_t i = 1; i < raw.size(); i++) {
        char c = raw[i];
        if (c == '\'') {
            if (i + 1 < raw.size() && raw[i + 1] == '\'') {
                value += '\'';  // '' is an escaped quote
                i++;
                continue;
            }
            break;
        }
        value += c;
    }
    return value;
}

/** In a plain value, " #" starts a comment. */
std::string stripComment(const std::string& value) {
    std::size_t hash = value.find(" #");
    return text::strip(hash != std::string::npos ? value.substr(0, hash) : value);
}

}  // namespace

Frontmatter Frontmatter::parse(std::string_view input) {
    std::string normalized = text::replaceAll(std::string(input), "\r\n", "\n");
    if (normalized.starts_with("\xEF\xBB\xBF")) {  // byte order mark
        normalized.erase(0, 3);
    }
    Lines lines = text::lines(normalized);
    if (lines.empty() || text::strip(lines.front()) != "---") {
        return {{}, text::strip(normalized)};  // no frontmatter: it's all body
    }
    std::size_t end = 0;
    for (std::size_t i = 1; i < lines.size(); i++) {
        if (text::strip(lines[i]) == "---") {
            end = i;
            break;
        }
    }
    if (end == 0) {
        return {{}, text::strip(normalized)};
    }
    std::string body;
    for (std::size_t i = end + 1; i < lines.size(); i++) {
        if (i > end + 1) body += '\n';
        body += lines[i];
    }
    return {parseYaml(lines, 1, end), text::strip(body)};
}

std::string Frontmatter::get(const std::string& key, const std::string& fallback) const {
    auto it = fields.find(key);
    return it != fields.end() ? it->second : fallback;
}

bool Frontmatter::has(const std::string& key) const {
    return fields.contains(key);
}
