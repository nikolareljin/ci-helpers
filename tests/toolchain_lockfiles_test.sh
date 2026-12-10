#!/usr/bin/env bash
# SCRIPT: toolchain_lockfiles_test.sh
# DESCRIPTION: scripts/check_toolchain_lockfiles.py passes on this tree and
#              fails on a copy where one of the fastlane, wrangler, vsce or ovsx pins and
#              its lockfile disagree.
# USAGE: bash tests/toolchain_lockfiles_test.sh
# ----------------------------------------------------
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
check="$root/scripts/check_toolchain_lockfiles.py"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail=0

if ! python3 "$check" --root "$root" > "$work/out" 2>&1; then
  echo "FAIL this tree has findings:"; cat "$work/out"; fail=1
fi

fresh() {
  rm -rf "${work:?}/t"; mkdir -p "$work/t/scripts"
  cp "$root/toolchain-pins.env" "$work/t/"
  cp -r "$root/scripts/fastlane" "$root/scripts/wrangler" "$root/scripts/vscode-publish" "$work/t/scripts/"
}

# expect <name> <rc> <pattern>; the tree in $work/t is already edited
expect() {
  local name="$1" want="$2" pattern="$3" rc=0
  python3 "$check" --root "$work/t" > "$work/out" 2>&1 || rc=$?
  if [ "$rc" != "$want" ]; then
    echo "FAIL $name: exit $rc, expected $want"; cat "$work/out"; fail=1; return 0
  fi
  if [ -n "$pattern" ] && ! grep -qF -- "$pattern" "$work/out"; then
    echo "FAIL $name: no '$pattern' in output"; cat "$work/out"; fail=1
  fi
}

# Pin moved, lockfiles not: the state a half-done bump leaves.
fresh; sed -i 's/^FASTLANE_VERSION=.*/FASTLANE_VERSION=0.0.1/' "$work/t/toolchain-pins.env"
expect "fastlane pin ahead of Gemfile" 1 "Gemfile does not pin fastlane 0.0.1"
fresh; sed -i 's/^BUNDLER_VERSION=.*/BUNDLER_VERSION=0.0.1/' "$work/t/toolchain-pins.env"
expect "bundler pin ahead of lockfile" 1 "BUNDLED WITH"
fresh; sed -i 's/^BUNDLER_GEM_SHA256=.*/BUNDLER_GEM_SHA256=0000000000000000000000000000000000000000000000000000000000000000/' "$work/t/toolchain-pins.env"
expect "bundler digest pin differs from the lockfile's" 1 "CHECKSUMS has ['bundler ("
fresh; sed -i 's/^WRANGLER_VERSION=.*/WRANGLER_VERSION=0.0.1/' "$work/t/toolchain-pins.env"
expect "wrangler pin ahead of package.json" 1 "package.json does not pin wrangler 0.0.1"

fresh; sed -i 's/^VSCE_VERSION=.*/VSCE_VERSION=0.0.1/' "$work/t/toolchain-pins.env"
expect "vsce pin ahead of package.json" 1 "package.json does not pin @vscode/vsce 0.0.1"
fresh; sed -i 's/^OVSX_VERSION=.*/OVSX_VERSION=0.0.1/' "$work/t/toolchain-pins.env"
expect "ovsx pin ahead of package.json" 1 "package.json does not pin ovsx 0.0.1"

# Lockfile moved, pin not.
fresh; sed -i 's/^gem "fastlane", ".*"$/gem "fastlane", "0.0.1"/' "$work/t/scripts/fastlane/Gemfile"
expect "Gemfile ahead of pin" 1 "Gemfile does not pin fastlane"
fresh; sed -i '/^CHECKSUMS$/,$ { /^  fastlane (/d }' "$work/t/scripts/fastlane/Gemfile.lock"
expect "no fastlane checksum" 1 "CHECKSUMS has no sha256"
fresh; sed -i '/^  bundler (/d' "$work/t/scripts/fastlane/Gemfile.lock"
expect "no bundler checksum" 1 "CHECKSUMS has no bundler line"
fresh; python3 - "$work/t/scripts/wrangler/package-lock.json" <<'EOF'
import json, sys
p = sys.argv[1]; d = json.load(open(p))
d["packages"]["node_modules/wrangler"]["resolved"] = "https://example.invalid/wrangler.tgz"
json.dump(d, open(p, "w"))
EOF
expect "wrangler from another URL" 1 "does not lock wrangler"

fresh; python3 - "$work/t/scripts/vscode-publish/package-lock.json" <<'EOF2'
import json, sys
p = sys.argv[1]; d = json.load(open(p))
d["packages"]["node_modules/ovsx"]["resolved"] = "https://example.invalid/ovsx.tgz"
json.dump(d, open(p, "w"))
EOF2
expect "ovsx from another URL" 1 "does not lock ovsx"
fresh; python3 - "$work/t/scripts/vscode-publish/package-lock.json" <<'EOF2'
import json, sys
p = sys.argv[1]; d = json.load(open(p))
d["packages"]["node_modules/semver"]["integrity"] = "sha1-AAAA"
json.dump(d, open(p, "w"))
EOF2
expect "a vsce dependency without a sha512 integrity" 1 "entry node_modules/semver is not a registry tarball"

# A missing file is exit 2, not a pass.
fresh; rm "$work/t/scripts/wrangler/package-lock.json"
expect "missing lockfile" 2 "check_toolchain_lockfiles:"

fresh
expect "unchanged copy" 0 ""

exit "$fail"
