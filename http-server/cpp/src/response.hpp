#pragma once

#include <string>
#include <string_view>
#include <utility>
#include <vector>

class Socket;

/** An HTTP response, built up and then written out in one go. */
class Response {
public:
    explicit Response(int status);

    static Response text(std::string_view text);

    /** Sets a header, replacing any earlier value for the same name. */
    Response& header(std::string_view name, std::string_view value);

    Response& body(std::string_view content_type, std::string content);

    /** Compresses the body with gzip. Content-Length, added when writing, then gives the compressed size. */
    Response& gzip();

    bool has_body() const;

    /** A response to HEAD gets the same headers as GET would, but no body. */
    void write_to(Socket& out, bool include_body) const;

private:
    int status_;
    std::vector<std::pair<std::string, std::string>> headers_; // in the order they were first set
    std::string body_;
};
