#!/usr/bin/env bash
# SCRIPT: check_no_hardcoded_repos_test.sh
# DESCRIPTION: scripts/check_no_hardcoded_repos.sh passes the three
#              repositories of the owner the library may name
#              (script-helpers, ci-helpers, docforge) and fails on any
#              other, including one whose name only starts like an allowed
#              one.
# USAGE: bash tests/check_no_hardcoded_repos_test.sh
# ----------------------------------------------------
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail=0
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null

# expect <label> <exit> <line of docs/page.md>
expect() {
  local label="$1" want="$2" rc=0
  rm -rf "$work/repo"; mkdir -p "$work/repo/docs"
  printf '%s\n' "$3" > "$work/repo/docs/page.md"
  ( cd "$work/repo" && git init -q . && git add -A \
    && bash "$root/scripts/check_no_hardcoded_repos.sh" --owner fixture-owner ) > "$work/out" 2>&1 || rc=$?
  if [[ "$rc" == "$want" ]]; then echo "ok   $label"; else echo "FAIL $label: exit $rc, expected $want"; cat "$work/out"; fail=1; fi
}

expect "the library itself" 0 "uses: fixture-owner/ci-helpers/.github/workflows/ci.yml@production"
expect "the vendored helpers" 0 "https://github.com/fixture-owner/script-helpers.git"
expect "docforge, the generator docs-refresh.yml runs" 0 "[docforge](https://github.com/fixture-owner/docforge)"
expect "a Pages link" 0 "https://fixture-owner.github.io/some-app/"
expect "another repository of the owner" 1 "repository: fixture-owner/some-app"
expect "a name that starts like docforge" 1 "https://github.com/fixture-owner/docforge-pro"
expect "a name that ends like docforge" 1 "https://github.com/fixture-owner/my-docforge"
expect "docforge next to another repository" 1 "fixture-owner/docforge and fixture-owner/some-app"
exit "$fail"
