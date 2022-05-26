#include "clone.h"

#include <curl/curl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "commits.h"
#include "index.h"
#include "packfile.h"
#include "pktline.h"
#include "repository.h"
#include "trees.h"

#define USER_AGENT "git/2.0 (codecrafters-c)"

typedef struct {
    char *name;
    char hex[41];
} Ref;

typedef struct {
    Ref *items;
    size_t count;
    char *default_branch;
} Advertisement;

static size_t collect(char *data, size_t size, size_t count, void *buf) {
    buf_append(buf, data, size * count);
    return size * count;
}

/* GETs the URL, or POSTs `body` when there is one. Dies unless the answer is a 200. */
static void http_request(const char *url, const Buf *body, Buf *response) {
    CURL *curl = curl_easy_init();
    if (!curl) die("couldn't start libcurl");
    struct curl_slist *headers = NULL;
    curl_easy_setopt(curl, CURLOPT_URL, url);
    curl_easy_setopt(curl, CURLOPT_USERAGENT, USER_AGENT);
    curl_easy_setopt(curl, CURLOPT_FOLLOWLOCATION, 1L);
    curl_easy_setopt(curl, CURLOPT_TIMEOUT, 300L);
    curl_easy_setopt(curl, CURLOPT_WRITEFUNCTION, collect);
    curl_easy_setopt(curl, CURLOPT_WRITEDATA, response);
    if (body) {
        headers = curl_slist_append(headers, "Content-Type: application/x-git-upload-pack-request");
        headers = curl_slist_append(headers, "Accept: application/x-git-upload-pack-result");
        curl_easy_setopt(curl, CURLOPT_HTTPHEADER, headers);
        curl_easy_setopt(curl, CURLOPT_POSTFIELDS, (const char *)body->data);
        curl_easy_setopt(curl, CURLOPT_POSTFIELDSIZE, (long)body->len);
    }

    CURLcode result = curl_easy_perform(curl);
    if (result != CURLE_OK) die("couldn't reach %s: %s", url, curl_easy_strerror(result));
    long status = 0;
    curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, &status);
    if (status != 200) die("HTTP %ld from %s", status, url);

    curl_slist_free_all(headers);
    curl_easy_cleanup(curl);
    if (!response->data) buf_append(response, "", 0);
}

static const char *find_ref(const Advertisement *ad, const char *name) {
    for (size_t i = 0; i < ad->count; i++) {
        if (strcmp(ad->items[i].name, name) == 0) return ad->items[i].hex;
    }
    return NULL;
}

static void add_ref(Advertisement *ad, size_t *cap, const char *name, size_t name_len, const char *hex) {
    if (ad->count == *cap) {
        *cap = *cap ? *cap * 2 : 16;
        ad->items = xrealloc(ad->items, *cap * sizeof *ad->items);
    }
    Ref *ref = &ad->items[ad->count++];
    ref->name = xmalloc(name_len + 1);
    memcpy(ref->name, name, name_len);
    ref->name[name_len] = '\0';
    memcpy(ref->hex, hex, 40);
    ref->hex[40] = '\0';
}

static void discover_refs(const char *url, Advertisement *ad) {
    Buf address = BUF_INIT, body = BUF_INIT;
    buf_printf(&address, "%s/info/refs?service=git-upload-pack", url);
    http_request((char *)address.data, NULL, &body);
    buf_free(&address);

    /* The body is pkt-lines: "<sha> <ref>". The first ref line also carries the
       server's capabilities after a NUL, including which branch HEAD points to. */
    static const char symref[] = "symref=HEAD:refs/heads/";
    size_t cap = 0;
    ad->items = NULL;
    ad->count = 0;
    ad->default_branch = xstrdup("main");
    PktReader reader = {body.data, body.len, 0};
    while (pkt_has_more(&reader)) {
        const unsigned char *line;
        size_t len;
        if (!pkt_next(&reader, &line, &len)) continue; /* flush packets separate the banner from the refs */
        while (len > 0 && (line[len - 1] == '\n' || line[len - 1] == ' ' || line[len - 1] == '\r')) len--;
        if (len == 0 || line[0] == '#') continue;

        const unsigned char *nul = memchr(line, '\0', len);
        size_t ref_len = nul ? (size_t)(nul - line) : len;
        if (nul) {
            /* Capabilities are space-separated, after the NUL. */
            Buf capabilities = BUF_INIT;
            buf_append(&capabilities, nul + 1, len - ref_len - 1);
            for (char *word = strtok((char *)capabilities.data, " "); word; word = strtok(NULL, " ")) {
                if (strncmp(word, symref, sizeof symref - 1) == 0) {
                    free(ad->default_branch);
                    ad->default_branch = xstrdup(word + sizeof symref - 1);
                }
            }
            buf_free(&capabilities);
        }
        /* "<40 hex digits> <name>" */
        if (ref_len < 42 || line[40] != ' ') continue;
        const char *name = (const char *)line + 41;
        size_t name_len = ref_len - 41;
        if (name_len >= 3 && memcmp(name + name_len - 3, "^{}", 3) == 0) continue;
        add_ref(ad, &cap, name, name_len, (const char *)line);
    }
    buf_free(&body);

    if (!find_ref(ad, "HEAD")) {
        Buf name = BUF_INIT;
        buf_printf(&name, "refs/heads/%s", ad->default_branch);
        const char *hex = find_ref(ad, (char *)name.data);
        if (hex) {
            char copy[41];
            memcpy(copy, hex, 41); /* add_ref may move the array hex points into */
            add_ref(ad, &cap, "HEAD", 4, copy);
        }
        buf_free(&name);
    }
}

