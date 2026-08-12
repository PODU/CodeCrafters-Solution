#define _GNU_SOURCE
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include <curl/curl.h>
#include <cjson/cJSON.h>

#include "agent.h"
#include "chat_client.h"
#include "language_server.h"
#include "skills.h"
#include "tools.h"
#include "util.h"

static const char *LSP_GUIDANCE =
        "Use LSP for code navigation. Tool positions are one-based UTF-16.\n"
        "Edit files with Write so the language server sees changes.";

static void fail(char *error) {
    fflush(stdout);
    fprintf(stderr, "Error: %s\n", error ? error : "unknown error");
    free(error);
    exit(1);
}

/*
 * A prompt starting with /name invokes skills directly. Their instructions
 * replace the prompt, one user message per skill. A forked skill runs in a
 * subagent, and its answer is the answer.
 */
static char *answer(Agent *agent, const Skills *skills, const char *prompt, char **error) {
    char *stripped = jstrip(prompt);
    Expansion expansion = skills_expand(skills, stripped);
    free(stripped);
    char *result;
    if (expansion.count == 0) {
        cJSON *messages = agent_new_conversation(agent);
        agent_add_user_message(messages, prompt);
        result = agent_run(agent, messages, error);
        cJSON_Delete(messages);
    } else if (expansion.skills[0]->forked) {
        result = agent_run_subagent(agent, expansion.skills[0], expansion.arguments, 1, error);
    } else {
        cJSON *messages = agent_new_conversation(agent);
        for (size_t i = 0; i < expansion.count; i++) {
            char *instructions = skill_instructions(expansion.skills[i], expansion.arguments);
            agent_add_user_message(messages, instructions);
            free(instructions);
        }
        result = agent_run(agent, messages, error);
        cJSON_Delete(messages);
    }
    expansion_free(&expansion);
    return result;
}

/* ./your_program.sh -p "<prompt>" */
int main(int argc, char *argv[]) {
    if (argc < 3 || strcmp(argv[1], "-p") != 0) {
        fprintf(stderr, "Usage: program -p <prompt>\n");
        return 1;
    }
    const char *prompt = argv[2];

    const char *api_key = getenv("OPENROUTER_API_KEY");
    const char *base_url = getenv("OPENROUTER_BASE_URL");
    if (!base_url || !*base_url) {
        base_url = "https://openrouter.ai/api/v1";
    }
    if (!api_key || !*api_key) {
        fprintf(stderr, "OPENROUTER_API_KEY is not set\n");
        return 1;
    }

    signal(SIGPIPE, SIG_IGN);
    curl_global_init(CURL_GLOBAL_DEFAULT);

    char *error = NULL;
    char *working_directory = getcwd(NULL, 0);
    if (!working_directory) fail(xstrdup("cannot determine the working directory"));

    /* Everything the model is told about up front has to be ready before the first request,
     * including the language server's configuration. */
    LanguageServer *language_server = language_server_connect_if_available(&error);
    if (error) fail(error);
    Skills *skills = skills_discover(working_directory, &error);
    if (!skills) fail(error);

    StrBuf system_prompt;
    sb_init(&system_prompt);
    if (!skills_is_empty(skills)) {
        char *catalog = skills_catalog(skills);
        sb_append(&system_prompt, catalog);
        free(catalog);
    }
    if (language_server) {
        if (system_prompt.length > 0) sb_append(&system_prompt, "\n\n");
        sb_append(&system_prompt, LSP_GUIDANCE);
    }

    Tools *tools = tools_new(working_directory, language_server);
    ChatClient *chat = chat_client_new(base_url, api_key);
    Agent *agent = agent_new(chat, tools, skills, system_prompt.length > 0 ? system_prompt.data : NULL);
    sb_free(&system_prompt);

    char *result = answer(agent, skills, prompt, &error);
    if (!result) fail(error);
    fputs(result, stdout);
    fflush(stdout);

    free(result);
    agent_free(agent);
    chat_client_free(chat);
    tools_free(tools);
    free(working_directory);
    curl_global_cleanup();
    return 0;
}
