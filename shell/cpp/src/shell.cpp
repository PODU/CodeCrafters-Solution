#include <algorithm>
#include <cctype>
#include <cerrno>
#include <chrono>
#include <csignal>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <fstream>
#include <sstream>
#include <sys/stat.h>
#include <sys/wait.h>
#include <thread>
#include <unistd.h>

#include "shell.hpp"

namespace {

constexpr auto kStragglerGrace = std::chrono::milliseconds(200);
constexpr std::string_view kBuiltins[] = {"cd", "complete", "declare", "echo", "exit", "history", "jobs", "pwd", "type"};

std::string trim(const std::string& text) {
    auto start = text.find_first_not_of(" \t\n\r\f\v");
    if (start == std::string::npos) return "";
    auto end = text.find_last_not_of(" \t\n\r\f\v");
    return text.substr(start, end - start + 1);
}

pid_t wait_for(pid_t pid, int options) {
    pid_t result;
    do {
        result = waitpid(pid, nullptr, options);
    } while (result < 0 && errno == EINTR);
    return result;
}

std::vector<std::string> path_directories() {
    std::vector<std::string> dirs;
    const char* path = std::getenv("PATH");
    if (!path) return dirs;
    std::stringstream stream(path);
    std::string dir;
    while (std::getline(stream, dir, ':')) {
        if (!dir.empty()) dirs.push_back(dir);
    }
    return dirs;
}

std::string escape_for_double_quotes(const std::string& value) {
    std::string escaped;
    for (char c : value) {
        if (c == '\\' || c == '"' || c == '$' || c == '`') escaped += '\\';
        escaped += c;
    }
    return escaped;
}

std::string pad(std::string text, std::size_t width) {
    if (text.size() < width) text.append(width - text.size(), ' ');
    return text;
}

// Where a command's output goes. Empty means "wherever the pipeline sends it".
struct Targets {
    std::string stdout_path;
    std::string stderr_path;
    bool ok = true;  // false if a target couldn't be opened, which skips the command
};

int open_for_append(const std::string& path) { return open(path.c_str(), O_WRONLY | O_APPEND); }

}  // namespace

void write_fd(int fd, std::string_view text) {
    while (!text.empty()) {
        ssize_t written = write(fd, text.data(), text.size());
        if (written < 0) {
            if (errno == EINTR) continue;
            return;  // the reader has gone away
        }
        text.remove_prefix(static_cast<std::size_t>(written));
    }
}

bool is_executable_file(const std::string& path) {
    struct stat st {};
    return stat(path.c_str(), &st) == 0 && S_ISREG(st.st_mode) && access(path.c_str(), X_OK) == 0;
}

bool is_directory(const std::string& path) {
    struct stat st {};
    return stat(path.c_str(), &st) == 0 && S_ISDIR(st.st_mode);
}

std::string History::format(std::size_t limit) const {
    std::string text;
    std::size_t start = entries.size() > limit ? entries.size() - limit : 0;
    for (std::size_t i = start; i < entries.size(); i++) {
        std::string number = std::to_string(i + 1);
        text += std::string(number.size() < 5 ? 5 - number.size() : 0, ' ') + number + "  " + entries[i] + "\n";
    }
    return text;
}

bool History::read_from(const std::string& path) {
    std::ifstream file(path);
    if (!file) return false;
    std::string line;
    while (std::getline(file, line)) {
        if (!line.empty() && line.back() == '\r') line.pop_back();
        if (!trim(line).empty()) entries.push_back(line);
    }
    return true;
}

bool History::write_to(const std::string& path) {
    std::ofstream file(path, std::ios::trunc);
    if (!file) return false;
    for (const auto& entry : entries) file << entry << '\n';
    saved_ = entries.size();
    return static_cast<bool>(file);
}

bool History::append_unsaved_to(const std::string& path) {
    std::ofstream file(path, std::ios::app);
    if (!file) return false;
    for (std::size_t i = saved_; i < entries.size(); i++) file << entries[i] << '\n';
    saved_ = entries.size();
    return static_cast<bool>(file);
}

// A missing HISTFILE just means starting with no history.
void History::load_at_startup(const std::string& path) {
    read_from(path);
    saved_ = entries.size();
}

