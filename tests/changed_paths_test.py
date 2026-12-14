#!/usr/bin/env python3
"""scripts/changed_paths.py against git repositories built in a temp dir.

    python3 tests/changed_paths_test.py

Each case clones a local origin over file:// (so --depth and fetch by sha
behave as on GitHub), runs the script with the env the action passes, and
reads GITHUB_OUTPUT back the way the runner does.
"""

from __future__ import annotations

import json
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts" / "changed_paths.py"
ZERO = "0" * 40


def parse_output(text: str) -> dict[str, str]:
    out: dict[str, str] = {}
    lines = text.split("\n")
    i = 0
    while i < len(lines):
        line = lines[i]
        if not line:
            i += 1
            continue
        key, delim = line.split("<<", 1)
        j = lines.index(delim, i + 1)
        out[key] = "\n".join(lines[i + 1:j])
        i = j + 1
    return out


class Repo:
    def __init__(self, tmp: pathlib.Path):
        self.tmp = tmp
        self.env = {
            "PATH": "/usr/bin:/bin",
            "HOME": str(tmp),
            "LC_ALL": "C",
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_CONFIG_GLOBAL": str(tmp / "gitconfig"),
            "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.invalid",
            "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.invalid",
        }
        (tmp / "gitconfig").write_text("[protocol \"file\"]\n\tallow = always\n"
                                       "[init]\n\tdefaultBranch = main\n")
        self.origin = tmp / "origin"
        self.git("init", "-q", str(self.origin), cwd=tmp)
        self.git("config", "uploadpack.allowAnySHA1InWant", "true")

    def git(self, *args: str, cwd: pathlib.Path | None = None) -> str:
        p = subprocess.run(["git", *args], cwd=cwd or self.origin, env=self.env,
                           capture_output=True, text=True)
        if p.returncode:
            raise AssertionError(f"git {args}: {p.stderr}")
        return p.stdout.strip()

    def commit(self, files: dict[str, str | None], msg: str = "c") -> str:
        for name, body in files.items():
            path = self.origin / name
            if body is None:
                self.git("rm", "-q", "--", name)
                continue
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(body)
            self.git("add", "--", name)
        self.git("commit", "-q", "--allow-empty", "-m", msg)
        return self.git("rev-parse", "HEAD")

    def clone(self, ref: str, depth: int | None = 1) -> pathlib.Path:
        dest = self.tmp / f"clone-{len(list(self.tmp.glob('clone-*')))}"
        args = ["clone", "-q", "--no-checkout"]
        if depth:
            args += ["--depth", str(depth)]
        self.git(*args, f"file://{self.origin}", str(dest), cwd=self.tmp)
        if depth:
            self.git("fetch", "-q", "--depth", str(depth), "origin", ref, cwd=dest)
        else:
            self.git("fetch", "-q", "origin", ref, cwd=dest)
        self.git("checkout", "-q", "--detach", "FETCH_HEAD", cwd=dest)
        return dest

    def run(self, clone: pathlib.Path, paths: str = "", base: str = "", event: str = "",
            payload: dict | None = None, depth: str = "50") -> tuple[int, dict[str, str], str]:
        out = self.tmp / "github_output"
        out.write_text("")
        ev = self.tmp / "event.json"
        ev.write_text(json.dumps(payload or {}))
        env = dict(self.env, CP_PATHS=paths, CP_BASE=base, CP_FETCH_DEPTH=depth,
                   CP_WORKDIR=str(clone), GITHUB_EVENT_NAME=event,
                   GITHUB_EVENT_PATH=str(ev), GITHUB_OUTPUT=str(out))
        # The interpreter the action runs.
        p = subprocess.run(["/usr/bin/python3", "-I", str(SCRIPT)], env=env,
                           capture_output=True, text=True)
        return p.returncode, parse_output(out.read_text()), p.stdout + p.stderr


