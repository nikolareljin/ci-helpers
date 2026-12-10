#!/usr/bin/env bash
# SCRIPT: railway_deploy.sh
# DESCRIPTION: The steps of railway-deploy.yml: check a deploy before
#              anything is sent, and point a Railway service at a container
#              image named by digest (scripts/railway_api.py).
#
#   plan    Check the settings (scripts/railway_api.py check). No token is
#           read and nothing is contacted.
#   deploy  The checks of plan, then the deploy.
#
#   DEPLOY_PROJECT     the ID of the Railway project
#   DEPLOY_ENVIRONMENT the ID of the environment in the project
#   DEPLOY_SERVICE     the ID of the service
#   DEPLOY_IMAGE       the image, named by digest
#   DEPLOY_AUTH_KIND  project (default) or account
#   DEPLOY_WAIT_SECONDS
#                      how long the deployment is watched. Default 900
#   RAILWAY_TOKEN      deploy: the token
#
#              No Railway CLI runs: the deploy is scripts/railway_api.py,
#              the Python standard library. The token reaches that one
#              process in its environment only. It is never an argument,
#              never printed and never written to a file. The process
#              starts with no environment but the few variables set here, a
#              PATH that holds no program, a private HOME that is removed
#              on exit, and nothing on stdin.
#
#              Writes `target` (and `deployed`, `deployment_id` and `url`)
#              to GITHUB_OUTPUT when it is set.
# USAGE: env DEPLOY_PROJECT=<id> DEPLOY_ENVIRONMENT=<id> DEPLOY_SERVICE=<id> \
#          DEPLOY_IMAGE=<image>@sha256:<digest> bash scripts/railway_deploy.sh plan
#        the same settings and RAILWAY_TOKEN=...:
#          bash scripts/railway_deploy.sh deploy
# EXIT: 0 done, 1 refused or failed, 2 usage.
# ----------------------------------------------------
# Functions the caller exported, before the first command: one named mktemp,
# sed or set would run in place of it. The assignment turns posix mode on,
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
export LC_ALL=C

# This script's own variables first: one the caller exported under the same
# name would stay exported and hand its value to python3 and sed. run_api
# starts railway_api.py from an emptied environment.
unset -v here token api_script api_home py project environment service image kind wait_seconds target
unset -v cleanup_dir here_v checked args item tmp rc url deployment
unset -v LC_ALL

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fail() { echo "::error::railway_deploy: $*" >&2; exit 1; }
output() { if [[ -n "${GITHUB_OUTPUT:-}" ]]; then echo "$1" >> "$GITHUB_OUTPUT"; fi; }
summary() { if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then printf '%s\n' "$@" >> "$GITHUB_STEP_SUMMARY"; fi; }

# Out of the environment before anything starts: only the one process that
# talks to Railway gets the token back. The other names are the ones the
# Railway CLI reads a login from.
token="${RAILWAY_TOKEN:-}"
unset RAILWAY_TOKEN RAILWAY_API_TOKEN
api_script="$here/railway_api.py"
cleanup_dir=""
cleanup() { if [[ -n "$cleanup_dir" ]]; then rm -rf -- "$cleanup_dir"; fi; }
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

# /usr/bin/python3: the deploy job's PATH is not trusted to name one.
python_bin() {
  [[ -x /usr/bin/python3 ]] \
    || fail "/usr/bin/python3 is missing; the runner needs Python 3.8 or later to check the settings and deploy"
  echo /usr/bin/python3
}

api_args() {
  printf '%s\0' "project=$project" "environment=$environment" "service=$service" "image=$image" \
    "token_kind=$kind" "wait=$wait_seconds"
}

# The settings a dry run can check. Sets project, environment, service,
# image, kind, wait_seconds, target and py.
check_settings() {
  local checked
  local -a args=()
  project="${DEPLOY_PROJECT:-}"
  environment="${DEPLOY_ENVIRONMENT:-}"
  service="${DEPLOY_SERVICE:-}"
  image="${DEPLOY_IMAGE:-}"
  kind="${DEPLOY_AUTH_KIND:-project}"
  wait_seconds="${DEPLOY_WAIT_SECONDS:-900}"
  py="$(python_bin)"
  # One copy of each rule: scripts/railway_api.py checks the settings, here
  # and again in the process that deploys.
  while IFS= read -r -d '' checked; do args+=("$checked"); done < <(api_args)
  checked="$("$py" -I "$api_script" check "${args[@]}")" \
    || fail "the settings were refused (above); nothing was sent"
  target="$(sed -n 's/^target=//p' <<< "$checked" | tail -n 1)"
  [[ "$target" == "$project/$environment/$service" ]] || fail "the settings check reported no service"
}

