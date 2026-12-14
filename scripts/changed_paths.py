#!/usr/bin/env python3
"""List the files a push or pull request changed, filtered by globs.

Run by `.github/actions/changed-paths`. Python standard library and git only.
Inputs come from the environment, never from argv:

  CP_PATHS        globs, one per line (see `compile_glob`); empty means `**`
  CP_BASE         commit or ref to compare with; empty reads the event
  CP_FETCH_DEPTH  commits to fetch when the base or the merge-base is missing
                  from a shallow clone; 0 never fetches
  CP_WORKDIR      the git work tree (default .)
  GITHUB_EVENT_NAME, GITHUB_EVENT_PATH, GITHUB_OUTPUT  from the runner

The diff is `git diff <merge-base> HEAD`. When no merge-base can be found
(first push, a base that cannot be fetched, a force push with no common
history), every tracked file counts as changed and `changed` is true: the
action fails toward running CI, never toward skipping it.

Outputs: changed, changed_files (newline list; a name holding a newline,
a carriage return or a byte that is not UTF-8, or starting with `"`, is written
as a JSON string), changed_files_json,
all_changed, base, truncated. Each file list is cut to OUTPUT_LIMIT bytes, under
the runner's 1 MB output cap; `truncated` is then true. `changed` is computed
from the full list and never cut.
"""

from __future__ import annotations

import json
import os
import pathlib
import re
import secrets
import subprocess
import sys

ZERO_SHA = re.compile(r"^0{40}$")
SHA = re.compile(r"^[0-9a-f]{40}$")
# A ref or commit name the user may pass as `base`: no leading dash, no `..`.
REF = re.compile(r"^[A-Za-z0-9_][A-Za-z0-9._/-]*$")
# git at a fixed path, never looked up on a PATH the caller can extend.
GIT = "/usr/bin/git"
DEEPEN_ROUNDS = 5
# Bytes per file-list output; both lists together stay under 1 MB.
OUTPUT_LIMIT = 400_000
# The only caller variables git sees: temp dir and proxies for the fetch.
ENV_KEEP = ("TMPDIR", "http_proxy", "https_proxy", "no_proxy",
            "HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY")


class UsageError(Exception):
    pass


def compile_glob(pattern: str) -> re.Pattern:
    """Glob to regex, matched against the whole repository-relative path.

    `*` any run of characters except `/`; `?` one character except `/`;
    `[abc]`, `[a-z]`, `[!abc]` one character of a set, never `/`;
    `**` as a whole segment: zero or more directories (`a/**/b` matches
    `a/b`, `**/x` matches `x` at any depth, `a/**` everything under `a`);
    a trailing `/` means everything under that directory; `\\` escapes the
    next character. Matching is byte-for-byte and case-sensitive.
    """
    if pattern.endswith("/"):
        pattern += "**"
    segs = []
    for seg in pattern.split("/"):
        if not (seg == "**" and segs and segs[-1] == "**"):
            segs.append(seg)
    out = []
    n = len(segs)
    for i, seg in enumerate(segs):
        last = i == n - 1
        if seg == "**":
            if last:
                # `a/**`: anything below; `**` alone: anything.
                out.append(".*" if i == 0 else "/.*")
            elif i == 0:
                out.append("(?:[^/]*/)*")
            else:
                out.append("/(?:[^/]*/)*")
            continue
        if "**" in seg.replace("\\*", ""):
            raise UsageError(f"`**` must be a whole path segment: {pattern!r}")
        if i > 0 and segs[i - 1] != "**":
            out.append("/")
        out.append(_segment(seg, pattern))
    return re.compile("".join(out) + r"\Z", re.S)


