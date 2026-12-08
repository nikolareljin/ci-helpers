#!/usr/bin/env bash
# SCRIPT: wp_version_bump_roundtrip_test.sh
# DESCRIPTION: The vendored wp_version_bump.sh and ci_wp_release_gate.sh agree
#              on tests/fixtures/wp-release-gate under the bash in BASH32:
#              a bump to 1.3.0 moves every version source the gate reads (the
#              gate then fails only for the changelog entries, which the bump
#              does not write), --bump patch and minor step from there, and a
#              bump back to 1.2.0 leaves the tree byte for byte as committed.
# USAGE: bash tests/wp_version_bump_roundtrip_test.sh
#        BASH32=/bin/bash BASH32_REQUIRE=1 /bin/bash tests/wp_version_bump_roundtrip_test.sh
# ENVIRONMENT:
#   BASH32          The bash that runs both scripts (default: bash).
#   BASH32_REQUIRE  1: fail unless BASH32 is bash 3.x (set on the macOS leg,
#                   so a runner image with a newer /bin/bash cannot pass it).
# ----------------------------------------------------
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
sh="$root/vendor/script-helpers/scripts"
fixture="$root/tests/fixtures/wp-release-gate"
const=WP_RELEASE_GATE_FIXTURE_VERSION
sh32="${BASH32:-bash}"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
fail=0
bad() { echo "FAIL $*"; fail=1; }

sh32="$(command -v "$sh32")" || { echo "FAIL BASH32 (${BASH32:-bash}) is not a command" >&2; exit 1; }
ver="$("$sh32" -c 'echo "${BASH_VERSINFO[0]}"')"
if [[ "${BASH32_REQUIRE:-0}" == 1 && "$ver" != 3 ]]; then
  bad "BASH32 ($sh32) is bash $ver, not 3.x"
fi
# The gate starts wp_version_bump.sh through its `env bash` line, so the bash
# under test is also the first one on PATH.
mkdir "$work/bin"; ln -s "$sh32" "$work/bin/bash"
PATH="$work/bin:$PATH"; export PATH
# Plain text, as on a laptop: no annotations, no job summary.
unset GITHUB_ACTIONS GITHUB_STEP_SUMMARY CI

cp -R "$fixture" "$work/wp-release-gate"
p="$work/wp-release-gate"

bump() { ( cd "$p" && "$sh32" "$sh/wp_version_bump.sh" --bump "$1" --version-constant "$const" ) > "$work/bump.log" 2>&1; }
# sources: the value of every version source, space separated.
sources() { ( cd "$p" && "$sh32" "$sh/wp_version_bump.sh" --show --version-constant "$const" ) | awk -F'\t' '{ printf "%s%s=%s", sep, $1, $4; sep = " " }'; }
all() { echo "header=$1 stable-tag=$1 constant=$1 package=$1 composer=$1"; }
# gate <version>: exit code in $rc, the failed rules in $failed, space separated.
rc=0; failed=""
gate() {
  rc=0
  ( cd "$p" && "$sh32" "$sh/ci_wp_release_gate.sh" --version "$1" --version-constant "$const" ) > "$work/gate.log" 2>&1 || rc=$?
  failed="$(awk '$1 ~ /^release\./ && $3 == "fail" { printf "%s%s", sep, $1; sep = " " }' "$work/gate.log")"
}
step() {  # step <bump argument> <version every source must then hold>
  if ! bump "$1"; then bad "--bump $1 failed"; sed 's/^/    /' "$work/bump.log"; return; fi
  [[ "$(sources)" == "$(all "$2")" ]] || bad "--bump $1: sources are '$(sources)', expected $2 in all five"
}

[[ "$(sources)" == "$(all 1.2.0)" ]] || bad "the fixture's sources are '$(sources)', expected 1.2.0 in all five"
gate 1.2.0
[[ "$rc" == 0 && -z "$failed" ]] || { bad "the fixture does not pass the gate as 1.2.0 (exit $rc, failed '$failed')"; sed 's/^/    /' "$work/gate.log"; }

step 1.3.0 1.3.0
# Every source moved, so release.version passes for 1.3.0 and no longer for
# 1.2.0. The changelogs are written by hand: those three rules fail.
gate 1.3.0
[[ "$rc" == 1 && "$failed" == "release.changelog release.readme-changelog release.upgrade-notice" ]] \
  || { bad "after --bump 1.3.0 the gate for 1.3.0: exit $rc, failed '$failed'"; sed 's/^/    /' "$work/gate.log"; }
gate 1.2.0
[[ "$rc" == 1 && "$failed" == "release.version" ]] \
  || { bad "after --bump 1.3.0 the gate for 1.2.0: exit $rc, failed '$failed'"; sed 's/^/    /' "$work/gate.log"; }

step patch 1.3.1
step minor 1.4.0
step major 2.0.0
step 1.2.0 1.2.0
diff -r "$fixture" "$p" > "$work/diff.log" 2>&1 || { bad "the tree differs from the fixture after bumping back to 1.2.0"; sed 's/^/    /' "$work/diff.log"; }

[[ "$fail" == 0 ]] || exit 1
echo "ok: wp_version_bump.sh round-trips the fixture and agrees with ci_wp_release_gate.sh under bash $ver"
