#!/usr/bin/env bash
# SCRIPT: artifactory_publish.sh
# DESCRIPTION: The library steps of artifactory-publish.yml: collect the
#              built files, check a publish before anything is sent, and
#              upload those files, as they are, to an Artifactory repository
#              (scripts/artifactory_api.py).
#
#   stage    Expand SOURCE_PATTERNS (one glob per line) in WORK_DIR, copy
#            each match into OUT_DIR/files and write OUT_DIR/manifest (a
#            sha256 per file). Refused: a pattern that is absolute or holds
#            `..`, one that matches nothing, a match that is a directory or
#            a symlink or resolves outside WORK_DIR, two matches with the
#            same file name, and what artifactory_api.py refuses (a name
#            with a character other than letters, digits and '._+~-', a file
#            over MAX_FILE_BYTES). Writes files and manifest_sha256 to
#            GITHUB_OUTPUT.
#   plan     Check PAYLOAD_DIR and MANIFEST against EXPECT_MANIFEST_SHA256
#            and the settings, then ask Artifactory, with no credential,
#            whether a file exists at the target. One that does is refused
#            unless ALLOW_OVERWRITE is true; a server that wants a
#            credential to answer is asked again by publish. No secret is
#            read.
#   publish  The checks of plan, then the upload with the credential.
#
#   SOURCE_PATTERNS        stage: the files to upload, globs in WORK_DIR
#   WORK_DIR               stage: a directory in the checkout
#   OUT_DIR                stage: an empty directory for files/ and manifest
#   PAYLOAD_DIR            plan, publish: the files, as the pack job made them
#   MANIFEST               plan, publish: the manifest, as the pack job made it
#   EXPECT_MANIFEST_SHA256 plan, publish: its sha256, as stage reported it
#   PUBLISH_BASE_URL       plan, publish: https://<host>[/artifactory]
#   PUBLISH_REPOSITORY     plan, publish: the repository key
#   PUBLISH_TARGET_PATH    plan, publish: the folder in it; empty for its root
#   ALLOW_OVERWRITE        plan, publish: true replaces a file that exists.
#                          Default false
#   MAX_FILE_BYTES         all: the largest file taken. Default 2147483648
#   BUILD_INFO             plan, publish: true also publishes build-info
#                          after every file is uploaded. Default false
#   BUILD_NAME             plan, publish: the build name, with BUILD_INFO
#   BUILD_NUMBER           plan, publish: the build number, with BUILD_INFO
#   BUILD_URL              plan, publish: the run URL, with BUILD_INFO
#                          None of these is named ARTIFACTORY_* or JFROG_*.
#   ARTIFACTORY_TOKEN      publish: an access token, or
#   ARTIFACTORY_USER       publish: a user and
#   ARTIFACTORY_PASSWORD   publish: its password or API key
#
#              No JFrog CLI runs. The credential reaches the one process
#              that talks to Artifactory, in its environment only. It is
#              never an argument, never printed and never written to a
#              file. The process starts with no environment but the few
#              variables set here, a PATH that holds no program, a private
#              HOME that is removed on exit, and nothing on stdin.
#
#              Writes `files`, `uploaded`, `published` and `build_info` to
#              GITHUB_OUTPUT when it is set.
# USAGE: env SOURCE_PATTERNS='dist/*.zip' WORK_DIR=. OUT_DIR=/tmp/out bash scripts/artifactory_publish.sh stage
#        env PAYLOAD_DIR=... MANIFEST=... EXPECT_MANIFEST_SHA256=... PUBLISH_BASE_URL=... \
#          PUBLISH_REPOSITORY=... PUBLISH_TARGET_PATH=... bash scripts/artifactory_publish.sh plan
#        the same with ARTIFACTORY_TOKEN=... bash scripts/artifactory_publish.sh publish
# EXIT: 0 done, 1 refused or failed, 2 usage.
# ----------------------------------------------------
# Functions the caller exported, before the first command: one named
# python3, cp or set would run in place of it. The assignment turns posix
# mode on, where `unset` is the builtin whatever functions exist. The loop
# runs with it off again: bash 3.2 in posix mode does not unset a name with
# a hyphen. Posix mode turns inherit_errexit on and leaves it on (bash 4.4
# and later; 3.2 has no such option), so it is turned off again.
POSIXLY_CORRECT=1
unset -f unset set compgen
unset -v POSIXLY_CORRECT fn
set -f; for fn in $(compgen -A function); do unset -f -- "$fn"; done
set +f; unset -v fn
shopt -u inherit_errexit 2>/dev/null || :
set -euo pipefail
set +xv

