/*
 * Splits a SKILL.md into its YAML frontmatter and its body. The YAML is read as a
 * flat map of strings, which is all skill metadata needs. It understands:
 *   key: plain value         key: "double quoted\n"      key: 'single ''quoted'''
 *   key: |                   key: >                       plain values that wrap
 *     literal lines            folded lines                 onto indented lines
 * Nested maps and lists are kept as their raw text.
 */
#ifndef CLAUDE_CODE_FRONTMATTER_H
#define CLAUDE_CODE_FRONTMATTER_H

#include <stddef.h>

typedef struct {
    char *key;
    char *value;
} FrontmatterField;

typedef struct {
    FrontmatterField *fields; /* in the order the keys first appear */
    size_t field_count;
    char *body;
} Frontmatter;

Frontmatter frontmatter_parse(const char *text);
/* The value for key, or NULL if the frontmatter doesn't have it. */
const char *frontmatter_get(const Frontmatter *frontmatter, const char *key);
void frontmatter_free(Frontmatter *frontmatter);

#endif