void History::clear() {
    entries.clear();
    saved_ = 0;
}

bool Pipeline::reap_if_done(std::size_t i) {
    if (!reaped[i]) {
        pid_t result = wait_for(pids[i], WNOHANG);
        if (result == pids[i] || (result < 0 && errno == ECHILD)) reaped[i] = true;
    }
    return reaped[i];
}

bool Pipeline::finished() {
    for (std::size_t i = 0; i < pids.size(); i++) {
        if (pids[i] == last) return reap_if_done(i);
    }
    return true;
}

void Pipeline::stop_stragglers() {
    for (std::size_t i = 0; i < pids.size(); i++) {
        if (!reap_if_done(i)) {
            kill(pids[i], SIGTERM);
            wait_for(pids[i], 0);
            reaped[i] = true;
        }
    }
}

void Pipeline::wait() {
    for (std::size_t i = 0; i < pids.size(); i++) {
        if (pids[i] == last && !reaped[i]) {
            wait_for(last, 0);
            reaped[i] = true;
        }
    }
    // `tail -f f | head -n 5` would hang if we waited for tail, which only notices that
    // head is gone on its next write. So the rest get a moment, then they're stopped.
    auto deadline = std::chrono::steady_clock::now() + kStragglerGrace;
    while (std::chrono::steady_clock::now() < deadline) {
        bool all_done = true;
        for (std::size_t i = 0; i < pids.size(); i++) all_done = reap_if_done(i) && all_done;
        if (all_done) break;
        std::this_thread::sleep_for(std::chrono::milliseconds(2));
    }
    stop_stragglers();
}

Shell::Shell() {
    char* current = getcwd(nullptr, 0);
    cwd = current ? current : "/";
    std::free(current);
}

// Shell variables win, then the environment.
std::optional<std::string> Shell::variable(const std::string& name) const {
    if (auto it = variables.find(name); it != variables.end() && it->second) return it->second;
    if (const char* value = std::getenv(name.c_str())) return std::string(value);
    return std::nullopt;
}

// An absolute, lexically normalised path. Symlinks are left alone, so pwd shows the
// path the user went through.
std::string Shell::resolve(const std::string& path) const {
    std::string joined = path.starts_with('/') ? path : cwd + "/" + path;
    std::vector<std::string> parts;
    std::stringstream stream(joined);
    std::string part;
    while (std::getline(stream, part, '/')) {
        if (part.empty() || part == ".") continue;
        if (part == "..") {
            if (!parts.empty()) parts.pop_back();
        } else {
            parts.push_back(part);
        }
    }
    std::string result;
    for (const auto& p : parts) result += "/" + p;
    return result.empty() ? "/" : result;
}

bool Shell::is_builtin(std::string_view name) {
    return std::find(std::begin(kBuiltins), std::end(kBuiltins), name) != std::end(kBuiltins);
}

// Where running name would land: a PATH search, unless it contains a slash.
std::optional<std::string> Shell::locate(const std::string& name) const {
    if (name.find('/') != std::string::npos) {
        std::string path = resolve(name);
        return is_executable_file(path) ? std::optional(path) : std::nullopt;
    }
    for (const auto& dir : path_directories()) {
        std::string candidate = dir + "/" + name;
        if (is_executable_file(candidate)) return candidate;
    }
    return std::nullopt;
}

