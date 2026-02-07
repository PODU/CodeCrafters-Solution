#pragma once

#include <filesystem>
#include <initializer_list>
#include <optional>
#include <string>

#include "json_util.hpp"

class LanguageServer;

/** The file and shell tools: their specifications for the model, and what they do when called. */
class Tools {
public:
    /** languageServer is nullptr when there's no server to keep in sync. */
    Tools(std::filesystem::path workingDirectory, LanguageServer* languageServer);

    void addSpecifications(Json& tools) const;

    /** Adds {"type": "function", "function": {...}} with an empty "parameters" schema, and returns that schema to fill in. */
    static Json& function(Json& tools, const std::string& name, const std::string& description);
    static void stringProperty(Json& parameters, const std::string& name, const std::string& description);
    static void required(Json& parameters, std::initializer_list<const char*> names);

    /** Runs one of this class's tools, or returns nullopt if the name isn't one of them. */
    std::optional<std::string> run(const std::string& name, const Json& arguments);

    /** A required argument as text. Non-string values come back as their JSON. */
    static std::string text(const Json& arguments, const std::string& field);

private:
    std::string read(const std::filesystem::path& file);
    std::string write(const std::filesystem::path& file, const std::string& content);
    std::string bash(const std::string& command);
    std::filesystem::path path(const Json& arguments, const std::string& field) const;

    std::filesystem::path workingDirectory_;
    LanguageServer* languageServer_;
};