/* Asks for every advertised commit and everything they reference. No side-band, so the pack follows the NAK as-is. */
static void fetch_pack(const char *url, const Advertisement *ad, Buf *pack) {
    Buf request = BUF_INIT;
    int first = 1;
    for (size_t i = 0; i < ad->count; i++) {
        int seen = 0;
        for (size_t j = 0; j < i && !seen; j++) seen = strcmp(ad->items[j].hex, ad->items[i].hex) == 0;
        if (seen) continue;
        char line[64];
        /* ofs-delta lets the server use the smaller kind of delta. We can read both. */
        snprintf(line, sizeof line, "want %s%s\n", ad->items[i].hex, first ? " ofs-delta" : "");
        pkt_write(&request, line);
        first = 0;
    }
    pkt_flush(&request);
    pkt_write(&request, "done\n");

    Buf address = BUF_INIT, response = BUF_INIT;
    buf_printf(&address, "%s/git-upload-pack", url);
    http_request((char *)address.data, &request, &response);
    buf_free(&address);
    buf_free(&request);

    /* The server says NAK (we have no objects in common), and the raw pack follows. */
    PktReader reader = {response.data, response.len, 0};
    while (pkt_has_more(&reader)) {
        const unsigned char *line;
        size_t len;
        if (pkt_next(&reader, &line, &len) && len >= 3 && memcmp(line, "NAK", 3) == 0) {
            buf_append(pack, response.data + reader.position, response.len - reader.position);
            buf_free(&response);
            return;
        }
    }
    die("the server's answer has no packfile in it");
}

char *clone_default_directory(const char *url) {
    char *name = xstrdup(url);
    size_t len = strlen(name);
    while (len > 0 && name[len - 1] == '/') name[--len] = '\0';
    char *slash = strrchr(name, '/');
    char *result = xstrdup(slash ? slash + 1 : name);
    free(name);
    len = strlen(result);
    if (len > 4 && strcmp(result + len - 4, ".git") == 0) result[len - 4] = '\0';
    return result;
}

void clone_repository(const char *raw_url, const char *directory) {
    char *url = xstrdup(raw_url);
    for (size_t len = strlen(url); len > 0 && url[len - 1] == '/'; len--) url[len - 1] = '\0';

    curl_global_init(CURL_GLOBAL_DEFAULT);
    Advertisement ad;
    discover_refs(url, &ad);
    const char *head = find_ref(&ad, "HEAD");
    if (!head) die("the remote repository is empty");

    make_dirs(directory);
    Repository repo;
    repo_open(&repo, directory);
    repo_init(&repo, ad.default_branch);

    Buf pack = BUF_INIT;
    fetch_pack(url, &ad, &pack);
    size_t count = pack_unpack(pack.data, pack.len, &repo);
    fprintf(stderr, "Unpacked %lu objects\n", (unsigned long)count);
    buf_free(&pack);

    /* Branches become remote-tracking refs, as in a normal clone. The default
       branch also gets a local branch, since it's the one we check out. */
    for (size_t i = 0; i < ad.count; i++) {
        const Ref *ref = &ad.items[i];
        if (strncmp(ref->name, "refs/heads/", 11) == 0) {
            Buf name = BUF_INIT;
            buf_printf(&name, "refs/remotes/origin/%s", ref->name + 11);
            repo_write_ref(&repo, (char *)name.data, ref->hex);
            buf_free(&name);
        } else if (strncmp(ref->name, "refs/tags/", 10) == 0) {
            repo_write_ref(&repo, ref->name, ref->hex);
        }
    }
    Buf branch = BUF_INIT;
    buf_printf(&branch, "refs/heads/%s", ad.default_branch);
    repo_write_ref(&repo, (char *)branch.data, head);
    buf_free(&branch);

    Buf config = BUF_INIT;
    buf_printf(&config,
               "[core]\n\trepositoryformatversion = 0\n\tbare = false\n"
               "[remote \"origin\"]\n\turl = %s\n\tfetch = +refs/heads/*:refs/remotes/origin/*\n"
               "[branch \"%s\"]\n\tremote = origin\n\tmerge = refs/heads/%s\n",
               url, ad.default_branch, ad.default_branch);
    char *config_path = path_join(repo.git_dir, "config");
    write_file(config_path, config.data, config.len);
    free(config_path);
    buf_free(&config);

    char tree[41];
    commit_tree_of(&repo, head, tree);
    IndexEntries checked_out = {NULL, 0, 0};
    tree_checkout(&repo, tree, directory, "", &checked_out);
    index_write(&repo, &checked_out);
    index_entries_free(&checked_out);

    for (size_t i = 0; i < ad.count; i++) free(ad.items[i].name);
    free(ad.items);
    free(ad.default_branch);
    free(url);
    curl_global_cleanup();
}
