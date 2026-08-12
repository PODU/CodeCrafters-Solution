#include "agent.h"

#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "util.h"

/* A safety net against a model that never stops calling tools. Real tasks need far fewer. */
#define MAX_TURNS 200
/* Forked skills can call skills too. This stops a skill that keeps forking itself. */
#define MAX_SUBAGENT_DEPTH 3

struct Agent {
    ChatClient *chat;
    Tools *tools;
    const Skills *skills;
    char *system_prompt; /* NULL when there's nothing to say beyond the tools */
    cJSON *tool_specifications;
};

Agent *agent_new(ChatClient *chat, Tools *tools, const Skills *skills, const char *system_prompt) {
    Agent *agent = xmalloc(sizeof *agent);
    agent->chat = chat;
    agent->tools = tools;
    agent->skills = skills;
    agent->system_prompt = system_prompt ? xstrdup(system_prompt) : NULL;
    agent->tool_specifications = cJSON_CreateArray();
    tools_add_specifications(tools, agent->tool_specifications);
    if (!skills_is_empty(skills)) {
        cJSON *skill = tools_function(agent->tool_specifications, "Skill", "Load a skill's instructions into the conversation");
        tools_string_property(skill, "name", "The name of the skill to use");
        tools_string_property(skill, "args", "Optional arguments for the skill");
        tools_required(skill, "name", NULL);
    }
    return agent;
}

void agent_free(Agent *agent) {
    if (!agent) return;
    free(agent->system_prompt);
    cJSON_Delete(agent->tool_specifications);
    free(agent);
}

cJSON *agent_new_conversation(const Agent *agent) {
    cJSON *messages = cJSON_CreateArray();
    if (agent->system_prompt) {
        cJSON *system = cJSON_CreateObject();
        cJSON_AddStringToObject(system, "role", "system");
        cJSON_AddStringToObject(system, "content", agent->system_prompt);
        cJSON_AddItemToArray(messages, system);
    }
    return messages;
}

void agent_add_user_message(cJSON *messages, const char *content) {
    cJSON *user = cJSON_CreateObject();
    cJSON_AddStringToObject(user, "role", "user");
    cJSON_AddStringToObject(user, "content", content);
    cJSON_AddItemToArray(messages, user);
}

/* Message content is usually a string, but may be a list of parts. */
static char *text_of(const cJSON *content) {
    if (!content || cJSON_IsNull(content)) {
        return xstrdup("");
    }
    if (cJSON_IsArray(content)) {
        StrBuf text;
        sb_init(&text);
        const cJSON *part;
        cJSON_ArrayForEach(part, content) {
            const cJSON *part_text = cJSON_IsObject(part) ? cJSON_GetObjectItemCaseSensitive(part, "text") : NULL;
            char *piece = json_as_text_or(part_text, "");
            sb_append(&text, piece);
            free(piece);
        }
        return sb_finish(&text);
    }
    return json_as_text(content);
}

static const cJSON *field(const cJSON *object, const char *name) {
    return cJSON_IsObject(object) ? cJSON_GetObjectItemCaseSensitive(object, name) : NULL;
}

static char *run(Agent *agent, cJSON *messages, int depth, char **error);

/*
 * The Skill tool. An ordinary skill's instructions come back as the result, and
 * the model follows them. A forked skill runs in a subagent instead: a fresh
 * conversation that starts from the skill's instructions alone. Only its answer
 * comes back.
 */
static char *invoke_skill(Agent *agent, const char *requested, const char *arguments, int depth, char **error) {
    const Skill *skill = skills_find(agent->skills, requested[0] == '/' ? requested + 1 : requested);
    if (!skill || !skill->model_invocable) {
        return xasprintf("Error: no skill named %s", requested);
    }
    if (!skill->forked) {
        return skill_instructions(skill, arguments);
    }
    if (depth >= MAX_SUBAGENT_DEPTH) {
        return xstrdup("Error: skills are nested too deeply to fork another subagent");
    }
    char *answer = agent_run_subagent(agent, skill, arguments, depth + 1, error);
    if (!answer) return NULL;
    char *result = xasprintf("Skill %s ran in a separate context and returned: %s", skill->name, answer);
    free(answer);
    return result;
}

