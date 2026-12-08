#!/usr/bin/env bash
# SCRIPT: wp_meta_check_test.sh
# DESCRIPTION: The `meta_check_script: default` wiring of wp-plugin-check.yml,
#              against stub scripts. The plugin-check step must hand
#              ci_wp_plugin_check.sh no eval-file script for `default` and the
#              caller's path, unchanged, for anything else. The "Plugin
#              meta-check" step must pass its inputs to
#              ci_wp_plugin_meta_check.sh as text, split meta_exclude into one
#              flag per item, write the report into out_dir, run from the
#              plugin's directory, and fail when the script fails. Every
#              leg's report must be uploaded under its own name. The real
#              script on real plugins: tests/wp_meta_check_verdicts.sh.
# USAGE: bash tests/wp_meta_check_test.sh
# NEEDS: python3 with PyYAML.
# ----------------------------------------------------
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail=0
bad() { echo "FAIL $*"; fail=1; }

hostile="a \$5 \"b\" \$(touch $work/ran) \`touch $work/ran\` c"

# render <case> <step name> <json of env values>: writes
# $work/<case>/{env.sh,run.sh}. A key missing from the json is empty; the two
# script paths point at the stubs.
render() {
  python3 - "$root" "$work/$1" "$work/rt" "$2" "$3" <<'PY'
import json, os, shlex, sys, yaml
root, out, rt, name, values = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], json.loads(sys.argv[5])
os.makedirs(out, exist_ok=True)
d = yaml.safe_load(open(f"{root}/.github/workflows/wp-plugin-check.yml"))
step = next((s for s in d["jobs"]["check"]["steps"] if s.get("name") == name), None)
assert step is not None, f"wp-plugin-check.yml has no '{name}' step"
assert "${{" not in step["run"], f"an expression is spliced into the run script of '{name}'"
scripts = {"HELPER": "ci_wp_plugin_meta_check.sh", "WPC_SCRIPT": "ci_wp_plugin_check.sh"}
with open(f"{out}/env.sh", "w") as f:
    for key in step["env"]:
        val = f"{rt}/script-helpers/scripts/{scripts[key]}" if key in scripts else values.get(key, "")
        f.write(f"export {key}={shlex.quote(val)}\n")
open(f"{out}/run.sh", "w").write(step["run"])
PY
}

mkdir -p "$work/rt/script-helpers/scripts"
for stub in ci_wp_plugin_check.sh ci_wp_plugin_meta_check.sh; do
  cat > "$work/rt/script-helpers/scripts/$stub" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$STUB_ARGS"
pwd -P > "$STUB_ARGS.cwd"
printf '%s' "${WP_GUARDS_RULE_LEVELS-unset}" > "$STUB_ARGS.rules"
exit "${STUB_RC:-0}"
EOF
  chmod +x "$work/rt/script-helpers/scripts/$stub"
done

# run_case <case>: runs the rendered step in $work/<case>, the stand-in for
# the workspace; prints its exit code.
run_case() {
  local c="$work/$1"
  ( cd "$c" && STUB_ARGS="$c/args" bash -c 'source ./env.sh; bash ./run.sh' >"$c/log" 2>&1 ) && echo 0 || echo $?
}
# after <case> <flag>: the argument that follows the flag, "<absent>" if the
# flag was not passed.
after() { awk -v f="$2" 'found { print; done = 1; exit } $0 == f { found = 1 } END { if (!done) print (found ? "" : "<absent>") }' "$work/$1/args"; }

# ------------------------------------------------- the plugin-check step
# 1. `default` is not a file for wp eval-file: the script gets no script.
render pc-default "WordPress plugin check" '{"WPC_META_CHECK_SCRIPT": "default", "WPC_ADMIN_PASSWORD": "x"}'
rc="$(run_case pc-default)"
[[ "$rc" == 0 ]] || bad "plugin-check step with meta_check_script=default exited $rc"
[[ "$(after pc-default --meta-check-script)" == "" ]] \
  || bad "meta_check_script=default reached ci_wp_plugin_check.sh as '$(after pc-default --meta-check-script)'; it would run wp eval-file default"

# 2. a caller's own script is passed through, byte for byte.
for path in test/wpcli-meta-check.php /var/www/html/wp-content/plugins/p/Default defaults "$hostile"; do
  render pc-path "WordPress plugin check" "$(python3 -c 'import json,sys; print(json.dumps({"WPC_META_CHECK_SCRIPT": sys.argv[1], "WPC_ADMIN_PASSWORD": "x"}))' "$path")"
  rc="$(run_case pc-path)"
  [[ "$rc" == 0 && "$(after pc-path --meta-check-script)" == "$path" ]] \
    || bad "meta_check_script='$path' reached ci_wp_plugin_check.sh as '$(after pc-path --meta-check-script)' (exit $rc)"
