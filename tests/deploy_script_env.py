#!/usr/bin/env python3
"""What a script in scripts/ does with the environment it inherits.

    python3 tests/deploy_script_env.py scripts/fly_deploy.sh > own-names

Prints the script's own variable names, one per line: every assignment,
`local`, `declare`, `for`, `read`, `printf -v`, `mapfile`, `getopts`,
`${name:=}` and `(( name = ))` in it. Exit 1,
with a FAIL line on stderr for each, unless the script:

- starts by unsetting every function it inherited. A function the caller
  exported runs in place of any command of that name, `set` and `unset`
  included.
  Those lines pass through posix mode, which turns inherit_errexit on and
  leaves it on (bash 4.4 and later), so they turn it off again.
- unsets each of its own names, and no other, before its first assignment.
  A name the caller exported stays exported with the value the script gives
  it, a `local` included, and reaches every child.
"""
import re
import sys

FIRST = ["POSIXLY_CORRECT=1", "unset -f unset set compgen", "unset -v POSIXLY_CORRECT fn",
         'set -f; for fn in $(compgen -A function); do unset -f -- "$fn"; done', "set +f; unset -v fn",
         "shopt -u inherit_errexit 2>/dev/null || :", "set -euo pipefail"]


def check(label: str, text: str) -> tuple[list[str], list[str]]:
    errs = []
    text = re.sub(r"(?m)^\s*#.*$", "", text)
    if [line for line in text.splitlines() if line.strip()][:len(FIRST)] != FIRST:
        errs.append(f"{label} must start by unsetting every function it inherited: one the caller "
                    "exported would run in place of a command of that name")
    plain = re.sub(r"'[^'\n]*'", "''", text)
    own = set(re.findall(r"(?m)(?:^|[;&|(){]|\b(?:then|do|else)\b)\s*([a-z_][a-z0-9_]*)\+?=", plain))
    for rest in re.findall(r"(?<![\w-])(?:(?:local|declare|typeset|readonly)\s+|(?:read|mapfile|readarray)\s+(?=-))([^;<\n]*)", plain):
        if re.match(r"-[fF]\b", rest):  # declare -f, -F: a function, not a variable
            continue
        rest = re.sub(r'=(?:"[^"]*"|\S*)', "", rest)
        own.update(n for n in re.findall(r"(?:^|\s)([a-z_][a-z0-9_]*)", rest) if n != "_")
    for pair in re.findall(r"\bfor\s+([a-z_][a-z0-9_]*)\s+in\b|\bprintf\s+-v\s+([a-z_][a-z0-9_]*)", plain):
        own.update(n for n in pair if n)
    # getopts NAME, ${name:=...}, (( name = ... )) and (( name++ )) assign too.
    for pair in re.findall(r"\bgetopts\s+\S+\s+([a-z_][a-z0-9_]*)\b|\$\{([a-z_][a-z0-9_]*):?=", plain):
        own.update(n for n in pair if n)
    for expr in re.findall(r"\(\((.*?)\)\)", plain):
        for pair in re.findall(r"(?:^|[,\s(])([a-z_][a-z0-9_]*)\s*(?:[-+*/%&|^]|<<|>>)?=(?!=)"
                               r"|([a-z_][a-z0-9_]*)\s*(?:\+\+|--)|(?:\+\+|--)\s*([a-z_][a-z0-9_]*)", expr):
            own.update(n for n in pair if n)
    first = re.search(r"(?m)^[a-z_][a-z0-9_]*=|^[a-z_][a-z0-9_]*\(\)", text)
    head = text[:first.start()] if first else text
    unset = set(" ".join(re.findall(r"(?m)^unset -v (.*)$", head)).split()) - {"POSIXLY_CORRECT"}
    if own - unset:
        errs.append(f"{label} does not unset its own {sorted(own - unset)} before its first assignment: "
                    "a caller's export of that name would reach every child")
    if unset - own:
        errs.append(f"{label} unsets {sorted(unset - own)}, which it never assigns")
    return sorted(own), errs


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("usage: deploy_script_env.py <script>")
    names, errs = check(sys.argv[1].rsplit("/", 1)[-1], open(sys.argv[1]).read())
    for e in errs:
        print(f"FAIL {e}", file=sys.stderr)
    if errs:
        sys.exit(1)
    for name in names:
        print(name)
