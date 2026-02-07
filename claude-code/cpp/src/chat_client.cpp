#include "chat_client.hpp"

#include <chrono>
#include <stdexcept>
#include <thread>
#include <utility>

#include <cpr/cpr.h>

#include "text.hpp"

ChatClient::ChatClient(const std::string& baseUrl, std::string apiKey) : apiKey_(std::move(apiKey)) {
    std::string base = baseUrl;
    while (base.ends_with("/")) {
        base.pop_back();
    }
    endpoint_ = base + "/chat/completions";
}

Json ChatClient::complete(const Json& messages, const Json& tools) const {
    Json body;
    body["model"] = kModel;
    body["messages"] = messages;
    if (!tools.empty()) {
        body["tools"] = tools;
    }
    // Text that isn't valid UTF-8 is replaced rather than failing the request, as Java's strings would.
    std::string payload = body.dump(-1, ' ', false, Json::error_handler_t::replace);

    std::string lastFailure;
    for (int attempt = 1; attempt <= kAttempts; attempt++) {
        cpr::Response response = cpr::Post(cpr::Url{endpoint_},
                                           cpr::Header{{"Authorization", "Bearer " + apiKey_},
                                                       {"Content-Type", "application/json"}},
                                           cpr::Body{payload},
                                           cpr::ConnectTimeout{std::chrono::seconds(20)},
                                           cpr::Timeout{std::chrono::milliseconds{std::chrono::minutes(3)}});
        if (response.error) {
            throw std::runtime_error(response.error.message);
        }
        long status = response.status_code;
        // Rate limits and server hiccups are worth another try. Anything else is our mistake.
        if (status == 429 || status >= 500) {
            lastFailure = "model request failed with HTTP " + std::to_string(status) + ": " + response.text;
            std::this_thread::sleep_for(std::chrono::milliseconds(1000L * attempt));
            continue;
        }
        if (status != 200) {
            throw std::runtime_error("model request failed with HTTP " + std::to_string(status) + ": " +
                                     response.text);
        }
        // An empty body reads as nothing at all, like Jackson's readTree.
        Json reply = text::isBlank(response.text) ? Json(Json::value_t::discarded) : Json::parse(response.text);
        // OpenRouter can report an error inside a 200 response.
        const Json& error = jsonutil::path(reply, "error");
        if (!jsonutil::isMissing(error) && !error.is_null()) {
            throw std::runtime_error("model returned an error: " + error.dump());
        }
        const Json& choices = jsonutil::path(reply, "choices");
        if (!choices.is_array() || choices.empty()) {
            throw std::runtime_error("model response has no choices: " + response.text);
        }
        const Json& message = jsonutil::path(choices[0], "message");
        // A missing message reads as one with no content and no tool calls.
        return message.is_object() ? message : Json::object();
    }
    throw std::runtime_error(lastFailure);
}
