#!/usr/bin/env bash
# SCRIPT: verify_vendor.sh
# DESCRIPTION: Verify vendor/script-helpers is usable and free of upstream CI config; online, that it matches its recorded ref and that its files match upstream at the recorded SHA.
# USAGE: ./scripts/verify_vendor.sh [--offline] [-h|--help]
# PARAMETERS:
#   --offline   Skip the recorded-ref and file-content comparisons (no network / no gh); both are reported as SKIP, not as a pass.
#   -h, --help  Show this help message.
# ENVIRONMENT:
#   SCRIPT_HELPERS_REPO_URL  Upstream to compare file contents against (default: https://github.com/nikolareljin/script-helpers.git).
# EXIT_CODES:
#   0  Vendored copy is usable; it also matches its recorded ref and upstream's files unless a SKIP line says that was not checked.
#   1  A check failed. The failing check is named on stderr.
#   2  Bad arguments.
#
# NOTES:
#   Vendoring is only safe if something proves the copy still works. Syncing is
#   a file copy: it cannot tell you that a module this repository imports went
#   away upstream, or that an excluded path crept back in. This is that proof,
#   and it runs on every pull request.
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
unset -v contents_tmp excluded exec_diff failures fetched forbidden lock m modules pinned pinned_sha ref
unset -v script skipped upstream upstream_tree
unset -v FORBIDDEN_PATHS OFFLINE REF_LOCK ROOT_DIR SHA_LOCK UPSTREAM_REPO UPSTREAM_URL VENDOR_DIR

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VENDOR_DIR="$ROOT_DIR/vendor/script-helpers"
SHA_LOCK="$ROOT_DIR/vendor/.script-helpers-sha"
REF_LOCK="$ROOT_DIR/vendor/.script-helpers-ref"
UPSTREAM_REPO="nikolareljin/script-helpers"
UPSTREAM_URL="${SCRIPT_HELPERS_REPO_URL:-https://github.com/${UPSTREAM_REPO}.git}"

# Paths that must never appear in the vendored tree. Keep in step with
# VENDOR_EXCLUDES in sync_script_helpers.sh; the content comparison below also
# removes exactly these from upstream's tree before comparing.
FORBIDDEN_PATHS=(".git" ".github" "docs" "CHANGELOG.md" "tests" "scripts/check_workflow_actions.sh")

OFFLINE=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    --offline) OFFLINE=true; shift ;;
    -h|--help) sed -n '2,20p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
done

cd "$ROOT_DIR"
failures=0
skipped=0
ok()   { echo "[verify-vendor] $*"; }
bad()  { echo "[verify-vendor][ERROR] $*" >&2; failures=$((failures+1)); }
# A check that did not run is not a check that passed. Three of these printed
# through ok() and were indistinguishable from a verified result in the log --
# including the currency check, which CI never runs at all because
# vendor-check.yml invokes this script with --offline. The summary at the end
# says how many, so a green run cannot be read as more than it was.
#
# A skip line says what did not happen and nothing more. Naming some other job
# as covering it is how the claim drifts: with an explicit ref pinned,
# security-weekly's vendor-drift compares the stored SHA against *that ref*, so
# it catches a vendored tree that no longer matches its own pin and says nothing
# about whether a newer release exists upstream.
skip() { echo "[verify-vendor][SKIP] $*"; skipped=$((skipped+1)); }

# 1) Structure -----------------------------------------------------------------
[[ -f "$VENDOR_DIR/helpers.sh" ]] \
  && ok "helpers.sh present" \
  || bad "vendor/script-helpers/helpers.sh is missing"

for lock in "$SHA_LOCK" "$REF_LOCK"; do
  if [[ -s "$lock" ]]; then
    ok "$(basename "$lock") = $(tr -d '[:space:]' < "$lock")"
  else
    bad "$(basename "$lock") is missing or empty"
  fi
done

# 2) Exclusions ----------------------------------------------------------------
# A vendored copy of upstream's CI cannot run from here, but it does reference
# this repository's reusable workflows, which reads as a second definition of
# our own CI.
for forbidden in "${FORBIDDEN_PATHS[@]}"; do
  if [[ -e "$VENDOR_DIR/$forbidden" ]]; then
    bad "vendor/script-helpers/$forbidden exists and must not be vendored"
  else
    ok "no vendored $forbidden"
  fi
done

