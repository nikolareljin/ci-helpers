#!/usr/bin/env python3
"""A stand-in for docforge's generate.py, for tests/docs_refresh_verdicts.sh.

    python3 generate.py --repo-path DIR --output-dir DIR [--config FILE] [--only WHICH]

Takes docforge's arguments. The config file (--config, relative to
--repo-path, else .docforge.yml there) holds two lines:

    mode: ok        what to write into --output-dir (see MODES)
    log: /path      one JSON line per run goes here: argv, cwd and the
                    whole environment

No provider is contacted and nothing outside --output-dir and the log is
written.
"""
import argparse
import json
import os
import sys
from pathlib import Path

parser = argparse.ArgumentParser()
parser.add_argument("--config")
parser.add_argument("--repo-path", default=".")
parser.add_argument("--output-dir")
parser.add_argument("--only", choices=["developer", "user", "both"])
args = parser.parse_args()

repo = Path(args.repo_path)
settings = {}
for line in (repo / (args.config or ".docforge.yml")).read_text(encoding="utf-8").splitlines():
    key, _, value = line.partition(":")
    settings[key.strip()] = value.strip()
if settings.get("log"):
    with open(settings["log"], "a", encoding="utf-8") as log:
        log.write(json.dumps({"argv": sys.argv[1:], "cwd": os.getcwd(), "env": dict(os.environ)}) + "\n")

out = Path(args.output_dir)
mode = settings.get("mode", "ok")
page = f"# Generated\n\nFor {repo.resolve().name}.\n"
if mode == "fail":
    print("error: Provider 'github' requires an API key.", file=sys.stderr)
    sys.exit(1)
if mode != "nothing":
    (out / "DEVELOPER.md").write_text(page, encoding="utf-8")
    (out / "USER_GUIDE.md").write_text(page, encoding="utf-8")
if mode == "symlink":
    (out / "LINK.md").symlink_to("/etc/passwd")
elif mode == "subdir":
    (out / "sub").mkdir()
    (out / "sub" / "PAGE.md").write_text(page, encoding="utf-8")
elif mode == "script":
    (out / "run.sh").write_text("#!/bin/sh\n", encoding="utf-8")
elif mode == "dotfile":
    (out / ".hidden.md").write_text(page, encoding="utf-8")
elif mode == "empty":
    (out / "EMPTY.md").write_text("", encoding="utf-8")
elif mode == "big":
    (out / "BIG.md").write_text("x" * (6 << 20), encoding="utf-8")
elif mode == "many":
    for n in range(19):
        (out / f"PAGE{n}.md").write_text(page, encoding="utf-8")
