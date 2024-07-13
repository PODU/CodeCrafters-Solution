#pragma once
#include <memory>
#include <string>
#include <unordered_map>
#include "token.hpp"

// One scope's variables, plus a link to the scope around it.
class Environment {
public:
    explicit Environment(const std::shared_ptr<Environment>& enclosing = std::shared_ptr<Environment>())
        : enclosing(enclosing) {}

    const std::shared_ptr<Environment> enclosing;

    // Redefining is fine. At the top level, var a = 1; var a = 2; is allowed.
    void define(const std::string& name, const Value& value) { values_[name] = value; }
    // Only used for globals. Locals are found by distance, through getAt.
    Value get(const Token& name) const;
    void assign(const Token& name, const Value& value);
    Value getAt(int distance, const std::string& name);
    void assignAt(int distance, const Token& name, const Value& value);

private:
    Environment* ancestor(int distance);
    std::unordered_map<std::string, Value> values_;
};
