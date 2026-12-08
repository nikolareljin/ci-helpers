#!/usr/bin/env bash
# SCRIPT: wp_block_asset_deps_verdicts.sh
# DESCRIPTION: Runs the steps of wp-plugin-check.yml that
#              `check_block_asset_deps: true` turns on, as the workflow orders
#              them, with the vendored script-helpers on real WordPress: the
#              generated stack, Plugin Check, "Block asset dependencies" and
#              "Stop the WordPress stack". The images are the floor and the
#              later WordPress pinned in vendor/script-helpers/lib/ci_defaults.sh
#              (CI_DEFAULT_WP_TEST_FLOOR_IMAGE, CI_DEFAULT_WP_TEST_IMAGE).
#              tests/fixtures/wp-block-deps, a block whose editor script
#              depends on react-jsx-runtime, must fail on the floor, naming
#              the block, the handle and the dependency, and pass on the
#              later one. On the floor it also covers the levels, a
#              .wp-guards.yml, bad input, the fallback handle the docs give as
#              the remedy, and a plugin with no block type.
#              A job failing on purpose cannot be expressed with `uses:`, so
#              this is the failing direction of the self-test.
# USAGE: bash tests/wp_block_asset_deps_verdicts.sh
# NEEDS: docker with compose, python3 with PyYAML, and the network: Plugin
#        Check is installed from wordpress.org.
# ENVIRONMENT:
#   WP_BLOCK_DEPS_PORT_FLOOR   Host port of the floor stack (default: 18765).
#   WP_BLOCK_DEPS_PORT_LATER   Host port of the later stack (default: 18766).
# ----------------------------------------------------
set -uo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
lib="$root/vendor/script-helpers"
work="$(mktemp -d)"
fail=0
bad() { echo "FAIL $*"; fail=1; }
composes=()

# Every stack this run started is taken down, also when a case stopped early.
finish() {
  local f
  for f in ${composes[@]+"${composes[@]}"}; do
    [[ -f "$f" ]] || continue
    WP_CHECK_PLUGIN_SRC="$work" docker compose -f "$f" down -v --remove-orphans >/dev/null 2>&1
  done
  rm -rf "$work" 2>/dev/null
}
trap finish EXIT

for tool in docker python3; do
  command -v "$tool" >/dev/null || { echo "FAIL $tool is not installed" >&2; exit 1; }
done
docker compose version >/dev/null 2>&1 || { echo "FAIL docker compose is not available" >&2; exit 1; }

# The two WordPress versions, from the vendored pins: "wordpress:<wp>-php<php>-apache".
# shellcheck source=/dev/null
source "$lib/lib/ci_defaults.sh"
image_re='^wordpress:([0-9][0-9.]*)-php([0-9][0-9.]*)-apache$'
[[ "$CI_DEFAULT_WP_TEST_FLOOR_IMAGE" =~ $image_re ]] \
  || { echo "FAIL CI_DEFAULT_WP_TEST_FLOOR_IMAGE is not wordpress:<wp>-php<php>-apache: $CI_DEFAULT_WP_TEST_FLOOR_IMAGE" >&2; exit 1; }
floor_wp="${BASH_REMATCH[1]}"; floor_php="${BASH_REMATCH[2]}"
[[ "$CI_DEFAULT_WP_TEST_IMAGE" =~ $image_re ]] \
  || { echo "FAIL CI_DEFAULT_WP_TEST_IMAGE is not wordpress:<wp>-php<php>-apache: $CI_DEFAULT_WP_TEST_IMAGE" >&2; exit 1; }
later_wp="${BASH_REMATCH[1]}"; later_php="${BASH_REMATCH[2]}"
port_floor="${WP_BLOCK_DEPS_PORT_FLOOR:-18765}"
port_later="${WP_BLOCK_DEPS_PORT_LATER:-18766}"

