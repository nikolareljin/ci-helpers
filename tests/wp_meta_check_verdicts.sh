#!/usr/bin/env bash
# SCRIPT: wp_meta_check_verdicts.sh
# DESCRIPTION: Runs the "Plugin meta-check" step of wp-plugin-check.yml, the
#              one `meta_check_script: default` turns on, with the vendored
#              ci_wp_plugin_meta_check.sh on real plugins.
#              tests/fixtures/wp-meta-clean must pass with all 11 rules in the
#              JSON. tests/fixtures/wp-meta-bad (an MIT license file under a
#              GPL header, a Stable tag behind the Version, no Installation
#              section) must fail. Then one plugin per rule, each the clean
#              one with one thing wrong: the summary must fail that rule and
#              no other, exit 1 for a rule at error and 0 for one at warn.
#              A job failing on purpose cannot be expressed with `uses:`, so
#              this is the failing direction of the meta-check self-test.
# USAGE: bash tests/wp_meta_check_verdicts.sh
# NEEDS: python3 with PyYAML, jq.
# ----------------------------------------------------
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
helper="$root/vendor/script-helpers/scripts/ci_wp_plugin_meta_check.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail=0
bad() { echo "FAIL $*"; fail=1; }

for tool in python3 jq; do
  command -v "$tool" >/dev/null || { echo "FAIL $tool is not installed" >&2; exit 1; }
done

# The step's run script, once. An expression in it would run unrendered here.
python3 - "$root" "$work/step.sh" "$work/step.env" <<'PY'
import sys, yaml
root, run, env = sys.argv[1:]
d = yaml.safe_load(open(f"{root}/.github/workflows/wp-plugin-check.yml"))
step = next((s for s in d["jobs"]["check"]["steps"] if s.get("name") == "Plugin meta-check"), None)
assert step is not None, "wp-plugin-check.yml has no 'Plugin meta-check' step"
assert "${{" not in step["run"], "an expression is spliced into the run script"
open(run, "w").write(step["run"])
open(env, "w").write("\n".join(step["env"]) + "\n")
PY

# show <case>: the log, indented, with "::" broken so that a failing test in a
# workflow run does not replay the annotations as its own.
show() { sed -e 's/^/    /' -e 's/::/: :/g' "$work/$1.log"; }

# check <case> [NAME=value ...]: runs the step in $work/<case>/ws, a stand-in
# for the workspace, on the plugin in its plugin/ directory. The directory is
# not named after the slug, so the slug has to come from the inputs. Every env
# key of the step is set, empty unless given here. CI and GITHUB_ACTIONS are
# set, so the messages are the annotations a workflow run prints. Log in
# $work/<case>.log, exit code in $rc, report in <ws>/out/meta-check.json.
check() {
  local c="$1" name; shift
  local ws="$work/$c/ws"
  local -a envs=()
  while IFS= read -r name; do envs+=("$name="); done < "$work/step.env"
  envs+=("HELPER=$helper" META_PLUGIN_SRC=plugin "META_PLUGIN_SLUG=meta-fixture/meta-fixture.php"
         META_OUT_DIR=out "GITHUB_WORKSPACE=$ws" CI=true GITHUB_ACTIONS=true "$@")
  rc=0
  ( cd "$ws" && env "${envs[@]}" bash "$work/step.sh" ) >"$work/$c.log" 2>&1 || rc=$?
}

# failed <case>: the rules the summary reports as failed, space separated.
failed() { awk '$1 ~ /^meta\./ && $3 == "fail" { printf "%s%s", sep, $1; sep = " " }' "$work/$1.log"; }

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

# report <case> <jq filter>: the filter must hold for meta-check.json.
report() {
  jq -e "$2" "$work/$1/ws/out/meta-check.json" >/dev/null 2>&1 || bad "$1: meta-check.json: not ($2)"
}

# One workspace per case, each with a copy of a fixture as its plugin/.
# plugin <case> points $p at it; the case then changes one thing.
for c in clean text-domain requires tested-up-to stable-tag license license-file readme-sections \
         external-services uninstall pot dev-leftovers input lib-dirs; do
  mkdir -p "$work/$c/ws"
  cp -R "$root/tests/fixtures/wp-meta-clean" "$work/$c/ws/plugin"
