#!/usr/bin/env bash
# SCRIPT: lib_isolate.sh
# DESCRIPTION: Move the library checkout out of the workspace before any
#              caller step can touch it. The workflow step starts it with
#              `/usr/bin/env -i PATH=/usr/bin:/bin ... /bin/bash --noprofile
#              --norc`, so nothing a caller left in GITHUB_ENV or GITHUB_PATH
#              reaches it, and every tool here is called by absolute path.
#              Checks the checkout is at job.workflow_sha by reading its
#              .git/HEAD (no git binary runs, so no hook, fsmonitor or config),
#              copies scripts/ and the pins files (and, with --vendor,
#              vendor/script-helpers) to a fresh directory under RUNNER_TEMP,
#              refuses anything that is not a regular file or a
#              directory, records a sha256 over the listing and the content,
#              makes files and directories read-only, and removes the
#              checkout. Later steps copy the copy to a fresh directory, hash
#              that, and run only from it (see docs/SECURITY.md).
#              This is defence in depth: the control is that a step holding
#              a secret or a write token runs in a job with no caller step.
# USAGE: /usr/bin/env -i PATH=/usr/bin:/bin HOME="$HOME" WF_SHA=<40 hex> \
#          RUNNER_TEMP=... GITHUB_OUTPUT=... /bin/bash --noprofile --norc \
#          .ci-helpers-scripts/scripts/lib_isolate.sh [<dir>] [--keep] [--vendor]
#        lib_isolate.sh -h|--help prints this text.
#        Run from the workspace root, in the step right after the checkout.
#        <dir> is the checkout (default .ci-helpers-scripts). --keep leaves
#        it in place, for a checkout that also holds a composite action the
#        job uses next (`uses:` only reads the workspace). --vendor copies
#        vendor/script-helpers too, for scripts/publication_guard.sh; the
#        checkout must hold it.
# ENVIRONMENT:
#   WF_SHA         job.workflow_sha (required).
#   RUNNER_TEMP    Parent of the copy (required).
#   GITHUB_OUTPUT  Receives lib=<copy>, hash=<64 hex> and pins=<sha256 of
#                  toolchain-pins.env> when set.
# EXIT: 0 on success, 1 on any refusal.
# ----------------------------------------------------
# Functions the caller exported, before the first command: one named as a
# command this script starts, or as `set`, would run in place of it. The
# assignment turns posix mode on, where `unset` is the builtin whatever
# functions exist. The loop runs with it off again: bash 3.2 in posix mode
# does not unset a name with a hyphen. Posix mode turns inherit_errexit on
# and leaves it on (bash 4.4 and later; 3.2 has no such option), so it is
# turned off again.
POSIXLY_CORRECT=1
unset -f unset set compgen
unset -v POSIXLY_CORRECT fn
set -f; for fn in $(compgen -A function); do unset -f -- "$fn"; done
set +f; unset -v fn
shopt -u inherit_errexit 2>/dev/null || :
set -euo pipefail

# This script's own variables first: one the caller exported under the same
# name would stay exported and hand its value to every child.
unset -v arg f got h hash head keep lib pins src tmp_root vendor
unset -v LC_ALL

export LC_ALL=C

fail() { echo "::error::$*"; exit 1; }

src=".ci-helpers-scripts"
keep=0
vendor=0
for arg in "$@"; do
  case "$arg" in
    --keep) keep=1 ;;
    --vendor) vendor=1 ;;
    -h|--help) /usr/bin/sed -n '2,/^# -----/{/^# -----/d;s/^# \{0,1\}//;p;}' "${BASH_SOURCE[0]}"; exit 0 ;;
    .ci-helpers-[a-z]*) src="$arg" ;;
    *) fail "lib_isolate.sh: unknown argument '$arg'" ;;
  esac
done
[[ "$src" =~ ^\.ci-helpers-[a-z]+$ ]] || fail "lib_isolate.sh: '$src' is not a library checkout"