# This script's own variables first: one the caller exported under the same
# name would stay exported and hand its value to cp and python3. run_api
# starts artifactory_api.py from an emptied environment.
unset -v here nl cr token user password api_script api_home py cleanup_dir here_v limit args files bytes
unset -v root out pattern rel hits hits_list match dir base names count rc uploaded existing checked tmp test_timeout
unset -v LC_ALL
export LC_ALL=C

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
fail() { echo "::error::artifactory_publish: $*" >&2; exit 1; }
output() { if [[ -n "${GITHUB_OUTPUT:-}" ]]; then echo "$1" >> "$GITHUB_OUTPUT"; fi; }
summary() { if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then printf '%s\n' "$@" >> "$GITHUB_STEP_SUMMARY"; fi; }

nl=$'\n'; cr=$'\r'
# Out of the environment before anything starts: only the one process that
# talks to Artifactory gets them back. The JFROG_* names are the ones the
# JFrog CLI reads a server or a login from.
token="${ARTIFACTORY_TOKEN:-}"
user="${ARTIFACTORY_USER:-}"
password="${ARTIFACTORY_PASSWORD:-}"
unset ARTIFACTORY_TOKEN ARTIFACTORY_USER ARTIFACTORY_PASSWORD JFROG_CLI_HOME_DIR JFROG_URL JFROG_ACCESS_TOKEN
api_script="$here/artifactory_api.py"
cleanup_dir=""
cleanup() { if [[ -n "$cleanup_dir" ]]; then rm -rf -- "$cleanup_dir"; fi; }
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum -- "$1" | cut -d' ' -f1
  else shasum -a 256 -- "$1" | cut -d' ' -f1; fi
}

# /usr/bin/python3 where there is one: the publish job's PATH is not
# trusted to name it.
python_bin() {
  if [[ -x /usr/bin/python3 ]]; then echo /usr/bin/python3; return; fi
  [[ "${1:-}" != system ]] || fail "/usr/bin/python3 is missing; the publish runner needs Python 3.8 or later"
  command -v python3 || fail "python3 is not on PATH; the build runner needs Python 3.8 or later"
}

read_limit() {
  limit="${MAX_FILE_BYTES:-2147483648}"
  [[ "$limit" =~ ^[1-9][0-9]{0,14}$ ]] || fail "max_file_bytes must be a positive whole number; got '$limit'"
}

