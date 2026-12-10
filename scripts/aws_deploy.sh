#!/usr/bin/env bash
# SCRIPT: aws_deploy.sh
# DESCRIPTION: The steps of aws-deploy.yml: pack the built site, check a
#              deploy before anything is sent, and send the files to an S3
#              bucket with the job's GitHub OIDC token (scripts/aws_s3.py).
#
#   stage   Copy SOURCE_DIR without PAYLOAD_EXCLUDES and pack it as
#           OUT_DIR/payload.tar.gz with one top-level directory, payload/.
#           Never packed: a name that starts with a dot other than
#           .well-known (.git, .env, .aws), and __MACOSX. A symlink is
#           packed as the file or directory it points at. Refused: a
#           source outside SOURCE_ROOT, a device, fifo or socket, a symlink
#           that is absolute, holds `..`, points at nothing or points at a
#           directory it is in, a name with a control character or a
#           backslash, and what plan refuses in the payload.
#   plan    Check PAYLOAD_DIR and the settings (scripts/aws_s3.py check).
#           No token is read and nothing is contacted.
#   deploy  The checks of plan, then the deploy.
#
#   SOURCE_DIR         stage: the directory that is deployed (publish_dir)
#   SOURCE_ROOT        stage: it must resolve inside this directory
#   OUT_DIR            stage: an existing directory for payload.tar.gz
#   PAYLOAD_EXCLUDES   stage: comma-separated rsync exclude patterns
#   PAYLOAD_DIR        plan, deploy: the unpacked payload
#   DEPLOY_BUCKET      plan, deploy: the S3 bucket
#   DEPLOY_PREFIX      plan, deploy: a key prefix. Default empty
#   DEPLOY_REGION      plan, deploy: the bucket's region
#   DEPLOY_ROLE_ARN    plan, deploy: the IAM role to assume
#   DEPLOY_SYNC_DELETE plan, deploy: true deletes the keys under the prefix
#                      that are not files of the payload. Default false
#   DEPLOY_SYNC_DELETE_WHOLE_BUCKET
#                      plan, deploy: true lets sync_delete run with an empty
#                      prefix, where it reaches every key. Default false
#   DEPLOY_MAX_DELETES plan, deploy: the most keys one run deletes; more
#                      fails the run before any delete. Default 1000
#   DEPLOY_DISTRIBUTION        plan, deploy: a CloudFront distribution ID
#                              to invalidate. Default empty: none
#   DEPLOY_INVALIDATION_PATHS  plan, deploy: the paths. Default /*
#                      None of these is named AWS_*.
#   ACTIONS_ID_TOKEN_REQUEST_URL, ACTIONS_ID_TOKEN_REQUEST_TOKEN
#                      deploy: what the runner gives a job with
#                      `id-token: write` to ask for its OIDC token
#
#              No AWS CLI runs, and no SDK: the deploy is scripts/aws_s3.py,
#              the Python standard library and Signature Version 4. There
#              is no stored AWS key: that process asks GitHub for the job's
#              OIDC token, STS for an hour of the role's credentials, and
#              keeps both in memory. The request token reaches that one
#              process in its environment only. It is never an argument,
#              never printed and never written to a file. The process
#              starts with no environment but the few variables set here, a
#              PATH that holds no program, a private HOME that is removed
#              on exit, and nothing on stdin.
#
#              Writes `files` (and, for plan and deploy, `deployed`,
#              `uploaded`, `deleted` and `invalidation_id`) to GITHUB_OUTPUT
#              when it is set.
# USAGE: env SOURCE_DIR=dist SOURCE_ROOT=. OUT_DIR=/tmp/out bash scripts/aws_deploy.sh stage
#        env PAYLOAD_DIR=/tmp/in/payload DEPLOY_BUCKET=<bucket> DEPLOY_REGION=<region> \
#          DEPLOY_ROLE_ARN=<arn> bash scripts/aws_deploy.sh plan
#        the same settings in a job with `id-token: write`:
#          bash scripts/aws_deploy.sh deploy
# EXIT: 0 done, 1 refused or failed, 2 usage.
# ----------------------------------------------------
# Functions the caller exported, before the first command: one named rsync,
# tar or set would run in place of it. The assignment turns posix mode on,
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
# name would stay exported and hand its value to rsync, tar and python3.
# run_api starts aws_s3.py from an emptied environment.
unset -v here nl cr oidc_token oidc_url api_script api_home py payload bucket prefix region role delete distribution
unset -v paths target files bytes cleanup_dir here_v src root out tree found list item pypath checked excludes args
unset -v tmp rc uploaded deleted invalidation note whole max_deletes
unset -v LC_ALL
export LC_ALL=C

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fail() { echo "::error::aws_deploy: $*" >&2; exit 1; }
output() { if [[ -n "${GITHUB_OUTPUT:-}" ]]; then echo "$1" >> "$GITHUB_OUTPUT"; fi; }
summary() { if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then printf '%s\n' "$@" >> "$GITHUB_STEP_SUMMARY"; fi; }

