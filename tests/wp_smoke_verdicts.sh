#!/usr/bin/env bash
# SCRIPT: wp_smoke_verdicts.sh
# DESCRIPTION: Runs the "Smoke-test the plugin" step of wp-smoke.yml as the
#              workflow does.
#              Without docker: an input that is an option, an empty image and
#              an unknown leg are refused before the script starts; each leg
#              hands the script its own WordPress image and the lists as one
#              flag per entry (a stand-in script prints what it was given);
#              a stack that cannot start exits 3 at level off.
#              With docker, the vendored ci_wp_smoke.sh and the images the
#              workflow pins: tests/fixtures/wp-smoke-clean passes all eight
#              rules; tests/fixtures/wp-smoke-notice fails smoke.php-notices
#              with the debug.log line, and smoke.rest, smoke.assert and
#              smoke.uninstall once those are asked for; at level warn the
#              same failures do not block.
#              A job failing on purpose cannot be expressed with `uses:`, so
#              this is where the failing direction is driven.
# USAGE: [WP_SMOKE_REQUIRE_DOCKER=1] bash tests/wp_smoke_verdicts.sh
# NEEDS: python3 with PyYAML. docker with compose for the stack cases:
#        without it they are skipped, or fail when WP_SMOKE_REQUIRE_DOCKER=1.
# ----------------------------------------------------
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
sh="$root/vendor/script-helpers/scripts"
clean="$root/tests/fixtures/wp-smoke-clean"
notice="$root/tests/fixtures/wp-smoke-notice"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail=0
bad() { echo "FAIL $*"; fail=1; }

# The run script, the env keys and the image defaults of the step, once. An
# expression in the run script would run unrendered here.
python3 - "$root" "$work" <<'PY' || { echo "FAIL wp-smoke.yml is not wired as this test expects" >&2; exit 1; }
import re, sys, yaml
root, work = sys.argv[1:]
d = yaml.safe_load(open(f"{root}/.github/workflows/wp-smoke.yml"))
call = d[True]["workflow_call"]
ins = call["inputs"]
errs = []
if list(d["jobs"]) != ["smoke"]:
    errs.append("one job, smoke")
job = d["jobs"]["smoke"]
steps = job["steps"]
smoke = next(s for s in steps if s.get("name") == "Smoke-test the plugin")
for s in steps:
    if "${{" in s.get("run", ""):
        errs.append(f"{s.get('name')}: an expression is spliced into the run script")
    if "secrets." in str(s) or "token" in (s.get("with") or {}):
        errs.append(f"step {s.get('name', s.get('uses'))} names a token or a secret")
    if str(s.get("uses", "")).startswith("actions/checkout@") and (s.get("with") or {}).get("persist-credentials") is not False:
        errs.append("a checkout keeps its credentials")
if "secrets" in call:
    errs.append("the workflow takes no secret")
if job.get("permissions") != {"contents": "read"} or d.get("permissions") not in (None, {}):
    errs.append("the smoke job must hold contents: read and nothing else, with no workflow-level permissions")
if job.get("strategy") != {"fail-fast": False, "matrix": {"wordpress": ["floor", "latest"]}}:
    errs.append("the job must be a matrix over wordpress: [floor, latest] with fail-fast off")
if smoke.get("working-directory") != "${{ inputs.working_directory }}":
    errs.append("the step must run from working_directory (.wp-guards.yml is read there)")
env = smoke["env"]
for name in ins:
    if name in ("runner", "working_directory", "concurrency_key", "submodules", "timeout_minutes"):
        continue
    if not any(v == f"${{{{ inputs.{name} }}}}" for v in env.values()):
        errs.append(f"input {name} does not reach the step")
if env.get("SMOKE_LEG") != "${{ matrix.wordpress }}":
    errs.append("the leg must reach the step as SMOKE_LEG")
if env.get("WP_GUARDS_RULE_LEVELS") != "${{ inputs.rule_levels }}":
    errs.append("rule_levels must reach the script as WP_GUARDS_RULE_LEVELS")
if env.get("HELPER") != "${{ runner.temp }}/script-helpers/scripts/ci_wp_smoke.sh":
    errs.append("the step must run ci_wp_smoke.sh from the script-helpers copy outside the workspace")
