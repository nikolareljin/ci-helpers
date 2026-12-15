#!/usr/bin/env python3
"""No workflow that starts a run loads more than GitHub accepts.

    python3 tests/workflow_object_size_test.py              # this repository
    python3 tests/workflow_object_size_test.py --root DIR   # a tree elsewhere
    python3 tests/workflow_object_size_test.py --list       # every size

GitHub loads a workflow whole before any job starts: the file, then for each
`uses: ./.github/workflows/<file>` job a copy of that file, then the same for
the copy's own jobs. A job skipped by `if:` is loaded like any other, and a
workflow called five times is loaded five times. Past a limit the run ends in
`startup_failure` with no job and no annotation on the pull request. Only the
run page names it: "Maximum object size exceeded".

The limit is not published, so SIZE here is a stand-in: the compact JSON
length of each parsed file, summed over every copy. Two runs of
self-test-compiled.yml place the limit on that scale:

  2,017,338  started (01ea08d)
  3,203,336  did not (b10c29f). The run page names the ci.yml call of the
             first rust.yml leg: the copies loaded before that one sum to
             3,043,700 and it ends at 3,077,254.

BUDGET is three quarters of the lower failing figure. Checked: every workflow
with a trigger other than workflow_call, the ones that start a run. A
reusable workflow is measured as part of each of those that calls it.
"""
import argparse
import json
import sys
import tempfile
from pathlib import Path

import yaml

BUDGET = 2_280_000
LOCAL = "./.github/workflows/"


class Tree:
    def __init__(self, root):
        self.dir = Path(root) / ".github" / "workflows"
        self.docs = {}

    def doc(self, name):
        if name not in self.docs:
            self.docs[name] = yaml.safe_load((self.dir / name).read_text()) or {}
        return self.docs[name]

    def calls(self, name):
        """Workflow files the jobs of `name` call by relative path, one per job."""
        out = []
        for job in (self.doc(name).get("jobs") or {}).values():
            uses = job.get("uses") if isinstance(job, dict) else None
            if isinstance(uses, str) and uses.startswith(LOCAL):
                out.append(uses[len(LOCAL):])
        return out

    def size(self, name, path=()):
        """SIZE of `name` and of every copy its jobs load, to any depth."""
        if name in path:
            raise ValueError("%s calls itself through %s" % (name, " -> ".join(path)))
        if not (self.dir / name).is_file():
            raise ValueError("%s calls %s, which does not exist" % (path[-1], name))
        own = len(json.dumps(self.doc(name), separators=(",", ":")))
        return own + sum(self.size(c, path + (name,)) for c in self.calls(name))

    def starters(self):
        """Workflows a trigger other than workflow_call can start."""
        out = []
        for p in sorted(self.dir.glob("*.y*ml")):
            doc = self.doc(p.name)
            # PyYAML reads the bare key `on` as True.
            on = doc.get("on", doc.get(True))
            triggers = {on} if isinstance(on, str) else set(on or ())
            if triggers - {"workflow_call"}:
                out.append(p.name)
        return out


def check(root, budget=BUDGET, show=False):
    tree = Tree(root)
    errors, sizes = [], {}
    for name in tree.starters():
        try:
            sizes[name] = tree.size(name)
        except ValueError as e:
            errors.append(str(e))
            continue
        if sizes[name] > budget:
            errors.append(
                "%s loads %s, over the budget of %s. Move jobs that call "
                "reusable workflows to another workflow file."
                % (name, format(sizes[name], ","), format(budget, ","))
            )
    if show:
        for name, n in sorted(sizes.items(), key=lambda kv: -kv[1]):
            print("%10s  %3d%%  %s" % (format(n, ","), 100 * n // budget, name))
    return errors, sizes


def write(root, name, text):
    d = Path(root) / ".github" / "workflows"
    d.mkdir(parents=True, exist_ok=True)
    (d / name).write_text(text)


def self_check():
    """The measure counts every copy, and the check fails in each direction."""
    errors = []
    leaf = "on:\n  workflow_call:\njobs:\n  a:\n    runs-on: x\n    steps:\n      - run: echo %s\n" % ("x" * 400)
    mid = "on:\n  workflow_call:\njobs:\n  one:\n    uses: ./.github/workflows/leaf.yml\n  two:\n    if: ${{ false }}\n    uses: ./.github/workflows/leaf.yml\n"
    top = "on:\n  pull_request:\njobs:\n  m1:\n    uses: ./.github/workflows/mid.yml\n  m2:\n    uses: ./.github/workflows/mid.yml\n  r:\n    uses: owner/repo/.github/workflows/x.yml@v1\n"
    with tempfile.TemporaryDirectory() as tmp:
        write(tmp, "leaf.yml", leaf)
        write(tmp, "mid.yml", mid)
        write(tmp, "top.yml", top)
        tree = Tree(tmp)
        n_leaf, n_mid, n_top = (tree.size(f) for f in ("leaf.yml", "mid.yml", "top.yml"))
        own_mid = n_mid - 2 * n_leaf
        own_top = n_top - 2 * n_mid
        if not (n_leaf > 400 and 0 < own_mid < 400 and 0 < own_top < 400):
            errors.append("self-check: sizes %d %d %d do not count each copy once" % (n_leaf, n_mid, n_top))
        if tree.starters() != ["top.yml"]:
            errors.append("self-check: starters are %r, want only top.yml" % tree.starters())
        if check(tmp, budget=n_top)[0]:
            errors.append("self-check: a workflow at the budget is refused")
        over = check(tmp, budget=n_top - 1)[0]
        if len(over) != 1 or not over[0].startswith("top.yml loads"):
            errors.append("self-check: a workflow over the budget gives %r" % over)
        # One more skipped call of a nested workflow costs a whole copy.
        write(tmp, "mid.yml", mid + "  three:\n    if: ${{ false }}\n    uses: ./.github/workflows/leaf.yml\n")
        grown = Tree(tmp).size("top.yml")
        if grown - n_top < 2 * n_leaf:
            errors.append("self-check: a skipped nested call added %d, want at least %d" % (grown - n_top, 2 * n_leaf))
        write(tmp, "leaf.yml", leaf + "  back:\n    uses: ./.github/workflows/mid.yml\n")
        if not any("calls itself" in e for e in check(tmp)[0]):
            errors.append("self-check: a call cycle is not reported")
        write(tmp, "leaf.yml", leaf + "  gone:\n    uses: ./.github/workflows/absent.yml\n")
        if not any("does not exist" in e for e in check(tmp)[0]):
            errors.append("self-check: a call to a missing file is not reported")
    return errors


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", default=str(Path(__file__).resolve().parent.parent))
    ap.add_argument("--list", action="store_true")
    args = ap.parse_args()
    errors = self_check()
    found, sizes = check(args.root, show=args.list)
    errors += found
    if not sizes and not found:
        errors.append("no workflow with a trigger found under %s" % args.root)
    for e in errors:
        print("FAIL %s" % e)
    if errors:
        return 1
    top = max(sizes, key=sizes.get)
    print("ok   %d workflows start a run; the largest, %s, loads %s of %s"
          % (len(sizes), top, format(sizes[top], ","), format(BUDGET, ",")))
    return 0


if __name__ == "__main__":
    sys.exit(main())