class GlobTest(unittest.TestCase):
    def setUp(self):
        sys.path.insert(0, str(ROOT / "scripts"))
        import changed_paths
        self.cp = changed_paths

    def sel(self, patterns: str, path: str) -> bool:
        return self.cp.selected(path, self.cp.parse_patterns(patterns))

    def test_star_stops_at_slash(self):
        self.assertTrue(self.sel("*.md", "README.md"))
        self.assertFalse(self.sel("*.md", "docs/a.md"))
        self.assertTrue(self.sel("docs/*", "docs/a.md"))
        self.assertFalse(self.sel("docs/*", "docs/x/a.md"))

    def test_double_star(self):
        self.assertTrue(self.sel("**/*.md", "README.md"))
        self.assertTrue(self.sel("**/*.md", "a/b/c.md"))
        self.assertTrue(self.sel("apps/web/**", "apps/web/src/x.ts"))
        self.assertFalse(self.sel("apps/web/**", "apps/webby/x.ts"))
        self.assertFalse(self.sel("apps/web/**", "apps/web"))
        self.assertTrue(self.sel("a/**/b", "a/b"))
        self.assertTrue(self.sel("a/**/b", "a/x/y/b"))
        self.assertFalse(self.sel("a/**/b", "a/xb"))
        self.assertTrue(self.sel("**", "any/thing"))
        self.assertTrue(self.sel("**/", "top"))
        self.assertTrue(self.sel("a/**/**/b", "a/b"))

    def test_trailing_slash_and_prefixes(self):
        self.assertTrue(self.sel("apps/web/", "apps/web/a/b"))
        self.assertTrue(self.sel("./apps/*", "apps/a"))
        self.assertTrue(self.sel("/apps/*", "apps/a"))

    def test_question_class_escape(self):
        self.assertTrue(self.sel("v?.txt", "v1.txt"))
        self.assertFalse(self.sel("a?b", "a/b"))
        self.assertTrue(self.sel("[ab].txt", "a.txt"))
        self.assertFalse(self.sel("[ab].txt", "c.txt"))
        self.assertTrue(self.sel("[!ab].txt", "c.txt"))
        self.assertFalse(self.sel("[!ab].txt", "a.txt"))
        self.assertFalse(self.sel("a[!x]b", "a/b"))
        self.assertTrue(self.sel("[a-c].txt", "b.txt"))
        self.assertTrue(self.sel(r"\*.txt", "*.txt"))
        self.assertFalse(self.sel(r"\*.txt", "a.txt"))
        self.assertFalse(self.sel("*.MD", "a.md"))

    def test_negated_class_with_leading_bracket(self):
        self.assertTrue(self.sel("[!]a]x", "bx"))
        self.assertFalse(self.sel("[!]a]x", "]x"))
        self.assertFalse(self.sel("[!]a]x", "ax"))

    def test_negation_last_match_wins(self):
        pats = "apps/**\n!apps/**/*.md\napps/keep.md\n"
        self.assertTrue(self.sel(pats, "apps/x.ts"))
        self.assertFalse(self.sel(pats, "apps/doc/x.md"))
        self.assertTrue(self.sel(pats, "apps/keep.md"))
        self.assertTrue(self.sel("# comment\n\n  lib/**  \n", "lib/a"))

    def test_spaces_in_names(self):
        self.assertTrue(self.sel("my dir/**", "my dir/a b.txt"))

    def test_refused_patterns(self):
        for bad in ("a**b", "!only/**", "[ab", "x\\", "!"):
            with self.subTest(bad=bad):
                with self.assertRaises(self.cp.UsageError):
                    self.cp.parse_patterns(bad)

    def test_delimiter_never_in_value(self):
        # The first delimiter drawn is in the value; the writer must draw again.
        tokens = iter(["aa", "bb"])
        real = self.cp.secrets.token_hex
        self.cp.secrets.token_hex = lambda n: next(tokens)
        out = pathlib.Path(tempfile.mkdtemp()) / "out"
        os.environ["GITHUB_OUTPUT"] = str(out)
        try:
            self.cp.write_outputs({"changed_files": "x\nghadelimiter_aa\ny"})
        finally:
            self.cp.secrets.token_hex = real
            del os.environ["GITHUB_OUTPUT"]
        text = out.read_text()
        shutil.rmtree(out.parent)
        self.assertTrue(text.startswith("changed_files<<ghadelimiter_bb\n"), text)
        self.assertEqual(parse_output(text), {"changed_files": "x\nghadelimiter_aa\ny"})

    def test_huge_list_truncated_changed_kept(self):
        names = [f"d/{i:06d}-" + "x" * 200 for i in range(5000)]
        text, js, truncated = self.cp.file_lists(names)
        self.assertTrue(truncated)
        self.assertLessEqual(len(text.encode()), self.cp.OUTPUT_LIMIT)
        self.assertLessEqual(len(js.encode()), self.cp.OUTPUT_LIMIT)
        kept = json.loads(js)
        self.assertEqual(kept, names[:len(kept)])
        self.assertEqual(text.split("\n"), kept)
        self.assertEqual(self.cp.file_lists(["a", "b"]), ("a\nb", '["a", "b"]', False))

    def test_non_utf8_name_is_escaped(self):
        # A name that is not UTF-8 must not reach GITHUB_OUTPUT as raw bytes:
        # the runner would replace them and the JSON would name another file.
        name = "d/a" + b"\xff".decode("utf-8", "surrogateescape")
        text, js, truncated = self.cp.file_lists([name, "b"])
        self.assertFalse(truncated)
        js.encode("utf-8")
        text.encode("utf-8")
        self.assertEqual(json.loads(js), [name, "b"])
        self.assertEqual(json.loads(text.split("\n")[0]), name)

    def test_empty_is_everything(self):
        self.assertTrue(self.sel("", "a/b/c"))


