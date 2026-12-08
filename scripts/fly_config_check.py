#!/usr/bin/env python3
"""Refuse a Fly.io config that makes flyctl read a file outside the payload.

    /usr/bin/python3 -I fly_config_check.py PAYLOAD_DIR CONFIG

The config comes from a job that ran the caller's code, and flyctl reads it
on the runner with the token in its environment. A config can name local
files that flyctl uploads to the app, so an absolute path, a `..` segment
or a symlink out of the payload would send a file of the runner's there.

CONFIG is relative to PAYLOAD_DIR and must end in `.toml`: flyctl also
reads JSON and YAML configs, which this check does not parse. The file is
parsed with tomllib; a file that is not TOML is refused. Then every key, at
every depth, is one of:

  host path   HOST_KEYS (`dockerfile`, `ignorefile`, `local_path`): a
              string that is a relative path with no `..` segment, no
              control character and no backslash, and that resolves
              (symlinks followed) inside PAYLOAD_DIR, from the payload root
              and from the config's own directory. A path that does not
              exist passes: flyctl reports it.
  guest path  `guest_path`: a path inside the image, so an absolute one
              with no `..` segment passes. A relative one is read on the
              runner by some sections (`[[statics]]`), so it is held to the
              host path rule.
  refused     REFUSED_KEYS (`machine_config`, `compose`), whatever the
              value: an inline machine config, a machine config file and a
              compose file each name further files (volumes, configs,
              secrets, env files, build contexts) that this check does not
              read.
  not a path  NOT_HOST_KEYS: URL paths and paths on the Machine (`path` of
              a check or of metrics, `url_prefix`, `destination`, ...).
  unknown     any other key whose name looks like a path (it ends in
              `file`, `path`, `dir`, `directory`, `src`, `config` or
              `compose`) is refused, a table by that name too: a key this
              check does not know may be a file flyctl opens.

Keys are matched without regard to case, as flyctl matches them, and a key
that is not ASCII letters, digits, `_` and `-` is refused: Unicode case
folding would let `machine_config` be spelled with U+017F.

A flat table named `env`, `args`, `metadata`, `labels`, `headers` or
`processes` holds the caller's own names (an environment variable, a build
argument, a process group) and is not read; the same name over a nested
table is. The table names under `[checks]` are the caller's too; the tables
are read. A host path that is an http(s) URL is refused: flyctl downloads
it at deploy time, so the file is in no commit.

Exit 0 when the config passes, 1 on a refusal, 2 on usage. Needs Python
3.11 or later (tomllib).
"""
import os
import re
import sys

HOST_KEYS = {"dockerfile", "ignorefile", "local_path"}
REFUSED_KEYS = {"machine_config", "compose"}
# Not files on the runner: a URL path, a path on the Machine.
NOT_HOST_KEYS = {"path", "url_prefix", "destination", "index_document", "tls_server_name"}
PATH_LIKE = re.compile(r"(file|path|dir|directory|src|config|compose)$")
FREE_MAPS = {"env", "args", "metadata", "labels", "headers", "processes"}
# Tables whose keys are the caller's names (a health check's name): the
# names are not settings, the tables under them are still read.
NAMED_TABLES = {"checks"}
# flyctl downloads a `dockerfile` that is an http(s) URL, at deploy time.
URL = re.compile(r"\s*https?:", re.IGNORECASE)
# Every key outside a FREE_MAPS table. flyctl folds case when it matches a
# key to a setting, and Unicode case folding maps letters such as U+017F to
# ASCII: this check lowers ASCII only, so it refuses what it cannot fold.
KEY = re.compile(r"[A-Za-z0-9_-]+")
BAD_CHARS = re.compile(r"[\x00-\x1f\x7f\\]")


def fail(msg):
    print(f"::error::fly_config_check: {msg}", file=sys.stderr)
    sys.exit(1)


def scalars(value):
    """The values a key holds: itself, or the members of a flat list."""
    if isinstance(value, list) and all(not isinstance(v, (dict, list)) for v in value):
        return [(f"[{i}]", v) for i, v in enumerate(value)]
    if isinstance(value, (dict, list)):
        return None
    return [("", value)]


def check_host_path(root, bases, where, value):
    if not isinstance(value, str):
        fail(f"{where} is not a string; it names a local file.")
    if value == "" or BAD_CHARS.search(value):
        fail(f"{where} is empty or holds a control character or a backslash.")
    if URL.match(value):
        fail(f"{where} is a URL. flyctl would download it at deploy time; deploy the file from the commit instead.")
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


def check_guest_path(root, bases, where, value):
    if isinstance(value, str) and value.startswith("/") and not BAD_CHARS.search(value):
        if ".." in value.split("/"):
            fail(f"{where} holds a '..' segment.")
        return
    check_host_path(root, bases, where, value)


def walk(root, bases, where, node, names=False):
    if isinstance(node, list):
        for i, value in enumerate(node):
            walk(root, bases, f"{where}[{i}]", value)
        return
    if not isinstance(node, dict):
        return
    for key, value in node.items():
        here = f"{where}.{key}" if where else str(key)
        if not KEY.fullmatch(str(key)):
            fail(f"the key {ascii(str(key))} under '{where or 'the top level'}' is not letters, digits, _ and -. "
                 "A key in another alphabet can read as a setting to flyctl and as nothing to this check.")
        name = str(key).replace("-", "_").lower()
        if name in REFUSED_KEYS:
            fail(f"{here} is refused: a machine config or a compose file names further files this check does not read. "
                 "Set the Machine in the config's own sections and build from a Dockerfile.")
        if name in FREE_MAPS and isinstance(value, dict) \
                and all(not isinstance(v, (dict, list)) for v in value.values()):
            continue
        if name in HOST_KEYS or name == "guest_path":
            held = scalars(value)
            if held is None:
                fail(f"{here} is a table; it names a local file.")
            for suffix, v in held:
                if name == "guest_path":
                    check_guest_path(root, bases, here + suffix, v)
                else:
                    check_host_path(root, bases, here + suffix, v)
            continue
        if name in NOT_HOST_KEYS and scalars(value) is not None:
            continue
        if names and isinstance(value, dict):
            walk(root, bases, here, value)
            continue
        if PATH_LIKE.search(name) and name not in NOT_HOST_KEYS:
            fail(f"{here} is not a key this check knows, and its name is a path's. "
                 "Only dockerfile, ignorefile and local_path may name a file of the app directory.")
        walk(root, bases, here, value, names=not where and name in NAMED_TABLES)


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
