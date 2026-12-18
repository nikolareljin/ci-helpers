#!/usr/bin/env bash
# SCRIPT: publication_guard.sh
# DESCRIPTION: Install the outbound Git hooks and the gh wrapper for the rest
#              of the job, from the verified library copy. Runs the vendored
#              script-helpers installer that sits beside scripts/ in the copy
#              (lib_isolate.sh --vendor). The installer stages its own files
#              under RUNNER_TEMP, so the hooks outlive the step's run_lib.
# USAGE: /bin/bash "$run_lib/scripts/publication_guard.sh"
#        publication_guard.sh -h|--help prints this text.
#        In a library step, after the hash check and lib_path.sh, before
#        any other step of the job but the library checkout and its isolate
#        step (the lib-isolation gate enforces the order).
# ENVIRONMENT:
#   STEP_PATH    The step's PATH as the runner set it (required). The
#                installer runs with it: it records where gh is for the
#                wrapper it writes, and a link under run_lib is gone when
#                the step ends. No earlier step has added a GITHUB_PATH entry.
#   CI, RUNNER_TEMP, GITHUB_ENV, GITHUB_PATH  Required by the installer.
#   GITLEAKS_BIN A gitleaks to use; unset or empty, the pinned one is installed
#                under XDG_CACHE_HOME, or HOME/.cache.
# EXIT: 0 installed; 1 refused. The installer prints no diagnostics.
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
unset -v dir installer

fail() { echo "::error::publication_guard.sh: $*"; exit 1; }

case "${1:-}" in
  -h|--help) /usr/bin/sed -n '2,/^# -----/{/^# -----/d;s/^# \{0,1\}//;p;}' "${BASH_SOURCE[0]}"; exit 0 ;;
esac

[[ -n "${STEP_PATH:-}" ]] || fail "no STEP_PATH."
[[ -n "${CI:-}" && -n "${RUNNER_TEMP:-}" && -n "${GITHUB_ENV:-}" && -n "${GITHUB_PATH:-}" ]] \
  || fail "CI, RUNNER_TEMP, GITHUB_ENV and GITHUB_PATH must be set."
dir="$(cd "$(/usr/bin/dirname "${BASH_SOURCE[0]}")/.." && pwd)"
installer="$dir/vendor/script-helpers/scripts/install-publication-hooks.sh"
[[ -f "$installer" && ! -L "$installer" ]] \
  || fail "no vendor/script-helpers in the library copy; isolate it with --vendor."
# The envelope passes these two set but empty when the runner has neither.
[[ -n "${GITLEAKS_BIN:-}" ]] || unset GITLEAKS_BIN
[[ -n "${XDG_CACHE_HOME:-}" ]] || unset XDG_CACHE_HOME
# The installer copies these files, modes included, to a directory that
# lasts the job. Read-only directories there would stop a self-hosted
# runner clearing its _temp. This is the step's own copy, already checked.
/bin/chmod -R u+w "$dir/vendor/script-helpers"
PATH="$STEP_PATH" exec /bin/bash "$installer" --ci
