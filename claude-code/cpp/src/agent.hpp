#pragma once

#include <optional>
#include <string>

#include "chat_client.hpp"
#include "json_util.hpp"
#include "skills.hpp"
#include "tools.hpp"

/**
 * The agent loop: send the conversation to the model, run whatever tools it
 * asks for, send back their results, and repeat until it answers in plain text.
 */
class Agent {
public:
    /** systemPrompt is nullopt when there's nothing to say beyond the tools. */
    Agent(const ChatClient& chat, Tools& tools, const Skills& skills, std::optional<std::string> systemPrompt);

    Json newConversation() const;

    static void addUserMessage(Json& messages, const std::string& content);

    /** Returns the model's final answer. */
    std::string run(Json& messages);

    /** A second run of the loop with a conversation of its own. It never sees the conversation that started it. */
    std::string runSubagent(const Skills::Skill& skill, const std::string& arguments, int depth);

private:
    /** A safety net against a model that never stops calling tools. Real tasks need far fewer. */
    static constexpr int kMaxTurns = 200;
    /** Forked skills can call skills too. This stops a skill that keeps forking itself. */
    static constexpr int kMaxSubagentDepth = 3;

    std::string run(Json& messages, int depth);

    /**
     * Runs one tool call. Failures go back to the model as the tool's result,
     * so it can see what went wrong and try something else.
     */
    std::string execute(const std::string& name, const std::string& rawArguments, int depth);

    /**
     * The Skill tool. An ordinary skill's instructions come back as the result, and
     * the model follows them. A forked skill runs in a subagent instead: a fresh
     * conversation that starts from the skill's instructions alone. Only its answer
     * comes back.
     */
    std::string invokeSkill(const std::string& requested, const std::string& arguments, int depth);

    /** Message content is usually a string, but may be a list of parts. */
    static std::string textOf(const Json& content);

    const ChatClient& chat_;
    Tools& tools_;
    const Skills& skills_;
    std::optional<std::string> systemPrompt_;
    Json toolSpecifications_;
};