def _segment(seg: str, pattern: str) -> str:
    res = []
    i = 0
    while i < len(seg):
        c = seg[i]
        if c == "\\":
            if i + 1 >= len(seg):
                raise UsageError(f"trailing `\\` in {pattern!r}")
            res.append(re.escape(seg[i + 1]))
            i += 2
            continue
        if c == "*":
            res.append("[^/]*")
        elif c == "?":
            res.append("[^/]")
        elif c == "[":
            j = i + 1
            neg = j < len(seg) and seg[j] == "!"
            if neg:
                j += 1
            k = seg.find("]", j + 1 if j < len(seg) and seg[j] == "]" else j)
            if k < 0:
                raise UsageError(f"unclosed `[` in {pattern!r}")
            body = "".join("\\" + ch if ch in "\\^[]" else ch for ch in seg[j:k])
            res.append(f"[^/{body}]" if neg else f"(?!/)[{body}]")
            i = k + 1
            continue
        else:
            res.append(re.escape(c))
        i += 1
    return "".join(res)


def parse_patterns(text: str) -> list[tuple[bool, re.Pattern]]:
    rules = []
    for raw in text.splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        neg = line.startswith("!")
        if neg:
            line = line[1:]
        if line.startswith("./"):
            line = line[2:]
        elif line.startswith("/"):
            line = line[1:]
        if not line:
            raise UsageError(f"empty pattern: {raw.strip()!r}")
        rules.append((not neg, compile_glob(line)))
    if not rules:
        rules.append((True, compile_glob("**")))
    if not any(pos for pos, _ in rules):
        raise UsageError("paths has only `!` patterns; add a pattern to include first")
    return rules


def selected(path: str, rules: list[tuple[bool, re.Pattern]]) -> bool:
    keep = False
    for pos, rx in rules:
        if rx.match(path):
            keep = pos
    return keep


