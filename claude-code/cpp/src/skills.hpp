#pragma once

#include <filesystem>
#include <map>
#include <string>
#include <vector>

/**
 * Skills: folders under .claude/skills/, each holding a SKILL.md with YAML
 * frontmatter (name, description, ...) and a body of instructions.
 * https://agentskills.io/specification
 */
class Skills {
public:
    /**
     * One skill. folder is how the skill's files are named in messages: relative
     * to the working directory when possible, like ".claude/skills/apple".
     */
    struct Skill {
        std::string name;
        std::string description;
        std::string body;
        std::string folder;
        bool forked;
        bool modelInvocable;

        /** The body as the model gets it: the skill's location first, so relative paths in it make sense. */
        std::string instructions(const std::string& arguments) const;
    };

    /** The result of expanding the slash commands at the start of a prompt. */
    struct Expansion {
        std::vector<const Skill*> skills;
        std::string arguments;
    };

    /** Finds the skills under <workingDirectory>/.claude/skills, sorted by folder name. */
    static Skills discover(const std::filesystem::path& workingDirectory);

    bool isEmpty() const;

    const Skill* find(const std::string& name) const;

    /** The catalog for the system prompt: names and descriptions only, never the bodies. */
    std::string catalog() const;

    /**
     * Expands "/apple /grape 4127". Every leading token naming a skill is expanded.
     * The first token that doesn't, and everything after it, is the argument text
     * for all of them. A forked skill runs on its own, so it only expands as the
     * first and only skill.
     */
    Expansion expand(const std::string& prompt) const;

    /**
     * Fills in $ARGUMENTS (the whole argument text), and $ARGUMENTS[n] or $n (one
     * whitespace-separated argument, counting from 0). Missing ones become "".
     * A body without placeholders still sees its arguments, appended at the end,
     * as Claude Code does.
     */
    static std::string substitute(const std::string& body, const std::string& arguments);

private:
    std::vector<Skill> skills_;                  // in folder order
    std::map<std::string, std::size_t> byName_;  // name -> index into skills_
};