# render <step name> <out file> [NAME=value ...]: the step's run script in
# <out file>.sh and its environment in <out file>.env, one NAME=value per
# line. `${{ inputs.x }}` is the input's default unless input.x=value is
# given; `${{ runner.temp }}` is $RT. Any other expression must be given here
# as NAME=value, so a step that gains one fails until the test says what it is.
render() {
  python3 - "$root" "$RT" "$@" <<'PY'
import re, sys, yaml
root, rt, name, out, *pairs = sys.argv[1:]
given = dict(p.split("=", 1) for p in pairs)
d = yaml.safe_load(open(f"{root}/.github/workflows/wp-plugin-check.yml"))
inputs = d[True]["workflow_call"]["inputs"]
step = next((s for s in d["jobs"]["check"]["steps"] if s.get("name") == name), None)
assert step is not None, f"wp-plugin-check.yml has no '{name}' step"
assert "${{" not in step["run"], f"an expression is spliced into the run script of '{name}'"

def text(v):
    return {True: "true", False: "false"}.get(v, v) if isinstance(v, bool) else str(v)

lines = []
for key, expr in step["env"].items():
    expr = str(expr)
    m = re.fullmatch(r"\$\{\{\s*inputs\.(\w+)\s*\}\}", expr)
    if key in given:
        val = given[key]
    elif m:
        val = given.get(f"input.{m.group(1)}", text(inputs[m.group(1)].get("default", "")))
    elif re.match(r"\$\{\{\s*runner\.temp\s*\}\}[^$]*$", expr):
        val = re.sub(r"\$\{\{\s*runner\.temp\s*\}\}", rt, expr)
    else:
        raise SystemExit(f"FAIL {name}: {key} is '{expr}'; the test must give its value")
    assert "\n" not in val, key
    lines.append(f"{key}={val}")
open(out + ".env", "w").write("\n".join(lines) + "\n")
open(out + ".sh", "w").write(step["run"])
PY
}

# step <log name> <step name> [NAME=value ...]: renders and runs the step in
# $WS, the stand-in for the workspace. CI and GITHUB_ACTIONS are set, so the
# messages are the annotations a workflow run prints. Log in
# $work/<log name>.log, exit code in $rc, outputs in $work/<log name>.out.
step() {
  local log="$1" name="$2" line; shift 2
  local -a envs=()
  rc=0
  render "$name" "$work/$log" "$@" || { rc=99; echo "render failed" > "$work/$log.log"; return 0; }
  while IFS= read -r line; do envs+=("$line"); done < "$work/$log.env"
  : > "$work/$log.out"
  ( cd "$WS" && env "${envs[@]}" "RUNNER_TEMP=$RT" "GITHUB_OUTPUT=$work/$log.out" \
      "GITHUB_WORKSPACE=$WS" CI=true GITHUB_ACTIONS=true bash "$work/$log.sh" ) >"$work/$log.log" 2>&1 || rc=$?
}

# show <log name>: the log, indented, with "::" broken so that a failing test
# in a workflow run does not replay the annotations as its own.
show() { sed -e 's/^/    /' -e 's/::/: :/g' "$work/$1.log" | tail -n 60; }

# expect <log name> <exit> <label> [<text the log must hold> ...]
expect() {
  local log="$1" want="$2" label="$3" text; shift 3
  if [[ "$rc" != "$want" ]]; then
    bad "$label: exit $rc, expected $want"; show "$log"; return 0
  fi
  for text in "$@"; do
    if ! grep -qF -- "$text" "$work/$log.log"; then
      bad "$label: the log does not say: $text"; show "$log"; return 0
    fi
  done
  echo "ok   $label: exit $rc"
}
# lacks <log name> <label> <text>
lacks() { if grep -qF -- "$3" "$work/$1.log"; then bad "$2: the log says: $3"; show "$1"; fi; }

# One workspace per stack, with a copy of the fixture as its plugin/, and one
# stand-in for runner.temp. The compose project is named after the directory
# of the compose file, which the stack step writes there.
for c in floor later; do
  mkdir -p "$work/$c/ws" "$work/wpbd$$$c"
  cp -R "$root/tests/fixtures/wp-block-deps" "$work/$c/ws/plugin"
  ln -s "$lib" "$work/wpbd$$$c/script-helpers"
done

