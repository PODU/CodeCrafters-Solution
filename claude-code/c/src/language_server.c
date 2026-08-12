#define _GNU_SOURCE
#include "language_server.h"

#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

#include <cjson/cJSON.h>

#include "lsp_client.h"
#include "util.h"

typedef struct {
    char *key;
    char *value;
} Language;

typedef struct {
    char *uri;
    int version; /* the version last sent */
} OpenDocument;

struct LanguageServer {
    /* ".py" -> "python", from the server's configuration. */
    Language *languages;
    size_t language_count;
    OpenDocument *documents;
    size_t document_count;
};

/* lsp_call, with the transport's error text turned into ours. */
static char *call(const char *action, const char *json, char **error) {
    char *response = lsp_call(action, json);
    if (!response) {
        const char *message = lsp_last_error();
        *error = xstrdup(message ? message : "LSP transport failed");
    }
    return response;
}

LanguageServer *language_server_connect_if_available(char **error) {
    if (getenv("CODECRAFTERS_LSP_URL") == NULL) {
        return NULL;
    }
    char *response = call("configuration", "{}", error);
    if (!response) return NULL;
    cJSON *configuration = cJSON_Parse(response);
    if (!configuration) {
        *error = xasprintf("the language server's configuration is not valid JSON: %s", response);
        free(response);
        return NULL;
    }
    free(response);

    LanguageServer *server = xmalloc(sizeof *server);
    server->languages = NULL;
    server->language_count = 0;
    server->documents = NULL;
    server->document_count = 0;
    const cJSON *mapping = cJSON_GetObjectItemCaseSensitive(configuration, "extensionToLanguage");
    if (cJSON_IsObject(mapping)) {
        const cJSON *entry;
        cJSON_ArrayForEach(entry, mapping) {
            server->languages = xrealloc(server->languages, (server->language_count + 1) * sizeof *server->languages);
            server->languages[server->language_count].key = xstrdup(entry->string);
            server->languages[server->language_count].value = json_as_text(entry);
            server->language_count++;
        }
    }
    cJSON_Delete(configuration);
    return server;
}

static const char *language_of(const LanguageServer *server, const char *file) {
    const char *dot = strrchr(file_name(file), '.');
    if (!dot) return NULL;
    /* Like a HashMap, a key repeated in the configuration keeps its last value. */
    const char *language = NULL;
    for (size_t i = 0; i < server->language_count; i++) {
        if (strcmp(server->languages[i].key, dot) == 0) language = server->languages[i].value;
    }
    return language;
}

static OpenDocument *find_document(LanguageServer *server, const char *uri) {
    for (size_t i = 0; i < server->document_count; i++) {
        if (strcmp(server->documents[i].uri, uri) == 0) return &server->documents[i];
    }
    return NULL;
}

/* Path.toUri(): file:// plus the percent-encoded path, with a trailing / for a directory. */
static char *file_uri(const char *path) {
    static const char *allowed = "-_.!~*'():@&=+$,;/";
    StrBuf uri;
    sb_init(&uri);
    sb_append(&uri, "file://");
    for (const unsigned char *p = (const unsigned char *)path; *p; p++) {
        if ((*p >= 'a' && *p <= 'z') || (*p >= 'A' && *p <= 'Z') || (*p >= '0' && *p <= '9')
            || strchr(allowed, *p)) {
            sb_append_char(&uri, (char)*p);
        } else {
            sb_appendf(&uri, "%%%02X", *p);
        }
    }
    struct stat info;
    if (!ends_with(uri.data, "/") && stat(path, &info) == 0 && S_ISDIR(info.st_mode)) {
        sb_append_char(&uri, '/');
    }
    return sb_finish(&uri);
}

/* {"method": ..., "params": ...}. Takes ownership of params. */
static char *message(const char *method, cJSON *params) {
    cJSON *message = cJSON_CreateObject();
    cJSON_AddStringToObject(message, "method", method);
    cJSON_AddItemToObject(message, "params", params);
    char *text = json_to_string(message);
    cJSON_Delete(message);
    return text;
}

static int notify(const char *method, cJSON *params, char **error) {
    char *text = message(method, params);
    char *response = call("notify", text, error);
    free(text);
    if (!response) return -1;
    free(response);
    return 0;
}

