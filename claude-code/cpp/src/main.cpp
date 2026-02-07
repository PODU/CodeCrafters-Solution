#include <cstdlib>
#include <exception>
#include <filesystem>
#include <iostream>
#include <memory>
#include <optional>
#include <string>
#include <vector>

#include "agent.hpp"
#include "chat_client.hpp"
#include "language_server.hpp"
#include "skills.hpp"
#include "text.hpp"
#include "tools.hpp"

namespace {

const char* const kLspGuidance =
    "Use LSP for code navigation. Tool positions are one-based UTF-16.\n"
    "Edit files with Write so the language server sees changes.";

/**
 * A prompt starting with /name invokes skills directly. Their instructions
 * replace the prompt, one user message per skill. A forked skill runs in a
 * subagent, and its answer is the answer.
 */
std::string answer(Agent& agent, const Skills& skills, const std::string& prompt) {
    Skills::Expansion expansion = skills.expand(text::strip(prompt));
    if (expansion.skills.empty()) {
        Json messages = agent.newConversation();
        Agent::addUserMessage(messages, prompt);
        return agent.run(messages);
    }
    const Skills::Skill* first = expansion.skills.front();
    if (first->forked) {
        return agent.runSubagent(*first, expansion.arguments, 1);
    }
    Json messages = agent.newConversation();
    for (const Skills::Skill* skill : expansion.skills) {
        Agent::addUserMessage(messages, skill->instructions(expansion.arguments));
    }
    return agent.run(messages);
}

}  // namespace

/** ./your_program.sh -p "<prompt>" */
int main(int argc, char* argv[]) {
    if (argc < 3 || std::string(argv[1]) != "-p") {
        std::cerr << "Usage: program -p <prompt>" << std::endl;
        return 1;
    }
    std::string prompt = argv[2];

    const char* apiKeyEnv = std::getenv("OPENROUTER_API_KEY");
    const char* baseUrlEnv = std::getenv("OPENROUTER_BASE_URL");
    std::string apiKey = apiKeyEnv ? apiKeyEnv : "";
    std::string baseUrl = (baseUrlEnv && *baseUrlEnv) ? baseUrlEnv : "https://openrouter.ai/api/v1";
    if (apiKey.empty()) {
        std::cerr << "OPENROUTER_API_KEY is not set" << std::endl;
        return 1;
    }

    try {
        std::filesystem::path workingDirectory = std::filesystem::current_path();

        // Everything the model is told about up front has to be ready before the first request,
        // including the language server's configuration.
        std::unique_ptr<LanguageServer> languageServer = LanguageServer::connectIfAvailable();
        Skills skills = Skills::discover(workingDirectory);

        std::vector<std::string> systemParts;
        if (!skills.isEmpty()) {
            systemParts.push_back(skills.catalog());
        }
        if (languageServer) {
            systemParts.push_back(kLspGuidance);
        }
        std::optional<std::string> systemPrompt;
        if (!systemParts.empty()) {
            std::string joined;
            for (std::size_t i = 0; i < systemParts.size(); i++) {
                joined += (i > 0 ? "\n\n" : "") + systemParts[i];
            }
            systemPrompt = joined;
        }

        Tools tools(workingDirectory, languageServer.get());
        ChatClient chat(baseUrl, apiKey);
        Agent agent(chat, tools, skills, systemPrompt);
        std::cout << answer(agent, skills, prompt);
        std::cout.flush();
    } catch (const std::exception& e) {
        std::cout.flush();
        std::cerr << "Error: " << e.what() << std::endl;
        return 1;
    }
    return 0;
}
