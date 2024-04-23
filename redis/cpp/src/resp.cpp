#include "resp.hpp"

namespace resp {

std::string simple(std::string_view text) {
    std::string out = "+";
    out += text;
    out += "\r\n";
    return out;
}

std::string error(std::string_view message) {
    std::string out = "-";
    out += message;
    out += "\r\n";
    return out;
}

std::string integer(std::int64_t value) {
    return ":" + std::to_string(value) + "\r\n";
}

std::string bulk(std::string_view text) {
    std::string out = "$" + std::to_string(text.size()) + "\r\n";
    out.reserve(out.size() + text.size() + 2);
    out += text;
    out += "\r\n";
    return out;
}

std::string array(const std::vector<std::string>& encodedItems) {
    std::string out = "*" + std::to_string(encodedItems.size()) + "\r\n";
    for (const std::string& item : encodedItems) {
        out += item;
    }
    return out;
}

bool isError(const Reply& reply) {
    return reply && !reply->empty() && reply->front() == '-';
}

}  // namespace resp
