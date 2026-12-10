#!/usr/bin/env bash
# SCRIPT: gcp_deploy.sh
# DESCRIPTION: The steps of gcp-deploy.yml: check a deploy before anything
#              is sent, and point a Cloud Run service at a container image
#              with the job's GitHub OIDC token (scripts/gcp_run.py).
#
#   plan    Check the settings (scripts/gcp_run.py check). No token is read
#           and nothing is contacted.
#   deploy  The checks of plan, then the deploy.
#
#   DEPLOY_WORKLOAD_IDENTITY_PROVIDER
#                      the workload identity pool provider:
#                      projects/<number>/locations/global/
#                      workloadIdentityPools/<pool>/providers/<provider>
#   DEPLOY_SERVICE_ACCOUNT
#                      the email of the service account the job acts as
#   DEPLOY_PROJECT     the ID of the project the service is in
#   DEPLOY_REGION      the region the service is in
#   DEPLOY_SERVICE     the name of the Cloud Run service
#   DEPLOY_IMAGE       the image, in Artifact Registry, named by digest
#   DEPLOY_CONTAINER   the container that gets the image. Default empty:
#                      the one container of the service
#   DEPLOY_AUDIENCE    the audience of the OIDC token. Default empty: the
#                      one a provider takes by default
#   DEPLOY_CREATE      true creates the service when there is none.
#                      Default false
#   DEPLOY_WAIT_SECONDS
#                      how long the rollout is watched. Default 900
#                      None of these is named GOOGLE_* or CLOUDSDK_*.
#   ACTIONS_ID_TOKEN_REQUEST_URL, ACTIONS_ID_TOKEN_REQUEST_TOKEN
#                      deploy: what the runner gives a job with
#                      `id-token: write` to ask for its OIDC token
#
#              No gcloud runs, and no client library: the deploy is
#              scripts/gcp_run.py, the Python standard library. There is no
#              service account key: that process asks GitHub for the job's
#              OIDC token, Google's Security Token Service for a federated
#              token, the IAM Credentials API for an access token of the
#              service account, and keeps all three in memory. The request
#              token reaches that one process in its environment only. It
#              is never an argument, never printed and never written to a
#              file. The process starts with no environment but the few
#              variables set here, a PATH that holds no program, a private
#              HOME that is removed on exit, and nothing on stdin.
#
#              Writes `target` (and `deployed`, `url` and `revision`) to
#              GITHUB_OUTPUT when it is set.
# USAGE: env DEPLOY_WORKLOAD_IDENTITY_PROVIDER=<provider> DEPLOY_SERVICE_ACCOUNT=<email> \
#          DEPLOY_PROJECT=<id> DEPLOY_REGION=<region> DEPLOY_SERVICE=<name> \
#          DEPLOY_IMAGE=<image>@sha256:<digest> bash scripts/gcp_deploy.sh plan
#        the same settings in a job with `id-token: write`:
#          bash scripts/gcp_deploy.sh deploy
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
# starts gcp_run.py from an emptied environment.
unset -v here nl cr oidc_token oidc_url api_script api_home py provider account project region service image
unset -v container audience create wait_seconds target cleanup_dir here_v checked args item tmp rc url revision
unset -v LC_ALL
export LC_ALL=C

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fail() { echo "::error::gcp_deploy: $*" >&2; exit 1; }
output() { if [[ -n "${GITHUB_OUTPUT:-}" ]]; then echo "$1" >> "$GITHUB_OUTPUT"; fi; }
summary() { if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then printf '%s\n' "$@" >> "$GITHUB_STEP_SUMMARY"; fi; }

nl=$'\n'; cr=$'\r'
# Out of the environment before anything starts: only the one process that
# talks to Google gets the request token back. The other names are the ones
# Google's own tools read a login, a project or an address from.
oidc_token="${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}"
oidc_url="${ACTIONS_ID_TOKEN_REQUEST_URL:-}"
unset ACTIONS_ID_TOKEN_REQUEST_TOKEN ACTIONS_ID_TOKEN_REQUEST_URL \
  GOOGLE_APPLICATION_CREDENTIALS GOOGLE_GHA_CREDS_PATH GOOGLE_OAUTH_ACCESS_TOKEN GOOGLE_CLOUD_PROJECT \
  GOOGLE_CLOUD_QUOTA_PROJECT GOOGLE_API_USE_CLIENT_CERTIFICATE GOOGLE_API_USE_MTLS_ENDPOINT GCLOUD_PROJECT \
  GCP_PROJECT GCE_METADATA_HOST GCE_METADATA_IP GCE_METADATA_ROOT CLOUDSDK_CONFIG CLOUDSDK_CORE_PROJECT \
  CLOUDSDK_CORE_ACCOUNT CLOUDSDK_AUTH_ACCESS_TOKEN CLOUDSDK_AUTH_ACCESS_TOKEN_FILE \
  CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE CLOUDSDK_AUTH_IMPERSONATE_SERVICE_ACCOUNT \
  CLOUDSDK_API_ENDPOINT_OVERRIDES_RUN CLOUDSDK_API_ENDPOINT_OVERRIDES_STS \
  CLOUDSDK_API_ENDPOINT_OVERRIDES_IAMCREDENTIALS CLOUDSDK_PROXY_ADDRESS CLOUDSDK_RUN_REGION
