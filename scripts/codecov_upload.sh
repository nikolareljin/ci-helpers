#!/usr/bin/env bash
# SCRIPT: codecov_upload.sh
# DESCRIPTION: The two steps of coverage-upload.yml: check the coverage
#              files and the settings, and hand the files to Codecov with
#              the pinned Codecov CLI.
#
#   plan    Check COVERAGE_DIR, every file, the flags, the commit, the
#           settings and the CLI binary. No secret is read and Codecov is
#           not contacted.
#   upload  The checks of plan, then `codecov upload-process`.
#
#   COVERAGE_DIR      the downloaded artifact (an absolute path)
#   COVERAGE_FILES    report paths inside COVERAGE_DIR, one per line or
#                     comma-separated. Empty: every file in it
#   COVERAGE_FLAGS    Codecov flags, comma-separated or one per line; each
#                     is letters, digits, `_`, `.` and `-`, at most 45
#   COVERAGE_NAME     a name for the upload, shown in Codecov. Empty: none
#   COMMIT_SHA        the commit the reports are for (40 hex)
#   REPO_SLUG         owner/repo
#   BRANCH_NAME       the branch of the commit. Empty: not sent
#   PR_NUMBER         the pull request number. Empty: not sent
#   BUILD_ID          the run id; BUILD_URL the run's URL
#   FAIL_ON_ERROR     upload: true fails the step when Codecov refuses the
#                     upload; anything else writes a warning and passes
#   CODECOV           the CLI binary install_codecov.sh installed (an
#                     absolute path)
#   CODECOV_VERSION   the version that binary must report
#   CODECOV_TOKEN     upload: the repository upload token
#
#              Each path and flag is text: it is checked against a pattern
#              and reaches the CLI as one argument, never through a shell.
#              Every name in the artifact and each path is letters,
#              digits, `.`, `_`, `/` and `-`: no workflow command reaches
#              the log, and the listing is printed with commands stopped.
#              A path that is absolute, holds `..`, or names anything but
#              a regular file inside COVERAGE_DIR is refused, and so is an
#              artifact that holds a symlink.
#              The CLI searches for nothing (`--disable-search`), runs no
#              plugin (`--plugin=noop`: no gcov, no coverage.py) and reads
#              no codecov.yml: it starts in an empty directory, which is
#              also its network root, with a private HOME that is removed
#              on exit. The upload carries no list of the repository's
#              files.
#              The token reaches the CLI as CODECOV_TOKEN in its
#              environment only. It is never an argument, never printed and
#              never written to a file by this script.
#
#              Writes `files` and `uploaded` to GITHUB_OUTPUT when it is
#              set.
# USAGE: env COVERAGE_DIR=/tmp/in COMMIT_SHA=<sha> REPO_SLUG=owner/repo \
#          CODECOV=/tmp/codecov CODECOV_VERSION=X.Y.Z bash scripts/codecov_upload.sh plan
#        env ... CODECOV_TOKEN=... bash scripts/codecov_upload.sh upload
# EXIT: 0 done, 1 refused or failed, 2 usage.
# ----------------------------------------------------
# Functions the caller exported, before the first command: one named find,
# mktemp or set would run in place of it. The assignment turns posix mode
# on, where `unset` is the builtin whatever functions exist. The loop runs
# with it off again: bash 3.2 in posix mode does not unset a name with a
# hyphen.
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
# name would stay exported, a `local` included, and hand its value to every
# child: `token` to the version check.
unset -v nl cr token cleanup_dir cli_home cli_cwd codecov dir sha slug branch pr build build_url name
unset -v files flags list item path real parent found known dup got want tmp rc args max_files count text resume
unset -v LC_ALL
export LC_ALL=C

fail() { echo "::error::codecov_upload: $*" >&2; exit 1; }
output() { if [[ -n "${GITHUB_OUTPUT:-}" ]]; then echo "$1" >> "$GITHUB_OUTPUT"; fi; }
summary() { if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then printf '%s\n' "$@" >> "$GITHUB_STEP_SUMMARY"; fi; }

nl=$'\n'; cr=$'\r'
max_files=50
# Out of the environment before anything starts: only the one upload call
# gets it back. The version check runs without it.
token="${CODECOV_TOKEN:-}"
unset CODECOV_TOKEN
cleanup_dir=""
cleanup() { if [[ -n "$cleanup_dir" ]]; then rm -rf -- "$cleanup_dir"; fi; }
trap cleanup EXIT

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

