/*
 * Talks to an OpenAI-compatible chat completions endpoint (OpenRouter by default).
 * https://openrouter.ai/docs/api/api-reference/chat/create-a-chat-completion
 */
#ifndef CLAUDE_CODE_CHAT_CLIENT_H
#define CLAUDE_CODE_CHAT_CLIENT_H

#include <cjson/cJSON.h>

#define CHAT_MODEL "anthropic/claude-haiku-4.5"

typedef struct ChatClient ChatClient;

ChatClient *chat_client_new(const char *base_url, const char *api_key);
void chat_client_free(ChatClient *client);

/*
 * Sends the conversation so far and returns the assistant's next message, which
 * the caller owns. Returns NULL with *error set on failure.
 */
cJSON *chat_client_complete(ChatClient *client, cJSON *messages, cJSON *tools, char **error);

#endif
