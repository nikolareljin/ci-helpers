#!/usr/bin/env bash
# SCRIPT: lint_actionlint.sh
# DESCRIPTION: Lint GitHub Actions workflows with the pinned actionlint, downloaded and SHA-256 checked.
# USAGE: scripts/lint_actionlint.sh [--install] [-h] [workflow ...]
# PARAMETERS:
#   --install     Download and check the pinned archive, print its path, and exit.
#   workflow ...  Files to lint (default: actionlint finds .github/workflows).
#   -h, --help    Show this help message.
# EXIT_CODES:
#   0  No finding (also -h/--help).
#   1  actionlint reported a finding.
#   2  Unknown option.
#   3  Unsupported platform, download failed, no SHA-256 tool,
#      the archive did not match its pinned SHA-256, or actionlint itself failed.
# EXAMPLE:
#   scripts/lint_actionlint.sh
# ----------------------------------------------------
#
# The version and checksums live in lib/ci_defaults.sh. The archive is cached
# under ${XDG_CACHE_HOME:-$HOME/.cache}/script-helpers/actionlint/<version>/.
# ShellCheck on PATH is used for run: scripts, as actionlint does by default.
set -euo pipefail

root_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")"/.. && pwd)"
# shellcheck source=/dev/null
source "$root_dir/lib/ci_defaults.sh"
# shellcheck source=/dev/null
source "$root_dir/lib/fetch.sh"
# shellcheck source=/dev/null
source "$root_dir/lib/foxguard.sh"

usage() { sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'; }

install_only=false
files=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --install) install_only=true; shift;;
    -h|--help) usage; exit 0;;
    --) shift; files+=("$@"); break;;
    -*) echo "lint_actionlint: unknown option: $1" >&2; exit 2;;
    *) files+=("$1"); shift;;
  esac
done

version="$CI_DEFAULT_ACTIONLINT_VERSION"
case "$(uname -s)/$(uname -m)" in
  Linux/x86_64)            plat=linux_amd64;  sha="$CI_DEFAULT_ACTIONLINT_SHA256_LINUX_AMD64";;
  Linux/aarch64|Linux/arm64) plat=linux_arm64; sha="$CI_DEFAULT_ACTIONLINT_SHA256_LINUX_ARM64";;
  Darwin/x86_64)           plat=darwin_amd64; sha="$CI_DEFAULT_ACTIONLINT_SHA256_DARWIN_AMD64";;
  Darwin/arm64)            plat=darwin_arm64; sha="$CI_DEFAULT_ACTIONLINT_SHA256_DARWIN_ARM64";;
  *) echo "lint_actionlint: no pinned actionlint for $(uname -s)/$(uname -m)" >&2; exit 3;;
esac

# shasum (macOS), sha256sum (Linux, Alpine) or openssl, whichever exists.
sha256_of() {
  foxguard_sha256 "$1" || {
    echo "lint_actionlint: no SHA-256 tool (shasum, openssl or coreutils) to check the archive" >&2
    exit 3
  }
}

# The archive is cached and checked against the pin on every run, so a cache
# that was changed after the download is refused too.
name="actionlint_${version}_${plat}.tar.gz"
cache="${XDG_CACHE_HOME:-$HOME/.cache}/script-helpers/actionlint/$version"
archive="$cache/$name"
tmp="$(mktemp -d)"
trap_stack_push "$tmp"
if [[ ! -f "$archive" ]]; then
  mkdir -p "$cache"
  url="https://github.com/rhysd/actionlint/releases/download/v${version}/${name}"
  fetch_to_file actionlint "$url" "$tmp/$name" || exit 3
  got="$(sha256_of "$tmp/$name")"
  if [[ "$got" != "$sha" ]]; then
    echo "lint_actionlint: $name SHA-256 $got does not match the pinned $sha; refused" >&2
    exit 3
  fi
  mv -f "$tmp/$name" "$archive"
fi
got="$(sha256_of "$archive")"
if [[ "$got" != "$sha" ]]; then
  echo "lint_actionlint: cached $archive SHA-256 $got does not match the pinned $sha; refused (delete it to download again)" >&2
  exit 3
fi

if [[ "$install_only" == true ]]; then
  echo "$archive"
  exit 0
fi

tar -xzf "$archive" -C "$tmp" actionlint || exit 3
bin="$tmp/actionlint"
rc=0
"$bin" "${files[@]+"${files[@]}"}" || rc=$?
[[ "$rc" -eq 0 ]] && exit 0
[[ "$rc" -eq 1 ]] && exit 1
exit 3
