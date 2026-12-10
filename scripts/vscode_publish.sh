#!/usr/bin/env bash
# SCRIPT: vscode_publish.sh
# DESCRIPTION: The library steps of vscode-publish.yml: describe the .vsix
#              the caller's package_command made, check a publish before anything is
#              sent, and publish that .vsix, as it is, to the Visual Studio
#              Marketplace or Open VSX, over their REST APIs.
#
#   stage    Read the one *.vsix in OUT_DIR (scripts/vscode_publish.py
#            info). Writes extension_id (publisher.name), version, vsix
#            and sha256 to GITHUB_OUTPUT.
#   plan     Check VSIX against EXPECT_SHA256, EXPECT_ID and
#            EXPECT_VERSION, then ask REGISTRY whether the version exists:
#            one that does is refused. No secret is read.
#   publish  The checks of plan, then scripts/vscode_publish.py publish
#            uploads the .vsix over the registry's REST API, with the one
#            token in its environment and nothing else of the step's. No
#            vsce, ovsx or package script runs. Then the registry is asked
#            again; a version it does not list yet is a warning. Writes
#            published=true. An upload with no clear answer says the
#            registry may have taken it.
#
#   OUT_DIR          stage: the directory package_command wrote into
#   VSIX             plan, publish: the .vsix to publish
#   EXPECT_SHA256    plan, publish: its sha256, as stage reported it
#   EXPECT_ID        plan, publish: publisher.name, as stage reported it
#   EXPECT_VERSION   plan, publish: the version, as stage reported it
#   REGISTRY         plan, publish: marketplace or openvsx
#   MARKETPLACE_URL  http://127.0.0.1:<port> for a test (scripts/vscode_publish.py)
#   OPENVSX_URL      the same, for Open VSX
#   VSCE_PAT         publish, marketplace: the Marketplace token
#   OVSX_PAT         publish, openvsx: the Open VSX token
#   LISTED_TRIES     publish: how often to ask whether the version is
#                    listed afterwards, 10 seconds apart (default 6)
# USAGE: env OUT_DIR=/tmp/out bash scripts/vscode_publish.sh stage
#        env VSIX=... EXPECT_SHA256=... EXPECT_ID=... EXPECT_VERSION=... \
#          REGISTRY=marketplace bash scripts/vscode_publish.sh plan
#        env ... VSCE_PAT=... bash scripts/vscode_publish.sh publish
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
unset -v here cleanup_dir found info publisher name version sha registry label
unset -v rc token_var token try tries n log client
unset -v LC_ALL
export LC_ALL=C

fail() { echo "::error::vscode_publish: $*" >&2; exit 1; }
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

# Sets publisher, name and version from a .vsix, or refuses.
read_vsix() {
  local info
  info="$(python3 -I "$here/vscode_publish.py" info "$1")" || fail "the .vsix is refused (above)"
  IFS=$'\t' read -r publisher name version <<< "$info"
}

