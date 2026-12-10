#!/usr/bin/env bash
# SCRIPT: install_vercel.sh
# DESCRIPTION: Download the Vercel CLI pinned in toolchain-pins.env, check
#              the tarball against the sha256 pinned there, and unpack the
#              one binary into a private directory. The CLI is a native
#              binary per platform, published on npm as
#              @vercel/vc-native-<os>-<arch>. The `vercel` launcher package
#              is not installed: it downloads a binary when it finds none.
#              No npm, no npx, no Node and no third-party action.
# USAGE: TOOLCHAIN_PINS=<toolchain-pins.env> bash scripts/install_vercel.sh
# ENVIRONMENT:
#   TOOLCHAIN_PINS  The pins file (required).
#   RUNNER_TEMP     Parent of the install directory (default: mktemp -d).
#   GITHUB_OUTPUT   Receives vercel=<path> and version=<X.Y.Z> when set.
# OUTPUT: vercel=<path> and version=<X.Y.Z> on stdout.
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

# This script's own variables first: one the caller exported under the same
# name would stay exported and hand its value to every child.
unset -v version os arch pkg_os pkg_arch key_os key_arch package archive expected tool hash_cmd dest installed url actual vercel
unset -v LC_ALL
export LC_ALL=C

fail() { echo "::error::install_vercel: $*" >&2; exit 1; }
refuse() { echo "::error::install_vercel: $*" >&2; exit 2; }

[[ -n "${TOOLCHAIN_PINS:-}" && -f "$TOOLCHAIN_PINS" ]] || refuse "TOOLCHAIN_PINS is not a file."
pin() { sed -n "s/^$1=//p" "$TOOLCHAIN_PINS" | tail -n 1; }

version="$(pin VERCEL_CLI_VERSION)"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || refuse "VERCEL_CLI_VERSION in the pins file is '$version', not X.Y.Z."

# uname to the npm package naming.
os="$(uname -s)"
arch="$(uname -m)"
case "$os" in
  Linux)  pkg_os="linux";  key_os="LINUX" ;;
  Darwin) pkg_os="darwin"; key_os="DARWIN" ;;
  *) refuse "unsupported runner OS '$os'; the Vercel CLI is pinned for Linux and macOS." ;;
esac
case "$arch" in
  x86_64|amd64)  pkg_arch="x64";   key_arch="X64" ;;
  aarch64|arm64) pkg_arch="arm64"; key_arch="ARM64" ;;
  *) refuse "unsupported architecture '$arch'; the Vercel CLI is pinned for x64 and arm64." ;;
esac
# The pinned Linux builds link glibc. musl has its own package, not pinned.
if [[ "$os" == Linux ]] && { ldd --version 2>&1 || true; } | grep -qi musl; then
  refuse "this runner uses musl; the Vercel CLI is pinned for glibc Linux only."
fi

package="vc-native-${pkg_os}-${pkg_arch}"
archive="${package}-${version}.tgz"
expected="$(pin "VERCEL_CLI_SHA256_${key_os}_${key_arch}")"
[[ "$expected" =~ ^[0-9a-f]{64}$ ]] \
  || refuse "no sha256 pinned for $archive (VERCEL_CLI_SHA256_${key_os}_${key_arch}). Refusing to run an unverified binary."

for tool in curl tar; do
  command -v "$tool" >/dev/null 2>&1 || fail "$tool is not on PATH; the runner needs curl and tar to install the Vercel CLI."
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
  dest="$(mktemp -d "${RUNNER_TEMP}/vercel-cli.XXXXXX")"
else
  dest="$(mktemp -d)"
fi
chmod 700 "$dest"
installed=0
cleanup() { if [[ "$installed" != 1 ]]; then rm -rf -- "$dest"; fi; }
trap cleanup EXIT

url="https://registry.npmjs.org/@vercel/${package}/-/${archive}"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --retry-delay 2 -o "$dest/$archive" "$url" \
  || fail "cannot download $archive from registry.npmjs.org."

actual="$("${hash_cmd[@]}" < "$dest/$archive" | cut -d' ' -f1)"
[[ "$actual" == "$expected" ]] \
  || fail "checksum mismatch for $archive: the pins file has $expected, the download is $actual."
echo "Verified $archive (sha256 $actual)"

mkdir "$dest/unpack" "$dest/bin"
tar -xzf "$dest/$archive" -C "$dest/unpack" package/bin/vercel || fail "cannot unpack package/bin/vercel from $archive."
rm -f -- "$dest/$archive"
[[ -f "$dest/unpack/package/bin/vercel" && ! -L "$dest/unpack/package/bin/vercel" ]] \
  || fail "$archive holds no package/bin/vercel binary."
mv "$dest/unpack/package/bin/vercel" "$dest/bin/vercel"
rm -rf -- "$dest/unpack"
vercel="$dest/bin/vercel"
chmod 755 "$vercel"
installed=1

printf 'vercel=%s\nversion=%s\n' "$vercel" "$version"
if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  printf 'vercel=%s\nversion=%s\n' "$vercel" "$version" >> "$GITHUB_OUTPUT"
fi
