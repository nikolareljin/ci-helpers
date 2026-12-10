#!/usr/bin/env python3
"""What a script in scripts/ does with the environment it inherits.

    python3 tests/deploy_script_env.py scripts/fly_deploy.sh > own-names
    python3 tests/deploy_script_env.py --inputs inputs.txt sample.sh

Prints the script's own variable names, one per line: every assignment,
`local`, `declare`, `for`, `read`, `printf -v`, `mapfile`, `getopts`, `let`,
`name[i]=`, `${name:=}` and `(( name = ))` in it; here-document text is not
read. An upper-case name counts when the
script keeps it (`NAME=x`, `export NAME=x`, `local NAME`), not when it is
set for one command only (`NAME=x cmd`) or listed as an input. Exit 1,
with a FAIL line on stderr for each, unless the script:

- starts by unsetting every function it inherited. A function the caller
  exported runs in place of any command of that name, `set` and `unset`
  included.
  Those lines pass through posix mode, which turns inherit_errexit on and
  leaves it on (bash 4.4 and later), so they turn it off again.
- unsets each of its own names, and no other, before its first assignment.
  A name the caller exported stays exported with the value the script gives
  it, a `local` included, and reaches every child.
- unsets none of the upper-case names it lists as inputs in
  tests/script_env_inputs.txt (a value its caller passes in, such as PATH or
  a workflow `env:` entry), and lists no input it never assigns.
"""
from __future__ import annotations

import os
from pathlib import Path
import re
import sys

FIRST = ["POSIXLY_CORRECT=1", "unset -f unset set compgen", "unset -v POSIXLY_CORRECT fn",
         'set -f; for fn in $(compgen -A function); do unset -f -- "$fn"; done', "set +f; unset -v fn",
         "shopt -u inherit_errexit 2>/dev/null || :", "set -euo pipefail"]


INPUTS = os.path.join(os.path.dirname(os.path.abspath(__file__)), "script_env_inputs.txt")
END = set("\n;&|)}#")


def load_inputs(path: str = INPUTS) -> dict[str, set[str]]:
    """script.sh NAME... per line; `#` starts a comment."""
    inputs: dict[str, set[str]] = {}
    for n, line in enumerate(Path(path).read_text().splitlines(), 1):
        words = line.split("#", 1)[0].split()
        if not words:
            continue
        if not words[0].endswith(".sh") or len(words) < 2 or words[0] in inputs \
                or any(not re.fullmatch(r"[A-Z_][A-Z0-9_]*", w) for w in words[1:]):
            sys.exit(f"{path}:{n}: expected one line per script: <script>.sh NAME [NAME...]")
        inputs[words[0]] = set(words[1:])
    return inputs


def skip(s: str, i: int, close: str = "") -> int:
    """Index after the shell word, or the quoted or bracketed run, at s[i]."""
    while i < len(s):
        c = s[i]
        if close and c == close:
            return i + 1
        if not close and (c in " \t<>" or c in END):
            return i
        if c == "\\":
            i += 2
        elif c == "'" and close != '"':
            i = s.find("'", i + 1) + 1 or len(s)
        elif c == '"' and close != '"':
            i = skip(s, i + 1, '"')
        elif s.startswith("$(", i) or s.startswith("${", i):
            i = skip(s, i + 2, ")" if s[i + 1] == "(" else "}")
        elif c == "(" and close != '"':
            i = skip(s, i + 1, ")")
        else:
            i += 1
    return i


def blank_quoted(plain: str) -> str:
    """The text with what is inside double quotes on one line blanked."""
    # `echo "(X=1)"` assigns nothing. A run that does not close on its line
    # is left as it is.
    chars, i = list(plain), 0
    while i < len(plain):
        if plain[i] == "\\":
            i += 2
        elif plain[i] == '"' and "\n" not in plain[i:(j := skip(plain, i + 1, '"'))]:
            chars[i + 1:j - 1] = " " * (j - i - 2)
            i = j
        else:
            i += 1
    return "".join(chars)


