const fs = require("fs");
const path = require("path");
const { GitError, Repository, hashObject } = require("./repository");
const { parseTree, writeTree, typeOf } = require("./trees");
const { commitTree } = require("./commits");
const { clone, defaultDirectoryFor } = require("./clone");

// Lines go out as raw bytes with "\n" endings, whatever the platform.
const out = (data) => process.stdout.write(data);
const println = (text) => out(`${text}\n`);

function catFile(repository, flag, hash) {
  const object = repository.read(hash);
  switch (flag) {
    case "-t":
      return println(object.type);
    case "-s":
      return println(object.content.length);
    case "-p":
      if (object.type === "tree") return printTree(object, false);
      // No newline of our own: blob contents come out exactly as stored.
      return out(object.content);
    default:
      throw new GitError(`unknown cat-file option ${flag}`);
  }
}

function printTree(tree, namesOnly) {
  const lines = parseTree(tree.content).map((entry) => {
    if (namesOnly) return Buffer.concat([entry.name, Buffer.from("\n")]);
    // The stored mode for a directory is 40000, but ls-tree pads it to six digits.
    const prefix = `${entry.mode.padStart(6, "0")} ${typeOf(entry.mode)} ${entry.hash}\t`;
    return Buffer.concat([Buffer.from(prefix), entry.name, Buffer.from("\n")]);
  });
  out(Buffer.concat(lines));
}

/** commit-tree <tree> [-p <parent>]... -m <message> */
function commitTreeCommand(repository, args) {
  const [tree, ...rest] = args;
  const parents = [];
  const messages = [];
  for (let i = 0; i < rest.length; i++) {
    if (rest[i] === "-p") parents.push(rest[++i]);
    else if (rest[i] === "-m") messages.push(rest[++i]);
  }
  // Several -m flags become separate paragraphs, the way git does it.
  println(commitTree(repository, tree, parents, messages.join("\n\n")));
}

async function main(args) {
  if (args.length === 0) {
    console.error("usage: ./your_program.sh <command> [<args>]");
    process.exit(1);
  }
  const repository = new Repository(process.cwd());
  const [command, ...rest] = args;
  switch (command) {
    case "init":
      repository.init("main");
      println("Initialized git directory");
      break;
    case "cat-file":
      catFile(repository, rest[0], rest[1]);
      break;
    case "hash-object": {
      const content = fs.readFileSync(rest[rest.length - 1]);
      println(rest[0] === "-w" ? repository.write("blob", content) : hashObject("blob", content));
      break;
    }
    case "ls-tree": {
      const tree = repository.read(rest[rest.length - 1]);
      if (tree.type !== "tree") throw new GitError("not a tree object");
      printTree(tree, rest[0] === "--name-only");
      break;
    }
    case "write-tree":
      // An empty work tree still has a tree: the empty one, as in git.
      println(writeTree(repository, repository.workTree) ?? repository.write("tree", Buffer.alloc(0)));
      break;
    case "commit-tree":
      commitTreeCommand(repository, rest);
      break;
    case "clone":
      await clone(rest[0], path.resolve(rest[1] ?? defaultDirectoryFor(rest[0])));
      break;
    default:
      console.error(`Unknown command: ${command}`);
      process.exit(1);
  }
}

main(process.argv.slice(2)).catch((e) => {
  if (!(e instanceof GitError) && !e.code) throw e; // a bug, not a git failure: show the stack
  console.error(`fatal: ${e.message}`);
  process.exit(128); // what git itself exits with on fatal errors
});
