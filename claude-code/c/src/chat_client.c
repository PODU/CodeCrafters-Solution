#define _GNU_SOURCE
#include "chat_client.h"

#include <stdlib.h>
#include <string.h>
#include <time.h>

#include <curl/curl.h>

#include "util.h"

#define ATTEMPTS 3

struct ChatClient {
    char *endpoint;
    char *authorization;
};

ChatClient *chat_client_new(const char *base_url, const char *api_key) {
    ChatClient *client = xmalloc(sizeof *client);
    size_t length = strlen(base_url);
    while (length > 0 && base_url[length - 1] == '/') length--;
    char *base = xstrndup(base_url, length);
    client->endpoint = xasprintf("%s/chat/completions", base);
    free(base);
    client->authorization = xasprintf("Authorization: Bearer %s", api_key);
    return client;
}

void chat_client_free(ChatClient *client) {
    if (!client) return;
    free(client->endpoint);
    free(client->authorization);
    free(client);
}

static size_t collect(void *data, size_t size, size_t count, void *context) {
    sb_append_n((StrBuf *)context, data, size * count);
    return size * count;
}

/* One POST. Returns the HTTP status and fills *body, or returns -1 with *error set. */
static long post(const ChatClient *client, const char *payload, StrBuf *body, char **error) {
    CURL *curl = curl_easy_init();
    if (!curl) {
        *error = xstrdup("could not start an HTTP request");
        return -1;
    }
    char detail[CURL_ERROR_SIZE] = "";
    struct curl_slist *headers = NULL;
    headers = curl_slist_append(headers, client->authorization);
    headers = curl_slist_append(headers, "Content-Type: application/json");
    curl_easy_setopt(curl, CURLOPT_URL, client->endpoint);
    curl_easy_setopt(curl, CURLOPT_HTTPHEADER, headers);
    curl_easy_setopt(curl, CURLOPT_POSTFIELDS, payload);
    curl_easy_setopt(curl, CURLOPT_CONNECTTIMEOUT, 20L);
    curl_easy_setopt(curl, CURLOPT_TIMEOUT, 180L);
    curl_easy_setopt(curl, CURLOPT_NOSIGNAL, 1L);
    curl_easy_setopt(curl, CURLOPT_ERRORBUFFER, detail);
    curl_easy_setopt(curl, CURLOPT_WRITEFUNCTION, collect);
    curl_easy_setopt(curl, CURLOPT_WRITEDATA, body);
    CURLcode result = curl_easy_perform(curl);
    long status = -1;
    if (result == CURLE_OK) {
        curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, &status);
    } else {
        *error = xstrdup(detail[0] ? detail : curl_easy_strerror(result));
    }
    curl_slist_free_all(headers);
    curl_easy_cleanup(curl);
    return status;
}

static void sleep_milliseconds(long milliseconds) {
    struct timespec duration = {milliseconds / 1000, (milliseconds % 1000) * 1000000L};
    while (nanosleep(&duration, &duration) != 0) {
        /* interrupted: sleep for what's left */
    }
}

cJSON *chat_client_complete(ChatClient *client, cJSON *messages, cJSON *tools, char **error) {
    /* The body refers to the conversation instead of copying it. */
    cJSON *request = cJSON_CreateObject();
    cJSON_AddStringToObject(request, "model", CHAT_MODEL);
    cJSON_AddItemReferenceToObject(request, "messages", messages);
    if (cJSON_GetArraySize(tools) > 0) {
        cJSON_AddItemReferenceToObject(request, "tools", tools);
    }
    char *payload = json_to_string(request);
    cJSON_Delete(request);

    char *last_failure = NULL;
    for (int attempt = 1; attempt <= ATTEMPTS; attempt++) {
        StrBuf body;
        sb_init(&body);
        long status = post(client, payload, &body, error);
        if (status < 0) {
            sb_free(&body);
            free(last_failure);
            free(payload);
            return NULL;
        }
        char *text = sb_finish(&body);
        /* Rate limits and server hiccups are worth another try. Anything else is our mistake. */
        if (status == 429 || status >= 500) {
            free(last_failure);
            last_failure = xasprintf("model request failed with HTTP %ld: %s", status, text);
            free(text);
            sleep_milliseconds(1000L * attempt);
            continue;
        }
        free(last_failure);
        free(payload);
        if (status != 200) {
            *error = xasprintf("model request failed with HTTP %ld: %s", status, text);
            free(text);
            return NULL;
        }
        cJSON *reply = cJSON_Parse(text);
        if (!reply) {
            *error = xasprintf("model response is not valid JSON: %s", text);
            free(text);
            return NULL;
        }
        /* OpenRouter can report an error inside a 200 response. */
        const cJSON *failure = cJSON_GetObjectItemCaseSensitive(reply, "error");
        if (failure && !cJSON_IsNull(failure)) {
            char *described = json_to_string(failure);
            *error = xasprintf("model returned an error: %s", described);
            free(described);
            free(text);
            cJSON_Delete(reply);
            return NULL;
        }
        cJSON *choices = cJSON_GetObjectItemCaseSensitive(reply, "choices");
        if (!cJSON_IsArray(choices) || cJSON_GetArraySize(choices) == 0) {
            *error = xasprintf("model response has no choices: %s", text);
            free(text);
            cJSON_Delete(reply);
            return NULL;
        }
        free(text);
        cJSON *message = cJSON_DetachItemFromObjectCaseSensitive(cJSON_GetArrayItem(choices, 0), "message");
        cJSON_Delete(reply);
        if (!cJSON_IsObject(message)) {
            /* A missing or odd message reads as an empty one: no text, no tool calls. */
            cJSON_Delete(message);
            message = cJSON_CreateObject();
        }
        return message;
    }
    free(payload);
    *error = last_failure;
    return NULL;
}
