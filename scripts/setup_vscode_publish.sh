#!/usr/bin/env bash
# SCRIPT: setup_vscode_publish.sh
# DESCRIPTION: Install the pinned vsce and ovsx into a private prefix.
#              Downloads the npm tarballs of VSCE_VERSION and OVSX_VERSION,
#              checks each sha256 against toolchain-pins.env and each sha512
#              against the lockfile's integrity, then runs
#              `npm ci --ignore-scripts` from
#              scripts/vscode-publish/package-lock.json (every dependency
#              pinned by integrity, every one from registry.npmjs.org), with
#              no user or global npmrc. No package script runs.
# USAGE: TOOLCHAIN_PINS=<toolchain-pins.env> bash scripts/setup_vscode_publish.sh
# ENVIRONMENT:
#   TOOLCHAIN_PINS  The pins file (required).
#   RUNNER_TEMP     Parent of the prefix (default: mktemp -d).
#   GITHUB_OUTPUT   Receives node=, vsce= and ovsx= (the two CLI scripts) when set.
# EXIT CODES:
#   0  Installed and checked.
#   1  A refusal: a digest, version or lockfile mismatch, or no Node 22+.
#   2  Usage error.
# ----------------------------------------------------
# Functions the caller exported, before the first command: one named as a
# command this script starts, or as `set`, would run in place of it. The
# assignment turns posix mode on, where `unset` is the builtin whatever
# functions exist. The loop runs with it off again: bash 3.2 in posix mode
# does not unset a name with a hyphen. Posix mode turns inherit_errexit on
# and leaves it on (bash 4.4 and later; 3.2 has no such option), so it is
# turned off again.
POSIXLY_CORRECT=1
unset -f unset set compgen
unset -v POSIXLY_CORRECT fn
set -f; for fn in $(compgen -A function); do unset -f -- "$fn"; done
set +f; unset -v fn
shopt -u inherit_errexit 2>/dev/null || :
set -euo pipefail

# This script's own variables first: one the caller exported under the same
# name would stay exported and hand its value to every child.
unset -v got got512 here integrities lock major node prefix registry
unset -v vsce_version vsce_digest vsce_url ovsx_version ovsx_digest ovsx_url vsce_js ovsx_js tool
unset -v LC_ALL

export LC_ALL=C

fail() { echo "::error::setup_vscode_publish: $*" >&2; exit 1; }
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
registry="https://registry.npmjs.org/"

