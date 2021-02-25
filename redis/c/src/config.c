#include "config.h"

#include <ctype.h>
#include <limits.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <unistd.h>

#include "util.h"

typedef struct {
    char *name; /* lowercased */
    char *value;
} Setting;

static Setting *settings;
static size_t nsettings, capsettings;

static char *lowercase_copy(const char *s) {
    size_t n = strlen(s);
    char *copy = xmalloc(n + 1);
    for (size_t i = 0; i <= n; i++) {
        copy[i] = (char)tolower((unsigned char)s[i]);
    }
    return copy;
}

/* Replaces the value in place when the name is already there, like a LinkedHashMap. */
static void put(const char *name, const char *value) {
    char *lower = lowercase_copy(name);
    for (size_t i = 0; i < nsettings; i++) {
        if (strcmp(settings[i].name, lower) == 0) {
            free(lower);
            free(settings[i].value);
            settings[i].value = str_cstr(value).p;
            return;
        }
    }
    if (nsettings == capsettings) {
        capsettings = capsettings ? capsettings * 2 : 16;
        settings = xrealloc(settings, capsettings * sizeof(Setting));
    }
    settings[nsettings].name = lower;
    settings[nsettings].value = str_cstr(value).p;
    nsettings++;
}

void config_init(int argc, char **argv) {
    char cwd[PATH_MAX];
    put("port", "6379");
    put("dir", getcwd(cwd, sizeof cwd) != NULL ? cwd : ".");
    put("dbfilename", "dump.rdb");
    put("appendonly", "no");
    put("appenddirname", "appendonlydir");
    put("appendfilename", "appendonly.aof");
    put("appendfsync", "everysec");

    for (int i = 1; i + 1 < argc; i += 2) {
        if (strncmp(argv[i], "--", 2) == 0) {
            put(argv[i] + 2, argv[i + 1]);
        }
    }
}

const char *config_get_n(const char *name, size_t len) {
    for (size_t i = 0; i < nsettings; i++) {
        if (strlen(settings[i].name) == len && strncasecmp(settings[i].name, name, len) == 0) {
            return settings[i].value;
        }
    }
    return NULL;
}

const char *config_get(const char *name) {
    return config_get_n(name, strlen(name));
}

int config_port(void) {
    return atoi(config_get("port"));
}

bool config_append_only(void) {
    return strcasecmp(config_get("appendonly"), "yes") == 0;
}

const char *config_replica_of(void) {
    return config_get("replicaof");
}