done
mkdir -p "$work/bad-fixture/ws"
cp -R "$root/tests/fixtures/wp-meta-bad" "$work/bad-fixture/ws/plugin"
plugin() { p="$work/$1/ws/plugin"; }
# edit_main / edit_readme <sed expression>: changes that file of $p. Not
# sed -i, which BSD and GNU spell differently.
edit_main() { sed -e "$1" "$p/meta-fixture.php" > "$p/main.new" && mv "$p/main.new" "$p/meta-fixture.php"; }
edit_readme() { sed -e "$1" "$p/readme.txt" > "$p/readme.new" && mv "$p/readme.new" "$p/readme.txt"; }

# ---------------------------------------------------------------- fixtures
plugin clean
check clean
expect clean 0 ""
report clean '.ok == true and .slug == "meta-fixture" and (.checks | length) == 11'
report clean '[.checks[] | .ok == true and .status == "pass" and .message == ""] | all'
report clean '[.checks | to_entries[] | select(.value.level == "warn") | .key] == ["meta.license-file", "meta.uninstall"]'
report clean '[.checks | to_entries[] | select(.value.level == "error") | .key] | length == 9'

# The plugin as it sits in the repository, by a path from the workspace root
# and with the slug taken from plugin_dir.
mkdir -p "$work/in-repo/ws/tests/fixtures"
cp -R "$root/tests/fixtures/wp-meta-clean" "$work/in-repo/ws/tests/fixtures/renamed"
check in-repo META_PLUGIN_SRC=tests/fixtures/renamed META_PLUGIN_SLUG=other/meta-fixture.php META_PLUGIN_DIR=meta-fixture
expect in-repo 0 ""

plugin bad-fixture
check bad-fixture META_PLUGIN_SLUG=meta-fixture/meta-fixture.php
expect bad-fixture 1 "meta.stable-tag meta.license-file meta.readme-sections meta.uninstall" \
  "::warning file=plugin/LICENSE,title=meta.license-file::the license text reads as 'mit', and License: 'GPLv2 or later' in meta-fixture.php reads as 'gpl2'"
report bad-fixture '.ok == false and .checks["meta.stable-tag"].status == "fail" and .checks["meta.stable-tag"].ok == false'
report bad-fixture '.checks["meta.stable-tag"].message | contains("does not match Version")'
# A warn-level failure is reported and is not an error.
report bad-fixture '.checks["meta.license-file"] | .ok == true and .level == "warn" and .status == "fail"'
# Every rule at warn: the same findings, and the run passes.
check bad-fixture META_PLUGIN_SLUG=meta-fixture/meta-fixture.php META_LEVEL=warn
expect bad-fixture 0 "meta.stable-tag meta.license-file meta.readme-sections meta.uninstall"

# ------------------------------------------------------------ one per rule
plugin text-domain; edit_main 's/Text Domain: .*/Text Domain: something-else/'
check text-domain; expect text-domain 1 meta.text-domain "Text Domain: 'something-else' is not the slug 'meta-fixture'"

plugin requires; edit_readme 's/^Requires PHP: .*/Requires PHP: 8.1/'
check requires; expect requires 1 meta.requires "Requires PHP: '8.1' differs from '7.4' in meta-fixture.php"

plugin tested-up-to; edit_readme '/^Tested up to:/d'
check tested-up-to; expect tested-up-to 1 meta.tested-up-to "no Tested up to: line"

