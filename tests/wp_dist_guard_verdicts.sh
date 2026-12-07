#!/usr/bin/env bash
# SCRIPT: wp_dist_guard_verdicts.sh
# DESCRIPTION: Runs the "Verify the payload" step of wp-build.yml, as
#              wp-dist-guard.yml drives it, with the vendored
#              ci_wp_verify_dist.sh and a real gitleaks on real packages.
#              tests/fixtures/wp-plugin-dist is built with the vendored
#              ci_wp_build.sh and must pass, with its manifest written next to
#              the zip. tests/fixtures/wp-plugin-dist-bad, whose .distignore
#              lets tests/ through, must fail. Then one payload per rule, each
#              the clean package with one thing wrong: the step must exit 1
#              and the summary must fail that rule and no other.
#              A job failing on purpose cannot be expressed with `uses:`, so
#              this is the failing direction of the wp-dist-guard self-test.
# USAGE: [GITLEAKS_BIN=/path/to/gitleaks] bash tests/wp_dist_guard_verdicts.sh
# NEEDS: gitleaks 8.19 or newer (GITLEAKS_BIN, else on PATH), rsync, zip,
#        unzip, python3 with PyYAML.
# ----------------------------------------------------
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
sh="$root/vendor/script-helpers/scripts"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail=0
bad() { echo "FAIL $*"; fail=1; }

gl="${GITLEAKS_BIN:-$(command -v gitleaks || true)}"
[[ -n "$gl" && -x "$gl" ]] || { echo "FAIL no gitleaks: set GITLEAKS_BIN or put one on PATH" >&2; exit 1; }
for tool in rsync zip unzip python3; do
  command -v "$tool" >/dev/null || { echo "FAIL $tool is not installed" >&2; exit 1; }
done

# The step's run script, once. An expression in it would run unrendered here.
python3 - "$root" "$work/step.sh" "$work/step.env" <<'PY'
import sys, yaml
root, run, env = sys.argv[1:]
d = yaml.safe_load(open(f"{root}/.github/workflows/wp-build.yml"))
step = next(s for s in d["jobs"]["build"]["steps"] if s.get("name") == "Verify the payload")
assert "${{" not in step["run"], "an expression is spliced into the run script"
open(run, "w").write(step["run"])
open(env, "w").write("\n".join(step["env"]) + "\n")
PY

# show <case>: the log, indented, with "::" broken so that a failing test in a
# workflow run does not replay the annotations as its own.
show() { sed -e 's/^/    /' -e 's/::/: :/g' "$work/$1.log"; }

# The two committed fixtures, built as wp-build.yml builds them: each package
# in $work/<fixture>/build.
for fixture in wp-plugin-dist wp-plugin-dist-bad; do
  cp -R "$root/tests/fixtures/$fixture" "$work/$fixture"
  ( cd "$work/$fixture" && bash "$sh/ci_wp_build.sh" --workdir . --out-dir build --slug "$fixture" \
      --composer-command "" --asset-command "" --zip true ) >"$work/$fixture.build.log" 2>&1 \
    || { show "$fixture.build"; echo "FAIL could not build $fixture" >&2; exit 1; }
done
clean="$work/wp-plugin-dist"

# verify <case> <plugin dir> <slug> [NAME=value ...]: runs the step from the
# plugin directory, as the workflow does. Every env key of the step is set,
# empty unless given here. CI and GITHUB_ACTIONS are set, so the messages are
# the annotations a workflow run prints. Log in $work/<case>.log, exit code
# in $rc.
verify() {
  local c="$1" dir="$2" slug="$3" name; shift 3
  local -a envs=()
  while IFS= read -r name; do envs+=("$name="); done < "$work/step.env"
  envs+=("PACKAGE_DIR=$dir/build/$slug" "PACKAGE_ZIP=$dir/build/$slug-1.2.0.zip" "SLUG=$slug"
         "GITLEAKS_BIN=$gl" "HELPER=$sh/ci_wp_verify_dist.sh" "GITHUB_OUTPUT=$work/$c.out"
         CI=true GITHUB_ACTIONS=true "$@")
  : > "$work/$c.out"
  rc=0
  ( cd "$dir" && env "${envs[@]}" bash "$work/step.sh" ) >"$work/$c.log" 2>&1 || rc=$?
}

# failed <case>: the rules the summary reports as failed, space separated.
failed() { awk '$1 ~ /^dist\./ && $3 == "fail" { printf "%s%s", sep, $1; sep = " " }' "$work/$1.log"; }

# expect <case> <exit> <failed rules> [<text the log must hold>]
expect() {
  local c="$1" want_rc="$2" want_failed="$3" text="${4:-}"
  if [[ "$rc" != "$want_rc" || "$(failed "$c")" != "$want_failed" ]]; then
    bad "$c: exit $rc, failed rules '$(failed "$c")'; expected exit $want_rc, '$want_failed'"
    show "$c"
  elif [[ -n "$text" ]] && ! grep -qF -- "$text" "$work/$c.log"; then
    bad "$c: the log does not say: $text"
    show "$c"
  else
    echo "ok   $c: exit $rc${want_failed:+, failed $want_failed}"
  fi
}

# ---------------------------------------------------------------- fixtures
verify clean "$clean" wp-plugin-dist MIN_POT_STRINGS=2 REQUIRED_FILES=includes/thing.php
expect clean 0 ""
manifest="$clean/build/wp-plugin-dist-1.2.0.manifest.txt"
want_manifest=$'includes/thing.php\nlanguages/wp-plugin-dist.pot\nreadme.txt\nwp-plugin-dist.php'
[[ "$(cat "$manifest" 2>/dev/null)" == "$want_manifest" ]] || bad "clean: the manifest is not the four files that ship: $(tr '\n' ' ' < "$manifest" 2>/dev/null)"
grep -qxF "manifest=$manifest" "$work/clean.out" || bad "clean: the step did not report the manifest"