[[ "${WF_SHA:-}" =~ ^[0-9a-f]{40}$ ]] || fail "job.workflow_sha is '${WF_SHA:-}', not a commit SHA."
[[ -n "${RUNNER_TEMP:-}" ]] || fail "RUNNER_TEMP is not set."
[[ -d "$src" && ! -L "$src" ]] || fail "$src is missing or a symlink."

# The commit comes from .git/HEAD, not from git: the checkout is detached
# at a SHA, so HEAD holds exactly that SHA, which is what `git rev-parse
# HEAD` returns. No git binary is located or run, so this works the same
# under `env -i` on Linux, macOS and Git Bash, where git.exe lives outside
# /usr/bin and does not start without the Windows environment. Nothing but
# the SHA is accepted: a symbolic ref, a gitdir file or a symlink fails.
head="$src/.git/HEAD"
[[ -d "$src/.git" && ! -L "$src/.git" && -f "$head" && ! -L "$head" ]] \
  || fail "$src/.git/HEAD is missing or not a regular file."
got="$(/bin/cat -- "$head")"
[[ "$got" == "$WF_SHA" ]] || fail "checked out '$got', expected $WF_SHA."

tmp_root="$RUNNER_TEMP"
if [[ -x /usr/bin/cygpath ]]; then
  tmp_root="$(/usr/bin/cygpath -u "$RUNNER_TEMP")"
fi
lib="$(/usr/bin/mktemp -d "${tmp_root}/ci-helpers-lib.XXXXXX")"
/bin/cp -RP "$src/scripts" "$lib/scripts"
for f in toolchain-pins.env scanner-pins.env; do
  if [[ -f "$src/$f" && ! -L "$src/$f" ]]; then
    /bin/cp "$src/$f" "$lib/$f"
  fi
done
if [[ "$vendor" == 1 ]]; then
  [[ -d "$src/vendor/script-helpers" && ! -L "$src/vendor" && ! -L "$src/vendor/script-helpers" ]] \
    || fail "$src/vendor/script-helpers is missing or a symlink."
  /bin/mkdir "$lib/vendor"
  /bin/cp -RP "$src/vendor/script-helpers" "$lib/vendor/script-helpers"
fi
if [[ "$keep" == 0 ]]; then
  /bin/rm -rf -- "${PWD:?}/$src"
fi

# Only regular files and directories: the hash reads file content, so a
# link, fifo or device would run or read something it never covered.
if [[ -n "$(cd "$lib" && /usr/bin/find . ! -type f ! -type d -print)" ]]; then
  fail "the library copy holds something other than files and directories; refusing it."
fi

# The same listing and hash every later step computes inline: each
# directory by path, then each file by content and path.
if [[ -x /usr/bin/sha256sum ]]; then h=(/usr/bin/sha256sum); else h=(/usr/bin/shasum -a 256); fi
hash="$(cd "$lib" && { /usr/bin/find . -type d -print0 | /usr/bin/sort -z | /usr/bin/xargs -0 /usr/bin/printf 'd %s\n'; /usr/bin/find . -type f -print0 | /usr/bin/sort -z | /usr/bin/xargs -0 "${h[@]}"; } | "${h[@]}" | /usr/bin/cut -d' ' -f1)"
[[ "$hash" =~ ^[0-9a-f]{64}$ ]] || fail "could not hash the library copy."

# The toolchain pins alone, for a cache key that changes with them.
pins=""
if [[ -f "$lib/toolchain-pins.env" ]]; then
  pins="$("${h[@]}" < "$lib/toolchain-pins.env" | /usr/bin/cut -d' ' -f1)"
fi

# Files and directories read-only. The job's last step makes them writable
# again, so a self-hosted runner can clear its _temp.
/usr/bin/find "$lib" -exec /bin/chmod a-w {} +

if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  {
    echo "lib=$lib"
    echo "hash=$hash"
    echo "pins=$pins"
  } >> "$GITHUB_OUTPUT"
fi
echo "ci-helpers scripts at $WF_SHA copied to $lib, sha256 $hash"
