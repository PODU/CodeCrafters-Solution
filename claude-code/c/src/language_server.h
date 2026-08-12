/*
 * Code navigation through the course's language server, using the supplied
 * lsp_client.h for transport. This module owns the document messages: which
 * files the server has open, and at which version.
 */
#ifndef CLAUDE_CODE_LANGUAGE_SERVER_H
#define CLAUDE_CODE_LANGUAGE_SERVER_H

typedef struct LanguageServer LanguageServer;

/*
 * Connects when the course transport is available (CODECRAFTERS_LSP_URL is set).
 * Returns NULL without setting *error when it isn't, and NULL with *error set
 * when it is but the server's configuration can't be read.
 */
LanguageServer *language_server_connect_if_available(char **error);

/*
 * Runs a definition or references lookup. line and character are one-based,
 * as the tool advertises them. The server's answer is returned as it came.
 * file is an absolute, normalized path.
 */
char *language_server_navigate(LanguageServer *server, const char *operation, const char *file,
                               int line, int character, char **error);

/*
 * Tells the server a file changed on disk after a Write. Returns 0, or -1 with
 * *error set.
 */
int language_server_file_written(LanguageServer *server, const char *file, const char *contents, char **error);

#endif