def drop_heredocs(text: str) -> str:
    """The text without the body of each here-document: `cat <<EOF` text assigns nothing."""
    out, delim, strip = [], None, False
    for line in text.split("\n"):
        if delim is not None:
            if (line.lstrip("\t") if strip else line) == delim:
                delim = None
            out.append("")
            continue
        out.append(line)
        # A `<<` inside single quotes starts nothing.
        for m in re.finditer(r"(?<!<)<<(-?)[ \t]*(['\"]?)([A-Za-z_]\w*)\2|'[^'\n]*'", line):
            # `(( a<<b ))` and `$(( a<<b ))` shift, they start nothing.
            if m.group(3) and line[:m.start()].count("((") <= line[:m.start()].count("))"):
                delim, strip = m.group(3), m.group(1) == "-"
                break
    return "\n".join(out)


def kept_upper(plain: str) -> set[str]:
    """Upper-case names a statement made only of assignments keeps."""
    kept = set()
    for m in re.finditer(r"(?m)(?:^|[;&|){]|(?<!=)\(|\b(?:then|do|else)\b)[ \t]*(?=[A-Za-z_]\w*(?:\[[^]\n]*\])?\+?=)", plain):
        i, names = m.end(), []
        while (a := re.compile(r"([A-Za-z_]\w*)(?:\[[^]\n]*\])?\+?=").match(plain, i)):
            names.append(a.group(1))
            i = skip(plain, a.end())
            while i < len(plain) and plain[i] in " \t":
                i += 1
        if i >= len(plain) or plain[i] in END:
            kept.update(n for n in names if re.fullmatch(r"[A-Z_][A-Z0-9_]*", n) and re.search("[A-Z]", n))
    return kept


