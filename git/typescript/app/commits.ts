import { GitError, type Repository } from "./repository.ts";

const AUTHOR = "CodeCrafters TypeScript <typescript@codecrafters.io>";

/** Seconds since the epoch and the local UTC offset, like "1700000000 +0530". */
function timestamp(now = new Date()): string {
  const offset = -now.getTimezoneOffset(); // getTimezoneOffset is UTC minus local, in minutes
  const sign = offset < 0 ? "-" : "+";
  const hours = String(Math.floor(Math.abs(offset) / 60)).padStart(2, "0");
  const minutes = String(Math.abs(offset) % 60).padStart(2, "0");
  return `${Math.floor(now.getTime() / 1000)} ${sign}${hours}${minutes}`;
}

/** Commit objects are plain text: headers, a blank line, then the message. */
export function commitTree(repository: Repository, tree: string, parents: string[], message: string): string {
  const when = timestamp();
  let text = `tree ${tree}\n`;
  for (const parent of parents) text += `parent ${parent}\n`;
  text += `author ${AUTHOR} ${when}\ncommitter ${AUTHOR} ${when}\n\n${message}`;
  if (!text.endsWith("\n")) text += "\n"; // git always ends the message with a newline
  return repository.write("commit", Buffer.from(text));
}

/** The tree a commit points to, from its first line: "tree <hash>". */
export function treeOf(repository: Repository, commitHash: string): string {
  const commit = repository.read(commitHash);
  if (commit.type !== "commit") {
    throw new GitError(`${commitHash} is a ${commit.type}, not a commit`);
  }
  const firstLine = commit.content.toString().split("\n", 1)[0] ?? "";
  return firstLine.replace(/^tree /, "").trim();
}
