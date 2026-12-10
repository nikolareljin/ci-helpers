#!/usr/bin/env bash
# SCRIPT: install_cosign.sh
# DESCRIPTION: Download the cosign release binary pinned in
#              toolchain-pins.env, check it against the sha256 pinned there,
#              and make it executable in a private directory. No third-party
#              action and no checksums file fetched beside the binary.
# USAGE: TOOLCHAIN_PINS=<toolchain-pins.env> bash scripts/install_cosign.sh
# ENVIRONMENT:
#   TOOLCHAIN_PINS  The pins file (required).
#   RUNNER_TEMP     Parent of the install directory (default: mktemp -d).
#   GITHUB_OUTPUT   Receives cosign=<path> and version=<X.Y.Z> when set.
# OUTPUT: cosign=<path> and version=<X.Y.Z> on stdout.
# EXIT CODES:
#   0  Installed and verified.
#   1  A missing tool, or the download or checksum failed;
#      nothing is left executable.
#   2  Usage error, unsupported platform, or no pin for this platform.
# ----------------------------------------------------
# Functions the caller exported, before the first command: one named rsync,
# curl or set would run in place of it. The assignment turns posix mode on,
# where `unset` is the builtin whatever functions exist. The loop runs with
# it off again: bash 3.2 in posix mode does not unset a name with a hyphen
# (ssh-keygen).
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
unset -v version os arch asset_os asset_arch key_os key_arch binary expected hash_cmd dest installed url actual cosign
unset -v LC_ALL
export LC_ALL=C

fail() { echo "::error::install_cosign: $*" >&2; exit 1; }
refuse() { echo "::error::install_cosign: $*" >&2; exit 2; }

[[ -n "${TOOLCHAIN_PINS:-}" && -f "$TOOLCHAIN_PINS" ]] || refuse "TOOLCHAIN_PINS is not a file."
pin() { sed -n "s/^$1=//p" "$TOOLCHAIN_PINS" | tail -n 1; }

version="$(pin COSIGN_VERSION)"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || refuse "COSIGN_VERSION in the pins file is '$version', not X.Y.Z."

# uname to cosign's release asset naming.
os="$(uname -s)"
arch="$(uname -m)"
case "$os" in
  Linux)  asset_os="linux";  key_os="LINUX" ;;
  Darwin) asset_os="darwin"; key_os="DARWIN" ;;
  *) refuse "unsupported runner OS '$os'; cosign is pinned for Linux and macOS." ;;
esac
case "$arch" in
  x86_64|amd64)  asset_arch="amd64"; key_arch="AMD64" ;;
  aarch64|arm64) asset_arch="arm64"; key_arch="ARM64" ;;
  *) refuse "unsupported architecture '$arch'; cosign is pinned for amd64 and arm64." ;;
esac

binary="cosign-${asset_os}-${asset_arch}"
expected="$(pin "COSIGN_SHA256_${key_os}_${key_arch}")"
[[ "$expected" =~ ^[0-9a-f]{64}$ ]] \
  || refuse "no sha256 pinned for $binary (COSIGN_SHA256_${key_os}_${key_arch}). Refusing to run an unverified binary."

command -v curl >/dev/null 2>&1 || fail "curl is not on PATH; the runner needs curl to install cosign."
if command -v sha256sum >/dev/null 2>&1; then
  hash_cmd=(sha256sum)
elif command -v shasum >/dev/null 2>&1; then
  hash_cmd=(shasum -a 256)
else
  fail "neither sha256sum nor shasum is on PATH to verify $binary."
fi

# A private directory per run: a fixed path is shared by every job on a
# self-hosted runner, so one job could swap another's binary.
if [[ -n "${RUNNER_TEMP:-}" ]]; then
  dest="$(mktemp -d "${RUNNER_TEMP}/cosign.XXXXXX")"
else
  dest="$(mktemp -d)"
fi
chmod 700 "$dest"
installed=0
cleanup() { if [[ "$installed" != 1 ]]; then rm -rf -- "$dest"; fi; }
trap cleanup EXIT

mkdir "$dest/bin"
cosign="$dest/bin/cosign"
url="https://github.com/sigstore/cosign/releases/download/v${version}/${binary}"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --retry-delay 2 -o "$cosign" "$url" \
  || fail "cannot download $binary from the cosign release v$version."
[[ -f "$cosign" && ! -L "$cosign" ]] || fail "the download of $binary is not a regular file."

actual="$("${hash_cmd[@]}" < "$cosign" | cut -d' ' -f1)"
[[ "$actual" == "$expected" ]] \
  || fail "checksum mismatch for $binary: the pins file has $expected, the download is $actual."
echo "Verified $binary (sha256 $actual)"

chmod 755 "$cosign"
installed=1

printf 'cosign=%s\nversion=%s\n' "$cosign" "$version"
if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  printf 'cosign=%s\nversion=%s\n' "$cosign" "$version" >> "$GITHUB_OUTPUT"
fi
