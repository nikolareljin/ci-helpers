#!/usr/bin/env bash
# SCRIPT: amazon_appstore.sh
# DESCRIPTION: The library steps of distribute-amazon-appstore.yml: take the
#              APK the caller's build made, check a submission before
#              anything is sent, and replace the app's APK in the Amazon
#              Appstore with that file, as it is, over the App Submission
#              API (scripts/amazon_appstore.py).
#
#   stage    Copy SOURCE_APK into OUT_DIR/app.apk and read its manifest.
#            Writes package, version_code, version_name, apk and sha256 to
#            GITHUB_OUTPUT.
#   plan     Check APK against EXPECT_SHA256, EXPECT_PACKAGE and
#            EXPECT_VERSION_CODE, and APP_ID. No secret is read; the
#            Appstore has no read without one.
#   publish  The checks of plan, then the client creates an edit, refuses
#            a versionCode not above the live one, replaces the APK and,
#            with COMMIT=true, commits the edit, with the two credentials
#            in its environment and nothing else of the step's. Writes
#            edit_id, replaced=true and published=true (committed). A write
#            with no clear answer says the store may have taken it.
#
#   SOURCE_APK            stage: the APK the build wrote
#   OUT_DIR               stage: an empty directory for the copy
#   APK                   plan, publish: the APK to submit
#   EXPECT_SHA256         plan, publish: its sha256, as stage reported it
#   EXPECT_PACKAGE        plan, publish: its package, as stage reported it
#   EXPECT_VERSION_CODE   plan, publish: its versionCode, as stage reported it
#   APP_ID                plan, publish: the Appstore app id
#                         (amzn1.devportal.mobileapp.<hex>) or package name
#   COMMIT                publish: true commits the edit, false leaves it open
#   AMAZON_CLIENT_ID, AMAZON_CLIENT_SECRET
#                         publish: the security profile's credentials
#   AMAZON_AUTH_URL, AMAZON_API_URL
#                         http://127.0.0.1:<port> for a test
# USAGE: env SOURCE_APK=app.apk OUT_DIR=/tmp/out bash scripts/amazon_appstore.sh stage
#        env APK=... EXPECT_SHA256=... EXPECT_PACKAGE=... EXPECT_VERSION_CODE=... \
#          APP_ID=... bash scripts/amazon_appstore.sh plan
#        env ... COMMIT=true AMAZON_CLIENT_ID=... AMAZON_CLIENT_SECRET=... \
#          bash scripts/amazon_appstore.sh publish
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
unset -v here cleanup_dir info package code vname sha rc log client mode v n what
unset -v LC_ALL
export LC_ALL=C

fail() { echo "::error::amazon_appstore: $*" >&2; exit 1; }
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

# Sets package, code and vname from an APK, or refuses.
read_apk() {
  local info
  info="$(python3 -I "$here/amazon_appstore.py" info "$1")" || fail "the APK is refused (above)"
  IFS=$'\t' read -r package code vname <<< "$info" || :
}

stage() {
  [[ -n "${SOURCE_APK:-}" && -f "$SOURCE_APK" && ! -L "$SOURCE_APK" ]] \
    || fail "apk_path '${SOURCE_APK:-}' is not a file; point apk_path at the APK the build wrote"
  [[ "$SOURCE_APK" == *.apk ]] || fail "apk_path '$SOURCE_APK' is not an .apk; the Appstore takes no Android App Bundle"
  [[ -n "${OUT_DIR:-}" && -d "$OUT_DIR" && ! -L "$OUT_DIR" ]] || fail "OUT_DIR is not a directory"
  [[ -z "$(find "$OUT_DIR" -mindepth 1 -maxdepth 1 -print -quit)" ]] || fail "OUT_DIR is not empty"
  cp -- "$SOURCE_APK" "$OUT_DIR/app.apk"
  read_apk "$OUT_DIR/app.apk"
  sha="$(sha256_of "$OUT_DIR/app.apk")"
  output "package=$package"
  output "version_code=$code"
  output "version_name=$vname"
  output "apk=app.apk"
  output "sha256=$sha"
  echo "Packed $package versionCode $code, versionName '$vname', sha256 $sha."
}

