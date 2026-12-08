#!/usr/bin/env bash
# SCRIPT: wp_block_asset_deps_test.sh
# DESCRIPTION: The `check_block_asset_deps` wiring of wp-plugin-check.yml,
#              against stub scripts and a stub docker. With it on, the
#              plugin-check step must leave the stack up and report its exit
#              code. The "Block asset dependencies" step must name the plugin
#              directory, hand ci_wp_block_asset_deps.sh a wp command that
#              runs `docker compose run` from the workspace with every input
#              as text, refuse a name that is an option, run from the
#              plugin's directory, and fail when the script fails. "Stop the
#              WordPress stack" must take that stack down. The real script on
#              real WordPress: tests/wp_block_asset_deps_verdicts.sh.
# USAGE: bash tests/wp_block_asset_deps_test.sh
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
# $work/<case>/{env.sh,run.sh} into a new, empty $work/<case>, so nothing of
# an earlier case of that name is read. A key missing from the json is empty;
# the script paths point at the stubs.
render() {
  python3 - "$root" "$work/$1" "$work/rt" "$2" "$3" <<'PY'
import json, os, shlex, shutil, sys, yaml
root, out, rt, name, values = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], json.loads(sys.argv[5])
shutil.rmtree(out, ignore_errors=True)
os.makedirs(out)
d = yaml.safe_load(open(f"{root}/.github/workflows/wp-plugin-check.yml"))
step = next((s for s in d["jobs"]["check"]["steps"] if s.get("name") == name), None)
assert step is not None, f"wp-plugin-check.yml has no '{name}' step"
assert "${{" not in step["run"], f"an expression is spliced into the run script of '{name}'"
scripts = {"HELPER": "ci_wp_block_asset_deps.sh", "WPC_SCRIPT": "ci_wp_plugin_check.sh"}
with open(f"{out}/env.sh", "w") as f:
    for key in step["env"]:
        val = f"{rt}/script-helpers/scripts/{scripts[key]}" if key in scripts else values.get(key, "")
        f.write(f"export {key}={shlex.quote(val)}\n")
open(f"{out}/run.sh", "w").write(step["run"])
PY
}
json() { python3 -c 'import json,sys; a=sys.argv[1:]; print(json.dumps(dict(zip(a[::2], a[1::2]))))' "$@"; }

