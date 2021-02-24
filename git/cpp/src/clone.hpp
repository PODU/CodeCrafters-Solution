#pragma once

// git clone over the "smart" HTTP protocol (https://git-scm.com/docs/http-protocol):
//   1. GET  <url>/info/refs?service=git-upload-pack   which branches and tags exist
//   2. POST <url>/git-upload-pack                      "I want these", and a packfile comes back
// Then unpack the objects, write the refs, and check out the files.

#include <filesystem>
#include <string>

namespace git {

void clone(const std::string& url, const std::filesystem::path& directory);

}  // namespace git
