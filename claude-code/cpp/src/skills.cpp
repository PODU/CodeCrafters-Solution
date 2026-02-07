#include "skills.hpp"

#include <algorithm>
#include <cstddef>
#include <cstdint>

#include "files.hpp"
#include "frontmatter.hpp"
#include "text.hpp"

namespace fs = std::filesystem;

namespace {

bool isAsciiDigit(char c) {
    return c >= '0' && c <= '9';
}

}  // namespace

std::string Skills::Skill::instructions(const std::string& arguments) const {
    return "Skill: " + name + " (located at " + folder + ")\n" +
           "Paths in the instructions below are relative to that folder.\n\n" + substitute(body, arguments);
}

Skills Skills::discover(const fs::path& workingDirectory) {
    Skills skills;
    fs::path root = workingDirectory / ".claude" / "skills";
    if (!fs::is_directory(root)) {
        return skills;
    }
    std::vector<fs::path> folders;
    for (const fs::directory_entry& entry : fs::directory_iterator(root)) {
        if (fs::is_regular_file(entry.path() / "SKILL.md")) {
            folders.push_back(entry.path());
        }
    }
    std::sort(folders.begin(), folders.end(),
              [](const fs::path& a, const fs::path& b) { return a.string() < b.string(); });

    for (const fs::path& folder : folders) {
        Frontmatter parsed = Frontmatter::parse(files::readUtf8(folder / "SKILL.md"));
        // The standard says name must match the folder. If they disagree, the folder wins,
        // since that's what a /command refers to.
        std::string name = folder.filename().string();
        std::string description = parsed.get("description");
        bool forked = parsed.has("context") && text::equalsIgnoreCase(parsed.get("context"), "fork");
        bool modelInvocable = !(parsed.has("disable-model-invocation") &&
                                text::equalsIgnoreCase(parsed.get("disable-model-invocation"), "true"));
        fs::path relative = folder.lexically_relative(workingDirectory);
        bool inside = !relative.empty() && !relative.string().starts_with("..");
        std::string location = inside ? relative.generic_string() : folder.string();

        Skill skill{name, description, parsed.body, location, forked, modelInvocable};
        auto existing = skills.byName_.find(name);
        if (existing != skills.byName_.end()) {
            skills.skills_[existing->second] = skill;
        } else {
            skills.byName_[name] = skills.skills_.size();
            skills.skills_.push_back(skill);
        }
    }
    return skills;
}

bool Skills::isEmpty() const {
    return skills_.empty();
}

const Skills::Skill* Skills::find(const std::string& name) const {
    auto it = byName_.find(name);
    return it != byName_.end() ? &skills_[it->second] : nullptr;
}

std::string Skills::catalog() const {
    std::string text = "You have access to the following skills:\n\n";
    for (const Skill& skill : skills_) {
        if (skill.modelInvocable) {
            text += "- " + skill.name + ": " + skill.description + '\n';
        }
    }
    text += "\nIf a skill matches the user's request, call the Skill tool with its name\n";
    text += "and follow the instructions it returns.";
    return text;
}

Skills::Expansion Skills::expand(const std::string& prompt) const {
    std::vector<const Skill*> expanded;
    std::size_t argumentsStart = prompt.size();
    std::size_t i = 0;
    while (true) {
        // The next run of non-whitespace, like the regex \S+.
        while (i < prompt.size() && text::isRegexSpace(prompt[i])) i++;
        if (i >= prompt.size()) {
            break;
        }
        std::size_t start = i;
        while (i < prompt.size() && !text::isRegexSpace(prompt[i])) i++;
        std::string word = prompt.substr(start, i - start);

        const Skill* skill = word.starts_with("/") ? find(word.substr(1)) : nullptr;
        bool stacksWithPrevious =
            expanded.empty() || (skill != nullptr && !skill->forked && !expanded.front()->forked);
        if (skill == nullptr || !stacksWithPrevious) {
            argumentsStart = start;
            break;
        }
        expanded.push_back(skill);
    }
    return {expanded, expanded.empty() ? prompt : text::strip(prompt.substr(argumentsStart))};
}

std::string Skills::substitute(const std::string& body, const std::string& arguments) {
    std::vector<std::string> words =
        text::isBlank(arguments) ? std::vector<std::string>{} : text::splitWhitespace(text::strip(arguments));

    // Matches \$ARGUMENTS\[(\d+)]|\$ARGUMENTS|\$(\d+), trying the alternatives in that order.
    std::string out;
    bool found = false;
    std::size_t i = 0;
    while (i < body.size()) {
        if (body[i] != '$') {
            out += body[i++];
            continue;
        }
        static const std::string kArguments = "ARGUMENTS";
        std::size_t afterName = i + 1 + kArguments.size();
        bool indexed = false;
        std::string index;
        std::size_t matchEnd = 0;
        if (body.compare(i + 1, kArguments.size(), kArguments) == 0) {
            std::size_t j = afterName;
            if (j < body.size() && body[j] == '[') {
                std::size_t digits = j + 1;
                while (digits < body.size() && isAsciiDigit(body[digits])) digits++;
                if (digits > j + 1 && digits < body.size() && body[digits] == ']') {
                    indexed = true;
                    index = body.substr(j + 1, digits - j - 1);
                    matchEnd = digits + 1;
                }
            }
            if (!indexed) {
                matchEnd = afterName;  // $ARGUMENTS
            }
        } else {
            std::size_t digits = i + 1;
            while (digits < body.size() && isAsciiDigit(body[digits])) digits++;
            if (digits > i + 1) {
                indexed = true;
                index = body.substr(i + 1, digits - i - 1);
                matchEnd = digits;
            }
        }
        if (matchEnd == 0) {
            out += body[i++];  // a "$" that starts no placeholder
            continue;
        }

        found = true;
        if (!indexed) {
            out += arguments;
        } else {
            std::size_t n = index.size() > 6 ? SIZE_MAX : std::stoul(index);
            out += n < words.size() ? words[n] : "";
        }
        i = matchEnd;
    }

    if (!found) {
        return text::isBlank(arguments) ? body : body + "\n\nARGUMENTS: " + arguments;
    }
    return out;
}
