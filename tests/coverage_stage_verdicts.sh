#!/usr/bin/env bash
# SCRIPT: coverage_stage_verdicts.sh
# DESCRIPTION: scripts/coverage_stage.sh, the two steps ci-coverage.yml runs
#              around the caller's commands.
#              check: the paths it refuses as text, with nothing on disk
#              read.
#              stage: the named reports land at the same relative paths in
#              a directory outside the checkout, and nothing else does; a
#              report that is missing, empty, over 100 MiB, a directory, a symlink,
#              reached through a symlink or outside working_directory is
#              refused and names no artifact; a working_directory outside
#              the checkout and an OUT_DIR inside it are refused, the
#              second without removing anything.
#              What it accepts, scripts/codecov_upload.sh accepts too: the
#              staged directory passes that script's own path checks with
#              the same coverage_files text.
# USAGE: bash tests/coverage_stage_verdicts.sh
# ----------------------------------------------------
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
script="$root/scripts/coverage_stage.sh"
work="$(mktemp -d)"
work="$(cd "$work" && pwd -P)"
trap 'rm -rf "$work"' EXIT
fail=0
bad() { echo "FAIL $*"; fail=1; }

[[ -f "$script" ]] || { echo "FAIL premise: scripts/coverage_stage.sh does not exist" >&2; exit 1; }
# It unsets every function it inherited, then its own names, before anything else.
python3 "$root/tests/deploy_script_env.py" "$script" > /dev/null || exit 1

repo="$work/repo"
out="$work/tmp/out"

# A checkout with reports in a working directory, and what must not leave it.
fresh() {
  rm -rf "$work/repo" "$work/tmp" "$work/outside"
  mkdir -p "$repo/app/coverage" "$repo/app/empty-dir" "$work/tmp" "$work/outside"
  printf 'TN:\nSF:src/a.js\nend_of_record\n' > "$repo/app/coverage/lcov.info"
  printf '<coverage/>\n' > "$repo/app/coverage.xml"
  printf 'unnamed\n' > "$repo/app/other.xml"
  : > "$repo/app/empty.xml"
  truncate -s 101M "$repo/app/huge.xml"
  printf 'runner file\n' > "$work/outside/secret.txt"
  ln -s "$work/outside/secret.txt" "$repo/app/link.xml"
  ln -s "$work/outside" "$repo/app/linkdir"
  ln -s coverage "$repo/app/inside-link"
  ln -s "$work/outside" "$repo/elsewhere"
  : > "$work/gh_output"
}

# run <mode> <coverage_files> [NAME=value...]: rc in $rc, output in $work/log.
run() {
  local mode="$1" files="$2"
  shift 2
  rc=0
  env -i PATH=/usr/bin:/bin HOME="$work" COVERAGE_FILES="$files" SOURCE_ROOT="$repo" WORK_DIR=app \
    OUT_DIR="$out" RUN_ID=77 RUN_ATTEMPT=2 GITHUB_OUTPUT="$work/gh_output" "$@" \
    /bin/bash "$script" "$mode" > "$work/log" 2>&1 || rc=$?
}
output() { sed -n "s/^$1=//p" "$work/gh_output" | tail -n 1; }
refused() {  # refused <case name> <words the message must hold>
  if [[ "$rc" == 1 ]] && grep -q -- "$2" "$work/log" && [[ -z "$(output artifact)" ]]; then return 0; fi
  bad "$1: rc=$rc, expected a refusal naming '$2' and no artifact:"
  sed 's/^/     | /' "$work/log"
}

# ------------------------------------------------------------- check, as text
fresh
run check "coverage.xml, coverage/lcov.info"
if [[ "$rc" != 0 ]] || ! grep -q "names 2 report" "$work/log"; then bad "check: two good paths rc=$rc"; cat "$work/log"; fi
run check $'coverage.xml\r\n./coverage.xml\n coverage.xml '
if [[ "$rc" != 0 ]] || ! grep -q "names 1 report" "$work/log"; then bad "check: one report named three ways is not one: rc=$rc"; cat "$work/log"; fi
# check reads nothing on disk: a report not written yet is fine here.
run check "not-written-yet.xml"
[[ "$rc" == 0 ]] || bad "check: a report that is not written yet is refused before the tests run"

