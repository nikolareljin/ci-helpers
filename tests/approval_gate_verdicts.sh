#!/usr/bin/env bash
# SCRIPT: approval_gate_verdicts.sh
# DESCRIPTION: Runs the `check` step of approval-gate.yml as written, with a
#              stand-in `gh` that answers with a fixed Environment. An
#              Environment with required reviewers passes; one with none, a
#              wait timer only, no Environment at all and an empty name are
#              refused, as are an answer for another name and a
#              self-approving actor; allow_unprotected skips the API.
#              deploy.yml gates through approval-gate.yml, off by default.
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

# The stand-in gh: prints $work/answer and exits with $work/rc; records calls.
mkdir -p "$work/bin"
cat > "$work/bin/gh" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$work/calls"
cat "$work/answer"
echo "a warning on stderr" >&2
exit "\$(cat "$work/rc")"
EOF
chmod +x "$work/bin/gh"

# run <name> <expected rc> <environment> <allow_unprotected> <answer> <api rc>
run() {
  local name="$1" want="$2" rc=0
  printf '%s' "$5" > "$work/answer"; printf '%s' "$6" > "$work/rc"; : > "$work/calls"
  PATH="$work/bin:$PATH" REPO=owner/repo ACTOR=alice ENVIRONMENT="$3" ALLOW_UNPROTECTED="$4" \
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
run "missing Environment refused" 1 prodution false '' 1
grep -q "cannot read Environment 'prodution'" "$work/out" || { echo "FAIL missing Environment: wrong reason"; fail=1; }
run "empty name refused" 1 "" false "$reviewers" 0
[[ ! -s "$work/calls" ]] || { echo "FAIL empty name: gh was called"; fail=1; }
run "allow_unprotected passes without the API" 0 staging true 'not called' 1
[[ ! -s "$work/calls" ]] || { echo "FAIL allow_unprotected: gh was called"; fail=1; }

run "branch policy only refused" 1 production false '{"name":"production","protection_rules":[{"type":"branch_policy"}]}' 0
run "deleted reviewer refused" 1 production false '{"name":"production","protection_rules":[{"type":"required_reviewers","reviewers":[{"type":"User","reviewer":null}]}]}' 0
# The API trims the name: `production ` reads `production`. Not the same name.
run "answer for another Environment refused" 1 "production " false "$reviewers" 0
grep -q "answered for Environment 'production'" "$work/out" || { echo "FAIL other name: wrong reason"; fail=1; }
run "name differs only in case passes" 0 Production false "$reviewers" 0
self='{"name":"production","protection_rules":[{"type":"required_reviewers","prevent_self_review":false,"reviewers":[{"type":"User","reviewer":{"login":"Alice"}}]}]}'
run "actor as the only self-approving reviewer refused" 1 production false "$self" 0
grep -q "only 'alice' as reviewer" "$work/out" || { echo "FAIL self review: wrong reason"; fail=1; }
selfok='{"name":"production","protection_rules":[{"type":"required_reviewers","prevent_self_review":false,"reviewers":[{"type":"User","reviewer":{"login":"alice"}},{"type":"Team","reviewer":{"slug":"ops"}}]}]}'
run "self-review allowed with another reviewer warns" 0 production false "$selfok" 0
grep -q "::warning::.*allows self-review" "$work/out" || { echo "FAIL self review warning missing"; fail=1; }
run "admin bypass warns" 0 production false '{"name":"production","can_admins_bypass":true,"protection_rules":[{"type":"required_reviewers","prevent_self_review":true,"reviewers":[{"type":"User","reviewer":{"login":"bob"}}]}]}' 0
grep -q "::warning::.*bypass" "$work/out" || { echo "FAIL admin bypass warning missing"; fail=1; }
run "non-JSON answer refused" 1 production false '<html>502</html>' 0
run "API error refused" 1 production false '{"message":"API rate limit exceeded"}' 1

# A name with a slash or space is sent URL-encoded, as one path segment.
run "name is URL-encoded" 0 "prod/eu west" false "${reviewers/\"production\"/\"prod/eu west\"}" 0
grep -qx "api repos/owner/repo/environments/prod%2Feu%20west" "$work/calls" || { echo "FAIL encoding: gh called as: $(cat "$work/calls")"; fail=1; }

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
# One gate, with the reviewers check: an inline job naming the Environment
# passes when the Environment is missing or has no reviewers.
gate = wf["jobs"]["approval"]
if gate.get("uses") != "./.github/workflows/approval-gate.yml":
    errors.append("the approval job must call approval-gate.yml, not gate inline")
# A permission the caller does not grant fails every run at load time.
if gate.get("permissions") != {}:
    errors.append("the approval job must hold no permissions")
if (gate.get("secrets") or {}).get("environment_read_token") != "${{ secrets.environment_read_token }}":
    errors.append("the approval job must pass environment_read_token through")
gate_wf = yaml.safe_load(open(sys.argv[1].replace("deploy.yml", "approval-gate.yml"), encoding="utf-8"))
for name, job in gate_wf["jobs"].items():
    if job.get("permissions") != {}:
        errors.append(f"approval-gate.yml job {name} must hold no permissions")
if gate.get("if") != "${{ inputs.require_approval }}":
    errors.append("the approval job must run only with require_approval")
if (gate.get("with") or {}).get("environment") != "${{ inputs.environment }}":
    errors.append("the approval job must pass environment through")
if "allow_unprotected" in (gate.get("with") or {}):
    errors.append("deploy.yml must not skip the reviewers check")
cond = wf["jobs"]["deploy"]["if"]
for part in ("!cancelled()", "needs.approval.result == 'success'", "needs.approval.result == 'skipped' && !inputs.require_approval"):
    if part not in cond:
        errors.append(f"deploy if: lacks {part!r}")
for e in errors:
    print(f"FAIL deploy.yml: {e}")
sys.exit(1 if errors else 0)
PY

exit "$fail"
