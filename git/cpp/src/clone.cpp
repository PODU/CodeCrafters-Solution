#include "clone.hpp"

#include <curl/curl.h>

#include <algorithm>
#include <iostream>
#include <memory>
#include <stdexcept>
#include <string_view>
#include <utility>
#include <vector>

#include "commits.hpp"
#include "index.hpp"
#include "packfile.hpp"
#include "pkt_lines.hpp"
#include "repository.hpp"
#include "trees.hpp"

namespace fs = std::filesystem;

namespace git {

namespace {

constexpr const char* kUserAgent = "git/2.0 (codecrafters-cpp)";

// The refs a server advertises, in the order it sent them.
struct Advertisement {
    std::vector<std::pair<std::string, std::string>> refs;  // name, hash
    std::string default_branch = "main";

    const std::string* find(const std::string& name) const {
        for (const auto& [ref, hash] : refs) {
            if (ref == name) {
                return &hash;
            }
        }
        return nullptr;
    }

    // Like a map insert: replaces the value of an existing ref, keeping its place.
    void put(const std::string& name, const std::string& hash) {
        for (auto& [ref, existing] : refs) {
            if (ref == name) {
                existing = hash;
                return;
            }
        }
        refs.emplace_back(name, hash);
    }
};

std::size_t collect(char* data, std::size_t size, std::size_t count, void* user) {
    static_cast<std::string*>(user)->append(data, size * count);
    return size * count;
}

// A GET, or a POST when a body is given. Returns the response body; anything but 200 is an error.
std::string http(const std::string& url, const std::string* post_body, const std::string& what) {
    std::unique_ptr<CURL, decltype(&curl_easy_cleanup)> curl(curl_easy_init(), &curl_easy_cleanup);
    if (!curl) {
        throw std::runtime_error("couldn't start libcurl");
    }
    std::unique_ptr<curl_slist, decltype(&curl_slist_free_all)> headers(nullptr, &curl_slist_free_all);
    std::string body;
    curl_easy_setopt(curl.get(), CURLOPT_URL, url.c_str());
    curl_easy_setopt(curl.get(), CURLOPT_FOLLOWLOCATION, 1L);
    curl_easy_setopt(curl.get(), CURLOPT_USERAGENT, kUserAgent);
    curl_easy_setopt(curl.get(), CURLOPT_CONNECTTIMEOUT, 20L);
    curl_easy_setopt(curl.get(), CURLOPT_TIMEOUT, 300L);
    curl_easy_setopt(curl.get(), CURLOPT_WRITEFUNCTION, &collect);
    curl_easy_setopt(curl.get(), CURLOPT_WRITEDATA, &body);
    if (post_body != nullptr) {
        curl_slist* list = curl_slist_append(nullptr, "Content-Type: application/x-git-upload-pack-request");
        list = curl_slist_append(list, "Accept: application/x-git-upload-pack-result");
        headers.reset(list);
        curl_easy_setopt(curl.get(), CURLOPT_HTTPHEADER, headers.get());
        curl_easy_setopt(curl.get(), CURLOPT_POSTFIELDS, post_body->data());
        curl_easy_setopt(curl.get(), CURLOPT_POSTFIELDSIZE_LARGE, static_cast<curl_off_t>(post_body->size()));
    }
    const CURLcode result = curl_easy_perform(curl.get());
    if (result != CURLE_OK) {
        throw std::runtime_error(what + ": " + curl_easy_strerror(result));
    }
    long status = 0;
    curl_easy_getinfo(curl.get(), CURLINFO_RESPONSE_CODE, &status);
    if (status != 200) {
        throw std::runtime_error(what + ": HTTP " + std::to_string(status));
    }
    return body;
}

std::string_view trim_end(std::string_view text) {
    while (!text.empty() && (text.back() == '\n' || text.back() == '\r' || text.back() == ' ' || text.back() == '\t')) {
        text.remove_suffix(1);
    }
    return text;
}

Advertisement discover_refs(const std::string& url) {
    const std::string body = http(url + "/info/refs?service=git-upload-pack", nullptr, "couldn't list refs");

    // The body is pkt-lines: "<sha> <ref>". The first ref line also carries the
    // server's capabilities after a NUL, including which branch HEAD points to.
    Advertisement advertisement;
    PktLines lines(body);
    while (lines.has_more()) {
        const auto line = lines.next();
        if (!line) {
            continue;  // flush packets separate the service banner from the refs
        }
        std::string_view text = trim_end(*line);
        if (!text.empty() && text.front() == '#') {
            continue;
        }
        if (const auto nul = text.find('\0'); nul != std::string_view::npos) {
            std::string_view capabilities = text.substr(nul + 1);
            constexpr std::string_view kSymref = "symref=HEAD:refs/heads/";
            while (!capabilities.empty()) {
                const auto space = capabilities.find(' ');
                const std::string_view capability = capabilities.substr(0, space);
                if (capability.substr(0, kSymref.size()) == kSymref) {
                    advertisement.default_branch = std::string(capability.substr(kSymref.size()));
                }
                capabilities = space == std::string_view::npos ? std::string_view() : capabilities.substr(space + 1);
            }
            text = text.substr(0, nul);
        }
        const auto space = text.find(' ');
        if (space == std::string_view::npos) {
            continue;
        }
        const std::string name(text.substr(space + 1));
        if (name.size() >= 3 && name.compare(name.size() - 3, 3, "^{}") == 0) {
            continue;
        }
        advertisement.put(name, std::string(text.substr(0, space)));
    }
    if (advertisement.find("HEAD") == nullptr) {
        if (const std::string* hash = advertisement.find("refs/heads/" + advertisement.default_branch)) {
            const std::string copy = *hash;  // put() may reallocate refs under us
            advertisement.put("HEAD", copy);
        }
    }
    return advertisement;
}

// Asks for the given commits and everything they reference. No side-band, so the pack follows the NAK as-is.
std::string fetch_pack(const std::string& url, const std::vector<std::string>& wants) {
    std::string request;
    bool first = true;
    for (const std::string& want : wants) {
        // ofs-delta lets the server use the smaller kind of delta. We can read both.
        PktLines::write(request, "want " + want + (first ? " ofs-delta" : "") + "\n");
        first = false;
    }
    PktLines::write_flush(request);
    PktLines::write(request, "done\n");

    const std::string body = http(url + "/git-upload-pack", &request, "couldn't fetch objects");

    // The server says NAK (we have no objects in common), and the raw pack follows.
    PktLines lines(body);
    while (lines.has_more()) {
        const auto line = lines.next();
        if (line && line->substr(0, 3) == "NAK") {
            return std::string(lines.rest());
        }
    }
    throw std::runtime_error("the server's answer has no packfile in it");
}

}  // namespace

void clone(const std::string& raw_url, const fs::path& directory) {
    std::string url = raw_url;
    while (!url.empty() && url.back() == '/') {
        url.pop_back();
    }
    curl_global_init(CURL_GLOBAL_DEFAULT);

    const Advertisement advertisement = discover_refs(url);
    if (advertisement.refs.empty()) {
        throw std::runtime_error("the remote repository is empty");
    }

    const Repository repository(directory);
    repository.init(advertisement.default_branch);
    std::vector<std::string> wants;
    for (const auto& [name, hash] : advertisement.refs) {
        if (std::find(wants.begin(), wants.end(), hash) == wants.end()) {
            wants.push_back(hash);
        }
    }
    const std::string pack = fetch_pack(url, wants);
    const std::uint32_t count = packfile::unpack_into(pack, repository);
    std::cerr << "Unpacked " << count << " objects\n";

    // Branches become remote-tracking refs, as in a normal clone. The default
    // branch also gets a local branch, since it's the one we check out.
    const std::string heads = "refs/heads/";
    for (const auto& [name, hash] : advertisement.refs) {
        if (name.rfind(heads, 0) == 0) {
            repository.write_ref("refs/remotes/origin/" + name.substr(heads.size()), hash);
        } else if (name.rfind("refs/tags/", 0) == 0) {
            repository.write_ref(name, hash);
        }
    }
    const std::string* head = advertisement.find("HEAD");
    if (head == nullptr) {
        throw std::runtime_error("the remote has no HEAD");
    }
    const std::string& branch = advertisement.default_branch;
    repository.write_ref("refs/heads/" + branch, *head);
    write_file(repository.git_directory() / "config",
               "[core]\n\trepositoryformatversion = 0\n\tbare = false\n"
               "[remote \"origin\"]\n\turl = " + url + "\n\tfetch = +refs/heads/*:refs/remotes/origin/*\n"
               "[branch \"" + branch + "\"]\n\tremote = origin\n"
               "\tmerge = refs/heads/" + branch + "\n");

    std::vector<index::Entry> checked_out;
    trees::checkout(repository, commits::tree_of(repository, *head), directory, "", checked_out);
    index::write(repository, std::move(checked_out));
    curl_global_cleanup();
}

}  // namespace git
