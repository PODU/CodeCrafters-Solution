#pragma once

#include <cstddef>
#include <exception>
#include <functional>
#include <optional>
#include <stdexcept>
#include <string>
#include <unordered_map>
#include <vector>

class Client;

/// One command as it arrived: the name, then its arguments. Each one is a
/// binary-safe byte string (std::string holds any byte, including '\0').
using Args = std::vector<std::string>;

/// An encoded reply, or nothing when the command must not be answered.
using Reply = std::optional<std::string>;

using Handler = std::function<Reply(Client&, const Args&)>;
using HandlerMap = std::unordered_map<std::string, Handler>;

/// Thrown from inside a command. The message goes back to the client as an error reply.
class CommandError : public std::runtime_error {
public:
    using std::runtime_error::runtime_error;

    static CommandError wrongType() {
        return CommandError("WRONGTYPE Operation against a key holding the wrong kind of value");
    }
};

/// Turned into "ERR wrong number of arguments for '<command>' command".
struct WrongArgCount : std::exception {
    const char* what() const noexcept override { return "wrong number of arguments"; }
};

/// Turned into "ERR value is not an integer or out of range".
struct NotAnInteger : std::exception {
    const char* what() const noexcept override { return "not an integer"; }
};

/// args[index], or WrongArgCount when the client didn't send that many.
inline const std::string& arg(const Args& args, std::size_t index) {
    if (index >= args.size()) {
        throw WrongArgCount();
    }
    return args[index];
}
