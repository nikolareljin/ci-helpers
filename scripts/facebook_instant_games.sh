#!/usr/bin/env bash
# SCRIPT: facebook_instant_games.sh
# DESCRIPTION: The library steps of distribute-facebook-instant-games.yml:
#              zip the bundle directory the caller's build left, check it
#              before anything is sent, upload it to Meta and, as an opt-in,
#              push it to production (scripts/facebook_instant_games.py).
#
#   stage    Zip SOURCE_DIR into OUT_DIR/bundle.zip. Writes zip and sha256
#            to GITHUB_OUTPUT.
#   plan     Check ZIP against EXPECT_SHA256, the bundle's index.html and
#            fbapp-config.json, APP_ID and GRAPH_VERSION. No secret is read.
#   upload   The checks of plan, then the client uploads the zip with
#            FB_UPLOAD_TOKEN in its environment and nothing else of the
#            step's. Writes uploaded=true and bundle_instance_id. An upload
#            with no clear answer says Meta may have taken it.
#   push     The client waits for BUNDLE_INSTANCE_ID to be listed and pushes
#            it to production with FB_APP_SECRET. Writes pushed=true.
#
#   SOURCE_DIR          stage: the bundle directory (index.html, fbapp-config.json)
#   OUT_DIR             stage: an empty directory for the zip
#   ZIP                 plan, upload: the zip to upload
#   EXPECT_SHA256       plan, upload: its sha256, as stage reported it
#   APP_ID              plan, upload, push: the numeric app id
#   GRAPH_VERSION       plan, upload: the Graph API version, such as v24.0
#   BUNDLE_INSTANCE_ID  push: the id upload reported
#   FB_UPLOAD_TOKEN     upload: an EAA or GG token with admin or developer role
#   FB_APP_SECRET       push: the app secret
#   FB_GRAPH_URL, FB_RUPLOAD_URL, FB_ASSETS_URL
#                       http://127.0.0.1:<port> for a test
#   POLL_SECONDS, FB_PROCESS_TIMEOUT
#                       the client's polling (scripts/facebook_instant_games.py)
# USAGE: env SOURCE_DIR=dist OUT_DIR=/tmp/out bash scripts/facebook_instant_games.sh stage
#        env ZIP=... EXPECT_SHA256=... APP_ID=... GRAPH_VERSION=v24.0 bash scripts/facebook_instant_games.sh plan
#        env ... FB_UPLOAD_TOKEN=... bash scripts/facebook_instant_games.sh upload
#        env APP_ID=... BUNDLE_INSTANCE_ID=... FB_APP_SECRET=... bash scripts/facebook_instant_games.sh push
# EXIT: 0 done, 1 refused or failed, 2 usage.
# ----------------------------------------------------
# Functions the caller exported, before the first command: one named
# python3, sha256sum or set would run in place of it. The assignment turns
# posix mode on, where `unset` is the builtin whatever functions exist. The
# loop runs with it off again: bash 3.2 in posix mode does not unset a name
# with a hyphen. Posix mode turns inherit_errexit on and leaves it on (bash
# 4.4 and later; 3.2 has no such option), so it is turned off again.
POSIXLY_CORRECT=1
unset -f unset set compgen
unset -v POSIXLY_CORRECT fn
set -f; for fn in $(compgen -A function); do unset -f -- "$fn"; done
set +f; unset -v fn
shopt -u inherit_errexit 2>/dev/null || :
set -euo pipefail
set +xv

# This script's own variables first: one the caller exported under the same
# name would stay exported, a `local` included, and hand its value to the
# tool.
unset -v here cleanup_dir sha rc keep log client n what
unset -v LC_ALL
export LC_ALL=C

fail() { echo "::error::facebook_instant_games: $*" >&2; exit 1; }
output() { if [[ -n "${GITHUB_OUTPUT:-}" ]]; then echo "$1" >> "$GITHUB_OUTPUT"; fi; }

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
cleanup_dir=""
cleanup() { if [[ -n "$cleanup_dir" ]]; then rm -rf -- "$cleanup_dir"; fi; }
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum -- "$1" | cut -d' ' -f1
  else shasum -a 256 -- "$1" | cut -d' ' -f1; fi
}

check_app_id() {
  [[ "${APP_ID:-}" =~ ^[1-9][0-9]{0,19}$ ]] || fail "app_id is empty or not a numeric app id"
}

