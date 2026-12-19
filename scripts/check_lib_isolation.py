#!/usr/bin/env python3
"""The library's scripts run only from a verified copy outside the workspace.

    python3 scripts/check_lib_isolation.py              # this repository
    python3 scripts/check_lib_isolation.py --root DIR   # a tree elsewhere

A library checkout is an `actions/checkout` step whose `path:` starts with
`.ci-helpers-`. It sits in the workspace, where a caller's build or test
step, or a container that mounts the workspace, can rewrite a script before
a later library step runs it, or plant `core.fsmonitor` in its `.git`.

Every workflow and composite action under .github (.yml or .yaml) is read
with PyYAML. In every job, and in a composite action:

  checkout   a run: that names a file under a library checkout
             (`.ci-helpers-*/scripts/`, `.ci-helpers-*/vendor/`) or under
             `$RUNNER_TEMP/ci-helpers-*` fails, except the isolate step,
             and so does an env: or with: value naming a file in a library
             checkout other than under .github/ (a pins file read later, a
             `hashFiles()` cache key);
  isolate    the isolate step runs exactly `/bin/bash --noprofile --norc
             <checkout>/scripts/lib_isolate.sh [<checkout>] [--keep]
             [--vendor]`
             and is the step right after that checkout, or right after a
             step named `Verify ...` that follows it. It carries the
             checkout's `if:`;
  copy       a run: that reads `$LIB` must take LIB and LIB_HASH from the
             env: of the step, as `${{ steps.<id>.outputs.lib }}` and
             `${{ steps.<id>.outputs.hash }}` of an isolate step earlier in
             the same job; read `$LIB` only to copy it to a fresh
             `$run_lib`; compare that copy's hash to LIB_HASH, on a line
             of its own that exits 1, before it uses a file there; run a
             shell script as `/bin/bash` and a Python one as
             `/usr/bin/python3 -I`;
  blanks     the isolate, library and release steps set BLANKS below to ""
             in their env:, which wins over GITHUB_ENV before any shell
             starts;
  env        the isolate step and every step reading `$LIB` use
             `shell: /bin/sh -e {0}` where runs-on names a Linux or macOS
             runner (a bare name is looked up on PATH, GITHUB_PATH entries
             first), `sh` where runs-on is an expression, `bash` on Windows
             and run `set +xv`, refuse an exported BASH_FUNC_*, then
             `exec /usr/bin/env -i PATH=/usr/bin:/bin HOME="$HOME"
             LANG=C.UTF-8 NAME="$NAME"... /bin/bash --noprofile --norc`:
             an allowlist of named variables, never BASH_ENV, SHELLOPTS,
             BASHOPTS, LD_*, GIT_*, CI_HELPERS_* and the like, or
             KEEP_PREFIX with the names to keep, for a step that passes a
             secret on. Library code runs only in the heredoc body that
             bash gets with -c;
  secret     no step passes a secret to env, or to the command env
             starts, as an argument: a $X where X is a step, job or
             workflow env: key with a secrets. or github.token value or a
             SECRET_NAME name, or a secrets. expression; nor hands a
             secrets. or github.token value to any other command as an
             argument (argv_secrets), only in the environment or on stdin;
             a copy of one (U="$S", U="$(f "$S")"), or one fed to xargs
             or a shell, counts too; data through a file is not seen;
  release    a job with an isolate step ends with an always() step that
             makes the read-only copy writable again;
  git        git on a library checkout runs only in the step right after
             that checkout, before any other step can write to its .git;
             git on `$LIB` fails;
  path       a library step sources `$run_lib/scripts/lib_path.sh` before
             its first library script and never sets PATH itself;
             a step whose env: holds a secret (SECRET_VALUE, SECRET_NAME)
             sources it as `lib_path.sh secret`;
  verify     git on a library checkout runs only as `"${genv[@]}"
             GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
             "$git" -c core.fsmonitor= -c core.hooksPath=/dev/null -C <dir>
             rev-parse HEAD`, with git and genv set by GIT_DEF and
             GENV_DEF, under the absolute bash (bare bash where the job
             can run on Windows), with OUTER_BLANKS and no empty GIT_*
             variable;
  action     a `uses: ./.ci-helpers-*/...` step sets OUTER_BLANKS, and only
             the checkout's verify, isolate and library steps, other such
             actions and SHA-pinned actions run between the checkout and it;
             every composite step sets OUTER_BLANKS, names its shell by
             absolute path, calls no bare `bash "..."`, and PowerShell there
             runs with -NoProfile;
  guard      the publication guard runs only as `/bin/bash
             "$run_lib/scripts/publication_guard.sh"` in a library step
             whose isolate step ran with --vendor; that step's run: is the
             fixed text in GUARD_STEP, it sets nothing but name, id, shell,
             env and run (no if:, no continue-on-error), its env: holds
             only LIB, LIB_HASH and the blanks, and no job or workflow env:
             sets a name in GUARD_RUNNER; only library checkouts
             and isolate steps come before it in the job; and `uses:
             ./.ci-helpers-*/.github/actions/publication-guard` fails, since
             that runs the workspace checkout's files;
  workdir    in a job whose defaults.run.working-directory (its own or the
             workflow's) is anything but `${{ github.workspace }}`, a run:
             that names a library checkout (`.ci-helpers-*`) sets
             `working-directory: ${{ github.workspace }}`: the checkout and
             the isolate step's relative path are at the workspace root, so
             from a caller's subdirectory the step exits 127;
  mount      a `docker`/`podman` run: that mounts (`-v`, `--volume`,
             `--mount`) `$LIB`, `ci-helpers-lib` or a library checkout
             fails, and so does a job `container.volumes` entry naming one;
  runner     a GITHUB_* or RUNNER_* variable that a library step's script
             reads, or a scripts/ file it runs or sources reads, is in the
             step's keep list or env -i list: the clean environment drops
             every other name, so `github_release.sh` saw no
             GITHUB_REPOSITORY.
             GITHUB_TOKEN is exempt: only a fallback for GH_TOKEN.

Exit 0 with nothing found, 1 with a finding, 2 on a usage or parse error.
"""
from __future__ import annotations

import argparse
import copy
import functools
import re
import sys
from pathlib import Path

try:
    import yaml
except ImportError:  # pragma: no cover
    print("::error::PyYAML is required (pip install pyyaml)")
    sys.exit(2)

CHECKOUT_DIR = re.compile(r"^\.ci-helpers-[a-z]+$")
EXEC_FROM_CHECKOUT = re.compile(
    r"\.ci-helpers-[a-z]+/(?:scripts|vendor)/|RUNNER_TEMP\}?/ci-helpers-[a-z]+")
ISOLATE = re.compile(
    r"^/bin/bash --noprofile --norc (\.ci-helpers-[a-z]+)/scripts/lib_isolate\.sh"
    r"(?: (\.ci-helpers-[a-z]+))?(?: --keep)?( --vendor)?$")
GUARD = ('case "$(/usr/bin/env)" in *BASH_FUNC_*) echo "::error::an exported shell function '
         'is in the environment; nothing runs."; exit 1 ;; esac')
EXEC_PREFIX = 'exec /usr/bin/env -i PATH=/usr/bin:/bin HOME="$HOME" LANG=C.UTF-8 '
# A step that holds a secret starts the clean bash through KEEP_PREFIX
# instead: a bash that is handed the variable NAMES to keep, drops every
# other exported name with `env -u`, and execs the clean bash. It fails
# closed: the listing must end with a per-run marker printed only after
# `env -0` succeeded, hold PATH, and hold nothing after the marker. An
# entry `env -u` cannot remove (no `=`, or an empty name such as `=C:`)
# also stops it; bash drops those at start-up, so none is expected. A
# secret's value stays in the environment and never becomes an argument,
# where any process of the same user could read it from
# /proc/<pid>/cmdline. tests/keep_env_snippet_test.sh runs it on Linux,
# macOS and Windows.
KEEP_SNIPPET = ('set +xv -f +o posix; export STEP_PATH="$PATH"; keep=($1); shift; u=(); ok=0; seen=0; bad=0; '
                'm="CI_HELPERS_ENV_END.$$.$RANDOM.$RANDOM.$RANDOM"; '
                'while IFS= read -r -d "" e; do if [[ "$ok" == 1 ]]; then bad=1; elif [[ "$e" == "$m" ]]; then ok=1; '
                'elif [[ "$e" != *=* || "$e" == =* ]]; then bad=1; else n="${e%%=*}"; [[ "$n" != PATH ]] || seen=1; k=0; '
                'for a in "${keep[@]}"; do [[ "$n" != "$a" ]] || k=1; done; '
                '[[ "$k" == 1 ]] || u+=(-u "$n"); fi; '
                'done < <(/usr/bin/env -0 && printf "%s\\0" "$m"); '
                '[[ "$ok" == 1 && "$seen" == 1 && "$bad" == 0 ]] || { echo "::error::could not list the environment, or it holds an entry env -u cannot remove; nothing runs."; exit 1; }; '
                'exec /usr/bin/env "${u[@]}" PATH=/usr/bin:/bin LANG=C.UTF-8 "$@"')
# The outer bash starts with the caller's environment. The step's env:
# blanks those start-up names; dropping them by name here as well means a
# missing blank alone lets none of them act.
KEEP_UNSET = ("BASH_ENV", "ENV", "SHELLOPTS", "BASHOPTS", "PS4", "LD_PRELOAD", "LD_LIBRARY_PATH",
              "LD_AUDIT", "DYLD_INSERT_LIBRARIES", "DYLD_LIBRARY_PATH")
KEEP_PREFIX = "".join(("exec /usr/bin/env ", "".join(f"-u {n} " for n in KEEP_UNSET),
                       "/bin/bash --noprofile --norc -c '", KEEP_SNIPPET, "' ci-helpers-env '"))