# stack <case> <wp> <php> <port>: the generated stack for that WordPress, and
# Plugin Check on it with the block check on. Sets WS, RT, COMPOSE and the
# three env lists the later steps take. Returns 1 when the stack is not there
# to check.
stack() {
  local c="$1" wp="$2" php="$3" port="$4"
  WS="$work/$c/ws"; RT="$work/wpbd$$$c"

  common=("input.plugin_slug=block-fixture/block-fixture.php" "input.plugin_src=plugin"
          "input.host_port=$port" "input.check_block_asset_deps=true")
  step "$c-stack" "Generate the WordPress stack" "${common[@]}" "WP=$wp" "PHP=$php"
  COMPOSE="$(sed -n 's/^compose_file=//p' "$work/$c-stack.out")"
  composes+=("$COMPOSE")
  if [[ "$rc" != 0 || ! -f "$COMPOSE" ]]; then bad "$c: the stack was not generated (exit $rc)"; show "$c-stack"; return 1; fi
  grep -qxF "    image: wordpress:${wp}-php${php}-apache" "$COMPOSE" \
    || { bad "$c: the generated stack does not run wordpress:${wp}-php${php}-apache"; return 1; }

  step "$c-check" "WordPress plugin check" "${common[@]}" "input.db_wait_seconds=120" \
    "WPC_COMPOSE_FILE=$COMPOSE" WPC_PLUGIN_SRC_ENV=WP_CHECK_PLUGIN_SRC
  if [[ "$rc" != 0 ]] || ! grep -qxF "rc=0" "$work/$c-check.out"; then
    bad "$c: Plugin Check exited $rc, expected 0 and the output rc=0"; show "$c-check"; return 1
  fi
  # cleanup is true, and the stack must still be up for the block check.
  if [[ -z "$(WP_CHECK_PLUGIN_SRC="$WS/plugin" docker compose -f "$COMPOSE" ps -q wordpress 2>/dev/null)" ]]; then
    bad "$c: the stack is down after Plugin Check; the block check has no WordPress"; return 1
  fi
  echo "ok   $c: WordPress $wp is up after Plugin Check"
  block=("${common[@]}" "BLOCK_COMPOSE_FILE=$COMPOSE" BLOCK_PLUGIN_SRC_ENV=WP_CHECK_PLUGIN_SRC)
  stop=("${common[@]}" "STACK_COMPOSE_FILE=$COMPOSE" STACK_PLUGIN_SRC_ENV=WP_CHECK_PLUGIN_SRC)
}

# stopped <case>: "Stop the WordPress stack" leaves no container and no volume.
stopped() {
  step "$1-stop" "Stop the WordPress stack" "${stop[@]}"
  expect "$1-stop" 0 "$1: the stack is stopped" "WordPress stack stopped."
  local project="wpbd$$$1"
  if [[ -n "$(docker ps -aq --filter "label=com.docker.compose.project=$project")" \
        || -n "$(docker volume ls -q --filter "label=com.docker.compose.project=$project")" ]]; then
    bad "$1: containers or volumes of $project are left after the stop step"
  fi
}

H="block-fixture-jsx-editor-script"
finding="block block-fixture/jsx: editorScript handle '$H' depends on 'react-jsx-runtime', which is not registered on WordPress $floor_wp"

