#ifndef REDIS_CONFIG_H
#define REDIS_CONFIG_H

#include <stdbool.h>
#include <stddef.h>

/* Startup settings. Anything passed as --name value lands here and can be read back with CONFIG GET. */
void config_init(int argc, char **argv);
/* NULL for settings we've never heard of. The name is matched case-insensitively. */
const char *config_get_n(const char *name, size_t len);
const char *config_get(const char *name);
int config_port(void);
bool config_append_only(void);
/* "host port" when we're a replica, otherwise NULL. */
const char *config_replica_of(void);

#endif