stage() {
  local root out pattern rel hits hits_list match dir base names count
  [[ -n "${SOURCE_PATTERNS:-}" && -n "${WORK_DIR:-}" && -n "${OUT_DIR:-}" ]] \
    || fail "stage needs SOURCE_PATTERNS, WORK_DIR and OUT_DIR"
  read_limit
  [[ -d "$WORK_DIR" ]] || fail "working_directory is not a directory in the checkout"
  root="$(cd "$WORK_DIR" && pwd -P)" || fail "working_directory cannot be read"
  [[ -d "$OUT_DIR" && ! -L "$OUT_DIR" ]] || fail "OUT_DIR is not a directory"
  out="$(cd "$OUT_DIR" && pwd -P)"
  [[ -z "$(find "$out" -mindepth 1 -maxdepth 1 -print)" ]] || fail "OUT_DIR is not empty"
  mkdir "$out/files"
  names=" "
  count=0
  while IFS= read -r pattern; do
    pattern="${pattern//$cr/}"
    pattern="${pattern#"${pattern%%[![:space:]]*}"}"
    pattern="${pattern%"${pattern##*[![:space:]]}"}"
    [[ -n "$pattern" ]] || continue
    case "/$pattern/" in
      //*|*/../*|*/./*) fail "source_pattern '$pattern' is absolute or holds '.' or '..'; it is a glob in working_directory" ;;
    esac
    hits=0
    # One match per line; a name with a line break fails the check below.
    set -f; IFS=$nl
    # shellcheck disable=SC2207  # split on line breaks only, with globbing off
    hits_list=($(cd "$root" || exit 0; compgen -G "$pattern" || :))
    IFS=$' \t\n'; set +f
    for rel in ${hits_list[@]+"${hits_list[@]}"}; do
      [[ -n "$rel" ]] || continue
      [[ "$rel" =~ ^[A-Za-z0-9_][A-Za-z0-9._/+~-]*$ && "/$rel/" != */../* ]] \
        || fail "'$rel' holds a character other than letters, digits and '._/+~-'; it is not uploaded"
      match="$root/$rel"
      [[ ! -L "$match" ]] || fail "'$rel' is a symlink; upload the file itself"
      [[ -f "$match" ]] || fail "'$rel' is not a regular file; a pattern names files, not folders"
      dir="$(cd "$(dirname "$match")" && pwd -P)" || fail "cannot read the folder of '$rel'"
      case "$dir/" in
        "$root"/*) ;;
        *) fail "'$rel' resolves outside working_directory" ;;
      esac
      base="${match##*/}"
      case "$names" in
        *" $base "*) fail "two files are named '$base'; files are uploaded flat into target_path" ;;
      esac
      names="$names$base "
      cp -p -- "$match" "$out/files/$base" || fail "cannot copy '$rel'"
      count=$((count + 1)); hits=$((hits + 1))
    done
    [[ "$hits" -gt 0 ]] || fail "source_pattern '$pattern' matches no file in working_directory. The build makes them: build_command, or files that are committed."
  done <<< "$SOURCE_PATTERNS"
  [[ "$count" -gt 0 ]] || fail "source_pattern is empty"
  py="$(python_bin)"
  "$py" -I "$api_script" manifest "$out/files" "$limit" > "$out/manifest" \
    || fail "the files were refused (above); nothing was packed"
  output "files=$count"
  output "manifest_sha256=$(sha256_of "$out/manifest")"
  echo "Collected $count file(s) for the publish job:"
  sed 's/^/  /' "$out/manifest"
}

# Sets args, files, bytes and py.
check_settings() {
  local checked
  read_limit
  [[ -n "${PAYLOAD_DIR:-}" && -d "$PAYLOAD_DIR" && ! -L "$PAYLOAD_DIR" ]] || fail "PAYLOAD_DIR is not a directory"
  [[ -n "${MANIFEST:-}" && -f "$MANIFEST" && ! -L "$MANIFEST" ]] || fail "MANIFEST is not a file"
  [[ "${EXPECT_MANIFEST_SHA256:-}" =~ ^[0-9a-f]{64}$ ]] || fail "EXPECT_MANIFEST_SHA256 is not a sha256"
  [[ "$(sha256_of "$MANIFEST")" == "$EXPECT_MANIFEST_SHA256" ]] \
    || fail "the manifest is not the one the pack job made: its sha256 differs"
  [[ -n "${PUBLISH_BASE_URL:-}" ]] || fail "artifactory_url is empty; it is https://<host>/artifactory"
  [[ -n "${PUBLISH_REPOSITORY:-}" ]] || fail "repository is empty"
  case "${PUBLISH_BASE_URL}${PUBLISH_REPOSITORY}${PUBLISH_TARGET_PATH:-}" in
    *[[:cntrl:]]*|*[[:space:]]*) fail "artifactory_url, repository or target_path holds white space or a control character" ;;
  esac
  # The build_* values are read only with BUILD_INFO=true, as in the API script.
  if [[ "${BUILD_INFO:-false}" == true ]]; then
    case "${BUILD_NAME:-}${BUILD_NUMBER:-}${BUILD_URL:-}" in
      *[[:cntrl:]]*|*[[:space:]]*) fail "build_name, build_number or the build URL holds white space or a control character" ;;
    esac
  fi
  args=("base=$PUBLISH_BASE_URL" "repo=$PUBLISH_REPOSITORY" "target=${PUBLISH_TARGET_PATH:-}" "payload=$PAYLOAD_DIR"
    "manifest=$MANIFEST" "max=$limit" "overwrite=${ALLOW_OVERWRITE:-false}" "build=${BUILD_INFO:-false}"
    "build_name=${BUILD_NAME:-}" "build_number=${BUILD_NUMBER:-}" "build_url=${BUILD_URL:-}")
  py="$(python_bin system)"
  checked="$("$py" -I "$api_script" check "${args[@]}")" || fail "the settings or the files were refused (above); nothing was sent"
  files="$(sed -n 's/^files=//p' <<< "$checked" | tail -n 1)"
  bytes="$(sed -n 's/^bytes=//p' <<< "$checked" | tail -n 1)"
  [[ "$files" =~ ^[0-9]+$ && "$bytes" =~ ^[0-9]+$ ]] || fail "the check reported no file count"
}

