#include <cstdio>
#include <fstream>
#include <sstream>
#include <string>
#include <vector>
#ifdef _WIN32
#include <fcntl.h>
#include <io.h>
#else
#include <pthread.h>
#endif
#include "ast_printer.hpp"
#include "interpreter.hpp"
#include "numbers.hpp"
#include "parser.hpp"
#include "reporter.hpp"
#include "resolver.hpp"
#include "scanner.hpp"

namespace {

// Same exit codes as the book's jlox, which got them from sysexits.h.
const int SYNTAX_ERROR = 65;
const int RUNTIME_ERROR = 70;

int tokenize(const std::string& source, std::string& out) {
    Reporter reporter;
    std::vector<Token> tokens = Scanner(source, reporter).scanTokens();
    for (std::size_t i = 0; i < tokens.size(); i++) {
        const Token& token = tokens[i];
        out += tokenTypeName(token.type);
        out += ' ';
        out += token.lexeme;
        out += ' ';
        if (token.literal.isNumber()) {
            out += numbers::literal(token.literal.asNumber());
        } else if (token.literal.isString()) {
            out += token.literal.asString();
        } else {
            out += "null";
        }
        out += '\n';
    }
    return reporter.hadError ? SYNTAX_ERROR : 0;
}

int parse(const std::string& source, std::string& out) {
    Reporter reporter;
    std::vector<Token> tokens = Scanner(source, reporter).scanTokens();
    ExprPtr expression = Parser(tokens, reporter).parseExpression();
    if (reporter.hadError) return SYNTAX_ERROR;
    out += printAst(*expression) + "\n";
    return 0;
}

int evaluate(const std::string& source, std::string& out) {
    Reporter reporter;
    std::vector<Token> tokens = Scanner(source, reporter).scanTokens();
    ExprPtr expression = Parser(tokens, reporter).parseExpression();
    if (reporter.hadError) return SYNTAX_ERROR;
    std::string printed;
    try {
        Value value = Interpreter(printed).evaluate(*expression);
        out += (value.isNumber() ? numbers::compact(value.asNumber()) : value.toString()) + "\n";
        return 0;
    } catch (const RuntimeError& error) {
        reporter.runtimeError(error);
        return RUNTIME_ERROR;
    }
}

int run(const std::string& source, std::string& out) {
    Reporter reporter;
    std::vector<Token> tokens = Scanner(source, reporter).scanTokens();
    std::vector<StmtPtr> program = Parser(tokens, reporter).parseProgram();
    if (reporter.hadError) return SYNTAX_ERROR;

    Interpreter interpreter(out);
    Resolver(interpreter, reporter).resolve(program);
    if (reporter.hadError) return SYNTAX_ERROR;

    try {
        interpreter.execute(program);
        return 0;
    } catch (const RuntimeError& error) {
        reporter.runtimeError(error);
        return RUNTIME_ERROR;
    }
}

// Runs one command on the source. Printed output is appended to `out`.
int runCommand(const std::string& command, const std::string& source, std::string& out) {
    if (command == "tokenize") return tokenize(source, out);
    if (command == "parse") return parse(source, out);
    if (command == "evaluate") return evaluate(source, out);
    if (command == "run") return run(source, out);
    writeErr("Unknown command: " + command + "\n");
    return 1;
}

// The tree-walker nests native frames for every Lox call, block and subexpression, so a default 8 MB stack can
// run out before the interpreter's call-depth limit is reached. The work runs on a thread with a bigger stack.
const std::size_t STACK_SIZE = std::size_t(256) << 20;

struct Job {
    const std::string& command;
    const std::string& source;
    std::string& out;
    int exitCode;
};

void* runJob(void* arg) {
    Job& job = *static_cast<Job*>(arg);
    job.exitCode = runCommand(job.command, job.source, job.out);
    return nullptr;
}

int runWithBigStack(Job& job) {
#ifndef _WIN32
    pthread_attr_t attributes;
    if (pthread_attr_init(&attributes) == 0) {
        pthread_t thread;
        bool started = pthread_attr_setstacksize(&attributes, STACK_SIZE) == 0 &&
                       pthread_create(&thread, &attributes, runJob, &job) == 0;
        pthread_attr_destroy(&attributes);
        if (started) {
            pthread_join(thread, nullptr);
            return job.exitCode;
        }
    }
#endif
    runJob(&job); // no thread to be had: use this one's stack
    return job.exitCode;
}

bool readFile(const char* path, std::string& contents) {
    std::ifstream file(path, std::ios::in | std::ios::binary);
    if (!file.is_open()) return false;
    std::ostringstream buffer;
    buffer << file.rdbuf();
    contents = buffer.str();
    return true;
}

} // namespace

int main(int argc, char* argv[]) {
#ifdef _WIN32
    // Binary mode on stdout (fd 1) and stderr (fd 2), so "\n" isn't turned into "\r\n".
    _setmode(1, _O_BINARY);
    _setmode(2, _O_BINARY);
#endif
    if (argc < 3) {
        writeErr("Usage: ./your_program.sh tokenize|parse|evaluate|run <filename>\n");
        return 1;
    }

    std::string source;
    if (!readFile(argv[2], source)) {
        writeErr(std::string("Error reading file: ") + argv[2] + "\n");
        return 1;
    }

    // Output is buffered and written once at the end, after any error has been printed.
    std::string out;
    const std::string command = argv[1];
    Job job = {command, source, out, 0};
    int exitCode = runWithBigStack(job);

    std::fwrite(out.data(), 1, out.size(), stdout);
    std::fflush(stdout);
    return exitCode;
}
