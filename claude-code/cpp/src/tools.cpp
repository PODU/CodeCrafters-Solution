#include "tools.hpp"

#include <cerrno>
#include <chrono>
#include <cstring>
#include <stdexcept>
#include <thread>
#include <utility>

#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <sys/wait.h>
#include <unistd.h>

#include "files.hpp"
#include "language_server.hpp"
#include "text.hpp"

namespace fs = std::filesystem;

namespace {

constexpr std::chrono::seconds kBashTimeout{120};
constexpr long long kBashTimeoutSeconds = 120;
constexpr std::size_t kMaxOutput = 100'000;  // in UTF-16 code units, as Java counts characters

std::string truncate(const std::string& output) {
    std::size_t length = text::utf16Length(output);
    if (length <= kMaxOutput) {
        return output;
    }
    return text::utf16Prefix(output, kMaxOutput) + "\n... (output truncated, " + std::to_string(length - kMaxOutput) +
           " more characters)";
}

/** Java's Process.exitValue(): the exit status, or 128 plus the signal that killed it. */
int exitValue(int status) {
    if (WIFEXITED(status)) return WEXITSTATUS(status);
    if (WIFSIGNALED(status)) return 0x80 + WTERMSIG(status);
    return status;
}

void closeQuietly(int fd) {
    if (fd >= 0) ::close(fd);
}

/** Waits up to timeoutMs for fd to be readable, then reads what's there. Returns false at end of file. */
bool readSome(int fd, std::string& output, int timeoutMs) {
    pollfd poller{fd, POLLIN, 0};
    int ready = ::poll(&poller, 1, timeoutMs);
    if (ready <= 0) {
        return true;  // nothing yet (or interrupted)
    }
    char buffer[65536];
    ssize_t n = ::read(fd, buffer, sizeof buffer);
    if (n < 0) {
        return errno == EINTR || errno == EAGAIN;
    }
    if (n == 0) {
        return false;
    }
    output.append(buffer, static_cast<std::size_t>(n));
    return true;
}

}  // namespace

Tools::Tools(fs::path workingDirectory, LanguageServer* languageServer)
    : workingDirectory_(std::move(workingDirectory)), languageServer_(languageServer) {}

void Tools::addSpecifications(Json& tools) const {
    Json& read = function(tools, "Read", "Read and return the contents of a file");
    stringProperty(read, "file_path", "Absolute path, or a path relative to the agent's current working directory.");
    required(read, {"file_path"});

    Json& write = function(tools, "Write", "Write content to a file");
    stringProperty(write, "file_path", "Absolute path, or a path relative to the agent's current working directory.");
    stringProperty(write, "content", "The content to write to the file");
    required(write, {"file_path", "content"});

    Json& bash = function(tools, "Bash", "Execute a shell command");
    stringProperty(bash, "command", "The command to execute");
    required(bash, {"command"});

    if (languageServer_ != nullptr) {
        Json& lsp = function(tools, "LSP",
                             "Returns raw language-server results with file URIs and zero-based UTF-16 ranges.");
        Json& properties = lsp["properties"];
        properties["operation"] = {{"type", "string"}, {"enum", Json::array({"goToDefinition", "findReferences"})}};
        stringProperty(lsp, "filePath", "Absolute path, or a path relative to the agent's current working directory.");
        properties["line"] = {{"type", "integer"}, {"minimum", 1}, {"description", "1-based line number of the symbol."}};
        properties["character"] = {
            {"type", "integer"},
            {"minimum", 1},
            {"description", "1-based character offset in UTF-16 code units (same as character count for ASCII)."}};
        required(lsp, {"operation", "filePath", "line", "character"});
    }
}

Json& Tools::function(Json& tools, const std::string& name, const std::string& description) {
    Json tool;
    tool["type"] = "function";
    Json& function = tool["function"];
    function["name"] = name;
    function["description"] = description;
    function["parameters"]["type"] = "object";
    function["parameters"]["properties"] = Json::object();
    tools.push_back(std::move(tool));
    return tools.back()["function"]["parameters"];
}

void Tools::stringProperty(Json& parameters, const std::string& name, const std::string& description) {
    parameters["properties"][name] = {{"type", "string"}, {"description", description}};
}

void Tools::required(Json& parameters, std::initializer_list<const char*> names) {
    Json list = Json::array();
    for (const char* name : names) {
        list.push_back(name);
    }
    parameters["required"] = std::move(list);
}

std::optional<std::string> Tools::run(const std::string& name, const Json& arguments) {
    std::string tool = text::toLowerAscii(name);
    if (tool == "read") {
        return read(path(arguments, "file_path"));
    }
    if (tool == "write") {
        fs::path file = path(arguments, "file_path");
        return write(file, text(arguments, "content"));
    }
    if (tool == "bash") {
        return bash(text(arguments, "command"));
    }
    if (tool == "lsp") {
        if (languageServer_ == nullptr) {
            return "Error: no language server is configured";
        }
        // Read in the order Java evaluates them, so the same missing argument is reported.
        std::string operation = text(arguments, "operation");
        fs::path file = path(arguments, "filePath");
        int line = jsonutil::asInt(jsonutil::path(arguments, "line"), 0);
        int character = jsonutil::asInt(jsonutil::path(arguments, "character"), 0);
        return languageServer_->navigate(operation, file, line, character);
    }
    return std::nullopt;
}

/** The contents exactly as they are, so the model can quote them. */
std::string Tools::read(const fs::path& file) {
    try {
        return files::readUtf8(file);
    } catch (const files::NotFound&) {
        return "Error: file not found: " + file.string();
    }
}