void Shell::run_builtin(const std::vector<std::string>& argv, int out, int err) {
    const std::string& name = argv[0];
    std::vector<std::string> args(argv.begin() + 1, argv.end());

    if (name == "echo") {
        std::string line;
        for (std::size_t i = 0; i < args.size(); i++) line += (i ? " " : "") + args[i];
        write_fd(out, line + "\n");
    } else if (name == "exit") {
        exit_requested = true;
        exit_status = 0;
        if (!args.empty()) {
            char* end = nullptr;
            long status = std::strtol(args[0].c_str(), &end, 10);
            exit_status = !args[0].empty() && *end == '\0' ? static_cast<int>(status) : 2;
        }
    } else if (name == "pwd") {
        write_fd(out, cwd + "\n");
    } else if (name == "cd") {
        auto target = args.empty() ? variable("HOME") : std::optional(args[0]);
        if (!target) return write_fd(err, "cd: HOME not set\n");
        std::string directory = resolve(*target);
        if (is_directory(directory) && chdir(directory.c_str()) == 0) {
            cwd = directory;
        } else if (access(directory.c_str(), F_OK) == 0) {
            write_fd(err, "cd: " + *target + ": Not a directory\n");
        } else {
            write_fd(err, "cd: " + *target + ": No such file or directory\n");
        }
    } else if (name == "type") {
        for (const auto& arg : args) {
            if (is_builtin(arg)) {
                write_fd(out, arg + " is a shell builtin\n");
            } else if (auto location = locate(arg)) {
                write_fd(out, arg + " is " + *location + "\n");
            } else {
                write_fd(err, arg + ": not found\n");
            }
        }
    } else if (name == "history") {
        if (args.empty()) return write_fd(out, history.format(history.entries.size()));
        const std::string& option = args[0];
        if (option == "-r" || option == "-w" || option == "-a") {
            const char* histfile = std::getenv("HISTFILE");
            std::optional<std::string> file = args.size() > 1 ? std::optional(args[1])
                                              : histfile ? std::optional<std::string>(histfile)
                                                         : std::nullopt;
            if (!file) return write_fd(err, "history: " + option + ": needs a file name\n");
            std::string path = resolve(*file);
            bool ok = option == "-r" ? history.read_from(path) : option == "-w" ? history.write_to(path) : history.append_unsaved_to(path);
            if (!ok) write_fd(err, "history: " + *file + ": " + std::strerror(errno) + "\n");
        } else if (option == "-c") {
            history.clear();
        } else if (!option.empty() && std::all_of(option.begin(), option.end(), ::isdigit)) {
            write_fd(out, history.format(std::stoul(option)));
        } else {
            write_fd(err, "history: " + option + ": numeric argument required\n");
        }
    } else if (name == "jobs") {
        report_jobs(out, true);
    } else if (name == "complete") {
        std::string option = args.empty() ? "-p" : args[0];
        std::vector<std::string> names(args.empty() ? args.end() : args.begin() + 1, args.end());
        if (option == "-C") {
            if (names.size() < 2) return write_fd(err, "complete: usage: complete -C script name [name ...]\n");
            for (std::size_t i = 1; i < names.size(); i++) completion_scripts[names[i]] = names[0];
        } else if (option == "-r") {
            if (names.empty()) completion_scripts.clear();
            for (const auto& n : names) completion_scripts.erase(n);
        } else if (option == "-p") {
            if (names.empty()) {
                for (const auto& [n, script] : completion_scripts) names.push_back(n);  // a std::map, so sorted
            }
            for (const auto& n : names) {
                if (auto it = completion_scripts.find(n); it != completion_scripts.end()) {
                    write_fd(out, "complete -C '" + it->second + "' " + n + "\n");
                } else {
                    write_fd(err, "complete: " + n + ": no completion specification\n");
                }
            }
        } else {
            write_fd(err, "complete: " + option + ": invalid option\n");
        }
    } else if (name == "declare") {
        auto describe = [&](const std::string& n) {
            if (auto it = variables.find(n); it != variables.end()) {
                write_fd(out, "declare -- " + n + (it->second ? "=\"" + escape_for_double_quotes(*it->second) + "\"" : "") + "\n");
            } else if (const char* value = std::getenv(n.c_str())) {
                write_fd(out, "declare -x " + n + "=\"" + escape_for_double_quotes(value) + "\"\n");
            } else {
                write_fd(err, "declare: " + n + ": not found\n");
            }
        };
        if (args.empty() || (args.size() == 1 && args[0] == "-p")) {
            for (const auto& [n, value] : variables) describe(n);  // a std::map, so sorted
        } else if (args[0] == "-p") {
            for (std::size_t i = 1; i < args.size(); i++) describe(args[i]);
        } else {
            for (const auto& assignment : args) {
                auto equals = assignment.find('=');
                std::string n = assignment.substr(0, equals);
                if (!is_valid_name(n)) {
                    write_fd(err, "declare: `" + assignment + "': not a valid identifier\n");
                } else if (equals != std::string::npos) {
                    variables[n] = assignment.substr(equals + 1);
                } else {
                    variables.try_emplace(n, std::nullopt);  // declared, but with no value yet
                }
            }
        }
    }
}

