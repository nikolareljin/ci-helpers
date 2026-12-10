#!/usr/bin/env bash
# SCRIPT: render_deploy_verdicts.sh
# DESCRIPTION: render-deploy.yml, scripts/render_deploy.sh and
#              scripts/render_api.py, as the workflow runs them.
#              The wiring: one job with `contents: read`, the key passed by
#              name to one step that dry_run skips, no checkout of the
#              caller, no expression in a run script, no Render CLI, no
#              deploy hook, and an address no input or variable changes.
#              The rules: an image is taken by digest and a commit by its
#              full SHA, exactly one of them.
#              plan: the settings a deploy refuses, with nothing contacted.
#              deploy against tests/render_api_stub.py on 127.0.0.1: no key
#              is refused before any request; the deploy names the image or
#              the commit; a deploy that fails, is replaced or outlasts
#              wait_seconds fails the step; the POST that starts a deploy
#              is sent once after no answer, a 5xx or an answer with no
#              deploy in it (sent=maybe) and again after a 429; a read is
#              tried again; a redirect is not followed; the process with
#              the key gets an emptied environment, a PATH with no program
#              and a private HOME that is gone afterwards.
#              The workflow's own steps, as written, through the isolate
#              step's copy of the library and the clean environment.
#              Render is never contacted. The one change a test makes to
#              the code under test is the Render address, in its own copy
#              of scripts/render_api.py.
# USAGE: bash tests/render_deploy_verdicts.sh
# NEEDS: python3 with PyYAML; /usr/bin/python3 for the deploy and the
#        workflow steps.
# ----------------------------------------------------
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
script="$root/scripts/render_deploy.sh"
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
python3 - "$root" "$work" <<'PY' || { echo "FAIL render-deploy.yml is not wired as this test expects" >&2; exit 1; }
import re, sys, yaml
root, work = sys.argv[1:]
text = open(f"{root}/.github/workflows/render-deploy.yml").read()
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
if call.get("secrets") is None or list(call["secrets"]) != ["render_api_key"] \
        or call["secrets"]["render_api_key"].get("required") is not False:
    errs.append("the workflow takes one secret, render_api_key, not required so a dry run needs none")
if ins["service_id"] != {"type": "string", "required": True}:
    errs.append("service_id must be a required string")
for name, default in (("image", ""), ("commit", ""), ("environment", ""), ("concurrency_key", ""), ("runner", "ubuntu-latest")):
    if ins[name] != {"type": "string", "default": default}:
        errs.append(f"{name} must be a string defaulting to '{default}'")
for name in ("dry_run", "clear_cache"):
    if ins[name] != {"type": "boolean", "default": False}:
        errs.append(f"{name} must be a boolean defaulting to false")
if ins["wait_seconds"] != {"type": "number", "default": 900}:
    errs.append("wait_seconds must be a number defaulting to 900")
body = text[text.index("\nconcurrency:"):]
for name in ins:
    if not re.search(rf"inputs\.{name}\b", body):
        errs.append(f"input {name} is declared and never read")
code = re.sub(r"(?m)^\s*#.*$", "", body)
if "inherit" in code or code.count("secrets.") != 1 or code.count("secrets.render_api_key") != 1:
    errs.append("the key is read once, by name")

src = open(f"{root}/scripts/render_deploy.sh").read()
src_code = re.sub(r"(?m)^\s*#.*$", "", src)
api = open(f"{root}/scripts/render_api.py").read()
api_code = re.sub(r'(?s)^.*?"""\n(?=import)', "", api, count=1)
api_code = re.sub(r"(?m)^\s*#.*$", "", api_code)
for label, t in (("render-deploy.yml", code), ("render_deploy.sh", src_code), ("render_api.py", api_code)):
    for word in ("render-cli", "renderctl", "render deploys", "deploy-hook", "/deploy/srv-", "npx", "npm ", "pip ",
                 "@latest", "curl", "wget", "node ", "docker "):
        if word in t:
            errs.append(f"{label} names {word.strip()}")
if api_code.count('API_ORIGIN = "https://api.render.com"\n') != 1 or len(re.findall(r"(?m)^[A-Z0-9_]*ORIGIN = ", api_code)) != 1:
    errs.append("render_api.py sets API_ORIGIN once, to https://api.render.com, and no other address")
if re.findall(r"Origin\(([^)]*)\)", api_code) != ["API_ORIGIN"]:
    errs.append("render_api.py opens a connection to something other than API_ORIGIN")
if "render.com" in src_code:
    errs.append("render_deploy.sh names a Render address")
left = api_code.replace('os.environ.pop("RENDER_API_KEY", "")', "")
if "environ" in left or "getenv" in left:
    errs.append("render_api.py reads the environment for something other than the key, once")
for word in ("subprocess", "os.system", "popen", "urllib.request", "getproxies", "exec(", "eval(", "expanduser",
             "configparser", "open("):
    if word in api_code:
        errs.append(f"render_api.py names {word}")
if 'plain = parts.scheme == "http" and parts.hostname == "127.0.0.1"' not in api_code:
    errs.append("render_api.py takes plain http for 127.0.0.1 only")
if "ssl.create_default_context()" not in api_code or "_create_unverified_context" in api_code or "CERT_NONE" in api_code \
        or "check_hostname" in api_code:
    errs.append("render_api.py checks the certificate with the default context")
if src_code.count('export RENDER_API_KEY="$api_key"') != 1 or src_code.count("RENDER_API_KEY=") != 1:
    errs.append("render_deploy.sh puts the key in the environment of exactly one command")
if 'export PATH="$api_home/bin" HOME="$api_home"' not in src_code or "for here_v in $(compgen -e); do unset" not in src_code:
    errs.append("the process with the key must start from an emptied environment with an empty PATH and a private HOME")
if 'exec "$py" -I "$api_script" deploy "${args[@]}" < /dev/null > "$1"' not in src_code:
    errs.append("render_deploy.sh must start render_api.py under python3 -I with nothing on stdin")
