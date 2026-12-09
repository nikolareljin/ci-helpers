#!/usr/bin/env bash
# SCRIPT: check_no_self_refs.sh
# DESCRIPTION: Fail when a workflow or action of this library calls another part
#              of the library by <owner>/ci-helpers[/<path>]@<ref>. Inside the library
#              that ref floats: a caller pinned to a SHA would still run whatever
#              <ref> is today. Use a checkout at job.workflow_sha instead
#              (see gitleaks-scan.yml). Comment lines are usage examples and pass.
# USAGE: ./scripts/check_no_self_refs.sh [path ...]
# PARAMETERS:
#   path ...    Files or directories to scan (default: .github).
#   -h, --help  Show this help message.
# EXIT CODES:
#   0  No such reference.
#   1  One or more found; each is listed.
# ----------------------------------------------------
# Functions the caller exported, before the first command: one named as a
# command this script starts, or as `set`, would run in place of it. The
# assignment turns posix mode on, where `unset` is the builtin whatever
# functions exist. The loop runs with it off again: bash 3.2 in posix mode
# does not unset a name with a hyphen. Posix mode turns inherit_errexit on
# and leaves it on (bash 5.2 and later; 3.2 has no such option), so it is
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
unset -v hits paths

paths=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) grep '^#[^!]' "$0" | sed 's/^# \?//'; exit 0 ;;
    -*) echo "Unknown argument: $1" >&2; exit 2 ;;
    *) paths+=("$1"); shift ;;
  esac
done
[[ ${#paths[@]} -gt 0 ]] || paths=(.github)

# The library's root or any path in it: <owner>/ci-helpers@ref and
# <owner>/ci-helpers/<path>@ref both run code at a ref this commit does not fix.
hits="$(git grep -n -E '^[^#]*uses:[[:space:]]*["'\'']?[A-Za-z0-9_.-]+/ci-helpers(/[^@[:space:]]+)?@' -- "${paths[@]}" || true)"
if [[ -n "$hits" ]]; then
  echo "The library calls itself by a floating ref:" >&2
  printf '%s\n' "$hits" >&2
  exit 1
fi
echo "No workflow or action calls the library by <owner>/ci-helpers/...@<ref>."
