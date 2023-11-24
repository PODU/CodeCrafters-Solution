#include "response.hpp"

#include "socket.hpp"

#include <stdexcept>

#include <zlib.h>

namespace {

std::string_view reason(int status) {
    switch (status) {
    case 200: return "OK";
    case 201: return "Created";
    case 400: return "Bad Request";
    case 403: return "Forbidden";
    case 404: return "Not Found";
    case 405: return "Method Not Allowed";
    case 413: return "Content Too Large";
    case 431: return "Request Header Fields Too Large";
    case 500: return "Internal Server Error";
    case 501: return "Not Implemented";
    case 505: return "HTTP Version Not Supported";
    default: return "Unknown";
    }
}

} // namespace

Response::Response(int status) : status_(status) {}

Response Response::text(std::string_view text) {
    Response response(200);
    response.body("text/plain", std::string(text));
    return response;
}

Response& Response::header(std::string_view name, std::string_view value) {
    for (auto& [existing_name, existing_value] : headers_) {
        if (existing_name == name) {
            existing_value = value;
            return *this;
        }
    }
    headers_.emplace_back(name, value);
    return *this;
}

Response& Response::body(std::string_view content_type, std::string content) {
    header("Content-Type", content_type);
    body_ = std::move(content);
    return *this;
}

Response& Response::gzip() {
    z_stream stream{};
    // 15 is zlib's largest window. Adding 16 asks for a gzip header and trailer
    // instead of a zlib one, which is what Content-Encoding: gzip means.
    if (deflateInit2(&stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, 15 + 16, 8, Z_DEFAULT_STRATEGY) != Z_OK) {
        throw std::runtime_error("gzip: zlib failed to start");
    }
    // deflateBound is big enough for the whole output, so one deflate call finishes it.
    std::string compressed(deflateBound(&stream, static_cast<uLong>(body_.size())), '\0');
    stream.next_in = reinterpret_cast<Bytef*>(body_.data());
    stream.avail_in = static_cast<uInt>(body_.size());
    stream.next_out = reinterpret_cast<Bytef*>(compressed.data());
    stream.avail_out = static_cast<uInt>(compressed.size());
    int rc = deflate(&stream, Z_FINISH);
    deflateEnd(&stream);
    if (rc != Z_STREAM_END) {
        throw std::runtime_error("gzip: compression failed");
    }
    compressed.resize(stream.total_out);
    body_ = std::move(compressed);
    header("Content-Encoding", "gzip");
    return *this;
}

bool Response::has_body() const {
    return !body_.empty();
}

void Response::write_to(Socket& out, bool include_body) const {
    std::string head = "HTTP/1.1 " + std::to_string(status_) + " " + std::string(reason(status_)) + "\r\n";
    for (const auto& [name, value] : headers_) {
        head += name + ": " + value + "\r\n";
    }
    // Content-Length is always sent, even when it's 0. Without it, a client on a
    // kept-alive connection can't tell where this response ends and the next begins.
    head += "Content-Length: " + std::to_string(body_.size()) + "\r\n";
    head += "\r\n";
    out.write_all(head);
    if (include_body) {
        out.write_all(body_);
    }
}
