#!/usr/bin/env bash
# SCRIPT: render_deploy.sh
# DESCRIPTION: The steps of render-deploy.yml: check a deploy before anything
#              is sent, and deploy a Render service with Render's REST API
#              (scripts/render_api.py).
#
#   plan    Check the settings (scripts/render_api.py check). No key is read
#           and nothing is contacted.
#   deploy  The checks of plan, then the deploy.
#
#   DEPLOY_SERVICE_ID  the ID of the Render service, srv-...
#   DEPLOY_IMAGE       for a service that runs an image: the image, named by
#                      digest. Default empty
#   DEPLOY_COMMIT      for a service built from a repository: the full
#                      commit SHA. Default empty. Exactly one of the two.
#   DEPLOY_CLEAR_CACHE true clears the build cache (commit only). Default
#                      false
#   DEPLOY_WAIT_SECONDS
#                      how long the deploy is watched. Default 900
#   RENDER_API_KEY     deploy: a Render API key
#
#              No Render CLI runs, no deploy hook is called, and no client
#              library is used: the deploy is scripts/render_api.py, the
#              Python standard library. The API key reaches that one process
#              in its environment only. It is never an argument, never
#              printed and never written to a file. The process starts with
#              no environment but the few variables set here, a PATH that
#              holds no program, a private HOME that is removed on exit, and
#              nothing on stdin.
#
#              Writes `target` (and `deployed`, `deploy_id`, `status` and
#              `url`) to GITHUB_OUTPUT when it is set.
# USAGE: env DEPLOY_SERVICE_ID=srv-... DEPLOY_IMAGE=<image>@sha256:<digest> \
#          bash scripts/render_deploy.sh plan
#        the same settings with RENDER_API_KEY set:
#          bash scripts/render_deploy.sh deploy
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

# This script's own variables first: one the caller exported under the same
# name would stay exported and hand its value to python3 and sed. run_api
# starts render_api.py from an emptied environment.
unset -v here nl cr api_key api_script api_home py service image commit clear_cache wait_seconds target
unset -v cleanup_dir here_v checked args item tmp rc url deploy_id status
unset -v LC_ALL
export LC_ALL=C

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fail() { echo "::error::render_deploy: $*" >&2; exit 1; }
output() { if [[ -n "${GITHUB_OUTPUT:-}" ]]; then echo "$1" >> "$GITHUB_OUTPUT"; fi; }
summary() { if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then printf '%s\n' "$@" >> "$GITHUB_STEP_SUMMARY"; fi; }

nl=$'\n'; cr=$'\r'
# Out of the environment before anything starts: only the one process that
# talks to Render gets the key back. RENDER_API_URL is cleared too, in case
# a later version of a Render tool reads it.
api_key="${RENDER_API_KEY:-}"
unset RENDER_API_KEY RENDER_API_URL RENDER_HOST
api_script="$here/render_api.py"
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

# The arguments of scripts/render_api.py check and deploy, from the
# variables check_settings sets.
api_args() {
  printf '%s\0' "service=$service" "image=$image" "commit=$commit" "clear_cache=$clear_cache" "wait=$wait_seconds"
}

# The settings a dry run can check. Sets service, image, commit,
# clear_cache, wait_seconds, target and py.
check_settings() {
  local checked
  local -a args=()
  service="${DEPLOY_SERVICE_ID:-}"
  image="${DEPLOY_IMAGE:-}"
  commit="${DEPLOY_COMMIT:-}"
  clear_cache="${DEPLOY_CLEAR_CACHE:-false}"
  wait_seconds="${DEPLOY_WAIT_SECONDS:-900}"
  py="$(python_bin)"
  # One copy of each rule: scripts/render_api.py checks the settings, here
  # and again in the process that deploys.
  while IFS= read -r -d '' checked; do args+=("$checked"); done < <(api_args)
  checked="$("$py" -I "$api_script" check "${args[@]}")" \
    || fail "the settings were refused (above); nothing was sent"
  target="$(sed -n 's/^target=//p' <<< "$checked" | tail -n 1)"
  [[ "$target" == "$service" ]] || fail "the settings check reported no service"
}