if not (src_code.index("\nunset -v here nl cr api_key ") < src_code.index('api_key="${RENDER_API_KEY:-}"')
        < src_code.index("unset RENDER_API_KEY")):
    errs.append("the key leaves the environment at the top of the script")
for name in ins:
    if re.search(r"(arg|flag|option|extra|token|secret|key|access|endpoint|url|origin|host|hook)", name) \
            and name != "concurrency_key":
        errs.append(f"input {name} looks like a way to pass arguments, an address or a key")

names = [s.get("name") for s in deploy["steps"]]
want = ["Check out ci-helpers scripts", "Isolate ci-helpers scripts", "Check the settings", "Deploy to Render",
        "Release ci-helpers library copy"]
if names != want:
    errs.append(f"deploy steps are {names}")
for s in deploy["steps"]:
    if "uses" in s and (not re.match(r"actions/checkout@[0-9a-f]{40}$", s["uses"])
                        or s["with"].get("repository") != "${{ job.workflow_repository }}"
                        or s["with"].get("ref") != "${{ job.workflow_sha }}"
                        or s["with"].get("persist-credentials") is not False):
        errs.append(f"the deploy job uses {s['uses']} for something other than the library at the workflow's commit")
isolate, plan, dep, release = (step(deploy, n) for n in want[1:])
for s in (isolate, plan, dep, release):
    if "${{" in s["run"]:
        errs.append(f"{s['name']}: an expression is spliced into the run script")
for s in (isolate, plan, release):
    if "RENDER_API_KEY" in str(s) or "secrets." in str(s):
        errs.append(f"{s['name']} is handed the key")
if dep.get("if") != "${{ !inputs.dry_run }}" or dep.get("id") != "deploy" or plan.get("id") != "plan" or "if" in plan:
    errs.append("the deploy step is id deploy and skipped by dry_run; the check step is id plan and always runs")
if deploy.get("environment") != "${{ !inputs.dry_run && inputs.environment || '' }}":
    errs.append("the deploy job takes the environment input, except in a dry run")
env = dep["env"]
pairs = (("DEPLOY_SERVICE_ID", "service_id"), ("DEPLOY_IMAGE", "image"), ("DEPLOY_COMMIT", "commit"),
         ("DEPLOY_CLEAR_CACHE", "clear_cache"), ("DEPLOY_WAIT_SECONDS", "wait_seconds"))
for key, name in pairs:
    value = "${{ inputs.%s }}" % name
    if env.get(key) != value or plan["env"].get(key) != value:
        errs.append(f"the check and deploy steps must set {key} to {value}")
if sorted(re.findall(r"\$\{(DEPLOY_[A-Z_]+):-", src)) != sorted(k for k, _ in pairs):
    errs.append("render_deploy.sh reads a DEPLOY_* setting the workflow does not set, or misses one")
if env.get("RENDER_API_KEY") != "${{ secrets.render_api_key }}":
    errs.append("the deploy step must set RENDER_API_KEY from secrets.render_api_key")
keep = re.search(r"ci-helpers-env '([A-Za-z0-9_ ]+)' \\\n", dep["run"])
if not keep:
    errs.append("the deploy step does not start through the keep list")
else:
    kept = keep.group(1).split()
    for k in (k for k, v in env.items() if v != ""):
        if k not in kept:
            errs.append(f"{k} is in the deploy step's env and not in its keep list")
    for k in kept:
        if k not in env and k not in ("HOME", "STEP_PATH", "GITHUB_OUTPUT", "GITHUB_STEP_SUMMARY", "GITHUB_ACTIONS",
                                      "RUNNER_TEMP", "CI"):
            errs.append(f"{k} is kept for the deploy step and nothing sets it")
for s in (plan, dep):
    if '. "$run_lib/scripts/lib_path.sh" secret\n' not in s["run"]:
        errs.append(f"{s['name']}: its PATH must be lib_path.sh secret")
if not dep["run"].rstrip().endswith('/bin/bash "$run_lib/scripts/render_deploy.sh" deploy\nCI_HELPERS_RUN\n)"'):
    errs.append("the deploy step must end by running render_deploy.sh deploy from the checked copy")
if not plan["run"].rstrip().endswith('/bin/bash "$run_lib/scripts/render_deploy.sh" plan\nCI_HELPERS_RUN\n)"'):
    errs.append("the check step must end by running render_deploy.sh plan from the checked copy")
if "exec /usr/bin/env -i " not in plan["run"]:
    errs.append("the check step must start from an emptied environment")
for k in plan["env"]:
    if plan["env"][k] != "" and k not in ("LIB", "LIB_HASH") and f'{k}="${k}"' not in plan["run"]:
        errs.append(f"{k} is in the check step's env and not passed into its clean environment")
conc = d.get("concurrency") or {}
if conc.get("cancel-in-progress") != "${{ inputs.dry_run }}" \
        or "inputs.concurrency_key || inputs.service_id }}" not in str(conc.get("group")) \
        or "inputs.dry_run && github.ref || 'deploy'" not in str(conc.get("group")) or "inputs.image" in str(conc.get("group")):
    errs.append("deploys to one service share a group and are never cancelled; dry runs key on the ref")
outs = call["outputs"]
for name in ("target", "deploy_id", "status", "url"):
    if outs.get(name, {}).get("value") != "${{ jobs.deploy.outputs.%s }}" % name:
        errs.append(f"output {name} must be jobs.deploy.outputs.{name}")
if outs.get("deployed", {}).get("value") != "${{ jobs.deploy.outputs.deployed || 'false' }}":
    errs.append("output deployed must default to false")
if deploy["outputs"] != {"deployed": "${{ steps.deploy.outputs.deployed }}", "target": "${{ steps.plan.outputs.target }}",
                         "deploy_id": "${{ steps.deploy.outputs.deploy_id }}", "status": "${{ steps.deploy.outputs.status }}",
                         "url": "${{ steps.deploy.outputs.url }}"}:
    errs.append("the deploy job reports target from the check step and the rest from the deploy step")
