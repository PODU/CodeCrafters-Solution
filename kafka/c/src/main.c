#define _POSIX_C_SOURCE 200809L

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "broker.h"

#define PORT 9092
#define DEFAULT_LOG_DIRECTORY "/tmp/kraft-combined-logs"

static char *trim(char *text) {
    while (*text == ' ' || *text == '\t') text++;
    char *end = text + strlen(text);
    while (end > text && (end[-1] == ' ' || end[-1] == '\t' || end[-1] == '\r' || end[-1] == '\n')) *--end = '\0';
    return text;
}

// Takes log.dirs from server.properties, the same place a real broker looks.
static char *log_directory_from(const char *properties_file) {
    FILE *file = fopen(properties_file, "r");
    char *directory = NULL;
    char line[4096];
    while (file && !directory && fgets(line, sizeof line, file)) {
        char *text = trim(line);
        if (*text == '#' || *text == '!' || *text == '\0') continue;
        char *separator = strpbrk(text, "=:");
        if (!separator) continue;
        *separator = '\0';
        if (strcmp(trim(text), "log.dirs") != 0) continue;
        // log.dirs can list several directories. We only ever use the first.
        char *value = separator + 1;
        char *comma = strchr(value, ',');
        if (comma) *comma = '\0';
        directory = strdup(trim(value));
    }
    if (file) fclose(file);
    return directory ? directory : strdup(DEFAULT_LOG_DIRECTORY);
}

int main(int argc, char *argv[]) {
    setbuf(stdout, NULL);
    setbuf(stderr, NULL);

    char *log_directory = argc > 1 ? log_directory_from(argv[1]) : strdup(DEFAULT_LOG_DIRECTORY);
    if (!log_directory) return 1;
    return broker_run(PORT, log_directory);
}
