#pragma once

#include <cstddef>
#include <optional>
#include <stdexcept>
#include <string>
#include <string_view>
#include <unordered_map>

class Socket;

/** The request was malformed. status is the error to answer with, usually 400. */
class BadRequest : public std::runtime_error {
public:
    BadRequest(int status, const std::string& message) : std::runtime_error(message), status(status) {}

    int status;
};

/** One parsed HTTP/1.x request. Header names are stored in lower case, since they're case-insensitive. */
struct Request {
    static constexpr std::size_t max_body = 16 * 1024 * 1024;

    std::string method;
    std::string target;
    std::string version;
    std::unordered_map<std::string, std::string> headers;
    std::string body;

    std::optional<std::string_view> header(std::string_view name) const;

    /** The path part of the target, without any "?query". */
    std::string_view path() const;

    /**
     * Should the connection stay open after this request? HTTP/1.1 keeps it
     * open unless told "close", and HTTP/1.0 closes it unless told "keep-alive".
     */
    bool keep_alive() const;

    /**
     * Reads the next request, or returns nullopt if the client closed the connection
     * cleanly between requests. Throws BadRequest for malformed requests.
     */
    static std::optional<Request> read(Socket& in);
};