nl=$'\n'; cr=$'\r'
# Out of the environment before anything starts: only the one process that
# talks to AWS gets the request token back. The AWS_* names are the ones
# AWS's own tools read a login, a role or an address from.
oidc_token="${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}"
oidc_url="${ACTIONS_ID_TOKEN_REQUEST_URL:-}"
unset ACTIONS_ID_TOKEN_REQUEST_TOKEN ACTIONS_ID_TOKEN_REQUEST_URL \
  AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_SECURITY_TOKEN AWS_PROFILE AWS_DEFAULT_PROFILE \
  AWS_REGION AWS_DEFAULT_REGION AWS_ROLE_ARN AWS_ROLE_SESSION_NAME AWS_WEB_IDENTITY_TOKEN_FILE \
  AWS_CONFIG_FILE AWS_SHARED_CREDENTIALS_FILE AWS_ENDPOINT_URL AWS_ENDPOINT_URL_S3 AWS_ENDPOINT_URL_STS \
  AWS_CA_BUNDLE AWS_CONTAINER_CREDENTIALS_FULL_URI AWS_CONTAINER_CREDENTIALS_RELATIVE_URI \
  AWS_CONTAINER_AUTHORIZATION_TOKEN
api_script="$here/aws_s3.py"
cleanup_dir=""
cleanup() { if [[ -n "$cleanup_dir" ]]; then rm -rf -- "$cleanup_dir"; fi; }
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

# /usr/bin/python3 where there is one: the deploy job's PATH is not
# trusted to name it.
python_bin() {
  if [[ -x /usr/bin/python3 ]]; then echo /usr/bin/python3; return; fi
  [[ "${1:-}" != system ]] || fail "/usr/bin/python3 is missing; the deploy runner needs Python 3.8 or later to check and send the payload"
  command -v python3 || fail "python3 is not on PATH; the build runner needs Python 3.8 or later to check the site"
}