describe() {
  echo "url: $PUBLISH_BASE_URL"
  echo "target: $PUBLISH_REPOSITORY/${PUBLISH_TARGET_PATH:-}"
  echo "files: $files ($bytes bytes)"
  echo "allow_overwrite: ${ALLOW_OVERWRITE:-false}"
  if [[ "${BUILD_INFO:-false}" == true ]]; then echo "build-info: ${BUILD_NAME:-} ${BUILD_NUMBER:-}"; fi
}

# A private directory for the one process with the credential: its HOME,
# its temp files, and an empty directory that is its whole PATH. Sets
# api_home.
private_home() {
  local tmp
  umask 077
  tmp="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/artifactory-publish.XXXXXX")"
  cleanup_dir="$tmp"
  chmod 700 "$tmp"
  mkdir "$tmp/home" "$tmp/home/bin" "$tmp/home/tmp"
  api_home="$tmp/home"
}

# run_api <command> <stdout file> [credential]
# scripts/artifactory_api.py with nothing of this shell's environment. The
# environment is built here, not by env(1), so the credential is in no
# argument list.
run_api() {
  local test_timeout="${CI_HELPERS_TEST_TIMEOUT:-}"
  (
    for here_v in $(compgen -e); do unset "$here_v" 2>/dev/null || true; done
    while read -r _ _ here_v; do unset -f "$here_v" 2>/dev/null || true; done < <(declare -Fx)
    unset here_v
    export PATH="$api_home/bin" HOME="$api_home" TMPDIR="$api_home/tmp" LANG=C.UTF-8
    # Read by the API script for http://127.0.0.1 only (the tests' stand-in).
    if [[ -n "$test_timeout" ]]; then export CI_HELPERS_TEST_TIMEOUT="$test_timeout"; fi
    if [[ "${3:-}" == credential ]]; then
      if [[ -n "$token" ]]; then export ARTIFACTORY_TOKEN="$token"; fi
      if [[ -n "$user" ]]; then export ARTIFACTORY_USER="$user"; fi
      if [[ -n "$password" ]]; then export ARTIFACTORY_PASSWORD="$password"; fi
    fi
    cd "$api_home"
    exec "$py" -I "$api_script" "$1" "${args[@]}" < /dev/null > "$2"
  )
}

