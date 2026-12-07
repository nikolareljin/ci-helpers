#!/usr/bin/env bash
# SCRIPT: wp_verify_dist_test.sh
# DESCRIPTION: Runs the "Verify the payload" step of wp-build.yml, rendered as
#              GitHub renders it, against a stub ci_wp_verify_dist.sh. Checks
#              that inputs reach the script as text, that lists split into one
#              flag per item, that allow_trunk "false" adds no flag, that a
#              failing script fails the step, and that verify_dist stays off by
#              default and wp-dist-guard.yml turns it on.
# USAGE: bash tests/wp_verify_dist_test.sh
# ----------------------------------------------------
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail=0
bad() { echo "FAIL $*"; fail=1; }

hostile="a \$5 \"b\" \$(touch $work/ran) \`touch $work/ran\` c"

# render <case> <json of env values>: writes $work/<case>/{env.sh,run.sh}.
render() {
  python3 - "$root" "$work/$1" "$work/rt" "$2" <<'PY'
import json, os, re, shlex, sys, yaml
root, out, rt, values = sys.argv[1], sys.argv[2], sys.argv[3], json.loads(sys.argv[4])
os.makedirs(out, exist_ok=True)
d = yaml.safe_load(open(f"{root}/.github/workflows/wp-build.yml"))
step = next(s for s in d["jobs"]["build"]["steps"] if s.get("name") == "Verify the payload")
assert "${{" not in step["run"], "an expression is spliced into the run script"
with open(f"{out}/env.sh", "w") as f:
    for name, expr in step["env"].items():
        if name == "HELPER":
            val = f"{rt}/script-helpers/scripts/ci_wp_verify_dist.sh"
        else:
            val = values.get(name, "")
        f.write(f"export {name}={shlex.quote(val)}\n")
open(f"{out}/run.sh", "w").write(step["run"])
PY
}

mkdir -p "$work/rt/script-helpers/scripts"
cat > "$work/rt/script-helpers/scripts/ci_wp_verify_dist.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$STUB_ARGS"
printf '%s' "${WP_GUARDS_RULE_LEVELS-unset}" > "$STUB_ARGS.rules"
exit "${STUB_RC:-0}"
EOF
chmod +x "$work/rt/script-helpers/scripts/ci_wp_verify_dist.sh"

# run_case <case>: runs the rendered step; prints its exit code.
run_case() {
  local c="$work/$1"
  : > "$c/out"
  ( cd "$c" && STUB_ARGS="$c/args" GITHUB_OUTPUT="$c/out" \
      bash -c 'source ./env.sh; bash ./run.sh' >/dev/null 2>&1 ) && echo 0 || echo $?
}

# 1. zip build, hostile text everywhere, lists, allow_trunk true.
render zip "$(python3 -c 'import json,sys; h=sys.argv[1]; print(json.dumps({
  "PACKAGE_ZIP": "/b/my-plugin-1.0.zip", "PACKAGE_DIR": "/b/my-plugin",
  "SLUG": h, "DIST_LEVEL": h, "WP_GUARDS_RULE_LEVELS": h,
  "MAX_SIZE_KB": "2048", "WARN_SIZE_KB": "1024", "MIN_POT_STRINGS": "3",
  "REQUIRED_FILES": "uninstall.php, includes/a.php\n assets/x.js ,,",
  "EXTRA_FORBIDDEN": h, "ALLOW_ENTRIES": "vendor", "ALLOW_TRUNK": "true"}))' "$hostile")"
rc="$(run_case zip)"
[[ "$rc" == 0 ]] || bad "zip case exited $rc"
[[ -e "$work/ran" ]] && bad "a command inside an input ran"
expected="--zip
/b/my-plugin-1.0.zip
--manifest
/b/my-plugin-1.0.manifest.txt
--slug
$hostile
--level
$hostile
--max-size-kb
2048
--warn-size-kb
1024
--min-pot-strings
3
--allow-trunk
--required
uninstall.php
--required
includes/a.php
--required
assets/x.js
--extra-forbidden
a \$5 \"b\" \$(touch $work/ran) \`touch $work/ran\` c
--allow-entry
vendor"
[[ "$(cat "$work/zip/args")" == "$expected" ]] || { bad "zip case arguments differ:"; diff <(echo "$expected") "$work/zip/args" || true; }
[[ "$(cat "$work/zip/args.rules")" == "$hostile" ]] || bad "rule_levels did not reach WP_GUARDS_RULE_LEVELS as text"
grep -qxF "manifest=/b/my-plugin-1.0.manifest.txt" "$work/zip/out" || bad "manifest output missing"

# 2. no zip: --dir, allow_trunk "false" adds nothing, empty inputs add nothing.
render dir '{"PACKAGE_DIR": "/b/my-plugin", "ALLOW_TRUNK": "false"}'
rc="$(run_case dir)"
[[ "$rc" == 0 ]] || bad "dir case exited $rc"
[[ "$(cat "$work/dir/args")" == $'--dir\n/b/my-plugin' ]] || bad "dir case arguments: $(tr '\n' ' ' < "$work/dir/args")"
grep -qxF "manifest=" "$work/dir/out" || bad "dir case should report an empty manifest"

# 3. a failing check fails the step and reports no manifest.
render failing '{"PACKAGE_ZIP": "/b/p-1.zip"}'
rc="$(STUB_RC=1 run_case failing)"
[[ "$rc" != 0 ]] || bad "a failing ci_wp_verify_dist.sh did not fail the step"
grep -q "manifest=" "$work/failing/out" && bad "a failing check still reported a manifest"

# 4. wiring: off by default, guarded, manifest uploaded, wrapper turns it on.
python3 - "$root" <<'PY' || fail=1
import sys, yaml
root = sys.argv[1]
b = yaml.safe_load(open(f"{root}/.github/workflows/wp-build.yml"))
g = yaml.safe_load(open(f"{root}/.github/workflows/wp-dist-guard.yml"))
ins = b[True]["workflow_call"]["inputs"]
errs = []
if ins["verify_dist"] != {"type": "boolean", "default": False}:
    errs.append("verify_dist must be a boolean defaulting to false")
if ins["dist_allow_trunk"].get("type") != "boolean":
    errs.append("dist_allow_trunk must be a boolean")
steps = b["jobs"]["build"]["steps"]
v = next(s for s in steps if s.get("name") == "Verify the payload")
if v.get("if") != "${{ inputs.verify_dist }}":
    errs.append("the verify step must run only when verify_dist is set")
pc = next(s for s in steps if s.get("id") == "ci_publication_check_1")
if "steps.dist.outputs.manifest" not in pc["with"]["paths"]:
    errs.append("the manifest is not in the uploaded paths")
w = g["jobs"]["build"]["with"]
if w.get("verify_dist") is not True or w.get("zip") is not True:
    errs.append("wp-dist-guard.yml must pass verify_dist: true and zip: true")
for name in ins:
    if name.startswith("dist_") and name not in w:
        errs.append(f"wp-dist-guard.yml does not pass {name}")
for e in errs:
    print("FAIL", e)
sys.exit(1 if errs else 0)
PY

[[ "$fail" == 0 ]] || exit 1
echo "ok: wp-build verify_dist step and wp-dist-guard.yml wiring"
