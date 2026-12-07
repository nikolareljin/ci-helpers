#!/usr/bin/env bash
# SCRIPT: wp_release_gate_verdicts.sh
# DESCRIPTION: Runs the "Check the release versions" step of
#              wp-release-gate.yml with the vendored ci_wp_release_gate.sh.
#              tests/fixtures/wp-release-gate, whose sources all say 1.2.0,
#              must pass for a 1.2.0 branch, tag, `ref` and `version`. Then
#              one plugin per version source and per rule, each the fixture
#              with one thing wrong: the step must exit 1, fail that rule and
#              no other, and name the file and both values. An event ref that
#              is not a release is skipped; a `ref` or `version` input that is
#              not a version is refused. Inputs reach the script as text.
#              A job failing on purpose cannot be expressed with `uses:`, so
#              this is the failing direction of the wp-release-gate self-test.
# USAGE: bash tests/wp_release_gate_verdicts.sh
# NEEDS: python3 with PyYAML.
# ----------------------------------------------------
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
sh="$root/vendor/script-helpers/scripts"
fixture="$root/tests/fixtures/wp-release-gate"
const=WP_RELEASE_GATE_FIXTURE_VERSION
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail=0
bad() { echo "FAIL $*"; fail=1; }

# The step's run script, once. An expression in it would run unrendered here.
python3 - "$root" "$work/step.sh" "$work/step.env" <<'PY' || { echo "FAIL could not read the step from wp-release-gate.yml" >&2; exit 1; }
import sys, yaml
root, run, env = sys.argv[1:]
d = yaml.safe_load(open(f"{root}/.github/workflows/wp-release-gate.yml"))
job = d["jobs"]["gate"]
step = next(s for s in job["steps"] if s.get("name") == "Check the release versions")
assert "${{" not in step["run"], "an expression is spliced into the run script"
errs = []
if step.get("id") != "gate":
    errs.append("the step id must be gate")
if step.get("working-directory") != "${{ inputs.working_directory }}":
    errs.append("the step must run from working_directory (.wp-guards.yml is read there)")
ins = d[True]["workflow_call"]["inputs"]
# Every input but the five the job itself uses reaches the step, through env.
for name in ins:
    if name in ("runner", "working_directory", "concurrency_key", "submodules", "timeout_minutes"):
        continue
    if f"${{{{ inputs.{name} }}}}" not in step["env"].values():
        errs.append(f"input {name} does not reach the step")
# The script reads the per-rule levels from this variable, not from a flag.
if step["env"].get("WP_GUARDS_RULE_LEVELS") != "${{ inputs.rule_levels }}":
    errs.append("rule_levels must reach the script as WP_GUARDS_RULE_LEVELS")
for name in ("no_readme", "allow_trunk"):
    if ins[name] != {"type": "boolean", "default": False}:
        errs.append(f"{name} must be a boolean defaulting to false")
if job.get("permissions") != {"contents": "read"}:
    errs.append("the job must hold contents: read and nothing else")
for name in ("checked", "version"):
    if job["outputs"].get(name) != f"${{{{ steps.gate.outputs.{name} }}}}":
        errs.append(f"the job does not report {name}")
    if d[True]["workflow_call"]["outputs"].get(name, {}).get("value") != f"${{{{ jobs.gate.outputs.{name} }}}}":
        errs.append(f"the workflow has no {name} output")
for e in errs:
    print("FAIL", e)
if errs:
    sys.exit(1)
open(run, "w").write(step["run"])
open(env, "w").write("\n".join(step["env"]) + "\n")
PY

# show <case>: the log, indented, with "::" broken so that a failing test in a
# workflow run does not replay the annotations as its own.
show() { sed -e 's/^/    /' -e 's/::/: :/g' "$work/$1.log"; }

# gate <case> <plugin dir> [NAME=value ...]: runs the step from the plugin
# directory, as the workflow does. Every env key of the step is set, empty
# unless given here; the event refs are empty unless given. CI and
# GITHUB_ACTIONS are set, so the messages are the annotations a workflow run
# prints. Log in $work/<case>.log, outputs in $work/<case>.out, exit code in $rc.
gate() {
  local c="$1" dir="$2" name; shift 2
  local -a envs=()
  while IFS= read -r name; do envs+=("$name="); done < "$work/step.env"
  envs+=("HELPER=$sh/ci_wp_release_gate.sh" "GITHUB_OUTPUT=$work/$c.out"
         GITHUB_HEAD_REF= GITHUB_REF= GITHUB_STEP_SUMMARY= CI=true GITHUB_ACTIONS=true "$@")
  : > "$work/$c.out"
  rc=0
  ( cd "$dir" && env "${envs[@]}" bash "$work/step.sh" ) >"$work/$c.log" 2>&1 || rc=$?
}