plugin stable-tag; edit_readme 's/^Stable tag: .*/Stable tag: 9.9.9/'
check stable-tag; expect stable-tag 1 meta.stable-tag "::error file=plugin/readme.txt,title=meta.stable-tag::Stable tag: '9.9.9' does not match Version: '1.2.0'"
report stable-tag '.checks["meta.stable-tag"].level == "error" and [.checks | to_entries[] | select(.value.status != "pass") | .key] == ["meta.stable-tag"]'
# Skipped by name: the rule is off, the run passes and the report says so.
check stable-tag WP_GUARDS_RULE_LEVELS=meta.stable-tag=off
expect stable-tag 0 ""
report stable-tag '.ok == true and .checks["meta.stable-tag"].status == "off"'
# trunk is a Stable tag the rule accepts.
edit_readme 's/^Stable tag: .*/Stable tag: trunk/'
check stable-tag; expect stable-tag 0 ""

plugin license; edit_main 's/ License: .*/ License: Proprietary/'
check license; expect license 1 meta.license "License: 'Proprietary' is not a known GPL-compatible license"

# The case the rule exists for: an MIT text under a GPL header. warn by
# default, so the run passes and says so; at error it fails.
plugin license-file; cp "$root/tests/fixtures/wp-meta-bad/LICENSE" "$p/LICENSE"
check license-file; expect license-file 0 meta.license-file "::warning file=plugin/LICENSE,title=meta.license-file::the license text reads as 'mit'"
check license-file WP_GUARDS_RULE_LEVELS=meta.license-file=error
expect license-file 1 meta.license-file "::error file=plugin/LICENSE,title=meta.license-file::the license text reads as 'mit'"

plugin readme-sections; edit_readme '/^== Changelog ==$/d'
check readme-sections; expect readme-sections 1 meta.readme-sections "no '== Changelog ==' section"

plugin external-services; edit_readme '/^== External services ==$/d'
check external-services
expect external-services 1 meta.external-services "::error file=plugin/meta-fixture.php,line=35,title=meta.external-services::calls a remote service here"

plugin uninstall; rm "$p/uninstall.php"
check uninstall; expect uninstall 0 meta.uninstall "::warning file=plugin/meta-fixture.php,title=meta.uninstall::no uninstall.php"
check uninstall WP_GUARDS_RULE_LEVELS=meta.uninstall=error; expect uninstall 1 meta.uninstall

plugin pot; rm "$p/languages/meta-fixture.pot"
check pot; expect pot 1 meta.pot "and no languages/meta-fixture.pot"

plugin dev-leftovers; mkdir "$p/tests"; echo x > "$p/tests/debug.log"
check dev-leftovers; expect dev-leftovers 1 meta.dev-leftovers "::error file=plugin/tests/debug.log,title=meta.dev-leftovers::development leftover"
# meta_exclude takes the directory out, one item per line or comma.
check dev-leftovers META_EXCLUDE=$'docs, tests\n'; expect dev-leftovers 0 ""
# The plugin's own .wp-guards.yml is read: the step runs from its directory.
printf 'rules:\n  meta.dev-leftovers: warn\n' > "$p/.wp-guards.yml"
check dev-leftovers; expect dev-leftovers 0 meta.dev-leftovers "::warning file=plugin/tests/debug.log,title=meta.dev-leftovers::development leftover"

# ------------------------------------------------------------------- input
plugin input
check input META_LEVEL=nonsense
[[ "$rc" == 2 ]] || { bad "a level that is not error, warn or off: exit $rc, expected 2"; show input; }
check input WP_GUARDS_RULE_LEVELS=meta.pot=loud
[[ "$rc" == 2 ]] || { bad "a rule level that is not error, warn or off: exit $rc, expected 2"; show input; }
check input "HELPER=$work/no-such-script.sh"
[[ "$rc" == 1 ]] && grep -q "is not in the script-helpers checkout" "$work/input.log" \
  || { bad "a missing script: exit $rc, expected 1 and a message"; show input; }
# The library's own checkouts in the workspace are not the plugin.
plugin lib-dirs; mkdir "$p/.ci-helpers-scripts" "$p/.ci-helpers-publication"
echo x > "$p/.ci-helpers-scripts/run.log"; echo x > "$p/.ci-helpers-publication/run.log"
check lib-dirs; expect lib-dirs 0 ""

[[ "$fail" == 0 ]] || exit 1
echo "ok: default meta-check verdicts on the clean plugin, the bad fixture and one plugin per rule"
