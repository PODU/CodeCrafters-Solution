import * as fs from "node:fs";
import * as path from "node:path";
import type { IndexEntry } from "./git-index.ts";
import type { Repository } from "./repository.ts";

export const DIRECTORY = "40000";
export const FILE = "100644";
export const EXECUTABLE = "100755";
export const SYMLINK = "120000";
export const SUBMODULE = "160000";

/** One line of a tree. Names stay Buffers: they're bytes, not necessarily UTF-8. */
export interface TreeEntry {
  mode: string;
  name: Buffer;
  hash: string;
}

/** What ls-tree calls the object an entry points to. */
export function typeOf(mode: string): "tree" | "commit" | "blob" {
  if (mode === DIRECTORY) return "tree";
  return mode === SUBMODULE ? "commit" : "blob";
}

/** Entries are "<mode> <name>\0<20 raw hash bytes>", back to back with no separators. */
export function parseTree(content: Buffer): TreeEntry[] {
  const entries: TreeEntry[] = [];
  let position = 0;
  while (position < content.length) {
    const space = content.indexOf(0x20, position);
    const nul = content.indexOf(0x00, space);
    entries.push({
      mode: content.subarray(position, space).toString("ascii"),
      name: content.subarray(space + 1, nul),
      hash: content.subarray(nul + 1, nul + 21).toString("hex"),
    });
    position = nul + 21;
  }
  return entries;
}

function serializeTree(entries: TreeEntry[]): Buffer {
  // Git sorts by name, but compares a directory as if its name ended in "/".
  // So "foo.txt" sorts before the directory "foo", because '.' comes before '/'.
  const sortKey = (e: TreeEntry) => (e.mode === DIRECTORY ? Buffer.concat([e.name, Buffer.from("/")]) : e.name);
  const sorted = [...entries].sort((a, b) => Buffer.compare(sortKey(a), sortKey(b)));
  return Buffer.concat(
    sorted.flatMap((e) => [Buffer.from(`${e.mode} `), e.name, Buffer.from([0]), Buffer.from(e.hash, "hex")]),
  );
}

/**
 * Snapshots a directory as a tree, writing blobs and subtrees as it goes.
 * Returns null for a directory with nothing to store: Git can't record empty directories.
 */
export function writeTree(repository: Repository, directory: string): string | null {
  const entries: TreeEntry[] = [];
  for (const child of fs.readdirSync(directory, { withFileTypes: true })) {
    if (child.name === ".git") continue;
    const full = path.join(directory, child.name);
    const name = Buffer.from(child.name);
    if (child.isSymbolicLink()) {
      entries.push({ mode: SYMLINK, name, hash: repository.write("blob", Buffer.from(fs.readlinkSync(full))) });
    } else if (child.isDirectory()) {
      const subtree = writeTree(repository, full);
      if (subtree !== null) entries.push({ mode: DIRECTORY, name, hash: subtree });
    } else {
      // Windows has no execute bit, and git ignores it there too.
      const executable = process.platform !== "win32" && (fs.statSync(full).mode & 0o100) !== 0;
      entries.push({ mode: executable ? EXECUTABLE : FILE, name, hash: repository.write("blob", fs.readFileSync(full)) });
    }
  }
  if (entries.length === 0) return null;
  return repository.write("tree", serializeTree(entries));
}

/**
 * Recreates a tree's files under a directory, and records each one for the
 * index. Used by clone to check out the work tree.
 */
export function checkout(
  repository: Repository,
  treeHash: string,
  directory: string,
  prefix: Buffer,
  checkedOut: IndexEntry[],
): void {
  fs.mkdirSync(directory, { recursive: true });
  for (const entry of parseTree(repository.read(treeHash).content)) {
    const target = path.join(directory, entry.name.toString());
    const entryPath = Buffer.concat([prefix, entry.name]);
    if (entry.mode === DIRECTORY) {
      checkout(repository, entry.hash, target, Buffer.concat([entryPath, Buffer.from("/")]), checkedOut);
    } else if (entry.mode === SUBMODULE) {
      fs.mkdirSync(target, { recursive: true }); // a submodule: just leave an empty directory
      checkedOut.push({ path: entryPath, mode: entry.mode, hash: entry.hash, size: 0 });
    } else {
      const { content } = repository.read(entry.hash);
      if (entry.mode === SYMLINK) {
        fs.symlinkSync(content.toString(), target);
      } else {
        fs.writeFileSync(target, content, { mode: entry.mode === EXECUTABLE ? 0o755 : 0o644 });
      }
      checkedOut.push({ path: entryPath, mode: entry.mode, hash: entry.hash, size: content.length });
    }
  }
}