plan() {
  local rc existing
  check_settings
  private_home
  describe
  rc=0
  run_api exists "$api_home/stdout" || rc=$?
  [[ "$rc" == 0 ]] || fail "asking Artifactory whether the files exist failed (above); nothing was sent"
  if grep -qx 'credential=needed' "$api_home/stdout"; then
    echo "::notice::artifactory_publish: $PUBLISH_BASE_URL wants a credential to list $PUBLISH_REPOSITORY; the publish step checks with it."
  else
    existing="$(sed -n 's/^existing=//p' "$api_home/stdout" | tail -n 1)"
    [[ "$existing" =~ ^[0-9]+$ ]] || fail "the existence check reported no count"
    if [[ "$existing" != 0 && "${ALLOW_OVERWRITE:-false}" != true ]]; then
      fail "$existing file(s) already exist at $PUBLISH_REPOSITORY/${PUBLISH_TARGET_PATH:-} (above). An artifact is published once; change target_path or the file names, or set allow_overwrite: true"
    fi
  fi
  output "files=$files"
  output "uploaded=0"
  output "published=false"
  output "build_info=false"
  summary "### Artifactory publish" "" "- Target: \`$PUBLISH_REPOSITORY/${PUBLISH_TARGET_PATH:-}\`" "- Files: $files" \
    "" "Checked. This step sent nothing."
}

publish() {
  local rc uploaded
  check_settings
  token="${token//$cr/}"; token="${token%"$nl"}"
  password="${password//$cr/}"; password="${password%"$nl"}"
  user="${user//$cr/}"; user="${user%"$nl"}"
  if [[ -n "$token" ]]; then
    [[ -z "$user$password" ]] || fail "both artifactory_token and artifactory_user/artifactory_password are set; pass one"
    case "$token" in *[![:graph:]]*) fail "artifactory_token holds white space, a control character or a character that is not ASCII; it is one word" ;; esac
  elif [[ -z "$user" || -z "$password" ]]; then
    fail "no credential: pass the artifactory_token secret, or both artifactory_user and artifactory_password. With the environment input, they are that GitHub Environment's."
  fi
  private_home
  describe
  echo "::group::Artifactory upload"
  rc=0
  run_api publish "$api_home/stdout" credential || rc=$?
  echo "::endgroup::"
  unset token user password
  uploaded="$(sed -n 's/^uploaded=//p' "$api_home/stdout" | tail -n 1)"
  [[ "$uploaded" =~ ^[0-9]+$ ]] || uploaded=0
  output "files=$files"
  output "uploaded=$uploaded"
  # Every file uploaded and read back: published, even when the build-info
  # after it fails.
  if grep -qx 'state=uploaded' "$api_home/stdout"; then output "published=true"; else output "published=false"; fi
  if grep -qx 'build_info=true' "$api_home/stdout"; then output "build_info=true"; else output "build_info=false"; fi
  if [[ "$rc" != 0 ]] || ! grep -qx 'state=done' "$api_home/stdout"; then
    if grep -qx 'unsure=build-info' "$api_home/stdout"; then
      fail "every file was uploaded, but the build-info PUT got no clear answer and is not sent again (above). Look at build ${BUILD_NAME:-} ${BUILD_NUMBER:-} in Artifactory before running again."
    fi
    if grep -qx 'state=uploaded' "$api_home/stdout"; then
      fail "every file was uploaded, but the build-info was not published (above)."
    fi
    if grep -qx 'unsure=upload' "$api_home/stdout"; then
      fail "the publish failed (above) after $uploaded of $files file(s) were uploaded: one more upload got no clear answer and is not sent again, so the target may have changed. Look at $PUBLISH_REPOSITORY/${PUBLISH_TARGET_PATH:-} in Artifactory before running again."
    fi
    fail "the publish failed (above). $uploaded of $files file(s) were uploaded before it failed."
  fi
  summary "" "Published $files file(s) to \`$PUBLISH_REPOSITORY/${PUBLISH_TARGET_PATH:-}\`."
  echo "::notice::Published $files file(s) to $PUBLISH_REPOSITORY/${PUBLISH_TARGET_PATH:-}"
  if [[ "${BUILD_INFO:-false}" == true ]]; then
    summary "" "Recorded build-info \`${BUILD_NAME:-} ${BUILD_NUMBER:-}\`."
    echo "::notice::Recorded build-info ${BUILD_NAME:-} ${BUILD_NUMBER:-}"
  fi
}

case "${1:-}" in
  stage) stage ;;
  plan) plan ;;
  publish) publish ;;
  *) echo "usage: artifactory_publish.sh stage|plan|publish" >&2; exit 2 ;;
esac