done

# 3. empty stays empty.
render pc-empty "WordPress plugin check" '{"WPC_ADMIN_PASSWORD": "x"}'
rc="$(run_case pc-empty)"
[[ "$rc" == 0 && "$(after pc-empty --meta-check-script)" == "" ]] || bad "an empty meta_check_script did not stay empty"

# --------------------------------------------------- the meta-check step
# 4. hostile text in every input that is not a path the step enters.
render hostile "Plugin meta-check" "$(python3 -c 'import json,sys; h=sys.argv[1]; print(json.dumps({
  "META_PLUGIN_SRC": "plugin", "META_PLUGIN_SLUG": "x/main.php", "META_PLUGIN_DIR": h,
  "META_OUT_DIR": "out", "META_LEVEL": h, "WP_GUARDS_RULE_LEVELS": h,
  "META_EXCLUDE": "tests, docs/api\n " + h + " ,,"}))' "$hostile")"
mkdir -p "$work/hostile/plugin"
rc="$(run_case hostile)"
[[ "$rc" == 0 ]] || { bad "hostile case exited $rc"; sed 's/^/    /' "$work/hostile/log"; }
[[ -e "$work/ran" ]] && bad "a command inside an input ran"
expected="--dir
.
--exclude
.ci-helpers-scripts
--exclude
.ci-helpers-publication
--slug
$hostile
--main-file
main.php
--exclude
tests
--exclude
docs/api
--exclude
$hostile
--level
$hostile
--json
$(cd "$work/hostile" && pwd -P)/out/meta-check.json"
[[ "$(cat "$work/hostile/args" 2>/dev/null)" == "$expected" ]] || { bad "hostile case arguments differ:"; diff <(echo "$expected") "$work/hostile/args" || true; }
[[ "$(cat "$work/hostile/args.rules" 2>/dev/null)" == "$hostile" ]] || bad "meta_rule_levels did not reach WP_GUARDS_RULE_LEVELS as text"
[[ "$(cat "$work/hostile/args.cwd" 2>/dev/null)" == "$(cd "$work/hostile/plugin" && pwd -P)" ]] \
  || bad "the script did not run from the plugin's directory, where its .wp-guards.yml is"
[[ -d "$work/hostile/out" ]] || bad "out_dir was not created"

# 5. defaults: slug from plugin_slug, no --main-file for a bare slug, no
#    --level, an absolute out_dir kept. The step leaves the report file to
#    the script, which refuses a symlink: it neither writes nor removes it.
render plain "Plugin meta-check" "$(python3 -c 'import json,sys; print(json.dumps({
  "META_PLUGIN_SRC": ".", "META_PLUGIN_SLUG": "my-plugin", "META_OUT_DIR": sys.argv[1]}))' "$work/abs-out")"
mkdir -p "$work/abs-target"; echo kept > "$work/abs-target/meta-check.json"
ln -s "$work/abs-target" "$work/abs-out"
rc="$(run_case plain)"
[[ "$rc" == 0 ]] || bad "plain case exited $rc"
[[ "$(after plain --slug)" == "my-plugin" ]] || bad "slug from plugin_slug: '$(after plain --slug)'"
[[ "$(after plain --main-file)" == "<absent>" ]] || bad "a bare slug should pass no --main-file"
[[ "$(after plain --level)" == "<absent>" ]] || bad "an empty meta_level should pass no --level"
[[ "$(after plain --json)" == "$work/abs-out/meta-check.json" ]] || bad "absolute out_dir: --json '$(after plain --json)'"
[[ "$(cat "$work/abs-target/meta-check.json" 2>/dev/null)" == "kept" ]] || bad "the step itself removed or wrote a file through a symlinked out_dir"
[[ "$(cat "$work/plain/args.rules")" == "" ]] || bad "an empty meta_rule_levels should leave WP_GUARDS_RULE_LEVELS empty"

# 6. "dir/file.php" gives slug and main file; a deeper path or a file that is
#    not .php leaves the main file to the script.
for pair in "my-plugin/my-plugin.php:my-plugin:my-plugin.php" "my-plugin/src/main.php:my-plugin:<absent>" "my-plugin/readme:my-plugin:<absent>"; do
  IFS=: read -r in_slug want_slug want_main <<< "$pair"
  render slug "Plugin meta-check" "$(python3 -c 'import json,sys; print(json.dumps({
    "META_PLUGIN_SRC": ".", "META_PLUGIN_SLUG": sys.argv[1], "META_OUT_DIR": "out"}))' "$in_slug")"
  rc="$(run_case slug)"
  [[ "$rc" == 0 && "$(after slug --slug)" == "$want_slug" && "$(after slug --main-file)" == "$want_main" ]] \
    || bad "plugin_slug '$in_slug': slug '$(after slug --slug)', main file '$(after slug --main-file)' (exit $rc)"