# ------------------------------------------------------------------ the floor
if stack floor "$floor_wp" "$floor_php" "$port_floor"; then
  p="$WS/plugin"

  step floor-fail "Block asset dependencies" "${block[@]}"
  expect floor-fail 1 "floor $floor_wp: the fixture block fails" \
    "::error title=block.asset-deps::$finding" \
    "core registers it from WordPress 6.6: register a fallback handle, or raise Requires at least" \
    "WordPress $floor_wp: 1 block type(s) registered by block-fixture: block-fixture/jsx"
  [[ "$(grep -c '^::error' "$work/floor-fail.log")" == 1 ]] \
    || { bad "floor: expected one error annotation, none on core blocks or Plugin Check's"; show floor-fail; }

  step floor-warn "Block asset dependencies" "${block[@]}" input.block_asset_deps_level=warn
  expect floor-warn 0 "floor: at warn it reports and passes" "::warning title=block.asset-deps::$finding"

  step floor-off "Block asset dependencies" "${block[@]}" input.block_asset_deps_level=off
  expect floor-off 0 "floor: off skips the rule" "block.asset-deps is off: block assets not checked"

  # The plugin's own .wp-guards.yml is read; the input wins over it.
  printf 'rules:\n  block.asset-deps: warn\n' > "$p/.wp-guards.yml"
  step floor-file "Block asset dependencies" "${block[@]}"
  expect floor-file 0 "floor: .wp-guards.yml in plugin_src sets the level" "::warning title=block.asset-deps::$finding"
  step floor-file-input "Block asset dependencies" "${block[@]}" input.block_asset_deps_level=error
  expect floor-file-input 1 "floor: block_asset_deps_level wins over .wp-guards.yml" "::error title=block.asset-deps::$finding"
  rm "$p/.wp-guards.yml"

  # Bad input is refused, never read as a pass.
  step floor-level "Block asset dependencies" "${block[@]}" input.block_asset_deps_level=loud
  expect floor-level 2 "floor: a level that is not error, warn or off" "block_asset_deps_level must be error, warn or off"
  for name in -h --help "a b"; do
    step floor-name "Block asset dependencies" "${block[@]}" "input.plugin_dir=$name"
    expect floor-name 2 "floor: plugin_dir '$name' is refused" "block assets NOT checked"
  done
  step floor-inactive "Block asset dependencies" "${block[@]}" input.plugin_dir=no-such-plugin
  expect floor-inactive 3 "floor: a plugin that is not active is not a pass" "plugin no-such-plugin is not active"

  # The remedy the docs give: a fallback handle registered on init.
  cat >> "$p/block-fixture.php" <<'EOF'

function block_fixture_jsx_runtime_fallback() {
	if ( ! wp_script_is( 'react-jsx-runtime', 'registered' ) ) {
		wp_register_script( 'react-jsx-runtime', plugins_url( 'build/jsx/index.js', __FILE__ ), array( 'react' ), '18.3.1', true );
	}
}
add_action( 'init', 'block_fixture_jsx_runtime_fallback', 1 );
EOF
  step floor-fallback "Block asset dependencies" "${block[@]}"
  expect floor-fallback 0 "floor: passes with a fallback react-jsx-runtime handle" \
    "WordPress $floor_wp: 1 block type(s) registered by block-fixture: block-fixture/jsx"
  lacks floor-fallback "floor, with the fallback" "title=block.asset-deps::"

  # A plugin with no block type fails the rule unless that is expected.
  sed -e '/register_block_type/d' "$p/block-fixture.php" > "$p/main.new" && mv "$p/main.new" "$p/block-fixture.php"
  step floor-none "Block asset dependencies" "${block[@]}"
  expect floor-none 1 "floor: a plugin with no block type fails" \
    "::error title=block.asset-deps::plugin block-fixture registers no block type on WordPress $floor_wp"
  step floor-none-ok "Block asset dependencies" "${block[@]}" input.block_allow_no_blocks=true
  expect floor-none-ok 0 "floor: block_allow_no_blocks lets it pass" "0 block type(s) registered by block-fixture"

  stopped floor
  # With the stack gone the check cannot run, and says so.
  step floor-down "Block asset dependencies" "${block[@]}" "BLOCK_COMPOSE_FILE=$work/no-such-compose.yml"
  expect floor-down 3 "floor: no stack is exit 3, not a pass" "block assets NOT checked"
fi

# ------------------------------------------------------------ the later one
if stack later "$later_wp" "$later_php" "$port_later"; then
  step later-pass "Block asset dependencies" "${block[@]}"
  expect later-pass 0 "later $later_wp: the fixture block passes" \
    "WordPress $later_wp: 1 block type(s) registered by block-fixture: block-fixture/jsx"
  lacks later-pass "later $later_wp" "title=block.asset-deps::"
  grep -Eq '^block\.asset-deps +error +pass' "$work/later-pass.log" \
    || { bad "later: the summary does not report block.asset-deps as passed at error"; show later-pass; }
  stopped later
fi

[[ "$fail" == 0 ]] || exit 1
echo "ok: block asset dependencies fail on WordPress $floor_wp and pass on $later_wp"
