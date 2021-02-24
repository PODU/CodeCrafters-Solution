#include <cstdlib>
#include <exception>
#include <filesystem>
#include <iostream>
#include <stdexcept>
#include <string>
#include <vector>

#include "clone.hpp"
#include "commits.hpp"
#include "repository.hpp"
#include "trees.hpp"

namespace fs = std::filesystem;
using git::GitObject;
using git::Repository;

namespace {

const std::string& arg(const std::vector<std::string>& args, std::size_t index) {
    if (index >= args.size()) {
        throw std::runtime_error("missing argument for " + args[0]);
    }
    return args[index];
}

void print_tree(const GitObject& tree, bool names_only) {
    for (const git::trees::Entry& entry : git::trees::parse(tree.content)) {
        if (names_only) {
            std::cout << entry.name << '\n';
        } else {
            // The stored mode for a directory is 40000, but ls-tree pads it to six digits.
            const std::string mode = std::string(entry.mode.size() < 6 ? 6 - entry.mode.size() : 0, '0') + entry.mode;
            const char* type = entry.is_tree() ? "tree" : entry.mode == git::trees::kSubmodule ? "commit" : "blob";
            std::cout << mode << ' ' << type << ' ' << entry.hash << '\t' << entry.name << '\n';
        }
    }
}

void cat_file(const Repository& repository, const std::string& flag, const std::string& hash) {
    const GitObject object = repository.read(hash);
    if (flag == "-t") {
        std::cout << object.type << '\n';
    } else if (flag == "-s") {
        std::cout << object.content.size() << '\n';
    } else if (flag == "-p") {
        if (object.type == "tree") {
            print_tree(object, false);
        } else {
            // No newline of our own: blob contents come out exactly as stored.
            std::cout.write(object.content.data(), static_cast<std::streamsize>(object.content.size()));
        }
    } else {
        throw std::runtime_error("unknown cat-file option " + flag);
    }
}

void hash_object(const Repository& repository, const std::vector<std::string>& args) {
    const bool write = arg(args, 1) == "-w";
    const std::string content = git::read_file(args.back());
    std::cout << (write ? repository.write("blob", content) : git::hash_object("blob", content)) << '\n';
}

void ls_tree(const Repository& repository, const std::vector<std::string>& args) {
    const bool names_only = arg(args, 1) == "--name-only";
    const GitObject tree = repository.read(args.back());
    if (tree.type != "tree") {
        throw std::runtime_error("not a tree object");
    }
    print_tree(tree, names_only);
}

// commit-tree <tree> [-p <parent>]... -m <message>
void commit_tree(const Repository& repository, const std::vector<std::string>& args) {
    const std::string& tree = arg(args, 1);
    std::vector<std::string> parents;
    std::string message;
    for (std::size_t i = 2; i < args.size(); i++) {
        if (args[i] == "-p") {
            parents.push_back(arg(args, ++i));
        } else if (args[i] == "-m") {
            // Several -m flags become separate paragraphs, the way git does it.
            if (!message.empty()) {
                message += "\n\n";
            }
            message += arg(args, ++i);
        }
    }
    std::cout << git::commits::commit(repository, tree, parents, message) << '\n';
}

// Like git: https://github.com/user/project.git clones into "project".
std::string default_directory_for(std::string url) {
    while (!url.empty() && url.back() == '/') {
        url.pop_back();
    }
    std::string name = url.substr(url.find_last_of('/') + 1);  // npos + 1 == 0
    if (name.size() > 4 && name.compare(name.size() - 4, 4, ".git") == 0) {
        name.resize(name.size() - 4);
    }
    return name;
}

}  // namespace

int main(int argc, char* argv[]) {
    std::cout << std::unitbuf;
    std::cerr << std::unitbuf;

    const std::vector<std::string> args(argv + 1, argv + argc);
    if (args.empty()) {
        std::cerr << "usage: ./your_program.sh <command> [<args>]\n";
        return 1;
    }

    try {
        const fs::path work_tree = fs::current_path();
        const Repository repository(work_tree);
        const std::string& command = args[0];
        if (command == "init") {
            repository.init("main");
            std::cout << "Initialized git directory\n";
        } else if (command == "cat-file") {
            cat_file(repository, arg(args, 1), arg(args, 2));
        } else if (command == "hash-object") {
            hash_object(repository, args);
        } else if (command == "ls-tree") {
            ls_tree(repository, args);
        } else if (command == "write-tree") {
            // An empty directory still has a hash: the empty tree's.
            const auto tree = git::trees::write_tree(repository, work_tree);
            std::cout << (tree ? *tree : repository.write("tree", "")) << '\n';
        } else if (command == "commit-tree") {
            commit_tree(repository, args);
        } else if (command == "clone") {
            const std::string& url = arg(args, 1);
            const fs::path target = fs::absolute(args.size() > 2 ? args[2] : default_directory_for(url));
            fs::create_directories(target);
            git::clone(url, target);
        } else {
            std::cerr << "Unknown command: " << command << '\n';
            return 1;
        }
    } catch (const std::exception& error) {
        std::cerr << "fatal: " << error.what() << '\n';
        return 128;  // what git itself exits with on fatal errors
    }
    return 0;
}
