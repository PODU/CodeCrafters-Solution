/*
 * git clone over the "smart" HTTP protocol (https://git-scm.com/docs/http-protocol):
 *   1. GET  <url>/info/refs?service=git-upload-pack   which branches and tags exist
 *   2. POST <url>/git-upload-pack                      "I want these", and a packfile comes back
 * Then unpack the objects, write the refs, and check out the files.
 */
import * as fs from "node:fs";
import * as path from "node:path";
import { treeOf } from "./commits.ts";
import { type IndexEntry, writeIndex } from "./git-index.ts";
import { unpackInto } from "./packfile.ts";
import { FLUSH, PktLineReader, pktLine } from "./pkt-lines.ts";
import { GitError, Repository } from "./repository.ts";
import { checkout } from "./trees.ts";

const USER_AGENT = "git/2.0 (codecrafters-typescript)";

interface Advertisement {
  refs: Map<string, string>; // name -> hash, in the order the server sent them
  defaultBranch: string;
}

/** Like git: https://github.com/user/project.git clones into "project". */
export function defaultDirectoryFor(url: string): string {
  const name = url.replace(/\/+$/, "");
  return name.slice(name.lastIndexOf("/") + 1).replace(/\.git$/, "");
}

async function request(url: string, init: { method?: string; headers?: Record<string, string>; body?: Uint8Array<ArrayBuffer> } = {}) {
  let response: Response;
  try {
    // fetch follows redirects by default.
    response = await fetch(url, { ...init, headers: { "User-Agent": USER_AGENT, ...init.headers } });
  } catch (e) {
    throw new GitError(`couldn't reach ${url}: ${(e as Error).message}`);
  }
  if (response.status !== 200) {
    throw new GitError(`HTTP ${response.status} from ${url}`);
  }
  return Buffer.from(await response.arrayBuffer());
}

async function discoverRefs(url: string): Promise<Advertisement> {
  const body = await request(`${url}/info/refs?service=git-upload-pack`);

  // The body is pkt-lines: "<sha> <ref>". The first ref line also carries the
  // server's capabilities after a NUL, including which branch HEAD points to.
  const refs = new Map<string, string>();
  let defaultBranch = "main";
  const lines = new PktLineReader(body);
  while (lines.hasMore()) {
    const line = lines.next();
    if (line === null) continue; // flush packets separate the service banner from the refs
    let text = line.toString().trimEnd();
    if (text.startsWith("#")) continue;
    const nul = text.indexOf("\0");
    if (nul >= 0) {
      for (const capability of text.slice(nul + 1).split(" ")) {
        if (capability.startsWith("symref=HEAD:refs/heads/")) {
          defaultBranch = capability.slice("symref=HEAD:refs/heads/".length);
        }
      }
      text = text.slice(0, nul);
    }
    const space = text.indexOf(" ");
    if (space < 0) continue;
    const hash = text.slice(0, space);
    const name = text.slice(space + 1);
    if (!name.endsWith("^{}")) refs.set(name, hash);
  }
  const defaultRef = refs.get(`refs/heads/${defaultBranch}`);
  if (!refs.has("HEAD") && defaultRef !== undefined) refs.set("HEAD", defaultRef);
  return { refs, defaultBranch };
}

/** Asks for the given commits and everything they reference. No side-band, so the pack follows the NAK as-is. */
async function fetchPack(url: string, wants: string[]): Promise<Buffer> {
  // ofs-delta lets the server use the smaller kind of delta. We can read both.
  const body = Buffer.concat([
    ...wants.map((want, i) => pktLine(`want ${want}${i === 0 ? " ofs-delta" : ""}\n`)),
    FLUSH,
    pktLine("done\n"),
  ]);
  const response = await request(`${url}/git-upload-pack`, {
    method: "POST",
    headers: {
      "Content-Type": "application/x-git-upload-pack-request",
      Accept: "application/x-git-upload-pack-result",
    },
    body: new Uint8Array(body),
  });

  // The server says NAK (we have no objects in common), and the raw pack follows.
  const lines = new PktLineReader(response);
  while (lines.hasMore()) {
    const line = lines.next();
    if (line !== null && line.toString("ascii").startsWith("NAK")) return lines.rest();
  }
  throw new GitError("the server's answer has no packfile in it");
}

export async function clone(url: string, directory: string): Promise<void> {
  url = url.replace(/\/+$/, "");
  const { refs, defaultBranch } = await discoverRefs(url);
  const head = refs.get("HEAD");
  if (head === undefined) throw new GitError("the remote repository is empty");

  fs.mkdirSync(directory, { recursive: true });
  const repository = new Repository(directory);
  repository.init(defaultBranch);
  const pack = await fetchPack(url, [...new Set(refs.values())]);
  const count = unpackInto(pack, repository);
  console.error(`Unpacked ${count} objects`);

  // Branches become remote-tracking refs, as in a normal clone. The default
  // branch also gets a local branch, since it's the one we check out.
  for (const [name, hash] of refs) {
    if (name.startsWith("refs/heads/")) {
      repository.writeRef(`refs/remotes/origin/${name.slice("refs/heads/".length)}`, hash);
    } else if (name.startsWith("refs/tags/")) {
      repository.writeRef(name, hash);
    }
  }
  repository.writeRef(`refs/heads/${defaultBranch}`, head);
  fs.writeFileSync(
    path.join(repository.gitDir, "config"),
    "[core]\n\trepositoryformatversion = 0\n\tbare = false\n" +
      `[remote "origin"]\n\turl = ${url}\n\tfetch = +refs/heads/*:refs/remotes/origin/*\n` +
      `[branch "${defaultBranch}"]\n\tremote = origin\n` +
      `\tmerge = refs/heads/${defaultBranch}\n`,
  );

  const checkedOut: IndexEntry[] = [];
  checkout(repository, treeOf(repository, head), directory, Buffer.alloc(0), checkedOut);
  writeIndex(repository, checkedOut);
}