# failed <case>: the rules the summary reports as failed, space separated.
failed() { awk '$1 ~ /^release\./ && $3 == "fail" { printf "%s%s", sep, $1; sep = " " }' "$work/$1.log"; }
# ran <case>: 0 when the script got as far as its summary table.
ran() { grep -q '^release\.version ' "$work/$1.log"; }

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

# checked <case> <version>: the step passed, ran the rules and reported them.
checked() {
  local c="$1"
  if [[ "$rc" != 0 || -n "$(failed "$c")" ]] || ! ran "$c"; then
    bad "$c: exit $rc, failed rules '$(failed "$c")'; expected a pass"
    show "$c"
  elif [[ "$(< "$work/$c.out")" != "checked=true"$'\n'"version=$2" ]]; then
    bad "$c: outputs are '$(tr '\n' ' ' < "$work/$c.out")', expected checked=true version=$2"
  else
    echo "ok   $c: checked as $2"
  fi
}

# skipped <case>: exit 0, the script never started, checked=false.
skipped() {
  local c="$1"
  if [[ "$rc" != 0 ]] || ran "$c"; then
    bad "$c: exit $rc, expected a skip with the script not started"
    show "$c"
  elif [[ "$(< "$work/$c.out")" != "checked=false"$'\n'"version=" ]]; then
    bad "$c: outputs are '$(tr '\n' ' ' < "$work/$c.out")', expected checked=false and an empty version"
  elif ! grep -q '^::notice::' "$work/$c.log"; then
    bad "$c: a skip must leave a notice"
  else
    echo "ok   $c: skipped"
  fi
}

# refused <case> <exit>: non-zero, no outputs.
refused() {
  local c="$1"
  if [[ "$rc" != "$2" || -s "$work/$c.out" ]]; then
    bad "$c: exit $rc, outputs '$(tr '\n' ' ' < "$work/$c.out")'; expected exit $2 and no outputs"
    show "$c"
  else
    echo "ok   $c: refused, exit $rc"
  fi
}

cp -R "$fixture" "$work/clean"
clean="$work/clean"

# ------------------------------------------------- which version is checked
gate in-ref-tag "$clean" RELEASE_REF=refs/tags/v1.2.0 VERSION_CONSTANT=$const; checked in-ref-tag 1.2.0
gate in-ref-branch "$clean" RELEASE_REF=release/1.2.0 VERSION_CONSTANT=$const; checked in-ref-branch 1.2.0
gate in-version "$clean" RELEASE_VERSION=v1.2.0 VERSION_CONSTANT=$const; checked in-version 1.2.0
gate ev-pr "$clean" GITHUB_HEAD_REF=release/1.2.0 GITHUB_REF=refs/pull/7/merge VERSION_CONSTANT=$const; checked ev-pr 1.2.0
gate ev-pr-v "$clean" GITHUB_HEAD_REF=release/v1.2.0 GITHUB_REF=refs/pull/7/merge; checked ev-pr-v 1.2.0
gate ev-tag "$clean" GITHUB_REF=refs/tags/1.2.0; checked ev-tag 1.2.0
gate ev-tag-v "$clean" GITHUB_REF=refs/tags/v1.2.0; checked ev-tag-v 1.2.0
gate ev-branch "$clean" GITHUB_REF=refs/heads/release/1.2.0; checked ev-branch 1.2.0

