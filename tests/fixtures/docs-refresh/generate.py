#!/usr/bin/env python3
"""A stand-in for docforge's generate.py, for tests/docs_refresh_verdicts.sh.

    python3 generate.py --repo-path DIR --output-dir DIR [--config FILE] [--only WHICH]

Takes docforge's arguments and finds its config as docforge 0.1.0 does:
--config as given when absolute, else relative to --repo-path; without
--config, the first of docforge's four names in --repo-path. Two keys of
the config steer it, both ones docforge reads:

    project:
      name: ok             what to write into the output directory (see
                           the modes below; any other name is ok)
      description: /path   one JSON line per run goes here: argv, cwd, the
                           whole environment and the real path of the
                           config it read

The output directory is --output-dir, else output.dir of the config under
--repo-path. No provider is contacted and nothing outside the output
directory and the log is written.
"""
import argparse
import json
import os
import sys
from pathlib import Path

import yaml

parser = argparse.ArgumentParser()
parser.add_argument("--config")
parser.add_argument("--repo-path", default=".")
parser.add_argument("--output-dir")
parser.add_argument("--only", choices=["developer", "user", "both"])
args = parser.parse_args()

repo = Path(args.repo_path)
config = None
if args.config:
    config = Path(args.config) if Path(args.config).is_absolute() else repo / args.config
else:
    for name in (".docforge.yml", ".docforge.yaml", "docforge.yml", "docforge.yaml"):
        if (repo / name).exists():
            config = repo / name
            break
settings = (yaml.safe_load(config.read_text(encoding="utf-8")) or {}) if config else {}
project = settings.get("project") or {}
if project.get("description"):
    with open(project["description"], "a", encoding="utf-8") as log:
        log.write(json.dumps({"argv": sys.argv[1:], "cwd": os.getcwd(), "env": dict(os.environ),
                              "config": os.path.realpath(config)}) + "\n")

out = Path(args.output_dir) if args.output_dir else repo / (settings.get("output") or {}).get("dir", "docs")
out.mkdir(parents=True, exist_ok=True)
mode = project.get("name", "ok")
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
