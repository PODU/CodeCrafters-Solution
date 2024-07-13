#include "environment.hpp"
#include "reporter.hpp"

Value Environment::get(const Token& name) const {
    for (const Environment* env = this; env; env = env->enclosing.get()) {
        std::unordered_map<std::string, Value>::const_iterator found = env->values_.find(name.lexeme);
        if (found != env->values_.end()) return found->second;
    }
    throw RuntimeError(name, "Undefined variable '" + name.lexeme + "'.");
}

void Environment::assign(const Token& name, const Value& value) {
    for (Environment* env = this; env; env = env->enclosing.get()) {
        std::unordered_map<std::string, Value>::iterator found = env->values_.find(name.lexeme);
        if (found != env->values_.end()) {
            found->second = value;
            return;
        }
    }
    throw RuntimeError(name, "Undefined variable '" + name.lexeme + "'.");
}

Value Environment::getAt(int distance, const std::string& name) {
    Environment* env = ancestor(distance);
    std::unordered_map<std::string, Value>::const_iterator found = env->values_.find(name);
    return found == env->values_.end() ? Value() : found->second;
}

void Environment::assignAt(int distance, const Token& name, const Value& value) {
    ancestor(distance)->values_[name.lexeme] = value;
}

Environment* Environment::ancestor(int distance) {
    Environment* env = this;
    for (int i = 0; i < distance; i++) env = env->enclosing.get();
    return env;
}