[[ -n "${TOOLCHAIN_PINS:-}" && -f "$TOOLCHAIN_PINS" ]] || { echo "::error::setup_vscode_publish: TOOLCHAIN_PINS is not a file." >&2; exit 2; }
pin() { sed -n "s/^$1=//p" "$TOOLCHAIN_PINS" | tail -n 1; }
vsce_version="$(pin VSCE_VERSION)"
vsce_digest="$(pin VSCE_TARBALL_SHA256)"
ovsx_version="$(pin OVSX_VERSION)"
ovsx_digest="$(pin OVSX_TARBALL_SHA256)"
[[ "$vsce_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "VSCE_VERSION '$vsce_version' is not a release version."
[[ "$ovsx_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "OVSX_VERSION '$ovsx_version' is not a release version."
[[ "$vsce_digest" =~ ^[0-9a-f]{64}$ ]] || fail "VSCE_TARBALL_SHA256 is not a sha256."
[[ "$ovsx_digest" =~ ^[0-9a-f]{64}$ ]] || fail "OVSX_TARBALL_SHA256 is not a sha256."
vsce_url="${registry}@vscode/vsce/-/vsce-${vsce_version}.tgz"
ovsx_url="${registry}ovsx/-/ovsx-${ovsx_version}.tgz"

node="$(command -v node || true)"
[[ -n "$node" && "$node" == /* ]] || fail "node is not on PATH; vsce $vsce_version needs Node 22 or later."
major="$("$node" -p 'process.versions.node.split(".")[0]')"
[[ "$major" =~ ^[0-9]+$ && "$major" -ge 22 ]] || fail "node $major is on PATH; vsce $vsce_version needs Node 22 or later."
command -v npm >/dev/null 2>&1 || fail "npm is not on PATH."

# The lockfile is the library's. Its vsce and ovsx entries must be the
# pinned versions, and every package must come from the registry with an
# integrity. Prints the two sha512 integrities, vsce first.
lock="$here/vscode-publish/package-lock.json"
integrities="$("$node" -e '
const fs = require("fs");
const [lockPath, vv, vu, ov, ou, registry] = process.argv.slice(1);
const lock = JSON.parse(fs.readFileSync(lockPath, "utf8"));
const pkgs = lock.packages || {};
const die = (m) => { console.error("::error::setup_vscode_publish: " + m); process.exit(1); };
const root = (pkgs[""] && pkgs[""].dependencies) || {};
const out = [];
for (const [key, name, v, u] of [["node_modules/@vscode/vsce", "@vscode/vsce", vv, vu], ["node_modules/ovsx", "ovsx", ov, ou]]) {
  const p = pkgs[key];
  if (!p || p.version !== v || p.resolved !== u) die("the lockfile does not pin " + name + " " + v + " from " + u + ".");
  if (root[name] !== v) die("scripts/vscode-publish/package.json does not pin " + name + " " + v + ".");
  out.push(p.integrity.slice("sha512-".length));
}
for (const [k, p] of Object.entries(pkgs)) {
  if (k === "") continue;
  if (p.link || !p.resolved || !p.resolved.startsWith(registry) || !/^sha512-/.test(p.integrity || ""))
    die("lockfile entry " + k + " is not a registry tarball with a sha512 integrity.");
}
process.stdout.write(out.join(" "));
' "$lock" "$vsce_version" "$vsce_url" "$ovsx_version" "$ovsx_url" "$registry")"

if [[ -n "${RUNNER_TEMP:-}" ]]; then
  prefix="$(mktemp -d "$RUNNER_TEMP/vscode-publish-tools.XXXXXX")"
else
  prefix="$(mktemp -d)"
fi
chmod 700 "$prefix"
cp -P -- "$here/vscode-publish/package.json" "$here/vscode-publish/package-lock.json" "$prefix/"

# verify <sha256> <sha512 base64> <name>: the downloaded tool.tgz.
verify() {
  got="$(sha256sum "$prefix/tool.tgz" | cut -d' ' -f1)"
  [[ "$got" == "$1" ]] || fail "$3 has sha256 $got, expected $1."
  got512="$(openssl dgst -sha512 -binary "$prefix/tool.tgz" | base64 | tr -d '\n')"
  [[ "$got512" == "$2" ]] || fail "$3 does not match the lockfile's sha512 integrity."
  rm -f -- "$prefix/tool.tgz"
}
curl -fsSL --proto '=https' --tlsv1.2 --retry 3 -o "$prefix/tool.tgz" "$vsce_url" || fail "cannot download vsce from registry.npmjs.org."
verify "$vsce_digest" "${integrities%% *}" "vsce-$vsce_version.tgz"
curl -fsSL --proto '=https' --tlsv1.2 --retry 3 -o "$prefix/tool.tgz" "$ovsx_url" || fail "cannot download ovsx from registry.npmjs.org."
verify "$ovsx_digest" "${integrities#* }" "ovsx-$ovsx_version.tgz"

printf 'registry=%s\nignore-scripts=true\naudit=false\nfund=false\nupdate-notifier=false\n' "$registry" > "$prefix/.npmrc"
(
  cd "$prefix"
  NPM_CONFIG_USERCONFIG="$prefix/.npmrc" NPM_CONFIG_GLOBALCONFIG=/dev/null \
    NPM_CONFIG_CACHE="$prefix/.npm-cache" \
    npm ci --ignore-scripts --no-audit --no-fund --registry="$registry"
)
rm -rf -- "$prefix/.npm-cache"

vsce_js="$prefix/node_modules/@vscode/vsce/vsce"
ovsx_js="$prefix/node_modules/ovsx/bin/ovsx"
for tool in "$vsce_js" "$ovsx_js"; do
  [[ -f "$tool" && ! -L "$tool" ]] || fail "the install has no ${tool#"$prefix"/}."
done
[[ "$("$node" -p 'require(process.argv[1]).version' "$prefix/node_modules/@vscode/vsce/package.json")" == "$vsce_version" ]] \
  || fail "installed vsce is not $vsce_version."
[[ "$("$node" -p 'require(process.argv[1]).version' "$prefix/node_modules/ovsx/package.json")" == "$ovsx_version" ]] \
  || fail "installed ovsx is not $ovsx_version."
echo "vsce $vsce_version and ovsx $ovsx_version are installed in $prefix"
if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  printf 'node=%s\nvsce=%s\novsx=%s\n' "$node" "$vsce_js" "$ovsx_js" >> "$GITHUB_OUTPUT"
fi
