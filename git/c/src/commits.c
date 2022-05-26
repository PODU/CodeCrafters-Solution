#include "commits.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define AUTHOR "CodeCrafters C <c@codecrafters.io>"

/* Seconds since the epoch and the local UTC offset, like "1700000000 +0530". */
static void timestamp(char *out, size_t size) {
    time_t now = time(NULL);
    struct tm local = *localtime(&now);
    struct tm utc = *gmtime(&now);
    /* The offset is how far local time is ahead of UTC, allowing for the date
       being different on either side of midnight. */
    int days = local.tm_year != utc.tm_year ? (local.tm_year > utc.tm_year ? 1 : -1) : local.tm_yday - utc.tm_yday;
    int offset = days * 24 * 60 + (local.tm_hour - utc.tm_hour) * 60 + (local.tm_min - utc.tm_min);
    char sign = offset < 0 ? '-' : '+';
    if (offset < 0) offset = -offset;
    snprintf(out, size, "%lld %c%02d%02d", (long long)now, sign, offset / 60, offset % 60);
}

void commit_write(const Repository *repo, const char *tree, const char *const *parents, size_t parent_count,
                  const char *message, char hex[41]) {
    char when[64];
    timestamp(when, sizeof when);

    Buf text = BUF_INIT;
    buf_printf(&text, "tree %s\n", tree);
    for (size_t i = 0; i < parent_count; i++) buf_printf(&text, "parent %s\n", parents[i]);
    buf_printf(&text, "author %s %s\n", AUTHOR, when);
    buf_printf(&text, "committer %s %s\n", AUTHOR, when);
    buf_printf(&text, "\n%s", message);
    if (text.data[text.len - 1] != '\n') buf_append_str(&text, "\n"); /* git always ends it with a newline */

    repo_write(repo, "commit", text.data, text.len, hex);
    buf_free(&text);
}

void commit_tree_of(const Repository *repo, const char *commit_hex, char tree_hex[41]) {
    GitObject commit;
    repo_read_or_die(repo, commit_hex, &commit);
    if (strcmp(commit.type, "commit") != 0) die("%s is a %s, not a commit", commit_hex, commit.type);
    if (commit.content.len < 45 || memcmp(commit.content.data, "tree ", 5) != 0) die("commit %s has no tree", commit_hex);
    memcpy(tree_hex, commit.content.data + 5, 40);
    tree_hex[40] = '\0';
    buf_free(&commit.content);
}