for key, s in (("isolate", isolate), ("plan", plan), ("dep", dep), ("release", release)):
    open(f"{work}/{key}.sh", "w").write(s["run"])
    open(f"{work}/{key}.env", "w").write("".join(f"{k}\n" for k, v in s["env"].items() if v == ""))
for e in errs:
    print(f"FAIL {e}")
sys.exit(1 if errs else 0)
PY
echo "ok   render-deploy.yml: one job, contents: read, the key by name to one step that dry_run skips, no checkout of the caller, no CLI or hook, and one fixed address"

# ------------------------------------------------------------------ the rules
digest="$(printf 'a%.0s' $(seq 1 64))"
if ! python3 -I -B - "$root/scripts" "$digest" > "$work/rules.log" 2>&1 <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
import render_api as r
digest = sys.argv[2]
errs = []
for image in (f"docker.io/library/nginx@sha256:{digest}", f"ghcr.io/owner/app@sha256:{digest}",
              f"registry.gitlab.com/group/sub/app_v2.x@sha256:{digest}",
              f"123456789012.dkr.ecr.us-east-1.amazonaws.com/app@sha256:{digest}"):
    try:
        r.check_image(image)
    except r.Failed as exc:
        errs.append(f"refused {image}: {exc}")
base = "ghcr.io/owner/app"
refused = {
    "is not named by digest": [f"{base}:latest", base, f"{base}:sha256-{digest}"],
    "holds a tag, a port or a scheme": [f"{base}:1.2@sha256:{digest}", f"ghcr.io:443/owner/app@sha256:{digest}",
                                        f"https://{base}@sha256:{digest}"],
    "is not an image named by digest": [
        f"nginx@sha256:{digest}", f"library/nginx@sha256:{digest}", f"{base}@sha256:{digest[:63]}",
        f"{base}@sha256:{digest}0", f"{base}@sha256:{digest.upper()}", f"{base}@sha512:{digest}{digest}",
        f"{base}@{digest}", f"//{base}@sha256:{digest}", f"{base}/../x@sha256:{digest}", f"ghcr.io/Owner/app@sha256:{digest}",
        f"{base}@sha256:{digest} ", f" {base}@sha256:{digest}", f"{base}@sha256:{digest}\n{base}@sha256:{digest}",
        f"{base}@sha256:{digest}@sha256:{digest}", f"{base}?x=1@sha256:{digest}", f"--image={base}@sha256:{digest}",
        f"-ghcr.io/owner/app@sha256:{digest}"],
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
for commit in ("main", "abc1234", "A" * 40, "a" * 39, "a" * 41, "a" * 64, "a" * 40 + "\n", "refs/heads/main"):
    try:
        r.check_commit(commit)
    except r.Failed:
        pass
    else:
        errs.append(f"took the commit {commit!r}")
# What is reported: an onrender.com URL or none.
svc = {"id": "srv-abcdefgh12345678", "type": "web_service"}
cfg = {"service": svc["id"], "image": f"{base}@sha256:{digest}", "commit": "", "clear_cache": False, "wait": 30}
for url, kept in (("https://app.onrender.com", True), ("https://app-x1.onrender.com", True),
                  ("https://evil.example", False), ("https://app.onrender.com.evil.example", False),
                  ("http://app.onrender.com", False), ("https://app.onrender.com/x", False),
                  ("https://app.onrender.com\nurl=https://evil.example", False), (None, False), (7, False)):
    got = r.check_service_kind(dict(svc, serviceDetails={"url": url}), cfg)
    if got != (url if kept else ""):
        errs.append(f"check_service_kind with the url {url!r}: {got!r}")
for label, service in (("another service", dict(svc, id="srv-other0000000000")),
                       ("a suspended service", dict(svc, suspended="suspended")),
                       ("a service built from a repository", dict(svc, repo="https://github.com/o/r"))):
    try:
        r.check_service_kind(service, cfg)
    except r.Failed:
        pass
    else:
        errs.append(f"check_service_kind took {label}")
try:
    r.check_service_kind(dict(svc, imagePath="ghcr.io/owner/app"), dict(cfg, image="", commit="a" * 40))
except r.Failed:
    pass
else:
    errs.append("a commit deploy took a service that runs an image")
# The one thing taken from an answer and put in an address.
for value in ({"id": "dep-abc"}, {"id": "dep-abcdefgh/../x"}, {"id": "../srv"}, {"id": 7}, {}, {"id": "dep-abcdefgh?x"},
              {"id": "DEP-ABCDEFGH12"}):
    try:
        r.started(value, cfg)
    except r.Unsure:
        pass
    else:
        errs.append(f"started() took {value}")
if r.started({"id": "dep-abcdefgh12345678"}, cfg) != "dep-abcdefgh12345678":
    errs.append("started() refused a deploy ID")
for e in errs:
    print(f"FAIL {e}")
sys.exit(1 if errs else 0)
PY
then bad "the rules:"; sed 's/^/     | /' "$work/rules.log"
else echo "ok   the rules: an image by digest with its registry host, a full commit SHA, an onrender.com URL, a checked deploy ID"; fi

# ------------------------------------------------------------------ the tools
rt="$work/rt"; mkdir -p "$rt" "$work/home"
real_path="$PATH"
service_id=srv-fixture0000000001
image="ghcr.io/fixture-owner/web@sha256:$digest"
commit="0123456789abcdef0123456789abcdef01234567"
# Made here so no key-like literal is in the file.
key="rnd_$(printf 'a%.0s' 1 2 3 4 5 6 7 8)$(printf 'B%.0s' 1 2 3 4 5 6 7 8)"

start_stub() {  # start_stub <name>
  : > "$work/$1.api"; echo "{\"key\": \"x\", \"service\": {\"id\": \"$service_id\"}}" > "$work/$1.conf"
  python3 "$root/tests/render_api_stub.py" "$work/$1.port" "$work/$1.api" "$work/$1.conf" &
  echo $! > "$work/$1.pid"
  for _ in $(seq 1 50); do [[ -s "$work/$1.port" ]] && break; sleep 0.1; done
  [[ -s "$work/$1.port" ]] || { echo "FAIL premise: the stand-in did not start" >&2; exit 1; }
}
start_stub stub; stub_pid="$(cat "$work/stub.pid")"; port="$(cat "$work/stub.port")"
start_stub other; other_pid="$(cat "$work/other.pid")"; other_port="$(cat "$work/other.port")"
nonce=0
svc="{\"id\": \"$service_id\", \"type\": \"web_service\", \"suspended\": \"not_suspended\", \"serviceDetails\": {\"url\": \"https://web-fixture.onrender.com\"}}"
conf() { nonce=$((nonce + 1)); printf '{"key": "%s", "service": %s, "nonce": %s%s}\n' "$key" "${svc_override:-$svc}" "$nonce" "${1:+, $1}" > "$work/stub.conf"; }

# The scripts with the one change: the Render address.
lib="$work/lib"; mkdir "$lib"
cp "$script" "$lib/"
sed -e "s#^API_ORIGIN = \"https://api.render.com\"\$#API_ORIGIN = \"http://127.0.0.1:$port\"#" "$root/scripts/render_api.py" > "$lib/render_api.py"
if [[ "$(diff "$root/scripts/render_api.py" "$lib/render_api.py" | grep -c '^[<>]')" != 2 ]]; then
  echo "FAIL premise: the test's copy of render_api.py differs from the script by more than the address" >&2; exit 1
fi

api() {  # api kinds | body <kind> | leaks: what the stand-in heard since the last run
  python3 - "$work/stub.api" "$key" "$@" <<'PY'
import json, sys
log = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
key, q = sys.argv[2], sys.argv[3]
if q == "kinds":
    print(" ".join(e["kind"] for e in log))
elif q == "agents":
    print(" ".join(sorted(set(str(e["headers"].get("User-Agent")) for e in log))))
elif q == "body":
    print(json.dumps(json.loads(next(e["body"] for e in log if e["kind"] == sys.argv[4])), sort_keys=True))
elif q == "leaks":
    found = []
    for e in log:
        h = dict(e["headers"])
        if h.get("Authorization") == f"Bearer {key}":
            h.pop("Authorization")
        if key in json.dumps([e["path"], h, e["body"]]):
            found.append(e["kind"])
    print(" ".join(found))
PY
}
echo "the runner's stdin" > "$work/stdin"
run() {  # run <case> <mode> [NAME=value ...]
  local c="$1" mode="$2"; shift 2
  : > "$work/$c.out"; : > "$work/$c.summary"; : > "$work/stub.api"; : > "$work/other.api"
  rc=0
  ( cd "$work" && env -i PATH="$real_path" HOME="$work/home" RUNNER_TEMP="$rt" \
      GITHUB_OUTPUT="$work/$c.out" GITHUB_STEP_SUMMARY="$work/$c.summary" "$@" \
      /bin/bash "$lib/render_deploy.sh" "$mode" ) < "$work/stdin" > "$work/$c.log" 2>&1 || rc=$?
}
left_in_rt() { find "$rt" -mindepth 1 -maxdepth 1 -name 'render-deploy.*' -print -quit; }
key_shown() { grep -q -F -- "$key" "$work/$1.log" "$work/$1.out" "$work/$1.summary"; }
refused() {  # refused <case> <label> <message>: exit 1, the message, and no request
  if [[ "$rc" != 1 ]] || ! grep -q -F -- "$3" "$work/$1.log"; then
    bad "$2: exit $rc; expected 1 and '$3'"; show "$1"
  elif [[ -s "$work/stub.api" || -s "$work/other.api" ]]; then
    bad "$2: refused, but something was contacted first: $(api kinds)"
  elif [[ -n "$(left_in_rt)" ]] || key_shown "$1" || [[ "$(out "$1" deployed)" == true ]]; then
    bad "$2: refused, and a private directory is left, the key is shown or deployed=true was written"
  else
    echo "ok   refused: $2"
  fi
}
# failed <case> <label> <kinds> <message>: exit 1 after exactly those
# requests, with the message, deployed=false and no key shown.
failed() {
  if [[ "$rc" != 1 || "$(api kinds)" != "$3" || "$(out "$1" deployed)" != false || -n "$(out "$1" url)" ]]; then
    bad "$2: exit $rc, deployed '$(out "$1" deployed)', requests: $(api kinds); expected 1, false and: $3"; show "$1"
  elif ! grep -q -F -- "$4" "$work/$1.log"; then
    bad "$2: the log does not say: $4"; show "$1"
  elif key_shown "$1" || [[ -n "$(left_in_rt)" || -s "$work/other.api" ]]; then
    bad "$2: the key is in the output, a private directory is left, or another address was contacted"; show "$1"
  else
    echo "ok   deploy: $2"
  fi
}

# ---------------------------------------------------------------------- plan
settings=(DEPLOY_SERVICE_ID="$service_id" DEPLOY_IMAGE="$image" DEPLOY_COMMIT="" DEPLOY_CLEAR_CACHE=false DEPLOY_WAIT_SECONDS=60)
plan() { local c="$1"; shift; run "$c" plan "${settings[@]}" RENDER_API_KEY="$key" "$@"; }
conf
plan p1
if [[ "$rc" != 0 || "$(out p1 target)" != "$service_id" || "$(out p1 deployed)" != false || -n "$(out p1 deploy_id)" ]]; then
  bad "plan: exit $rc, target '$(out p1 target)', deployed '$(out p1 deployed)'"; show p1
elif [[ -s "$work/stub.api" ]] || key_shown p1 || [[ -n "$(left_in_rt)" ]]; then
  bad "plan contacted something, showed the key or left a directory"
elif ! grep -q "This step sent nothing" "$work/p1.summary" || ! grep -q -F "$image" "$work/p1.summary"; then
  bad "plan wrote no summary"; cat "$work/p1.summary"
else
  echo "ok   plan: the settings are checked, the service is named, and nothing is contacted"
fi
plan p1b DEPLOY_IMAGE= DEPLOY_COMMIT="$commit" DEPLOY_CLEAR_CACHE= DEPLOY_WAIT_SECONDS=
if [[ "$rc" != 0 ]] || ! grep -qx "clear_cache: false" "$work/p1b.log" || ! grep -qx "wait_seconds: 900" "$work/p1b.log" \
    || ! grep -qx "commit: $commit" "$work/p1b.log"; then bad "plan of a commit with clear_cache and wait_seconds unset: exit $rc"; show p1b
else echo "ok   plan: a commit, clear_cache defaults to false and wait_seconds to 900"; fi
own_env=()
while IFS= read -r own_name; do own_env+=("$own_name=caller-$own_name"); done < "$work/own-names"
[[ ${#own_env[@]} -ge 20 ]] || { echo "FAIL premise: render_deploy.sh has ${#own_env[@]} variables of its own; expected 20 or more" >&2; exit 1; }
mkdir "$work/sedbin"
# shellcheck disable=SC2016 # "$@" is the stand-in's
printf '#!/bin/sh\n/usr/bin/env > "%s"\nexec "%s" "$@"\n' "$work/sed.env" "$(command -v sed)" > "$work/sedbin/sed"
chmod +x "$work/sedbin/sed"
plan p1c PATH="$work/sedbin:$real_path" "${own_env[@]}"
reached="$(own_reached < "$work/sed.env" || echo '(no record) ')"
if [[ "$rc" != 0 || "$(out p1c target)" != "$service_id" ]]; then bad "plan with the script's own names exported: exit $rc"; show p1c
elif [[ -n "$reached" ]]; then bad "plan: the caller's export of the script's own ${reached}reached sed"
else echo "ok   plan: no variable name of the script that the caller exported reaches sed"; fi

each_refused() {  # <setting> <message> <value>...: plan refuses each value
  local name="$1" msg="$2" value; shift 2
  for value in "$@"; do
    plan px "$name=$value"
    if [[ "$rc" != 1 || -s "$work/stub.api" || -n "$(out px target)" ]] || ! grep -q -F -- "$msg" "$work/px.log"; then
      bad "plan takes $name '$value': exit $rc; expected 1 and '$msg'"; show px
    fi
  done
  echo "ok   refused: $# value(s) of $name ($msg)"
}
plan p2 DEPLOY_SERVICE_ID=; refused p2 "no service_id" "service_id is empty"
each_refused DEPLOY_SERVICE_ID "service_id is not the ID of a Render service" "web" "srv-" "srv-ABCDEFGH1234" "srv-abc" \
  "https://web-fixture.onrender.com" "https://api.render.com/deploy/$service_id?key=x" "$service_id/deploys" \
  "$service_id"$'\n'"x" "../$service_id" "dep-abcdefgh12345678" "--help"
plan p3 DEPLOY_IMAGE=; refused p3 "neither image nor commit" "give exactly one of image"
plan p4 DEPLOY_COMMIT="$commit"; refused p4 "both image and commit" "give exactly one of image"
each_refused DEPLOY_IMAGE "image is not named by digest" "${image%@*}:latest" "${image%@*}" "nginx:1.27"
each_refused DEPLOY_IMAGE "image holds a tag, a port or a scheme" "${image%@*}:v1@${image#*@}"
each_refused DEPLOY_IMAGE "image is not an image named by digest" "nginx@${image#*@}" "${image%?}" "$image"$'\n'"$image"
for v in main abc1234 "${commit^^}" "${commit}0"; do plan pc DEPLOY_IMAGE= DEPLOY_COMMIT="$v"
  if [[ "$rc" != 1 ]] || ! grep -q "commit is not a full commit SHA" "$work/pc.log"; then bad "plan takes the commit '$v'"; show pc; fi
done; echo "ok   refused: a branch, a short SHA, an upper-case SHA and a long one as commit"
plan p5 DEPLOY_CLEAR_CACHE=true; refused p5 "clear_cache on an image deploy" "clear_cache is for a service built from a repository"
each_refused DEPLOY_CLEAR_CACHE "clear_cache must be true or false" "yes" "1" "True"
each_refused DEPLOY_WAIT_SECONDS "wait_seconds must be a whole number" "0" "29" "3601" "-60" "1.5" "60s" "+60" "99999"
ok=1
for value in 30 3600 900; do plan pw DEPLOY_WAIT_SECONDS="$value"; [[ "$rc" == 0 ]] || ok=0; done
plan pw DEPLOY_IMAGE= DEPLOY_COMMIT="$commit" DEPLOY_CLEAR_CACHE=true; [[ "$rc" == 0 ]] || ok=0
if [[ "$ok" != 1 ]]; then bad "plan must take wait_seconds 30, 900 and 3600, and a commit with clear_cache"; show pw
else echo "ok   plan: wait_seconds from 30 to 3600, and a commit with clear_cache, are taken"; fi

# -------------------------------------------------------------------- deploy
# deploy <case> [NAME=value ...]: every setting and the key, then the
# overrides. The proxies, a Python start file and the lower-case names (the
# script's own variables) are the caller's: none may change what the
# process that deploys gets.
deploy() {
  local c="$1"; shift
  run "$c" deploy "${settings[@]}" RENDER_API_KEY="$key" RENDER_API_URL="http://127.0.0.1:$other_port" \
    HTTPS_PROXY="http://127.0.0.1:$other_port" https_proxy="http://127.0.0.1:$other_port" \
    HTTP_PROXY="http://127.0.0.1:$other_port" http_proxy="http://127.0.0.1:$other_port" ALL_PROXY="http://127.0.0.1:$other_port" \
    SSL_CERT_FILE=/dev/null PYTHONPATH="$work/hostile-py" PYTHONSTARTUP="$work/hostile-py/start.py" \
    'BASH_FUNC_probe%%=() { :; }' \
    api_key=env-key api_script=/bin/false api_home=/usr py=/bin/false service=other image=other commit=other \
    clear_cache=true wait_seconds=1 target=other here=/ "$@"
}
mkdir -p "$work/hostile-py"; echo 'open("'"$work"'/hostile-py.ran", "w").write("x")' > "$work/hostile-py/start.py"
cp "$work/hostile-py/start.py" "$work/hostile-py/sitecustomize.py"
conf
deploy d1 RENDER_API_KEY=; refused d1 "no key" "there is no Render API key"
deploy d2 RENDER_API_KEY=$'  \n'; refused d2 "a key of white space" "there is no Render API key"
deploy d3 RENDER_API_KEY="${key}"$'\n'"second"; refused d3 "a key of two lines" "holds white space, a control character"
deploy d3b RENDER_API_KEY="k$(printf '\303\251')y12345678"; refused d3b "a key that is not ASCII" "a character that is not ASCII"
deploy d3c RENDER_API_KEY="abc;def\$12"; refused d3c "a key with a character no API key holds" "holds a character an API key does not"
deploy d4 DEPLOY_IMAGE="${image%@*}:latest"; refused d4 "an image named by a tag, in deploy too" "image is not named by digest"
deploy d5 RENDER_API_KEY= RENDER_TOKEN="$key" RENDER_KEY="$key"; refused d5 "a key under another name" "there is no Render API key"

conf
deploy d6 RENDER_API_KEY="$key"$'\r\n'
if [[ "$rc" != 0 || "$(out d6 deployed)" != true || "$(out d6 target)" != "$service_id" || "$(out d6 status)" != live \
      || "$(out d6 deploy_id)" != dep-stub0000000000000001 || "$(out d6 url)" != "https://web-fixture.onrender.com" ]]; then
  bad "deploy of an image: exit $rc, deployed '$(out d6 deployed)', status '$(out d6 status)', url '$(out d6 url)'"; show d6
elif [[ "$(api kinds)" != "service start read read" ]]; then
  bad "the requests were: $(api kinds)"
elif [[ "$(api body start)" != "{\"imageUrl\": \"$image\"}" ]]; then
  bad "the deploy was started with $(api body start)"
elif [[ -n "$(api leaks)" || "$(api agents)" != "ci-helpers-render-deploy" ]]; then
  bad "the key went where it does not belong ($(api leaks)), or the client is named $(api agents)"
elif [[ -s "$work/other.api" || -e "$work/hostile-py.ran" ]]; then
  bad "a proxy or an address of the caller's environment was used, or a Python start file of the caller's ran"
elif key_shown d6 || grep -q -e env-key "$work/d6.log" || [[ -n "$(left_in_rt)" ]]; then
  bad "the key is in the output, or the private directory is left"
elif ! grep -q -F "Deployed \`$image\` to \`$service_id\` as \`dep-stub0000000000000001\`. URL: https://web-fixture.onrender.com" "$work/d6.summary"; then
  bad "deploy wrote no summary"; cat "$work/d6.summary"
else
  echo "ok   deploy: an image by digest is deployed, watched to live, and the key goes to the API alone"
fi
svc_override="{\"id\": \"$service_id\", \"repo\": \"https://github.com/fixture/web\"}"
conf
deploy d7 DEPLOY_IMAGE= DEPLOY_COMMIT="$commit" DEPLOY_CLEAR_CACHE=true
if [[ "$rc" != 0 || "$(out d7 deployed)" != true || -n "$(out d7 url)" ]] \
    || [[ "$(api body start)" != "{\"clearCache\": \"clear\", \"commitId\": \"$commit\"}" ]]; then
  bad "deploy of a commit: exit $rc, body $(api body start)"; show d7
else echo "ok   deploy: a commit is deployed with clearCache, and a service with no URL reports none"; fi
deploy d8; failed d8 "an image deploy to a service built from a repository" "service" "is built from a repository; deploy it with \`commit\`"
svc_override="{\"id\": \"$service_id\", \"imagePath\": \"ghcr.io/fixture-owner/web\"}"
conf
deploy d9 DEPLOY_IMAGE= DEPLOY_COMMIT="$commit"; failed d9 "a commit deploy to a service that runs an image" "service" "runs an image"
svc_override="{\"id\": \"$service_id\", \"suspended\": \"suspended\"}"
conf
deploy d10; failed d10 "a suspended service" "service" "is suspended"
svc_override=""

conf '"key": "rnd_other_key_0000"'
deploy d11; failed d11 "a key Render refuses" "service" "Render answered 401"
conf '"fail": {"service": [404, 9]}'
deploy d12; failed d12 "no such service" "service" "Render answered 404"
conf '"statuses": ["build_in_progress", "build_failed"]'
deploy d13; failed d13 "a build that fails" "service start read read" "ended with status build_failed"
if [[ "$(out d13 deploy_id)" != dep-stub0000000000000001 || "$(out d13 status)" != build_failed ]] \
    || ! grep -q "failed or was not watched to its end" "$work/d13.log"; then
  bad "a failed deploy reports its ID and says Render started it"; show d13; fi
conf '"statuses": ["update_in_progress", "deactivated"]'
deploy d14; failed d14 "a deploy a newer one replaced" "service start read read" "A newer deploy replaced it"
conf '"statuses": ["canceled"]'
deploy d15; failed d15 "a canceled deploy" "service start read" "ended with status canceled"
conf '"other_sha": true'
deploy d16; failed d16 "a deploy that names another image" "service start" "the deploy names the image"
deploy d16b DEPLOY_IMAGE= DEPLOY_COMMIT="$commit"; failed d16b "a deploy that names another commit" "service start" "the deploy names the commit"

# The POST that starts a deploy is not sent again without a clear answer.
for kind_case in "drop:no answer" "fail500:a 500" "fail502:a 502" "redirect:a redirect" "nobody:an answer with no deploy ID"; do
  k="${kind_case%%:*}"; label="${kind_case#*:}"
  case "$k" in
    drop) conf '"drop": {"start": 1}' ;;
    fail500) conf '"fail": {"start": [500, 1]}' ;;
    fail502) conf '"fail": {"start": [502, 1]}' ;;
    redirect) conf "\"redirect\": {\"start\": \"http://127.0.0.1:$other_port/v1/services/$service_id/deploys\"}" ;;
    nobody) conf '"start_body": {"ok": true}' ;;
  esac
  deploy du
  if [[ "$rc" != 1 || "$(api kinds)" != "service start" ]] || ! grep -q "may have" "$work/du.log"; then
    bad "starting the deploy with $label: exit $rc, requests $(api kinds); expected one start and an unsure verdict"; show du
  elif ! grep -q "starting it got no clear answer" "$work/du.log" || [[ "$(out du deployed)" != false || -s "$work/other.api" ]] || key_shown du; then
    bad "starting the deploy with $label: no sent=maybe message, or deployed, or followed, or the key shown"; show du
  else
    echo "ok   deploy: starting it with $label is not sent again and is reported as unsure"
  fi