// Prints finished jobs, and running ones too for the jobs builtin, then forgets the finished.
void Shell::report_jobs(int out, bool include_running) {
    std::vector<Job> remaining;
    for (std::size_t i = 0; i < jobs.size(); i++) {
        Job& job = jobs[i];
        std::size_t from_newest = jobs.size() - 1 - i;
        char marker = from_newest == 0 ? '+' : from_newest == 1 ? '-' : ' ';
        std::string prefix = "[" + std::to_string(job.number) + "]" + marker + "  ";
        if (job.pipeline.finished()) {
            write_fd(out, prefix + pad("Done", 24) + job.command + "\n");
            job.pipeline.stop_stragglers();
        } else {
            if (include_running) write_fd(out, prefix + pad("Running", 24) + job.command + " &\n");
            remaining.push_back(std::move(job));
        }
    }
    jobs = std::move(remaining);
}

namespace {

// Creates or truncates every target up front, like a shell does before running anything.
// After that every writer appends, so `cmd > f 2> f` doesn't overwrite itself.
Targets open_redirections(const Shell& shell, const Command& command) {
    Targets targets;
    for (const auto& r : command.redirections) {
        std::string path = shell.resolve(r.target);
        int fd = is_directory(path) ? -1 : open(path.c_str(), O_WRONLY | O_CREAT | (r.append ? O_APPEND : O_TRUNC), 0644);
        if (fd < 0) {
            std::string reason = is_directory(path)                       ? "Is a directory"
                                 : errno == ENOENT || errno == ENOTDIR    ? "No such file or directory"
                                 : errno == EACCES                        ? "Permission denied"
                                                                          : std::strerror(errno);
            write_fd(STDERR_FILENO, r.target + ": " + reason + "\n");
            targets.ok = false;
            return targets;
        }
        close(fd);
        (r.fd == 2 ? targets.stderr_path : targets.stdout_path) = path;
    }
    return targets;
}

std::vector<char*> c_argv(const std::vector<std::string>& argv) {
    std::vector<char*> result;
    for (const auto& arg : argv) result.push_back(const_cast<char*>(arg.c_str()));
    result.push_back(nullptr);
    return result;
}

}  // namespace