files=()
flags=()
check_settings() {
  local list item path parent real found count known dup

  dir="${COVERAGE_DIR:-}"
  [[ "$dir" == /* && -d "$dir" && ! -L "$dir" ]] || fail "COVERAGE_DIR is not a directory; the artifact was not downloaded"
  dir="$(cd "$dir" && pwd -P)"
  found="$(find "$dir" ! -type f ! -type d -print -quit)"
  [[ -z "$found" ]] || fail "the artifact holds something other than files and directories; nothing is uploaded"
  # Every name, listed or not: a line break in one would split it in two.
  found="$(find "$dir" -mindepth 1 -name '*[!A-Za-z0-9._-]*' -print -quit)"
  [[ -z "$found" ]] || fail "a name in the artifact is not letters, digits, '.', '_', '/' and '-' only; rename the report"

  list="$(split "${COVERAGE_FILES:-}")"
  if [[ -z "$list" ]]; then
    # Every file in the artifact, as paths relative to it.
    list="$(cd "$dir" && find . -type f -print | sed 's|^\./||' | sort)"
    [[ -n "$list" ]] || fail "the artifact holds no file; there is no coverage report to upload"
  fi
  files=()
  count=0
  while IFS= read -r item; do
    # Names are printed in the log, where the runner reads `::` and `##[`
    # as workflow commands: only these characters, checked before any print.
    [[ "$item" =~ ^[A-Za-z0-9._/-]+$ ]] \
      || fail "a path in files is letters, digits, '.', '_', '/' and '-' only; rename the report"
    case "$item" in
      /*) fail "files takes paths inside the artifact; '$item' is absolute" ;;
      -*) fail "a path in files starts with '-': '$item'" ;;
    esac
    case "/$item/" in
      */../*) fail "a path in files holds '..': '$item'" ;;
    esac
    [[ ${#item} -le 512 ]] || fail "a path in files is longer than 512 characters"
    path="$dir/$item"
    [[ -f "$path" && ! -L "$path" ]] || fail "'$item' is not a file in the artifact"
    parent="$(cd "$(dirname "$path")" && pwd -P)"
    real="$parent/$(basename "$path")"
    [[ "$real" == "$dir"/* ]] || fail "'$item' is outside the artifact"
    [[ -s "$real" ]] || fail "'$item' is empty"
    # One report named twice (or as ./x and x) is sent once.
    dup=0
    for known in ${files[@]+"${files[@]}"}; do [[ "$known" != "$real" ]] || dup=1; done
    [[ "$dup" == 0 ]] || continue
    files+=("$real")
    count=$((count + 1))
    [[ "$count" -le "$max_files" ]] || fail "more than $max_files coverage files; name the reports in files"
  done <<< "$list"

  flags=()
  list="$(split "${COVERAGE_FLAGS:-}")"
  if [[ -n "$list" ]]; then
    while IFS= read -r item; do
      [[ "$item" =~ ^[A-Za-z0-9_.-]{1,45}$ && "$item" != -* ]] \
        || fail "a flag is letters, digits, '_', '.' and '-', at most 45 characters and not starting with '-'; got '${item//[[:cntrl:]]/?}'"
      flags+=("$item")
    done <<< "$list"
    [[ ${#flags[@]} -le 20 ]] || fail "more than 20 flags"
  fi

  name="${COVERAGE_NAME:-}"
  if [[ -n "$name" ]]; then
    [[ ${#name} -le 100 && "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ ]] \
      || fail "name is at most 100 letters, digits, '.', '_', '/' and '-', starting with a letter or digit"
  fi

  sha="${COMMIT_SHA:-}"
  [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || fail "COMMIT_SHA is not a 40-character commit id"
  slug="${REPO_SLUG:-}"
  [[ "$slug" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*/[A-Za-z0-9_.-]+$ && ${#slug} -le 200 ]] || fail "REPO_SLUG is not owner/repo"
  branch="${BRANCH_NAME:-}"
  case "$branch" in
    *[[:cntrl:]]*) fail "BRANCH_NAME holds a control character" ;;
  esac
  [[ ${#branch} -le 255 ]] || fail "BRANCH_NAME is longer than 255 characters"
  pr="${PR_NUMBER:-}"
  [[ -z "$pr" || "$pr" =~ ^[1-9][0-9]{0,9}$ ]] || fail "PR_NUMBER is not a pull request number"
  build="${BUILD_ID:-}"
  [[ -z "$build" || "$build" =~ ^[0-9]{1,20}$ ]] || fail "BUILD_ID is not a run id"
  build_url="${BUILD_URL:-}"
  [[ -z "$build_url" || ( ${#build_url} -le 500 && "$build_url" =~ ^https://[A-Za-z0-9._/:-]+$ ) ]] || fail "BUILD_URL is not an https URL"

  codecov="${CODECOV:-}"
  want="${CODECOV_VERSION:-}"
  [[ "$codecov" == /* && -f "$codecov" && ! -L "$codecov" && -x "$codecov" ]] \
    || fail "CODECOV is not the Codecov CLI binary; scripts/install_codecov.sh installs the pinned release"
  [[ "$want" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "CODECOV_VERSION is not a release version"

  umask 077
  tmp="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/codecov-upload.XXXXXX")"
  cleanup_dir="$tmp"
  chmod 700 "$tmp"
  mkdir "$tmp/home" "$tmp/empty"
  cli_home="$tmp/home"
  cli_cwd="$tmp/empty"
  got="$(cd "$cli_cwd" && HOME="$cli_home" NO_COLOR=1 "$codecov" --version 2>&1 < /dev/null)" \
    || fail "the Codecov CLI does not start on this runner ('codecov --version' failed)"
  case "$got" in
    *"version $want") ;;
    *) fail "the Codecov CLI binary is not the pinned $want" ;;
  esac
}

describe() {
  local path resume
  # The names are checked, and the runner still reads no command among them.
  resume="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
  [[ "$resume" =~ ^[0-9a-f]{32}$ ]] || fail "cannot make a token to stop workflow commands"
  echo "::stop-commands::$resume"
  echo "repository: $slug"
  echo "commit: $sha"
  echo "branch: ${branch:-not sent}"
  echo "pull request: ${pr:-none}"
  echo "flags: ${flags[*]:-none}"
  echo "files: ${#files[@]}"
  for path in "${files[@]}"; do echo "  ${path#"$dir"/}"; done
  echo "codecov cli: $CODECOV_VERSION"
  echo "::$resume::"
}

plan() {
  check_settings
  describe
  output "files=${#files[@]}"
  output "uploaded=false"
  summary "### Coverage upload" "" "- Commit: \`$sha\`" "- Files: ${#files[@]}" "- Flags: ${flags[*]:-none}" \
    "- Codecov CLI: $CODECOV_VERSION" "" "Checked. This step sent nothing."
}

upload() {
  local rc path item
  local -a args
  check_settings

  # A pasted secret often ends with a line break.
  token="${token//$cr/}"; token="${token%"$nl"}"
  [[ -n "${token//[[:space:]]/}" ]] \
    || fail "codecov_token is not set. Pass the repository upload token to the workflow by name."
  case "$token" in
    *[[:cntrl:]]*|*[[:space:]]*) fail "codecov_token holds a space, a line break or another control character; it is one word" ;;
  esac

  # Every value is one argument in --option=value form, so none is read as
  # an option. --fail-on-error always: without it the CLI exits 0 when
  # Codecov refuses the upload, and FAIL_ON_ERROR is judged below.
  args=(--disable-telem upload-process --fail-on-error --disable-search --plugin=noop
    --git-service=github "--sha=$sha" "--slug=$slug" "--network-root-folder=$cli_cwd")
  if [[ -n "$branch" ]]; then args+=("--branch=$branch"); fi
  if [[ -n "$pr" ]]; then args+=("--pr=$pr"); fi
  if [[ -n "$build" ]]; then args+=("--build=$build"); fi
  if [[ -n "$build_url" ]]; then args+=("--build-url=$build_url"); fi
  if [[ -n "$name" ]]; then args+=("--name=$name"); fi
  for item in ${flags[@]+"${flags[@]}"}; do args+=("--flag=$item"); done
  for path in "${files[@]}"; do args+=("--file=$path"); done

  describe
  cd "$cli_cwd"
  echo "::group::codecov upload-process"
  rc=0
  # The private home, an empty directory, nothing on stdin.
  HOME="$cli_home" NO_COLOR=1 CODECOV_TOKEN="$token" "$codecov" "${args[@]}" < /dev/null || rc=$?
  echo "::endgroup::"
  unset token
  output "files=${#files[@]}"
  if [[ "$rc" != 0 ]]; then
    output "uploaded=false"
    if [[ "${FAIL_ON_ERROR:-}" == true ]]; then
      fail "the Codecov CLI exited $rc; the coverage was not uploaded."
    fi
    echo "::warning::the Codecov CLI exited $rc; the coverage was not uploaded. fail_on_error is off, so the run passes."
    summary "" "The upload failed (Codecov CLI exit $rc); \`fail_on_error\` is off."
    return 0
  fi
  output "uploaded=true"
  summary "" "Uploaded ${#files[@]} coverage file(s) for \`$sha\` with Codecov CLI $CODECOV_VERSION."
  echo "::notice::Uploaded ${#files[@]} coverage file(s) to Codecov"
}

case "${1:-}" in
  plan) plan ;;
  upload) upload ;;
  *) echo "usage: codecov_upload.sh plan|upload" >&2; exit 2 ;;
esac