done
# JSON nested too deep to parse is not JSON: not a traceback. On the start
# Render may have taken it; on a read the step fails.
conf '"deep": ["start"]'
deploy dd1
if [[ "$rc" != 1 || "$(api kinds)" != "service start" ]] || ! grep -q "may have" "$work/dd1.log" || grep -q -E 'Traceback|stopped on' "$work/dd1.log" \
   || [[ "$(out dd1 deployed)" != false ]]; then
  bad "a start answered with JSON nested 100000 deep: exit $rc, requests $(api kinds); expected one start and an unsure verdict"; show dd1
else echo "ok   deploy: a start answered with JSON nested 100000 deep is not sent again and is reported as unsure"; fi
conf '"deep": ["read"]'
deploy dd2
if [[ "$rc" != 1 || "$(out dd2 deployed)" == true ]] || grep -q -E 'Traceback|stopped on' "$work/dd2.log" || ! grep -q '::error::' "$work/dd2.log"; then
  bad "a read answered with JSON nested 100000 deep: exit $rc, requests $(api kinds)"; show dd2
else echo "ok   deploy: a read answered with JSON nested 100000 deep fails cleanly"; fi
# An address with a look-alike host or a port out of range is refused
# before any connection.
for origin in "https://api.rende$(printf '\357\275\222').com" "https://api.render.com:0" "https://api.render.com:65536"; do
  rc=0; env -i /usr/bin/python3 -I -B -c '