KEEP_NAME = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")
# `env` started with arguments; every variable after it on the line is an
# argument of env or of the command it starts.
ENV_CMD = re.compile(r"(?:^|[\s;&|(!])(?:/usr/bin/)?env\s")
VAR_REF = re.compile(r'\$\{?([A-Za-z_][A-Za-z0-9_]*)')
SECRET_EXPR = re.compile(r"\$\{\{[^}]*(?:secrets\.|github\.token)")
PAIR = re.compile(r'([A-Za-z_][A-Za-z0-9_]*)="\$([A-Za-z_][A-Za-z0-9_]*)"\s+')
# Names that change how bash, the loader, Python, Perl or git behave, and
# the ones the envelope sets itself. Never passed through.
FORBIDDEN = re.compile(r"^(?:BASH_ENV|ENV|SHELLOPTS|BASHOPTS|PS4|IFS|CDPATH|GLOBIGNORE|"
                       r"BASH_FUNC.*|LD_.*|DYLD_.*|PYTHON.*|PERL.*|GIT_.*|CI_HELPERS_.*|"
                       r"PATH|HOME|LANG|LC_.*)$")
# Set to "" in the env: of every isolate, library and release step. A
# step's env: wins over GITHUB_ENV, so these never reach the outer shell
# (sh, or bash on Windows) that starts before the env -i envelope.
BLANKS = ("BASH_ENV", "ENV", "SHELLOPTS", "BASHOPTS", "PS4", "LD_PRELOAD", "LD_LIBRARY_PATH",
          "LD_AUDIT", "DYLD_INSERT_LIBRARIES", "DYLD_LIBRARY_PATH", "DYLD_FRAMEWORK_PATH",
          "PYTHONPATH", "PYTHONSTARTUP", "PERL5LIB", "PERL5OPT", "RUBYOPT", "NODE_OPTIONS",
          "GIT_DIR", "GIT_CONFIG_PARAMETERS", "GIT_EXEC_PATH")
# The same, less the git variables, for a step that runs git or a library
# action outside the env -i envelope: an empty GIT_DIR stops git outright.
OUTER_BLANKS = tuple(k for k in BLANKS if not k.startswith("GIT_"))
BASH_C = "/bin/bash --noprofile --norc -euo pipefail -c \"$(/bin/cat <<'CI_HELPERS_RUN'"
CHECKOUT_FILE = re.compile(r"\.ci-helpers-[a-z]+/(?!\.github/)[A-Za-z0-9_]")
LIB_USE = re.compile(r"\$\{?LIB\}?/")
# A line of its own that stops the step: not a comment, and no `|| true`.
HASH_CHECK = re.compile(r'^[ \t]*\[\[ "\$now" == "\$LIB_HASH" \]\] \|\| '
                        r'(?:exit 1|\{ echo "[^"\n]*"; exit 1; \})[ \t]*$', re.M)
GIT_LINE = re.compile(r"(?:^|[;&|(\s])git(?:\s|$)")
MOUNT = re.compile(r"(?:\s-v\s|--volume|--mount)")
MOUNT_TARGET = re.compile(r"\$\{?LIB\b|ci-helpers-lib|\.ci-helpers-[a-z]+")
COPY_LINE = '/bin/cp -RP "$LIB/." "$run_lib/"'
RUN_USE = re.compile(r'\$\{?run_lib\}?"?/(?:scripts/|vendor/|[a-z-]+pins\.env)')
STEP_REF = re.compile(r"^\$\{\{\s*steps\.([A-Za-z0-9_-]+)\.outputs\.(lib|hash)\s*\}\}$")
# The runner looks a bare shell name up on PATH with the GITHUB_PATH
# entries first, so `sh` or `bash` can be a caller's file. An absolute path
# is used as is. A Windows runner keeps `bash`: Git Bash lives under
# "C:\Program Files", and the runner splits `shell:` at the first space.
SH = "/bin/sh -e {0}"
BASH = "/bin/bash --noprofile --norc -e -o pipefail {0}"
LIB_PATH_LINE = '. "$run_lib/scripts/lib_path.sh"'
LIB_PATH_SECRET = LIB_PATH_LINE + " secret"
# A step whose env: carries one of these runs its script with PATH limited
# to the trusted links, /usr/bin and /bin (lib_path.sh secret).
SECRET_VALUE = re.compile(r"secrets\.|github\.token")
SECRET_NAME = re.compile(r"TOKEN|PASSWORD|SECRET|LICEN[CS]E|SERIAL")
GIT_DEF = ('git=; for g in /usr/bin/git /mingw64/bin/git.exe /clangarm64/bin/git.exe /cmd/git.exe; do '
           'if [[ -x "$g" ]]; then git="$g"; break; fi; done; [[ -n "$git" ]] || '
           '{ echo "::error::no git at a fixed path"; exit 1; }')
# git runs under `env -i` with a bare PATH; Git Bash's git.exe does not
# start without the Windows environment, so there the git variables are
# dropped one by one instead.
GENV_DEF = ('genv=(/usr/bin/env -i PATH=/usr/bin:/bin); [[ ! -x /usr/bin/cygpath ]] || '
            'genv=(/usr/bin/env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE -u GIT_OBJECT_DIRECTORY '
            '-u GIT_COMMON_DIR -u GIT_CONFIG_PARAMETERS -u GIT_CONFIG_COUNT -u GIT_EXEC_PATH)')
GIT_ANY = re.compile(r'(?:^|[;&|(\s"`])(?:/usr/bin/|/mingw64/bin/)?(?:git|\$\{?git\}?)(?=["\s]|$)')
HARD_GIT = re.compile(r'"\$\{genv\[@\]\}" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null "\$git" -c core\.fsmonitor= '
                      r'-c core\.hooksPath=/dev/null -C (\.ci-helpers-[a-z]+) rev-parse HEAD\)')
# Actions callers run on Windows runners too: their steps keep `bash` and
# pwsh, found on PATH, since no absolute path works on every runner.
CROSS_PLATFORM = {"gitleaks-scan", "gitleaks-diff", "foxguard-scan", "foxguard-diff",
                  "data-safety-scan", "publication-guard", "check-release-tag",
                  "semver-compare", "windows-sign"}
PWSH = "pwsh -NoProfile -NonInteractive -Command \". '{0}'\""
LOCAL_ACTION = re.compile(r"^\./(\.ci-helpers-[a-z]+)/")
# Actions a library step replaces: their script runs from the verified
# copy, so `uses:` of one from a library checkout fails.
MIGRATED_ACTION = re.compile(r"^\./\.ci-helpers-[a-z]+/\.github/actions/(publication-guard)/?$")
GUARD_SCRIPT = re.compile(r"publication_guard\.sh")
GUARD_RUN = '/bin/bash "$run_lib/scripts/publication_guard.sh"'
# The guard step's whole run:, line by line. Any other text could skip the
# installer (`exit 0` above it, an `if false`, a heredoc around the line)
# and still hold GUARD_RUN.
GUARD_STEP = (
    "set +xv",
    GUARD,
    EXEC_PREFIX + 'STEP_PATH="$PATH" LIB="$LIB" LIB_HASH="$LIB_HASH" CI="$CI" '
    'GITHUB_ACTIONS="$GITHUB_ACTIONS" GITHUB_ENV="$GITHUB_ENV" GITHUB_PATH="$GITHUB_PATH" '
    'RUNNER_TEMP="$RUNNER_TEMP" GITLEAKS_BIN="$GITLEAKS_BIN" XDG_CACHE_HOME="$XDG_CACHE_HOME" \\',
    BASH_C,
    '[[ "$LIB_HASH" =~ ^[0-9a-f]{64}$ && -d "$LIB" ]] || { echo "::error::no verified library copy to run from."; exit 1; }',
    '[[ -z "$(/usr/bin/find "$LIB" -type f -perm -u+w -print -quit)" ]] || '
    '{ echo "::error::the library copy is writable again; nothing runs from it."; exit 1; }',
    'run_lib="$(/usr/bin/mktemp -d "$LIB.run.XXXXXX")"',
    """trap '/bin/chmod -R u+w "$run_lib"; /bin/rm -rf -- "$run_lib"' EXIT""",
    COPY_LINE,
    '[[ -z "$(cd "$run_lib" && /usr/bin/find . ! -type f ! -type d -print)" ]] || '
    '{ echo "::error::the library copy holds something other than files and directories."; exit 1; }',
    'if [[ -x /usr/bin/sha256sum ]]; then h=(/usr/bin/sha256sum); else h=(/usr/bin/shasum -a 256); fi',
    'now="$(cd "$run_lib" && export LC_ALL=C && { /usr/bin/find . -type d -print0 | /usr/bin/sort -z | '
    """/usr/bin/xargs -0 /usr/bin/printf 'd %s\\n'; /usr/bin/find . -type f -print0 | /usr/bin/sort -z | """
    """/usr/bin/xargs -0 "${h[@]}"; } | "${h[@]}" | /usr/bin/cut -d' ' -f1)\"""",
    '[[ "$now" == "$LIB_HASH" ]] || '
    '{ echo "::error::the library copy changed since it was verified; nothing runs from it."; exit 1; }',
    LIB_PATH_LINE,
    GUARD_RUN,
    "CI_HELPERS_RUN",
    ')"',
)
# What the guard step may set: anything else could skip it or fail it open.
GUARD_KEYS = {"name", "id", "shell", "env", "run"}
# Names the guard reads from the runner. One set in a job's or workflow's
# env: would point the installer at a caller's gitleaks or files.
GUARD_RUNNER = ("PATH", "HOME", "CI", "GITHUB_ACTIONS", "GITHUB_ENV", "GITHUB_PATH", "RUNNER_TEMP",
                "GITLEAKS_BIN", "XDG_CACHE_HOME")
PINNED = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_./-]+@[0-9a-f]{40}$")


