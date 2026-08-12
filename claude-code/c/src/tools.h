/* The file and shell tools: their specifications for the model, and what they do when called. */
#ifndef CLAUDE_CODE_TOOLS_H
#define CLAUDE_CODE_TOOLS_H

#include <stdbool.h>

#include <cjson/cJSON.h>

#include "language_server.h"

typedef struct Tools Tools;

/* language_server may be NULL when there's no server to keep in sync. */
Tools *tools_new(const char *working_directory, LanguageServer *language_server);
void tools_free(Tools *tools);

void tools_add_specifications(const Tools *tools, cJSON *specifications);
/* Adds {"type": "function", "function": {...}} and returns its empty "parameters" schema to fill in. */
cJSON *tools_function(cJSON *specifications, const char *name, const char *description);
void tools_string_property(cJSON *parameters, const char *name, const char *description);
/* The names end with NULL. */
void tools_required(cJSON *parameters, ...);

/*
 * Runs one of this module's tools. Returns its result; or NULL with *handled
 * false if the name isn't one of them; or NULL with *error set if it failed.
 */
char *tools_run(Tools *tools, const char *name, const cJSON *arguments, bool *handled, char **error);

/* A required argument as text: strings as they are, anything else as JSON. NULL with *error if missing. */
char *tools_text(const cJSON *arguments, const char *field, char **error);

#endif