stage() {
  local found=() info
  [[ -n "${OUT_DIR:-}" && -d "$OUT_DIR" && ! -L "$OUT_DIR" ]] || fail "OUT_DIR is not a directory"
  while IFS= read -r info; do found+=("$info"); done < <(find "$OUT_DIR" -mindepth 1 -maxdepth 1 -print)
  [[ ${#found[@]} != 0 ]] || fail "package_command wrote no .vsix to \$VSIX_OUT ($OUT_DIR); pass --out \"\$VSIX_OUT/\" to vsce package"
  [[ ${#found[@]} == 1 ]] || fail "package_command should leave one .vsix in \$VSIX_OUT; found ${#found[@]} entries"
  [[ "${found[0]}" == *.vsix && -f "${found[0]}" && ! -L "${found[0]}" ]] || fail "OUT_DIR holds '${found[0]##*/}', not a .vsix"
  read_vsix "${found[0]}"
  sha="$(sha256_of "${found[0]}")"
  output "extension_id=$publisher.$name"
  output "version=$version"
  output "vsix=${found[0]##*/}"
  output "sha256=$sha"
  echo "Packed $publisher.$name@$version (${found[0]##*/}, sha256 $sha)."
}

# The .vsix and the settings. Sets publisher, name, version, registry, label.
check_settings() {
  registry="${REGISTRY:-}"
  case "$registry" in
    marketplace) label="the Visual Studio Marketplace" ;;
    openvsx) label="Open VSX" ;;
    *) fail "REGISTRY must be marketplace or openvsx; got '$registry'" ;;
  esac
  [[ -n "${VSIX:-}" && -f "$VSIX" && ! -L "$VSIX" ]] || fail "VSIX is not a file"
  [[ "${EXPECT_SHA256:-}" =~ ^[0-9a-f]{64}$ ]] || fail "EXPECT_SHA256 is not a sha256"
  [[ "$(sha256_of "$VSIX")" == "$EXPECT_SHA256" ]] || fail "the .vsix is not the one the pack job made: its sha256 differs"
  read_vsix "$VSIX"
  [[ "$publisher.$name" == "${EXPECT_ID:-}" && "$version" == "${EXPECT_VERSION:-}" ]] \
    || fail "the .vsix holds $publisher.$name@$version; the pack job reported ${EXPECT_ID:-}@${EXPECT_VERSION:-}"
}

# 0 when the registry lists the version, 1 when it does not; anything else
# fails.
version_listed() {
  local rc=0
  python3 -I "$here/vscode_publish.py" exists "$registry" "$publisher" "$name" "$version" || rc=$?
  case "$rc" in
    0|1) return "$rc" ;;
    *) fail "$label gave no clear answer for $publisher.$name@$version (above)" ;;
  esac
}

refuse_existing() {
  if version_listed; then
    fail "$publisher.$name@$version is already on $label. A version is published once; bump the version in package.json"
  fi
}

plan() {
  check_settings
  refuse_existing
  echo "Would publish $publisher.$name@$version to $label."
}

publish() {
  local token_var token try tries rc log client
  check_settings
  case "$registry" in
    marketplace) token_var=VSCE_PAT; token="${VSCE_PAT:-}" ;;
    openvsx) token_var=OVSX_PAT; token="${OVSX_PAT:-}" ;;
  esac
  [[ -n "$token" ]] || fail "no $token_var; the gate job runs this job only with one"
  case "$token" in *[[:space:]]*|*[[:cntrl:]]*) fail "$token_var holds whitespace" ;; esac
  tries="${LISTED_TRIES:-6}"
  [[ "$tries" =~ ^[0-9]+$ ]] || fail "LISTED_TRIES must be a number"
  refuse_existing

  # The client's environment: every exported name but the token and the
  # registry URLs is dropped, and the token is never an argument (argv is
  # readable by every process on the machine). The client removes it from
  # its own environment once read.
  log="$(mktemp "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/vscode-publish.XXXXXX")"
  cleanup_dir="$log"
  # Taken before the scrub below, which unsets VSIX.
  client=(python3 -I "$here/vscode_publish.py" publish "$registry" "$VSIX" "$publisher" "$name" "$version")
  rc=0
  (
    while IFS= read -r n; do
      case "$n" in "$token_var"|MARKETPLACE_URL|OPENVSX_URL) ;; *) unset -v "$n" 2>/dev/null || : ;; esac
    done < <(compgen -e)
    export PATH=/usr/bin:/bin LANG=C.UTF-8
    exec "${client[@]}"
  ) > "$log" || rc=$?
  if grep -qx 'unsure=upload' "$log"; then
    echo "::error::vscode_publish: $label may have taken $publisher.$name@$version: the upload got no clear answer (above). Check the registry before running this again."
    exit 1
  fi
  [[ "$rc" == 0 ]] && grep -qx 'published=true' "$log" \
    || fail "publishing $publisher.$name@$version to $label failed (above)"
  output "published=true"
  for (( try = 1; try <= tries; try++ )); do
    if version_listed; then
      echo "Published $publisher.$name@$version to $label."
      return 0
    fi
    (( try == tries )) || sleep 10
  done
  echo "::warning::vscode_publish: $publisher.$name@$version was published, and $label does not list it yet."
}

case "${1:-}" in
  stage) stage ;;
  plan) plan ;;
  publish) publish ;;
  *) echo "usage: vscode_publish.sh stage|plan|publish" >&2; exit 2 ;;
esac