describe() {
  echo "service: $target"
  if [[ -n "$image" ]]; then echo "image: $image"; else echo "commit: $commit"; echo "clear_cache: $clear_cache"; fi
  echo "wait_seconds: $wait_seconds"
}

what() { if [[ -n "$image" ]]; then echo "\`$image\`"; else echo "commit \`$commit\`"; fi; }

plan() {
  check_settings
  describe
  output "target=$target"
  output "deployed=false"
  output "deploy_id="
  output "status="
  output "url="
  summary "### Render deploy" "" "- Service: \`$target\`" "- Deploys: $(what)" "" "Checked. This step sent nothing."
}

# A private directory for the one process with the key: its HOME, its temp
# files, and an empty directory that is its whole PATH. Sets api_home.
private_home() {
  local tmp
  umask 077
  tmp="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/render-deploy.XXXXXX")"
  cleanup_dir="$tmp"
  chmod 700 "$tmp"
  mkdir "$tmp/home" "$tmp/home/bin" "$tmp/home/tmp"
  api_home="$tmp/home"
}

# run_api <stdout file>
# scripts/render_api.py with nothing of this shell's environment. The
# environment is built here, not by env(1), so the key is in no argument
# list. Every exported name goes first, and only the positional parameters
# and the variables unset at the top of this script are read after that: a
# name the caller exported cannot stand in for one of them.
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
    export RENDER_API_KEY="$api_key"
    cd "$api_home"
    exec "$py" -I "$api_script" deploy "${args[@]}" < /dev/null > "$1"
  )
}

deploy() {
  local rc url deploy_id status
  check_settings

  api_key="${api_key//$cr/}"; api_key="${api_key%"$nl"}"
  [[ -n "${api_key//[[:space:]]/}" ]] \
    || fail "there is no Render API key. Pass \`render_api_key\` to the workflow under \`secrets:\`; a dry run needs none."
  case "$api_key" in
    *[![:graph:]]*) fail "the Render API key holds white space, a control character or a character that is not ASCII" ;;
  esac
  private_home

  describe
  echo "::group::Render deploy"
  rc=0
  run_api "$api_home/stdout" || rc=$?
  echo "::endgroup::"
  unset api_key
  deploy_id="$(sed -n 's/^deploy=//p' "$api_home/stdout" | tail -n 1)"
  status="$(sed -n 's/^status=//p' "$api_home/stdout" | tail -n 1)"
  url="$(sed -n 's/^url=//p' "$api_home/stdout" | tail -n 1)"
  [[ "$deploy_id" =~ ^dep-[a-z0-9]{8,40}$ ]] || deploy_id=""
  [[ "$status" =~ ^[a-z_]{1,40}$ ]] || status=""
  [[ "$url" =~ ^https://[a-z0-9.-]{1,253}\.onrender\.com$ ]] || url=""
  output "target=$target"
  output "deploy_id=$deploy_id"
  if [[ "$rc" != 0 || "$status" != live ]] || ! grep -qx 'state=done' "$api_home/stdout"; then
    output "deployed=false"
    output "status=$status"
    output "url="
    if grep -qx 'sent=maybe' "$api_home/stdout"; then
      fail "the deploy failed (above): starting it got no clear answer and Render may have taken it. Read the service's deploys in Render before the deploy runs again."
    fi
    if grep -qx 'sent=true' "$api_home/stdout"; then
      fail "the deploy ${deploy_id:-that Render started} failed or was not watched to its end (above). Read it in Render: it may still go live, or the service keeps the deploy it served before."
    fi
    fail "the deploy failed (above). Nothing was started."
  fi
  output "deployed=true"
  output "status=$status"
  output "url=$url"
  summary "" "Deployed $(what) to \`$target\` as \`$deploy_id\`.${url:+ URL: $url}"
  echo "::notice::Deployed to $target as $deploy_id"
}

case "${1:-}" in
  plan) plan ;;
  deploy) deploy ;;
  *) echo "usage: render_deploy.sh plan|deploy" >&2; exit 2 ;;
esac