check_settings() {
  [[ "${APP_ID:-}" =~ ^(amzn1\.devportal\.mobileapp\.[0-9a-f]{32}|[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+)$ ]] \
    || fail "app_id is not an Appstore app id (amzn1.devportal.mobileapp.<hex>) or a package name"
  [[ -n "${APK:-}" && -f "$APK" && ! -L "$APK" ]] || fail "APK is not a file"
  [[ "${EXPECT_SHA256:-}" =~ ^[0-9a-f]{64}$ ]] || fail "EXPECT_SHA256 is not a sha256"
  [[ "$(sha256_of "$APK")" == "$EXPECT_SHA256" ]] || fail "the APK is not the one the pack job made: its sha256 differs"
  read_apk "$APK"
  [[ "$package" == "${EXPECT_PACKAGE:-}" && "$code" == "${EXPECT_VERSION_CODE:-}" ]] \
    || fail "the APK holds $package versionCode $code; the pack job reported ${EXPECT_PACKAGE:-} ${EXPECT_VERSION_CODE:-}"
}

plan() {
  check_settings
  echo "Would replace the APK of $APP_ID with $package versionCode $code. The live versionCode is read in the Publish step: the Appstore has no read without the credentials."
}

publish() {
  local rc log client mode v what
  check_settings
  case "${COMMIT:-}" in
    true) mode=commit ;;
    false) mode=nocommit ;;
    *) fail "COMMIT must be true or false" ;;
  esac
  for v in AMAZON_CLIENT_ID AMAZON_CLIENT_SECRET; do
    [[ -n "${!v:-}" ]] || fail "no $v; the gate job runs this step only with both credentials"
    case "${!v}" in *[[:space:]]*|*[[:cntrl:]]*) fail "$v holds whitespace" ;; esac
  done

  # The client's environment: every exported name but the credentials and
  # the two URLs is dropped, and no credential is an argument (argv is
  # readable by every process on the machine). The client removes the
  # credentials from its own environment once read.
  log="$(mktemp "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/amazon-appstore.XXXXXX")"
  cleanup_dir="$log"
  # Taken before the scrub below, which unsets APK.
  client=(python3 -I "$here/amazon_appstore.py" publish "$APK" "$APP_ID" "$code" "$mode")
  rc=0
  (
    while IFS= read -r n; do
      case "$n" in AMAZON_CLIENT_ID|AMAZON_CLIENT_SECRET|AMAZON_AUTH_URL|AMAZON_API_URL) ;; *) unset -v "$n" 2>/dev/null || : ;; esac
    done < <(compgen -e)
    export PATH=/usr/bin:/bin LANG=C.UTF-8
    exec "${client[@]}"
  ) > "$log" || rc=$?
  v="$(sed -n 's/^edit_id=//p' "$log" | head -n 1)"
  [[ -z "$v" ]] || output "edit_id=$v"
  what="$(sed -n 's/^unsure=//p' "$log" | head -n 1)"
  if [[ -n "$what" ]]; then
    echo "::error::amazon_appstore: the Appstore may have taken the $what request for $APP_ID: it got no clear answer (above). Check the app in the Developer Console before running this again."
    exit 1
  fi
  [[ "$rc" == 0 ]] && grep -qx 'replaced=true' "$log" \
    || fail "submitting $package versionCode $code to the Amazon Appstore failed (above)"
  if [[ "$mode" == nocommit ]]; then
    echo "Replaced the APK of $APP_ID with versionCode $code in edit $v; the edit is open, not submitted."
    return 0
  fi
  grep -qx 'published=true' "$log" || fail "the edit for $package versionCode $code was not committed (above)"
  output "published=true"
  echo "Submitted $package versionCode $code to the Amazon Appstore (edit $v). Amazon reviews it before it is live."
}

case "${1:-}" in
  stage) stage ;;
  plan) plan ;;
  publish) publish ;;
  *) echo "usage: amazon_appstore.sh stage|plan|publish" >&2; exit 2 ;;
esac
