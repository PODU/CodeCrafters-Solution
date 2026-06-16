import * as fs from "node:fs";
import * as path from "node:path";
import { clone, defaultDirectoryFor } from "./clone.ts";
import { commitTree } from "./commits.ts";
import { GitError, type GitObject, hashObject, Repository } from "./repository.ts";
import { parseTree, typeOf, writeTree } from "./trees.ts";

// Lines go out as raw bytes with "\n" endings, whatever the platform.
const out = (data: string | Buffer) => process.stdout.write(data);
const println = (text: string | number) => out(`${text}\n`);

function catFile(repository: Repository, flag: string, hash: string): void {
  const object = repository.read(hash);
  switch (flag) {
    case "-t":
      println(object.type);
      break;
    case "-s":
      println(object.content.length);
      break;
    case "-p":
      if (object.type === "tree") printTree(object, false);
      else out(object.content); // no newline of our own: blob contents come out exactly as stored
      break;
    default:
      throw new GitError(`unknown cat-file option ${flag}`);
  }
}

function printTree(tree: GitObject, namesOnly: boolean): void {
  const lines = parseTree(tree.content).map((entry) => {
    if (namesOnly) return Buffer.concat([entry.name, Buffer.from("\n")]);
    // The stored mode for a directory is 40000, but ls-tree pads it to six digits.
    const prefix = `${entry.mode.padStart(6, "0")} ${typeOf(entry.mode)} ${entry.hash}\t`;
    return Buffer.concat([Buffer.from(prefix), entry.name, Buffer.from("\n")]);
  });
  out(Buffer.concat(lines));
}

/** commit-tree <tree> [-p <parent>]... -m <message> */
function commitTreeCommand(repository: Repository, [tree, ...rest]: string[]): void {
  if (tree === undefined) throw new GitError("commit-tree needs a tree");
  const parents: string[] = [];
  const messages: string[] = [];
  for (let i = 0; i < rest.length; i++) {
    const value = rest[i + 1];
    if ((rest[i] === "-p" || rest[i] === "-m") && value === undefined) throw new GitError(`${rest[i]} needs a value`);
    if (rest[i] === "-p") parents.push(rest[++i]!);
    else if (rest[i] === "-m") messages.push(rest[++i]!);
  }
  // Several -m flags become separate paragraphs, the way git does it.
  println(commitTree(repository, tree, parents, messages.join("\n\n")));
}

async function main(args: string[]): Promise<void> {
  const [command, ...rest] = args;
  if (command === undefined) {
    console.error("usage: ./your_program.sh <command> [<args>]");
    process.exit(1);
  }
  const repository = new Repository(process.cwd());
  const last = rest[rest.length - 1] ?? "";
  switch (command) {
    case "init":
      repository.init("main");
      println("Initialized git directory");
      break;
    case "cat-file":
      catFile(repository, rest[0] ?? "", rest[1] ?? "");
      break;
    case "hash-object": {
      const content = fs.readFileSync(last);
      println(rest[0] === "-w" ? repository.write("blob", content) : hashObject("blob", content));
      break;
    }
    case "ls-tree": {
      const tree = repository.read(last);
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
    case "clone": {
      const url = rest[0];
      if (url === undefined) throw new GitError("clone needs a repository URL");
      await clone(url, path.resolve(rest[1] ?? defaultDirectoryFor(url)));
      break;
    }
    default:
      console.error(`Unknown command: ${command}`);
      process.exit(1);
  }
}

main(process.argv.slice(2)).catch((e: unknown) => {
  const isSystemError = e instanceof Error && "code" in e;
  if (!(e instanceof GitError) && !isSystemError) throw e; // a bug, not a git failure: show the stack
  console.error(`fatal: ${(e as Error).message}`);
  process.exit(128); // what git itself exits with on fatal errors
});
