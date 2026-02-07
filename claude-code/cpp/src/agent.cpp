#include "agent.hpp"

#include <exception>
#include <iostream>
#include <stdexcept>
#include <utility>

#include "text.hpp"

Agent::Agent(const ChatClient& chat, Tools& tools, const Skills& skills, std::optional<std::string> systemPrompt)
    : chat_(chat), tools_(tools), skills_(skills), systemPrompt_(std::move(systemPrompt)),
      toolSpecifications_(Json::array()) {
    tools_.addSpecifications(toolSpecifications_);
    if (!skills_.isEmpty()) {
        Json& skill = Tools::function(toolSpecifications_, "Skill", "Load a skill's instructions into the conversation");
        Tools::stringProperty(skill, "name", "The name of the skill to use");
        Tools::stringProperty(skill, "args", "Optional arguments for the skill");
        Tools::required(skill, {"name"});
    }
}

Json Agent::newConversation() const {
    Json messages = Json::array();
    if (systemPrompt_) {
        messages.push_back({{"role", "system"}, {"content", *systemPrompt_}});
    }
    return messages;
}

void Agent::addUserMessage(Json& messages, const std::string& content) {
    messages.push_back({{"role", "user"}, {"content", content}});
}

std::string Agent::run(Json& messages) {
    return run(messages, 0);
}

std::string Agent::run(Json& messages, int depth) {
    for (int turn = 0; turn < kMaxTurns; turn++) {
        Json reply = chat_.complete(messages, toolSpecifications_);
        Json toolCalls = jsonutil::path(reply, "tool_calls");

        // Keep the assistant's turn exactly as needed for the next request: its
        // text, and its tool calls, which the tool results below refer back to.
        Json assistant;
        assistant["role"] = "assistant";
        assistant["content"] = jsonutil::has(reply, "content") ? reply["content"] : Json(nullptr);
        if (!toolCalls.is_array() || toolCalls.empty()) {
            messages.push_back(std::move(assistant));
            return textOf(jsonutil::has(reply, "content") ? reply["content"] : Json(nullptr));
        }
        assistant["tool_calls"] = toolCalls;
        messages.push_back(std::move(assistant));

        for (const Json& call : toolCalls) {
            const Json& function = jsonutil::path(call, "function");
            std::string name = jsonutil::asText(jsonutil::path(function, "name"));
            std::cerr << "[tool] " << name << " " << jsonutil::asText(jsonutil::path(function, "arguments")) << '\n';
            Json message;
            message["role"] = "tool";
            message["tool_call_id"] = jsonutil::asText(jsonutil::path(call, "id"));
            message["content"] = execute(name, jsonutil::asText(jsonutil::path(function, "arguments"), ""), depth);
            messages.push_back(std::move(message));
        }
    }
    throw std::runtime_error("the model was still calling tools after " + std::to_string(kMaxTurns) + " turns");
}

std::string Agent::execute(const std::string& name, const std::string& rawArguments, int depth) {
    try {
        Json arguments = text::isBlank(rawArguments) ? Json::object() : Json::parse(rawArguments);
        if (text::equalsIgnoreCase(name, "Skill")) {
            std::string requested = Tools::text(arguments, "name");
            return invokeSkill(requested, jsonutil::asText(jsonutil::path(arguments, "args"), ""), depth);
        }
        std::optional<std::string> result = tools_.run(name, arguments);
        return result ? *result : "Error: unknown tool " + name;
    } catch (const std::exception& e) {
        return std::string("Error: ") + e.what();
    }
}

std::string Agent::invokeSkill(const std::string& requested, const std::string& arguments, int depth) {
    const Skills::Skill* skill = skills_.find(requested.starts_with("/") ? requested.substr(1) : requested);
    if (skill == nullptr || !skill->modelInvocable) {
        return "Error: no skill named " + requested;
    }
    if (!skill->forked) {
        return skill->instructions(arguments);
    }
    if (depth >= kMaxSubagentDepth) {
        return "Error: skills are nested too deeply to fork another subagent";
    }
    return "Skill " + skill->name + " ran in a separate context and returned: " +
           runSubagent(*skill, arguments, depth + 1);
}

std::string Agent::runSubagent(const Skills::Skill& skill, const std::string& arguments, int depth) {
    Json messages = newConversation();
    addUserMessage(messages, skill.instructions(arguments));
    return run(messages, depth);
}

std::string Agent::textOf(const Json& content) {
    if (content.is_null() || content.is_discarded()) {
        return "";
    }
    if (content.is_array()) {
        std::string text;
        for (const Json& part : content) {
            text += jsonutil::asText(jsonutil::path(part, "text"), "");
        }
        return text;
    }
    return jsonutil::asText(content);
}
