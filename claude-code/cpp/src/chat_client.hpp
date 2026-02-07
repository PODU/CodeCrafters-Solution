#pragma once

#include <string>

#include "json_util.hpp"

/**
 * Talks to an OpenAI-compatible chat completions endpoint (OpenRouter by default).
 * https://openrouter.ai/docs/api/api-reference/chat/create-a-chat-completion
 */
class ChatClient {
public:
    static constexpr const char* kModel = "anthropic/claude-haiku-4.5";

    ChatClient(const std::string& baseUrl, std::string apiKey);

    /** Sends the conversation so far and returns the assistant's next message. */
    Json complete(const Json& messages, const Json& tools) const;

private:
    static constexpr int kAttempts = 3;

    std::string endpoint_;
    std::string apiKey_;
};
