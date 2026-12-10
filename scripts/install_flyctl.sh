#!/usr/bin/env bash
# SCRIPT: install_flyctl.sh
# DESCRIPTION: Download the flyctl release pinned in toolchain-pins.env,
#              check the archive against the sha256 pinned there, and unpack
#              the one binary into a private directory. No third-party
#              action, no install script from the vendor, and no checksums
#              file fetched beside the archive.
# USAGE: TOOLCHAIN_PINS=<toolchain-pins.env> bash scripts/install_flyctl.sh
# ENVIRONMENT:
#   TOOLCHAIN_PINS  The pins file (required).
#   RUNNER_TEMP     Parent of the install directory (default: mktemp -d).
#   GITHUB_OUTPUT   Receives flyctl=<path> and version=<X.Y.Z> when set.
# OUTPUT: flyctl=<path> and version=<X.Y.Z> on stdout.
# EXIT CODES:
#   0  Installed and verified.
#   1  A missing tool, or the download, checksum or extraction failed;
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
export LC_ALL=C

# This script's own variables first: one the caller exported under the same
# name would stay exported and hand its value to every child.
unset -v version os arch asset_os asset_arch key_os key_arch archive expected tool hash_cmd dest installed url actual flyctl
unset -v LC_ALL

fail() { echo "::error::install_flyctl: $*" >&2; exit 1; }
refuse() { echo "::error::install_flyctl: $*" >&2; exit 2; }

[[ -n "${TOOLCHAIN_PINS:-}" && -f "$TOOLCHAIN_PINS" ]] || refuse "TOOLCHAIN_PINS is not a file."
pin() { sed -n "s/^$1=//p" "$TOOLCHAIN_PINS" | tail -n 1; }

version="$(pin FLYCTL_VERSION)"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || refuse "FLYCTL_VERSION in the pins file is '$version', not X.Y.Z."

# uname to flyctl's release asset naming.
os="$(uname -s)"
arch="$(uname -m)"
case "$os" in
  Linux)  asset_os="Linux"; key_os="LINUX" ;;
  Darwin) asset_os="macOS"; key_os="MACOS" ;;
  *) refuse "unsupported runner OS '$os'; flyctl is pinned for Linux and macOS." ;;
esac
case "$arch" in
  x86_64|amd64)  asset_arch="x86_64"; key_arch="X86_64" ;;
  aarch64|arm64) asset_arch="arm64";  key_arch="ARM64" ;;
  *) refuse "unsupported architecture '$arch'; flyctl is pinned for x86_64 and arm64." ;;
esac

archive="flyctl_${version}_${asset_os}_${asset_arch}.tar.gz"
expected="$(pin "FLYCTL_SHA256_${key_os}_${key_arch}")"
[[ "$expected" =~ ^[0-9a-f]{64}$ ]] \
  || refuse "no sha256 pinned for $archive (FLYCTL_SHA256_${key_os}_${key_arch}). Refusing to run an unverified binary."

for tool in curl tar; do
  command -v "$tool" >/dev/null 2>&1 || fail "$tool is not on PATH; the runner needs curl and tar to install flyctl."
done
if command -v sha256sum >/dev/null 2>&1; then
  hash_cmd=(sha256sum)
elif command -v shasum >/dev/null 2>&1; then
  hash_cmd=(shasum -a 256)
else
  fail "neither sha256sum nor shasum is on PATH to verify $archive."
fi

# A private directory per run: a fixed path is shared by every job on a
# self-hosted runner, so one job could swap another's binary.
if [[ -n "${RUNNER_TEMP:-}" ]]; then
  dest="$(mktemp -d "${RUNNER_TEMP}/flyctl.XXXXXX")"
else
  dest="$(mktemp -d)"
fi
chmod 700 "$dest"
installed=0
cleanup() { if [[ "$installed" != 1 ]]; then rm -rf -- "$dest"; fi; }
trap cleanup EXIT

url="https://github.com/superfly/flyctl/releases/download/v${version}/${archive}"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --retry-delay 2 -o "$dest/$archive" "$url" \
  || fail "cannot download $archive from the flyctl release v$version."

actual="$("${hash_cmd[@]}" < "$dest/$archive" | cut -d' ' -f1)"
[[ "$actual" == "$expected" ]] \
  || fail "checksum mismatch for $archive: the pins file has $expected, the download is $actual."
echo "Verified $archive (sha256 $actual)"

mkdir "$dest/bin"
tar -xzf "$dest/$archive" -C "$dest/bin" flyctl || fail "cannot unpack flyctl from $archive."
rm -f -- "$dest/$archive"
flyctl="$dest/bin/flyctl"
[[ -f "$flyctl" && ! -L "$flyctl" ]] || fail "$archive holds no flyctl binary."
chmod 755 "$flyctl"
installed=1

printf 'flyctl=%s\nversion=%s\n' "$flyctl" "$version"
if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  printf 'flyctl=%s\nversion=%s\n' "$flyctl" "$version" >> "$GITHUB_OUTPUT"
fi
