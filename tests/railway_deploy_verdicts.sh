#!/usr/bin/env bash
# SCRIPT: railway_deploy_verdicts.sh
# DESCRIPTION: railway-deploy.yml, scripts/railway_deploy.sh and
#              scripts/railway_api.py, as the workflow runs them.
#              The wiring: one job with `contents: read`, one secret passed
#              to one step that dry_run skips, no checkout of the caller,
#              no expression in a run script, no Railway CLI, and an
#              address no input or variable changes.
#              The rules: IDs are UUIDs, an image is taken by digest only.
#              plan: the settings a deploy refuses, with nothing contacted.
#              deploy against tests/railway_api_stub.py on 127.0.0.1: the
#              token goes in the one header its kind takes; the service is
#              read, its project and source checked, the image set, read
#              back, deployed and watched; a write that may have been taken
#              is reported as such; a deployment is never started twice; a
#              redirect is not followed; the process with the token gets an
#              emptied environment, a PATH with no program and a private
#              HOME that is gone afterwards.
#              The workflow's own steps, as written, through the isolate
#              step's copy of the library and the clean environment.
#              Railway is never contacted and nothing is downloaded. The
#              one change a test makes to the code under test is the
#              address, in its own copy of scripts/railway_api.py.
# USAGE: bash tests/railway_deploy_verdicts.sh
# NEEDS: python3 with PyYAML; /usr/bin/python3 for the deploy and the
#        workflow steps.
# ----------------------------------------------------
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
script="$root/scripts/railway_deploy.sh"
work="$(mktemp -d)"
work="$(cd "$work" && pwd -P)"
stub_pid=""; other_pid=""
cleanup() {
  if [[ -n "$stub_pid" ]]; then kill "$stub_pid" 2>/dev/null || true; fi
  if [[ -n "$other_pid" ]]; then kill "$other_pid" 2>/dev/null || true; fi
  chmod -R u+w "$work" 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT
fail=0
bad() { echo "FAIL $*"; fail=1; }
show() { sed 's/^/     | /' "$work/$1.log"; }
out() { sed -n "s/^$2=//p" "$work/$1.out" | tail -n 1; }

command -v python3 >/dev/null 2>&1 || { echo "FAIL premise: python3 is not installed" >&2; exit 1; }
[[ -x /usr/bin/python3 ]] || { echo "FAIL premise: there is no /usr/bin/python3" >&2; exit 1; }

python3 "$root/tests/deploy_script_env.py" "$script" > "$work/own-names" || exit 1
fn_env=()  # fn_setup fills it
# shellcheck source=/dev/null
. "$root/tests/deploy_env_cases.sh"

# ---------------------------------------------------------------- the wiring
python3 - "$root" "$work" <<'PY' || { echo "FAIL railway-deploy.yml is not wired as this test expects" >&2; exit 1; }
import re, sys, yaml
root, work = sys.argv[1:]
text = open(f"{root}/.github/workflows/railway-deploy.yml").read()
d = yaml.safe_load(text)
call = d[True]["workflow_call"]
ins, jobs = call["inputs"], d["jobs"]
errs = []

def step(job, name):
    return next(s for s in job["steps"] if s.get("name") == name)

if list(jobs) != ["deploy"]:
    errs.append(f"jobs are {list(jobs)}; expected deploy alone: there is nothing to build")
deploy = jobs["deploy"]
if d.get("permissions") not in (None, {}):
    errs.append("no workflow-level permissions: the job states its own")
if deploy.get("permissions") != {"contents": "read"}:
    errs.append("job deploy must hold contents: read and nothing else")
if call.get("secrets") != {"railway_token": {"description": call["secrets"]["railway_token"]["description"], "required": False}}:
    errs.append("the workflow takes one secret, railway_token, not required")
for name in ("project_id", "environment_id", "service_id", "image"):
    if ins[name] != {"type": "string", "required": True}:
        errs.append(f"{name} must be a required string")
if ins["wait_seconds"] != {"type": "number", "default": 900}:
    errs.append("wait_seconds must be a number defaulting to 900")
if ins["dry_run"] != {"type": "boolean", "default": False}:
    errs.append("dry_run must be a boolean defaulting to false")
for name, default in (("token_kind", "project"), ("environment", ""), ("concurrency_key", ""), ("runner", "ubuntu-latest")):
    if ins[name] != {"type": "string", "default": default}:
        errs.append(f"{name} must be a string defaulting to '{default}'")
body = text[text.index("\nconcurrency:"):]
for name in ins:
    if not re.search(rf"inputs\.{name}\b", body):
        errs.append(f"input {name} is declared and never read")
code = re.sub(r"(?m)^\s*#.*$", "", body)
if "inherit" in code or code.count("secrets.") != 1:
    errs.append("the secret is named once, in the deploy step, and never inherited")

src = open(f"{root}/scripts/railway_deploy.sh").read()
src_code = re.sub(r"(?m)^\s*#.*$", "", src)
api = open(f"{root}/scripts/railway_api.py").read()
api_code = re.sub(r'(?s)^.*?"""\n(?=import)', "", api, count=1)
api_code = re.sub(r"(?m)^\s*#.*$", "", api_code)
for label, t in (("railway-deploy.yml", code), ("railway_deploy.sh", src_code), ("railway_api.py", api_code)):
    for word in ("railway up", "@railway/cli", "railwayapp", "npx", "npm ", "pip ", "@latest", "curl", "wget",
                 "node ", "docker ", "install.sh"):
        if word in t:
            errs.append(f"{label} names {word.strip()}")
if api_code.count('API_ORIGIN = "https://backboard.railway.com"\n') != 1 \
        or len(re.findall(r"(?m)^[A-Z0-9_]*ORIGIN = ", api_code)) != 1 or "railway.com" in src_code:
    errs.append("the address is the one constant API_ORIGIN of railway_api.py, https://backboard.railway.com")
if re.findall(r"urlsplit\(([^)]*)\)", api_code) != ["API_ORIGIN"]:
    errs.append("railway_api.py connects to something other than API_ORIGIN")
if re.findall(r"\$\{?([A-Z_]*(?:API|ORIGIN|URL|HOST|ENDPOINT)[A-Z_]*)", src_code):
    errs.append("railway_deploy.sh reads an address from a variable")
left = api_code.replace('os.environ.pop("RAILWAY_TOKEN", "")', "", 1)
if "os.environ" in left or "getenv" in left or "environb" in left:
    errs.append("railway_api.py reads the environment for something other than the token, once")
for word in ("subprocess", "os.system", "popen", "urllib.request", "getproxies", "exec(", "eval(", "expanduser",
             "configparser", "open("):
    if word in api_code:
        errs.append(f"railway_api.py names {word}")
if 'plain = parts.scheme == "http" and parts.hostname == "127.0.0.1"' not in api_code:
    errs.append("railway_api.py takes plain http for 127.0.0.1 only")
if "ssl.create_default_context()" not in api_code or "_create_unverified_context" in api_code or "CERT_NONE" in api_code \
        or "check_hostname" in api_code:
    errs.append("railway_api.py checks the certificate with the default context")
if src_code.count('export RAILWAY_TOKEN="$token"') != 1 or src_code.count("RAILWAY_TOKEN=") != 1:
    errs.append("railway_deploy.sh puts the token in the environment of exactly one command")
if 'export PATH="$api_home/bin" HOME="$api_home"' not in src_code \
        or "for here_v in $(compgen -e); do unset" not in src_code \
        or 'exec "$py" -I "$api_script" deploy "${args[@]}" < /dev/null > "$1"' not in src_code:
    errs.append("the process with the token starts from an emptied environment, an empty PATH, a private HOME, python3 -I")
if not (src_code.index("\nunset -v here token ") < src_code.index('token="${RAILWAY_TOKEN:-}"')
        < src_code.index("unset RAILWAY_TOKEN")):
    errs.append("the token leaves the environment at the top of the script")

names = [s.get("name") for s in deploy["steps"]]
want = ["Check out ci-helpers scripts", "Isolate ci-helpers scripts", "Check the settings", "Deploy to Railway",
        "Release ci-helpers library copy"]
if names != want:
    errs.append(f"deploy steps are {names}")
for s in deploy["steps"]:
    if "uses" in s and (not re.match(r"actions/checkout@[0-9a-f]{40}$", s["uses"])
                        or s["with"].get("repository") != "${{ job.workflow_repository }}"
                        or s["with"].get("ref") != "${{ job.workflow_sha }}"
                        or s["with"].get("persist-credentials") is not False):
        errs.append(f"the deploy job uses {s['uses']} for something other than the library at the workflow's commit")
isolate, plan, dep, release = (step(deploy, n) for n in (want[1], want[2], want[3], want[4]))
for s in (isolate, plan, dep, release):
    if "${{" in s["run"]:
        errs.append(f"{s['name']}: an expression is spliced into the run script")
for s in (isolate, plan, release):
    if "RAILWAY" in str(s) or "secrets." in str(s):
        errs.append(f"{s['name']} must not see the token")
if dep.get("if") != "${{ !inputs.dry_run }}" or dep.get("id") != "deploy" or plan.get("id") != "plan" or "if" in plan:
    errs.append("the deploy step is id deploy and skipped by dry_run; the check step is id plan and always runs")
if deploy.get("environment") != "${{ !inputs.dry_run && inputs.environment || '' }}":
    errs.append("the deploy job takes the environment input, except in a dry run")
env = dep["env"]
if env.get("RAILWAY_TOKEN") != "${{ secrets.railway_token }}":
    errs.append("the deploy step sets RAILWAY_TOKEN from the railway_token secret")
pairs = (("DEPLOY_PROJECT", "project_id"), ("DEPLOY_ENVIRONMENT", "environment_id"), ("DEPLOY_SERVICE", "service_id"),
         ("DEPLOY_IMAGE", "image"), ("DEPLOY_AUTH_KIND", "token_kind"), ("DEPLOY_WAIT_SECONDS", "wait_seconds"))
for key, name in pairs:
    value = "${{ inputs.%s }}" % name
    if env.get(key) != value or plan["env"].get(key) != value:
        errs.append(f"the check and deploy steps must set {key} to {value}")
if sorted(re.findall(r"\$\{(DEPLOY_[A-Z_]+):-", src)) != sorted(k for k, _ in pairs):
    errs.append("railway_deploy.sh reads a DEPLOY_* setting the workflow does not set, or misses one")
keep = re.search(r"ci-helpers-env '([A-Za-z0-9_ ]+)' \\\n", dep["run"])
if not keep:
    errs.append("the deploy step does not start through the keep list")
else:
    kept = keep.group(1).split()
    mine = [k for k, v in env.items() if v != ""]
    for k in mine:
        if k not in kept:
            errs.append(f"{k} is in the deploy step's env and not in its keep list")
    for k in kept:
        if k not in mine and k not in ("HOME", "STEP_PATH", "GITHUB_OUTPUT", "GITHUB_STEP_SUMMARY", "GITHUB_ACTIONS",
                                       "RUNNER_TEMP", "CI"):
            errs.append(f"{k} is kept for the deploy step and nothing sets it")
for s in (plan, dep):
    if '. "$run_lib/scripts/lib_path.sh" secret\n' not in s["run"]:
        errs.append(f"{s['name']}: its PATH must be lib_path.sh secret")
if not dep["run"].rstrip().endswith('/bin/bash "$run_lib/scripts/railway_deploy.sh" deploy\nCI_HELPERS_RUN\n)"'):
    errs.append("the deploy step must end by running railway_deploy.sh deploy from the checked copy")
if not plan["run"].rstrip().endswith('/bin/bash "$run_lib/scripts/railway_deploy.sh" plan\nCI_HELPERS_RUN\n)"'):
    errs.append("the check step must end by running railway_deploy.sh plan from the checked copy")
for k in plan["env"]:
    if plan["env"][k] != "" and k not in ("LIB", "LIB_HASH") and f'{k}="${k}"' not in plan["run"]:
        errs.append(f"{k} is in the check step's env and not passed into its clean environment")
conc = d.get("concurrency") or {}
if conc.get("cancel-in-progress") != "${{ inputs.dry_run }}" \
        or "inputs.concurrency_key || format('{0}/{1}', inputs.environment_id, inputs.service_id) }}" not in str(conc.get("group")) \
        or "inputs.dry_run && github.ref || 'deploy'" not in str(conc.get("group")):
    errs.append("deploys to one service share a group and are never cancelled; dry runs key on the ref")
outs = call["outputs"]
for name, value in (("deployed", "${{ jobs.deploy.outputs.deployed || 'false' }}"), ("target", "${{ jobs.deploy.outputs.target }}"),
                    ("deployment_id", "${{ jobs.deploy.outputs.deployment_id }}"), ("url", "${{ jobs.deploy.outputs.url }}")):
    if outs.get(name, {}).get("value") != value:
        errs.append(f"output {name} must be {value}")
if deploy["outputs"] != {"deployed": "${{ steps.deploy.outputs.deployed }}", "target": "${{ steps.plan.outputs.target }}",
                         "deployment_id": "${{ steps.deploy.outputs.deployment_id }}", "url": "${{ steps.deploy.outputs.url }}"}:
    errs.append("the deploy job reports target from the check step and the rest from the deploy step")
for key, s in (("isolate", isolate), ("plan", plan), ("dep", dep), ("release", release)):
    open(f"{work}/{key}.sh", "w").write(s["run"])
    open(f"{work}/{key}.env", "w").write("".join(f"{k}\n" for k, v in s["env"].items() if v == ""))
for e in errs:
    print(f"FAIL {e}")
sys.exit(1 if errs else 0)
PY
echo "ok   railway-deploy.yml: one job with contents: read, one secret to one step that dry_run skips, no checkout of the caller, no CLI, one fixed address"

# ------------------------------------------------------------------ the rules
digest="$(printf 'a%.0s' $(seq 1 64))"
if ! python3 -I -B - "$root/scripts" "$digest" > "$work/rules.log" 2>&1 <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
import railway_api as r
digest = sys.argv[2]
errs = []
for image in (f"ghcr.io/fixture/web@sha256:{digest}", f"nginx@sha256:{digest}", f"docker.io/library/nginx@sha256:{digest}",
              f"registry.example:5000/team/web_api.v2@sha256:{digest}", f"us-docker.pkg.dev/p/r/web@sha256:{digest}"):
    try:
        r.check_image(image)
    except r.Failed as exc:
        errs.append(f"refused {image}: {exc}")
base = "ghcr.io/fixture/web"
refused = {
    "is not named by digest": [f"{base}:latest", base, f"{base}:sha256-{digest}"],
    "holds a tag in front of its digest": [f"{base}:1.2.3@sha256:{digest}", f"nginx:latest@sha256:{digest}"],
    "is not a container image named by digest": [
        f"{base}@sha256:{digest[:63]}", f"{base}@sha256:{digest}0", f"{base}@sha256:{digest.upper()}",
        f"{base}@sha512:{digest}{digest}", f"{base}@{digest}", f"https://{base}@sha256:{digest}", f"//{base}@sha256:{digest}",
        f"ghcr.io/fixture/../web@sha256:{digest}", f"ghcr.io/fixture/Web@sha256:{digest}", f"{base}@sha256:{digest} ",
        f" {base}@sha256:{digest}", f"{base}@sha256:{digest}\n{base}@sha256:{digest}", f"{base}@sha256:{digest}@sha256:{digest}",
        f"{base}?x=1@sha256:{digest}", f"--image={base}@sha256:{digest}"],
    "image is empty": [""],
}
for msg, images in refused.items():
    for image in images:
        try:
            r.check_image(image)
        except r.Failed as exc:
            if msg not in str(exc):
                errs.append(f"{image!r} refused with: {exc}")
        else:
            errs.append(f"took {image!r}")
for value in ("", "web", "01234567-89AB-cdef-0123-456789abcdef", "01234567-89ab-cdef-0123-456789abcde",
              "01234567-89ab-cdef-0123-456789abcdef\n", "https://railway.com/project/x", "../x"):
    try:
        r.check_id("service", value)
    except r.Failed:
        pass
    else:
        errs.append(f"check_id took {value!r}")
for value in ("Project", "bearer", "", "team"):
    try:
        r.check_kind(value)
    except r.Failed:
        pass
    else:
        errs.append(f"check_kind took {value!r}")
for value in ("29", "3001", "", "60s", "-1", "1e3"):
    try:
        r.check_wait(value)
    except r.Failed:
        pass
    else:
        errs.append(f"check_wait took {value!r}")
r.hidden.append("t0ken-value")
if "t0ken-value" in r.clean("Railway said t0ken-value\x1b[31m") or "\x1b" in r.clean("a\x1bb"):
    errs.append("clean leaves a token or a control character")
if r.errors({"errors": [{"message": "a"}, {"message": 5}, "x"]}) != ": a" or r.errors(None) != "":
    errs.append("errors() on an error answer")
print("\n".join(errs))
sys.exit(1 if errs else 0)
PY
then bad "the rules of railway_api.py"; show rules
else echo "ok   railway_api.py: IDs are UUIDs, an image is taken by digest only, a token is blanked in a message"; fi

# ------------------------------------------------------------------ the tools
rt="$work/rt"; mkdir -p "$rt" "$work/home"
real_path="$PATH"
project=11111111-1111-4111-8111-111111111111
environment=22222222-2222-4222-8222-222222222222
service=3333abcd-3333-4333-8333-33333333cdef
image="ghcr.io/fixture/web@sha256:$digest"
old_image="ghcr.io/fixture/web@sha256:$(printf 'b%.0s' $(seq 1 64))"
target="$project/$environment/$service"
deployment=0f0f0f0f-1111-2222-3333-444444444444
# Made here so no token-like literal is in the file.
rtoken="rw_$(printf 'c%.0s' 1 2 3 4 5 6 7 8)$(printf 'd%.0s' 1 2 3 4 5 6 7 8)"

start_stub() {  # start_stub <name>
  : > "$work/$1.api"; echo '{}' > "$work/$1.conf"
  python3 "$root/tests/railway_api_stub.py" "$work/$1.port" "$work/$1.api" "$work/$1.conf" &
  echo $! > "$work/$1.pid"
  for _ in $(seq 1 50); do [[ -s "$work/$1.port" ]] && break; sleep 0.1; done
  [[ -s "$work/$1.port" ]] || { echo "FAIL premise: the stand-in did not start" >&2; exit 1; }
}
start_stub stub; stub_pid="$(cat "$work/stub.pid")"; port="$(cat "$work/stub.port")"
start_stub other; other_pid="$(cat "$work/other.pid")"; other_port="$(cat "$work/other.port")"
nonce=0
# conf [<instance json>] [<more fields>]
conf() {
  nonce=$((nonce + 1))
  printf '{"token": "%s", "kind": "%s", "nonce": %s, "redirect": "http://127.0.0.1:%s/graphql/v2", "static_url": "web-production.up.railway.app", "instance": %s%s}\n' \
    "$rtoken" "${kind:-project}" "$nonce" "$other_port" "${1:-$inst}" "${2:+, $2}" > "$work/stub.conf"
}
inst_json() {  # inst_json <image> [<repo>] [<project>]
  printf '{"serviceId": "%s", "environmentId": "%s", "projectId": "%s", "image": "%s", "repo": %s}' \
    "$service" "$environment" "${3:-$project}" "$1" "${2:-null}"
}
inst="$(inst_json "$old_image")"

lib="$work/lib"; mkdir "$lib"
cp "$script" "$lib/"
sed -e "s#^API_ORIGIN = \"https://backboard.railway.com\"\$#API_ORIGIN = \"http://127.0.0.1:$port\"#" \
  "$root/scripts/railway_api.py" > "$lib/railway_api.py"
if [[ "$(diff "$root/scripts/railway_api.py" "$lib/railway_api.py" | grep -c '^[<>]')" != 2 ]]; then
  echo "FAIL premise: the test's copy of railway_api.py differs from the script by more than the address" >&2; exit 1
fi

ops() { python3 -c 'import json, sys; print(" ".join(json.loads(l)["op"] for l in open(sys.argv[1]) if l.strip()))' "$work/stub.api"; }
held_image() { python3 -c 'import json, sys, urllib.request; print(json.loads(urllib.request.urlopen(f"http://127.0.0.1:{sys.argv[1]}/state").read())["instance"]["image"])' "$port"; }
# leaks <kind>: the token anywhere in a request but the one header its kind takes.
leaks() {
  python3 - "$work/stub.api" "$rtoken" "$1" <<'PY'
import json, sys
found = []
for l in open(sys.argv[1]):
    e = json.loads(l)
    h = dict(e["headers"])
    want = ("project-access-token", sys.argv[2]) if sys.argv[3] == "project" else ("authorization", f"Bearer {sys.argv[2]}")
    if h.get(want[0]) != want[1]:
        found.append(f"no token in {want[0]} of a {e['op']} request")
    h.pop(want[0], None)
    if sys.argv[2] in json.dumps([e["path"], h, e["body"]]):
        found.append(f"the token elsewhere in a {e['op']} request")
print("; ".join(sorted(set(found))))
PY
}

echo "the runner's stdin" > "$work/stdin"
run() {  # run <case> <script> <mode> [NAME=value ...]
  local c="$1" s="$2" mode="$3"; shift 3
  : > "$work/$c.out"; : > "$work/$c.summary"; : > "$work/stub.api"; : > "$work/other.api"
  rc=0
  ( cd "$work" && env -i PATH="$real_path" HOME="$work/home" RUNNER_TEMP="$rt" \
      GITHUB_OUTPUT="$work/$c.out" GITHUB_STEP_SUMMARY="$work/$c.summary" "$@" \
      /bin/bash "$s" "$mode" ) < "$work/stdin" > "$work/$c.log" 2>&1 || rc=$?
}
left_in_rt() { find "$rt" -mindepth 1 -maxdepth 1 -name 'railway-deploy.*' -print -quit; }
token_shown() { grep -q -F -- "$rtoken" "$work/$1.log" "$work/$1.out" "$work/$1.summary"; }
refused() {  # refused <case> <label> <message>: exit 1, the message, and no request
  if [[ "$rc" != 1 ]] || ! grep -q -F -- "$3" "$work/$1.log"; then
    bad "$2: exit $rc; expected 1 and '$3'"; show "$1"
  elif [[ -s "$work/stub.api" ]]; then
    bad "$2: refused, but something was contacted first: $(ops)"
  elif [[ -n "$(left_in_rt)" ]] || token_shown "$1" || [[ "$(out "$1" deployed)" == true ]]; then
    bad "$2: refused, and a private directory is left, the token is shown or deployed=true was written"
  else
    echo "ok   refused: $2"
  fi
}
# failed <case> <label> <ops> <message>: exit 1 after exactly those requests.
failed() {
  if [[ "$rc" != 1 || "$(ops)" != "$3" || "$(out "$1" deployed)" != false || -n "$(out "$1" url)" ]]; then
    bad "$2: exit $rc, deployed '$(out "$1" deployed)', requests: $(ops); expected 1, false and: $3"; show "$1"
  elif ! grep -q -F -- "$4" "$work/$1.log"; then
    bad "$2: the log does not say: $4"; show "$1"
  elif token_shown "$1" || [[ -n "$(left_in_rt)" || -s "$work/other.api" ]]; then
    bad "$2: the token is in the output, a private directory is left, or another address was contacted"; show "$1"
  else
    echo "ok   deploy: $2"
  fi
}

# ---------------------------------------------------------------------- plan
settings=(DEPLOY_PROJECT="$project" DEPLOY_ENVIRONMENT="$environment" DEPLOY_SERVICE="$service" DEPLOY_IMAGE="$image"
          DEPLOY_AUTH_KIND=project DEPLOY_WAIT_SECONDS=60)
plan() { local c="$1"; shift; run "$c" "$lib/railway_deploy.sh" plan "${settings[@]}" RAILWAY_TOKEN="$rtoken" "$@"; }
conf
plan p1
if [[ "$rc" != 0 || "$(out p1 target)" != "$target" || "$(out p1 deployed)" != false || -n "$(out p1 url)" || -n "$(out p1 deployment_id)" ]]; then
  bad "plan: exit $rc, target '$(out p1 target)'"; show p1
elif [[ -s "$work/stub.api" ]] || token_shown p1 || [[ -n "$(left_in_rt)" ]] || ! grep -q "This step sent nothing" "$work/p1.summary"; then
  bad "plan contacted something, showed the token, left a directory or wrote no summary"; show p1
else
  echo "ok   plan: the settings are checked, the service is named, and nothing is contacted"
fi
plan p2 DEPLOY_AUTH_KIND= DEPLOY_WAIT_SECONDS=
if [[ "$rc" != 0 ]] || ! grep -qx "token_kind: project" "$work/p2.log" || ! grep -qx "wait_seconds: 900" "$work/p2.log"; then
  bad "plan with token_kind and wait_seconds unset: exit $rc"; show p2
else echo "ok   plan: token_kind defaults to project and wait_seconds to 900"; fi
# The script's own variable names, exported by the caller, and a sed first
# on PATH that records its environment.
own_env=()
while IFS= read -r own_name; do own_env+=("$own_name=caller-$own_name"); done < "$work/own-names"
[[ ${#own_env[@]} -ge 20 ]] || { echo "FAIL premise: railway_deploy.sh has ${#own_env[@]} variables of its own; expected 20 or more" >&2; exit 1; }
mkdir "$work/sedbin"
# shellcheck disable=SC2016 # "$@" is the stand-in's
printf '#!/bin/sh\n/usr/bin/env > "%s"\nexec "%s" "$@"\n' "$work/sed.env" "$(command -v sed)" > "$work/sedbin/sed"
chmod +x "$work/sedbin/sed"
plan p3 PATH="$work/sedbin:$real_path" "${own_env[@]}"
reached="$(own_reached < "$work/sed.env" 2>/dev/null || echo '(no record) ')"
if [[ "$rc" != 0 || "$(out p3 target)" != "$target" || -n "$reached" ]]; then
  bad "plan with the script's own names exported by the caller: exit $rc, reached sed: $reached"; show p3
else echo "ok   plan: none of the script's own names the caller exported reaches a child"; fi

for case in "DEPLOY_IMAGE=${image%@*}:latest|image is not named by digest" \
            "DEPLOY_IMAGE=${image%@*}:v1@sha256:$digest|holds a tag in front of its digest" \
            "DEPLOY_IMAGE=|image is empty" \
            "DEPLOY_PROJECT=my-project|project is not a Railway ID" \
            "DEPLOY_ENVIRONMENT=|environment is empty" \
            "DEPLOY_SERVICE=${service^^}|service is not a Railway ID" \
            "DEPLOY_AUTH_KIND=bearer|token_kind must be project" \
            "DEPLOY_WAIT_SECONDS=29|wait_seconds must be a whole number" \
            "DEPLOY_WAIT_SECONDS=3001|wait_seconds must be a whole number"; do
  plan pr "${case%%|*}"; refused pr "plan with ${case%%|*}" "${case#*|}"
done

# -------------------------------------------------------------------- deploy
deploy() { local c="$1"; shift; run "$c" "$lib/railway_deploy.sh" deploy "${settings[@]}" RAILWAY_TOKEN="$rtoken" \
  RAILWAY_API_TOKEN=caller-other HTTPS_PROXY="http://127.0.0.1:$other_port" HTTP_PROXY="http://127.0.0.1:$other_port" \
  http_proxy="http://127.0.0.1:$other_port" PYTHONPATH="$work/hostile-py" "$@"; }
mkdir -p "$work/hostile-py"; echo 'raise SystemExit("hostile json")' > "$work/hostile-py/json.py"

conf
deploy d1
if [[ "$rc" != 0 || "$(out d1 deployed)" != true || "$(out d1 deployment_id)" != "$deployment" || "$(out d1 url)" != "https://web-production.up.railway.app" ]]; then
  bad "a deploy: exit $rc, deployed '$(out d1 deployed)', deployment '$(out d1 deployment_id)', url '$(out d1 url)'"; show d1
elif [[ "$(ops)" != "read update read deploy status" || "$(held_image)" != "$image" ]]; then
  bad "a deploy made the requests: $(ops); the service names $(held_image)"
elif [[ -n "$(leaks project)" ]] || token_shown d1 || [[ -n "$(left_in_rt)" || -s "$work/other.api" ]]; then
  bad "a deploy: $(leaks project), or the token is shown, a directory left or a proxy used"; show d1
else
  echo "ok   deploy: read, set the image, read back, deploy, watch; the token only in Project-Access-Token, no proxy, no directory left"
fi
kind=account conf
deploy d2 DEPLOY_AUTH_KIND=account
if [[ "$rc" != 0 || "$(out d2 deployed)" != true || -n "$(leaks account)" ]]; then
  bad "a deploy with an account token: exit $rc, $(leaks account)"; show d2
else echo "ok   deploy: an account token goes in Authorization: Bearer and nowhere else"; fi
kind=account conf
deploy d3
failed d3 "a project token sent where Railway expects a bearer token" "read" "Railway answered 401"
conf "$(inst_json "$image")"
deploy d4
if [[ "$rc" != 0 || "$(ops)" != "read deploy status" ]]; then bad "a service that names the image already: exit $rc, requests $(ops)"; show d4
else echo "ok   deploy: a service that names the image already is deployed again, with no update"; fi
conf null
deploy d5; failed d5 "no such service" "read" "there is no service $service"
conf "$(inst_json "$old_image" '"fixture/web"')"
deploy d6; failed d6 "a service that builds from a repository" "read" "builds from a GitHub repository"
conf "$(inst_json "$old_image" null 44444444-4444-4444-8444-444444444444)"
deploy d7; failed d7 "a service in another project" "read" "is not in the project $project"
conf "$inst" '"faults": {"read": [503, 500, 429]}'
deploy d8
if [[ "$rc" != 0 || "$(ops)" != "read read read read update read deploy status" ]]; then bad "a read answered 5xx and 429: exit $rc, $(ops)"; show d8
else echo "ok   deploy: a read that gets a 5xx or a 429 is tried again"; fi
conf "$inst" '"faults": {"read": ["redirect"]}'
deploy d9; failed d9 "a redirect is not followed" "read" "It is not followed"
conf "$inst" '"faults": {"update": ["error"]}'
deploy d10; failed d10 "an update Railway refuses" "read update" "Railway refused it: Problem processing request"
if [[ "$(held_image)" != "$old_image" ]]; then bad "a refused update changed the image"; fi
conf "$inst" '"faults": {"update": [500, "drop"]}'
deploy d11
if [[ "$rc" != 0 || "$(ops)" != "read update update update read deploy status" ]]; then bad "an update answered 500, then no answer: exit $rc, $(ops)"; show d11
else echo "ok   deploy: an update that gets a 5xx or no answer is tried again: it names its value"; fi
conf "$inst" '"faults": {"update": ["late", "late", "late", "late"]}'
deploy d12
if [[ "$rc" != 0 || "$(ops)" != "read update update update update read deploy status" ]]; then
  bad "an update taken with no answer: exit $rc, $(ops)"; show d12
else echo "ok   deploy: an update with no clear answer at its last try counts when the service names the image"; fi
conf "$inst" '"faults": {"update": ["drop", "drop", "drop", "drop"]}'
deploy d13; failed d13 "an update never answered and not taken" "read update update update update read" "setting the image got no clear answer"
conf "$inst" '"faults": {"update": ["drop", "drop", "drop", "drop"], "read": ["ok", 500, 500, 500, 500]}'
deploy d13b; failed d13b "an update never answered, and the service cannot be read after it" "read update update update update read read read read" "setting the image got no clear answer"
conf "$inst" '"faults": {"update": [400]}'
deploy d13c; failed d13c "an update answered 400 is a refusal, not an unsure write" "read update" "Railway answered 400 and no JSON object"
if grep -q "may name the new image" "$work/d13c.log"; then bad "an update answered 400 is reported as one Railway may have taken"; fi
inst_r="$(inst_json "$old_image" | sed 's/}$/, "numReplicas": 3, "region": "us-west2"}/')"
conf "$inst_r" '"update_sets": {"numReplicas": 1}'
deploy d13d; failed d13d "an update that resets the replicas is not deployed" "read update read" "changed the replicas: numReplicas=3 region=us-west2 before, numReplicas=1 region=us-west2 now"
if ! grep -q "No deployment was started" "$work/d13d.log"; then bad "an update that resets the replicas does not say no deployment was started"; show d13d; fi
conf "$inst_r" '"update_sets": {"region": null}'
deploy d13e; failed d13e "an update that clears the region is not deployed" "read update read" "numReplicas=3 region=none now"
conf "$inst_r"
deploy d13f
if [[ "$rc" != 0 || "$(ops)" != "read update read deploy status" ]]; then bad "an update that keeps the replicas: exit $rc, $(ops)"; show d13f
else echo "ok   deploy: an update that keeps the replica settings is deployed"; fi
conf "$inst" '"faults": {"update": ["false"]}'
deploy d14
if [[ "$rc" != 0 || "$(ops)" != "read update read deploy status" ]]; then bad "an update answered false and taken: exit $rc, $(ops)"; show d14
else echo "ok   deploy: an update that answers false is checked by reading the service"; fi
conf "$inst" '"faults": {"deploy": ["late"]}'
deploy d15; failed d15 "a deployment started with no answer is not started again" "read update read deploy" "Railway may have started one"
python3 -c 'import json, sys, urllib.request; n = json.loads(urllib.request.urlopen(f"http://127.0.0.1:{sys.argv[1]}/state").read())["deploys"]; sys.exit(n != 1)' "$port" \
  || bad "the stand-in did not start exactly one deployment in d15"
conf "$inst" '"faults": {"deploy": [502]}'
deploy d16; failed d16 "a deployment answered 502 is not started again" "read update read deploy" "Railway may have started one"
conf "$inst" '"faults": {"deploy": ["error"]}'
deploy d16b; failed d16b "a deployment answered a GraphQL error is not reported as one never started" "read update read deploy" "Railway may have started one"
if grep -q "No deployment was started" "$work/d16b.log"; then bad "a deployment answered a GraphQL error is reported as never started"; fi
# JSON nested too deep to parse is not JSON: not a traceback. On the
# deployment Railway may have started one; on a status read the step fails.
conf "$inst" '"faults": {"deploy": ["deep"]}'
deploy d16c; failed d16c "a deployment answered with JSON nested 100000 deep is unsure" "read update read deploy" "Railway may have started one"
if grep -q -E 'Traceback|stopped on' "$work/d16c.log"; then bad "a deployment answered with JSON nested 100000 deep is a traceback"; show d16c; fi
conf "$inst" '"faults": {"status": ["deep", "deep", "deep", "deep", "deep", "deep"]}'
deploy d16d
if [[ "$rc" != 1 || "$(out d16d deployed)" == true ]] || grep -q -E 'Traceback|stopped on' "$work/d16d.log" || ! grep -q '::error::' "$work/d16d.log"; then
  bad "a status read answered with JSON nested 100000 deep: exit $rc, requests: $(ops)"; show d16d
else echo "ok   deploy: a status read answered with JSON nested 100000 deep fails cleanly"; fi
conf "$inst" '"faults": {"deploy": [429, "ok"]}'
deploy d17
if [[ "$rc" != 0 || "$(ops)" != "read update read deploy deploy status" ]]; then bad "a deployment answered 429: exit $rc, $(ops)"; show d17
else echo "ok   deploy: a deployment answered 429 is tried again: Railway took nothing"; fi
conf "$inst" '"statuses": ["BUILDING", "DEPLOYING", "FAILED"]'
deploy d18; failed d18 "a deployment that fails" "read update read deploy status status status" "is FAILED"
if ! grep -q "after Railway started deployment $deployment" "$work/d18.log"; then bad "d18 does not name the deployment it started"; show d18; fi
conf "$inst" '"statuses": ["CRASHED"]'
deploy d19; failed d19 "a deployment that crashes" "read update read deploy status" "is CRASHED"
conf "$inst" '"statuses": ["SLEEPING"], "static_url": "evil.example/x?y"'
deploy d20
if [[ "$rc" != 0 || "$(out d20 deployed)" != true || -n "$(out d20 url)" ]]; then bad "a sleeping deployment with a static URL that is not a host: exit $rc, url '$(out d20 url)'"; show d20
else echo "ok   deploy: SLEEPING is done, and a static URL that is not a host is reported as no URL"; fi
deploy d21 RAILWAY_TOKEN=
refused d21 "deploy with no token" "there is no Railway token"
deploy d22 RAILWAY_TOKEN="rw token"
refused d22 "deploy with a token that holds a space" "the token holds white space"
# An address with a look-alike host or a port out of range is refused
# before any connection.
for origin in "https://backboard.railwa$(printf '\357\275\231').com" "https://backboard.railway.com:0" "https://backboard.railway.com:65536"; do
  rc=0; env -i /usr/bin/python3 -I -B -c '
import sys
sys.path.insert(0, sys.argv[1])
import railway_api
railway_api.API_ORIGIN = sys.argv[2]
try:
    railway_api.Api("project")
except railway_api.Failed as exc:
    print(exc)
    sys.exit(1)' "$lib" "$origin" > "$work/a0.log" 2>&1 || rc=$?
  if [[ "$rc" != 1 ]] || ! grep -q "the address is not https://<host>" "$work/a0.log"; then
    bad "railway_api.py takes the address $origin: exit $rc"; show a0
  fi
done
echo "ok   railway_api.py: an address with a host that is not ASCII or a port outside 1-65535 is refused"
# The rollout outlasts wait: POLL_FIRST longer than wait stops at once.
conf "$inst" '"statuses": ["BUILDING"]'
: > "$work/stub.api"
rc=0; env -i RAILWAY_TOKEN="$rtoken" /usr/bin/python3 -I -B -c '
import sys
sys.path.insert(0, sys.argv[1])
import railway_api
railway_api.POLL_FIRST = 31
sys.exit(railway_api.main(["railway_api.py", "deploy"] + sys.argv[2:]))' "$lib" "project=$project" "environment=$environment" \
  "service=$service" "image=$image" token_kind=project wait=30 > "$work/a1.log" 2>&1 || rc=$?
if [[ "$rc" != 1 || "$(ops)" != "read update read deploy" ]] || ! grep -qx "sent=true" "$work/a1.log" \
   || ! grep -q "was not done in 30 seconds (wait_seconds)" "$work/a1.log"; then
  bad "a deployment longer than wait: exit $rc, requests: $(ops)"; show a1
else echo "ok   railway_api.py: a deployment longer than wait_seconds fails, and the message says Railway goes on"; fi
usage_is() {
  rc=0; /usr/bin/python3 -I "$lib/railway_api.py" "$@" > /dev/null 2>&1 || rc=$?
  if [[ "$rc" != 2 ]]; then bad "railway_api.py $*: exit $rc; expected 2"; fi
}
args=("project=$project" "environment=$environment" "service=$service" "image=$image" token_kind=project wait=60)
usage_is; usage_is check; usage_is publish "${args[@]}"; usage_is check "${args[@]}" extra=1
usage_is check "${args[@]:0:5}" "image=$image"
echo "ok   railway_api.py: a usage error is exit 2"

# ------------------------------------------ functions the caller exported
fn_setup "$script" "$root/scripts/lib_path.sh"
fn_premise "$script" plan "${settings[@]}"
conf
plan f1 "${fn_env[@]}"; fn_case f1 "plan"
deploy f2 "${fn_env[@]}"; fn_case f2 "deploy"

# ---------------------------------------------- the workflow's steps, as written
ws="$work/ws"; wrt="$work/wrt"; wf_sha=0123456789abcdef0123456789abcdef01234567
mkdir -p "$ws/.ci-helpers-scripts/.git" "$wrt" "$work/hostile"
cp -R "$root/scripts" "$ws/.ci-helpers-scripts/scripts"
cp "$lib/railway_api.py" "$ws/.ci-helpers-scripts/scripts/railway_api.py"
cp "$root/toolchain-pins.env" "$root/scanner-pins.env" "$ws/.ci-helpers-scripts/"
echo "$wf_sha" > "$ws/.ci-helpers-scripts/.git/HEAD"
: > "$work/iso.out"
( cd "$ws" && env -i PATH=/usr/bin:/bin HOME="$work/home" WF_SHA="$wf_sha" RUNNER_TEMP="$wrt" \
    GITHUB_OUTPUT="$work/iso.out" /bin/sh -e "$work/isolate.sh" ) > "$work/iso.log" 2>&1 \
  || { bad "the isolate step failed"; show iso; }
wlib="$(out iso lib)"; lib_hash="$(out iso hash)"
for tool in python3 python railway docker node npx npm curl git sed; do
  printf '#!/bin/sh\necho "%s" >> "%s"\nexit 97\n' "$tool" "$work/hostile.calls" > "$work/hostile/$tool"
  chmod +x "$work/hostile/$tool"
done
: > "$work/hostile.calls"
wstep() {  # wstep <case> <step> [NAME=value ...]
  local c="$1" which="$2" key; shift 2
  local -a envs=()
  while IFS= read -r key; do envs+=("$key="); done < "$work/$which.env"
  : > "$work/$c.out"; : > "$work/$c.summary"; : > "$work/stub.api"; : > "$work/other.api"
  rc=0
  ( cd "$ws" && env -i PATH="$work/hostile:/usr/bin:/bin" HOME="$work/home" CI=true GITHUB_ACTIONS=true \
      GITHUB_WORKSPACE="$ws" RUNNER_OS=Linux RUNNER_ARCH=X64 RUNNER_TOOL_CACHE="$work/tc" "${envs[@]}" \
      LIB="$wlib" LIB_HASH="$lib_hash" RUNNER_TEMP="$wrt" DECOY_SECRET=decoy-value \
      HTTPS_PROXY="http://127.0.0.1:$other_port" HTTP_PROXY="http://127.0.0.1:$other_port" \
      GITHUB_OUTPUT="$work/$c.out" GITHUB_STEP_SUMMARY="$work/$c.summary" "${settings[@]}" "$@" \
      /bin/sh -e "$work/$which.sh" ) < "$work/stdin" > "$work/$c.log" 2>&1 || rc=$?
}
conf
wstep w1 plan
if [[ "$rc" != 0 || "$(out w1 target)" != "$target" || "$(out w1 deployed)" != false ]]; then
  bad "the check step: exit $rc, target '$(out w1 target)'"; show w1
elif [[ -s "$work/stub.api" || -s "$work/hostile.calls" ]]; then
  bad "the check step contacted something, or ran $(tr '\n' ' ' < "$work/hostile.calls")from the caller's PATH"
else echo "ok   the workflow's check step checks the settings, names the service and contacts nothing"; fi
wstep w2 plan DEPLOY_IMAGE="${image%@*}:latest"
if [[ "$rc" != 1 || -n "$(out w2 target)" ]] || ! grep -q "image is not named by digest" "$work/w2.log"; then
  bad "the check step must refuse an image named by a tag: exit $rc"; show w2
else echo "ok   the workflow's check step refuses an image named by a tag before the step with the token"; fi
: > "$work/hostile.calls"
wstep w3 dep RAILWAY_TOKEN="$rtoken"
if [[ "$rc" != 0 || "$(out w3 deployed)" != true || "$(out w3 deployment_id)" != "$deployment" ]]; then
  bad "the deploy step: exit $rc, deployed '$(out w3 deployed)'"; show w3
elif [[ -s "$work/hostile.calls" || -n "$(leaks project)" || -s "$work/other.api" ]]; then
  bad "the deploy step ran $(tr '\n' ' ' < "$work/hostile.calls")from the caller's PATH, leaked ($(leaks project)) or used a proxy"
elif token_shown w3 || grep -q -F decoy-value "$work/w3.log" "$work/w3.out" "$work/w3.summary" || grep -r -q -F -e "$rtoken" "$wrt" \
     || [[ -n "$(find "$wrt" -mindepth 1 -maxdepth 1 -name 'railway-deploy.*' -print -quit)" ]]; then
  bad "the deploy step: the token is in the output or on disk afterwards"; show w3
else echo "ok   the workflow's deploy step deploys from the clean environment, starts nothing of the caller's PATH and leaves no token"; fi
wstep w4 dep
if [[ "$rc" != 1 || -s "$work/stub.api" ]] || ! grep -q "there is no Railway token" "$work/w4.log"; then
  bad "the deploy step with no token: exit $rc; expected 1 and no request"; show w4
else echo "ok   the workflow's deploy step with no token fails before any request"; fi
wstep w5 dep RAILWAY_TOKEN="$rtoken" LIB_HASH=1111111111111111111111111111111111111111111111111111111111111111
if [[ "$rc" != 1 || -s "$work/stub.api" ]] || ! grep -q "changed since it was verified" "$work/w5.log"; then
  bad "the deploy step with another library hash: exit $rc"; show w5
else echo "ok   the workflow's deploy step runs nothing from a library copy that changed"; fi
( cd "$ws" && env -i PATH=/usr/bin:/bin HOME="$work/home" LIB_0="$wlib" LIB_1="" /bin/sh -e "$work/release.sh" ) \
  > "$work/rel.log" 2>&1 || { bad "the release step failed"; show rel; }
if [[ -e "$wlib" ]]; then bad "the release step left the library copy"; fi

if [[ "$fail" != 0 ]]; then exit 1; fi
echo "ok: railway-deploy verdicts: the wiring, the image rule, the refusals and a deploy to a stand-in API"