if grep -rq "$UPSTREAM_REPO/../ci-helpers" "$VENDOR_DIR" 2>/dev/null \
   || grep -rq "nikolareljin/ci-helpers" "$VENDOR_DIR" 2>/dev/null; then
  bad "vendored tree references nikolareljin/ci-helpers (circular)"
  grep -rn "nikolareljin/ci-helpers" "$VENDOR_DIR" 2>/dev/null | head -5 >&2
else
  ok "vendored tree does not reference ci-helpers"
fi

# 3) Every module this repository imports must exist and load ------------------
# Derived from the scripts rather than hard-coded, so adding an import to a
# script here is enough to extend the check.
# This script's own shlib_import is a variable expansion, not a literal module
# list, so exclude it or it lands in the set as a bogus module name.
# A read loop rather than mapfile, which bash 3.2 (macOS) does not have.
modules=()
while IFS= read -r m; do
  [[ -n "$m" ]] && modules+=("$m")
done < <(
  grep -h '^\s*shlib_import ' scripts/*.sh 2>/dev/null \
    | grep -v 'modules\[@\]' \
    | sed 's/^\s*shlib_import //' | tr ' ' '\n' \
    | grep -E '^[a-z_][a-z0-9_]*$' | sort -u
)
if [[ ${#modules[@]} -eq 0 ]]; then
  bad "found no shlib_import lines in scripts/ - the check would pass vacuously"
else
  ok "modules required by scripts/: ${modules[*]}"
  for m in "${modules[@]}"; do
    [[ -f "$VENDOR_DIR/lib/$m.sh" ]] || bad "lib/$m.sh is imported but not vendored"
  done
  # Import them the way a real caller does, in one shell.
  if ( set -euo pipefail
       # shellcheck source=/dev/null
       source "$VENDOR_DIR/helpers.sh"
       shlib_import "${modules[@]}"
       declare -F log_info >/dev/null ) >/dev/null 2>&1; then
    ok "all required modules import cleanly"
  else
    bad "importing the required modules failed"
  fi
fi

# 4) The scripts that depend on the vendored copy must still run ---------------
# --help exercises the source + import path without side effects.
for script in scripts/*.sh; do
  grep -q 'vendor/script-helpers\|SCRIPT_HELPERS_DIR' "$script" 2>/dev/null || continue
  [[ "$script" == "scripts/verify_vendor.sh" ]] && continue
  if bash "$script" --help >/dev/null 2>&1; then
    ok "$(basename "$script") --help runs"
  else
    bad "$(basename "$script") --help failed against the vendored copy"
  fi
done

# 5) Currency ------------------------------------------------------------------
if [[ "$OFFLINE" == "true" ]]; then
  skip "upstream currency not checked (--offline)"
elif ! command -v gh >/dev/null 2>&1; then
  skip "upstream currency not checked: gh is not installed"
else
  pinned="$(tr -d '[:space:]' < "$SHA_LOCK" 2>/dev/null || true)"
  ref="$(tr -d '[:space:]' < "$REF_LOCK" 2>/dev/null || true)"
  if [[ "$ref" == "latest" ]]; then
    # Same pipeline as security-weekly's vendor-drift and sync_script_helpers.sh:
    # strip a leading v and sort numerically. `sort -V` alone puts every
    # v-prefixed tag after every bare one, so an old v0.2.0 won as "newest"
    # over 0.26.0 and this check refused a correct re-vendor.
    ref="$(gh api "repos/$UPSTREAM_REPO/tags" --jq '.[].name' 2>/dev/null \
           | { grep -E '^v?[0-9]+\.[0-9]+\.[0-9]+$' || true; } \
           | awk '{ k=$0; gsub(/^v/,"",k); n=split(k,a,"."); printf "%010d%010d%010d %s\n",a[1],a[2],a[3],$0 }' \
           | sort -k1,1 | awk '{print $2}' | tail -n1 || true)"
  fi
  upstream="$(gh api "repos/$UPSTREAM_REPO/commits/$ref" --jq '.sha' 2>/dev/null || true)"
  if [[ -z "$upstream" ]]; then
    skip "upstream currency not checked: could not resolve upstream ref '$ref'"
  elif [[ "$pinned" == "$upstream" ]]; then
    ok "vendored copy is current with $ref ($upstream)"
  else
    bad "vendored copy is behind $ref: have $pinned, upstream $upstream - run scripts/sync_script_helpers.sh"
  fi
fi

# 6) Contents ------------------------------------------------------------------
# Executable regular files under a directory, as sorted relative paths.
executable_files() {
  (cd "$1" && find . -type f -perm -u+x ! -name .DS_Store | LC_ALL=C sort)
}
# The lockfiles are text anyone can edit, so a matching SHA proves nothing about
# the files next to it: a hand-edited lib/logging.sh passed every check above.
# Check out upstream at the recorded SHA, drop what the sync drops, and require
# the vendored tree to be identical to what is left.
pinned_sha="$(tr -d '[:space:]' < "$SHA_LOCK" 2>/dev/null || true)"
if [[ "$OFFLINE" == "true" ]]; then
  skip "vendored file contents not compared with upstream (--offline)"
elif [[ -z "$pinned_sha" ]]; then
  skip "vendored file contents not compared: no recorded SHA"
elif [[ ! "$pinned_sha" =~ ^[0-9a-f]{40}$ ]]; then
  bad "$(basename "$SHA_LOCK") is not a full commit SHA ('$pinned_sha'); cannot compare vendored files"
else
  contents_tmp="$(mktemp -d)"
  trap 'rm -rf "$contents_tmp"' EXIT
  upstream_tree="$contents_tmp/script-helpers"
  git init -q "$upstream_tree"
  fetched=false
  # A shallow fetch of one commit is enough where the server allows it (GitHub
  # does); otherwise fetch every branch and tag and look for the commit there.
  if GIT_TERMINAL_PROMPT=0 git -C "$upstream_tree" fetch -q --depth 1 "$UPSTREAM_URL" "$pinned_sha" >/dev/null 2>&1; then
    fetched=true
  elif GIT_TERMINAL_PROMPT=0 git -C "$upstream_tree" fetch -q "$UPSTREAM_URL" \
         '+refs/heads/*:refs/remotes/upstream/*' '+refs/tags/*:refs/tags/*' >/dev/null 2>&1; then
    fetched=true
  fi
  if [[ "$fetched" != "true" ]]; then
    skip "vendored file contents not compared: could not fetch $UPSTREAM_URL"
  elif ! git -C "$upstream_tree" cat-file -e "${pinned_sha}^{commit}" 2>/dev/null; then
    bad "recorded SHA $pinned_sha does not exist in $UPSTREAM_URL - run scripts/sync_script_helpers.sh"
  elif ! git -C "$upstream_tree" -c advice.detachedHead=false checkout -q "$pinned_sha" 2>/dev/null; then
    skip "vendored file contents not compared: could not check out $pinned_sha"
  else
    for excluded in "${FORBIDDEN_PATHS[@]}"; do
      rm -rf "${upstream_tree:?}/${excluded}"
    done
    # diff -r compares contents only; a script that lost (or gained) its
    # execute bit is a different file to anyone running it, so compare modes too.
    exec_diff="$(diff <(executable_files "$upstream_tree") <(executable_files "$VENDOR_DIR") 2>&1)" || true
    # .DS_Store is Finder litter on a maintainer's Mac, ignored by .gitignore.
    if content_diff="$(diff -rq -x .DS_Store "$upstream_tree" "$VENDOR_DIR" 2>&1)" && [[ -z "$exec_diff" ]]; then
      ok "vendored files match upstream at $pinned_sha"
    elif [[ -n "$exec_diff" && -z "$content_diff" ]]; then
      bad "vendored file modes differ from upstream at $pinned_sha (execute bit) - run scripts/sync_script_helpers.sh"
      printf '%s\n' "$exec_diff" | head -20 >&2
    else
      bad "vendored files differ from upstream at $pinned_sha - run scripts/sync_script_helpers.sh"
      printf '%s\n' "$content_diff" | sed "s|$contents_tmp/||; s|$ROOT_DIR/||g" | head -20 >&2
    fi
  fi
fi

if [[ $skipped -gt 0 ]]; then
  echo "[verify-vendor] $skipped check(s) did not run — see the SKIP lines above"
fi

if [[ $failures -gt 0 ]]; then
  echo "[verify-vendor] FAILED ($failures)" >&2
  exit 1
fi
if [[ $skipped -gt 0 ]]; then
  echo "[verify-vendor] vendored script-helpers is usable; $skipped check(s) did not run"
else
  echo "[verify-vendor] vendored script-helpers is usable and current"
fi