stage() {
  [[ -n "${SOURCE_DIR:-}" && -d "$SOURCE_DIR" && ! -L "${SOURCE_DIR%"${SOURCE_DIR##*[!/]}"}" ]] || fail "bundle_dir '${SOURCE_DIR:-}' is not a directory"
  [[ -f "$SOURCE_DIR/index.html" ]] || fail "bundle_dir '$SOURCE_DIR' has no index.html; point bundle_dir at the built game"
  [[ -f "$SOURCE_DIR/fbapp-config.json" ]] || fail "bundle_dir '$SOURCE_DIR' has no fbapp-config.json; Meta rejects a bundle without it"
  [[ -n "${OUT_DIR:-}" && -d "$OUT_DIR" && ! -L "$OUT_DIR" ]] || fail "OUT_DIR is not a directory"
  [[ -z "$(find "$OUT_DIR" -mindepth 1 -maxdepth 1 -print -quit)" ]] || fail "OUT_DIR is not empty"
  python3 -I "$here/facebook_instant_games.py" zip "$SOURCE_DIR" "$OUT_DIR/bundle.zip" \
    || fail "the bundle is refused (above)"
  sha="$(sha256_of "$OUT_DIR/bundle.zip")"
  output "zip=bundle.zip"
  output "sha256=$sha"
  echo "Packed the bundle (sha256 $sha)."
}

check_settings() {
  check_app_id
  [[ "${GRAPH_VERSION:-}" =~ ^v[1-9][0-9]?\.[0-9]$ ]] || fail "graph_version must look like v24.0; got '${GRAPH_VERSION:-}'"
  [[ -n "${ZIP:-}" && -f "$ZIP" && ! -L "$ZIP" ]] || fail "ZIP is not a file"
  [[ "${EXPECT_SHA256:-}" =~ ^[0-9a-f]{64}$ ]] || fail "EXPECT_SHA256 is not a sha256"
  [[ "$(sha256_of "$ZIP")" == "$EXPECT_SHA256" ]] || fail "the zip is not the one the pack job made: its sha256 differs"
  python3 -I "$here/facebook_instant_games.py" info "$ZIP" || fail "the zip is refused (above)"
}

plan() {
  check_settings
  echo "Would upload the bundle to app $APP_ID (Graph API $GRAPH_VERSION)."
}

# run_client <keep> <args...>: the client with every exported name dropped
# but `keep`, POLL_SECONDS and the test URLs. No credential is an argument
# (argv is readable by every process on the machine); the client removes
# the credential from its own environment once read.
run_client() {
  keep="$1"; shift
  log="$(mktemp "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/facebook-instant-games.XXXXXX")"
  cleanup_dir="$log"
  client=(python3 -I "$here/facebook_instant_games.py" "$@")
  rc=0
  (
    while IFS= read -r n; do
      case " $keep POLL_SECONDS " in *" $n "*) ;; *) unset -v "$n" 2>/dev/null || : ;; esac
    done < <(compgen -e)
    export PATH=/usr/bin:/bin LANG=C.UTF-8
    exec "${client[@]}"
  ) > "$log" || rc=$?
}

no_space() {
  [[ -n "${!1:-}" ]] || fail "no $1; the gate job runs this step only with it"
  case "${!1}" in *[[:space:]]*|*[[:cntrl:]]*) fail "$1 holds whitespace" ;; esac
}

upload() {
  check_settings
  no_space FB_UPLOAD_TOKEN
  run_client "FB_UPLOAD_TOKEN FB_GRAPH_URL FB_RUPLOAD_URL" upload "$ZIP" "$APP_ID" "$GRAPH_VERSION"
  if grep -qx 'unsure=upload' "$log"; then
    echo "::error::facebook_instant_games: Meta may have taken the bundle: the upload got no clear answer (above). Check the Web Hosting tab before running this again."
    exit 1
  fi
  what="$(sed -n 's/^bundle_instance_id=\([0-9]\{1,25\}\)$/\1/p' "$log" | tail -n 1)"
  [[ "$rc" == 0 && -n "$what" ]] && grep -qx 'uploaded=true' "$log" \
    || fail "uploading the bundle to app $APP_ID failed (above)"
  output "uploaded=true"
  output "bundle_instance_id=$what"
  echo "Uploaded bundle $what to app $APP_ID; it is not live until it is pushed to production."
}

push() {
  check_app_id
  [[ "${BUNDLE_INSTANCE_ID:-}" =~ ^[1-9][0-9]{0,24}$ ]] || fail "BUNDLE_INSTANCE_ID is not a bundle instance id"
  no_space FB_APP_SECRET
  run_client "FB_APP_SECRET FB_ASSETS_URL FB_PROCESS_TIMEOUT" push "$APP_ID" "$BUNDLE_INSTANCE_ID"
  if grep -qx 'unsure=push' "$log"; then
    echo "::error::facebook_instant_games: Meta may have pushed bundle $BUNDLE_INSTANCE_ID: the push got no clear answer (above). Check the Web Hosting tab before running this again."
    exit 1
  fi
  [[ "$rc" == 0 ]] && grep -qx 'pushed=true' "$log" \
    || fail "pushing bundle $BUNDLE_INSTANCE_ID of app $APP_ID to production failed (above)"
  output "pushed=true"
  echo "Pushed bundle $BUNDLE_INSTANCE_ID of app $APP_ID to production."
}

case "${1:-}" in
  stage) stage ;;
  plan) plan ;;
  upload) upload ;;
  push) push ;;
  *) echo "usage: facebook_instant_games.sh stage|plan|upload|push" >&2; exit 2 ;;
esac
