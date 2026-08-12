/*
 * The agent loop: send the conversation to the model, run whatever tools it
 * asks for, send back their results, and repeat until it answers in plain text.
 */
#ifndef CLAUDE_CODE_AGENT_H
#define CLAUDE_CODE_AGENT_H

#include <cjson/cJSON.h>

#include "chat_client.h"
#include "skills.h"
#include "tools.h"

typedef struct Agent Agent;

/* system_prompt is NULL when there's nothing to say beyond the tools. */
Agent *agent_new(ChatClient *chat, Tools *tools, const Skills *skills, const char *system_prompt);
void agent_free(Agent *agent);

/* A new conversation, starting with the system prompt if there is one. */
cJSON *agent_new_conversation(const Agent *agent);
void agent_add_user_message(cJSON *messages, const char *content);

/* Runs the loop over a conversation and returns the model's final answer, or NULL with *error set. */
char *agent_run(Agent *agent, cJSON *messages, char **error);

/* A second run of the loop with a conversation of its own. It never sees the conversation that started it. */
char *agent_run_subagent(Agent *agent, const Skill *skill, const char *arguments, int depth, char **error);

#endif
