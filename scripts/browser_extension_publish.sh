#!/usr/bin/env bash
# SCRIPT: browser_extension_publish.sh
# DESCRIPTION: The library steps of browser-extension-publish.yml: zip the
#              extension directory the caller's build left, check a publish
#              before anything is sent, and upload that zip, as it is, to
#              the Chrome Web Store, Firefox AMO or Edge Add-ons over their
#              REST APIs (scripts/browser_extension_publish.py).
#
#   stage    Zip SOURCE_DIR into OUT_DIR/extension.zip. Writes version,
#            gecko_id (empty when manifest.json names none), zip and sha256
#            to GITHUB_OUTPUT.
#   plan     Check ZIP against EXPECT_SHA256, EXPECT_VERSION and
#            EXPECT_GECKO_ID and the STORE settings. Firefox: AMO is asked,
#            with no credential, whether the version is listed; one that is
#            is refused. Chrome is asked in publish (its read needs the
#            OAuth token); Edge has no such read at all. No secret is read.
#   publish  The checks of plan, then the client uploads and submits the
#            zip, with the store's credentials in its environment and
#            nothing else of the step's. Writes published=true, and
#            pending=signing when AMO has not signed the version yet. An
#            upload with no clear answer says the store may have taken it.
#
#   SOURCE_DIR            stage: the extension directory (with manifest.json)
#   OUT_DIR               stage: an empty directory for the zip
#   ZIP                   plan, publish: the zip to publish
#   EXPECT_SHA256         plan, publish: its sha256, as stage reported it
#   EXPECT_VERSION        plan, publish: the version, as stage reported it
#   EXPECT_GECKO_ID       plan, publish: the gecko id, as stage reported it
#   STORE                 plan, publish: chrome, firefox or edge
#   CHROME_PUBLISHER_ID   chrome: the publisher id from the dashboard
#   CHROME_EXTENSION_ID   chrome: the 32-letter item id
#   AMO_CHANNEL           firefox: listed or unlisted
#   EDGE_PRODUCT_ID       edge: the product id (a GUID)
#   CHROME_CLIENT_ID, CHROME_CLIENT_SECRET, CHROME_REFRESH_TOKEN
#   AMO_API_KEY, AMO_API_SECRET
#   EDGE_CLIENT_ID, EDGE_API_KEY
#                         publish: the store's credentials
#   GOOGLE_OAUTH_URL, CHROME_API_URL, AMO_URL, EDGE_API_URL
#                         http://127.0.0.1:<port> for a test
#   POLL_SECONDS, AMO_SIGN_TIMEOUT, CHROME_UPLOAD_TIMEOUT, EDGE_TIMEOUT
#                         the client's polling (scripts/browser_extension_publish.py)
# USAGE: env SOURCE_DIR=dist OUT_DIR=/tmp/out bash scripts/browser_extension_publish.sh stage
#        env ZIP=... EXPECT_SHA256=... EXPECT_VERSION=... EXPECT_GECKO_ID=... \
#          STORE=firefox AMO_CHANNEL=listed bash scripts/browser_extension_publish.sh plan
#        env ... AMO_API_KEY=... AMO_API_SECRET=... bash scripts/browser_extension_publish.sh publish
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
unset -v here cleanup_dir info version gecko sha store label rc keep v
unset -v log client ids n
unset -v LC_ALL
export LC_ALL=C

fail() { echo "::error::browser_extension_publish: $*" >&2; exit 1; }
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

# Sets version and gecko from a client line `version<TAB>gecko`.
split_info() { IFS=$'\t' read -r version gecko <<< "$1" || :; }

stage() {
  local info
  [[ -n "${SOURCE_DIR:-}" && -d "$SOURCE_DIR" && ! -L "${SOURCE_DIR%"${SOURCE_DIR##*[!/]}"}" ]] || fail "extension_dir '${SOURCE_DIR:-}' is not a directory"
  [[ -f "$SOURCE_DIR/manifest.json" ]] || fail "extension_dir '$SOURCE_DIR' has no manifest.json; point extension_dir at the built extension"
  [[ -n "${OUT_DIR:-}" && -d "$OUT_DIR" && ! -L "$OUT_DIR" ]] || fail "OUT_DIR is not a directory"
  [[ -z "$(find "$OUT_DIR" -mindepth 1 -maxdepth 1 -print -quit)" ]] || fail "OUT_DIR is not empty"
  info="$(python3 -I "$here/browser_extension_publish.py" zip "$SOURCE_DIR" "$OUT_DIR/extension.zip")" \
    || fail "the extension is refused (above)"
  split_info "$info"
  sha="$(sha256_of "$OUT_DIR/extension.zip")"
  output "version=$version"
  output "gecko_id=$gecko"
  output "zip=extension.zip"
  output "sha256=$sha"
  echo "Packed version $version, gecko id '$gecko' (sha256 $sha)."
}

# The zip and the settings. Sets version, gecko, store and label.
check_settings() {
  local info
  store="${STORE:-}"
  case "$store" in
    chrome) label="the Chrome Web Store"
      [[ "${CHROME_PUBLISHER_ID:-}" =~ ^[A-Za-z0-9_-]{1,128}$ ]] || fail "chrome_publisher_id is empty or not a publisher id"
      [[ "${CHROME_EXTENSION_ID:-}" =~ ^[a-p]{32}$ ]] || fail "chrome_extension_id is not a 32-letter (a-p) item id" ;;
    firefox) label="Firefox AMO"
      [[ "${AMO_CHANNEL:-}" == listed || "${AMO_CHANNEL:-}" == unlisted ]] || fail "amo_channel must be listed or unlisted" ;;
    edge) label="Edge Add-ons"
      [[ "${EDGE_PRODUCT_ID:-}" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]] \
        || fail "edge_product_id is not a product id (a GUID)" ;;
    *) fail "STORE must be chrome, firefox or edge; got '$store'" ;;
  esac
  [[ -n "${ZIP:-}" && -f "$ZIP" && ! -L "$ZIP" ]] || fail "ZIP is not a file"
  [[ "${EXPECT_SHA256:-}" =~ ^[0-9a-f]{64}$ ]] || fail "EXPECT_SHA256 is not a sha256"
  [[ "$(sha256_of "$ZIP")" == "$EXPECT_SHA256" ]] || fail "the zip is not the one the pack job made: its sha256 differs"
  info="$(python3 -I "$here/browser_extension_publish.py" info "$ZIP")" || fail "the zip is refused (above)"
  split_info "$info"
  [[ "$version" == "${EXPECT_VERSION:-}" && "$gecko" == "${EXPECT_GECKO_ID:-}" ]] \
    || fail "the zip holds version $version, gecko id '$gecko'; the pack job reported ${EXPECT_VERSION:-} '${EXPECT_GECKO_ID:-}'"
  if [[ "$store" == firefox && -z "$gecko" ]]; then
    fail "manifest.json names no browser_specific_settings.gecko.id; AMO needs it to know the add-on"
  fi
}

