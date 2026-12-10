#!/usr/bin/env bash
# SCRIPT: lint_shell_and_workflows.sh
# DESCRIPTION: The lint CI runs, run locally by .githooks/pre-push with the
#              same tools, severity and files: shellcheck -S warning on
#              scripts/*.sh minus */script-helpers/* (shell.yml defaults, as
#              self-test.yml calls it), and actionlint on the repository with
#              SHELLCHECK_OPTS="-S warning" (workflow-yaml-check.yml).
#              A tool missing from PATH is a failure, never a skip, and so
#              is an actionlint other than the ACTIONLINT_IMAGE tag in
#              toolchain-pins.env. CI pins no shellcheck version.
#              With --rev it checks the files of that commit, as CI checks
#              them out, not the working tree.
# USAGE: ./scripts/lint_shell_and_workflows.sh [--rev <commit>]
# PARAMETERS:
#   --rev <commit>  Check this commit's tree (the pre-push hook passes each
#                   commit it pushes). Default: the working tree.
#   -h, --help      Show this help message.
# EXIT CODES:
#   0  Both tools ran and found nothing at warning or above.
#   1  A finding.
#   2  shellcheck or actionlint is not on PATH, actionlint is not the
#      pinned version, the commit cannot be read, or nothing to check.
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
unset -v f files have missing pin rc rev root tool tree severity shell_paths exclude

# Kept equal to CI by tests/lint_parity_test.sh.
severity="warning"
shell_paths="scripts"
exclude="*/script-helpers/*"

rev=""
case "${1:-}" in
  -h|--help) sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
  --rev)
    [[ $# -eq 2 && -n "$2" ]] || { echo "usage: $0 [--rev <commit>]" >&2; exit 2; }
    rev="$2" ;;
  "") [[ $# -eq 0 ]] || { echo "unknown argument: $1" >&2; exit 2; } ;;
  *) echo "unknown argument: $1" >&2; exit 2 ;;
esac

root="$(git rev-parse --show-toplevel)"
cd "$root"

# The commit's own tree, unpacked: an untracked or uncommitted file must not
# fail a push, and one fixed only in the working tree must not pass it.
# actionlint finds the project by a .git directory, so the copy gets an empty
# one; not `git init`, which in a hook with GIT_DIR set would init the repo.
if [[ -n "$rev" ]]; then
  if ! git rev-parse -q --verify "$rev^{tree}" >/dev/null; then
    echo "lint: $rev is not a commit in this repository" >&2
    exit 2
  fi
  tree="$(mktemp -d)"
  trap 'rm -rf "$tree"' EXIT
  if ! git archive --format=tar "$rev" | tar -x -C "$tree"; then
    echo "lint: could not unpack $rev" >&2
    exit 2
  fi
  mkdir "$tree/.git"
  cd "$tree"
fi

missing=0
for tool in shellcheck actionlint; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "lint: $tool is not on PATH; install it, CI runs it and so does this hook" >&2
    missing=1
  fi
done
[[ "$missing" -eq 0 ]] || exit 2

# The version CI runs: the tag of ACTIONLINT_IMAGE, e.g. 1.7.12 from
# docker.io/rhysd/actionlint:1.7.12@sha256:...
pin="$(awk -F= '$1 == "ACTIONLINT_IMAGE" { print $2; exit }' toolchain-pins.env)"
pin="${pin%%@*}"
pin="${pin##*:}"
if [[ ! "$pin" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "lint: no actionlint version in ACTIONLINT_IMAGE of toolchain-pins.env" >&2
  exit 2
fi
# Read whole, then cut: awk exiting early in a pipe can kill actionlint with
# SIGPIPE, and pipefail would end the script on it.
have="$(actionlint -version 2>/dev/null || true)"
have="${have%%$'\n'*}"
have="${have#v}"
if [[ "$have" != "$pin" ]]; then
  echo "lint: actionlint ${have:-unknown} on PATH, CI runs $pin" >&2
  echo "lint: install it with: go install github.com/rhysd/actionlint/cmd/actionlint@v$pin" >&2
  exit 2
fi

files=()
while IFS= read -r f; do
  # shellcheck disable=SC2053  # a glob on the right is the point
  [[ "./$f" == $exclude ]] && continue
  files+=("$f")
done < <(find "$shell_paths" -type f -name '*.sh' | sort)
if [[ ${#files[@]} -eq 0 ]]; then
  echo "lint: no *.sh under $shell_paths" >&2
  exit 2
fi

rc=0
shellcheck -S "$severity" "${files[@]}" || rc=1
SHELLCHECK_OPTS="-S $severity" actionlint -color=false || rc=1
exit "$rc"