done

# 7. the script's exit code is the step's: 1 for a failed error rule, 2 for
#    bad input.
for want in 1 2; do
  render failing "Plugin meta-check" '{"META_PLUGIN_SRC": ".", "META_PLUGIN_SLUG": "p", "META_OUT_DIR": "out"}'
  rc="$(STUB_RC=$want run_case failing)"
  [[ "$rc" == "$want" ]] || bad "ci_wp_plugin_meta_check.sh exiting $want gave a step exit of $rc"
done

# 8. a plugin_src that does not exist fails the step before the script runs.
render nosrc "Plugin meta-check" '{"META_PLUGIN_SRC": "no-such-dir", "META_PLUGIN_SLUG": "p", "META_OUT_DIR": "out"}'
rc="$(run_case nosrc)"
[[ "$rc" != 0 && ! -e "$work/nosrc/args" ]] || bad "a missing plugin_src did not stop the step (exit $rc)"

# 9. wiring: opt-in by the one value, the new inputs default to empty, the
#    step sits after Plugin Check and runs when that failed, and the script is
#    the one in the script-helpers checkout.
python3 - "$root" <<'PY' || fail=1
import sys, yaml
root = sys.argv[1]
d = yaml.safe_load(open(f"{root}/.github/workflows/wp-plugin-check.yml"))
ins = d[True]["workflow_call"]["inputs"]
errs = []
for name in ("meta_check_script", "meta_level", "meta_rule_levels", "meta_exclude"):
    if ins.get(name) != {"type": "string", "default": ""}:
        errs.append(f"{name} must be a string defaulting to empty")
steps = d["jobs"]["check"]["steps"]
names = [s.get("name") for s in steps]
m = next((s for s in steps if s.get("name") == "Plugin meta-check"), None)
if m is None:
    errs.append("no 'Plugin meta-check' step")
else:
    if m.get("if") != "${{ !cancelled() && inputs.meta_check_script == 'default' }}":
        errs.append("the meta-check step must run only for meta_check_script == 'default', and also after a failed Plugin Check")
    env = m["env"]
    if env.get("HELPER") != "${{ runner.temp }}/script-helpers/scripts/ci_wp_plugin_meta_check.sh":
        errs.append("the script must come from the script-helpers checkout in runner.temp")
    want = {"META_PLUGIN_SRC": "plugin_src", "META_PLUGIN_SLUG": "plugin_slug", "META_PLUGIN_DIR": "plugin_dir",
            "META_OUT_DIR": "out_dir", "META_LEVEL": "meta_level", "WP_GUARDS_RULE_LEVELS": "meta_rule_levels",
            "META_EXCLUDE": "meta_exclude"}
    for key, inp in want.items():
        if env.get(key) != "${{ inputs.%s }}" % inp:
            errs.append(f"{key} must be inputs.{inp}")
    if m.get("continue-on-error"):
        errs.append("the meta-check step must not be continue-on-error")
    if not names.index("WordPress plugin check") < names.index("Plugin meta-check") < names.index("Check publication files"):
        errs.append("the meta-check step must sit after Plugin Check and before the upload")
# The report of every leg is uploaded: with more than one leg each needs its
# own artifact name, and the publication check must see the name that is used.
name = "${{ inputs.artifact_name }}${{ strategy.job-total > 1 && format('-{0}', matrix.combo.label) || '' }}"
up = next(s for s in steps if s.get("name") == "Upload artifacts")
pc = next(s for s in steps if s.get("id") == "ci_publication_check_1")
if up["with"].get("name") != name:
    errs.append("the artifact name must carry the leg when there is more than one")
if pc["with"].get("metadata", "").strip() != f"name: {name}":
    errs.append("the publication check must be given the artifact name the upload uses")
co = next(s for s in steps if s.get("name") == "Checkout script-helpers")
if "if" in co:
    errs.append("the script-helpers checkout must be unconditional")
for e in errs:
    print("FAIL", e)
sys.exit(1 if errs else 0)
PY

[[ "$fail" == 0 ]] || exit 1
echo "ok: wp-plugin-check default meta-check step and its wiring"