/*
 * Runs one tool call. Failures go back to the model as the tool's result,
 * so it can see what went wrong and try something else.
 */
static char *execute(Agent *agent, const char *name, const char *raw_arguments, int depth) {
    char *error = NULL;
    char *result = NULL;
    cJSON *arguments = is_blank(raw_arguments) ? cJSON_CreateObject() : cJSON_Parse(raw_arguments);
    if (!arguments) {
        error = xasprintf("the tool arguments are not valid JSON: %s", raw_arguments);
    } else if (equals_ignore_case(name, "Skill")) {
        char *requested = tools_text(arguments, "name", &error);
        if (requested) {
            char *skill_arguments = json_as_text_or(field(arguments, "args"), "");
            result = invoke_skill(agent, requested, skill_arguments, depth, &error);
            free(skill_arguments);
            free(requested);
        }
    } else {
        bool handled;
        result = tools_run(agent->tools, name, arguments, &handled, &error);
        if (!handled) result = xasprintf("Error: unknown tool %s", name);
    }
    cJSON_Delete(arguments);
    if (!result) {
        result = xasprintf("Error: %s", error ? error : "unknown error");
    }
    free(error);
    return result;
}

static char *run(Agent *agent, cJSON *messages, int depth, char **error) {
    for (int turn = 0; turn < MAX_TURNS; turn++) {
        cJSON *reply = chat_client_complete(agent->chat, messages, agent->tool_specifications, error);
        if (!reply) return NULL;
        const cJSON *tool_calls = field(reply, "tool_calls");
        const cJSON *content = field(reply, "content");

        /* Keep the assistant's turn exactly as needed for the next request: its
         * text, and its tool calls, which the tool results below refer back to. */
        cJSON *assistant = cJSON_CreateObject();
        cJSON_AddStringToObject(assistant, "role", "assistant");
        cJSON_AddItemToObject(assistant, "content", content ? cJSON_Duplicate(content, true) : cJSON_CreateNull());
        cJSON_AddItemToArray(messages, assistant);
        if (!cJSON_IsArray(tool_calls) || cJSON_GetArraySize(tool_calls) == 0) {
            char *answer = text_of(content);
            cJSON_Delete(reply);
            return answer;
        }
        cJSON_AddItemToObject(assistant, "tool_calls", cJSON_Duplicate(tool_calls, true));

        const cJSON *call;
        cJSON_ArrayForEach(call, tool_calls) {
            const cJSON *function = field(call, "function");
            char *name = json_as_text(field(function, "name"));
            char *shown_arguments = json_as_text(field(function, "arguments"));
            fprintf(stderr, "[tool] %s %s\n", name, shown_arguments);
            fflush(stderr);
            free(shown_arguments);
            char *raw_arguments = json_as_text_or(field(function, "arguments"), "");
            char *result = execute(agent, name, raw_arguments, depth);
            free(raw_arguments);

            char *id = json_as_text(field(call, "id"));
            cJSON *tool = cJSON_CreateObject();
            cJSON_AddStringToObject(tool, "role", "tool");
            cJSON_AddStringToObject(tool, "tool_call_id", id);
            cJSON_AddStringToObject(tool, "content", result);
            cJSON_AddItemToArray(messages, tool);
            free(id);
            free(result);
            free(name);
        }
        cJSON_Delete(reply);
    }
    *error = xasprintf("the model was still calling tools after %d turns", MAX_TURNS);
    return NULL;
}

char *agent_run(Agent *agent, cJSON *messages, char **error) {
    return run(agent, messages, 0, error);
}

char *agent_run_subagent(Agent *agent, const Skill *skill, const char *arguments, int depth, char **error) {
    cJSON *messages = agent_new_conversation(agent);
    char *instructions = skill_instructions(skill, arguments);
    agent_add_user_message(messages, instructions);
    free(instructions);
    char *answer = run(agent, messages, depth, error);
    cJSON_Delete(messages);
    return answer;
}
