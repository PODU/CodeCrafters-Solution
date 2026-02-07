#pragma once

#include <map>
#include <string>
#include <string_view>

/**
 * Splits a SKILL.md into its YAML frontmatter and its body. The YAML is read as a
 * flat map of strings, which is all skill metadata needs. It understands:
 *   key: plain value         key: "double quoted\n"      key: 'single ''quoted'''
 *   key: |                   key: >                       plain values that wrap
 *     literal lines            folded lines                 onto indented lines
 * Nested maps and lists are kept as their raw text.
 */
struct Frontmatter {
    std::map<std::string, std::string> fields;
    std::string body;

    static Frontmatter parse(std::string_view text);

    std::string get(const std::string& key, const std::string& fallback = "") const;
    bool has(const std::string& key) const;
};