gate skip-pr "$clean" GITHUB_HEAD_REF=feat/thing GITHUB_REF=refs/pull/7/merge; skipped skip-pr
gate skip-main "$clean" GITHUB_REF=refs/heads/main; skipped skip-main
gate skip-tag "$clean" GITHUB_REF=refs/tags/nightly; skipped skip-tag
gate skip-release-name "$clean" GITHUB_HEAD_REF=release/next GITHUB_REF=refs/pull/7/merge; skipped skip-release-name
gate skip-two-part "$clean" GITHUB_REF=refs/heads/release/1.2; skipped skip-two-part
# A pull request head is a branch whatever it is called, and a version branch
# outside release/ is not a release.
gate skip-pr-tag-name "$clean" GITHUB_HEAD_REF=refs/tags/1.2.0 GITHUB_REF=refs/pull/7/merge; skipped skip-pr-tag-name
gate skip-bare-branch "$clean" GITHUB_REF=refs/heads/1.2.0; skipped skip-bare-branch
gate skip-none "$clean"; skipped skip-none
# The branch name is the fork author's text: it is neither run nor printed.
hostile="release/1.2.0\$(touch $work/ran)"
gate skip-hostile "$clean" "GITHUB_HEAD_REF=$hostile"; skipped skip-hostile
[[ ! -e "$work/ran" ]] || bad "skip-hostile: a command inside the branch name ran"
grep -qF 'touch' "$work/skip-hostile.log" && bad "skip-hostile: the skipped branch name was printed"

# An input wins over the event, and one that is not a version is refused.
gate in-over-event "$clean" RELEASE_REF=release/1.2.0 GITHUB_HEAD_REF=release/9.9.9; checked in-over-event 1.2.0
gate in-ref-main "$clean" RELEASE_REF=main; refused in-ref-main 2
gate in-version-junk "$clean" RELEASE_VERSION=1.2; refused in-version-junk 2
gate in-both "$clean" RELEASE_VERSION=1.2.0 RELEASE_REF=release/1.2.0; refused in-both 2
# ci_wp_release_gate.sh prints its help and exits 0 for -h or --help anywhere
# in its arguments. No input may reach it as one: that would be a pass with
# no rule run.
gate in-version-help "$clean" RELEASE_VERSION=--help; refused in-version-help 2
gate in-ref-help "$clean" RELEASE_REF=-h; refused in-ref-help 2
for name in MAIN_FILE README VERSION_CONSTANT CONSTANT_FILE CHANGELOG GATE_LEVEL; do
  gate "in-help-$name" "$clean" RELEASE_REF=release/1.2.0 "$name=--help"; refused "in-help-$name" 2
  gate "in-h-$name" "$clean" RELEASE_REF=release/1.2.0 "$name=-h"; refused "in-h-$name" 2
done
for c in in-ref-main in-version-junk in-both in-version-help in-ref-help in-help-MAIN_FILE in-h-GATE_LEVEL; do
  grep -q '^::error::' "$work/$c.log" || { bad "$c: refused without an error annotation"; show "$c"; }
  grep -q '^Release \|ci_wp_release_gate' "$work/$c.log" && bad "$c: the script was started"
done

# The step reads a ref as the script's own --ref does, and refuses the ones
# the script refuses.
before="$fail"
for ref in release/1.2.0 release/v1.2.0 v1.2.0 1.2.0 refs/tags/1.2.0 refs/tags/V1.2.0 refs/heads/release/v1.2.0 \
           release/1.2.0-rc.1 refs/tags/v1.2.0-beta.2+build.5; do
  theirs="$( (cd "$clean" && bash "$sh/ci_wp_release_gate.sh" --ref "$ref" --level off 2>/dev/null || true) | sed -n '1s/^Release \([^ ]*\) in .*/\1/p')"
  gate same-ref "$clean" "RELEASE_REF=$ref" GATE_LEVEL=off
  ours="$(sed -n 's/^version=//p' "$work/same-ref.out")"
  if [[ -z "$theirs" || "$ours" != "$theirs" ]]; then
    bad "ref $ref: the step checked '$ours', ci_wp_release_gate.sh --ref reads '$theirs'"
  fi
done
for ref in main release/1.2 refs/tags/nightly release/1.2.0.1 1.2.0/release; do
  theirs=0; (cd "$clean" && bash "$sh/ci_wp_release_gate.sh" --ref "$ref" --level off >/dev/null 2>&1) || theirs=$?
  gate same-ref "$clean" "RELEASE_REF=$ref" GATE_LEVEL=off
  [[ "$theirs" == 2 && "$rc" == 2 ]] || bad "ref $ref: the step exited $rc, ci_wp_release_gate.sh --ref exited $theirs; expected 2 from both"
