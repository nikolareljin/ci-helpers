#!/usr/bin/env bash
# SCRIPT: approval_gate_verdicts.sh
# DESCRIPTION: Runs the `check` step of approval-gate.yml as written, with a
#              stand-in `gh` that answers with a fixed Environment, and the
#              gate step of deploy.yml. An Environment with required
#              reviewers passes; one with none, a wait timer only, no
#              Environment at all and an empty name are refused;
#              allow_unprotected passes without asking the API.
# USAGE: bash tests/approval_gate_verdicts.sh
# ----------------------------------------------------
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail=0

# step <workflow> <job> <step name> <out>: the step's run script, as written.
step() {
  python3 - "$root/.github/workflows/$1" "$2" "$3" > "$4" <<'PY'
import sys, yaml
path, job, name = sys.argv[1:]
wf = yaml.safe_load(open(path, encoding="utf-8"))
for s in wf["jobs"][job]["steps"]:
    if s.get("name") == name:
        print(s["run"])
        break
else:
    sys.exit(f"no step {name!r} in {path} job {job}")
PY
}
step approval-gate.yml check "Environment has required reviewers" "$work/check.sh"
step deploy.yml approval "Approved" "$work/deploy-gate.sh"

# The stand-in gh: prints $work/answer and exits with $work/rc; records calls.
mkdir -p "$work/bin"
cat > "$work/bin/gh" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$work/calls"
cat "$work/answer"
exit "\$(cat "$work/rc")"
EOF
chmod +x "$work/bin/gh"

# run <name> <expected rc> <environment> <allow_unprotected> <answer> <api rc>
run() {
  local name="$1" want="$2" rc=0
  printf '%s' "$5" > "$work/answer"; printf '%s' "$6" > "$work/rc"; : > "$work/calls"
  PATH="$work/bin:$PATH" REPO=owner/repo ENVIRONMENT="$3" ALLOW_UNPROTECTED="$4" \
    bash "$work/check.sh" > "$work/out" 2>&1 || rc=$?
  if [[ "$rc" != "$want" ]]; then
    echo "FAIL $name: exit $rc, expected $want"; sed 's/^/     | /' "$work/out"; fail=1
  else
    echo "ok   $name"
  fi
}

reviewers='{"name":"production","protection_rules":[{"type":"wait_timer","wait_timer":5},{"type":"required_reviewers","prevent_self_review":true,"reviewers":[{"type":"User","reviewer":{"login":"someone"}}]}]}'
run "reviewers pass" 0 production false "$reviewers" 0
grep -qx "api repos/owner/repo/environments/production" "$work/calls" || { echo "FAIL reviewers pass: gh called as: $(cat "$work/calls")"; fail=1; }

run "no rules refused" 1 production false '{"name":"production","protection_rules":[]}' 0
grep -q "has no required reviewers" "$work/out" || { echo "FAIL no rules refused: wrong reason"; fail=1; }
run "wait timer only refused" 1 production false '{"name":"production","protection_rules":[{"type":"wait_timer","wait_timer":5}]}' 0
run "reviewers rule with no reviewer refused" 1 production false '{"protection_rules":[{"type":"required_reviewers","reviewers":[]}]}' 0
run "no protection_rules key refused" 1 production false '{"name":"production"}' 0
run "missing Environment refused" 1 prodution false 'gh: Not Found (HTTP 404)' 1
grep -q "cannot read Environment 'prodution'" "$work/out" || { echo "FAIL missing Environment: wrong reason"; fail=1; }
run "empty name refused" 1 "" false "$reviewers" 0
[[ ! -s "$work/calls" ]] || { echo "FAIL empty name: gh was called"; fail=1; }
run "allow_unprotected passes without the API" 0 staging true 'not called' 1
[[ ! -s "$work/calls" ]] || { echo "FAIL allow_unprotected: gh was called"; fail=1; }

# A name with a slash or space is sent URL-encoded, as one path segment.
run "name is URL-encoded" 0 "prod/eu west" false "$reviewers" 0
grep -qx "api repos/owner/repo/environments/prod%2Feu%20west" "$work/calls" || { echo "FAIL encoding: gh called as: $(cat "$work/calls")"; fail=1; }

# deploy.yml's gate: an empty environment is refused, a named one passes.
rc=0; ENVIRONMENT="" bash "$work/deploy-gate.sh" > "$work/out" 2>&1 || rc=$?
if [[ "$rc" == 1 ]]; then echo "ok   deploy gate refuses an empty environment"; else echo "FAIL deploy gate empty: exit $rc"; fail=1; fi
rc=0; ENVIRONMENT=production bash "$work/deploy-gate.sh" > "$work/out" 2>&1 || rc=$?
if [[ "$rc" == 0 ]]; then echo "ok   deploy gate passes a named environment"; else echo "FAIL deploy gate named: exit $rc"; fail=1; fi

# deploy.yml stays backward compatible: off by default, and the deploy job
# runs when the gate is skipped only because it was not asked for.
python3 - "$root/.github/workflows/deploy.yml" <<'PY' || fail=1
import sys, yaml
wf = yaml.safe_load(open(sys.argv[1], encoding="utf-8"))
inputs = wf[True]["workflow_call"]["inputs"]
errors = []
if inputs["require_approval"].get("default") is not False:
    errors.append("require_approval must default to false")
if inputs["environment"].get("default") != "":
    errors.append("environment must default to empty")
if wf["jobs"]["approval"].get("permissions") != {}:
    errors.append("the approval job must hold no permissions")
cond = wf["jobs"]["deploy"]["if"]
for part in ("!cancelled()", "needs.approval.result == 'success'", "needs.approval.result == 'skipped' && !inputs.require_approval"):
    if part not in cond:
        errors.append(f"deploy if: lacks {part!r}")
for e in errors:
    print(f"FAIL deploy.yml: {e}")
sys.exit(1 if errors else 0)
PY

exit "$fail"