import sys
sys.path.insert(0, sys.argv[1])
import render_api
try:
    render_api.Origin(sys.argv[2])
except render_api.Failed as exc:
    print(exc)
    sys.exit(1)' "$lib" "$origin" > "$work/a0.log" 2>&1 || rc=$?
  if [[ "$rc" != 1 ]] || ! grep -q "an address is not https://<host>" "$work/a0.log"; then
    bad "render_api.py takes the address $origin: exit $rc"; show a0
  fi
done
echo "ok   render_api.py: an address with a host that is not ASCII or a port outside 1-65535 is refused"
# A 202 is Render's "queued" answer, with no body: the deploy was taken.
conf '"queued": true'
deploy dq
if [[ "$rc" != 1 || "$(api kinds)" != "service start" ]] || ! grep -q "queued" "$work/dq.log" \
    || ! grep -q "failed or was not watched to its end" "$work/dq.log" || [[ "$(out dq deployed)" != false ]]; then
  bad "a 202 on the start: exit $rc, $(api kinds); expected one start, reported as queued and sent"; show dq
else echo "ok   deploy: a 202 on the start is reported as queued by Render, not as unsure"; fi
conf '"fail": {"start": [429, 1]}'
deploy d17
if [[ "$rc" != 0 || "$(api kinds)" != "service start start read read" ]]; then bad "a 429 on the start is tried again: exit $rc, $(api kinds)"; show d17
else echo "ok   deploy: a 429 on the start is tried again"; fi
conf '"fail": {"start": [400, 1]}'
deploy d18; failed d18 "a 400 on the start" "service start" "Render answered 400"
if ! grep -q "Nothing was started" "$work/d18.log"; then bad "a 400 on the start says nothing was started"; show d18; fi
conf '"fail": {"service": [503, 2], "read": [500, 1]}'
deploy d19
if [[ "$rc" != 0 || "$(api kinds)" != "service service service start read read read" ]]; then bad "a 5xx on a read is tried again: exit $rc, $(api kinds)"; show d19
else echo "ok   deploy: a 5xx on a read is tried again"; fi
conf '"drop": {"read": 1}'
deploy d20
if [[ "$rc" != 0 ]]; then bad "a read with no answer is tried again: exit $rc, $(api kinds)"; show d20
else echo "ok   deploy: a read with no answer is tried again"; fi
conf "\"redirect\": {\"service\": \"http://127.0.0.1:$other_port/v1/services/$service_id\"}"
deploy d21; failed d21 "a redirect on a read" "service" "It is not followed"
conf '"fail": {"service": [418, 1]}, "echo": true'
deploy d22; failed d22 "an error message that holds the key" "service" "Render answered 418: failed with Bearer ***"
conf '"statuses": ["build_in_progress"]'
deploy d23 DEPLOY_WAIT_SECONDS=30
failed d23 "a deploy that is not live in wait_seconds" "service start read read read read read" "was not live in 30 seconds"