def check(label: str, text: str, inputs: set[str] | None = None) -> tuple[list[str], list[str]]:
    errs = []
    text = drop_heredocs(re.sub(r"(?m)^\s*#.*$", "", text))
    if [line for line in text.splitlines() if line.strip()][:len(FIRST)] != FIRST:
        errs.append(f"{label} must start by unsetting every function it inherited: one the caller "
                    "exported would run in place of a command of that name")
    plain = re.sub(r"'[^'\n]*'", "''", text)
    quiet = blank_quoted(plain)
    upper = kept_upper(quiet)
    # `export NAME` alone keeps the caller's value; `local NAME` alone empties it.
    for word, rest in re.findall(r"(?<![\w-])(local|declare|typeset|readonly|export)\s+((?:\\\n|[^;<\n])*)", quiet):
        if re.match(r"-[fF]\b", rest):
            continue
        rest = re.sub(r'=(?:"[^"]*"|\S*)', "=", rest.replace("\\\n", " "))
        upper.update(n for n, eq in re.findall(r"(?:^|\s)([A-Z_][A-Z0-9_]*)(=?)", rest)
                     if re.search("[A-Z]", n) and (eq or word != "export"))
    own = set(re.findall(r"(?m)(?:^|[;&|(){]|\b(?:then|do|else)\b)\s*([a-z_][a-z0-9_]*)(?:\[[^]\n]*\])?\+?=", plain))
    # The same forms with an upper-case name, outside quotes; a plain
    # assignment is kept_upper's.
    for name_re, found, src in ((r"[a-z_][a-z0-9_]*", own, plain), (r"[A-Z_][A-Z0-9_]*", upper, quiet)):
        for rest in re.findall(r"(?<![\w-])(?:(?:local|declare|typeset|readonly)\s+|(?:read|mapfile|readarray)\s+(?=-)"
                             r"|(?m:^|[;&|({]|\b(?:then|do|else|while|until|if)\b)[ \t]*(?:read|mapfile|readarray)[ \t]+)([^;<\n]*)", src):
            if re.match(r"-[fF]\b", rest):  # declare -f, -F: a function, not a variable
                continue
            rest = re.sub(r'=(?:"[^"]*"|\S*)', "", rest)
            found.update(n for n in re.findall(r"(?:^|\s)(" + name_re + r")", rest) if n != "_")
        for pair in re.findall(r"\bfor\s+(" + name_re + r")\s+in\b|\bprintf\s+-v\s+(" + name_re + r")"
                          r"|(?m:^|[;&|({]|\b(?:then|do|else)\b)[ \t]*let[ \t]+(" + name_re + r")\b", src):
            found.update(n for n in pair if n)
        # getopts NAME, ${name:=...}, (( name = ... )) and (( name++ )) assign too.
        # ${NAME:=...} assigns inside double quotes as well.
        for pair in re.findall(r"\bgetopts\s+\S+\s+(" + name_re + r")\b|\$\{(" + name_re + r"):?=", plain):
            found.update(n for n in pair if n)
        for expr in re.findall(r"\(\((.*?)\)\)", src):
            for pair in re.findall(r"(?:^|[,\s(])(" + name_re + r")\s*(?:[-+*/%&|^]|<<|>>)?=(?!=)"
                                   r"|(" + name_re + r")\s*(?:\+\+|--)|(?:\+\+|--)\s*(" + name_re + r")", expr):
                found.update(n for n in pair if n)
    # `export NAME=x`, `readonly NAME=x` and `declare NAME=x` assign too.
    first = re.search(r"(?m)^(?:(?:export|readonly|declare|typeset)(?:\s+-\w+)*\s+)?(?!POSIXLY_CORRECT=)"
                      r"[A-Za-z_]\w*=|^[A-Za-z_]\w*\(\)", text)
    head = text[:first.start()] if first else text
    unset = set(" ".join(re.findall(r"(?m)^unset -v (.*)$", head)).split()) - {"POSIXLY_CORRECT"}
    late = set(" ".join(re.findall(r"(?m)^unset -v (.*)$", text[len(head):])).split())
    if late & (own | upper) - unset:
        errs.append(f"{label} unsets {sorted(late & (own | upper) - unset)} only after its first assignment: "
                    "the caller's value is in use until then, and the script's own value is lost after")
    inputs = inputs or set()
    upper = {n for n in upper if re.search("[A-Z]", n)} - {"POSIXLY_CORRECT"}
    if own - unset:
        errs.append(f"{label} does not unset its own {sorted(own - unset)} before its first assignment: "
                    "a caller's export of that name would reach every child")
    if upper - unset - inputs:
        errs.append(f"{label} assigns {sorted(upper - unset - inputs)} but neither unsets it before its first "
                    "assignment nor lists it as an input in tests/script_env_inputs.txt")
    if unset & inputs:
        errs.append(f"{label} unsets {sorted(unset & inputs)}, which it lists as an input: the caller's value is lost")
    if inputs - upper:
        errs.append(f"{label} lists {sorted(inputs - upper)} as an input in tests/script_env_inputs.txt "
                    "but never assigns it: take it off the list")
    own |= upper - inputs
    if unset - own:
        errs.append(f"{label} unsets {sorted(unset - own)}, which it never assigns")
    return sorted(own), errs


if __name__ == "__main__":
    args = sys.argv[1:]
    inputs_file = INPUTS
    if args[:1] == ["--inputs"] and len(args) == 3:
        inputs_file, args = args[1], args[2:]
    if len(args) != 1:
        sys.exit("usage: deploy_script_env.py [--inputs FILE] <script>")
    label = args[0].rsplit("/", 1)[-1]
    names, errs = check(label, open(args[0]).read(), load_inputs(inputs_file).get(label))
    for e in errs:
        print(f"FAIL {e}", file=sys.stderr)
    if errs:
        sys.exit(1)
    for name in names:
        print(name)