done
[[ "$fail" != "$before" ]] || echo "ok   refs: the step and --ref read the same version from 9 refs and refuse the same 5"

# ------------------------------------------------- every source is compared
gate all-wrong "$clean" GITHUB_HEAD_REF=release/1.3.0 VERSION_CONSTANT=$const
expect all-wrong 1 "release.version release.changelog release.readme-changelog release.upgrade-notice"
[[ ! -s "$work/all-wrong.out" ]] || bad "all-wrong: a failed gate reported outputs"

# One copy of the fixture per case. The plugin directory keeps the fixture's
# name, which names its main file.
for c in header stable-tag constant package composer trunk no-constant changelog readme-changelog \
         upgrade-notice changelog-file constant-file no-readme names levels; do
  mkdir "$work/$c"; cp -R "$fixture" "$work/$c/wp-release-gate"
done
# edit <case> <file> <sed expression>: one file of that case's copy, changed.
# Points $p at the copy.
edit() {
  p="$work/$1/wp-release-gate"
  sed "$3" "$fixture/$2" > "$p/$2"
  cmp -s "$fixture/$2" "$p/$2" && bad "$1: the edit changed nothing in $2"
  return 0
}
one() { local c="$1"; shift; gate "$c" "$p" RELEASE_REF=release/1.2.0 VERSION_CONSTANT=$const "$@"; }

edit header wp-release-gate.php 's/^ \* Version: .*/ * Version: 1.1.9/'
one header; expect header 1 release.version "::error file=wp-release-gate.php,line=5,title=release.version::Version: is '1.1.9', release is '1.2.0'"

edit stable-tag readme.txt 's/^Stable tag: .*/Stable tag: 1.1.9/'
one stable-tag; expect stable-tag 1 release.version "::error file=readme.txt,line=7,title=release.version::Stable tag: is '1.1.9', release is '1.2.0'"

edit constant wp-release-gate.php "s/'$const', '1.2.0'/'$const', '1.1.9'/"
one constant; expect constant 1 release.version "::error file=wp-release-gate.php,line=17,title=release.version::version constant is '1.1.9', release is '1.2.0'"
# Without the input the constant is not a source.
gate constant-unnamed "$p" RELEASE_REF=release/1.2.0; expect constant-unnamed 0 ""

edit package package.json 's/"version": "1.2.0"/"version": "1.1.9"/'
one package; expect package 1 release.version "::error file=package.json,line=3,title=release.version::\"version\" is '1.1.9', release is '1.2.0'"

edit composer composer.json 's/"version": "1.2.0"/"version": "1.1.9"/'
one composer; expect composer 1 release.version "::error file=composer.json,line=4,title=release.version::\"version\" is '1.1.9', release is '1.2.0'"

edit trunk readme.txt 's/^Stable tag: .*/Stable tag: trunk/'
one trunk; expect trunk 1 release.version "Stable tag: trunk, release is 1.2.0"
one trunk ALLOW_TRUNK=true; expect trunk 0 ""
one trunk ALLOW_TRUNK=false; expect trunk 1 release.version

# A constant that is asked for and not defined is a failure, not a skip.
edit no-constant wp-release-gate.php "/^define/d"
one no-constant; expect no-constant 1 release.version "no version constant found (expected 1.2.0)"

# ------------------------------------------------------- changelog entries
edit changelog CHANGELOG.md 's/^## \[1\.2\.0\].*/## [1.2.1] - 2026-12-01/'
one changelog; expect changelog 1 release.changelog "::error file=CHANGELOG.md,title=release.changelog::no '## [1.2.0]' heading"

# The readme has two "= 1.2.0 =" entries: the first is the Changelog's, the
# second the Upgrade Notice's.
edit readme-changelog readme.txt '1,/^= 1\.2\.0 =$/s/^= 1\.2\.0 =$/= 1.2.1 =/'
one readme-changelog; expect readme-changelog 1 release.readme-changelog "::error file=readme.txt,title=release.readme-changelog::no '= 1.2.0 =' entry under '== Changelog =='"

edit upgrade-notice readme.txt '/^== Upgrade Notice ==$/,$s/^= 1\.2\.0 =$/= 1.2.1 =/'
one upgrade-notice; expect upgrade-notice 1 release.upgrade-notice "::error file=readme.txt,title=release.upgrade-notice::no '= 1.2.0 =' entry under '== Upgrade Notice =='"

