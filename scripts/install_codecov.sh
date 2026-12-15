#!/usr/bin/env bash
# SCRIPT: install_codecov.sh
# DESCRIPTION: Download the Codecov CLI release pinned in toolchain-pins.env,
#              check the binary against the sha256 pinned there, and make it
#              executable in a private directory. No third-party action, no
#              install script from the vendor, and no checksums file fetched
#              beside the binary.
# USAGE: TOOLCHAIN_PINS=<toolchain-pins.env> bash scripts/install_codecov.sh
# ENVIRONMENT:
#   TOOLCHAIN_PINS  The pins file (required).
#   RUNNER_TEMP     Parent of the install directory (default: mktemp -d).
#   GITHUB_OUTPUT   Receives codecov=<path> and version=<X.Y.Z> when set.
# OUTPUT: codecov=<path> and version=<X.Y.Z> on stdout.
# EXIT CODES:
#   0  Installed and verified.
#   1  A missing tool, or the download or the checksum failed; nothing is
#      left executable.
#   2  Usage error, unsupported platform, or no pin for this platform.
# ----------------------------------------------------
# Functions the caller exported, before the first command: one named curl
# or set would run in place of it. The assignment turns posix mode on,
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

# This script's own variables first: one the caller exported under the same
# name would stay exported and hand its value to every child.
unset -v version os arch asset key expected hash_cmd dest installed url actual codecov
unset -v LC_ALL
export LC_ALL=C

fail() { echo "::error::install_codecov: $*" >&2; exit 1; }
refuse() { echo "::error::install_codecov: $*" >&2; exit 2; }

[[ -n "${TOOLCHAIN_PINS:-}" && -f "$TOOLCHAIN_PINS" ]] || refuse "TOOLCHAIN_PINS is not a file."
pin() { sed -n "s/^$1=//p" "$TOOLCHAIN_PINS" | tail -n 1; }

version="$(pin CODECOV_CLI_VERSION)"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || refuse "CODECOV_CLI_VERSION in the pins file is '$version', not X.Y.Z."

# uname to the release asset naming. The macOS binary is universal.
os="$(uname -s)"
arch="$(uname -m)"
case "$os:$arch" in
  Linux:x86_64|Linux:amd64)   asset="codecovcli_linux";       key="LINUX_X86_64" ;;
  Darwin:x86_64|Darwin:arm64) asset="codecovcli_macos";       key="MACOS" ;;
  # Codecov publishes no signed checksum file for the Linux arm64 binary.
  Linux:aarch64|Linux:arm64)  refuse "Linux $arch is not supported: Codecov publishes no signed checksum file for its arm64 binary. Use a Linux x86_64 or macOS runner." ;;
  *) refuse "unsupported runner '$os $arch'; the Codecov CLI is pinned for Linux x86_64 and macOS." ;;
esac

expected="$(pin "CODECOV_CLI_SHA256_${key}")"
[[ "$expected" =~ ^[0-9a-f]{64}$ ]] \
  || refuse "no sha256 pinned for $asset (CODECOV_CLI_SHA256_${key}). Refusing to run an unverified binary."

command -v curl >/dev/null 2>&1 || fail "curl is not on PATH; the runner needs curl to install the Codecov CLI."
if command -v sha256sum >/dev/null 2>&1; then
  hash_cmd=(sha256sum)
elif command -v shasum >/dev/null 2>&1; then
  hash_cmd=(shasum -a 256)
else
  fail "neither sha256sum nor shasum is on PATH to verify $asset."
fi

# A private directory per run: a fixed path is shared by every job on a
# self-hosted runner, so one job could swap another's binary.
if [[ -n "${RUNNER_TEMP:-}" ]]; then
  dest="$(mktemp -d "${RUNNER_TEMP}/codecov.XXXXXX")"
else
  dest="$(mktemp -d)"
fi
chmod 700 "$dest"
installed=0
cleanup() { if [[ "$installed" != 1 ]]; then rm -rf -- "$dest"; fi; }
trap cleanup EXIT

# Downloaded under another name and without the execute bit: it becomes
# bin/codecov only after the digest matches.
url="https://github.com/codecov/codecov-cli/releases/download/v${version}/${asset}"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --retry-delay 2 -o "$dest/download" "$url" \
  || fail "cannot download $asset from the codecov-cli release v$version."

actual="$("${hash_cmd[@]}" < "$dest/download" | cut -d' ' -f1)"
[[ "$actual" == "$expected" ]] \
  || fail "checksum mismatch for $asset: the pins file has $expected, the download is $actual."
echo "Verified $asset (sha256 $actual)"

mkdir "$dest/bin"
codecov="$dest/bin/codecov"
mv "$dest/download" "$codecov"
[[ -f "$codecov" && ! -L "$codecov" ]] || fail "$asset is not a file."
chmod 755 "$codecov"
installed=1

printf 'codecov=%s\nversion=%s\n' "$codecov" "$version"
if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  printf 'codecov=%s\nversion=%s\n' "$codecov" "$version" >> "$GITHUB_OUTPUT"
fi