class Git:
    def __init__(self, workdir: str):
        if not os.access(GIT, os.X_OK):
            raise UsageError(f"no git at {GIT}")
        self.workdir = workdir
        # GIT is checked above; the literal below is the same path.
        # Allowlist: GITHUB_ENV can set any GIT_* variable, HOME or
        # XDG_CONFIG_HOME, and global or system config can set aliases,
        # url.insteadOf or diff drivers. Only the repository's own config
        # (where actions/checkout keeps its auth header) and -c below apply.
        # HOME=/dev/null: git skips config under a non-directory, and no
        # temp dir is left behind when the job is cancelled. A fixed PATH
        # keeps a GITHUB_PATH entry from supplying the `ssh` a fetch runs.
        self.env = {k: v for k, v in os.environ.items() if k in ENV_KEEP}
        self.env.update(PATH="/usr/bin:/bin", LC_ALL="C",
                        HOME="/dev/null", XDG_CONFIG_HOME="/dev/null", GIT_CONFIG_NOSYSTEM="1",
                        GIT_CONFIG_GLOBAL="/dev/null", GIT_NO_REPLACE_OBJECTS="1",
                        GIT_TERMINAL_PROMPT="0")
        # safe.directory is honoured from the command line; container jobs
        # had it only in the global config dropped above.
        self.safe = os.path.realpath(workdir)

    def run(self, *args: str, check: bool = False) -> subprocess.CompletedProcess:
        p = subprocess.run(["/usr/bin/git", "-c", "core.fsmonitor=", "-c", "core.quotepath=false",
                            "-c", "diff.ignoreSubmodules=none",
                            "-c", "core.hooksPath=/dev/null", "-c", f"safe.directory={self.safe}",
                            "-C", self.workdir, *args],
                           env=self.env, stdin=subprocess.DEVNULL,
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        if check and p.returncode != 0:
            raise UsageError(f"git {args[0]} failed: {p.stderr.decode(errors='replace').strip()}")
        return p

    def out(self, *args: str) -> str | None:
        p = self.run(*args)
        return p.stdout.decode().strip() if p.returncode == 0 else None

    def commit(self, name: str) -> str | None:
        sha = self.out("rev-parse", "--verify", "--quiet", name + "^{commit}")
        return sha if sha and SHA.match(sha) else None

    def fetch(self, depth: int, *refs: str, deepen: bool = False) -> bool:
        opt = f"--deepen={depth}" if deepen else f"--depth={depth}"
        p = self.run("fetch", "--quiet", "--no-tags", "--no-recurse-submodules", opt, "origin", *refs)
        return p.returncode == 0

    def shallow(self) -> bool:
        return self.out("rev-parse", "--is-shallow-repository") == "true"

    def names(self, *args: str) -> list[str]:
        p = self.run(*args, check=True)
        return [n.decode("utf-8", "surrogateescape") for n in p.stdout.split(b"\0") if n]


def event_base(git: Git, head: str, depth: int) -> tuple[str | None, str]:
    """(commit to compare with, reason) from the event; None means all changed."""
    name = os.environ.get("GITHUB_EVENT_NAME", "")
    event: dict = {}
    path = os.environ.get("GITHUB_EVENT_PATH", "")
    if path and os.path.isfile(path):
        loaded = json.loads(pathlib.Path(path).read_text(encoding="utf-8"))
        event = loaded if isinstance(loaded, dict) else {}
    if name == "pull_request_target":
        # The default checkout here is the base branch: diffing it reports
        # nothing. Diff only when HEAD contains the pull request head.
        pr_head = ((event.get("pull_request") or {}).get("head") or {}).get("sha") or ""
        if not SHA.match(pr_head) or (pr_head != head and git.run(
                "merge-base", "--is-ancestor", pr_head, head).returncode != 0):
            return None, "pull_request_target: HEAD does not contain the pull request head"
    if name in ("pull_request", "pull_request_target"):
        sha = ((event.get("pull_request") or {}).get("base") or {}).get("sha") or ""
        return resolve(git, sha, depth), "pull request base"
    if name == "merge_group":
        sha = (event.get("merge_group") or {}).get("base_sha") or ""
        return resolve(git, sha, depth), "merge group base"
    if name == "push":
        before = event.get("before") or ""
        if ZERO_SHA.match(before):
            return None, "first push of this ref (before is all zeros)"
        return resolve(git, before, depth), "push before"
    branch = (event.get("repository") or {}).get("default_branch") or ""
    if not branch or not REF.match(branch) or ".." in branch:
        return None, f"no base for event {name or 'unknown'}"
    sha = git.commit(f"refs/remotes/origin/{branch}")
    if sha is None and depth > 0 and git.fetch(depth, f"refs/heads/{branch}"):
        sha = git.commit("FETCH_HEAD")
    if sha == head:
        # A scheduled or manual run on the default branch has nothing to diff.
        return None, f"HEAD is the default branch {branch}"
    return sha, f"default branch {branch}"


def resolve(git: Git, name: str, depth: int) -> str | None:
    if not name or not REF.match(name) or ".." in name:
        return None
    sha = git.commit(name)
    if sha is None and depth > 0 and git.fetch(depth, name):
        sha = git.commit(name) if SHA.match(name) else git.commit("FETCH_HEAD")
    return sha


def merge_base(git: Git, base: str, head: str, depth: int) -> str | None:
    mb = git.out("merge-base", base, head)
    rounds = 0
    while mb is None and depth > 0 and rounds < DEEPEN_ROUNDS and git.shallow():
        if not git.fetch(depth, base, head, deepen=True):
            break
        rounds += 1
        mb = git.out("merge-base", base, head)
    return mb if mb and SHA.match(mb) else None


# A byte that is not UTF-8 decodes to a lone surrogate (surrogateescape).
SURROGATE = re.compile("[\ud800-\udfff]")


def js(value) -> str:
    """JSON with a lone surrogate written as a `\\u` escape, so the output
    stays UTF-8 and json.loads returns the same name."""
    return SURROGATE.sub(lambda m: f"\\u{ord(m.group()):04x}",
                         json.dumps(value, ensure_ascii=False))


def quote(name: str) -> str:
    if ("\n" not in name and "\r" not in name and not name.startswith('"')
            and not SURROGATE.search(name)):
        return name
    return js(name)


def file_lists(hits: list[str]) -> tuple[str, str, bool]:
    """(newline list, JSON list, truncated): the longest prefix of hits whose
    two encodings each fit in OUTPUT_LIMIT bytes."""
    def size(s: str) -> int:
        return len(s.encode("utf-8", "surrogateescape"))
    text_len, json_len, n = 0, 2, 0
    for name in hits:
        t = size(quote(name)) + (1 if n else 0)
        j = size(js(name)) + (2 if n else 0)
        if text_len + t > OUTPUT_LIMIT or json_len + j > OUTPUT_LIMIT:
            break
        text_len, json_len, n = text_len + t, json_len + j, n + 1
    kept = hits[:n]
    return ("\n".join(quote(f) for f in kept), js(kept),
            n < len(hits))


def write_outputs(values: dict[str, str]) -> None:
    dest = os.environ.get("GITHUB_OUTPUT", "")
    chunks = []
    for key, val in values.items():
        while True:
            delim = "ghadelimiter_" + secrets.token_hex(16)
            if delim not in val:
                break
        chunks.append(f"{key}<<{delim}\n{val}\n{delim}\n")
    text = "".join(chunks)
    if dest:
        fd = os.open(dest, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
        with os.fdopen(fd, "a", encoding="utf-8", errors="surrogateescape") as f:
            f.write(text)
    else:
        sys.stdout.write(text)


def main() -> int:
    try:
        rules = parse_patterns(os.environ.get("CP_PATHS", ""))
        raw_depth = os.environ.get("CP_FETCH_DEPTH", "").strip() or "50"
        if not raw_depth.isdigit() or len(raw_depth) > 6:
            raise UsageError(f"fetch_depth must be a whole number, got {raw_depth!r}")
        depth = int(raw_depth)
        git = Git(os.environ.get("CP_WORKDIR", "") or ".")
        head = git.commit("HEAD")
        if head is None:
            raise UsageError("HEAD is not a commit; check out the repository first")
        base_in = os.environ.get("CP_BASE", "").strip()
        if base_in:
            if ZERO_SHA.match(base_in):
                base, why = None, "base is all zeros"
            elif not REF.match(base_in) or ".." in base_in:
                raise UsageError(f"base is not a commit or ref name: {base_in!r}")
            else:
                base, why = resolve(git, base_in, depth), f"base {base_in}"
        else:
            base, why = event_base(git, head, depth)
        mb = merge_base(git, base, head, depth) if base else None
        if mb is None:
            if base is not None:
                why += ": no merge-base with HEAD in the fetched history"
            elif not any(w in why for w in ("zeros", "no base", "HEAD")):
                why += ": commit not found"
            print(f"::notice::changed-paths: every file counts as changed ({why})")
            files = git.names("ls-tree", "-r", "-z", "--name-only", "--full-tree", head)
            all_changed = True
        else:
            # --no-renames: a rename is its old and its new path, so moving a
            # file out of a directory counts as a change to that directory.
            files = git.names("diff", "--name-only", "-z", "--no-renames", "--no-ext-diff",
                             "--no-textconv", "--ignore-submodules=none", mb, head)
            all_changed = False
            print(f"changed-paths: {len(files)} file(s) changed since {mb} ({why})")
    except UsageError as e:
        print(f"::error::changed-paths: {e}")
        return 1

    hits = sorted(set(f for f in files if selected(f, rules)))
    changed = all_changed or bool(hits)
    text, text_json, truncated = file_lists(hits)
    if truncated:
        print(f"::warning::changed-paths: file lists cut to {OUTPUT_LIMIT} bytes; "
              "changed is still exact")
    write_outputs({
        "changed": "true" if changed else "false",
        "changed_files": text,
        "changed_files_json": text_json,
        "all_changed": "true" if all_changed else "false",
        "base": mb or "",
        "truncated": "true" if truncated else "false",
    })
    print(f"changed-paths: changed={'true' if changed else 'false'}, {len(hits)} file(s) match")
    return 0


if __name__ == "__main__":
    sys.exit(main())