describe() {
  echo "project: $project"
  echo "environment: $environment"
  echo "service: $service"
  echo "image: $image"
  echo "token_kind: $kind"
  echo "wait_seconds: $wait_seconds"
}

plan() {
  check_settings
  describe
  output "target=$target"
  output "deployed=false"
  output "deployment_id="
  output "url="
  summary "### Railway deploy" "" "- Service: \`$target\`" "- Image: \`$image\`" "- Token kind: $kind" "" \
    "Checked. This step sent nothing."
}

# A private directory for the one process with the token: its HOME, its
# temp files, and an empty directory that is its whole PATH. Sets api_home.
private_home() {
  local tmp
  umask 077
  tmp="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/railway-deploy.XXXXXX")"
  cleanup_dir="$tmp"
  chmod 700 "$tmp"
  mkdir "$tmp/home" "$tmp/home/bin" "$tmp/home/tmp"
  api_home="$tmp/home"
}

# run_api <stdout file>
# scripts/railway_api.py with nothing of this shell's environment. The
# environment is built here, not by env(1), so the token is in no argument
# list. Every exported name goes first, and only the positional parameters
# and the variables unset at the top of this script are read after that.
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
    export RAILWAY_TOKEN="$token"
    cd "$api_home"
    exec "$py" -I "$api_script" deploy "${args[@]}" < /dev/null > "$1"
  )
}

deploy() {
  local rc url deployment
  check_settings
  token="${token//$'\r'/}"; token="${token%$'\n'}"
  [[ -n "${token//[[:space:]]/}" ]] \
    || fail "there is no Railway token. Pass it as the railway_token secret: secrets: railway_token: \${{ secrets.RAILWAY_TOKEN }}."
  case "$token" in
    *[![:graph:]]*) fail "the token holds white space, a control character or a character that is not ASCII" ;;
  esac
  private_home

  describe
  echo "::group::Railway deploy"
  rc=0
  run_api "$api_home/stdout" || rc=$?
  echo "::endgroup::"
  unset token
  deployment="$(sed -n 's/^deployment=//p' "$api_home/stdout" | tail -n 1)"
  url="$(sed -n 's/^url=//p' "$api_home/stdout" | tail -n 1)"
  [[ "$deployment" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] || deployment=""
  [[ "$url" =~ ^https://[a-z0-9.-]{1,253}$ ]] || url=""
  output "target=$target"
  output "deployment_id=$deployment"
  if [[ "$rc" != 0 || -z "$deployment" ]] || ! grep -qx 'state=done' "$api_home/stdout"; then
    output "deployed=false"
    output "url="
    if grep -qx 'unsure=deploy' "$api_home/stdout"; then
      fail "the deploy failed (above): starting the deployment got no clear answer and Railway may have started one. Read the service's deployments in Railway before the deploy runs again."
    fi
    if grep -qx 'unsure=update' "$api_home/stdout"; then
      fail "the deploy failed (above): setting the image got no clear answer. The service may name the new image; its next deployment would run it. Read the service in Railway."
    fi
    if grep -qx 'sent=true' "$api_home/stdout"; then
      fail "the deploy failed (above) after Railway started deployment $deployment. Read it in Railway."
    fi
    fail "the deploy failed (above). No deployment was started."
  fi
  output "deployed=true"
  output "url=$url"
  summary "" "Deployed \`$image\` to \`$target\` as deployment \`$deployment\`.${url:+ URL: $url}"
  echo "::notice::Deployed $image to $target as deployment $deployment"
}

case "${1:-}" in
  plan) plan ;;
  deploy) deploy ;;
  *) echo "usage: railway_deploy.sh plan|deploy" >&2; exit 2 ;;
esac