def outer_blanks(name: str, env: dict) -> list[str]:
    errs = []
    missing = [k for k in OUTER_BLANKS if env.get(k) != ""]
    if missing:
        errs.append(f"{name}: env: must set {', '.join(missing)} to \"\"")
    empty_git = [k for k in BLANKS if k.startswith("GIT_") and env.get(k) == ""]
    if empty_git:
        errs.append(f"{name}: env: sets {', '.join(empty_git)} to \"\", which stops git; leave them out")
    return errs


def is_checkout(step: dict) -> str | None:
    uses = str(step.get("uses") or "")
    if not uses.startswith("actions/checkout@"):
        return None
    path = str((step.get("with") or {}).get("path") or "")
    return path if CHECKOUT_DIR.match(path) else None


def logical_lines(run: str) -> list[str]:
    return run.replace("\\\n", " ").splitlines()


def envelope(run: str) -> tuple[list[str], str, str | None, list[str]]:
    """Split a step's run: into the env -i allowlist, the command after it
    and, for a library step, the body bash runs. Returns problems found."""
    errs: list[str] = []
    lines = [ln.strip() for ln in run.strip().split("\n")]
    if lines[:2] != ["set +xv", GUARD]:
        errs.append("does not open with `set +xv` and the BASH_FUNC_ guard")
        return [], "", None, errs
    rest = lines[2:]
    head = ""
    while rest:
        ln = rest.pop(0)
        if ln.endswith("\\"):
            head += ln[:-1]
            continue
        head += ln
        break
    names = []
    if head.startswith(KEEP_PREFIX):
        listed, sep, tail = head[len(KEEP_PREFIX):].partition("'")
        if not sep:
            errs.append("does not close the list of names to keep")
        for n in listed.split():
            if not KEEP_NAME.match(n):
                errs.append(f"keeps {n!r}, which is not a variable name")
            elif FORBIDDEN.match(n) and n not in ("HOME", "STEP_PATH"):
                errs.append(f"passes {n} into the clean environment")
            else:
                names.append(n)
        if "HOME" not in names:
            errs.append("keeps no HOME")
    elif not head.startswith(EXEC_PREFIX):
        errs.append(f"does not start through `{EXEC_PREFIX.strip()}` or `{KEEP_PREFIX}...'`")
        return [], "", None, errs
    else:
        tail = head[len(EXEC_PREFIX):]
    while not head.startswith(KEEP_PREFIX):
        m = PAIR.match(tail)
        if not m:
            break
        n, ref = m.group(1), m.group(2)
        if n == "STEP_PATH" and ref == "PATH":
            names.append(n)
        elif n != ref:
            errs.append(f"passes {n} from ${ref}; each name passes its own value")
        elif FORBIDDEN.match(n):
            errs.append(f"passes {n} into the clean environment")
        else:
            names.append(n)
        tail = tail[m.end():]
    tail = tail.strip()
    body = None
    if tail == BASH_C:
        if "CI_HELPERS_RUN" not in rest:
            errs.append("has no CI_HELPERS_RUN terminator")
        else:
            end = rest.index("CI_HELPERS_RUN")
            body = "\n".join(rest[:end])
            if [x for x in rest[end + 1:] if x] != [')"']:
                errs.append("runs something after the clean bash")
    elif rest and any(rest):
        errs.append("runs something after the exec")
    return names, tail, body, errs


# A command that is a shell builtin or keyword takes its words without a
# new process, so no /proc/<pid>/cmdline shows them. `printf '%s' "$S" |
# tool --password-stdin` and `[[ -z "$S" ]]` are fine; `tool "$S"` is not.
ARGV_SAFE = {"printf", "echo", "[", "[[", "test", "for", "case", "local", "export", "declare",
             "readonly", "read", ":", "]]", "esac", "fi", "done", "in"}
ARGV_LEAD = {"if", "then", "else", "elif", "do", "while", "until", "!", "{", "}", "time", "builtin"}
# A shell reading its script from stdin or a file descriptor runs that
# text as code, so a secret in it becomes the argument of whatever it runs.
SHELLS = {"bash", "sh", "zsh", "dash", "ksh", "source", "."}
ASSIGN = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*(?:\[[^]]*\])?\+?=")
HEREDOC = re.compile(r"<<-?\s*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\1")

TEST_EXPR = re.compile(r"^\$\{\{(.*)\}\}$", re.S)


def is_test(value: str) -> bool:
    """True for `${{ secrets.x != '' }}` and the like: a value that is only
    true or false, where every operand of || and && is a comparison."""
    m = TEST_EXPR.match(value.strip())
    return bool(m) and all(re.search(r"[!=]=", op) for op in re.split(r"\|\||&&", m.group(1)))


def arith_end(line: str, i: int) -> int:
    """The index just past the $(( )) that starts at i."""
    j, depth = i + 3, 2
    while j < len(line) and depth:
        depth += (line[j] == "(") - (line[j] == ")")
        j += 1
    return j


@functools.lru_cache(maxsize=None)
def simple_commands(line: str) -> list[list[str]]:
    """The words of each simple command on a logical line, split at unquoted
    ; | & ( ) and at each $( or backtick, quoted or not, since a command
    substitution starts a command of its own. A heuristic, not a parser."""
    cmds: list[list[str]] = []
    words: list[str] = []
    word = ""
    quote = ""
    nest: list[str] = []
    i = 0

    test = False  # inside [[ ]], where && and || do not end the command

    def end_word() -> None:
        nonlocal word, test
        if word:
            if word == "[[" and all(w in ARGV_LEAD for w in words):
                test = True
            elif word == "]]":
                test = False
            words.append(word)
            word = ""

    def end_cmd() -> None:
        nonlocal words, test
        end_word()
        test = False
        if words:
            cmds.append(words)
        words = []

    while i < len(line):
        c = line[i]
        if quote == "'":
            word += c
            if c == "'":
                quote = ""
        elif c == "\\" and i + 1 < len(line):
            word += line[i:i + 2]
            i += 1
        elif line.startswith("$((", i):
            # Arithmetic, not a command: keep it in the word.
            j = arith_end(line, i)
            word += line[i:j]
            i = j - 1
        elif c == "$" and line[i + 1:i + 2] == "(":
            end_cmd()
            nest.append(quote)
            quote = ""
            i += 1
        elif c == ")" and nest and not quote:
            end_cmd()
            quote = nest.pop()
        elif c == "`":
            end_cmd()
        elif quote == '"':
            word += c
            if c == '"':
                quote = ""
        elif c in "'\"":
            word += c
            quote = c
        elif c in ";|&()":
            end_word()
            if not test:
                end_cmd()
        elif c.isspace():
            end_word()
        elif c == "#" and not word:
            break
        else:
            word += c
        i += 1
    end_cmd()
    return cmds


SSH_LIKE = {"ssh", "scp", "sftp", "rsync"}
# The short options of each that take a value in the next word.
SSH_OPTARG = {"ssh": "BbcDEeFIiJLlmOopQRSWw", "scp": "cDFiJloPS", "sftp": "BbcDFiJloPRSs", "rsync": "eTBM"}


# A host or a path: user@host[:path], each part a name or one $VAR, quoted
# as a whole or not at all. Anything else holding a copy is refused.
_PART = r"(?:[A-Za-z0-9_.-]+|\$[A-Za-z_][A-Za-z0-9_]*|\$\{[A-Za-z_][A-Za-z0-9_]*\})+"
_DEST = rf"{_PART}(?:@{_PART})?(?::[^\s\"'`$;|&<>()]*(?:\$\{{?[A-Za-z_][A-Za-z0-9_]*\}}?[^\s\"'`$;|&<>()]*)*)?"
_PATH = r"(?::[^\s\"'`$;|&<>()]*(?:\$\{?[A-Za-z_][A-Za-z0-9_]*\}?[^\s\"'`$;|&<>()]*)*)?"
DEST = re.compile(rf"{_DEST}|\"{_DEST}\"|\"{_PART}(?:@{_PART})?\"{_PATH}")


def destinations(words: list[str]) -> set[int]:
    """Indexes of the words of an ssh, scp, sftp or rsync command that name
    a host or a path: for ssh only the first operand, since the rest is the
    remote command; for the others each operand. Never an option or its
    value (`-i "$K"`, `-e "ssh -i $K"`, `--rsh=...`)."""
    tool, out, i, opts = words[0], set(), 1, True
    while i < len(words):
        w = words[i].strip("'\"")
        if opts and w == "--":
            opts = False
        elif opts and re.fullmatch(r"\$\{[A-Za-z_][A-Za-z0-9_]*\[[@*]\]\}", w):
            pass  # "${SSH_OPTS[@]}": a list of options, not the host
        elif opts and w.startswith("--") and "=" not in w:
            # A long option may take the next word as its value (rsync --rsh
            # "$CMD"); fail closed and count it as one unless it is an option
            # itself or names a host or path by a literal @ or :.
            nxt = words[i + 1] if i + 1 < len(words) else "-"
            if not nxt.startswith("-") and not re.search(r"[@:]", re.sub(r"\$\{[^}]*\}", "", nxt)):
                i += 1
        elif opts and w.startswith("-") and len(w) > 1:
            if not w.startswith("--"):
                # A cluster: -vi takes the next word, -iKEY and -vikey do not.
                for n, c in enumerate(w[1:], 2):
                    if c in SSH_OPTARG[tool]:
                        if n == len(w):
                            i += 1
                        break
        else:
            if DEST.fullmatch(words[i]):  # user@host[:path], not `--rsh "ssh -i $K"`
                out.add(i)
            if tool == "ssh":
                return out
        i += 1
    return out


DECLARE = {"export", "declare", "local", "readonly", "typeset"}