while IFS='|' read -r name files words; do
  [[ -n "$name" ]] || continue
  run check "$files"
  refused "check: $name" "$words"
done <<'CASES'
empty||coverage_files is empty
only separators|, ,|coverage_files is empty
absolute|/etc/passwd|absolute
dot dot|../outside/secret.txt|holds '..'
dot dot inside|coverage/../../x|holds '..'
leading dash|-rf|starts with '-'
glob|coverage/*.xml|not a glob
space|my report.xml|not a glob
shell|$(id).xml|not a glob
workflow command|a::b.xml|not a glob
directory by slash|coverage/|names a directory
current directory|.|names a directory
CASES

many=""; for i in $(seq 1 51); do many+="r$i.xml,"; done
run check "$many"
refused "check: 51 paths" "more than 50"
long="$(printf 'a%.0s' $(seq 1 513))"
run check "$long"
refused "check: a 513-character path" "longer than 512"

rc=0; env -i PATH=/usr/bin:/bin /bin/bash "$script" > "$work/log" 2>&1 || rc=$?
[[ "$rc" == 2 ]] || bad "no mode: rc=$rc, expected 2"
rc=0; env -i PATH=/usr/bin:/bin COVERAGE_FILES=a /bin/bash "$script" upload > "$work/log" 2>&1 || rc=$?
[[ "$rc" == 2 ]] || bad "an unknown mode: rc=$rc, expected 2"

# ------------------------------------------------------------------- stage
fresh
run stage $'coverage.xml\n./coverage/lcov.info, coverage.xml'
if [[ "$rc" != 0 ]]; then
  bad "stage: two reports rc=$rc"; sed 's/^/     | /' "$work/log"
else
  [[ "$(cd "$out" && find . -type f | LC_ALL=C sort | tr '\n' ' ')" == "./coverage.xml ./coverage/lcov.info " ]] \
    || { bad "stage: the staged tree is not exactly the two reports:"; (cd "$out" && find . | sort); }
  cmp -s "$repo/app/coverage/lcov.info" "$out/coverage/lcov.info" || bad "stage: lcov.info was not copied unchanged"
  [[ -z "$(find "$out" ! -type f ! -type d)" ]] || bad "stage: the staged tree holds something other than files and directories"
  [[ "$(output artifact)" =~ ^coverage-77-2-[0-9a-f]{16}$ ]] || bad "stage: artifact is '$(output artifact)', not coverage-77-2-<16 hex>"
  [[ "$(output files)" == 2 ]] || bad "stage: files is '$(output files)', not 2"
  first="$(output artifact)"
  : > "$work/gh_output"
  run stage "coverage.xml"
  [[ "$(output artifact)" != "$first" && -n "$(output artifact)" ]] || bad "stage: two calls gave one artifact name"
  [[ "$(cd "$out" && find . -type f | tr '\n' ' ')" == "./coverage.xml " ]] || bad "stage: a second call kept the first call's files"
fi

# What stage accepted, the upload's own check accepts, from the same text.
fresh
files=$'./coverage.xml\ncoverage/lcov.info'
run stage "$files"
if [[ "$rc" == 0 ]]; then
  printf '#!/bin/sh\necho "codecovcli, version 1.2.3"\n' > "$work/codecov"; chmod +x "$work/codecov"
  prc=0
  env -i PATH=/usr/bin:/bin HOME="$work" RUNNER_TEMP="$work/tmp" COVERAGE_DIR="$out" COVERAGE_FILES="$files" \
    COMMIT_SHA=0123456789abcdef0123456789abcdef01234567 REPO_SLUG=owner/repo CODECOV="$work/codecov" CODECOV_VERSION=1.2.3 \
    /bin/bash "$root/scripts/codecov_upload.sh" plan > "$work/plan.log" 2>&1 || prc=$?
  if [[ "$prc" != 0 ]]; then
    bad "the staged directory does not pass codecov_upload.sh plan with the same coverage_files:"; sed 's/^/     | /' "$work/plan.log"
  fi
else
  bad "stage: premise for the plan check rc=$rc"
fi

while IFS='|' read -r name files words; do
  [[ -n "$name" ]] || continue
  fresh
  run stage "$files"
  refused "stage: $name" "$words"
  [[ -z "$(find "$out" -type f 2>/dev/null | grep -v '/coverage.xml$' || true)" ]] || bad "stage: $name: something was staged"
  grep -rq "runner file" "$out" 2>/dev/null && bad "stage: $name: a file from outside the checkout was staged"
done <<'CASES'
not written|missing.xml|was not written
not written, after a good one|coverage.xml,missing.xml|was not written
directory missing|nowhere/coverage.xml|was not written
a directory|coverage|not a regular file
empty report|empty.xml|is empty
report over 100 MiB|huge.xml|larger than 100 MiB
symlink to a runner file|link.xml|is a symlink
through a symlink out of the checkout|linkdir/secret.txt|goes through a symlink
through a symlink inside the checkout|inside-link/lcov.info|goes through a symlink
CASES

fresh
run stage "coverage.xml" WORK_DIR=elsewhere
refused "stage: working_directory is a symlink out of the checkout" "outside the checkout"
fresh
run stage "coverage.xml" WORK_DIR=missing
refused "stage: working_directory does not exist" "not a directory"
fresh
run stage "secret.txt" WORK_DIR="$work/outside"
refused "stage: an absolute working_directory outside the checkout" "outside the checkout"

# OUT_DIR inside the checkout is refused before anything is removed.
fresh
run stage "coverage.xml" OUT_DIR="$repo/app"
refused "stage: OUT_DIR inside the checkout" "inside the checkout"
[[ -f "$repo/app/coverage.xml" ]] || bad "stage: a refused OUT_DIR was emptied"
fresh
run stage "coverage.xml" OUT_DIR="$work"
refused "stage: OUT_DIR holds the checkout" "inside the checkout"
[[ -f "$repo/app/coverage.xml" ]] || bad "stage: an OUT_DIR that holds the checkout was emptied"
fresh
run stage "coverage.xml" OUT_DIR=relative/out
refused "stage: a relative OUT_DIR" "not an absolute path"
fresh
ln -s "$work/outside" "$work/tmp/out"
run stage "coverage.xml"
refused "stage: OUT_DIR is a symlink" "is a symlink"
[[ -f "$work/outside/secret.txt" ]] || bad "stage: a symlinked OUT_DIR was followed and emptied"

fresh
run stage "coverage.xml" RUN_ID='7;id'
refused "stage: a run id that is not a number" "RUN_ID"

# A function the caller exported under a tool's name does not run.
fresh
rc=0
# shellcheck disable=SC2016
env -i PATH=/usr/bin:/bin HOME="$work" COVERAGE_FILES=link.xml SOURCE_ROOT="$repo" WORK_DIR=app OUT_DIR="$out" \
  RUN_ID=1 RUN_ATTEMPT=1 GITHUB_OUTPUT="$work/gh_output" \
  /bin/bash -c 'fail() { :; }; find() { :; }; export -f fail find; exec /bin/bash "$1" stage' ci-helpers-test "$script" > "$work/log" 2>&1 || rc=$?
refused "stage: exported fail() and find() functions" "is a symlink"

if [[ "$fail" == 0 ]]; then
  echo "coverage stage: the paths refused as text, the reports refused on disk, and what is staged"
fi
exit "$fail"