# The images, as name:tag@sha256:<digest>, and two different WordPress ones.
for name in ("wp_floor_image", "wp_latest_image", "db_image", "cli_image"):
    if not re.fullmatch(r"[a-z0-9./-]+:[A-Za-z0-9._-]+@sha256:[0-9a-f]{64}", ins[name].get("default", "")):
        errs.append(f"the {name} default is not name:tag@sha256:<digest>")
if ins["wp_floor_image"].get("default") == ins["wp_latest_image"].get("default"):
    errs.append("the floor and the latest image are the same")
# script-helpers at the vendored commit, moved out of the workspace before
# the step that mounts the plugin.
names = [s.get("name") for s in steps]
order = ["Checkout script-helpers", "Move script-helpers out of the plugin source", "Smoke-test the plugin"]
if [n for n in names if n in order] != order:
    errs.append(f"steps out of order: {names}")
co = next(s for s in steps if s.get("name") == "Checkout script-helpers")
if co["with"].get("repository") != "nikolareljin/script-helpers" or not re.fullmatch(r"[0-9a-f]{40}", co["with"].get("ref", "")):
    errs.append("script-helpers must be checked out at a commit SHA")
for e in errs:
    print("FAIL", e)
if errs:
    sys.exit(1)
open(f"{work}/step.sh", "w").write(smoke["run"])
open(f"{work}/step.env", "w").write("\n".join(env) + "\n")
for name in ("wp_floor_image", "wp_latest_image", "db_image", "cli_image"):
    open(f"{work}/{name}", "w").write(ins[name]["default"])
open(f"{work}/wait_seconds", "w").write(str(ins["wait_seconds"]["default"]))
PY
floor_image="$(< "$work/wp_floor_image")"
latest_image="$(< "$work/wp_latest_image")"
db_image="$(< "$work/db_image")"
cli_image="$(< "$work/cli_image")"
wait_seconds="$(< "$work/wait_seconds")"

# show <case>: the log, indented, with "::" broken so that a failing test in a
# workflow run does not replay the annotations as its own.
show() { sed -e 's/^/    /' -e 's/::/: :/g' "$work/$1.log"; }

# smoke <case> <plugin dir> [NAME=value ...]: runs the step from the plugin
# directory. Every env key of the step is set, empty unless given; the
# defaults are the workflow's, on the latest leg. Log in $work/<case>.log,
# exit code in $work/<case>.rc and in $rc.
smoke() {
  local c="$1" dir="$2" name; shift 2
  local -a envs=()
  while IFS= read -r name; do envs+=("$name="); done < "$work/step.env"
  mkdir -p "$work/$c.tmp"
  envs+=("HELPER=$sh/ci_wp_smoke.sh" "RUNNER_TEMP=$work/$c.tmp" "GITHUB_WORKSPACE=$dir" GITHUB_STEP_SUMMARY=
         CI=true GITHUB_ACTIONS=true SMOKE_LEG=latest "SMOKE_FLOOR_IMAGE=$floor_image"
         "SMOKE_LATEST_IMAGE=$latest_image" "SMOKE_DB_IMAGE=$db_image" "SMOKE_CLI_IMAGE=$cli_image"
         "SMOKE_WAIT_SECONDS=$wait_seconds" "$@")
  rc=0
  ( cd "$dir" && env "${envs[@]}" bash "$work/step.sh" ) >"$work/$c.log" 2>&1 < /dev/null || rc=$?
  echo "$rc" > "$work/$c.rc"
}
started() { grep -q '^Smoke test of plugin' "$work/$1.log"; }
# result <case> <rule>: "<level> <result>" of the rule's summary row.
result() { awk -v r="$2" '$1 == r && NF == 3 { v = $2 " " $3 } END { print v }' "$work/$1.log"; }
# rows <case> <"rule level result"...>: every named summary row is as given.
rows() {
  local c="$1" row r ok=0; shift
  for row in "$@"; do
    r="${row%% *}"
    if [[ "$(result "$c" "$r")" != "${row#* }" ]]; then
      echo "     $r is '$(result "$c" "$r")', expected '${row#* }'"; ok=1
    fi
  done
  return "$ok"
}

# ------------------------------------------------------------- refusals
# Refused before the script or docker starts: no image is needed.
for pair in "SMOKE_SLUG=--help" "SMOKE_ASSERT=-h" "SMOKE_LEVEL=--help" "SMOKE_WAIT_SECONDS=-h" \
            "SMOKE_FLOOR_IMAGE=--privileged" "SMOKE_LATEST_IMAGE=--help" "SMOKE_DB_IMAGE=-h" "SMOKE_CLI_IMAGE=--help" \
            "SMOKE_REST_NAMESPACES=my-plugin/v1,--help" "SMOKE_OPTION_PREFIXES=my_plugin_, -h" \
            "SMOKE_REST_NAMESPACES=my-plugin/v1