def code_lines(run: str) -> list[str]:
    """The logical lines of a run: other than the body of a data heredoc,
    which reaches its command on stdin. The library body (CI_HELPERS_RUN)
    is code and is kept. The names an unquoted data heredoc expands are
    put on its first line as a here-string, the stdin they are, so xargs
    and a `$(cat)` on that line see them."""
    out: list[str] = []
    until, expand = None, False
    # The quote and $( ) state the lines above leave open, so a `<<EOF`
    # in a string over several lines is text.
    ctx: list | None = None
    for line in logical_lines(run):
        if until is not None:
            if line.strip() == until:
                until = None
            elif expand:
                names = " ".join("${%s}" % r.group(1) for r in VAR_REF.finditer(line))
                if names:
                    out[-1] += f' <<< "{names}"'
            continue
        doc = heredoc(line, ctx)
        ctx = scan(line, ctx)[0]
        lead = line.split()[0] if line.split() else ""
        # A heredoc a shell reads is its script, and code; quoted, the
        # body is not expanded and holds no secret.
        if doc and doc.group(2) != "CI_HELPERS_RUN" and not (lead in SHELLS and not doc.group(1)):
            until, expand = doc.group(2), not doc.group(1)
        out.append(line)
    return out


def refs(text: str, names: set[str]) -> bool:
    return bool({r.group(1) for r in VAR_REF.finditer(text)} & names)


def tainted(runs: list[list[str]], secrets: set[str]) -> set[str]:
    """secrets plus each variable a run copies one into: `U=$S`, `export
    U="$S"`, `a=("$S")`, `read -r U <<< "$S"`, `for U in $S`, and what
    stdin_copies finds. In any order, so a copy made later in the run
    counts too. Each of runs is the lines of one run, in order."""
    held = set(secrets)
    while True:
        more = set()
        for run in runs:
            more |= stdin_copies(run, held)
        for line in (ln for run in runs for ln in run):
            for words in simple_commands(line):
                while words and words[0] in ARGV_LEAD:
                    words = words[1:]
                lead = words[0] if words else ""
                nameref = False
                if lead in DECLARE:
                    nameref = any(re.fullmatch(r"-[a-zA-Z]*n[a-zA-Z]*", w) for w in words[1:])
                    words = [w for w in words[1:] if not w.startswith("-")]
                prefix = 0
                for w in words:
                    m = ASSIGN.match(w)
                    if not m:
                        break
                    prefix += 1
                    # declare -n R=S makes $R the secret by name, with no $.
                    if refs(w[m.end():], held) or (nameref and w[m.end():].strip("'\"") in held):
                        more.add(re.match(r"[A-Za-z_][A-Za-z0-9_]*", w).group(0))
                # The command after an assignment prefix: `IFS=: read -r a b`.
                if lead not in DECLARE:
                    words = words[prefix:]
                    lead = words[0] if words else ""
                if lead == "printf" and refs(" ".join(words), held):
                    for n, w in enumerate(words):
                        v = re.fullmatch(r"-v(.*)", w)
                        if v:
                            more.add((v.group(1) or (words[n + 1] if n + 1 < len(words) else "")).strip("'\""))
                if lead in READERS | {"for"} and refs(" ".join(words), held):
                    more |= targets(words)
        if more <= held:
            return held
        held |= more


SUBST = "CI_HELPERS_SUBST"
SUBST_HIT = "a command substitution that holds a secret"


def substituted(line: str, held: set[str]) -> str:
    """line with each $( ) or backtick that refers to a held name replaced
    by $CI_HELPERS_SUBST, so its output counts as a copy: `U="$(f "$S")"`
    taints U, and `cmd "$(echo "$S")"` passes it as an argument."""
    out, i = "", 0
    while i < len(line):
        if line.startswith("$((", i):
            j = arith_end(line, i)
            out += line[i:j]
            i = j
            continue
        if line.startswith("$(", i) or line[i] == "`":
            j, depth = i + (2 if line[i] == "$" else 1), 1
            while j < len(line) and depth:
                if line[i] == "`":
                    depth -= line[j] == "`"
                else:
                    depth += (line[j] == "(") - (line[j] == ")")
                j += 1
            if refs(line[i:j], held):
                out += "${" + SUBST + "}"
                i = j
                continue
        out += line[i]
        i += 1
    return out


ALT = re.compile(r"\$\{[A-Za-z_][A-Za-z0-9_]*:?\+([^}$`]*)\}")


# Where a command starts: what comes before a `case` or a ( ) subshell.
CMD_AT = re.compile(r"(?:^|[;&|({!]|(?:^|\s)(?:then|do|else|elif|if|while|until|time))\s*$")
CASE = re.compile(r"case\s")
ESAC = re.compile(r"esac(?![A-Za-z0-9_])")
# What is left of a case pattern after a `|` in it: `b)` of `a|b)`.
PATTERN_END = re.compile(r"\s*[^\s;&|()<>]+\s*\)")


@functools.lru_cache(maxsize=None)
def split(line: str, pipe: bool = False) -> list[str]:
    """line split at each unquoted ; && || or lone &, so each part is one
    pipeline; with pipe, at each | or |& instead, so each part is one
    stage. Not split inside ( ) or { }, nor inside a case that a pipe
    feeds; any other case is split like the rest of the line. A `)` in a
    case that closes no `(` of that case ends a pattern and closes
    nothing, and the `|` of a pattern (`a|b)`) is no pipe."""
    parts, cur, quote, i = [], "", "", 0
    open_: list[str] = []
    while i < len(line):
        c = line[i]
        word = not (cur[-1:].isalnum() or cur[-1:] == "_")
        if quote:
            cur += c
            if c == "\\" and quote == '"' and i + 1 < len(line):
                cur += line[i + 1]
                i += 1
            elif c == quote:
                quote = ""
        elif c == "\\" and i + 1 < len(line):
            cur += line[i:i + 2]
            i += 1
        elif c in "'\"":
            cur += c
            quote = c
        elif word and CASE.match(line, i) and CMD_AT.search(cur):
            cur += c
            open_.append("piped case" if cur[:-1].rstrip().endswith(("|", "|&")) else "case")
        elif word and ESAC.match(line, i) and any(o.endswith("case") for o in open_):
            cur += c
            while not open_.pop().endswith("case"):
                pass
        elif c in "({":
            cur += c
            open_.append(c)
        elif c in ")}":
            cur += c
            if open_ and open_[-1] == "({"[")}".index(c)]:
                open_.pop()
        elif any(o != "case" for o in open_):
            cur += c
        elif (pipe and c == "|" and line[i + 1:i + 2] != "|" and line[i - 1:i] not in (">", "|")
              and not PATTERN_END.match(line, i + 1)):
            parts.append(cur)
            cur = ""
            i += 2 if line[i + 1:i + 2] == "&" else 1
            continue
        elif not pipe and (c == ";" or line.startswith(("&&", "||"), i)
                           or (c == "&" and line[i + 1:i + 2] != ">" and line[i - 1:i] not in "<>|")):
            parts.append(cur)
            cur = ""
            i += 1 if c == ";" or line[i + 1:i + 2] not in "&|" else 2
            continue
        else:
            cur += c
        i += 1
    return parts + [cur]


def lists(line: str) -> list[str]:
    """The pipelines of a line. A line that opens a heredoc is one part:
    the check appends the heredoc's stdin at the end of the line."""
    return [line] if re.search(r"(?<!<)<<(?!<)", line) else split(line)


def has_subst(text: str) -> bool:
    """True when text holds a $( ) or backtick. A $(( )) is arithmetic,
    and only what it holds counts, when its parentheses pair up inside
    and it ends in `))`; otherwise it is a $( ) around a subshell, as in
    `$((cat) )`, which bash runs as a command."""
    i = 0
    while i < len(text):
        if text.startswith("$((", i):
            j, depth = arith_end(text, i), 0
            inner = text[i + 3:j - 2]
            for c in inner:
                depth += (c == "(") - (c == ")")
                if depth < 0:
                    break
            if text[j - 2:j] != "))" or depth:
                return True
            if has_subst(inner):
                return True
            i = j
            continue
        if text.startswith("$(", i) or text[i] == "`":
            return True
        i += 1
    return False


FUNC_DEF = re.compile(r"(?:^|[\s;&|])(?:function\s+([A-Za-z_][\w.:-]*)(?:\s*\(\s*\))?|([A-Za-z_][\w.:-]*)\s*\(\s*\))[\s;]*[{(]")


def sub_functions(text: str) -> set[str]:
    """The names of the functions defined in text whose body holds a
    substitution (`f() { cmd "$(cat)"; }`), or a call to one such function:
    a call reads its caller's stdin."""
    bodies: dict[str, str] = {}
    for m in FUNC_DEF.finditer(text):
        i, depth = m.end() - 1, 0
        for j in range(i, len(text)):
            depth += (text[j] in "{(") - (text[j] in "})")
            if not depth:
                break
        name = m.group(1) or m.group(2)
        bodies[name] = bodies.get(name, "") + " ; " + text[i:j + 1]
    out = {n for n, b in bodies.items() if has_subst(b)}
    while True:
        more = {n for n, b in bodies.items() if calls(b, out)} - out
        if not more:
            return out
        out |= more


def calls(text: str, funcs: set[str]) -> bool:
    """True when a simple command in text runs one of funcs, past its
    keywords and `X=1` assignments."""
    for words in simple_commands(text):
        lead = [w for w in words if w not in ARGV_LEAD and not ASSIGN_WORD.match(w)][:1]
        if lead and lead[0] in funcs:
            return True
    return False


ASSIGN_WORD = re.compile(r"[A-Za-z_][A-Za-z0-9_]*\+?=")


def group_paren(line: str, i: int) -> bool:
    """True when the `(` at line[i] opens a ( ) subshell or a (( ))
    command, whose `)` ends a word; not a `$(`, `$((`, `<(`, `>(` or `a=(`."""
    j = i
    while j and line[j - 1] == "(":
        j -= 1
    return not j or line[j - 1] in " \t;&|"


