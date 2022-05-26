#ifndef CLONE_H
#define CLONE_H

/*
 * git clone over the "smart" HTTP protocol (https://git-scm.com/docs/http-protocol):
 *   1. GET  <url>/info/refs?service=git-upload-pack   which branches and tags exist
 *   2. POST <url>/git-upload-pack                      "I want these", and a packfile comes back
 * Then unpack the objects, write the refs, and check out the files.
 */
void clone_repository(const char *url, const char *directory);

/* Like git: https://github.com/user/project.git clones into "project". The caller frees it. */
char *clone_default_directory(const char *url);

#endif