Pipeline Shell::start(const ParsedLine& parsed) {
    std::size_t count = parsed.commands.size();
    std::vector<Targets> targets;
    for (const auto& command : parsed.commands) targets.push_back(open_redirections(*this, command));

    auto program_for = [&](std::size_t i) -> std::optional<std::string> {
        const Command& command = parsed.commands[i];
        if (!targets[i].ok || command.argv.empty() || is_builtin(command.argv[0])) return std::nullopt;
        return locate(command.argv[0]);
    };

    Pipeline pipeline;
    // A lone foreground builtin (or unknown command) runs right here, so cd and exit work.
    if (count == 1 && !parsed.background && !program_for(0)) {
        const Command& command = parsed.commands[0];
        if (!targets[0].ok || command.argv.empty()) return pipeline;
        int out = targets[0].stdout_path.empty() ? STDOUT_FILENO : open_for_append(targets[0].stdout_path);
        int err = targets[0].stderr_path.empty() ? STDERR_FILENO : open_for_append(targets[0].stderr_path);
        if (out >= 0 && err >= 0) {
            if (is_builtin(command.argv[0])) {
                run_builtin(command.argv, out, err);
            } else {
                write_fd(err, command.argv[0] + ": command not found\n");
            }
        }
        if (out > STDERR_FILENO) close(out);
        if (err > STDERR_FILENO) close(err);
        return pipeline;
    }

    int previous = -1;  // the reading end of the pipe from the command before
    for (std::size_t i = 0; i < count; i++) {
        const Command& command = parsed.commands[i];
        int fds[2] = {-1, -1};
        if (i + 1 < count && pipe(fds) != 0) write_fd(STDERR_FILENO, std::string("shell: pipe: ") + std::strerror(errno) + "\n");
        auto program = program_for(i);
        auto argv = c_argv(command.argv);  // built before fork, so the child needn't allocate

        pid_t pid = fork();
        if (pid == 0) {
            std::signal(SIGINT, SIG_DFL);
            if (previous >= 0) {
                dup2(previous, STDIN_FILENO);
                close(previous);
            } else if (i == 0 && parsed.background) {
                int null = open("/dev/null", O_RDONLY);
                if (null >= 0) {
                    dup2(null, STDIN_FILENO);
                    close(null);
                }
            }
            if (fds[1] >= 0) dup2(fds[1], STDOUT_FILENO);
            if (fds[0] >= 0) close(fds[0]);
            if (fds[1] >= 0) close(fds[1]);
            if (!targets[i].ok) _exit(1);
            const std::string* paths[] = {&targets[i].stdout_path, &targets[i].stderr_path};
            for (int fd = 1; fd <= 2; fd++) {
                if (paths[fd - 1]->empty()) continue;
                int file = open_for_append(*paths[fd - 1]);
                if (file < 0) _exit(1);
                dup2(file, fd);
                close(file);
            }
            if (command.argv.empty()) _exit(0);
            const std::string& name = command.argv[0];
            if (program) {
                // argv[0] stays as typed, so the program sees its own short name.
                execv(program->c_str(), argv.data());
                write_fd(STDERR_FILENO, name + ": " + std::strerror(errno) + "\n");
                _exit(126);
            }
            if (!is_builtin(name)) {
                write_fd(STDERR_FILENO, name + ": command not found\n");
                _exit(127);
            }
            // In a pipeline each part is really a subshell, so cd and exit can't affect us.
            if (name != "cd" && name != "exit") run_builtin(command.argv, STDOUT_FILENO, STDERR_FILENO);
            _exit(0);
        }
        if (pid < 0) {
            write_fd(STDERR_FILENO, std::string("shell: fork: ") + std::strerror(errno) + "\n");
        } else {
            pipeline.pids.push_back(pid);
            pipeline.reaped.push_back(false);
            if (i + 1 == count) pipeline.last = pid;
        }
        // Only the children keep these. A builtin child that never reads its stdin closes
        // the pipe on exit, so the writer gets SIGPIPE (`ls | type exit`).
        if (previous >= 0) close(previous);
        if (fds[1] >= 0) close(fds[1]);
        previous = fds[0];
    }
    if (previous >= 0) close(previous);
    return pipeline;
}

void Shell::execute(const std::string& line) {
    ParsedLine parsed;
    try {
        parsed = parse_line(line, *this);
    } catch (const SyntaxError& e) {
        write_fd(STDERR_FILENO, "syntax error near unexpected token `" + e.token + "'\n");
        return;
    }
    if (parsed.commands.empty()) return;

    Pipeline pipeline = start(parsed);
    if (parsed.background) {
        std::string command = trim(line);
        if (!command.empty() && command.back() == '&') command.pop_back();
        command = trim(command);
        pid_t pid = pipeline.last ? pipeline.last : getpid();
        int number = jobs.empty() ? 1 : jobs.back().number + 1;  // numbers free up as jobs finish
        jobs.push_back(Job{number, std::move(pipeline), command});
        write_fd(STDOUT_FILENO, "[" + std::to_string(number) + "] " + std::to_string(pid) + "\n");
    } else {
        pipeline.wait();
    }
}

int Shell::run() {
    const char* history_file = std::getenv("HISTFILE");
    if (history_file) history.load_at_startup(resolve(history_file));

    LineEditor editor;
    while (!exit_requested) {
        report_jobs(STDOUT_FILENO, false);
        auto line = editor.read_line(*this, "$ ");
        if (!line) break;
        if (trim(*line).empty()) continue;
        history.entries.push_back(*line);
        execute(*line);
    }

    if (history_file) history.append_unsaved_to(resolve(history_file));
    return exit_status;
}

namespace {
void ignore_interrupt(int) {}
}  // namespace

int main() {
    // Ctrl-C goes to the whole foreground process group. It should stop the running
    // command and leave the shell alone. A handler, unlike SIG_IGN, resets on exec.
    struct sigaction action {};
    action.sa_handler = ignore_interrupt;
    sigemptyset(&action.sa_mask);
    sigaction(SIGINT, &action, nullptr);

    Shell shell;
    return shell.run();
}