def comment_at(line: str, i: int, group: bool) -> bool:
    """True when the `#` at line[i] starts a comment, as bash reads it: at
    the line start, after a blank or one of `;&|(<>`, or after a `)` that
    closes a subshell, a (( )) or a case pattern (group). After the `)` of
    `$( )`, `<( )` or `$(( ))` it is text: `echo $(date)#<(` opens a `<(`."""
    prev = line[i - 1:i]
    return not prev or prev in " \t;&|(<>" or (prev == ")" and group)


def scan(line: str, ctx: list | None = None) -> tuple[list, list[bool]]:
    """Read line as bash does, from ctx (the state a line above left, or
    none). Returns the state at its end and, for each character, whether
    it is code: not quoted, escaped or in a comment. Each `$( )` and
    backtick has its own quote state, also inside double quotes; `$'...'`
    escapes `\\'`. A `#` starts a comment where comment_at says so."""
    # One frame per nesting level: [closer, quote, open parens as
    # (is a `<(`, is a group) pairs].
    ctx = copy.deepcopy(ctx) if ctx else [["", "", []]]
    code = [False] * len(line)
    # Whether the last `)` closed a subshell, a (( )) or a case pattern.
    group = False
    i = 0
    while i < len(line):
        c, top = line[i], ctx[-1]
        code[i] = not top[1]
        if top[1] == "'":
            top[1] = "" if c == "'" else "'"
        elif c == "\\":
            code[i] = False
            i += 1
        elif top[1] == "$'":
            top[1] = "" if c == "'" else "$'"
        elif top[1] == '"' and c == '"':
            top[1] = ""
        elif line.startswith("$(", i):
            ctx.append([")", "", []])
            i += 1
        elif c == "`" and not line[i + 1:].strip() and line[i - 1:i].isspace():
            # A pwsh line continuation, as in a `shell: pwsh` step.
            pass
        elif c == "`":
            if top[0] == "`" and not top[1]:
                ctx.pop()
            else:
                ctx.append(["`", "", []])
        elif top[1]:
            pass
        elif line.startswith("$'", i):
            top[1] = "$'"
            i += 1
        elif c in "'\"":
            top[1] = c
        elif c == "#" and comment_at(line, i, group):
            code[i] = False
            break
        elif c == "(":
            top[2].append((line[i - 1:i] == "<", group_paren(line, i)))
        elif c == ")":
            if top[2]:
                group = top[2].pop()[1]
            elif top[0] == ")":
                ctx.pop()
                group = False
            else:
                group = True
        i += 1
    return ctx, code


def heredoc(line: str, ctx: list | None = None) -> re.Match | None:
    """The first heredoc opener on line that is code, from ctx: not one
    quoted or in a comment (`echo "<<EOF"`), nor a here-string."""
    code = scan(line, ctx)[1]
    for i in range(len(line) - 1):
        if code[i] and code[i + 1] and line.startswith("<<", i) and line[i - 1:i] != "<" and line[i + 2:i + 3] != "<":
            m = HEREDOC.match(line, i)
            if m:
                return m
    return None


def open_psub(line: str, known: bool = True) -> bool:
    """True when line leaves a `<(` process substitution, a quote, a `$( )`
    or a backtick open, so the next line belongs to it. A `#` at a word
    start is a comment: `echo "<(" #<(` joins nothing. Not known: the line
    may start inside a heredoc or a context opened above, so an open quote
    or `$( )` counts only when the line holds a `<(`."""
    ctx = scan(line)[0]
    psub = any(p for frame in ctx for p, _ in frame[2])
    rest = len(ctx) > 1 or bool(ctx[0][1])
    # A heredoc opener leaves its `$(` and quote open until the lines below
    # its body: `"$(cat <<EOF`. Only a `<(` it leaves open joins.
    if heredoc(line):
        return psub
    return psub or (rest and (known or "<(" in line))


OPENS = {"while", "until", "for", "select", "if", "case", "{"}
ENDS = {"done", "fi", "esac", "}"}


def stdin_subst(lines: list[str], held: set[str]) -> bool:
    """True when a command substitution can read a held name back from
    stdin: a pipeline that holds both, a pipe that ends one line and the
    line after it, or a loop, if, case, { } group or ( ) subshell whose
    body holds one and whose pipe or redirection holds the name (`while
    true; do cmd "$(cat)"; done <<< "$S"`), on one line or over several."""
    joined: list[str] = []
    # After a heredoc the quote state of a line is not known: its body and
    # the `)"` that closes a `"$(cat <<EOF` are split from their opener.
    # known: no heredoc before joined[-1] starts; seen: none so far.
    known = seen = True
    for line in braced(tuple(lines)):
        # A pipe at a line end, or a `<(`, quote or `$(` left open, carries on below.
        if joined and (re.search(r"(?<!\|)\|&?\s*$", joined[-1]) or (
                open_psub(joined[-1], known))):
            joined[-1] += " " + line
        else:
            joined.append(line)
            known = seen
        seen = seen and not heredoc(line)
    # A `<(`, quote or `$(` never closed is not a script bash runs: refuse it.
    if joined and open_psub(joined[-1], known):
        return True
    funcs = sub_functions(" ; ".join(joined))

    def subst(text: str) -> bool:
        # A call to a function whose body holds a substitution is one.
        return has_subst(text) or calls(text, funcs)
    # Each open compound command: the stages that pipe into it, and
    # whether its body holds a substitution.
    frames: list[list] = []
    for line in joined:
        for part in lists(line):
            if subst(part) and re.search(r"\||<<<|<\s*<\(", part) and refs(part, held):
                return True
            stages = split(part, pipe=True)
            for n, stage in enumerate(stages):
                for words in simple_commands(stage):
                    words = spaced(words)
                    k = 0
                    while k < len(words) and words[k] in ARGV_LEAD | OPENS | ENDS:
                        w = words[k]
                        if w in OPENS:
                            frames.append([" | ".join(stages[:n]), False])
                        elif w in ENDS and frames:
                            feed, sub = frames.pop()
                            tail = " ".join(spaced(words[k + 1:]))
                            # simple_commands moves a `< <(...)` out of words.
                            if "<" in tail:
                                tail += " " + " ".join(stage.split("<(")[1:])
                            if sub and refs(feed + " " + tail, held):
                                return True
                            # With no stdin of its own it reads the outer one.
                            if sub and frames and not feed and "<" not in tail:
                                frames[-1][1] = True
                        k += 1
                if subst(stage) and frames:
                    frames[-1][1] = True
    return False


READERS = {"read", "mapfile", "readarray"}
# A compound command and the word that ends it. Its body shares its stdin.
CLOSER = {"while": "done", "until": "done", "for": "done", "select": "done", "if": "fi", "case": "esac",
          "{": "}"}


