"""git clone over the "smart" HTTP protocol (https://git-scm.com/docs/http-protocol):

  1. GET  <url>/info/refs?service=git-upload-pack   which branches and tags exist
  2. POST <url>/git-upload-pack                      "I want these", and a packfile comes back

Then unpack the objects, write the refs, and check out the files.
"""

import sys
import urllib.error
import urllib.request
from pathlib import Path

from . import commits, trees
from .index import IndexEntry, write_index
from .packfile import Packfile
from .pkt_lines import FLUSH, PktLineReader, pkt_line
from .repository import GitError, Repository

USER_AGENT = "git/2.0 (codecrafters-python)"


def default_directory_for(url: str) -> str:
    """Like git: https://github.com/user/project.git clones into "project"."""
    name = url.rstrip("/").rsplit("/", 1)[-1]
    return name.removesuffix(".git")


def clone(url: str, directory: Path) -> None:
    url = url.rstrip("/")
    refs, default_branch = _discover_refs(url)
    if not refs:
        raise GitError("the remote repository is empty")

    directory.mkdir(parents=True, exist_ok=True)
    repository = Repository(directory)
    repository.init(default_branch)
    pack = _fetch_pack(url, list(dict.fromkeys(refs.values())))
    count = Packfile(pack).unpack_into(repository)
    print(f"Unpacked {count} objects", file=sys.stderr)

    # Branches become remote-tracking refs, as in a normal clone. The default
    # branch also gets a local branch, since it's the one we check out.
    for name, sha in refs.items():
        if name.startswith("refs/heads/"):
            repository.write_ref("refs/remotes/origin/" + name.removeprefix("refs/heads/"), sha)
        elif name.startswith("refs/tags/"):
            repository.write_ref(name, sha)
    head = refs["HEAD"]
    repository.write_ref(f"refs/heads/{default_branch}", head)
    (repository.git_dir / "config").write_bytes(
        (
            "[core]\n\trepositoryformatversion = 0\n\tbare = false\n"
            f'[remote "origin"]\n\turl = {url}\n\tfetch = +refs/heads/*:refs/remotes/origin/*\n'
            f'[branch "{default_branch}"]\n\tremote = origin\n'
            f"\tmerge = refs/heads/{default_branch}\n"
        ).encode()
    )

    checked_out: list[IndexEntry] = []
    trees.checkout(repository, commits.tree_of(repository, head), directory, b"", checked_out)
    write_index(repository, checked_out)


def _request(url: str, body: bytes | None = None, headers: dict[str, str] | None = None) -> bytes:
    request = urllib.request.Request(url, data=body, headers={"User-Agent": USER_AGENT, **(headers or {})})
    try:
        with urllib.request.urlopen(request, timeout=300) as response:  # redirects are followed for us
            return response.read()
    except urllib.error.HTTPError as e:
        raise GitError(f"HTTP {e.code} from {url}") from e
    except urllib.error.URLError as e:
        raise GitError(f"couldn't reach {url}: {e.reason}") from e


def _discover_refs(url: str) -> tuple[dict[str, str], str]:
    body = _request(f"{url}/info/refs?service=git-upload-pack")

    # The body is pkt-lines: "<sha> <ref>". The first ref line also carries the
    # server's capabilities after a NUL, including which branch HEAD points to.
    refs: dict[str, str] = {}
    default_branch = "main"
    lines = PktLineReader(body)
    while lines.has_more():
        line = lines.next()
        if line is None:
            continue  # flush packets separate the service banner from the refs
        text = line.decode().rstrip()
        if text.startswith("#"):
            continue
        text, nul, capabilities = text.partition("\0")
        if nul:
            for capability in capabilities.split(" "):
                if capability.startswith("symref=HEAD:refs/heads/"):
                    default_branch = capability.removeprefix("symref=HEAD:refs/heads/")
        sha, _, name = text.partition(" ")
        if name and not name.endswith("^{}"):
            refs[name] = sha
    if "HEAD" not in refs and f"refs/heads/{default_branch}" in refs:
        refs["HEAD"] = refs[f"refs/heads/{default_branch}"]
    return refs, default_branch


def _fetch_pack(url: str, wants: list[str]) -> bytes:
    """Asks for the given commits and everything they reference. No side-band, so the pack follows the NAK as-is."""
    # ofs-delta lets the server use the smaller kind of delta. We can read both.
    request = b"".join(
        pkt_line(f"want {want}{' ofs-delta' if i == 0 else ''}\n") for i, want in enumerate(wants)
    )
    request += FLUSH + pkt_line("done\n")
    body = _request(
        f"{url}/git-upload-pack",
        request,
        {
            "Content-Type": "application/x-git-upload-pack-request",
            "Accept": "application/x-git-upload-pack-result",
        },
    )

    # The server says NAK (we have no objects in common), and the raw pack follows.
    lines = PktLineReader(body)
    while lines.has_more():
        line = lines.next()
        if line is not None and line.startswith(b"NAK"):
            return lines.rest()
    raise GitError("the server's answer has no packfile in it")
