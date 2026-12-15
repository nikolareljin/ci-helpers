#!/usr/bin/env bash
# SCRIPT: coverage_stage.sh
# DESCRIPTION: The two steps ci-coverage.yml runs around the caller's
#              commands: check the coverage paths, and copy the reports
#              the test run wrote into the directory that leaves the job
#              as an artifact for coverage-upload.yml.
#
#   check   Check COVERAGE_FILES as text. Nothing on disk is read, so a
#           path that would be refused fails before the caller's commands.
#   stage   The checks of check, then each report is copied from WORK_DIR
#           to the same relative path under OUT_DIR.
#
#   COVERAGE_FILES   report paths relative to WORK_DIR, one per line or
#                    comma-separated. At least one, at most 50
#   SOURCE_ROOT      stage: the checkout (an absolute path)
#   WORK_DIR         stage: the directory the caller's commands ran in,
#                    relative to SOURCE_ROOT, or absolute and inside it
#   OUT_DIR          stage: the directory to fill (an absolute path
#                    outside SOURCE_ROOT). It is removed and made again
#   RUN_ID           stage: the run id; RUN_ATTEMPT the attempt
#
#              Each path is text, as scripts/codecov_upload.sh reads the
#              same list on the other side: letters, digits, `.`, `_`, `/`
#              and `-`, never a glob and never shell. A path that is
#              absolute, starts with `-` or holds `..` is refused.
#              The caller's commands wrote the reports, so nothing about
#              them is trusted: a report that is a symlink, a path with a
#              symlink in it, a directory, an empty file, a file over
#              100 MiB and a file that resolves outside WORK_DIR are
#              refused, and so is a WORK_DIR outside the checkout. The
#              copy is `cp -P`, and OUT_DIR must hold regular files and
#              directories only afterwards.
#
#              Writes `artifact` (coverage-<run id>-<attempt>-<random>) and
#              `files` to GITHUB_OUTPUT when it is set.
# USAGE: env COVERAGE_FILES=coverage.xml bash scripts/coverage_stage.sh check
#        env COVERAGE_FILES=coverage.xml SOURCE_ROOT=/work/repo WORK_DIR=. \
#          OUT_DIR=/tmp/out RUN_ID=1 RUN_ATTEMPT=1 bash scripts/coverage_stage.sh stage
# EXIT: 0 done, 1 refused or failed, 2 usage.
# ----------------------------------------------------
# Functions the caller exported, before the first command: one named find,
# cp or set would run in place of it. The assignment turns posix mode on,
# where `unset` is the builtin whatever functions exist. The loop runs with
# it off again: bash 3.2 in posix mode does not unset a name with a hyphen.
# Posix mode turns inherit_errexit on and leaves it on (bash 4.4 and later;
# 3.2 has no such option), so it is turned off again.
POSIXLY_CORRECT=1
unset -f unset set compgen
unset -v POSIXLY_CORRECT fn
set -f; for fn in $(compgen -A function); do unset -f -- "$fn"; done
set +f; unset -v fn
shopt -u inherit_errexit 2>/dev/null || :
set -euo pipefail
set +xv

# This script's own variables first: one the caller exported under the same
# name would stay exported, a `local` included, and reach every child.
unset -v nl cr max_files max_kib files list item known dup count text root work out path part walk
unset -v parent real found run attempt suffix artifact
unset -v LC_ALL
export LC_ALL=C

fail() { echo "::error::coverage_stage: $*" >&2; exit 1; }
output() { if [[ -n "${GITHUB_OUTPUT:-}" ]]; then echo "$1" >> "$GITHUB_OUTPUT"; fi; }
summary() { if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then printf '%s\n' "$@" >> "$GITHUB_STEP_SUMMARY"; fi; }

nl=$'\n'; cr=$'\r'
max_files=50
# Per report. Codecov's own limit is lower; this stops a runaway file
# before it is copied, saved and downloaded again by the upload job.
max_kib=$((100 * 1024))

# split <text>: one item per line, from lines or commas, without the
# spaces around each and without empty items.
split() {
  local text="${1//$cr/}" item
  text="${text//,/$nl}"
  while IFS= read -r item || [[ -n "$item" ]]; do
    item="${item#"${item%%[![:space:]]*}"}"
    item="${item%"${item##*[![:space:]]}"}"
    if [[ -n "$item" ]]; then printf '%s\n' "$item"; fi
  done <<< "$text"
}

# The paths as text, in `files`, each once. `./a` and `a` name one report.
files=()
check_paths() {
  local list item known dup count

  list="$(split "${COVERAGE_FILES:-}")"
  [[ -n "$list" ]] || fail "coverage_files is empty; name the reports the test run writes, such as coverage.xml"
  files=()
  count=0
  while IFS= read -r item; do
    # Names are printed in the log, where the runner reads `::` and `##[`
    # as workflow commands: only these characters, checked before any print.
    [[ "$item" =~ ^[A-Za-z0-9._/-]+$ ]] \
      || fail "a path in coverage_files is letters, digits, '.', '_', '/' and '-' only; it is a path, not a glob"
    case "$item" in
      /*) fail "coverage_files takes paths relative to working_directory; '$item' is absolute" ;;
      -*) fail "a path in coverage_files starts with '-': '$item'" ;;
    esac
    case "/$item/" in
      */../*) fail "a path in coverage_files holds '..': '$item'" ;;
    esac
    [[ ${#item} -le 512 ]] || fail "a path in coverage_files is longer than 512 characters"
    # One spelling per report: no `.` segment and no empty one.
    while [[ "$item" == ./* ]]; do item="${item#./}"; done
    while [[ "$item" == *//* ]]; do item="${item//\/\//\/}"; done
    while [[ "$item" == */./* ]]; do item="${item//\/.\//\/}"; done
    item="${item%/.}"
    [[ -n "$item" && "$item" != . && "$item" != */ ]] || fail "a path in coverage_files names a directory, not a report"
    dup=0
    for known in ${files[@]+"${files[@]}"}; do [[ "$known" != "$item" ]] || dup=1; done
    [[ "$dup" == 0 ]] || continue
    files+=("$item")
    count=$((count + 1))
    [[ "$count" -le "$max_files" ]] || fail "more than $max_files coverage files"
  done <<< "$list"
}