--help" \
            "SMOKE_FLOOR_IMAGE=" "SMOKE_LATEST_IMAGE=" "SMOKE_DB_IMAGE=" "SMOKE_CLI_IMAGE=" \
            "SMOKE_LEG=" "SMOKE_LEG=oldest"; do
  c="refuse-${pair%%=*}-$(printf '%s' "${pair#*=}" | tr -c '[:lower:]' '_')"
  smoke "$c" "$clean" "$pair"
  if [[ "$rc" != 2 ]] || started "$c" || ! grep -q '^::error::' "$work/$c.log"; then
    bad "$(printf '%s' "$pair" | tr '\n' ' '): exit $rc, expected 2 with an error and the script not started"; show "$c"
  else
    echo "ok   $(printf '%s' "$pair" | tr '\n' ' ') is refused"
  fi
done
# The latest leg with an empty floor image is refused too: the floor leg of
# the same run would otherwise be the only red one, for a caller's mistake.
smoke refuse-other-leg "$clean" SMOKE_LEG=latest SMOKE_FLOOR_IMAGE=
[[ "$rc" == 2 ]] || bad "the latest leg with an empty floor image: exit $rc, expected 2"

# ----------------------------------------------------- what the script gets
# A stand-in for the script: its arguments, one per line, then two variables
# of its environment.
cat > "$work/echo-helper" <<'EOF'
#!/usr/bin/env bash
printf 'arg %s\n' "$@"
echo "env SMOKE_LEG=${SMOKE_LEG-unset} SMOKE_WP_IMAGE=${SMOKE_WP_IMAGE-unset} WP_GUARDS_RULE_LEVELS=${WP_GUARDS_RULE_LEVELS-unset}"
EOF
chmod +x "$work/echo-helper"
want_args() { # <case> <expected lines>
  if [[ "$rc" != 0 ]] || [[ "$(grep -E '^(arg|env) ' "$work/$1.log")" != "$2" ]]; then
    bad "$1: exit $rc, the script was given:"; show "$1"; echo "    expected:"; printf '%s\n' "$2" | sed 's/^/    /'
  else
    echo "ok   $1"
  fi
}
smoke args-defaults-floor "$clean" "HELPER=$work/echo-helper" SMOKE_LEG=floor
want_args args-defaults-floor "arg --dir
arg .
arg --wp-image
arg $floor_image
arg --db-image
arg $db_image
arg --cli-image
arg $cli_image
arg --wait-seconds
arg $wait_seconds
env SMOKE_LEG=floor SMOKE_WP_IMAGE=$floor_image WP_GUARDS_RULE_LEVELS="
smoke args-all-latest "$clean" "HELPER=$work/echo-helper" SMOKE_LEG=latest SMOKE_SLUG=my-plugin \
  "SMOKE_REST_NAMESPACES= my-plugin/v1 , other/v2,
my-plugin/v3
" "SMOKE_OPTION_PREFIXES=my_plugin_,,other_" SMOKE_ASSERT=bin/smoke-assert.sh SMOKE_WAIT_SECONDS=90 \
  SMOKE_LEVEL=warn WP_GUARDS_RULE_LEVELS=smoke.multisite=off
want_args args-all-latest "arg --dir
arg .
arg --wp-image
arg $latest_image
arg --db-image
arg $db_image
arg --cli-image
arg $cli_image
arg --wait-seconds
arg 90
arg --slug
arg my-plugin
arg --rest-namespace
arg my-plugin/v1
arg --rest-namespace
arg other/v2
arg --rest-namespace
arg my-plugin/v3
arg --option-prefix
arg my_plugin_
arg --option-prefix
arg other_
arg --assert
arg bin/smoke-assert.sh
arg --level
arg warn
env SMOKE_LEG=latest SMOKE_WP_IMAGE=$latest_image WP_GUARDS_RULE_LEVELS=smoke.multisite=off"

# A value the script refuses is exit 2 from the script itself.
smoke bad-namespace "$clean" "SMOKE_REST_NAMESPACES=my plugin/v1"
if [[ "$rc" != 2 ]] || started bad-namespace || ! grep -q 'bad --rest-namespace' "$work/bad-namespace.log"; then
  bad "a namespace with a blank: exit $rc, expected 2 from the script"; show bad-namespace
else
  echo "ok   a namespace the script cannot ask for is refused"
fi
smoke bad-level "$clean" SMOKE_LEVEL=loud
if [[ "$rc" != 2 ]] || started bad-level; then bad "level loud: exit $rc, expected 2"; show bad-level; fi
smoke bad-rule-level "$clean" WP_GUARDS_RULE_LEVELS=smoke.multisite=loud
if [[ "$rc" != 2 ]] || started bad-rule-level; then bad "rule_levels with a level that is none: exit $rc, expected 2"; show bad-rule-level; fi

# A stack that cannot run is exit 3 at every level: a docker that fails.
mkdir "$work/nodocker"; printf '#!/bin/sh\nexit 1\n' > "$work/nodocker/docker"; chmod +x "$work/nodocker/docker"
smoke nostack "$clean" "PATH=$work/nodocker:$PATH" SMOKE_LEVEL=off
if [[ "$rc" != 3 ]] || ! grep -q 'smoke test NOT run to the end' "$work/nostack.log"; then
  bad "a stack that cannot run at level off: exit $rc, expected 3"; show nostack
else
  echo "ok   a stack that cannot run exits 3 at level off"
fi

# ---------------------------------------------------------------- the stack
if ! docker compose version >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
  if [[ "${WP_SMOKE_REQUIRE_DOCKER:-}" == 1 ]]; then
    bad "docker compose is not available and WP_SMOKE_REQUIRE_DOCKER=1"
  else
    echo "SKIP the stack cases: docker compose is not available (they run in the wp-smoke-real-verdicts leg)"
  fi
  exit "$fail"
fi

# Four stacks at once: each run is its own compose project.
smoke clean "$clean" SMOKE_REST_NAMESPACES=smoke-fixture/v1 SMOKE_OPTION_PREFIXES=smoke_fixture_ \
  SMOKE_ASSERT=bin/smoke-assert.sh &
smoke notice "$notice" &
smoke notice-all "$notice" SMOKE_REST_NAMESPACES=smoke-notice/v1 SMOKE_OPTION_PREFIXES=smoke_notice_ \
  SMOKE_ASSERT=bin/smoke-assert.sh WP_GUARDS_RULE_LEVELS=smoke.php-notices=warn,smoke.multisite=off &
smoke notice-warn "$notice" SMOKE_REST_NAMESPACES=smoke-notice/v1 SMOKE_OPTION_PREFIXES=smoke_notice_ \
  SMOKE_ASSERT=bin/smoke-assert.sh SMOKE_LEVEL=warn &
wait
rc_clean="$(< "$work/clean.rc")"; rc_notice="$(< "$work/notice.rc")"
rc_all="$(< "$work/notice-all.rc")"; rc_warn="$(< "$work/notice-warn.rc")"

# The clean plugin: every rule ran and passed, on the latest image.
c=clean
if [[ "$rc_clean" != 0 ]] || grep -qE '^::(error|warning) ' "$work/$c.log" \
   || ! rows $c "smoke.activate error pass" "smoke.pages error pass" "smoke.php-notices error pass" \
        "smoke.php-deprecated warn pass" "smoke.rest error pass" "smoke.assert error pass" \
        "smoke.uninstall error pass" "smoke.multisite error pass"; then
  bad "the clean plugin: exit $rc_clean, expected 0 and eight rules passed"; show $c
else
  echo "ok   the clean plugin passes all eight rules"
fi
for line in "  200 wp-admin/admin.php?page=smoke-fixture" "  200 wp-admin/options-general.php?page=smoke-fixture-settings" \
            "  200 REST namespace /wp-json/smoke-fixture/v1" "  200 wp-admin/network/" \
            "  200 wp-admin/admin.php?page=smoke-fixture (multisite)" "Admin pages registered by wp-smoke-clean: 2"; do
  grep -qxF -- "$line" "$work/$c.log" || { bad "the clean plugin: no '$line' in the log"; show $c; }
done
# The assertion script ran in that stack: it read the version from wp there.
tag="${latest_image#wordpress:}"; tag="${tag%%-*}"
grep -qxF "assert: WordPress $tag, as the latest image names it" "$work/$c.log" \
  || { bad "the clean plugin: the assertion script did not report WordPress $tag on the latest leg"; show $c; }

# The notice plugin, nothing else asked: smoke.php-notices fails with the
# debug.log line, and smoke.multisite for the same notice there.
c=notice
line_re='^::error title=smoke\.php-notices::debug\.log: PHP Notice:  smoke-notice fixture: raised on init in /var/www/html/wp-content/plugins/wp-smoke-notice/wp-smoke-notice\.php on line [0-9]+$'
if [[ "$rc_notice" != 1 ]] || ! grep -qE "$line_re" "$work/$c.log" \
   || ! rows $c "smoke.activate error pass" "smoke.pages error pass" "smoke.php-notices error fail" \
        "smoke.php-deprecated warn pass" "smoke.uninstall error pass" "smoke.multisite error fail"; then
  bad "the notice plugin: exit $rc_notice, expected 1, smoke.php-notices failed with the debug.log line"; show $c
elif [[ -n "$(result $c smoke.rest)$(result $c smoke.assert)" ]]; then
  bad "the notice plugin: smoke.rest or smoke.assert ran with nothing to ask"; show $c
else
  echo "ok   the notice plugin fails smoke.php-notices with the debug.log line"
fi
grep -qE '^debug\.log: \[[^]]+\] PHP Notice:  smoke-notice fixture: raised on init' "$work/$c.log" \
  || { bad "the notice plugin: that part of debug.log is not printed"; show $c; }

# With a namespace it does not register, a prefix it leaves behind and an
# assertion that fails: each rule fails by id. smoke.php-notices at warn
# is reported and does not count; smoke.multisite is off and does not run.
c="notice-all"
if [[ "$rc_all" != 1 ]] \
   || ! grep -qxF '::error title=smoke.rest::REST namespace /wp-json/smoke-notice/v1 answered HTTP 404, not 200' "$work/$c.log" \
   || ! grep -qxF '::error title=smoke.assert::bin/smoke-assert.sh exited 7' "$work/$c.log" \
   || ! grep -qxF "::error title=smoke.uninstall::left after uninstall: option 'smoke_notice_left_behind'" "$work/$c.log" \
   || ! grep -q '^::warning title=smoke\.php-notices::debug\.log: PHP Notice:  smoke-notice fixture' "$work/$c.log" \
   || ! rows $c "smoke.activate error pass" "smoke.pages error pass" "smoke.php-notices warn fail" \
        "smoke.rest error fail" "smoke.assert error fail" "smoke.uninstall error fail"; then
  bad "the notice plugin, everything asked: exit $rc_all, expected 1 with smoke.rest, smoke.assert and smoke.uninstall failed"; show $c
elif grep -q 'Converting to multisite' "$work/$c.log" || [[ "$(result $c smoke.multisite)" == *fail* || "$(result $c smoke.multisite)" == *pass* ]]; then
  bad "the notice plugin, smoke.multisite=off: the multisite part ran"; show $c
else
  echo "ok   the notice plugin fails smoke.rest, smoke.assert and smoke.uninstall by rule; warn and off do not count"
fi
grep -qxF 'assert: smoke-notice fixture: this assertion fails on purpose' "$work/$c.log" \
  || { bad "the notice plugin: the output of the assertion script is not printed"; show $c; }

# The same failures at level warn: reported, exit 0.
c="notice-warn"
if [[ "$rc_warn" != 0 ]] || grep -q '^::error ' "$work/$c.log" \
   || ! rows $c "smoke.php-notices warn fail" "smoke.rest warn fail" "smoke.assert warn fail" \
        "smoke.uninstall warn fail" "smoke.multisite warn fail"; then
  bad "the notice plugin at level warn: exit $rc_warn, expected 0 with the rules failed at warn"; show $c
else
  echo "ok   at level warn the same failures do not block"
fi

# Nothing is left of the four stacks.
left="$(docker ps -a --filter 'name=^wpsmoke-' --format '{{.Names}}' 2>/dev/null || true)"
for c in clean notice notice-all notice-warn; do
  project="$(sed -n 's/^Images: .*; compose project \(wpsmoke-[0-9a-f-]*\)$/\1/p' "$work/$c.log")"
  if [[ -z "$project" ]]; then
    bad "$c: no compose project name in the log"
  elif printf '%s\n' "$left" | grep -q "^$project-"; then
    bad "$c: containers of $project are left"
  fi
done

exit "$fail"
