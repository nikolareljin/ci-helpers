#!/usr/bin/env python3
"""Start a Python script again with an allowlisted environment.

    <python> -I clean_exec.py SCRIPT [ARG...]

scripts/docs_refresh.sh starts docforge through this. SCRIPT runs with the
same interpreter (`-E -s`: no PYTHON* variable, no user site directory) and
an environment of PATH, HOME, LANG, GITHUB_ACTION_PATH and DOCFORGE_API_KEY,
each only when set. Every other entry is dropped here, by the interpreter,
whatever its name: a shell cannot unset a name with a dot or a dash.

Exit 2 on usage; otherwise the exit status is SCRIPT's.
"""
import os
import sys

KEEP = ("PATH", "HOME", "LANG", "GITHUB_ACTION_PATH", "DOCFORGE_API_KEY")


def main(argv):
    if len(argv) < 2:
        print("usage: clean_exec.py SCRIPT [ARG...]", file=sys.stderr)
        return 2
    env = {name: os.environ[name] for name in KEEP if name in os.environ}
    os.execve(sys.executable, [sys.executable, "-E", "-s"] + argv[1:], env)
    return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
