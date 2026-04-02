import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * Splits a SKILL.md into its YAML frontmatter and its body. The YAML is read as a
 * flat map of strings, which is all skill metadata needs. It understands:
 *   key: plain value         key: "double quoted\n"      key: 'single ''quoted'''
 *   key: |                   key: >                       plain values that wrap
 *     literal lines            folded lines                 onto indented lines
 * Nested maps and lists are kept as their raw text.
 */
record Frontmatter(Map<String, String> fields, String body) {

    static Frontmatter parse(String text) {
        String normalized = text.replace("\r\n", "\n");
        if (normalized.startsWith("﻿")) {
            normalized = normalized.substring(1);
        }
        List<String> lines = normalized.lines().toList();
        if (lines.isEmpty() || !lines.getFirst().strip().equals("---")) {
            return new Frontmatter(Map.of(), normalized.strip()); // no frontmatter: it's all body
        }
        int end = -1;
        for (int i = 1; i < lines.size(); i++) {
            if (lines.get(i).strip().equals("---")) {
                end = i;
                break;
            }
        }
        if (end < 0) {
            return new Frontmatter(Map.of(), normalized.strip());
        }
        String body = String.join("\n", lines.subList(end + 1, lines.size())).strip();
        return new Frontmatter(parseYaml(lines.subList(1, end)), body);
    }

    private static Map<String, String> parseYaml(List<String> lines) {
        Map<String, String> fields = new LinkedHashMap<>();
        int i = 0;
        while (i < lines.size()) {
            String line = lines.get(i);
            if (line.isBlank() || line.stripLeading().startsWith("#") || Character.isWhitespace(line.charAt(0))) {
                i++; // blank, a comment, or stray indentation that belongs to nothing
                continue;
            }
            int colon = line.indexOf(':');
            if (colon <= 0) {
                i++;
                continue;
            }
            String key = line.substring(0, colon).strip();
            String value = line.substring(colon + 1).strip();
            i++;

            // Gather the indented lines that continue this key.
            int start = i;
            while (i < lines.size() && (lines.get(i).isBlank() || Character.isWhitespace(lines.get(i).charAt(0)))) {
                i++;
            }
            List<String> continuation = lines.subList(start, i);

            if (value.startsWith("|") || value.startsWith(">")) {
                fields.put(key, blockScalar(value.startsWith("|"), continuation));
            } else if (value.startsWith("\"")) {
                fields.put(key, doubleQuoted(joinFolded(value, continuation)));
            } else if (value.startsWith("'")) {
                fields.put(key, singleQuoted(joinFolded(value, continuation)));
            } else {
                fields.put(key, stripComment(joinFolded(value, continuation)));
            }
        }
        return fields;
    }

    /** Plain and quoted values can wrap; the line breaks fold into single spaces. */
    private static String joinFolded(String first, List<String> continuation) {
        StringBuilder value = new StringBuilder(first);
        for (String line : continuation) {
            if (!line.isBlank()) {
                value.append(value.isEmpty() ? "" : " ").append(line.strip());
            }
        }
        return value.toString();
    }

    /** "|" keeps line breaks, ">" folds them into spaces. Either way, indentation is removed. */
    private static String blockScalar(boolean literal, List<String> lines) {
        int indent = Integer.MAX_VALUE;
        for (String line : lines) {
            if (!line.isBlank()) {
                indent = Math.min(indent, line.length() - line.stripLeading().length());
            }
        }
        StringBuilder value = new StringBuilder();
        for (String line : lines) {
            String content = line.isBlank() ? "" : line.substring(indent);
            if (!value.isEmpty()) {
                value.append(literal || content.isEmpty() ? "\n" : " ");
            }
            value.append(content);
        }
        return value.toString().strip();
    }

    private static String doubleQuoted(String raw) {
        StringBuilder value = new StringBuilder();
        for (int i = 1; i < raw.length(); i++) {
            char c = raw.charAt(i);
            if (c == '"') {
                break;
            }
            if (c == '\\' && i + 1 < raw.length()) {
                char escaped = raw.charAt(++i);
                value.append(switch (escaped) {
                    case 'n' -> '\n';
                    case 't' -> '\t';
                    case '0' -> '\0';
                    default -> escaped; // \" \\ \/ and anything else stand for themselves
                });
            } else {
                value.append(c);
            }
        }
        return value.toString();
    }

    private static String singleQuoted(String raw) {
        StringBuilder value = new StringBuilder();
        for (int i = 1; i < raw.length(); i++) {
            char c = raw.charAt(i);
            if (c == '\'') {
                if (i + 1 < raw.length() && raw.charAt(i + 1) == '\'') {
                    value.append('\''); // '' is an escaped quote
                    i++;
                    continue;
                }
                break;
            }
            value.append(c);
        }
        return value.toString();
    }

    /** In a plain value, " #" starts a comment. */
    private static String stripComment(String value) {
        int hash = value.indexOf(" #");
        return (hash >= 0 ? value.substring(0, hash) : value).strip();
    }
}
