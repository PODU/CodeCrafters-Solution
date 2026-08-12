#define _GNU_SOURCE
#include "skills.h"

#include <dirent.h>
#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

#include "frontmatter.h"
#include "util.h"

static bool is_directory(const char *path) {
    struct stat info;
    return stat(path, &info) == 0 && S_ISDIR(info.st_mode);
}

static bool is_regular_file(const char *path) {
    struct stat info;
    return stat(path, &info) == 0 && S_ISREG(info.st_mode);
}

/* Paths compare byte by byte, with the bytes signed, as java.nio's UnixPath does. */
static int compare_names(const void *a, const void *b) {
    const signed char *x = (const signed char *)*(char *const *)a;
    const signed char *y = (const signed char *)*(char *const *)b;
    while (*x && *x == *y) {
        x++;
        y++;
    }
    if (*x == *y) return 0;
    if (!*x) return -1;
    if (!*y) return 1;
    return *x - *y;
}

Skills *skills_discover(const char *working_directory, char **error) {
    Skills *skills = xmalloc(sizeof *skills);
    skills->items = NULL;
    skills->count = 0;

    char *root = xasprintf("%s/.claude/skills", strcmp(working_directory, "/") == 0 ? "" : working_directory);
    if (!is_directory(root)) {
        free(root);
        return skills;
    }
    DIR *listing = opendir(root);
    if (!listing) {
        *error = java_io_message(root, errno);
        free(root);
        free(skills);
        return NULL;
    }
    char **folders = NULL;
    size_t folder_count = 0;
    struct dirent *entry;
    while ((entry = readdir(listing)) != NULL) {
        if (strcmp(entry->d_name, ".") == 0 || strcmp(entry->d_name, "..") == 0) continue;
        char *skill_file = xasprintf("%s/%s/SKILL.md", root, entry->d_name);
        if (is_regular_file(skill_file)) {
            folders = xrealloc(folders, (folder_count + 1) * sizeof *folders);
            folders[folder_count++] = xstrdup(entry->d_name);
        }
        free(skill_file);
    }
    closedir(listing);
    if (folder_count > 0) qsort(folders, folder_count, sizeof *folders, compare_names);

    skills->items = xmalloc((folder_count ? folder_count : 1) * sizeof *skills->items);
    for (size_t i = 0; i < folder_count; i++) {
        char *path = xasprintf("%s/%s/SKILL.md", root, folders[i]);
        size_t length;
        int error_number;
        char *text = read_file(path, &length, &error_number, error);
        free(path);
        const char *malformed = text ? utf8_check(text, length) : NULL;
        if (!text || malformed) {
            if (malformed) *error = xstrdup(malformed);
            free(text);
            for (size_t j = i; j < folder_count; j++) free(folders[j]);
            free(folders);
            free(root);
            return NULL; /* the skills read so far are leaked; the program is about to exit */
        }
        Frontmatter parsed = frontmatter_parse(text);
        free(text);

        /* The standard says name must match the folder. If they disagree, the folder wins,
         * since that's what a /command refers to. */
        Skill *skill = &skills->items[skills->count++];
        skill->name = folders[i];
        const char *description = frontmatter_get(&parsed, "description");
        skill->description = xstrdup(description ? description : "");
        skill->forked = equals_ignore_case("fork", frontmatter_get(&parsed, "context"));
        skill->model_invocable = !equals_ignore_case("true", frontmatter_get(&parsed, "disable-model-invocation"));
        skill->body = parsed.body;
        parsed.body = NULL;
        skill->folder = xasprintf(".claude/skills/%s", folders[i]);
        frontmatter_free(&parsed);
    }
    free(folders);
    free(root);
    return skills;
}

bool skills_is_empty(const Skills *skills) {
    return skills->count == 0;
}

const Skill *skills_find(const Skills *skills, const char *name) {
    for (size_t i = 0; i < skills->count; i++) {
        if (strcmp(skills->items[i].name, name) == 0) return &skills->items[i];
    }
    return NULL;
}

char *skills_catalog(const Skills *skills) {
    StrBuf text;
    sb_init(&text);
    sb_append(&text, "You have access to the following skills:\n\n");
    for (size_t i = 0; i < skills->count; i++) {
        const Skill *skill = &skills->items[i];
        if (skill->model_invocable) {
            sb_appendf(&text, "- %s: %s\n", skill->name, skill->description);
        }
    }
    sb_append(&text, "\nIf a skill matches the user's request, call the Skill tool with its name\n");
    sb_append(&text, "and follow the instructions it returns.");
    return sb_finish(&text);
}

/*
 * Every leading token naming a skill is expanded. The first token that doesn't,
 * and everything after it, is the argument text for all of them. A forked skill
 * runs on its own, so it only expands as the first and only skill.
 */
