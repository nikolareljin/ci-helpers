#!/usr/bin/env python3
"""Refuse a Fly.io config that makes flyctl read a file outside the payload.

    /usr/bin/python3 -I fly_config_check.py PAYLOAD_DIR CONFIG

The config comes from a job that ran the caller's code, and flyctl reads it
on the runner with the token in its environment. A config can name local
files: `[build] dockerfile` and `ignorefile`, `[[files]] local_path` (at
the top level and in any section below it), a compose file, a machine
config file. flyctl uploads what they name, so an absolute path, a `..`
segment or a symlink out of the payload would send a file of the runner's
to the app.

CONFIG is relative to PAYLOAD_DIR and must end in `.toml`: flyctl also
reads JSON and YAML configs, which this check does not parse. The file is
parsed with tomllib; a file that is not TOML is refused. Then, at every
depth, the value of each key in PATH_KEYS must be a string that is a
relative path with no `..` segment, no control character and no
backslash, and that resolves (symlinks followed) inside
PAYLOAD_DIR. `machine_config` may instead be inline JSON (it starts with
`{`). A path that does not exist passes: flyctl reports it. A flat table
named `env`, `args`, `metadata`, `labels` or `headers` holds the caller's
own names and is not read.

Exit 0 when the config passes, 1 on a refusal, 2 on usage. Needs Python
3.11 or later (tomllib).
"""
import os
import re
import sys

# Keys whose value flyctl opens as a local file, by name at any depth, with
# `-` read as `_`. Keys that hold a URL path or a path inside the image
# (`path`, `guest_path`, `url_prefix`) are not here.
PATH_KEYS = {"dockerfile", "ignorefile", "local_path", "machine_config", "compose", "file", "fly_src"}
# Tables whose keys are the caller's own names (an environment variable, a
# build argument, a label), not settings: skipped when every value is a
# scalar, so `[env] FILE = "/etc/app.conf"` passes.
FREE_MAPS = {"env", "args", "metadata", "labels", "headers"}
BAD_CHARS = re.compile(r"[\x00-\x1f\x7f\\]")


def fail(msg):
    print(f"::error::fly_config_check: {msg}", file=sys.stderr)
    sys.exit(1)


def check_path(root, bases, where, value):
    if not isinstance(value, str):
        fail(f"{where} is not a string; it names a local file.")
    if where.rsplit(".", 1)[-1].split("[", 1)[0].replace("-", "_") == "machine_config" and value.lstrip().startswith("{"):
        return
    if value == "" or BAD_CHARS.search(value):
        fail(f"{where} is empty or holds a control character or a backslash.")
    if os.path.isabs(value) or value.startswith("~"):
        fail(f"{where} is an absolute path. A file the deploy reads must be in the app directory, named relative to it.")
    if ".." in value.split("/"):
        fail(f"{where} holds a '..' segment. A file the deploy reads must be in the app directory.")
    # flyctl resolves some of these against its working directory and some
    # against the directory of the config file: both must stay inside.
    for base in bases:
        resolved = os.path.realpath(os.path.join(base, value))
        if resolved != root and not resolved.startswith(root + os.sep):
            fail(f"{where} resolves outside the app directory (through a symlink).")


def walk(root, bases, where, node):
    if isinstance(node, dict):
        for key, value in node.items():
            here = f"{where}.{key}" if where else str(key)
            if str(key).lower() in FREE_MAPS and isinstance(value, dict) \
                    and all(not isinstance(v, (dict, list)) for v in value.values()):
                continue
            if str(key).replace("-", "_").lower() in PATH_KEYS and not isinstance(value, (dict, list)):
                check_path(root, bases, here, value)
            elif str(key).replace("-", "_").lower() in PATH_KEYS and isinstance(value, list) \
                    and all(not isinstance(v, (dict, list)) for v in value):
                for i, v in enumerate(value):
                    check_path(root, bases, f"{here}[{i}]", v)
            else:
                walk(root, bases, here, value)
    elif isinstance(node, list):
        for i, value in enumerate(node):
            walk(root, bases, f"{where}[{i}]", value)


def main(argv):
    if len(argv) != 3:
        print("usage: fly_config_check.py PAYLOAD_DIR CONFIG", file=sys.stderr)
        return 2
    try:
        import tomllib
    except ImportError:
        fail("this Python has no tomllib; the deploy runner needs /usr/bin/python3 3.11 or later to read the config.")
    root = os.path.realpath(argv[1])
    config = argv[2]
    if not os.path.isdir(root):
        fail("PAYLOAD_DIR is not a directory.")
    if not config.lower().endswith(".toml"):
        fail(f"config '{config}' does not end in .toml. Only a TOML config is checked, so only one is deployed.")
    path = os.path.join(root, config)
    if os.path.islink(path) or not os.path.isfile(path):
        fail(f"there is no {config} in the app directory.")
    if os.path.getsize(path) > 1 << 20:
        fail(f"{config} is over 1 MiB; that is not an app config.")
    try:
        with open(path, "rb") as fh:
            doc = tomllib.load(fh)
    except (tomllib.TOMLDecodeError, UnicodeDecodeError) as exc:
        fail(f"{config} is not valid TOML ({exc}).")
    walk(root, sorted({root, os.path.dirname(os.path.realpath(path))}), "", doc)
    print(f"{config}: TOML, and every local file it names is inside the app directory.")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
