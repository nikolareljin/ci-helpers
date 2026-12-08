#!/usr/bin/env python3
"""Check a Netlify project and the files of a deploy before anything is sent.

    python3 -I netlify_site_check.py project PROJECT_DIR
    /usr/bin/python3 -I netlify_site_check.py check PAYLOAD_DIR

netlify-deploy.yml sends the files of one directory to the Netlify API and
nothing else: no netlify.toml, no function, no edge function, and no build
or plugin runs anywhere.

project  The build job, on working_directory. A site that needs what this
         deploy cannot carry would go live without it, so these are
         refused: a netlify.toml that is not valid TOML or holds
         [[redirects]], [[headers]], [[plugins]] or [[edge_functions]],
         at the top or in a [context.<name>], and a functions or edge
         functions directory with something in it (netlify/functions and
         netlify/edge-functions, and the directories netlify.toml names).
         Reading netlify.toml takes Python 3.11.

check    Both jobs, on the directory that is deployed. Refused: anything
         but regular files and directories, an empty tree, a name that is
         not UTF-8 or holds a control character, a backslash, `#` or `?`
         (Netlify refuses those), a name that starts with a dot other than
         .well-known (stage leaves them out, so one here was not packed by
         it), and a netlify.toml at the top, which Netlify would read as
         the deploy's configuration. Prints files=<n> and bytes=<n>.

Exit 0 passed, 1 refused, 2 usage. `check` runs on the macOS system
Python (3.9).
"""
import os
import re
import sys

BAD_CHARS = re.compile(r"[\x00-\x1f\x7f\\]")
SECTIONS = (
    ("redirects", "[[redirects]]", "Put the rules in a _redirects file in publish_dir."),
    ("headers", "[[headers]]", "Put the rules in a _headers file in publish_dir."),
    ("plugins", "[[plugins]]", "A build plugin runs in a Netlify build only; this deploy runs none."),
    ("edge_functions", "[[edge_functions]]", "Edge functions are not deployed by this workflow."),
)


def fail(msg):
    print(f"::error::netlify_site_check: {msg}", file=sys.stderr)
    sys.exit(1)


def shown(name):
    """A name for a message: printable ASCII, cut short."""
    return re.sub(r"[^\x20-\x7e]", "?", name)[:200]


def holds_something(path):
    try:
        with os.scandir(path) as entries:
            return any(True for _ in entries)
    except NotADirectoryError:
        return True
    except OSError:
        return False


def named_dir(table, key):
    """A directory netlify.toml names, when it is one this check can read."""
    value = table.get(key) if isinstance(table, dict) else None
    if value is None:
        return None
    if not isinstance(value, str) or not value or value.startswith("/") or ".." in value.split("/"):
        fail(f"netlify.toml: {key} is not a relative directory inside the project.")
    return value


def project(root):
    if not os.path.isdir(root):
        fail("working_directory is not a directory.")
    config = {}
    path = os.path.join(root, "netlify.toml")
    if os.path.lexists(path):
        try:
            import tomllib
        except ImportError:
            fail("the project has a netlify.toml, and reading it takes Python 3.11 or later on the build runner "
                 "(python_version sets one up).")
        try:
            with open(path, "rb") as handle:
                config = tomllib.load(handle)
        except (OSError, ValueError) as exc:
            fail(f"netlify.toml cannot be read as TOML: {shown(str(exc))}")
    # The top level, and each [context.<name>]: a deploy context holds the
    # same settings.
    contexts = config.get("context") if isinstance(config.get("context"), dict) else {}
    tables = [("", config)] + [(f"context.{name}.", table) for name, table in sorted(contexts.items())
                               if isinstance(table, dict)]
    dirs = []
    for prefix, table in tables:
        for key, label, hint in SECTIONS:
            if table.get(key):
                label = label.replace("[[", f"[[{prefix}")
                fail(f"netlify.toml holds {shown(label)}, and this deploy sends the files of publish_dir only: "
                     f"netlify.toml is not sent, so they would not apply. {hint}")
        build = table.get("build") if isinstance(table.get("build"), dict) else {}
        functions = table.get("functions") if isinstance(table.get("functions"), dict) else {}
        named = (
            ("functions", named_dir(functions, "directory")),
            ("functions", named_dir(build, "functions")),
            # In a context the build settings sit in the table itself.
            ("functions", named_dir(table, "functions") if prefix and not functions else None),
            ("edge functions", named_dir(build, "edge_functions")),
            ("edge functions", named_dir(table, "edge_functions") if prefix else None),
        )
        dirs += [(label, rel, not prefix) for label, rel in named if rel]
    # The directories Netlify reads when the top level names none.
    for label, rel in (("functions", "netlify/functions"), ("edge functions", "netlify/edge-functions")):
        if not any(found == label and top for found, _, top in dirs):
            dirs.append((label, rel, True))
    for label, rel, _ in dirs:
        if holds_something(os.path.join(root, rel)):
            fail(f"the project has {label} in {shown(rel)}, and this deploy sends the files of publish_dir only: "
                 f"the site would go live without them. Netlify {label} are not deployed by this workflow.")
    return 0


def check(root):
    if os.path.islink(root) or not os.path.isdir(root):
        fail("the payload is not a directory.")
    files = 0
    size = 0
    for base, dirs, names in os.walk(root, followlinks=False):
        rel_base = os.path.relpath(base, root)
        for name in sorted(dirs) + sorted(names):
            full = os.path.join(base, name)
            rel = name if rel_base == "." else f"{rel_base}/{name}"
            try:
                rel.encode("utf-8")
            except UnicodeEncodeError:
                fail(f"the name '{shown(os.fsencode(rel).decode('ascii', 'replace'))}' is not UTF-8.")
            if BAD_CHARS.search(name):
                fail(f"the name '{shown(rel)}' holds a control character or a backslash.")
            if "#" in name or "?" in name:
                fail(f"the name '{shown(rel)}' holds # or ?, which Netlify refuses in a file name. "
                     "Leave it out with payload_excludes.")
            if name.startswith(".") and name != ".well-known":
                fail(f"'{shown(rel)}' starts with a dot. Only .well-known is deployed; the pack step leaves the rest out.")
            if name.startswith("__MACOSX"):
                fail(f"'{shown(rel)}' is a __MACOSX entry; the pack step leaves those out.")
            mode = os.lstat(full).st_mode
            if os.path.islink(full):
                fail(f"'{shown(rel)}' is a symlink. The pack step copies what a link points at; a link is not deployed.")
            if name in dirs:
                if not os.path.isdir(full):
                    fail(f"'{shown(rel)}' is not a directory.")
                continue
            if not os.path.isfile(full) or (mode & 0o170000) != 0o100000:
                fail(f"'{shown(rel)}' is not a regular file.")
            if rel == "netlify.toml":
                fail("publish_dir holds a netlify.toml at the top. Netlify reads a file of that name in a deploy as "
                     "its configuration, and this workflow sends site files only. Leave it out with payload_excludes; "
                     "redirects go in _redirects and headers in _headers.")
            files += 1
            size += os.lstat(full).st_size
    if files == 0:
        fail("there is no file to deploy: publish_dir is empty, or everything in it is left out.")
    print(f"files={files}")
    print(f"bytes={size}")
    return 0


def main(argv):
    if len(argv) == 3 and argv[1] == "project":
        return project(argv[2])
    if len(argv) == 3 and argv[1] == "check":
        return check(argv[2])
    print("usage: netlify_site_check.py project PROJECT_DIR | check PAYLOAD_DIR", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
