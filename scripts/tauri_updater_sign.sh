#!/usr/bin/env bash
# SCRIPT: tauri_updater_sign.sh
# DESCRIPTION: Write a Tauri updater signature (<file>.sig) for each FILE
#              with the pinned tauri-cli, the way `tauri build` does when
#              the updater key is set. The signer runs in an empty
#              directory, so no tauri.conf, Cargo.toml or package.json is
#              read and no bundler hook runs.
# USAGE: SIGNER=<cargo-tauri> TAURI_SIGNING_PRIVATE_KEY=... \
#          bash scripts/tauri_updater_sign.sh FILE...
# ENVIRONMENT:
#   SIGNER                              Absolute path of cargo-tauri (required).
#   TAURI_SIGNING_PRIVATE_KEY           The updater key (required).
#   TAURI_SIGNING_PRIVATE_KEY_PASSWORD  Its password (may be empty).
# EXIT CODES:
#   0  Every FILE has a non-empty .sig.
#   1  The signer failed or wrote no signature.
#   2  Usage error: no FILE, no key, no signer, a FILE that is not a
#      regular file or starts with '-'.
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
unset -v empty f files

[[ $# -gt 0 ]] || { echo "::error::no files to sign." >&2; exit 2; }
[[ -n "${TAURI_SIGNING_PRIVATE_KEY:-}" ]] || { echo "::error::TAURI_SIGNING_PRIVATE_KEY is empty; nothing is signed." >&2; exit 2; }
[[ -n "${SIGNER:-}" && "$SIGNER" == /* && -f "$SIGNER" ]] || [[ -n "${SIGNER:-}" && "$SIGNER" =~ ^[A-Za-z]:[\\/] && -f "$SIGNER" ]] \
  || { echo "::error::SIGNER '${SIGNER:-}' is not an absolute path to a file." >&2; exit 2; }
export TAURI_SIGNING_PRIVATE_KEY_PASSWORD="${TAURI_SIGNING_PRIVATE_KEY_PASSWORD:-}"
files=()
for f in "$@"; do
  [[ "$(basename -- "$f")" != -* ]] || { echo "::error::'$f' starts with '-'." >&2; exit 2; }
  [[ -f "$f" && ! -L "$f" ]] || { echo "::error::'$f' is not a regular file." >&2; exit 2; }
  files+=("$(cd "$(dirname -- "$f")" && pwd)/$(basename -- "$f")")
done
empty="$(mktemp -d)"
trap 'rm -rf "$empty"' EXIT
cd "$empty"
for f in "${files[@]}"; do
  rm -f -- "$f.sig"
  "$SIGNER" tauri signer sign "$f"
  [[ -s "$f.sig" && ! -L "$f.sig" ]] || { echo "::error::no signature written for $(basename -- "$f")." >&2; exit 1; }
  echo "signed: $(basename -- "$f").sig"
done
