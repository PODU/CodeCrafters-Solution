#include "routes.hpp"

#include "strings.hpp"

#include <algorithm>
#include <charconv>
#include <fstream>
#include <iterator>
#include <stdexcept>
#include <system_error>
#include <utility>

namespace fs = std::filesystem;

namespace {

constexpr std::string_view echo_prefix = "/echo/";
constexpr std::string_view files_prefix = "/files/";

Response not_allowed(std::string_view allowed) {
    Response response(405);
    response.header("Allow", allowed);
    return response;
}

int hex_digit(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

/** Turns %2F and friends back into characters. Returns nullopt if an escape is broken. */
std::optional<std::string> percent_decode(std::string_view text) {
    std::string out;
    out.reserve(text.size());
    for (std::size_t i = 0; i < text.size(); ++i) {
        if (text[i] != '%') {
            out += text[i];
            continue;
        }
        if (i + 2 >= text.size()) {
            return std::nullopt;
        }
        int high = hex_digit(text[i + 1]);
        int low = hex_digit(text[i + 2]);
        if (high < 0 || low < 0) {
            return std::nullopt;
        }
        out += static_cast<char>(high << 4 | low);
        i += 2;
    }
    return out;
}

/** "/srv/files/a/" names the same thing as "/srv/files/a", but ends in an extra empty element. */
fs::path without_trailing_separator(fs::path path) {
    if (!path.has_filename() && path.has_relative_path()) {
        return path.parent_path();
    }
    return path;
}

/** Compares whole elements, so "/srv/files2" is not inside "/srv/files". */
bool is_strictly_inside(const fs::path& file, const fs::path& directory) {
    auto [in_directory, in_file] = std::mismatch(directory.begin(), directory.end(), file.begin(), file.end());
    return in_directory == directory.end() && in_file != file.end();
}

/** Parses the whole of text (surrounding whitespace aside) as a number. */
std::optional<double> parse_double(std::string_view text) {
    text = strings::strip(text);
    if (text.starts_with('+')) {
        text.remove_prefix(1);
        if (text.starts_with('-')) {
            return std::nullopt;
        }
    }
    double value{};
    const char* end = text.data() + text.size();
    auto [stopped, error] = std::from_chars(text.data(), end, value);
    if (error != std::errc{} || stopped != end) {
        return std::nullopt;
    }
    return value;
}

} // namespace

Routes::Routes(const std::optional<fs::path>& directory) {
    if (directory) {
        directory_ = without_trailing_separator(fs::absolute(*directory).lexically_normal());
    }
}

Response Routes::handle(const Request& request) const {
    std::string_view path = request.path();
    std::string_view method = request.method == "HEAD" ? "GET" : std::string_view(request.method);

    if (path == "/") {
        return method == "GET" ? Response(200) : not_allowed("GET, HEAD");
    }
    if (path.starts_with(echo_prefix)) {
        return method == "GET" ? Response::text(path.substr(echo_prefix.size())) : not_allowed("GET, HEAD");
    }
    if (path == "/user-agent") {
        if (method != "GET") {
            return not_allowed("GET, HEAD");
        }
        return Response::text(request.header("User-Agent").value_or(""));
    }
    if (path.starts_with(files_prefix) && directory_) {
        auto name = path.substr(files_prefix.size());
        if (method == "GET") {
            return read_file(name);
        }
        if (method == "POST") {
            return write_file(name, request.body);
        }
        return not_allowed("GET, HEAD, POST");
    }
    return Response(404);
}

Response Routes::read_file(std::string_view name) const {
    auto file = resolve(name);
    std::error_code error;
    if (!file || !fs::is_regular_file(*file, error)) {
        return Response(404);
    }
    std::ifstream in(*file, std::ios::binary);
    if (!in) {
        if (!fs::exists(*file, error)) {
            return Response(404); // deleted just now
        }
        throw std::runtime_error("can't open " + file->string());
    }
    std::string content((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
    if (in.bad()) {
        throw std::runtime_error("can't read " + file->string());
    }
    Response response(200);
    response.body("application/octet-stream", std::move(content));
    return response;
}

Response Routes::write_file(std::string_view name, const std::string& content) const {
    auto file = resolve(name);
    std::error_code error;
    if (!file || fs::is_directory(*file, error)) {
        return Response(403);
    }
    fs::create_directories(file->parent_path());
    std::ofstream out(*file, std::ios::binary | std::ios::trunc);
    out.write(content.data(), static_cast<std::streamsize>(content.size()));
    out.close();
    if (!out) {
        throw std::runtime_error("can't write " + file->string());
    }
    return Response(201);
}

/**
 * Maps a name from the URL to a file in the directory. Returns nullopt for
 * names that would escape it, like "../../etc/passwd".
 */
std::optional<fs::path> Routes::resolve(std::string_view name) const {
    auto decoded = percent_decode(name);
    if (!decoded || decoded->empty() || decoded->contains('\0')) {
        return std::nullopt;
    }
    // An absolute name replaces the directory entirely, and is then caught by the check below.
    auto file = without_trailing_separator((*directory_ / *decoded).lexically_normal());
    if (!is_strictly_inside(file, *directory_)) {
        return std::nullopt;
    }
    return file;
}

bool accepts_gzip(const Request& request) {
    auto accepted = request.header("Accept-Encoding");
    if (!accepted) {
        return false;
    }
    for (auto entry : strings::split(*accepted, ',')) {
        auto parts = strings::split(entry, ';');
        if (strings::to_lower(strings::strip(parts[0])) != "gzip") {
            continue;
        }
        for (std::size_t i = 1; i < parts.size(); ++i) {
            auto parameter = strings::to_lower(strings::strip(parts[i]));
            if (parameter.starts_with("q=")) {
                auto q = parse_double(std::string_view(parameter).substr(2));
                return q && *q > 0;
            }
        }
        return true;
    }
    return false;
}
