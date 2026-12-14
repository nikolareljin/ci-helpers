#!/usr/bin/env bash
# SCRIPT: toolchain_lockfiles_test.sh
# DESCRIPTION: scripts/check_toolchain_lockfiles.py passes on this tree and
#              fails on a copy where one of the fastlane or wrangler pins and
#              its lockfile disagree, or where the publication-check
#              lockfile holds a glob or minimatch with a known advisory.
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
  cp -r "$root/scripts/fastlane" "$root/scripts/wrangler" "$work/t/scripts/"
  mkdir -p "$work/t/.github/actions/publication-check"
  cp "$root/.github/actions/publication-check/package-lock.json" "$work/t/.github/actions/publication-check/"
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

# publication-check lockfile with an advisory version; minimatch 3.x is below
# the affected range and stays allowed.
pc=".github/actions/publication-check/package-lock.json"
setver() {
  python3 - "$work/t/$pc" "$1" "$2" <<'EOF'
import json, sys
p, key, v = sys.argv[1:]; d = json.load(open(p))
d["packages"][key]["version"] = v
json.dump(d, open(p, "w"))
EOF
}
fresh; setver node_modules/glob 14.0.5
expect "glob 14.0.5" 1 "locks node_modules/glob 14.0.5, below 14.0.6"
fresh; setver node_modules/glob/node_modules/minimatch 11.0.7
expect "minimatch 11.0.7" 1 "locks node_modules/glob/node_modules/minimatch 11.0.7, below 11.0.8"
fresh; setver node_modules/minimatch 9.0.5
expect "minimatch 9.0.5" 1 "locks node_modules/minimatch 9.0.5, below 11.0.8"
fresh; setver node_modules/glob/node_modules/minimatch 11.0.8
expect "minimatch 11.0.8" 0 ""

fresh; setver node_modules/glob 14.0.6-rc.1
expect "glob 14.0.6 prerelease" 1 "locks node_modules/glob 14.0.6-rc.1, below 14.0.6"
fresh; setver node_modules/minimatch 3.1.5
expect "minimatch 3.1.5" 0 ""
# An alias keeps the real package name in "name".
fresh; python3 - "$work/t/$pc" <<'EOF'
import json, sys
p = sys.argv[1]; d = json.load(open(p))
d["packages"]["node_modules/mm"] = {"name": "minimatch", "version": "9.0.0"}
json.dump(d, open(p, "w"))
EOF
expect "aliased minimatch 9.0.0" 1 "locks node_modules/mm 9.0.0, below 11.0.8"
# A linked entry has no version: exit 2, naming the key.
fresh; python3 - "$work/t/$pc" <<'EOF'
import json, sys
p = sys.argv[1]; d = json.load(open(p))
d["packages"]["node_modules/glob"] = {"resolved": "../glob", "link": True}
json.dump(d, open(p, "w"))
EOF
expect "linked glob" 2 "node_modules/glob has no version"

# Malformed entries exit 2 with a message, not a traceback.
mangle() {
  fresh; python3 - "$work/t/$pc" "$1" <<'EOF'
import json, sys
p = sys.argv[1]; d = json.load(open(p))
exec(sys.argv[2])
json.dump(d, open(p, "w"))
EOF
}
mangle 'd["packages"]["node_modules/x"] = {"name": ["minimatch"], "version": "1.0.0"}'
expect "list name" 2 "node_modules/x has a non-string name"
mangle 'd["packages"]["node_modules/x"] = "minimatch"'
expect "entry not an object" 2 "node_modules/x is not an object"
mangle 'd["packages"]["node_modules/minimatch"] = {"version": 9}'
expect "numeric version" 2 "node_modules/minimatch has a non-string version 9"
mangle 'd["packages"] = ["x"]'
expect "packages not an object" 2 'no "packages" object'
fresh; python3 -c 'print("[" * 100000 + "]" * 100000)' > "$work/t/$pc"
expect "deep nesting" 2 "check_toolchain_lockfiles:"

# A missing file is exit 2, not a pass.
fresh; rm "$work/t/scripts/wrangler/package-lock.json"
expect "missing lockfile" 2 "check_toolchain_lockfiles:"

fresh
expect "unchanged copy" 0 ""

exit "$fail"
