#pragma once

#include "request.hpp"
#include "response.hpp"

#include <filesystem>
#include <optional>
#include <string>
#include <string_view>

/**
 * The endpoints:
 *   GET  /                  200, empty
 *   GET  /echo/{text}       the text back, as text/plain
 *   GET  /user-agent        the User-Agent header back
 *   GET  /files/{name}      a file from the --directory
 *   POST /files/{name}      saves the body as a file in the --directory
 * HEAD works wherever GET does.
 */
class Routes {
public:
    /** directory is nullopt when --directory wasn't given. */
    explicit Routes(const std::optional<std::filesystem::path>& directory);

    /** Throws on I/O errors, which the server answers with 500. */
    Response handle(const Request& request) const;

private:
    Response read_file(std::string_view name) const;
    Response write_file(std::string_view name, const std::string& content) const;
    std::optional<std::filesystem::path> resolve(std::string_view name) const;

    std::optional<std::filesystem::path> directory_; // absolute and normalized
};

/**
 * Picks gzip if the client's Accept-Encoding lists it, like "deflate, gzip;q=0.8".
 * A q of 0 means "not this one".
 */
bool accepts_gzip(const Request& request);