api_script="$here/gcp_run.py"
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

# The arguments of scripts/gcp_run.py check and deploy, from the variables
# check_settings sets.
api_args() {
  printf '%s\0' "provider=$provider" "account=$account" "project=$project" "region=$region" "service=$service" \
    "image=$image" "container=$container" "audience=$audience" "create=$create" "wait=$wait_seconds"
}

# The settings a dry run can check. Sets provider, account, project,
# region, service, image, container, audience, create, wait_seconds, target
# and py.
check_settings() {
  local checked
  local -a args=()
  provider="${DEPLOY_WORKLOAD_IDENTITY_PROVIDER:-}"
  account="${DEPLOY_SERVICE_ACCOUNT:-}"
  project="${DEPLOY_PROJECT:-}"
  region="${DEPLOY_REGION:-}"
  service="${DEPLOY_SERVICE:-}"
  image="${DEPLOY_IMAGE:-}"
  container="${DEPLOY_CONTAINER:-}"
  audience="${DEPLOY_AUDIENCE:-}"
  create="${DEPLOY_CREATE:-false}"
  wait_seconds="${DEPLOY_WAIT_SECONDS:-900}"
  py="$(python_bin)"
  # One copy of each rule: scripts/gcp_run.py checks the settings, here and
  # again in the process that deploys.
  while IFS= read -r -d '' checked; do args+=("$checked"); done < <(api_args)
  checked="$("$py" -I "$api_script" check "${args[@]}")" \
    || fail "the settings were refused (above); nothing was sent"
  target="$(sed -n 's/^target=//p' <<< "$checked" | tail -n 1)"
  [[ "$target" == "projects/$project/locations/$region/services/$service" ]] \
    || fail "the settings check reported no service"
}

describe() {
  echo "target: $target"
  echo "image: $image"
  echo "container: ${container:-the one container of the service}"
  echo "service account: $account"
  echo "provider: $provider"
  echo "audience: ${audience:-the default of the provider}"
  echo "create: $create"
  echo "wait_seconds: $wait_seconds"
}

plan() {
  check_settings
  describe
  output "target=$target"
  output "deployed=false"
  output "url="
  output "revision="
  summary "### Cloud Run deploy" "" "- Service: \`$target\`" "- Image: \`$image\`" \
    "- Container: ${container:-the one container of the service}" "- Service account: \`$account\`" \
    "- Create the service when there is none: $create" "" "Checked. This step sent nothing."
}

# A private directory for the one process with the token: its HOME, its
# temp files, and an empty directory that is its whole PATH. Sets api_home.
private_home() {
  local tmp
  umask 077
  tmp="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/gcp-deploy.XXXXXX")"
  cleanup_dir="$tmp"
  chmod 700 "$tmp"
  mkdir "$tmp/home" "$tmp/home/bin" "$tmp/home/tmp"
  api_home="$tmp/home"
}

# run_api <stdout file>
# scripts/gcp_run.py with nothing of this shell's environment. The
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
  local rc url revision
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
  echo "::group::Cloud Run deploy"
  rc=0
  run_api "$api_home/stdout" || rc=$?
  echo "::endgroup::"
  unset oidc_token
  url="$(sed -n 's/^url=//p' "$api_home/stdout" | tail -n 1)"
  revision="$(sed -n 's/^revision=//p' "$api_home/stdout" | tail -n 1)"
  [[ "$url" =~ ^https://[a-z0-9.-]{1,253}\.run\.app$ ]] || url=""
  [[ "$revision" =~ ^[a-z][a-z0-9-]{0,62}$ ]] || revision=""
  output "target=$target"
  if [[ "$rc" != 0 || -z "$revision" ]] || ! grep -qx 'state=done' "$api_home/stdout"; then
    output "deployed=false"
    output "url="
    output "revision="
    if grep -qx 'sent=maybe' "$api_home/stdout"; then
      fail "the deploy failed (above): the change got no clear answer and may have been taken. Read the service in Cloud Run before the deploy runs again."
    fi
    if grep -qx 'sent=true' "$api_home/stdout"; then
      fail "the deploy failed (above) after Cloud Run took the change. Read the service in Cloud Run: the revision may still roll out, or the service keeps the revision it served before."
    fi
    fail "the deploy failed (above). The service was not changed."
  fi
  output "deployed=true"
  output "url=$url"
  output "revision=$revision"
  summary "" "Deployed \`$image\` to \`$target\` as revision \`$revision\`.${url:+ URL: $url}"
  echo "::notice::Deployed $image to $target as revision $revision"
}

case "${1:-}" in
  plan) plan ;;
  deploy) deploy ;;
  *) echo "usage: gcp_deploy.sh plan|deploy" >&2; exit 2 ;;
esac
