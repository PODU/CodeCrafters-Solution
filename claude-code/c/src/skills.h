/*
 * Skills: folders under .claude/skills/, each holding a SKILL.md with YAML
 * frontmatter (name, description, ...) and a body of instructions.
 * https://agentskills.io/specification
 */
#ifndef CLAUDE_CODE_SKILLS_H
#define CLAUDE_CODE_SKILLS_H

#include <stdbool.h>
#include <stddef.h>

/*
 * One skill. folder is how the skill's files are named in messages: relative
 * to the working directory, like ".claude/skills/apple".
 */
typedef struct {
    char *name;
    char *description;
    char *body;
    char *folder;
    bool forked;
    bool model_invocable;
} Skill;

typedef struct {
    Skill *items; /* sorted by folder name */
    size_t count;
} Skills;

/* The result of expanding the slash commands at the start of a prompt. */
typedef struct {
    const Skill **skills;
    size_t count;
    char *arguments;
} Expansion;

/* Finds the skills under <working_directory>/.claude/skills. NULL with *error set on failure. */
Skills *skills_discover(const char *working_directory, char **error);
bool skills_is_empty(const Skills *skills);
const Skill *skills_find(const Skills *skills, const char *name);
/* The catalog for the system prompt: names and descriptions only, never the bodies. */
char *skills_catalog(const Skills *skills);
/* Expands "/apple /grape 4127". */
Expansion skills_expand(const Skills *skills, const char *prompt);
void expansion_free(Expansion *expansion);

/* The body as the model gets it: the skill's location first, so relative paths in it make sense. */
char *skill_instructions(const Skill *skill, const char *arguments);
/* Fills in $ARGUMENTS, $ARGUMENTS[n] and $n. */
char *skills_substitute(const char *body, const char *arguments);

#endif