def targets(words: list[str]) -> set[str]:
    """The names a read, mapfile or for command sets."""
    return {w for w in words[1:] if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", w) and w != "in"}


def redirected(words: list[str], stage: str, held: set[str]) -> bool | None:
    """None when words redirect no stdin; else whether that stdin (a
    here-string or a process substitution) refers to a held name."""
    if not any(w.startswith("<") for w in words):
        return None
    return refs(" ".join(words), held) or any(feeds(sub, held) for sub in stage.split("<(")[1:])


SPLIT_BEFORE = re.compile(r"[A-Za-z0-9_./-]+|\}")


def spaced(words: list[str]) -> list[str]:
    """words with a redirection written onto a plain word split off it:
    `done<<<"$S"` is `done`, `<<<"$S"`. Only after a literal word or a
    lone `}`: in `${U:-x<<<$S}` the `<<<` is text of the expansion, and
    the whole word is one argument."""
    out: list[str] = []
    for w in words:
        at = w.find("<")
        out += [w[:at], w[at:]] if at > 0 and SPLIT_BEFORE.fullmatch(w[:at]) else [w]
    return out


def feeds(stage: str, held: set[str]) -> bool:
    """True when a pipeline stage refers to a held name, other than in
    the env prefix of a command (`T="$S" cmd`) or as the destination of
    ssh and its kin."""
    for words in simple_commands(stage):
        while words and words[0] in ARGV_LEAD:
            words = words[1:]
        n = next((n for n, w in enumerate(words) if not ASSIGN.match(w)), 0)
        words = words[n:]
        dest = destinations(words) if words and words[0] in SSH_LIKE else set()
        if any(refs(w, held) for n, w in enumerate(words) if n not in dest):
            return True
    return False


@functools.lru_cache(maxsize=None)
def braced(lines: tuple[str, ...]) -> list[str]:
    """lines with each ( ) subshell written as a { } group, over line
    ends too, so stdin_copies has one kind of group to follow, and with
    no comment. $( ), <( ), (( )), a=( ), f() and a case pattern's `)`
    stay as they are."""
    out: list[str] = []
    open_: list[str] = []
    # Whether the last `)` closed a subshell, a (( )) or a case pattern.
    group = False
    for line in lines:
        cur, quote, i = "", "", 0
        while i < len(line):
            c = line[i]
            word = not (cur[-1:].isalnum() or cur[-1:] == "_")
            if quote:
                cur += c
                if c == "\\" and quote == '"' and i + 1 < len(line):
                    cur += line[i + 1]
                    i += 1
                elif c == quote:
                    quote = ""
            elif c == "\\" and i + 1 < len(line):
                cur += line[i:i + 2]
                i += 1
            elif c in "'\"":
                cur += c
                quote = c
            elif c == "#" and comment_at(line, i, group):
                break
            elif word and CASE.match(line, i) and CMD_AT.search(cur):
                cur += c
                open_.append("case")
            elif word and ESAC.match(line, i) and "case" in open_:
                cur += c
                while open_.pop() != "case":
                    pass
            elif c == "(":
                sub = CMD_AT.search(cur) and line[i + 1:i + 2] not in ("(", ")") and line[i - 1:i] != "("
                open_.append("sub" if sub else "group" if group_paren(line, i) else "other")
                cur += " { " if sub else c
            elif c == ")" and open_ and open_[-1] != "case":
                kind = open_.pop()
                group = kind != "other"
                cur += " ; } " if kind == "sub" else c
            elif c == ")":
                cur += c
                group = True
            else:
                cur += c
            i += 1
        out.append(cur)
    return out


def stdin_copies(lines: list[str], held: set[str]) -> set[str]:
    """Each name a read, mapfile or readarray sets from a stdin that holds
    a held name: its own here-string or process substitution, the pipe it
    is on (`printf %s "$S" | while read -r l`), or the pipe or redirection
    of the loop, if, case, { } group or ( ) subshell around it (`done <<<
    "$S"`), also when that ends on a later line."""
    out: set[str] = set()
    # Each open compound command: its closing word, its piped stdin (None
    # without a pipe, else whether the pipe holds a held name), the names
    # read inside it from a stdin not known yet, and the stage it opens in.
    frames: list[list] = []

    def close(word: str, rest: list[str], stage: str) -> None:
        nonlocal out
        at = next((n for n in range(len(frames) - 1, -1, -1) if frames[n][0] == word), None)
        if at is None:
            return
        _, piped, names, _ = frames[at]
        del frames[at:]
        own = redirected(rest, stage, held)
        if own is None:
            own = piped
        if own:
            out |= names
        elif own is None and frames:
            frames[-1][2] |= names

    # The pipe a line ends on (`printf %s "$S" |`), for the next line:
    # None without one, else whether it holds a held name.
    carry: bool | None = None
    for at, line in enumerate(braced(tuple(lines))):
        # Split at each ; also on a heredoc's line: the here-string that
        # code_lines put at its end stays with the last command.
        for m, part in enumerate(split(line)):
            fed = bool(carry) and m == 0
            for n, stage in enumerate(split(part, pipe=True)):
                piped = fed if n or (m == 0 and carry is not None) else None
                here = (at, m, n)
                for words in simple_commands(stage):
                    words = spaced(words)
                    k = 0
                    while k < len(words) and words[k] in ARGV_LEAD:
                        if words[k] in CLOSER:
                            frames.append([CLOSER[words[k]], piped, set(), here])
                        elif words[k] == "}":
                            close("}", words[k + 1:], stage)
                        k += 1
                    words = words[k:]
                    while words and ASSIGN.match(words[0]):
                        words = words[1:]
                    lead = words[0] if words else ""
                    if lead in CLOSER:
                        frames.append([CLOSER[lead], piped, set(), here])
                    elif lead in ("done", "fi", "esac"):
                        close(lead, words[1:], stage)
                    elif lead in READERS:
                        own = redirected(words[1:], stage, held)
                        # A compound command that opens in this stage is
                        # on the same pipe, and its end can redirect it
                        # (`cat f | while read -r l; do :; done <<< "$S"`).
                        if own is None and not (frames and frames[-1][3] == here):
                            own = piped
                        if own:
                            out |= targets(words)
                        elif own is None and frames:
                            frames[-1][2] |= targets(words)
                fed = fed or feeds(stage, held)
        if line.strip():
            carry = fed if re.search(r"(?<!\|)\|&?\s*$", line) else None
    return out


def argv_secrets(run: str, secrets: set[str]) -> list[str]:
    """Each secret name, or a secrets. expression, that a run: hands to an
    external command as an argument, also by way of a copy (`U=$S; cmd
    "$U"`) or xargs. A here-string (`cmd <<< "$S"`) is stdin and is fine."""
    found: list[str] = []
    code = code_lines(run)
    # Each line as written, and again with each substitution that holds a
    # secret replaced, so both its own commands and its output are seen.
    # Until no new copy turns up: a copy can hold a substitution of a copy.
    held: set[str] = set()
    while True:
        subs = [substituted(line, held | secrets) for line in code]
        lines = code + [s for s in subs if s not in code]
        more = tainted([code] if subs == code else [code, subs], secrets | {SUBST})
        if more == held:
            break
        held = more
    secrets = secrets | {SUBST}
    # A substitution on a pipeline that sends a secret down a pipe or a
    # here-string can read it back (`printf %s "$S" | cmd "$(cat)"`).
    if stdin_subst([substituted(line, held) for line in code], held):
        found.append("a secret on stdin next to a command substitution")
    for line in lines:
        cmds = simple_commands(line)
        # A substitution left on a line that sends a secret down a pipe or
        # a here-string can read it back (`printf %s "$S" | cmd "$(cat)"`).
        if refs(line, held) and any(w and w[0].rsplit("/", 1)[-1] in SHELLS and all(
                a.startswith(("-", "<")) or a == "/dev/stdin" for a in w[1:]) for w in cmds):
            found += [h for h in ["a secret run through a shell"] if h not in found]
        if any(w and w[0] == "xargs" for w in cmds) and refs(line, held):
            found += [h for h in ["a secret through xargs"] if h not in found]
        for words in cmds:
            # `done<<<"$S"` and `tool<<<"$S"` are stdin, as with a space.
            words = spaced(words)
            while words and words[0] in ARGV_LEAD:
                words = words[1:]
            while words and ASSIGN.match(words[0]):
                words = words[1:]
            if not words or words[0].strip("'\"") in ARGV_SAFE:
                continue
            # Each argument by its index, with ${S:+word} read as word: it
            # expands to word, never to the value of S.
            kept: dict[int, str] = {}
            skip = False
            for n, w in enumerate(words):
                if skip:
                    skip = False
                elif w == "<<<":
                    skip = True
                elif not w.startswith("<<<"):
                    kept[n] = ALT.sub(r"\1", w)
            args = " ".join(kept.values())
            # ssh and its kin take the destination only as an argument, so a
            # user@host copied from secrets is let through there; a secret
            # itself, or a copy in an option or the remote command, is not.
            names = {r.group(1) for r in VAR_REF.finditer(args)} & secrets
            dest = destinations(words) if words[0] in SSH_LIKE else set()
            for n, w in kept.items():
                if n not in dest:
                    names |= {r.group(1) for r in VAR_REF.finditer(w)} & held
            hit = sorted(SUBST_HIT if n == SUBST else n for n in names)
            if SECRET_EXPR.search(args):
                hit.append("a secrets. or github.token expression")
            found += [h for h in hit if h not in found]
    return found


def check_steps(where: str, steps: list, container: dict | None, windows: bool = False,
                dynamic: bool = False, outer_env: dict | None = None) -> list[str]:
    # A runs-on with an expression can be a Windows runner, where /bin/sh is
    # not a path the runner can start: those jobs keep the bare names.
    env_shell = "bash" if windows else ("sh" if dynamic else SH)
    git_shell = "bash" if (windows or dynamic) else BASH
    errors: list[str] = []
    checkouts: dict[int, str] = {}
    isolates: dict[str, int] = {}
    with_vendor: set[str] = set()
    for i, step in enumerate(steps):
        if not isinstance(step, dict):
            continue
        d = is_checkout(step)
        if d:
            checkouts[i] = d

    def checkout_before(i: int) -> tuple[int, str] | None:
        if i - 1 in checkouts:
            return i - 1, checkouts[i - 1]
        prev = steps[i - 1] if i >= 1 else None
        if (i - 2 in checkouts and isinstance(prev, dict)
                and str(prev.get("name") or "").startswith("Verify")):
            return i - 2, checkouts[i - 2]
        return None

    for i, step in enumerate(steps):
        if not isinstance(step, dict):
            continue
        name = f"{where} step {i + 1} ({step.get('name') or step.get('uses') or 'run'})"
        run = str(step.get("run") or "")
        env = step.get("env") or {}
        if not isinstance(env, dict):
            env = {}
        uses = str(step.get("uses") or "")
        if re.search(r"\.ci-helpers-[a-z]+/(?:scripts|vendor)/", uses):
            errors.append(f"{name}: uses a library file from the workspace checkout")

        # A secret never reaches env as an argument: /proc/<pid>/cmdline
        # shows it to every process of the runner's user until the exec.
        # The job's and the workflow's env: reach the step too.
        secrets = {k for k, v in {**(outer_env or {}), **env}.items()
                   if SECRET_VALUE.search(str(v)) or SECRET_NAME.search(str(k))}
        for line in logical_lines(run):
            m = ENV_CMD.search(line)
            if not m:
                continue
            args = line[m.end() - 1:]
            refs = {r.group(1) for r in VAR_REF.finditer(args)}
            leaked = sorted(refs & secrets)
            if SECRET_EXPR.search(args):
                leaked.append("a secrets. or github.token expression")
            for s in leaked:
                errors.append(f"{name}: passes {s} to env as an argument, which /proc/<pid>/cmdline shows; "
                              f"keep it by name with KEEP_PREFIX (docs/SECURITY.md)")

        # Nor to any other command: an argument is in the process list, and
        # tools echo their command line into logs and error messages. Only
        # a value read from secrets. or github.token counts here; an input
        # is in the run log already.
        held = {k for k, v in {**(outer_env or {}), **env}.items()
                if SECRET_VALUE.search(str(v)) and not is_test(str(v))}
        for s in argv_secrets(run, held):
            errors.append(f"{name}: passes {s} to a command as an argument, where the process list and "
                          f"its logs show it; hand it over in the environment or on stdin")

        shell = str(step.get("shell") or "")
        env_names, tail, body, env_errs = envelope(run) if "lib_isolate.sh" in run or "LIB" in env else ([], "", None, [])
        iso = ISOLATE.match(tail) if "lib_isolate.sh" in run else None
        if "lib_isolate.sh" in run and not iso:
            errors.append(f"{name}: lib_isolate.sh runs only inside the env -i envelope, right after its checkout")
            for e in env_errs:
                errors.append(f"{name}: {e}")
        if iso:
            for e in env_errs:
                errors.append(f"{name}: {e}")
            if shell != env_shell:
                errors.append(f"{name}: shell must be `{env_shell}` here (`{SH}` where runs-on names a Linux or macOS runner)")
            missing = [k for k in BLANKS if env.get(k) != ""]
            if missing:
                errors.append(f"{name}: env: must set {', '.join(missing)} to \"\"")
            if sorted(env_names) != ["GITHUB_OUTPUT", "RUNNER_TEMP", "WF_SHA"]:
                errors.append(f"{name}: the isolate step passes exactly WF_SHA, RUNNER_TEMP and GITHUB_OUTPUT")
            src = iso.group(2) or ".ci-helpers-scripts"
            near = checkout_before(i)
            if not near or near[1] != src or iso.group(1) != src:
                errors.append(f"{name}: lib_isolate.sh must run from {src} in the step right after its checkout")
            elif str(steps[near[0]].get("if") or "") != str(step.get("if") or ""):
                errors.append(f"{name}: the isolate step must carry its checkout's if:")
            if step.get("id"):
                isolates[str(step["id"])] = i
                if iso.group(3):
                    with_vendor.add(str(step["id"]))
            else:
                errors.append(f"{name}: the isolate step needs an id: for LIB and LIB_HASH")
            continue

        if EXEC_FROM_CHECKOUT.search(run):
            errors.append(f"{name}: runs a library file from the workspace checkout, not the verified copy")
        for key in ("env", "with"):
            vals = step.get(key) if isinstance(step.get(key), dict) else {}
            for k, v in vals.items():
                if CHECKOUT_FILE.search(str(v)):
                    errors.append(f"{name}: {key}.{k} reads a file from the workspace checkout, not the verified copy")

        hardened = False
        for line in logical_lines(run):
            if not (GIT_LINE.search(line) or GIT_ANY.search(line)):
                continue
            if re.search(r"\$\{?LIB\b", line):
                errors.append(f"{name}: runs git on the library copy")
            m = re.search(r"(?:-C\s+|--git-dir[= ]|--work-tree[= ]|cd\s+)\"?(\.ci-helpers-[a-z]+)", line)
            if m:
                near = i - 1 in checkouts and checkouts[i - 1] == m.group(1)
                if not near:
                    errors.append(f"{name}: runs git on {m.group(1)} later than the step right after its checkout")
                if not HARD_GIT.search(line) or HARD_GIT.search(line).group(1) != m.group(1):
                    errors.append(f"{name}: git on {m.group(1)} runs as `\"${{genv[@]}}\" "
                                  f"GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null "
                                  f"\"$git\" -c core.fsmonitor= -c core.hooksPath=/dev/null -C {m.group(1)} rev-parse HEAD`")
                hardened = True
        if hardened:
            lines = [ln.strip() for ln in logical_lines(run)]
            if GENV_DEF not in lines:
                errors.append(f"{name}: sets genv only as `{GENV_DEF}`")
            if GIT_DEF not in lines or any(re.match(r"(?:export\s+)?git=", ln) and ln != GIT_DEF for ln in lines):
                errors.append(f"{name}: sets git only as `{GIT_DEF}`")
            if any(GIT_LINE.search(ln) for ln in lines if ln != GIT_DEF):
                errors.append(f"{name}: runs git through PATH in the step that checks a library checkout")
            if shell != git_shell:
                errors.append(f"{name}: shell must be `{git_shell}` here (`{BASH}` where runs-on names a Linux or macOS runner)")
            errors += outer_blanks(name, env)

        # An action from a library checkout runs from the workspace: nothing
        # but the checkout's own checks, library steps and pinned actions
        # may run between the checkout and the action.
        mig = MIGRATED_ACTION.match(uses)
        if mig:
            errors.append(f"{name}: {mig.group(1)} runs from the workspace checkout; run `{GUARD_RUN}` "
                          f"in a library step instead")

        # The publication guard: from the verified copy, and first in the
        # job, so no other step has touched PATH, GITHUB_ENV or the copy.
        if GUARD_SCRIPT.search(run):
            code = [ln.strip() for ln in logical_lines(body or "") if GUARD_SCRIPT.search(ln)]
            if "LIB" not in env or not code or any(ln != GUARD_RUN for ln in code):
                errors.append(f"{name}: the publication guard runs only as `{GUARD_RUN}` in a library step")
            if tuple(ln.strip() for ln in run.strip().split("\n")) != GUARD_STEP:
                errors.append(f"{name}: the guard step's run: is not the fixed text (GUARD_STEP in "
                              f"scripts/check_lib_isolation.py); copy the step from another writer job")
            extra = sorted(set(step) - GUARD_KEYS)
            if extra:
                errors.append(f"{name}: the guard step sets {', '.join(extra)}; it runs every time and its "
                              f"failure stops the job, so it holds only name, id, shell, env and run")
            extra = sorted(set(env) - {"LIB", "LIB_HASH"} - set(BLANKS))
            if extra:
                errors.append(f"{name}: the guard step's env: sets {', '.join(extra)}; it holds only LIB, "
                              f"LIB_HASH and the blanks")
            outer = sorted(set(outer_env or {}) & set(GUARD_RUNNER))
            if outer:
                errors.append(f"{name}: the job's or workflow's env: sets {', '.join(outer)}, which the "
                              f"publication guard reads from the runner")
            m = STEP_REF.match(str(env.get("LIB") or "").strip())
            if m and m.group(1) in isolates and m.group(1) not in with_vendor:
                errors.append(f"{name}: steps.{m.group(1)} must isolate with --vendor for the publication guard")
            for k in range(i):
                st = steps[k]
                if not isinstance(st, dict) or k in checkouts or k in isolates.values():
                    continue
                errors.append(f"{name}: step {k + 1} ({st.get('name') or st.get('uses') or 'run'}) runs before "
                              f"the publication guard; its checkout and isolate step come first in the job")

        la = LOCAL_ACTION.match(uses)
        if la:
            errors += outer_blanks(name, env)
            src = [k for k in checkouts if k < i and checkouts[k] == la.group(1)]
            if not src:
                errors.append(f"{name}: no checkout of {la.group(1)} earlier in this job")
            else:
                for k in range(max(src) + 1, i):
                    st = steps[k]
                    if not isinstance(st, dict):
                        continue
                    su = str(st.get("uses") or "")
                    sr = str(st.get("run") or "")
                    ok = (LOCAL_ACTION.match(su) or PINNED.match(su)
                          or ("lib_isolate.sh" in sr) or "LIB" in (st.get("env") or {})
                          or (str(st.get("name") or "").startswith("Verify") and GIT_DEF in sr))
                    if not ok:
                        errors.append(f"{name}: step {k + 1} ({st.get('name') or su or 'run'}) runs between the "
                                      f"checkout of {la.group(1)} and this action; check it out again right before")

        for line in logical_lines(run):
            if re.search(r"\b(?:docker|podman)\b", line) and MOUNT.search(line) and MOUNT_TARGET.search(line):
                errors.append(f"{name}: mounts the library into a container")

        if LIB_USE.search(run) or "LIB" in env:
            for e in env_errs:
                errors.append(f"{name}: {e}")
            if shell != env_shell:
                errors.append(f"{name}: shell must be `{env_shell}` here (`{SH}` where runs-on names a Linux or macOS runner)")
            missing = [k for k in BLANKS if env.get(k) != ""]
            if missing:
                errors.append(f"{name}: env: must set {', '.join(missing)} to \"\"")
            if not {"LIB", "LIB_HASH"} <= set(env_names):
                errors.append(f"{name}: LIB and LIB_HASH must pass into the clean environment")
            if body is None:
                errors.append(f"{name}: library code runs only in the clean bash's body")
                body = ""
            ids = set()
            for key, want in (("LIB", "lib"), ("LIB_HASH", "hash")):
                m = STEP_REF.match(str(env.get(key) or "").strip())
                if not m or m.group(2) != want:
                    errors.append(f"{name}: {key} must be ${{{{ steps.<isolate id>.outputs.{want} }}}} in the step env")
                else:
                    ids.add(m.group(1))
            if len(ids) == 1:
                sid = ids.pop()
                if sid not in isolates or isolates[sid] >= i:
                    errors.append(f"{name}: steps.{sid} is not an isolate step earlier in this job")
            elif ids:
                errors.append(f"{name}: LIB and LIB_HASH come from different steps")
            for line in logical_lines(body):
                if LIB_USE.search(line) and line.strip() != COPY_LINE:
                    errors.append(f"{name}: reads $LIB directly; copy it to a fresh run_lib and check that")
            first = RUN_USE.search(body)
            chk = HASH_CHECK.search(body)
            cp = body.find(COPY_LINE)
            if cp < 0 or not chk or chk.start() < cp:
                errors.append(f"{name}: does not copy $LIB to run_lib and compare its hash to LIB_HASH")
            elif first and chk.start() > first.start():
                errors.append(f"{name}: uses run_lib before comparing its hash to LIB_HASH")
            blines = [LIB_PATH_LINE if ln.strip() == LIB_PATH_SECRET else ln.strip() for ln in logical_lines(body)]
            secret = any(SECRET_VALUE.search(str(v)) or SECRET_NAME.search(k) for k, v in env.items())
            if secret and LIB_PATH_LINE in blines and LIB_PATH_SECRET not in [ln.strip() for ln in logical_lines(body)]:
                errors.append(f"{name}: holds a secret; use `{LIB_PATH_SECRET}`, which drops the step's PATH")
            if any(re.search(r"(?:^|[\s;])(?:export\s+)?PATH=", ln) for ln in blines):
                errors.append(f"{name}: sets PATH itself; `{LIB_PATH_LINE}` gives the step's PATH back")
            uses_script = [n for n, ln in enumerate(blines)
                           if '"$run_lib/scripts/' in ln and ln != LIB_PATH_LINE]
            if uses_script:
                if LIB_PATH_LINE not in blines:
                    errors.append(f"{name}: runs a library script without `{LIB_PATH_LINE}` first")
                if LIB_PATH_LINE in blines and blines.index(LIB_PATH_LINE) > uses_script[0]:
                    errors.append(f"{name}: `{LIB_PATH_LINE}` comes after the first library script")
            for line in logical_lines(body):
                if line.strip() in (LIB_PATH_LINE, LIB_PATH_SECRET):
                    continue
                if re.search(r'"\$run_lib/scripts/[^"]*\.sh"', line) and not re.search(r'(?:^|\s)/bin/bash "\$run_lib/scripts/', line):
                    errors.append(f"{name}: a library shell script runs as /bin/bash, not through PATH")
                if re.search(r'"\$run_lib/scripts/[^"]*\.py"', line) and "/usr/bin/python3 -I " not in line:
                    errors.append(f"{name}: a library Python script runs as /usr/bin/python3 -I")

    # The copies are read-only; a job that made one releases it in an
    # always() step, so a self-hosted runner can clear its _temp.
    for sid in isolates:
        ok = False
        for st in steps[isolates[sid] + 1:]:
            if not isinstance(st, dict) or "always()" not in str(st.get("if") or ""):
                continue
            env = st.get("env") if isinstance(st.get("env"), dict) else {}
            names = [k for k, v in env.items() if str(v).replace(" ", "") == "${{steps.%s.outputs.lib}}" % sid]
            text = str(st.get("run") or "")
            if names and "/bin/chmod -R u+w" in text and any(f'"${n}"' in text for n in names):
                ok = True
                if str(st.get("shell") or "") != env_shell:
                    errors.append(f"{where}: the release step's shell must be `{env_shell}`")
                missing = [k for k in BLANKS if env.get(k) != ""]
                if missing:
                    errors.append(f"{where}: the release step's env: must set {', '.join(missing)} to \"\"")
        if not ok:
            errors.append(f"{where}: no always() step makes steps.{sid}'s copy writable again for the runner's cleanup")

    if isinstance(container, dict):
        for v in container.get("volumes") or []:
            if MOUNT_TARGET.search(str(v)):
                errors.append(f"{where}: container.volumes mounts the library")
    return errors


WORKSPACE = re.compile(r"^\$\{\{\s*github\.workspace\s*\}\}$")
CHECKOUT_NAME = re.compile(r"\.ci-helpers-[a-z]+")


def default_workdir(job: dict, doc: dict) -> str:
    for d in (job, doc):
        run = (d.get("defaults") or {}).get("run") if isinstance(d.get("defaults"), dict) else None
        if isinstance(run, dict) and run.get("working-directory") is not None:
            return str(run["working-directory"])
    return ""


def check_workdir(where: str, job: dict, doc: dict) -> list[str]:
    """A run: naming a library checkout runs from the workspace root."""
    wd = default_workdir(job, doc).strip()
    if not wd or WORKSPACE.match(wd):
        return []
    errors = []
    for n, st in enumerate(job.get("steps") or []):
        if not isinstance(st, dict) or not isinstance(st.get("run"), str):
            continue
        if not CHECKOUT_NAME.search(st["run"]):
            continue
        if not WORKSPACE.match(str(st.get("working-directory") or "").strip()):
            errors.append(f"{where}: step {n + 1} ({st.get('name') or 'run'}) names a library checkout but runs "
                          f"in the job's default working-directory '{wd}'; set "
                          f"`working-directory: ${{{{ github.workspace }}}}`")
    return errors


# Runner variables a library script reads. The runner sets them, but the
# env -i envelope passes only the names a step lists.
RUNNER_READ = re.compile(r"(?:\$\{?|printenv\s+|process\.env\.|(?:environ\.get\(\s*|environ\[|getenv\(\s*|process\.env\[)\\?[\"'])"
                         r"((?:GITHUB|RUNNER)_[A-Z0-9_]+)")
RUNNER_SET = re.compile(r"(?:^|[\s;(])(?:export |local |declare -[a-zA-Z]+ |readonly )?((?:GITHUB|RUNNER)_[A-Z0-9_]+)\+?=", re.M)
# A file the script runs or sources by a path ending in its name
# (`$run_lib/scripts/x.sh`, `"$LIB_SCRIPTS/x.sh"`), read from scripts/.
# Vendored script-helpers files are a separate tree and are not followed.
SCRIPT_REF = re.compile(r"([^\s\"'()=;|&]*/)([A-Za-z0-9_]+\.(?:sh|py|js|mjs|cjs))\b")
RUNNER_EXEMPT = {"GITHUB_TOKEN"}
ROOT = Path(".")


def runner_reads(text: str, seen: set[str]) -> set[str]:
    """Runner variables `text` reads, with the scripts/ files it runs or
    sources, less the ones a script assigns itself."""
    # A name counts as the script's own only when it is assigned before its
    # first read: `echo "$GITHUB_SHA"; GITHUB_SHA=1` still needs the runner's,
    # and so does a `docker run --env GITHUB_WORKSPACE=...` after the read.
    first_read: dict[str, int] = {}
    for m in RUNNER_READ.finditer(text):
        first_read.setdefault(m.group(1), m.start())
    first_set: dict[str, int] = {}
    for m in RUNNER_SET.finditer(text):
        first_set.setdefault(m.group(1), m.start())
    read = {v for v, at in first_read.items() if first_set.get(v, len(text) + 1) > at}
    for where, name in SCRIPT_REF.findall(text):
        if "script-helpers/" in where:
            continue
        f = ROOT / "scripts" / name
        if name in seen or not f.is_file():
            continue
        seen.add(name)
        read |= runner_reads(f.read_text(encoding="utf-8", errors="replace"), seen)
    return read


def check_runner_vars(where: str, steps: list) -> list[str]:
    errs: list[str] = []
    for n, st in enumerate(steps):
        if not isinstance(st, dict) or not isinstance(st.get("run"), str):
            continue
        run = st["run"]
        if not run.strip().startswith("set +xv") or "$run_lib/" not in run:
            continue
        names, _tail, body, bad = envelope(run)
        if bad or body is None:
            continue
        missing = runner_reads(body, set()) - set(names) - RUNNER_EXEMPT
        for v in sorted(missing):
            errs.append(f"{where}: step {n + 1} ({st.get('name') or 'run'}) runs a script that reads {v}, "
                        f"which the clean environment drops; keep it by name")
    return errs


def check_file(path: Path) -> list[str]:
    try:
        doc = yaml.safe_load(path.read_text(encoding="utf-8"))
    except yaml.YAMLError as e:
        return [f"{path}: cannot parse: {e}"]
    if not isinstance(doc, dict):
        return []
    errors: list[str] = []
    jobs = doc.get("jobs")
    if isinstance(jobs, dict):
        for jid, job in jobs.items():
            if isinstance(job, dict) and isinstance(job.get("steps"), list):
                ro = str(job.get("runs-on") or "")
                outer = {**(doc.get("env") if isinstance(doc.get("env"), dict) else {}),
                         **(job.get("env") if isinstance(job.get("env"), dict) else {})}
                errors += check_steps(f"{path}: job {jid}", job["steps"], job.get("container"),
                                      "windows" in ro.lower() and "${{" not in ro, "${{" in ro, outer)
                errors += check_workdir(f"{path}: job {jid}", job, doc)
                errors += check_runner_vars(f"{path}: job {jid}", job["steps"])
    runs = doc.get("runs")
    if isinstance(runs, dict) and isinstance(runs.get("steps"), list):
        errors += check_steps(f"{path}: composite", runs["steps"], None)
        errors += check_runner_vars(f"{path}: composite", runs["steps"])
        # Every composite step: an absolute shell, since the runner looks a
        # bare name up on PATH, and the blanks, since the caller's GITHUB_ENV
        # reaches it otherwise.
        for n, st in enumerate(runs["steps"]):
            if not isinstance(st, dict) or "run" not in st:
                continue
            env = st.get("env") if isinstance(st.get("env"), dict) else {}
            sh = str(st.get("shell") or "")
            if path.parent.name in CROSS_PLATFORM:
                if sh not in ("bash", PWSH):
                    errors.append(f"{path}: composite step {n + 1} ({st.get('name') or 'run'}) of an action "
                                  f"that runs on Windows uses `bash` or `{PWSH}`")
            elif not sh.startswith("/"):
                errors.append(f"{path}: composite step {n + 1} ({st.get('name') or 'run'}) runs under `{sh}`, "
                              f"which the runner looks up on PATH; give the shell by absolute path")
            if re.search(r'(?:^|[\s;&|(])bash "', str(st.get("run"))):
                errors.append(f"{path}: composite step {n + 1} ({st.get('name') or 'run'}) runs bash through PATH")
            errors += outer_blanks(f"{path}: composite step {n + 1} ({st.get('name') or 'run'})", env)
            if re.search(r"pwsh|powershell", sh, re.I) and "-NoProfile" not in sh:
                errors.append(f"{path}: composite step {n + 1} ({st.get('name') or 'run'}) runs PowerShell "
                              f"without -NoProfile")
    return errors


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--root", default=".", help="repository root (default: .)")
    args = ap.parse_args(argv)
    global ROOT
    ROOT = Path(args.root)
    gh = ROOT / ".github"
    if not gh.is_dir():
        print(f"::error::no .github directory under {args.root}")
        return 2
    files = sorted(p for p in gh.rglob("*") if p.suffix in (".yml", ".yaml") and p.is_file())
    errors: list[str] = []
    for p in files:
        errors += check_file(p)
    for e in errors:
        print(f"::error::{e}")
    if errors:
        print(f"{len(errors)} finding(s): library scripts must run from the verified copy (docs/SECURITY.md).")
        return 1
    print(f"ok: {len(files)} files, every library script runs from a verified copy")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