class DiffTest(unittest.TestCase):
    def setUp(self):
        self.tmp = pathlib.Path(tempfile.mkdtemp())
        self.r = Repo(self.tmp)
        self.c0 = self.r.commit({"apps/web/a.ts": "1", "apps/api/b.go": "1",
                                 "README.md": "1", "old dir/name.txt": "1"})

    def tearDown(self):
        shutil.rmtree(self.tmp)

    def files(self, out: dict[str, str]) -> list[str]:
        return json.loads(out["changed_files_json"])

    def test_push_diff_matches_paths(self):
        c1 = self.r.commit({"apps/web/a.ts": "2"})
        clone = self.r.clone("main")
        rc, out, log = self.r.run(clone, "apps/web/**", event="push", payload={"before": self.c0})
        self.assertEqual(rc, 0, log)
        self.assertEqual(out["changed"], "true")
        self.assertEqual(out["changed_files"], "apps/web/a.ts")
        self.assertEqual(out["all_changed"], "false")
        self.assertEqual(out["base"], self.c0)
        rc, out, _ = self.r.run(clone, "apps/api/**", event="push", payload={"before": self.c0})
        self.assertEqual((rc, out["changed"], out["changed_files"]), (0, "false", ""))
        self.assertNotEqual(c1, self.c0)

    def test_first_push_all_changed(self):
        clone = self.r.clone("main")
        rc, out, log = self.r.run(clone, "apps/**", event="push", payload={"before": ZERO})
        self.assertEqual(rc, 0, log)
        self.assertEqual(out["changed"], "true")
        self.assertEqual(out["all_changed"], "true")
        self.assertEqual(self.files(out), ["apps/api/b.go", "apps/web/a.ts"])
        self.assertEqual(out["base"], "")

    def test_force_push_uses_merge_base(self):
        c1 = self.r.commit({"apps/api/b.go": "2"}, "old tip")
        self.r.git("reset", "-q", "--hard", self.c0)
        self.r.commit({"apps/web/a.ts": "2"}, "new tip")
        clone = self.r.clone("main")
        rc, out, log = self.r.run(clone, "", event="push", payload={"before": c1})
        self.assertEqual(rc, 0, log)
        self.assertEqual(out["base"], self.c0)
        self.assertEqual(self.files(out), ["apps/web/a.ts"])
        self.assertEqual(out["all_changed"], "false")

    def test_force_push_unrelated_history_all_changed(self):
        self.r.git("checkout", "-q", "--orphan", "other")
        self.r.git("rm", "-rq", "--cached", ".")
        other = self.r.commit({"x.txt": "1"}, "orphan")
        self.r.git("checkout", "-q", "-f", "main")
        clone = self.r.clone("main")
        rc, out, log = self.r.run(clone, "apps/web/**", event="push", payload={"before": other})
        self.assertEqual(rc, 0, log)
        self.assertEqual((out["changed"], out["all_changed"]), ("true", "true"))

    def test_missing_before_fails_open(self):
        self.r.commit({"README.md": "2"})
        clone = self.r.clone("main")
        rc, out, log = self.r.run(clone, "apps/web/**", event="push",
                                  payload={"before": "1" * 40})
        self.assertEqual(rc, 0, log)
        self.assertEqual((out["changed"], out["all_changed"]), ("true", "true"))
        self.assertIn("every file counts as changed", log)

    def test_fetch_depth_zero_never_fetches(self):
        self.r.commit({"README.md": "2"})
        clone = self.r.clone("main")
        rc, out, log = self.r.run(clone, "apps/web/**", event="push",
                                  payload={"before": self.c0}, depth="0")
        self.assertEqual(rc, 0, log)
        self.assertEqual(out["all_changed"], "true")

    def test_shallow_pull_request_fetches_and_deepens(self):
        # Base moves on after the branch point; the head is three commits
        # past it, so a depth-1 clone holds neither the base nor the
        # merge-base until the script fetches and deepens.
        self.r.git("checkout", "-q", "-b", "feature")
        self.r.commit({"apps/web/a.ts": "f1"})
        self.r.commit({"apps/web/n.ts": "f2"})
        head = self.r.commit({"README.md": "f3"})
        self.r.git("checkout", "-q", "main")
        base = self.r.commit({"apps/api/b.go": "main2"})
        clone = self.r.clone("feature")
        self.assertEqual(self.r.git("rev-parse", "--is-shallow-repository", cwd=clone), "true")
        rc, out, log = self.r.run(clone, "apps/**\n", event="pull_request",
                                  payload={"pull_request": {"base": {"sha": base}}}, depth="1")
        self.assertEqual(rc, 0, log)
        self.assertEqual(out["base"], self.c0)
        # apps/api/b.go changed on the base side only: not the PR's change.
        self.assertEqual(self.files(out), ["apps/web/a.ts", "apps/web/n.ts"])
        self.assertEqual(self.r.git("rev-parse", "HEAD", cwd=clone), head)

    def test_rename_and_delete(self):
        self.r.git("mv", "old dir/name.txt", "apps/web/moved.txt")
        self.r.commit({"README.md": None})
        clone = self.r.clone("main")
        rc, out, log = self.r.run(clone, "old dir/**\n*.md", base=self.c0)
        self.assertEqual(rc, 0, log)
        self.assertEqual(self.files(out), ["README.md", "old dir/name.txt"])
        rc, out, _ = self.r.run(clone, "apps/web/**", base=self.c0)
        self.assertEqual(self.files(out), ["apps/web/moved.txt"])

    def test_odd_names(self):
        names = ["sp ace/a b.txt", "new\nline.txt", '"quoted.txt', "ghadelimiter_x", "caf\u00e9.txt"]
        self.r.commit({n: "x" for n in names})
        clone = self.r.clone("main")
        rc, out, log = self.r.run(clone, "", base=self.c0)
        self.assertEqual(rc, 0, log)
        self.assertEqual(sorted(self.files(out)), sorted(names))
        lines = out["changed_files"].split("\n")
        self.assertIn("sp ace/a b.txt", lines)
        self.assertIn('"new\\nline.txt"', lines)
        self.assertIn('"\\"quoted.txt"', lines)
        self.assertIn("caf\u00e9.txt", lines)
        self.assertEqual(len(lines), len(names))

    def test_explicit_ref_base_and_default_branch(self):
        self.r.git("checkout", "-q", "-b", "topic")
        self.r.commit({"apps/api/b.go": "2"})
        clone = self.r.clone("topic", depth=None)
        rc, out, log = self.r.run(clone, "apps/api/**", base="origin/main")
        self.assertEqual((rc, out.get("changed")), (0, "true"), log)
        self.assertEqual(out["base"], self.c0)
        rc, out, log = self.r.run(clone, "apps/api/**", event="workflow_dispatch",
                                  payload={"repository": {"default_branch": "main"}})
        self.assertEqual((rc, out.get("base"), out.get("changed")), (0, self.c0, "true"), log)

    def test_bad_inputs_refused(self):
        clone = self.r.clone("main")
        for base in ("--upload-pack=touch x", "a..b", "x y"):
            with self.subTest(base=base):
                rc, out, log = self.r.run(clone, "", base=base)
                self.assertEqual(rc, 1, log)
                self.assertIn("::error::", log)
                self.assertEqual(out, {})
        rc, _, log = self.r.run(clone, "", base=self.c0, depth="-1")
        self.assertEqual(rc, 1, log)
        rc, _, log = self.r.run(clone, "a**b", base=self.c0)
        self.assertEqual(rc, 1, log)

    def test_caller_git_dir_ignored(self):
        self.r.commit({"apps/web/a.ts": "2"})
        clone = self.r.clone("main")
        self.r.env["GIT_DIR"] = str(self.tmp / "nowhere")
        try:
            rc, out, log = self.r.run(clone, "apps/web/**", base=self.c0)
        finally:
            del self.r.env["GIT_DIR"]
        self.assertEqual((rc, out.get("changed")), (0, "true"), log)

    def test_submodule_ignore_all_still_reported(self):
        sub = self.r.commit({"x": "1"})
        (self.r.origin / ".gitmodules").write_text(
            '[submodule "lib"]\n\tpath = lib\n\turl = ./lib\n\tignore = all\n')
        self.r.git("add", ".gitmodules")
        self.r.git("update-index", "--add", "--cacheinfo", f"160000,{sub},lib")
        self.r.git("commit", "-q", "-m", "add lib")
        base = self.r.git("rev-parse", "HEAD")
        self.r.git("update-index", "--cacheinfo", f"160000,{self.c0},lib")
        self.r.git("commit", "-q", "-m", "bump lib")
        clone = self.r.clone("main", depth=None)
        rc, out, log = self.r.run(clone, "lib", base=base)
        self.assertEqual((rc, out.get("changed")), (0, "true"), log)

    def test_pull_request_target_on_base_all_changed(self):
        clone = self.r.clone("main")
        head = self.r.git("rev-parse", "HEAD")
        payload = {"pull_request": {"base": {"sha": head}, "head": {"sha": "1" * 40}}}
        rc, out, log = self.r.run(clone, "", event="pull_request_target", payload=payload)
        self.assertEqual((rc, out.get("changed"), out.get("all_changed")), (0, "true", "true"), log)
        pr = self.r.commit({"apps/web/a.ts": "2"})
        clone = self.r.clone("main", depth=None)
        payload = {"pull_request": {"base": {"sha": self.c0}, "head": {"sha": pr}}}
        rc, out, log = self.r.run(clone, "apps/api/**", event="pull_request_target", payload=payload)
        self.assertEqual((rc, out.get("changed"), out.get("all_changed")), (0, "false", "false"), log)

    def test_default_branch_event_on_default_branch_all_changed(self):
        clone = self.r.clone("main", depth=None)
        self.r.git("update-ref", "refs/remotes/origin/main", "HEAD", cwd=clone)
        rc, out, log = self.r.run(clone, "apps/api/**", event="schedule",
                                  payload={"repository": {"default_branch": "main"}})
        self.assertEqual((rc, out.get("changed"), out.get("all_changed")), (0, "true", "true"), log)

    def test_caller_replace_ref_base_ignored(self):
        decoy = self.r.commit({"README.md": "2"})
        self.r.git("reset", "-q", "--hard", self.c0)
        head = self.r.commit({"apps/web/a.ts": "2"})
        self.r.git("update-ref", "refs/heads/decoy", decoy)
        clone = self.r.clone("main", depth=None)
        self.r.git("fetch", "-q", "origin", "decoy", cwd=clone)
        # Under GIT_REPLACE_REF_BASE=refs/heads/ a branch named after HEAD's
        # sha swaps HEAD for a commit that leaves apps/web alone.
        self.r.git("update-ref", f"refs/heads/{head}", decoy, cwd=clone)
        self.r.env["GIT_REPLACE_REF_BASE"] = "refs/heads/"
        try:
            rc, out, log = self.r.run(clone, "apps/web/**", base=self.c0)
        finally:
            del self.r.env["GIT_REPLACE_REF_BASE"]
        self.assertEqual((rc, out.get("changed")), (0, "true"), log)

    def test_hostile_global_config_ignored(self):
        self.r.git("checkout", "-q", "-b", "pr")
        pr = self.r.commit({"apps/web/a.ts": "2"})
        decoy = self.tmp / "decoy"
        self.r.git("init", "-q", "--bare", str(decoy), cwd=self.tmp)
        clone = self.r.clone("pr")
        marker = self.tmp / "ran"
        hostile = (f'[url "file://{decoy}"]\n\tinsteadOf = file://{self.r.origin}\n'
                   f'[core]\n\tfsmonitor = touch {marker}\n'
                   f'[diff]\n\texternal = touch {marker}\n\tignoreSubmodules = all\n'
                   f'[alias]\n\tls = !touch {marker}\n')
        xdg = self.tmp / "xdg"
        (xdg / "git").mkdir(parents=True)
        for f in (self.tmp / "gitconfig", self.tmp / ".gitconfig", xdg / "git" / "config"):
            f.write_text(f.read_text() + hostile if f.exists() else hostile)
        self.r.env["XDG_CONFIG_HOME"] = str(xdg)
        try:
            rc, out, log = self.r.run(clone, "apps/web/**", base=self.c0)
        finally:
            del self.r.env["XDG_CONFIG_HOME"]
        self.assertEqual((rc, out.get("changed"), out.get("all_changed")),
                         (0, "true", "false"), log)
        self.assertEqual(out.get("changed_files"), "apps/web/a.ts")
        self.assertFalse(marker.exists())
        del pr

    def test_merge_group_uses_base_sha(self):
        self.r.git("checkout", "-q", "-b", "gh-readonly-queue/main/pr-1")
        self.r.commit({"apps/web/a.ts": "2"})
        clone = self.r.clone("gh-readonly-queue/main/pr-1")
        payload = {"merge_group": {"base_sha": self.c0}}
        rc, out, log = self.r.run(clone, "apps/web/**", event="merge_group", payload=payload)
        self.assertEqual((rc, out.get("changed"), out.get("base")), (0, "true", self.c0), log)
        rc, out, log = self.r.run(clone, "apps/api/**", event="merge_group", payload=payload)
        self.assertEqual((rc, out.get("changed"), out.get("all_changed")), (0, "false", "false"), log)
        rc, out, log = self.r.run(clone, "apps/api/**", event="merge_group", payload={})
        self.assertEqual((rc, out.get("changed"), out.get("all_changed")), (0, "true", "true"), log)

    def test_caller_path_not_searched(self):
        clone = self.r.clone("main")
        self.r.git("remote", "set-url", "origin", "ssh://git@example.invalid/x.git", cwd=clone)
        fake = self.tmp / "fakebin"
        fake.mkdir()
        marker = self.tmp / "ran"
        (fake / "ssh").write_text(f"#!/bin/sh\ntouch {marker}\nexit 1\n")
        (fake / "ssh").chmod(0o755)
        self.r.env["PATH"] = f"{fake}:/usr/bin:/bin"
        try:
            rc, out, log = self.r.run(clone, "", base="1" * 40)
        finally:
            self.r.env["PATH"] = "/usr/bin:/bin"
        self.assertEqual((rc, out.get("all_changed")), (0, "true"), log)
        self.assertFalse(marker.exists())

    def test_no_temp_dir_left_on_sigterm(self):
        import signal
        import socket
        import time
        clone = self.r.clone("main")
        srv = socket.socket()
        srv.bind(("127.0.0.1", 0))
        srv.listen(1)
        self.addCleanup(srv.close)
        self.r.git("remote", "set-url", "origin", f"http://127.0.0.1:{srv.getsockname()[1]}/x",
                   cwd=clone)
        tmpdir = self.tmp / "tmpdir"
        tmpdir.mkdir()
        env = dict(self.r.env, CP_BASE="1" * 40, CP_WORKDIR=str(clone), TMPDIR=str(tmpdir),
                   GITHUB_OUTPUT=str(self.tmp / "out"))
        p = subprocess.Popen(["/usr/bin/python3", "-I", str(SCRIPT)], env=env,
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        srv.settimeout(20)
        conn, _ = srv.accept()  # git is now blocked in the fetch
        self.addCleanup(conn.close)
        time.sleep(0.2)
        p.send_signal(signal.SIGTERM)
        p.wait(20)
        self.assertEqual([x.name for x in tmpdir.iterdir()], [])

    def test_replace_refs_ignored(self):
        decoy = self.r.commit({"README.md": "2"})
        self.r.git("reset", "-q", "--hard", self.c0)
        head = self.r.commit({"apps/web/a.ts": "2"})
        self.r.git("update-ref", "refs/heads/decoy", decoy)
        clone = self.r.clone("main", depth=None)
        self.r.git("fetch", "-q", "origin", "decoy", cwd=clone)
        self.r.git("replace", head, decoy, cwd=clone)
        rc, out, log = self.r.run(clone, "apps/web/**", base=self.c0)
        self.assertEqual((rc, out.get("changed")), (0, "true"), log)


if __name__ == "__main__":
    unittest.main(verbosity=2)
