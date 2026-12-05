#!/usr/bin/env python3
"""Trigger checks for a repository's own workflows, the ones that call presets.

No reusable workflow can see the triggers of the workflow that calls it, so a
caller that runs everything twice per push looks correct from here. Checks
each workflow file under a directory:

  * duplicate runs (error): a workflow on `pull_request` that also runs on
    `push` to a branch other than the default one. A push to a pull request
    branch then starts both. Example: `push: branches: [main, "release/*"]`
    plus `pull_request` runs every job twice on a release branch. A push with
    no branch filter, or with `branches-ignore`, counts too; a push limited to
    `tags` does not.
  * no concurrency (warning, or error with --concurrency error): a workflow on
    `pull_request` with no workflow-level `concurrency` and a job without
    one. Each push to the pull request then leaves the superseded run going.

USAGE: check_caller_workflows.py [--default-branch NAME]
                                 [--concurrency warn|error] [DIR]
       DIR defaults to .github/workflows. --default-branch defaults to main.
EXIT:  0 clean or warnings only, 1 on an error finding, 2 on bad usage or a
       file that does not parse.
"""
from __future__ import annotations

import argparse
import sys
from pathlib import Path

import yaml


def triggers(doc: dict) -> dict:
    # PyYAML reads the bare key `on` as the boolean True.
    on = doc.get("on", doc.get(True))
    if isinstance(on, str):
        return {on: {}}
    if isinstance(on, list):
        return {str(t): {} for t in on}
    if isinstance(on, dict):
        return {str(k): (v if isinstance(v, dict) else {}) for k, v in on.items()}
    return {}


def as_list(value) -> list[str]:
    if value is None:
        return []
    if isinstance(value, str):
        return [value]
    return [str(v) for v in value]


def extra_push_branches(push: dict | None, default_branch: str) -> list[str] | None:
    """Branches other than the default one that `push` runs on, or None."""
    if push is None:
        return None
    branches = as_list(push.get("branches"))
    if push.get("branches-ignore") is not None:
        return ["every branch not in branches-ignore"]
    if "branches" not in push:
        # Tags only means no branch push. Otherwise every branch.
        if "tags" in push or "tags-ignore" in push:
            return None
        return ["every branch"]
    extra = [b for b in branches if not b.startswith("!") and b != default_branch]
    return extra or None


def has_concurrency(doc: dict) -> bool:
    if doc.get("concurrency"):
        return True
    jobs = doc.get("jobs")
    if not isinstance(jobs, dict) or not jobs:
        return False
    return all(isinstance(j, dict) and j.get("concurrency") for j in jobs.values())


def check_file(path: Path, default_branch: str) -> tuple[list[str], list[str]]:
    """Returns (duplicate-run findings, concurrency findings)."""
    doc = yaml.safe_load(path.read_text(encoding="utf-8"))
    if not isinstance(doc, dict):
        return [], []
    on = triggers(doc)
    if "pull_request" not in on:
        return [], []
    dup = []
    extra = extra_push_branches(on.get("push") if "push" in on else None, default_branch)
    if extra:
        dup.append(
            f"runs on pull_request and on push to {', '.join(extra)}: a push to a "
            f"pull request branch starts it twice. Limit push to {default_branch}."
        )
    conc = []
    if not has_concurrency(doc):
        conc.append(
            "runs on pull_request with no concurrency group: each push leaves the "
            "superseded run going."
        )
    return dup, conc


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("dir", nargs="?", default=".github/workflows")
    ap.add_argument("--default-branch", default="main")
    ap.add_argument("--concurrency", choices=("warn", "error"), default="warn")
    args = ap.parse_args(argv)
    if not args.default_branch:
        args.default_branch = "main"

    root = Path(args.dir)
    if not root.is_dir():
        print(f"::error::{root} is not a directory")
        return 2
    files = sorted(p for p in root.iterdir() if p.suffix in (".yml", ".yaml") and p.is_file())
    errors = warnings = 0
    for path in files:
        try:
            dup, conc = check_file(path, args.default_branch)
        except yaml.YAMLError as exc:
            print(f"::error file={path}::does not parse: {exc}")
            return 2
        for msg in dup:
            print(f"::error file={path}::{msg}")
            errors += 1
        for msg in conc:
            level = "error" if args.concurrency == "error" else "warning"
            print(f"::{level} file={path}::{msg}")
            if level == "error":
                errors += 1
            else:
                warnings += 1
    print(f"{len(files)} workflow file(s) in {root}: {errors} error(s), {warnings} warning(s)")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