refuse_existing() {
  local rc=0
  case "$store" in
    firefox)
      python3 -I "$here/browser_extension_publish.py" exists firefox "$gecko" "$version" || rc=$?
      case "$rc" in
        0) fail "$gecko $version is already on $label. A version is published once; bump the version in manifest.json" ;;
        1) ;;
        *) fail "$label gave no clear answer for $gecko $version (above)" ;;
      esac ;;
    chrome) echo "$label is asked for the version in the Publish step: its read needs the OAuth token." ;;
    edge) echo "::notice::the Edge Add-ons API has no call that reads the published version; Edge itself refuses a package with nothing new (NoModulesUpdated)." ;;
  esac
}

plan() {
  check_settings
  refuse_existing
  echo "Would publish version $version to $label."
}

publish() {
  local rc log client keep ids v
  check_settings
  case "$store" in
    chrome) keep="CHROME_CLIENT_ID CHROME_CLIENT_SECRET CHROME_REFRESH_TOKEN GOOGLE_OAUTH_URL CHROME_API_URL CHROME_UPLOAD_TIMEOUT"
      ids=("$CHROME_PUBLISHER_ID" "$CHROME_EXTENSION_ID") ;;
    firefox) keep="AMO_API_KEY AMO_API_SECRET AMO_URL AMO_SIGN_TIMEOUT"
      ids=("$gecko" "$AMO_CHANNEL") ;;
    edge) keep="EDGE_CLIENT_ID EDGE_API_KEY EDGE_API_URL EDGE_TIMEOUT"
      ids=("$EDGE_PRODUCT_ID") ;;
  esac
  for v in $keep; do
    case "$v" in *_URL|*_TIMEOUT) continue ;; esac
    [[ -n "${!v:-}" ]] || fail "no $v; the gate job runs this job only with every credential of $label"
    case "${!v}" in *[[:space:]]*|*[[:cntrl:]]*) fail "$v holds whitespace" ;; esac
  done
  refuse_existing

  # The client's environment: every exported name but the store's
  # credentials, its URL and its timeouts is dropped, and no credential is
  # an argument (argv is readable by every process on the machine). The
  # client removes the credentials from its own environment once read.
  log="$(mktemp "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/browser-extension-publish.XXXXXX")"
  cleanup_dir="$log"
  # Taken before the scrub below, which unsets ZIP.
  client=(python3 -I "$here/browser_extension_publish.py" publish "$store" "$ZIP" "$version" "${ids[@]}")
  rc=0
  (
    while IFS= read -r n; do
      case " $keep POLL_SECONDS " in *" $n "*) ;; *) unset -v "$n" 2>/dev/null || : ;; esac
    done < <(compgen -e)
    export PATH=/usr/bin:/bin LANG=C.UTF-8
    exec "${client[@]}"
  ) > "$log" || rc=$?
  if grep -qx 'unsure=upload' "$log"; then
    echo "::error::browser_extension_publish: $label may have taken version $version: a request got no clear answer (above). Check the store before running this again."
    exit 1
  fi
  [[ "$rc" == 0 ]] && grep -qx 'published=true' "$log" \
    || fail "publishing version $version to $label failed (above)"
  output "published=true"
  if grep -qx 'pending=signing' "$log"; then
    output "pending=signing"
    echo "::warning::browser_extension_publish: AMO took $gecko $version and has not signed it yet; it is pending review. Check the AMO developer hub."
    return 0
  fi
  echo "Published version $version to $label$(sed -n 's/^state=/ (state: /p' "$log" | sed 's/$/)/')."
}

case "${1:-}" in
  stage) stage ;;
  plan) plan ;;
  publish) publish ;;
  *) echo "usage: browser_extension_publish.sh stage|plan|publish" >&2; exit 2 ;;
esac