static int open_document(LanguageServer *server, const char *uri, const char *language, const char *text,
                         char **error) {
    cJSON *params = cJSON_CreateObject();
    cJSON *document = cJSON_AddObjectToObject(params, "textDocument");
    cJSON_AddStringToObject(document, "uri", uri);
    cJSON_AddStringToObject(document, "languageId", language);
    cJSON_AddNumberToObject(document, "version", 1);
    cJSON_AddStringToObject(document, "text", text);
    if (notify("textDocument/didOpen", params, error) != 0) return -1;
    /* Recorded only once the server has really received it. */
    server->documents = xrealloc(server->documents, (server->document_count + 1) * sizeof *server->documents);
    server->documents[server->document_count].uri = xstrdup(uri);
    server->documents[server->document_count].version = 1;
    server->document_count++;
    return 0;
}

/* Sends didOpen with the file's current contents unless the server already has it. Returns its URI. */
static char *ensure_open(LanguageServer *server, const char *file, char **error) {
    char *uri = file_uri(file);
    if (find_document(server, uri)) return uri;
    const char *language = language_of(server, file);
    if (!language) {
        *error = xasprintf("the language server doesn't handle %s", file_name(file));
        free(uri);
        return NULL;
    }
    size_t length;
    int error_number;
    char *text = read_file(file, &length, &error_number, error);
    const char *malformed = text ? utf8_check(text, length) : NULL;
    if (malformed) *error = xstrdup(malformed);
    if (!text || malformed || open_document(server, uri, language, text, error) != 0) {
        free(text);
        free(uri);
        return NULL;
    }
    free(text);
    return uri;
}

char *language_server_navigate(LanguageServer *server, const char *operation, const char *file,
                               int line, int character, char **error) {
    const char *method;
    if (strcmp(operation, "goToDefinition") == 0) {
        method = "textDocument/definition";
    } else if (strcmp(operation, "findReferences") == 0) {
        method = "textDocument/references";
    } else {
        *error = xasprintf("unknown LSP operation: %s", operation);
        return NULL;
    }
    if (line < 1 || character < 1) {
        *error = xstrdup("line and character are one-based, so both must be at least 1");
        return NULL;
    }
    char *uri = ensure_open(server, file, error);
    if (!uri) return NULL;

    /* The tool counts from one; the protocol counts from zero. */
    cJSON *params = cJSON_CreateObject();
    cJSON_AddStringToObject(cJSON_AddObjectToObject(params, "textDocument"), "uri", uri);
    cJSON *position = cJSON_AddObjectToObject(params, "position");
    cJSON_AddNumberToObject(position, "line", line - 1);
    cJSON_AddNumberToObject(position, "character", character - 1);
    if (strcmp(method, "textDocument/references") == 0) {
        /* Include the definition itself, so the model sees every place that names the symbol. */
        cJSON_AddTrueToObject(cJSON_AddObjectToObject(params, "context"), "includeDeclaration");
    }
    free(uri);
    char *text = message(method, params);
    char *response = call("request", text, error);
    free(text);
    return response;
}

int language_server_file_written(LanguageServer *server, const char *file, const char *contents, char **error) {
    const char *language = language_of(server, file);
    if (!language) {
        return 0; /* files the server doesn't handle are skipped */
    }
    char *uri = file_uri(file);
    OpenDocument *document = find_document(server, uri);
    if (!document) {
        int result = open_document(server, uri, language, contents, error);
        free(uri);
        return result;
    }
    int version = document->version + 1;
    cJSON *params = cJSON_CreateObject();
    cJSON *identifier = cJSON_AddObjectToObject(params, "textDocument");
    cJSON_AddStringToObject(identifier, "uri", uri);
    cJSON_AddNumberToObject(identifier, "version", version);
    /* Full synchronization: the whole new text, with no range. */
    cJSON *change = cJSON_CreateObject();
    cJSON_AddStringToObject(change, "text", contents);
    cJSON_AddItemToArray(cJSON_AddArrayToObject(params, "contentChanges"), change);
    free(uri);
    if (notify("textDocument/didChange", params, error) != 0) return -1;
    document->version = version;
    return 0;
}