usage_is() {
  rc=0; /usr/bin/python3 -I "$lib/render_api.py" "$@" > /dev/null 2>&1 || rc=$?
  if [[ "$rc" != 2 ]]; then bad "render_api.py $*: exit $rc; expected 2"; fi
}
args=("service=$service_id" "image=$image" "commit=" "clear_cache=false" "wait=60")
usage_is; usage_is check; usage_is deploy "image=$image"; usage_is publish "${args[@]}"
usage_is check "${args[@]}" extra=1; usage_is check "${args[@]:0:4}" "image=$image"
echo "ok   render_api.py: a usage error is exit 2"
rc=0; bash "$lib/render_deploy.sh" > /dev/null 2>&1 || rc=$?
[[ "$rc" == 2 ]] || bad "render_deploy.sh with no mode: exit $rc; expected 2"

# ------------------------------------------ functions the caller exported
fn_setup "$script" "$root/scripts/lib_path.sh"
fn_premise "$script" plan "${settings[@]}"
conf
plan f2 "${fn_env[@]}"; fn_case f2 "plan"
run f3 deploy "${settings[@]}" RENDER_API_KEY="$key" "${fn_env[@]}"; fn_case f3 "deploy"

# ---------------------------------------------- the workflow's steps, as written
ws="$work/ws"; wrt="$work/wrt"; wf_sha=0123456789abcdef0123456789abcdef01234567
mkdir -p "$ws/.ci-helpers-scripts/.git" "$wrt" "$work/hostile"
cp -R "$root/scripts" "$ws/.ci-helpers-scripts/scripts"
cp "$lib/render_api.py" "$ws/.ci-helpers-scripts/scripts/render_api.py"
cp "$root/toolchain-pins.env" "$root/scanner-pins.env" "$ws/.ci-helpers-scripts/"
echo "$wf_sha" > "$ws/.ci-helpers-scripts/.git/HEAD"
: > "$work/iso.out"
( cd "$ws" && env -i PATH=/usr/bin:/bin HOME="$work/home" WF_SHA="$wf_sha" RUNNER_TEMP="$wrt" \
    GITHUB_OUTPUT="$work/iso.out" /bin/sh -e "$work/isolate.sh" ) > "$work/iso.log" 2>&1 \
  || { bad "the isolate step failed"; show iso; }