# Another changelog file, named by the input.
edit changelog-file CHANGELOG.md 's/^## \[1\.2\.0\].*/## [1.2.1] - 2026-12-01/'
printf '# Changes\n\n## 1.2.0\n\n- Second version.\n' > "$p/HISTORY.md"
one changelog-file CHANGELOG=HISTORY.md; expect changelog-file 0 ""

# No readme: three rules fail, and no_readme takes them out.
p="$work/no-readme/wp-release-gate"
rm "$p/readme.txt"
one no-readme; expect no-readme 1 "release.version release.readme-changelog release.upgrade-notice"
one no-readme NO_README=true; expect no-readme 0 ""
one no-readme NO_README=false; expect no-readme 1 "release.version release.readme-changelog release.upgrade-notice"

# A readme and a main file under other names.
p="$work/names/wp-release-gate"
mv "$p/readme.txt" "$p/about.txt"; mv "$p/wp-release-gate.php" "$p/plugin.php"
sed 's/^Stable tag: .*/Stable tag: 1.1.9/' "$p/about.txt" > "$p/about.new"; mv "$p/about.new" "$p/about.txt"
printf '<?php\n/**\n * Plugin Name: Another\n * Version: 1.2.0\n */\n' > "$p/other.php"
one names MAIN_FILE=plugin.php README=about.txt CONSTANT_FILE=plugin.php
expect names 1 release.version "::error file=about.txt,line=7,title=release.version::Stable tag: is '1.1.9', release is '1.2.0'"

# The constant in a file of its own.
edit constant-file wp-release-gate.php "/^define/d"
mkdir "$p/includes"; printf "<?php\nconst %s = '1.1.9';\n" "$const" > "$p/includes/version.php"
one constant-file CONSTANT_FILE=includes/version.php
expect constant-file 1 release.version "::error file=includes/version.php,line=2,title=release.version::version constant is '1.1.9', release is '1.2.0'"

# ------------------------------------------------------------------ levels
edit levels readme.txt '/^== Upgrade Notice ==$/,$s/^= 1\.2\.0 =$/= 1.2.1 =/'
# At warn the rule still reports and the run passes.
one levels WP_GUARDS_RULE_LEVELS=release.upgrade-notice=warn
expect levels 0 release.upgrade-notice "::warning file=readme.txt,title=release.upgrade-notice::no '= 1.2.0 =' entry"
one levels WP_GUARDS_RULE_LEVELS=release.upgrade-notice=off; expect levels 0 ""
one levels GATE_LEVEL=warn; expect levels 0 release.upgrade-notice
# .wp-guards.yml in the working directory is read.
printf 'rules:\n  release.upgrade-notice: off\n' > "$p/.wp-guards.yml"
one levels; expect levels 0 ""
rm "$p/.wp-guards.yml"
one levels GATE_LEVEL=nonsense
[[ "$rc" == 2 ]] || { bad "a level that is not error, warn or off: exit $rc, expected 2"; show levels; }

# ----------------------------------------------------- inputs stay text
hostile="a \$5 \"b\" \$(touch $work/ran) \`touch $work/ran\` c"
gate hostile "$clean" RELEASE_REF=release/1.2.0 "MAIN_FILE=$hostile" "README=$hostile" "VERSION_CONSTANT=$hostile" \
  "CONSTANT_FILE=$hostile" "CHANGELOG=$hostile" "GATE_LEVEL=$hostile" "WP_GUARDS_RULE_LEVELS=$hostile"
[[ "$rc" != 0 ]] || bad "hostile: inputs that name nothing passed"
[[ ! -e "$work/ran" ]] || bad "hostile: a command inside an input ran"
gate hostile-version "$clean" "RELEASE_VERSION=1.2.0\$(touch $work/ran)"; refused hostile-version 2
gate hostile-ref "$clean" "RELEASE_REF=release/1.2.0;touch $work/ran"; refused hostile-ref 2
[[ ! -e "$work/ran" ]] || bad "hostile: a command inside version or ref ran"

[[ "$fail" == 0 ]] || exit 1
echo "ok: wp-release-gate verdicts on the consistent plugin, one plugin per source and rule, skips and refusals"