verify bad-fixture "$work/wp-plugin-dist-bad" wp-plugin-dist-bad
expect bad-fixture 1 "dist.forbidden dist.version" "::error file=tests,title=dist.forbidden::forbidden top-level entry (tests)"
grep -q "manifest=" "$work/bad-fixture.out" && bad "bad-fixture: a refused package still reported a manifest"

# ------------------------------------------------------------ one per rule
# One plugin directory per case, each with a copy of the clean package.
# payload <case> points $p at its staged tree; the case changes it and calls
# rezip, or leaves the zip as built.
for c in forbidden dotfiles symlinks strays required version trunk size pot secrets manifest warn; do
  mkdir "$work/$c"
  cp -R "$clean/build" "$work/$c/build"
  rm -f "$work/$c/build/"*.manifest.txt
done
payload() { p="$work/$1/build/wp-plugin-dist"; }
rezip() { ( cd "$work/$1/build" && rm -f wp-plugin-dist-1.2.0.zip && zip -qry wp-plugin-dist-1.2.0.zip wp-plugin-dist ); }
run_rule() { local c="$1"; shift; verify "$c" "$work/$c" wp-plugin-dist "$@"; }

payload forbidden; echo '{}' > "$p/package.json"; rezip forbidden
run_rule forbidden; expect forbidden 1 dist.forbidden "::error file=package.json,title=dist.forbidden::forbidden top-level entry (package.json)"

payload dotfiles; echo x > "$p/includes/.hidden"; rezip dotfiles
run_rule dotfiles; expect dotfiles 1 dist.dotfiles "::error file=includes/.hidden,title=dist.dotfiles::dotfile in the payload"

payload symlinks; ln -s thing.php "$p/includes/link.php"; rezip symlinks
run_rule symlinks; expect symlinks 1 dist.symlinks "::error file=includes/link.php,title=dist.symlinks::symlink in the payload"

payload strays; echo x > "$p/debug.log"; rezip strays
run_rule strays; expect strays 1 dist.strays "::error file=debug.log,title=dist.strays::stray file"

payload required
run_rule required REQUIRED_FILES=$'uninstall.php\nincludes/thing.php'
expect required 1 dist.required "::error file=uninstall.php,title=dist.required::required file missing"

payload version; sed 's/^Stable tag: .*/Stable tag: 9.9.9/' "$p/readme.txt" > "$p/readme.new"; mv "$p/readme.new" "$p/readme.txt"; rezip version
run_rule version; expect version 1 dist.version "Stable tag: 9.9.9 does not match Version: 1.2.0"

payload trunk; sed 's/^Stable tag: .*/Stable tag: trunk/' "$p/readme.txt" > "$p/readme.new"; mv "$p/readme.new" "$p/readme.txt"; rezip trunk
run_rule trunk; expect trunk 1 dist.version "Stable tag: trunk"
run_rule trunk ALLOW_TRUNK=true; expect trunk 0 ""

# Bytes that do not compress, so the zip is above 1 KB.
payload size
python3 -c 'import hashlib,sys; b=b"x"; out=b""
for _ in range(128): b=hashlib.sha256(b).digest(); out+=b
sys.stdout.buffer.write(out)' > "$p/includes/blob.bin"; rezip size
run_rule size MAX_SIZE_KB=1 WARN_SIZE_KB=1; expect size 1 dist.size "above the hard limit of 1 KB"
# The hard stop holds at any level.
run_rule size MAX_SIZE_KB=1 WARN_SIZE_KB=1 DIST_LEVEL=warn WP_GUARDS_RULE_LEVELS=dist.size=off
[[ "$rc" == 1 ]] || { bad "size: level off lowered the hard limit (exit $rc)"; show size; }

payload pot
run_rule pot MIN_POT_STRINGS=3; expect pot 1 dist.pot "2 strings, fewer than --min-pot-strings 3"

# A token made here, so that no credential-shaped text is committed. Only the
# rule and the absence of the value are asserted: in CI the script prints
# neither the file nor the gitleaks rule.
payload secrets
token="ghp_$(LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 36 || true)"
printf '<?php\n$wp_plugin_dist_token = "%s";\n' "$token" > "$p/includes/config.php"; rezip secrets
verify secrets "$work/secrets" wp-plugin-dist
if [[ "$rc" != 1 || "$(failed secrets)" != dist.secrets ]]; then
  bad "secrets: exit $rc, failed rules '$(failed secrets)'; expected exit 1, 'dist.secrets'"
elif grep -qF -- "$token" "$work/secrets.log"; then
  bad "secrets: the log holds the credential"
else
  echo "ok   secrets: exit 1, failed dist.secrets, the value is not in the log"
fi

# The staged tree holds a file the zip does not.
payload manifest; echo '<?php' > "$p/includes/late.php"
run_rule manifest; expect manifest 1 dist.manifest "::error file=includes/late.php,title=dist.manifest::in --dir, not in the zip"

# ------------------------------------------------------------------ levels
payload warn; echo x > "$p/debug.log"; rezip warn
# At warn the rule still reports the stray file and the run passes.
run_rule warn WP_GUARDS_RULE_LEVELS=dist.strays=warn; expect warn 0 dist.strays "::warning file=debug.log,title=dist.strays::stray file"
run_rule warn DIST_LEVEL=nonsense
[[ "$rc" == 2 ]] || { bad "a level that is not error, warn or off: exit $rc, expected 2"; show warn; }

[[ "$fail" == 0 ]] || exit 1
echo "ok: wp-dist-guard verdicts on the clean package, the bad fixture and one payload per rule"