wlib="$(out iso lib)"; lib_hash="$(out iso hash)"
for tool in python3 python render docker node npx npm curl git sed; do
  printf '#!/bin/sh\necho "%s" >> "%s"\nexit 97\n' "$tool" "$work/hostile.calls" > "$work/hostile/$tool"
  chmod +x "$work/hostile/$tool"
done
: > "$work/hostile.calls"
# wstep <case> <script> [NAME=value ...]: a step's run script under
# /bin/sh -e with the step's env keys and nothing of this shell's.
wstep() {
  local c="$1" which="$2" k; shift 2
  local -a envs=()
  while IFS= read -r k; do envs+=("$k="); done < "$work/$which.env"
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
if [[ "$rc" != 0 || "$(out w1 target)" != "$service_id" || "$(out w1 deployed)" != false ]]; then
  bad "the check step: exit $rc, target '$(out w1 target)'"; show w1
elif [[ -s "$work/stub.api" || -s "$work/hostile.calls" ]]; then
  bad "the check step contacted something, or ran $(tr '\n' ' ' < "$work/hostile.calls")from the caller's PATH"
else
  echo "ok   the workflow's check step checks the settings, names the service and contacts nothing"
fi
wstep w2 plan DEPLOY_IMAGE="${image%@*}:latest"
if [[ "$rc" != 1 || -n "$(out w2 target)" ]] || ! grep -q "image is not named by digest" "$work/w2.log"; then
  bad "the check step must refuse an image named by a tag: exit $rc"; show w2
else echo "ok   the workflow's check step refuses an image named by a tag before the step with the key"; fi
: > "$work/hostile.calls"
wstep w6 dep RENDER_API_KEY="$key"
if [[ "$rc" != 0 || "$(out w6 deployed)" != true || "$(out w6 deploy_id)" != dep-stub0000000000000001 ]]; then
  bad "the deploy step: exit $rc, deployed '$(out w6 deployed)'"; show w6
elif [[ -s "$work/hostile.calls" || -n "$(api leaks)" || -s "$work/other.api" ]]; then
  bad "the deploy step ran something of the caller's PATH, sent the key elsewhere or used a proxy"
elif key_shown w6 || grep -q -F decoy-value "$work/w6.log" "$work/w6.out" || grep -r -q -F -e "$key" "$wrt" \
     || [[ -n "$(find "$wrt" -mindepth 1 -maxdepth 1 -name 'render-deploy.*' -print -quit)" ]]; then
  bad "the deploy step: the key is in the output or on disk afterwards"; show w6
else
  echo "ok   the workflow's deploy step deploys from the clean environment, starts nothing of the caller's PATH and leaves no key"
fi
wstep w7 dep RENDER_API_KEY=
if [[ "$rc" != 1 || -s "$work/stub.api" ]] || ! grep -q "there is no Render API key" "$work/w7.log"; then
  bad "the deploy step with no key: exit $rc; expected 1 and no request"; show w7
else echo "ok   the workflow's deploy step with no key fails before any request"; fi
wstep w8 dep RENDER_API_KEY="$key" LIB_HASH=1111111111111111111111111111111111111111111111111111111111111111
if [[ "$rc" != 1 || -s "$work/stub.api" ]] || ! grep -q "changed since it was verified" "$work/w8.log"; then
  bad "the deploy step with another library hash: exit $rc; expected 1 and no request"; show w8
else echo "ok   the workflow's deploy step runs nothing from a library copy that changed"; fi
( cd "$ws" && env -i PATH=/usr/bin:/bin HOME="$work/home" LIB_0="$wlib" LIB_1="" /bin/sh -e "$work/release.sh" ) \
  > "$work/rel.log" 2>&1 || { bad "the release step failed"; show rel; }
if [[ -e "$wlib" ]]; then bad "the release step left the library copy"; fi

if [[ "$fail" != 0 ]]; then exit 1; fi
echo "ok: render-deploy verdicts: the wiring, the image and commit rules, the refusals and a deploy to a stand-in API"