std::string Tools::write(const fs::path& file, const std::string& content) {
    if (file.has_parent_path()) {
        files::createDirectories(file.parent_path());
    }
    files::write(file, content);
    // The file is saved first, so the server is told about what's really on disk.
    if (languageServer_ != nullptr) {
        languageServer_->fileWritten(file, content);
    }
    return "Wrote " + std::to_string(content.size()) + " bytes to " + file.string();
}

/** Runs the command with bash in the working directory. stdout and stderr come back together. */
std::string Tools::bash(const std::string& command) {
    int output[2];
    int launch[2];  // reports a failed exec back to us, then closes on a successful one
    if (::pipe2(output, O_CLOEXEC) != 0) {
        throw std::runtime_error(std::string("pipe: ") + std::strerror(errno));
    }
    if (::pipe2(launch, O_CLOEXEC) != 0) {
        int error = errno;
        closeQuietly(output[0]);
        closeQuietly(output[1]);
        throw std::runtime_error(std::string("pipe: ") + std::strerror(error));
    }
    std::string directory = workingDirectory_.string();

    pid_t pid = ::fork();
    if (pid < 0) {
        int error = errno;
        for (int fd : {output[0], output[1], launch[0], launch[1]}) closeQuietly(fd);
        throw std::runtime_error(std::string("fork: ") + std::strerror(error));
    }
    if (pid == 0) {
        // Child: commands can't wait on our stdin, and both output streams go to one pipe.
        int input = ::open("/dev/null", O_RDONLY);
        if (::chdir(directory.c_str()) != 0 || input < 0 || ::dup2(input, STDIN_FILENO) < 0 ||
            ::dup2(output[1], STDOUT_FILENO) < 0 || ::dup2(output[1], STDERR_FILENO) < 0) {
            int error = errno;
            (void)!::write(launch[1], &error, sizeof error);
            ::_exit(127);
        }
        ::signal(SIGPIPE, SIG_DFL);
        const char* argv[] = {"bash", "-c", command.c_str(), nullptr};
        ::execvp("bash", const_cast<char* const*>(argv));
        int error = errno;
        (void)!::write(launch[1], &error, sizeof error);
        ::_exit(127);
    }

    closeQuietly(output[1]);
    closeQuietly(launch[1]);
    int launchError = 0;
    ssize_t reported;
    do {
        reported = ::read(launch[0], &launchError, sizeof launchError);
    } while (reported < 0 && errno == EINTR);
    closeQuietly(launch[0]);
    if (reported == static_cast<ssize_t>(sizeof launchError)) {
        closeQuietly(output[0]);
        int ignored;
        ::waitpid(pid, &ignored, 0);
        throw std::runtime_error("Cannot run program \"bash\" (in directory \"" + directory + "\"): error=" +
                                 std::to_string(launchError) + ", " + std::strerror(launchError));
    }

    // Keep reading while waiting, so a chatty command can't fill the pipe and stall.
    std::string bytes;
    bool open = true;
    bool exited = false;
    int status = 0;
    auto deadline = std::chrono::steady_clock::now() + kBashTimeout;
    while (!exited) {
        if (::waitpid(pid, &status, WNOHANG) == pid) {
            exited = true;
            break;
        }
        auto now = std::chrono::steady_clock::now();
        if (now >= deadline) {
            break;
        }
        auto left = std::chrono::duration_cast<std::chrono::milliseconds>(deadline - now).count();
        int waitMs = static_cast<int>(left < 20 ? left : 20);
        if (open) {
            open = readSome(output[0], bytes, waitMs);
        } else {
            std::this_thread::sleep_for(std::chrono::milliseconds(waitMs));
        }
    }

    if (!exited) {
        ::kill(pid, SIGKILL);
        while (::waitpid(pid, &status, 0) < 0 && errno == EINTR) {
        }
        // Give the output a second to finish. Java only keeps it if the stream really ended,
        // which it may not if the command left children holding it open.
        auto grace = std::chrono::steady_clock::now() + std::chrono::seconds(1);
        while (open) {
            auto left = std::chrono::duration_cast<std::chrono::milliseconds>(grace - std::chrono::steady_clock::now())
                            .count();
            if (left <= 0) {
                break;
            }
            open = readSome(output[0], bytes, static_cast<int>(left));
        }
        closeQuietly(output[0]);
        return truncate(open ? "" : text::toValidUtf8(bytes)) + "\nError: command timed out after " + std::to_string(kBashTimeoutSeconds) +
               " seconds";
    }

    // The command is done; read the rest of its output.
    while (open) {
        open = readSome(output[0], bytes, -1);
    }
    closeQuietly(output[0]);

    std::string result = truncate(text::toValidUtf8(bytes));
    int exitCode = exitValue(status);
    if (exitCode == 0) {
        return result;
    }
    return result + (result.empty() || result.ends_with("\n") ? "" : "\n") + "Exit code: " + std::to_string(exitCode);
}

fs::path Tools::path(const Json& arguments, const std::string& field) const {
    std::string value = text(arguments, field);
    if (value.find('\0') != std::string::npos) {
        throw std::invalid_argument("Nul character not allowed: " + value);
    }
    std::string normalized = (workingDirectory_ / fs::path(value)).lexically_normal().string();
    while (normalized.size() > 1 && normalized.ends_with("/")) {
        normalized.pop_back();  // Java paths never end with a separator
    }
    return normalized;
}

std::string Tools::text(const Json& arguments, const std::string& field) {
    const Json& value = jsonutil::path(arguments, field);
    if (jsonutil::isMissing(value) || value.is_null()) {
        throw std::invalid_argument("missing required argument: " + field);
    }
    return value.is_string() ? value.get<std::string>() : value.dump();
}