stage() {
  local src root out tree found list item pypath checked
  local -a excludes=()
  [[ -n "${SOURCE_DIR:-}" && -n "${SOURCE_ROOT:-}" && -n "${OUT_DIR:-}" ]] \
    || fail "stage needs SOURCE_DIR, SOURCE_ROOT and OUT_DIR"
  root="$(cd "$SOURCE_ROOT" && pwd -P)" || fail "SOURCE_ROOT is not a directory"
  [[ -d "$SOURCE_DIR" ]] \
    || fail "publish_dir is not a directory in working_directory. The build makes it: build_command, or files that are committed."
  src="$(cd "$SOURCE_DIR" && pwd -P)" || fail "publish_dir cannot be read"
  case "$src/" in
    "$root"/*) ;;
    *) fail "publish_dir resolves outside the checkout" ;;
  esac
  [[ -d "$OUT_DIR" && ! -L "$OUT_DIR" ]] || fail "OUT_DIR is not a directory"
  out="$(cd "$OUT_DIR" && pwd -P)"
  case "$out/" in
    "$src"/*) fail "OUT_DIR is inside publish_dir" ;;
  esac
  command -v rsync >/dev/null 2>&1 || fail "rsync is not on PATH; the build runner needs rsync to pack the site"
  command -v tar >/dev/null 2>&1 || fail "tar is not on PATH; the build runner needs tar to pack the site"
  pypath="$(python_bin)"

  list="${PAYLOAD_EXCLUDES:-}"
  case "$list" in
    *[[:cntrl:]]*) fail "payload_excludes holds a control character; it is one line of comma-separated patterns" ;;
  esac
  while [[ -n "$list" ]]; do
    item="${list%%,*}"
    if [[ "$list" == *,* ]]; then list="${list#*,}"; else list=""; fi
    item="${item#"${item%%[![:space:]]*}"}"
    item="${item%"${item##*[![:space:]]}"}"
    [[ -n "$item" ]] || continue
    excludes+=("--exclude=$item")
  done

  tree="$(mktemp -d "$out/tree.XXXXXX")"
  cleanup_dir="$tree"
  mkdir "$tree/links" "$tree/payload"
  # First match wins. The caller's excludes first, so one of them can leave
  # .well-known out; then every other name that starts with a dot (.git,
  # .env, the library's own checkouts) and __MACOSX, at any depth.
  rsync -a ${excludes[@]+"${excludes[@]}"} --include=.well-known --exclude='.*' --exclude='__MACOSX*' \
    -- "$src/" "$tree/links/" \
    || fail "cannot copy publish_dir"

  found="$(find "$tree/links" ! -type f ! -type d ! -type l -print | head -n 1)"
  [[ -z "$found" ]] || fail "'${found#"$tree/links/"}' is a device, fifo or socket. Leave it out with payload_excludes."
  found="$(find "$tree/links" \( -name '*[[:cntrl:]]*' -o -name '*\\*' \) -print | head -n 1 | tr -d '[:cntrl:]')"
  [[ -z "$found" ]] || fail "a name in publish_dir holds a control character or a backslash ('${found#"$tree/links/"}'). Leave it out with payload_excludes."
  while IFS= read -r found; do
    case "/$(readlink "$found")/" in
      //*|*/../*) fail "the symlink '${found#"$tree/links/"}' is absolute or holds '..'. Only a relative link that points down is followed: leave it out with payload_excludes." ;;
    esac
  done < <(find "$tree/links" -type l -print)
  # S3 holds objects. A link is sent as what it points at, copied here, in
  # the job with no token; a link to something left out points at nothing.
  rsync -aL -- "$tree/links/" "$tree/payload/" \
    || fail "a symlink in publish_dir points at nothing that is packed, or at a directory it is in. Leave it out with payload_excludes."
  rm -rf -- "$tree/links"
  # What the deploy job refuses, refused here first.
  checked="$("$pypath" -I "$api_script" payload "$tree/payload")" \
    || fail "the site was refused (above); nothing was packed"
  files="$(sed -n 's/^files=//p' <<< "$checked" | tail -n 1)"
  (cd "$tree" && COPYFILE_DISABLE=1 tar -czf "$out/payload.tar.gz" payload) \
    || fail "cannot pack the payload"
  output "files=$files"
  echo "Packed $files file(s) for the deploy job."
}

# The arguments of scripts/aws_s3.py check and deploy, from the variables
# check_settings sets.
api_args() {
  printf '%s\0' "payload=$payload" "bucket=$bucket" "prefix=$prefix" "region=$region" "role=$role" \
    "distribution=$distribution" "paths=$paths" "delete=$delete" "whole=$whole" "max=$max_deletes"
}

# The settings a dry run can check. Sets payload, bucket, prefix, region,
# role, delete, whole, max_deletes, distribution, paths, target, files,
# bytes and py.
check_settings() {
  local checked
  local -a args=()
  payload="${PAYLOAD_DIR:-}"
  [[ -n "$payload" && -d "$payload" && ! -L "$payload" ]] || fail "PAYLOAD_DIR is not a directory"
  payload="$(cd "$payload" && pwd -P)"
  bucket="${DEPLOY_BUCKET:-}"
  prefix="${DEPLOY_PREFIX:-}"
  region="${DEPLOY_REGION:-}"
  role="${DEPLOY_ROLE_ARN:-}"
  delete="${DEPLOY_SYNC_DELETE:-false}"
  whole="${DEPLOY_SYNC_DELETE_WHOLE_BUCKET:-false}"
  max_deletes="${DEPLOY_MAX_DELETES:-1000}"
  distribution="${DEPLOY_DISTRIBUTION:-}"
  paths="${DEPLOY_INVALIDATION_PATHS:-/*}"
  py="$(python_bin system)"
  # One copy of each rule: scripts/aws_s3.py checks the settings and the
  # payload, here and again in the process that deploys.
  while IFS= read -r -d '' checked; do args+=("$checked"); done < <(api_args)
  checked="$("$py" -I "$api_script" check "${args[@]}")" \
    || fail "the settings or the payload were refused (above); nothing was sent"
  files="$(sed -n 's/^files=//p' <<< "$checked" | tail -n 1)"
  bytes="$(sed -n 's/^bytes=//p' <<< "$checked" | tail -n 1)"
  [[ "$files" =~ ^[0-9]+$ && "$bytes" =~ ^[0-9]+$ ]] || fail "the payload check reported no file count"
  prefix="${prefix%/}"
  target="s3://$bucket/${prefix:+$prefix/}"
}

describe() {
  echo "target: $target"
  echo "region: $region"
  echo "role: $role"
  echo "files: $files"
  echo "bytes: $bytes"
  echo "sync_delete: $delete"
  echo "max_deletes: $max_deletes"
  echo "invalidation: ${distribution:-none}"
}

plan() {
  check_settings
  describe
  output "files=$files"
  output "deployed=false"
  output "uploaded=0"
  output "deleted=0"
  output "invalidation_id="
  summary "### AWS deploy" "" "- Target: \`$target\` ($region)" "- Role: \`$role\`" "- Files in the payload: $files" \
    "- Delete keys that are not in the payload: $delete (at most $max_deletes)" "- CloudFront invalidation: ${distribution:-none}" \
    "" "Checked. This step sent nothing."
}

# A private directory for the one process with the token: its HOME, its
# temp files, and an empty directory that is its whole PATH. Sets api_home.
private_home() {
  local tmp
  umask 077
  tmp="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/aws-deploy.XXXXXX")"
  cleanup_dir="$tmp"
  chmod 700 "$tmp"
  mkdir "$tmp/home" "$tmp/home/bin" "$tmp/home/tmp"
  api_home="$tmp/home"
}

# run_api <stdout file>
# scripts/aws_s3.py with nothing of this shell's environment. The
# environment is built here, not by env(1), so the request token is in no
# argument list. Every exported name goes first, and only the positional
# parameters and the variables unset at the top of this script are read
# after that: a name the caller exported cannot stand in for one of them.
run_api() {
  local -a args=()
  local item
  while IFS= read -r -d '' item; do args+=("$item"); done < <(api_args)
  (
    for here_v in $(compgen -e); do unset "$here_v" 2>/dev/null || true; done
    # An exported function travels in the environment too.
    while read -r _ _ here_v; do unset -f "$here_v" 2>/dev/null || true; done < <(declare -Fx)
    unset here_v
    export PATH="$api_home/bin" HOME="$api_home" TMPDIR="$api_home/tmp" LANG=C.UTF-8
    export ACTIONS_ID_TOKEN_REQUEST_TOKEN="$oidc_token" ACTIONS_ID_TOKEN_REQUEST_URL="$oidc_url"
    cd "$api_home"
    exec "$py" -I "$api_script" deploy "${args[@]}" < /dev/null > "$1"
  )
}

deploy() {
  local rc uploaded deleted invalidation note
  check_settings

  # No stored key: the runner hands a job with `id-token: write` an address
  # and a token to ask for its OIDC token with.
  oidc_token="${oidc_token//$cr/}"; oidc_token="${oidc_token%"$nl"}"
  [[ -n "${oidc_token//[[:space:]]/}" && -n "${oidc_url//[[:space:]]/}" ]] \
    || fail "the job has no OIDC request token (ACTIONS_ID_TOKEN_REQUEST_TOKEN and ACTIONS_ID_TOKEN_REQUEST_URL). The job that calls this workflow must grant \`id-token: write\`."
  case "$oidc_token$oidc_url" in
    *[![:graph:]]*) fail "the OIDC request token or its address holds white space, a control character or a character that is not ASCII" ;;
  esac
  private_home

  describe
  echo "::group::AWS deploy"
  rc=0
  run_api "$api_home/stdout" || rc=$?
  echo "::endgroup::"
  unset oidc_token
  uploaded="$(sed -n 's/^uploaded=//p' "$api_home/stdout" | tail -n 1)"
  deleted="$(sed -n 's/^deleted=//p' "$api_home/stdout" | tail -n 1)"
  invalidation="$(sed -n 's/^invalidation_id=//p' "$api_home/stdout" | tail -n 1)"
  [[ "$uploaded" =~ ^[0-9]+$ ]] || uploaded=0
  [[ "$deleted" =~ ^[0-9]+$ ]] || deleted=0
  [[ "$invalidation" =~ ^[A-Z0-9]{1,64}$ ]] || invalidation=""
  output "files=$files"
  output "uploaded=$uploaded"
  output "deleted=$deleted"
  output "invalidation_id=$invalidation"
  if [[ "$rc" != 0 ]] || ! grep -qx 'state=done' "$api_home/stdout"; then
    output "deployed=false"
    if [[ "$uploaded" == "$files" ]]; then
      # unsure=<step>: the last try of a write got no clear answer.
      case "$(sed -n 's/^unsure=//p' "$api_home/stdout" | tail -n 1)" in
        delete) fail "the deploy failed (above) after every file was uploaded: $deleted key(s) were deleted, and one more delete got no clear answer, so that key may be gone too" ;;
        invalidation) fail "the deploy failed (above) after every file was uploaded and $deleted key(s) deleted: the invalidation got no clear answer and may have been created. The distribution's Invalidations page in CloudFront shows it." ;;
      esac
      fail "the deploy failed (above) after every file was uploaded: the bucket holds the new files, and a delete or the invalidation did not finish"
    fi
    fail "the deploy failed (above). Files uploaded before it failed are in the bucket; nothing was deleted."
  fi
  output "deployed=true"
  note=""
  if [[ -n "$invalidation" ]]; then note=" CloudFront invalidation \`$invalidation\`."; fi
  summary "" "Deployed to \`$target\`: $files file(s) uploaded, $deleted key(s) deleted.$note"
  echo "::notice::Deployed $files file(s) to $target, $deleted key(s) deleted${invalidation:+, invalidation $invalidation}"
}

case "${1:-}" in
  stage) stage ;;
  plan) plan ;;
  deploy) deploy ;;
  *) echo "usage: aws_deploy.sh stage|plan|deploy" >&2; exit 2 ;;
esac