Expansion skills_expand(const Skills *skills, const char *prompt) {
    Expansion expansion = {NULL, 0, NULL};
    size_t length = strlen(prompt);
    size_t arguments_start = length;
    size_t i = 0;
    for (;;) {
        while (i < length && is_regex_space(prompt[i])) i++;
        if (i >= length) break;
        size_t token_start = i;
        while (i < length && !is_regex_space(prompt[i])) i++;
        char *word = xstrndup(prompt + token_start, i - token_start);
        const Skill *skill = word[0] == '/' ? skills_find(skills, word + 1) : NULL;
        free(word);
        bool stacks_with_previous = expansion.count == 0
                || (skill && !skill->forked && !expansion.skills[0]->forked);
        if (!skill || !stacks_with_previous) {
            arguments_start = token_start;
            break;
        }
        expansion.skills = xrealloc(expansion.skills, (expansion.count + 1) * sizeof *expansion.skills);
        expansion.skills[expansion.count++] = skill;
    }
    expansion.arguments = expansion.count == 0 ? xstrdup(prompt) : jstrip(prompt + arguments_start);
    return expansion;
}

void expansion_free(Expansion *expansion) {
    free(expansion->skills);
    free(expansion->arguments);
    expansion->skills = NULL;
    expansion->count = 0;
    expansion->arguments = NULL;
}

char *skill_instructions(const Skill *skill, const char *arguments) {
    char *body = skills_substitute(skill->body, arguments);
    char *text = xasprintf("Skill: %s (located at %s)\n"
                           "Paths in the instructions below are relative to that folder.\n\n%s",
                           skill->name, skill->folder, body);
    free(body);
    return text;
}

static bool is_digit(char c) {
    return c >= '0' && c <= '9';
}

/*
 * Matches \$ARGUMENTS\[(\d+)]|\$ARGUMENTS|\$(\d+) at text. Returns the match length,
 * or 0 for no match. *index is set to the digits (and *index_length to their count),
 * or to NULL for a bare $ARGUMENTS.
 */
static size_t match_placeholder(const char *text, const char **index, size_t *index_length) {
    if (text[0] != '$') return 0;
    if (starts_with(text, "$ARGUMENTS")) {
        const char *p = text + strlen("$ARGUMENTS");
        if (*p == '[' && is_digit(p[1])) {
            const char *digits = p + 1;
            const char *q = digits;
            while (is_digit(*q)) q++;
            if (*q == ']') {
                *index = digits;
                *index_length = (size_t)(q - digits);
                return (size_t)(q + 1 - text);
            }
        }
        *index = NULL;
        *index_length = 0;
        return strlen("$ARGUMENTS");
    }
    if (is_digit(text[1])) {
        const char *q = text + 1;
        while (is_digit(*q)) q++;
        *index = text + 1;
        *index_length = (size_t)(q - (text + 1));
        return (size_t)(q - text);
    }
    return 0;
}

/* arguments.strip().split("\\s+") */
static char **split_words(const char *arguments, size_t *count) {
    *count = 0;
    if (is_blank(arguments)) return NULL;
    char *stripped = jstrip(arguments);
    char **words = NULL;
    size_t length = strlen(stripped);
    size_t i = 0;
    while (i < length) {
        size_t start = i;
        while (i < length && !is_regex_space(stripped[i])) i++;
        words = xrealloc(words, (*count + 1) * sizeof *words);
        words[(*count)++] = xstrndup(stripped + start, i - start);
        while (i < length && is_regex_space(stripped[i])) i++;
    }
    free(stripped);
    return words;
}

/*
 * Fills in $ARGUMENTS (the whole argument text), and $ARGUMENTS[n] or $n (one
 * whitespace-separated argument, counting from 0). Missing ones become "".
 * A body without placeholders still sees its arguments, appended at the end,
 * as Claude Code does.
 */
char *skills_substitute(const char *body, const char *arguments) {
    size_t word_count;
    char **words = split_words(arguments, &word_count);
    StrBuf out;
    sb_init(&out);
    bool found = false;
    const char *p = body;
    while (*p) {
        const char *index;
        size_t index_length;
        size_t matched = match_placeholder(p, &index, &index_length);
        if (matched == 0) {
            sb_append_char(&out, *p++);
            continue;
        }
        found = true;
        if (!index) {
            sb_append(&out, arguments);
        } else {
            size_t n = (size_t)-1;
            if (index_length <= 6) {
                n = 0;
                for (size_t k = 0; k < index_length; k++) n = n * 10 + (size_t)(index[k] - '0');
            }
            if (n < word_count) sb_append(&out, words[n]);
        }
        p += matched;
    }
    for (size_t i = 0; i < word_count; i++) free(words[i]);
    free(words);
    if (!found) {
        sb_free(&out);
        return is_blank(arguments) ? xstrdup(body) : xasprintf("%s\n\nARGUMENTS: %s", body, arguments);
    }
    return sb_finish(&out);
}