mkdir -p "$work/rt/script-helpers/scripts" "$work/bin"
cat > "$work/rt/script-helpers/scripts/ci_wp_plugin_check.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$STUB_ARGS"
exit "${STUB_RC:-0}"
EOF
# The stand-in for ci_wp_block_asset_deps.sh: records what it was given, then
# calls the wp command once from another directory, as the script does.
cat > "$work/rt/script-helpers/scripts/ci_wp_block_asset_deps.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$STUB_ARGS"
pwd -P > "$STUB_ARGS.cwd"
printf '%s' "${WP_GUARDS_RULE_LEVELS-unset}" > "$STUB_ARGS.rules"
wp=""
while [[ $# -gt 0 ]]; do [[ "$1" == --wp ]] && wp="$2"; shift; done
printf '%s' "$wp" > "$STUB_ARGS.wp"
( cd / && "$wp" --path=/var/www/html eval-file - my-plugin ) > "$STUB_ARGS.wpout" 2>&1 || echo "wp exit $?" >> "$STUB_ARGS.wpout"
exit "${STUB_RC:-0}"
EOF
cat > "$work/bin/docker" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$STUB_ARGS.docker"
pwd -P > "$STUB_ARGS.docker.cwd"
printf '%s' "${STUB_SRC_ENV:+$(printenv "$STUB_SRC_ENV")}" > "$STUB_ARGS.docker.src"
exit "${STUB_DOCKER_RC:-0}"
EOF
chmod +x "$work/rt/script-helpers/scripts/"*.sh "$work/bin/docker"

# run_case <case>: runs the rendered step in $work/<case>, the stand-in for
# the workspace, with the stub docker first on PATH; prints its exit code.
run_case() {
  local c="$work/$1"
  ( cd "$c" && STUB_ARGS="$c/args" RUNNER_TEMP="$work/rt" GITHUB_OUTPUT="$c/output" PATH="$work/bin:$PATH" \
      bash -c 'source ./env.sh; bash ./run.sh' >"$c/log" 2>&1 ) && echo 0 || echo $?
}
# after <case> <flag>: the argument that follows the flag, "<absent>" if the
# flag was not passed.
after() { awk -v f="$2" 'found { print; done = 1; exit } $0 == f { found = 1 } END { if (!done) print (found ? "" : "<absent>") }' "$work/$1/args"; }

# ------------------------------------------------- the plugin-check step
# 1. With the block check on, the script leaves the stack up whatever
#    `cleanup` says; off, `cleanup` passes through.
for trio in "true:true:false" "true:false:false" "false:true:true" "false:false:false" ":true:true"; do
  IFS=: read -r on cleanup want <<< "$trio"
  render pc "WordPress plugin check" "$(json WPC_CHECK_BLOCK_ASSET_DEPS "$on" WPC_CLEANUP "$cleanup" WPC_ADMIN_PASSWORD x)"
  rc="$(run_case pc)"
  [[ "$rc" == 0 && "$(after pc --cleanup)" == "$want" ]] \
    || bad "check_block_asset_deps='$on', cleanup=$cleanup: --cleanup '$(after pc --cleanup)', expected $want (exit $rc)"
done

# 2. The script's exit code is the step's, and is reported as the output rc.
for want in 0 1 4 5; do
  render pc "WordPress plugin check" "$(json WPC_ADMIN_PASSWORD x)"
  rc="$(STUB_RC=$want run_case pc)"
  [[ "$rc" == "$want" && "$(cat "$work/pc/output" 2>/dev/null)" == "rc=$want" ]] \
    || bad "ci_wp_plugin_check.sh exiting $want: step exit $rc, outputs '$(cat "$work/pc/output" 2>/dev/null)'"
done

# ------------------------------------------- the block asset dependencies step
# block <case> [KEY value ...]: the step with working defaults, then the pairs.
block() {
  local c="$1"; shift
  render "$c" "Block asset dependencies" "$(json BLOCK_COMPOSE_FILE compose.yml BLOCK_PLUGIN_SRC plugin \
    BLOCK_PLUGIN_SRC_ENV WP_CHECK_PLUGIN_SRC BLOCK_PLUGIN_SLUG my-plugin/my-plugin.php BLOCK_WPCLI_SERVICE wpcli \
    BLOCK_HOST_PORT 8080 BLOCK_ALLOW_NO_BLOCKS false "$@")"
  mkdir -p "$work/$c/plugin"
}

# 3. Defaults: the plugin directory from "dir/file.php", the WordPress root of
#    the wpcli container, the site URL of the stack, no level, and nothing
#    from the meta-check's levels.
block plain
rc="$(STUB_SRC_ENV=WP_CHECK_PLUGIN_SRC run_case plain)"
[[ "$rc" == 0 ]] || { bad "plain case exited $rc"; sed 's/^/    /' "$work/plain/log"; }
wp="$(cat "$work/plain/args.wp" 2>/dev/null)"
expected="--plugin
my-plugin
--wp
$wp
--path
/var/www/html
--url
http://localhost:8080"
[[ "$(cat "$work/plain/args" 2>/dev/null)" == "$expected" ]] || { bad "plain case arguments differ:"; diff <(echo "$expected") "$work/plain/args" || true; }
[[ "$wp" == "$work"/rt/wp-block-deps.*/wp ]] || bad "the wp command is not a file of its own directory in runner.temp: '$wp'"
[[ ! -e "$wp" && ! -e "$(dirname "$wp")" ]] || bad "the wp wrapper is left behind after the step"
[[ "$(cat "$work/plain/args.cwd")" == "$(cd "$work/plain/plugin" && pwd -P)" ]] \
  || bad "the script did not run from the plugin's directory, where its .wp-guards.yml is"
[[ "$(cat "$work/plain/args.rules")" == "unset" ]] || bad "WP_GUARDS_RULE_LEVELS reaches the block check"
# The wp command: docker compose run in the wpcli service, from the workspace,
# as ci_wp_plugin_check.sh runs compose, with the plugin source in the
# variable the compose file mounts. From / with an empty wp-cli config, no
# TTY, and the script's own arguments last.
expected="compose
-f
compose.yml
run
--rm
-T
-w
/
-e
WP_CLI_CONFIG_PATH=/dev/null
wpcli
wp
--path=/var/www/html
eval-file
-
my-plugin"
[[ "$(cat "$work/plain/args.docker" 2>/dev/null)" == "$expected" ]] || { bad "the wp command's docker arguments differ:"; diff <(echo "$expected") "$work/plain/args.docker" || true; cat "$work/plain/args.wpout"; }
[[ "$(cat "$work/plain/args.docker.cwd" 2>/dev/null)" == "$(cd "$work/plain" && pwd -P)" ]] || bad "docker compose did not run from the workspace"
[[ "$(cat "$work/plain/args.docker.src" 2>/dev/null)" == "$(cd "$work/plain/plugin" && pwd -P)" ]] \
  || bad "the plugin source is not exported in the compose file's variable"

# 4. Hostile text in every input that reaches docker: it stays one argument.
block hostile BLOCK_COMPOSE_FILE "$hostile" BLOCK_WPCLI_SERVICE "$hostile" BLOCK_PLUGIN_SRC_ENV PLUGIN_SRC
rc="$(STUB_SRC_ENV=PLUGIN_SRC run_case hostile)"
[[ "$rc" == 0 ]] || { bad "hostile case exited $rc"; sed 's/^/    /' "$work/hostile/log"; }
[[ -e "$work/ran" ]] && bad "a command inside an input ran"
[[ "$(sed -n '3p' "$work/hostile/args.docker")" == "$hostile" && "$(sed -n '11p' "$work/hostile/args.docker")" == "$hostile" ]] \
  || bad "compose_file and wpcli_service did not reach docker as text"
[[ "$(cat "$work/hostile/args.docker.src")" == "$(cd "$work/hostile/plugin" && pwd -P)" ]] || bad "plugin_src_env PLUGIN_SRC is not exported"

# 5. The plugin directory, as the stack step mounts it and the meta-check
#    names it; the level and the no-blocks switch.
for trio in "my-plugin/my-plugin.php::my-plugin" "my-plugin::my-plugin" "hello.php::hello.php" \
            "other/main.php:mounted-here:mounted-here" "my-plugin/src/main.php::my-plugin"; do
  IFS=: read -r in_slug in_dir want <<< "$trio"
  block slug BLOCK_PLUGIN_SLUG "$in_slug" BLOCK_PLUGIN_DIR "$in_dir"
  rc="$(run_case slug)"
  [[ "$rc" == 0 && "$(after slug --plugin)" == "$want" ]] \
    || bad "plugin_slug '$in_slug', plugin_dir '$in_dir': --plugin '$(after slug --plugin)', expected $want (exit $rc)"
done
for level in error warn off; do
  block level BLOCK_LEVEL "$level" BLOCK_ALLOW_NO_BLOCKS true BLOCK_HOST_PORT 9090
  rc="$(run_case level)"
  [[ "$rc" == 0 && "$(after level --rule-level)" == "block.asset-deps=$level" && "$(after level --url)" == "http://localhost:9090" ]] \
    || bad "block_asset_deps_level=$level: --rule-level '$(after level --rule-level)', --url '$(after level --url)' (exit $rc)"
  grep -qxF -- --allow-no-blocks "$work/level/args" || bad "block_allow_no_blocks=true passed no --allow-no-blocks"
done
[[ "$(after plain --rule-level)" == "<absent>" ]] || bad "an empty block_asset_deps_level should pass no --rule-level"
if grep -qxF -- --allow-no-blocks "$work/plain/args"; then bad "block_allow_no_blocks=false passed --allow-no-blocks"; fi

# 6. Refused before the script runs. The script exits 0 for -h or --help in
#    any position, so a name that is an option would read as a pass.
refused() {
  local label="$1"; shift
  block refused "$@"
  rc="$(run_case refused)"
  [[ "$rc" == 2 && ! -e "$work/refused/args" ]] || bad "$label: exit $rc, expected 2 and no run of the script"
}
for name in -h --help -x "a b" "a/b" "" "$hostile"; do
  refused "plugin_dir '$name'" BLOCK_PLUGIN_SLUG "" BLOCK_PLUGIN_DIR "$name"
done
refused "plugin_slug '--help'" BLOCK_PLUGIN_SLUG --help
refused "plugin_slug '-h/x.php'" BLOCK_PLUGIN_SLUG -h/x.php
for level in loud -h "error " "$hostile"; do refused "block_asset_deps_level '$level'" BLOCK_LEVEL "$level"; done
for port in "" 0 080 123456 "80 -h" "$hostile"; do refused "host_port '$port'" BLOCK_HOST_PORT "$port"; done
for name in "" lower "A B" "$hostile"; do refused "plugin_src_env '$name'" BLOCK_PLUGIN_SRC_ENV "$name"; done
[[ -e "$work/ran" ]] && bad "a command inside a refused input ran"

# 7. The script's exit code is the step's: 1 for the failed rule, 3 when the
#    check could not run. A plugin_src that does not exist stops the step.
for want in 1 3; do
  block failing
  rc="$(STUB_RC=$want run_case failing)"
  [[ "$rc" == "$want" ]] || bad "ci_wp_block_asset_deps.sh exiting $want gave a step exit of $rc"
done
block nosrc BLOCK_PLUGIN_SRC no-such-dir
rc="$(run_case nosrc)"
[[ "$rc" != 0 && ! -e "$work/nosrc/args" ]] || bad "a missing plugin_src did not stop the step (exit $rc)"
render nohelper "Block asset dependencies" '{}'
rc="$(cd "$work/nohelper" && bash -c 'source ./env.sh; HELPER=/no/such/script bash ./run.sh' >log 2>&1 && echo 0 || echo $?)"
[[ "$rc" == 1 ]] && grep -q "is not in the script-helpers checkout" "$work/nohelper/log" || bad "a missing script: exit $rc, expected 1 and a message"

# ------------------------------------------------------ the stop step
# 8. `down -v --remove-orphans` on the stack's compose file, with the plugin
#    source variable set: compose refuses a file whose mount source is empty.
stop() {
  local c="$1"; shift
  render "$c" "Stop the WordPress stack" "$(json STACK_COMPOSE_FILE compose.yml STACK_PLUGIN_SRC plugin \
    STACK_PLUGIN_SRC_ENV WP_CHECK_PLUGIN_SRC "$@")"
  mkdir -p "$work/$c/plugin"; : > "$work/$c/compose.yml"
}
stop down
rc="$(STUB_SRC_ENV=WP_CHECK_PLUGIN_SRC run_case down)"
expected="compose
-f
compose.yml
down
-v
--remove-orphans"
[[ "$rc" == 0 && "$(cat "$work/down/args.docker" 2>/dev/null)" == "$expected" ]] || { bad "stop step: exit $rc, docker arguments:"; cat "$work/down/args.docker" 2>/dev/null || true; }
[[ "$(cat "$work/down/args.docker.src" 2>/dev/null)" == "$(cd "$work/down/plugin" && pwd -P)" ]] || bad "stop step: the plugin source variable is not set for compose"
# A failed down is a warning: the leg's verdict is the checks'.
stop down-fails
rc="$(STUB_DOCKER_RC=1 run_case down-fails)"
[[ "$rc" == 0 ]] && grep -q '^::warning::docker compose down failed' "$work/down-fails/log" || bad "stop step: a failed down gave exit $rc and no warning"
# No compose file (the stack step failed): nothing to stop, docker is not run.
stop no-file; rm "$work/no-file/compose.yml"
rc="$(run_case no-file)"
[[ "$rc" == 0 && ! -e "$work/no-file/args.docker" ]] || bad "stop step without a compose file: exit $rc, or docker ran"
# Hostile text and a plugin source that is gone still stop the stack.
stop down-hostile STACK_PLUGIN_SRC "$hostile" STACK_PLUGIN_SRC_ENV "$hostile" STACK_COMPOSE_FILE "$hostile"
# The text holds slashes: as a path it is a file some directories down.
mkdir -p "$(dirname "$work/down-hostile/$hostile")"; : > "$work/down-hostile/$hostile"
rc="$(run_case down-hostile)"
[[ "$rc" == 0 && "$(sed -n '3p' "$work/down-hostile/args.docker" 2>/dev/null)" == "$hostile" ]] || bad "stop step with hostile inputs: exit $rc"
[[ -e "$work/ran" ]] && bad "a command inside a stop-step input ran"

# 9. Wiring: opt-in, the inputs and their defaults, the order of the steps,
#    when each runs, and the script from the script-helpers checkout.
python3 - "$root" <<'PY' || fail=1
import sys, yaml
root = sys.argv[1]
d = yaml.safe_load(open(f"{root}/.github/workflows/wp-plugin-check.yml"))
ins = d[True]["workflow_call"]["inputs"]
errs = []
for name, want in (("check_block_asset_deps", {"type": "boolean", "default": False}),
                   ("block_asset_deps_level", {"type": "string", "default": ""}),
                   ("block_allow_no_blocks", {"type": "boolean", "default": False})):
    if ins.get(name) != want:
        errs.append(f"{name} must be {want}")
steps = d["jobs"]["check"]["steps"]
names = [s.get("name") for s in steps]
by = {s.get("name"): s for s in steps}
pc, b, stop = by.get("WordPress plugin check"), by.get("Block asset dependencies"), by.get("Stop the WordPress stack")
if b is None or stop is None:
    errs.append("no 'Block asset dependencies' or 'Stop the WordPress stack' step")
else:
    if pc.get("id") != "plugin_check":
        errs.append("the plugin-check step must have the id the block step reads")
    if pc["env"].get("WPC_CHECK_BLOCK_ASSET_DEPS") != "${{ inputs.check_block_asset_deps }}":
        errs.append("WPC_CHECK_BLOCK_ASSET_DEPS must be inputs.check_block_asset_deps")
    # After Plugin Check reported (0, 4, 5), also when it found errors; never
    # after a setup failure, and never when cancelled.
    if b.get("if") != "${{ !cancelled() && inputs.check_block_asset_deps && contains(fromJSON('[\"0\",\"4\",\"5\"]'), steps.plugin_check.outputs.rc) }}":
        errs.append("the block step must run only with check_block_asset_deps, after Plugin Check exited 0, 4 or 5")
    if stop.get("if") != "${{ always() && inputs.check_block_asset_deps && inputs.cleanup }}":
        errs.append("the stop step must always run when the block check is on and cleanup is true")
    if b.get("continue-on-error") or stop.get("continue-on-error"):
        errs.append("neither step may be continue-on-error")
    env = b["env"]
    if env.get("HELPER") != "${{ runner.temp }}/script-helpers/scripts/ci_wp_block_asset_deps.sh":
        errs.append("the script must come from the script-helpers checkout in runner.temp")
    compose = "${{ steps.stack.outputs.compose_file || inputs.compose_file }}"
    src_env = "${{ steps.stack.outputs.compose_file && 'WP_CHECK_PLUGIN_SRC' || inputs.plugin_src_env }}"
    want = {"BLOCK_COMPOSE_FILE": compose, "BLOCK_PLUGIN_SRC_ENV": src_env,
            "BLOCK_PLUGIN_SRC": "${{ inputs.plugin_src }}", "BLOCK_PLUGIN_SLUG": "${{ inputs.plugin_slug }}",
            "BLOCK_PLUGIN_DIR": "${{ inputs.plugin_dir }}", "BLOCK_WPCLI_SERVICE": "${{ inputs.wpcli_service }}",
            "BLOCK_HOST_PORT": "${{ inputs.host_port }}", "BLOCK_LEVEL": "${{ inputs.block_asset_deps_level }}",
            "BLOCK_ALLOW_NO_BLOCKS": "${{ inputs.block_allow_no_blocks }}", "WP_CHECK_PORT": "${{ inputs.host_port }}"}
    for key, expr in want.items():
        if env.get(key) != expr:
            errs.append(f"block step: {key} must be {expr}")
    # The same stack the plugin-check step started.
    if pc["env"].get("WPC_COMPOSE_FILE") != compose or pc["env"].get("WPC_PLUGIN_SRC_ENV") != src_env:
        errs.append("the plugin-check step no longer uses the compose file and variable the block step assumes")
    want = {"STACK_COMPOSE_FILE": compose, "STACK_PLUGIN_SRC_ENV": src_env,
            "STACK_PLUGIN_SRC": "${{ inputs.plugin_src }}", "WP_CHECK_PORT": "${{ inputs.host_port }}"}
    for key, expr in want.items():
        if stop["env"].get(key) != expr:
            errs.append(f"stop step: {key} must be {expr}")
    order = ["WordPress plugin check", "Plugin meta-check", "Block asset dependencies",
             "Block asset dependencies were checked", "Stop the WordPress stack", "Check publication files"]
    if [n for n in names if n in order] != order:
        errs.append("the block step must sit after Plugin Check and the meta-check, its guard and the stop step after it, all before the upload")
    # A leg where everything passed and the block step was skipped must fail:
    # a skipped step is green.
    guard = by.get("Block asset dependencies were checked")
    if b.get("id") != "block_deps" or guard is None:
        errs.append("no guard step for a block check that was skipped")
    else:
        if guard.get("if") != "${{ success() && inputs.check_block_asset_deps && steps.block_deps.conclusion != 'success' }}":
            errs.append("the guard must run when every step passed, the check is on and the block step did not succeed")
        if "exit 1" not in guard["run"] or "${{" in guard["run"] or guard.get("continue-on-error"):
            errs.append("the guard must fail the leg")
co = by["Checkout script-helpers"]
if "if" in co:
    errs.append("the script-helpers checkout must be unconditional")
# The three steps that name the plugin's directory derive it one way.
for step, var in (("Generate the WordPress stack", "PLUGIN"), ("Plugin meta-check", "META_PLUGIN"),
                  ("Block asset dependencies", "BLOCK_PLUGIN")):
    if "${%s_DIR:-${%s_SLUG%%%%/*}}" % (var, var) not in by[step]["run"]:
        errs.append(f"'{step}' no longer takes the plugin directory from plugin_dir, else the first segment of plugin_slug")
# The self-test leg that must pass runs the WordPress of the vendored pin,
# the one tests/wp_block_asset_deps_verdicts.sh passes on.
import re
pins = open(f"{root}/vendor/script-helpers/lib/ci_defaults.sh").read()
m = re.search(r'CI_DEFAULT_WP_TEST_IMAGE="\$\{CI_DEFAULT_WP_TEST_IMAGE:-wordpress:([0-9.]+)-php([0-9.]+)-apache\}"', pins)
st = yaml.safe_load(open(f"{root}/.github/workflows/self-test-web.yml"))
leg = st["jobs"].get("wp-check-block-asset-deps-pass-where-the-handle-exists", {})
if m is None:
    errs.append("vendor/script-helpers/lib/ci_defaults.sh has no CI_DEFAULT_WP_TEST_IMAGE of the form wordpress:<wp>-php<php>-apache")
else:
    import json
    w = leg.get("with", {})
    if {"wp": m.group(1), "php": m.group(2)} not in json.loads(w.get("versions", "[]")) or w.get("check_block_asset_deps") is not True:
        errs.append(f"the self-test leg must run WordPress {m.group(1)} with PHP {m.group(2)}, the vendored CI_DEFAULT_WP_TEST_IMAGE, with check_block_asset_deps on")
    if "wp-check-block-asset-deps-pass-where-the-handle-exists" not in st["jobs"]["assert-ran"]["needs"] \
            or "wp-check-block-asset-deps-real-verdicts" not in st["jobs"]["assert-ran"]["needs"]:
        errs.append("assert-ran must need both block asset legs")
for e in errs:
    print("FAIL", e)
sys.exit(1 if errs else 0)
PY

[[ "$fail" == 0 ]] || exit 1
echo "ok: wp-plugin-check block asset dependencies step and its wiring"