stage() {
  local root work out item path part walk parent real found run attempt suffix artifact

  root="${SOURCE_ROOT:-}"
  work="${WORK_DIR:-.}"
  out="${OUT_DIR:-}"
  # Git Bash on a Windows runner is handed these as C:\a\b.
  if [[ -x /usr/bin/cygpath ]]; then
    [[ -z "$root" ]] || root="$(/usr/bin/cygpath -u "$root")"
    work="$(/usr/bin/cygpath -u "$work")"
    [[ -z "$out" ]] || out="$(/usr/bin/cygpath -u "$out")"
  fi
  [[ "$root" == /* && -d "$root" ]] || fail "SOURCE_ROOT is not a directory"
  root="$(cd "$root" && pwd -P)"
  [[ "$work" == /* ]] || work="$root/$work"
  [[ -d "$work" ]] || fail "working_directory is not a directory in the checkout"
  work="$(cd "$work" && pwd -P)"
  [[ "$work" == "$root" || "$work" == "$root"/* ]] || fail "working_directory resolves outside the checkout"

  [[ "$out" == /* && "$out" != / ]] || fail "OUT_DIR is not an absolute path"
  [[ ! -L "$out" ]] || fail "OUT_DIR is a symlink"
  # Resolved before anything is removed: a path inside the checkout is refused, not emptied.
  [[ -d "$(dirname "$out")" ]] || fail "OUT_DIR has no parent directory"
  out="$(cd "$(dirname "$out")" && pwd -P)/$(basename "$out")"
  [[ "$out" != "$root" && "$out" != "$root"/* && "$root" != "$out"/* ]] || fail "OUT_DIR is inside the checkout, or holds it"
  rm -rf -- "$out"
  mkdir -- "$out"

  run="${RUN_ID:-}"; attempt="${RUN_ATTEMPT:-}"
  [[ "$run" =~ ^[0-9]{1,20}$ ]] || fail "RUN_ID is not a run id"
  [[ "$attempt" =~ ^[0-9]{1,10}$ ]] || fail "RUN_ATTEMPT is not a run attempt"

  for item in "${files[@]}"; do
    # Every directory on the way, then the report: none is a symlink.
    walk="$work"
    path="$item"
    while [[ "$path" == */* ]]; do
      part="${path%%/*}"; path="${path#*/}"
      walk="$walk/$part"
      [[ ! -L "$walk" ]] || fail "'$item' goes through a symlink; a report is a regular file under working_directory"
      [[ -d "$walk" ]] || fail "'$item' was not written: the test run left no such report"
    done
    path="$work/$item"
    [[ ! -L "$path" ]] || fail "'$item' is a symlink; a report is a regular file under working_directory"
    [[ -e "$path" ]] || fail "'$item' was not written: the test run left no such report"
    [[ -f "$path" ]] || fail "'$item' is not a regular file"
    parent="$(cd "$(dirname "$path")" && pwd -P)"
    real="$parent/$(basename "$path")"
    [[ "$real" == "$work"/* ]] || fail "'$item' resolves outside working_directory"
    [[ -s "$real" ]] || fail "'$item' is empty"
    [[ -z "$(find "$real" -prune -size +"$max_kib"k -print)" ]] \
      || fail "'$item' is larger than $((max_kib / 1024)) MiB; a coverage report is text, and this is not uploaded"
    mkdir -p -- "$(dirname "$out/$item")"
    cp -P -- "$real" "$out/$item"
  done

  found="$(find "$out" ! -type f ! -type d -print -quit)"
  [[ -z "$found" ]] || fail "the staged reports hold something other than files and directories; nothing is uploaded"
  [[ "$(find "$out" -type f -print | wc -l | tr -d ' ')" == "${#files[@]}" ]] \
    || fail "the staged directory does not hold exactly the reports named; nothing is uploaded"

  suffix="$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
  [[ "$suffix" =~ ^[0-9a-f]{16}$ ]] || fail "could not read a random suffix for the artifact name"
  artifact="coverage-${run}-${attempt}-${suffix}"
  output "artifact=$artifact"
  output "files=${#files[@]}"
  echo "staged ${#files[@]} coverage file(s) as artifact $artifact:"
  printf '  %s\n' "${files[@]}"
  summary "### Coverage reports" "" "- ${#files[@]} file(s) staged as artifact \`$artifact\`"
}

case "${1:-}" in
  check)
    [[ $# -eq 1 ]] || { echo "usage: coverage_stage.sh check|stage" >&2; exit 2; }
    check_paths
    echo "coverage_files names ${#files[@]} report(s)"
    ;;
  stage)
    [[ $# -eq 1 ]] || { echo "usage: coverage_stage.sh check|stage" >&2; exit 2; }
    check_paths
    stage
    ;;
  *)
    echo "usage: coverage_stage.sh check|stage" >&2
    exit 2
    ;;
esac
