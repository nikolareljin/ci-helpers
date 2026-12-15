#!/usr/bin/env python3
"""Every job of a self-test workflow is one assert-ran waits on.

assert-ran fails a run when a job it needs was skipped or failed. A job
outside its `needs` (directly or through a job it needs) can fail, or be
skipped, while the run reports success.
"""
import sys
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parent.parent
FILES = ["self-test.yml", "self-test-compiled.yml", "self-test-matrix.yml", "self-test-web.yml"]


def needs(jobs, name):
    v = jobs[name].get("needs") or []
    return [v] if isinstance(v, str) else list(v)


def main():
    errs = []
    for f in FILES:
        jobs = yaml.safe_load((ROOT / ".github/workflows" / f).read_text())["jobs"]
        if "assert-ran" not in jobs:
            errs.append(f"{f}: no assert-ran job")
            continue
        seen, todo = set(), needs(jobs, "assert-ran")
        while todo:
            n = todo.pop()
            if n not in seen:
                seen.add(n)
                todo += needs(jobs, n)
        for name in sorted(set(jobs) - seen - {"assert-ran"}):
            errs.append(f"{f}: assert-ran does not wait on {name}")
    for e in errs:
        print(f"FAIL {e}")
    if errs:
        return 1
    print("ok   every self-test job is in the needs of assert-ran")
    return 0


if __name__ == "__main__":
    sys.exit(main())
