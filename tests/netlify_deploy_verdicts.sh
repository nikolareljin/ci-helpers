#!/usr/bin/env bash
# SCRIPT: netlify_deploy_verdicts.sh
# DESCRIPTION: netlify-deploy.yml, scripts/netlify_deploy.sh,
#              scripts/netlify_site_check.py and scripts/netlify_api.py, as
#              the workflow runs them.
#              The wiring: two jobs, `contents: read` each, one optional
#              secret read by one step that dry_run skips, no expression in
#              a run script, no Netlify CLI, no npm, no curl, and an API
#              address no input or variable changes.
#              project: a netlify.toml with redirects, headers, plugins or
#              edge functions, and a functions or edge functions directory
#              with something in it, are refused in the build job.
#              stage: payload_excludes and dot names are left out,
#              .well-known is packed, a symlink is packed as what it points
#              at, and what the deploy refuses is refused here first.
#              plan: the settings and the payload a deploy refuses, with
#              Netlify never contacted.
#              deploy against tests/netlify_api_stub.py on 127.0.0.1: a
#              missing token is refused before any request; the digest of
#              every file is sent, then only the files the API asks for;
#              the token is the Authorization header of each request and
#              nowhere else; a redirect is not followed; a 5xx on an
#              upload and a 429 are tried again; a failed deploy is
#              cancelled; the process with the token gets an emptied
#              environment, a PATH with no program and a private HOME that
#              is gone afterwards.
#              The workflow's own steps, as written, through the isolate
#              step's copy of the library and the clean environment.
#              Netlify is never contacted and nothing is downloaded. The
#              one change a test makes to the code under test is the API
#              address, in its own copy of scripts/netlify_deploy.sh.
# USAGE: bash tests/netlify_deploy_verdicts.sh
# NEEDS: python3 3.11 or later with PyYAML, rsync, tar; /usr/bin/python3
#        for the deploy and the workflow steps.
# ----------------------------------------------------
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
script="$root/scripts/netlify_deploy.sh"
fixture="$root/tests/fixtures/netlify-deploy"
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
sha() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$@"; else shasum -a 256 "$@"; fi; }

for tool in python3 rsync tar; do
  command -v "$tool" >/dev/null 2>&1 || { echo "FAIL premise: $tool is not installed" >&2; exit 1; }
done

# The scripts' own variable names, and what tests/deploy_script_env.py
# requires of a script: it unsets every function it inherited, then its own
# names, before anything else.
python3 "$root/tests/deploy_script_env.py" "$script" > "$work/own-names" || exit 1
fn_env=()  # fn_setup fills it
# shellcheck source=/dev/null
. "$root/tests/deploy_env_cases.sh"
python3 -I -c 'import tomllib' 2>/dev/null || { echo "FAIL premise: python3 is older than 3.11 (no tomllib)" >&2; exit 1; }
[[ -x /usr/bin/python3 ]] || { echo "FAIL premise: there is no /usr/bin/python3" >&2; exit 1; }

# ---------------------------------------------------------------- the wiring
# The run scripts and the env keys of the steps, once. An expression in a
# run script would run unrendered here.
python3 - "$root" "$work" <<'PY' || { echo "FAIL netlify-deploy.yml is not wired as this test expects" >&2; exit 1; }
import re, sys, yaml
root, work = sys.argv[1:]
path = f"{root}/.github/workflows/netlify-deploy.yml"
text = open(path).read()
d = yaml.safe_load(text)
call = d[True]["workflow_call"]
ins, secrets, jobs = call["inputs"], call["secrets"], d["jobs"]
errs = []

def step(job, name):
    return next(s for s in job["steps"] if s.get("name") == name)

if list(jobs) != ["build", "deploy"]:
    errs.append(f"jobs are {list(jobs)}; expected build, deploy")
build, deploy = jobs["build"], jobs["deploy"]
if d.get("permissions") not in (None, {}):
    errs.append("no workflow-level permissions: each job states its own")
for name in ("build", "deploy"):
    if jobs[name].get("permissions") != {"contents": "read"}:
        errs.append(f"job {name} must hold contents: read, nothing else")
if deploy.get("needs") != "build":
    errs.append("deploy must need build")

# Inputs and the secret.
for name in ("site_id", "publish_dir"):
    if ins[name] != {"type": "string", "required": True}:
        errs.append(f"{name} must be a required string")
for name, default in (("dry_run", False), ("production", True)):
    if ins[name] != {"type": "boolean", "default": default}:
        errs.append(f"{name} must be a boolean defaulting to {default}")
for name, default in (("build_command", ""), ("payload_excludes", ""), ("environment", ""),
                      ("working_directory", "."), ("deploy_runner", "ubuntu-latest"), ("runner", "ubuntu-latest")):
    if ins[name] != {"type": "string", "default": default}:
        errs.append(f"{name} must be a string defaulting to '{default}'")
if list(secrets) != ["netlify_auth_token"] or secrets["netlify_auth_token"].get("required") is not False:
    errs.append("the one secret is netlify_auth_token, optional: a dry run needs none")
body = text[text.index("\nconcurrency:"):]
for name in ins:
    if not re.search(rf"inputs\.{name}\b", body):
        errs.append(f"input {name} is declared and never read")
code = re.sub(r"(?m)^\s*#.*$", "", body)
if "inherit" in code:
    errs.append("a job says inherit: the secret is passed by name")

# No CLI, no package manager, no download, and one API address that
# nothing of the caller's changes.
src = open(f"{root}/scripts/netlify_deploy.sh").read()
src_code = re.sub(r"(?m)^\s*#.*$", "", src)
api = open(f"{root}/scripts/netlify_api.py").read()
api_code = re.sub(r'(?s)^.*?"""\n(?=import)', "", api, count=1)
for label, t in (("netlify-deploy.yml", code), ("netlify_deploy.sh", src_code), ("netlify_api.py", api_code)):
    for word in ("npx", "npm ", "netlify-cli", "@latest", "curl", "wget", "--token", "--auth", "node "):
        if word in t:
            errs.append(f"{label} names {word.strip()}")
if src_code.count('api_origin="https://api.netlify.com"\n') != 1 or len(re.findall(r"\bapi_origin=", src_code)) != 1:
    errs.append("netlify_deploy.sh must set the API address once, to https://api.netlify.com")
if re.search(r"\$\{?[A-Z_]*(API|ORIGIN|URL|HOST)[A-Z_]*", src_code):
    errs.append("netlify_deploy.sh reads an address from a variable of the environment")
if "environ" in api_code.replace('os.environ.pop("NETLIFY_AUTH_TOKEN", "")', ""):
    errs.append("netlify_api.py reads the environment for something other than the token, once")
for word in ("subprocess", "os.system", "popen", "urllib.request", "getproxies", "exec(", "eval("):
    if word in api_code:
        errs.append(f"netlify_api.py names {word}: it starts no program and uses no client that follows a redirect or a proxy")
if 'parts.scheme == "http" and parts.hostname == "127.0.0.1"' not in api_code:
    errs.append("netlify_api.py takes plain http for 127.0.0.1 only")
if src_code.count('export NETLIFY_AUTH_TOKEN="$token"') != 1 or src_code.count("NETLIFY_AUTH_TOKEN=") != 1:
    errs.append("netlify_deploy.sh puts the token in the environment of exactly one command")
if 'export PATH="$api_home/bin" HOME="$api_home"' not in src_code:
    errs.append("the process with the token must run with a PATH that is one empty directory, and a private HOME")
if "for here_v in $(compgen -e); do unset" not in src_code:
    errs.append("the process with the token must start from an emptied environment")
if 'exec "$py" -I "$api_script" deploy "$api_origin" "$site_id" "$target" "$payload" < /dev/null > "$1"' not in src_code:
    errs.append("netlify_deploy.sh must start netlify_api.py under python3 -I with nothing on stdin")
if src_code.count("netlify_api.py") != 1:
    errs.append("netlify_api.py is started from one place")
if not (src_code.index("\nunset -v here nl cr token ") < src_code.index('token="${NETLIFY_AUTH_TOKEN:-}"') < src_code.index("unset NETLIFY_AUTH_TOKEN")):
    errs.append("the token leaves the environment at the top of the script")
for name in ins:
    if re.search(r"(arg|flag|option|extra|token|api|url|origin)", name):
        errs.append(f"input {name} looks like a way to pass arguments, an address or the token")

# build: the caller's code, no secret.
if "secrets." in str(build):
    errs.append("the build job names a secret")
bnames = [s.get("name") for s in build["steps"]]
for a, b in (("Isolate ci-helpers scripts", "Build"), ("Build", "Pack and list the payload")):
    if not bnames.index(a) < bnames.index(b):
        errs.append(f"build: {a} must come before {b}")
pack = step(build, "Pack and list the payload")
build_step = step(build, "Build")
if build_step.get("if") != "${{ inputs.build_command != '' }}" or build_step["env"] != {"BUILD_COMMAND": "${{ inputs.build_command }}"}:
    errs.append("the Build step takes build_command from its env, only when it is set")
if "if" in pack:
    errs.append("the pack step runs in every run")
if pack["env"].get("PUBLISH_DIR") != "${{ inputs.publish_dir }}" or pack["env"].get("WORKDIR") != "${{ inputs.working_directory }}":
    errs.append("the pack step reads publish_dir and working_directory from its env")
if build["outputs"] != {"artifact": "${{ steps.stage.outputs.artifact }}", "manifest": "${{ steps.stage.outputs.manifest }}"}:
    errs.append("build must hand over the artifact name and the manifest")

# deploy: no checkout of the caller, the secret in one step.
names = [s.get("name") for s in deploy["steps"]]
want = ["Check out ci-helpers scripts", "Isolate ci-helpers scripts", "Download the payload",
        "Check the payload and the settings", "Deploy to Netlify", "Release ci-helpers library copy"]
if names != want:
    errs.append(f"deploy steps are {names}")
for s in deploy["steps"]:
    if "checkout" in str(s.get("uses", "")) and s["with"].get("repository") != "${{ job.workflow_repository }}":
        errs.append("the deploy job checks out something other than the library")
    if "uses" in s and not re.match(r"actions/(checkout|download-artifact)@[0-9a-f]{40}$", s["uses"]):
        errs.append(f"the deploy job uses {s['uses']}: no action deploys")
isolate = step(deploy, "Isolate ci-helpers scripts")
plan = step(deploy, "Check the payload and the settings")
dep = step(deploy, "Deploy to Netlify")
release = step(deploy, "Release ci-helpers library copy")
for s in (pack, build_step, isolate, plan, dep, release):
    if "${{" in s["run"]:
        errs.append(f"{s['name']}: an expression is spliced into the run script")
for s in deploy["steps"]:
    if s is not dep and "secrets." in str(s):
        errs.append(f"deploy step {s.get('name')} names a secret")
if dep.get("if") != "${{ !inputs.dry_run }}" or dep.get("id") != "deploy" or plan.get("id") != "plan":
    errs.append("the deploy step is id deploy and skipped by dry_run; the check step is id plan")
if "if" in plan:
    errs.append("the check step runs in every run, a dry run included")
if deploy.get("environment") != "${{ !inputs.dry_run && inputs.environment || '' }}":
    errs.append("the deploy job takes the environment input, except in a dry run")
env = dep["env"]
for key, value in (("NETLIFY_AUTH_TOKEN", "${{ secrets.netlify_auth_token }}"),
                   ("DEPLOY_SITE_ID", "${{ inputs.site_id }}"),
                   ("DEPLOY_PRODUCTION", "${{ inputs.production }}"),
                   ("PAYLOAD_DIR", "${{ runner.temp }}/netlify-deploy-payload/payload")):
    if env.get(key) != value:
        errs.append(f"the deploy step must set {key} to {value}")
    if key not in ("NETLIFY_AUTH_TOKEN", "PAYLOAD_DIR") and plan["env"].get(key) != value:
        errs.append(f"the check step must read the same {key} as the deploy step")
keep = re.search(r"ci-helpers-env '([A-Za-z0-9_ ]+)' \\\n", dep["run"])
if not keep:
    errs.append("the deploy step does not start through the keep list")
else:
    kept = keep.group(1).split()
    mine = [k for k, v in env.items() if v != ""]
    for k in mine:
        if k not in kept:
            errs.append(f"{k} is in the deploy step's env and not in its keep list: the script would not see it")
    for k in kept:
        if k not in mine and k not in ("HOME", "STEP_PATH", "GITHUB_OUTPUT", "GITHUB_STEP_SUMMARY",
                                       "GITHUB_ACTIONS", "RUNNER_TEMP", "CI"):
            errs.append(f"{k} is kept for the deploy step and nothing sets it")
if '. "$run_lib/scripts/lib_path.sh" secret\n' not in dep["run"]:
    errs.append("the deploy step holds a secret: its PATH must be lib_path.sh secret")
if not dep["run"].rstrip().endswith('/bin/bash "$run_lib/scripts/netlify_deploy.sh" deploy\nCI_HELPERS_RUN\n)"'):
    errs.append("the deploy step must end by running netlify_deploy.sh deploy from the checked copy")
for label, s in (("check", plan), ("pack", pack)):
    for k in s["env"]:
        if s["env"][k] != "" and k not in ("LIB", "LIB_HASH") and f'{k}="${k}"' not in s["run"]:
            errs.append(f"{k} is in the {label} step's env and not passed into its clean environment")

# Concurrency: one deploy per site, never cancelled.
conc = d.get("concurrency") or {}
if conc.get("cancel-in-progress") != "${{ inputs.dry_run }}":
    errs.append("only a dry run may be cancelled")
if "inputs.concurrency_key || inputs.site_id" not in str(conc.get("group")) or "inputs.dry_run && github.ref || 'deploy'" not in str(conc.get("group")):
    errs.append("deploys of one site share a group; dry runs key on the ref")
outs = call["outputs"]
for name, value in (("deployed", "${{ jobs.deploy.outputs.deployed || 'false' }}"), ("files", "${{ jobs.deploy.outputs.files }}"),
                    ("url", "${{ jobs.deploy.outputs.url }}"), ("deploy_id", "${{ jobs.deploy.outputs.deploy_id }}")):
    if outs.get(name, {}).get("value") != value:
        errs.append(f"output {name} must be {value}")
if deploy["outputs"] != {"deployed": "${{ steps.deploy.outputs.deployed }}", "files": "${{ steps.plan.outputs.files }}",
                         "url": "${{ steps.deploy.outputs.url }}", "deploy_id": "${{ steps.deploy.outputs.deploy_id }}"}:
    errs.append("the deploy job reports deployed, url and deploy_id from the deploy step and files from the check step")

for key, s in (("pack", pack), ("isolate", isolate), ("plan", plan), ("dep", dep), ("release", release)):
    open(f"{work}/{key}.sh", "w").write(s["run"])
    open(f"{work}/{key}.env", "w").write("".join(f"{k}\n" for k, v in s["env"].items() if v == ""))
for e in errs:
    print(f"FAIL {e}")
sys.exit(1 if errs else 0)
PY
echo "ok   netlify-deploy.yml: two jobs with contents: read, the secret in one step that dry_run skips, no CLI, and an API address nothing changes"

# ------------------------------------------------------------------ the tools
rt="$work/rt"; mkdir -p "$rt" "$work/home"
real_path="$PATH"
site=01234567-89ab-cdef-0123-456789abcdef
# Made here so no token-like literal is in the file.
token="nfp_$(printf 'a%.0s' 1 2 3 4 5 6 7 8)$(printf 'b%.0s' 1 2 3 4 5 6 7 8)"

# The stand-in API, and a second listener that must never hear a request:
# a redirect points there.
start_stub() {  # start_stub <name>: sets <name>_port, prints the pid
  : > "$work/$1.api"; echo '{}' > "$work/$1.conf"
  python3 "$root/tests/netlify_api_stub.py" "$work/$1.port" "$work/$1.api" "$work/$1.conf" &
  echo $! > "$work/$1.pid"
  for _ in $(seq 1 50); do [[ -s "$work/$1.port" ]] && break; sleep 0.1; done
  [[ -s "$work/$1.port" ]] || { echo "FAIL premise: the API stand-in did not start" >&2; exit 1; }
}
start_stub stub; stub_pid="$(cat "$work/stub.pid")"; port="$(cat "$work/stub.port")"
start_stub other; other_pid="$(cat "$work/other.pid")"; other_port="$(cat "$work/other.port")"
conf() { printf '%s\n' "$1" > "$work/stub.conf"; }

# The scripts with the one change: the address of the API.
lib="$work/lib"; mkdir "$lib"
cp "$root/scripts/netlify_api.py" "$root/scripts/netlify_site_check.py" "$lib/"
sed "s#^api_origin=\"https://api.netlify.com\"\$#api_origin=\"http://127.0.0.1:$port\"#" "$script" > "$lib/netlify_deploy.sh"
if [[ "$(diff "$script" "$lib/netlify_deploy.sh" | grep -c '^[<>]')" != 2 ]]; then
  echo "FAIL premise: the test's copy of netlify_deploy.sh differs from the script by more than the API address" >&2; exit 1
fi

# api <query>: what the stand-in heard since the last run.
api() {
  python3 - "$work/stub.api" "$@" <<'PY'
import json, sys
log = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
q = sys.argv[2]
if q == "count":
    print(sum(1 for e in log if e["kind"] == sys.argv[3]))
elif q == "kinds":
    print(" ".join(e["kind"] for e in log))
elif q == "auth":
    print(" ".join(sorted(set(str(e["authorization"]) for e in log))))
elif q == "create":
    print(next(e["body"] for e in log if e["kind"] == "create"))
elif q == "uploads":
    print(" ".join(sorted(e["path"].split("/files/", 1)[1] for e in log if e["kind"] == "upload")))
elif q == "leak":  # the token anywhere but the Authorization header
    t = sys.argv[3]
    print(sum(1 for e in log if t in json.dumps({k: v for k, v in e.items() if k != "authorization"})))
elif q == "agents":
    print(" ".join(sorted(set(str(e["user_agent"]) for e in log))))
PY
}

# run <case> <script> <mode> [NAME=value ...]: the script with nothing of
# this shell's environment. RUN_CWD is the directory. stdin holds a line.
RUN_CWD="$work"
echo "the runner's stdin" > "$work/stdin"
run() {
  local c="$1" s="$2" mode="$3"; shift 3
  : > "$work/$c.out"; : > "$work/$c.summary"; : > "$work/stub.api"; : > "$work/other.api"
  rc=0
  ( cd "$RUN_CWD" && env -i PATH="$real_path" HOME="$work/home" RUNNER_TEMP="$rt" \
      GITHUB_OUTPUT="$work/$c.out" GITHUB_STEP_SUMMARY="$work/$c.summary" "$@" \
      /bin/bash "$s" "$mode" ) < "$work/stdin" > "$work/$c.log" 2>&1 || rc=$?
}
left_in_rt() { find "$rt" -mindepth 1 -maxdepth 1 -name 'netlify-deploy.*' -print -quit; }
refused() {  # refused <case> <label> <message>: exit 1, the message, and no request
  if [[ "$rc" != 1 ]] || ! grep -q -F -- "$3" "$work/$1.log"; then
    bad "$2: exit $rc; expected 1 and '$3'"; show "$1"
  elif [[ -s "$work/stub.api" ]]; then
    bad "$2: refused, but the API was contacted first: $(api kinds)"
  elif [[ -n "$(left_in_rt)" ]]; then
    bad "$2: refused, and a private directory is left in RUNNER_TEMP"
  elif grep -q -F -- "$token" "$work/$1.log" "$work/$1.out" "$work/$1.summary"; then
    bad "$2: refused, and the token is in the output"
  elif [[ "$(out "$1" deployed)" == true ]]; then
    bad "$2: refused, and deployed=true was written"
  else
    echo "ok   refused: $2"
  fi
}

# ------------------------------------------------------------------- project
# stage <case> <project dir> [NAME=value ...]: publish_dir is site.
stage() {
  local c="$1" dir="$2"; shift 2
  rm -rf "$work/pack"; mkdir "$work/pack"
  RUN_CWD="$dir" run "$c" "$script" stage SOURCE_DIR=site PROJECT_DIR=. SOURCE_ROOT="$dir" OUT_DIR="$work/pack" \
    PAYLOAD_EXCLUDES="drafts" NETLIFY_AUTH_TOKEN="$token" "$@"
}
stage_refused() {  # <case> <label> <message>
  if [[ "$rc" != 1 ]] || ! grep -q -F -- "$3" "$work/$1.log"; then
    bad "stage: $2: exit $rc; expected 1 and '$3'"; show "$1"
  elif [[ -e "$work/pack/payload.tar.gz" || -n "$(out "$1" files)" ]]; then
    bad "stage: $2: refused, but a tarball or a file count was written"
  elif [[ -n "$(find "$work/pack" -mindepth 1 -print -quit)" ]]; then
    bad "stage: $2: refused, and something is left in OUT_DIR"
  else
    echo "ok   stage refused: $2"
  fi
}
project() { rm -rf "$work/prj"; mkdir "$work/prj"; cp -RP "$fixture/." "$work/prj/"; }
toml() { project; printf '%s\n' "$1" >> "$work/prj/netlify.toml"; }

toml '[[redirects]]
  from = "/a"
  to = "/b"'
stage j1 "$work/prj"; stage_refused j1 "a netlify.toml with [[redirects]]" "netlify.toml holds [[redirects]]"
toml '[[headers]]
  for = "/*"
  [headers.values]
    X-Test = "1"'
stage j2 "$work/prj"; stage_refused j2 "a netlify.toml with [[headers]]" "netlify.toml holds [[headers]]"
toml '[[plugins]]
  package = "./plugin"'
stage j3 "$work/prj"; stage_refused j3 "a netlify.toml with [[plugins]]" "netlify.toml holds [[plugins]]"
toml '[[edge_functions]]
  function = "hello"
  path = "/hello"'
stage j4 "$work/prj"; stage_refused j4 "a netlify.toml with [[edge_functions]]" "netlify.toml holds [[edge_functions]]"
toml 'this is = = not toml'
stage j5 "$work/prj"; stage_refused j5 "a netlify.toml that is not TOML" "netlify.toml cannot be read as TOML"
project; mkdir -p "$work/prj/netlify/functions"; echo 'exports.handler = async () => ({ statusCode: 200 })' > "$work/prj/netlify/functions/hello.js"
stage j6 "$work/prj"; stage_refused j6 "functions in netlify/functions" "the project has functions in netlify/functions"
project; mkdir -p "$work/prj/netlify/edge-functions"; echo 'export default () => new Response("x")' > "$work/prj/netlify/edge-functions/hello.js"
stage j7 "$work/prj"; stage_refused j7 "edge functions in netlify/edge-functions" "the project has edge functions in netlify/edge-functions"
toml '[functions]
  directory = "api"'
mkdir "$work/prj/api"; echo x > "$work/prj/api/hello.js"
stage j8 "$work/prj"; stage_refused j8 "functions in the directory [functions] names" "the project has functions in api"
project; sed -i.bak 's/^  publish = "site"$/  publish = "site"\n  functions = "fn"\n  edge_functions = "edge"/' "$work/prj/netlify.toml"; rm "$work/prj/netlify.toml.bak"
mkdir "$work/prj/edge"; echo x > "$work/prj/edge/hello.js"
stage j9 "$work/prj"; stage_refused j9 "edge functions in the directory build.edge_functions names" "the project has edge functions in edge"
mkdir "$work/prj/fn"; echo x > "$work/prj/fn/hello.js"
stage j10 "$work/prj"; stage_refused j10 "functions in the directory build.functions names" "the project has functions in fn"
toml '[functions]
  directory = "../outside"'
stage j11 "$work/prj"; stage_refused j11 "a functions directory that leaves the project" "is not a relative directory inside the project"
toml '[[context.production.headers]]
  for = "/*"
  [context.production.headers.values]
    X-Test = "1"'
stage j11b "$work/prj"; stage_refused j11b "headers in a deploy context" "netlify.toml holds [[context.production.headers]]"
toml '[context.deploy-preview]
  functions = "preview-fn"'
mkdir "$work/prj/preview-fn"; echo x > "$work/prj/preview-fn/hello.js"
stage j11c "$work/prj"; stage_refused j11c "functions in the directory a deploy context names" "the project has functions in preview-fn"
# The check's own refusal where the Python has no TOML reader.
rc=0
python3 -I - "$root/scripts/netlify_site_check.py" "$fixture" > "$work/j12.log" 2>&1 <<'PY' || rc=$?
import runpy, sys
sys.modules["tomllib"] = None
sys.argv = [sys.argv[1], "project", sys.argv[2]]
runpy.run_path(sys.argv[0], run_name="__main__")
PY
if [[ "$rc" != 1 ]] || ! grep -q "reading it takes Python 3.11 or later" "$work/j12.log"; then
  bad "a netlify.toml under a Python with no tomllib: exit $rc"; show j12
else
  echo "ok   project: a netlify.toml under a Python older than 3.11 is refused, not skipped"
fi
# What passes: build settings only, an empty functions directory, no netlify.toml.
project; mkdir -p "$work/prj/netlify/functions"
printf '[functions]\n  node_bundler = "esbuild"\n[context.production]\n  command = "echo production"\n' >> "$work/prj/netlify.toml"
stage j13 "$work/prj"
if [[ "$rc" != 0 || "$(out j13 files)" != 6 ]]; then bad "a project with build settings and an empty functions directory: exit $rc"; show j13
else echo "ok   project: build settings, function settings and an empty functions directory pass"; fi
project; rm "$work/prj/netlify.toml"
stage j14 "$work/prj"
if [[ "$rc" != 0 || "$(out j14 files)" != 6 ]]; then bad "a project with no netlify.toml: exit $rc"; show j14
else echo "ok   project: a project with no netlify.toml passes"; fi

# --------------------------------------------------------------------- stage
unpack() {  # the deploy job's side: $work/pack into a fresh $work/in
  chmod -R u+w "$work/in" 2>/dev/null || true; rm -rf "$work/in"; mkdir "$work/in"
  python3 -I "$root/scripts/safe_untar.py" "$work/pack/payload.tar.gz" "$work/in" 'payload' > /dev/null
}
listing() { (cd "$1" && find . -mindepth 1 | LC_ALL=C sort | tr '\n' ' '); }
project
# What a checkout and a build leave in a publish directory.
mkdir -p "$work/prj/site/.git" "$work/prj/site/assets/.cache" "$work/prj/site/__MACOSX" "$work/prj/site/.netlify"
echo "[core]" > "$work/prj/site/.git/config"; echo "KEY=value" > "$work/prj/site/.env"
echo x > "$work/prj/site/assets/.cache/x"; echo x > "$work/prj/site/__MACOSX/x"; echo '{}' > "$work/prj/site/.netlify/state.json"
ln -s assets "$work/prj/site/current"
stage s1 "$work/prj"
if [[ "$rc" != 0 || "$(out s1 files)" != 7 ]]; then
  bad "stage on the fixture: exit $rc, files '$(out s1 files)'; expected 7"; show s1
else
  unpack
  want="./.well-known ./.well-known/security.txt ./_headers ./_redirects ./assets ./assets/app.css ./current ./current/app.css ./index.html ./latest.html "
  if [[ "$(listing "$work/in/payload")" != "$want" ]]; then
    bad "stage packed: $(listing "$work/in/payload")"
  elif [[ -L "$work/in/payload/latest.html" || -L "$work/in/payload/current" ]] \
       || ! cmp -s "$work/in/payload/latest.html" "$fixture/site/index.html"; then
    bad "stage left a symlink in the payload, or latest.html is not the file it pointed at"
  elif grep -q -F -- "$token" "$work/s1.log"; then
    bad "stage printed the token"
  else
    echo "ok   stage: the excludes, dot names and __MACOSX are left out, .well-known is packed, a symlink is packed as what it points at"
  fi
fi
payload="$work/payload"; rm -rf "$payload"; cp -RP "$work/in/payload" "$payload"
# The script's own variable names, exported by the caller, and a python3
# first on PATH that records its environment: stage asks it whether it
# reads TOML, and none of the names may reach it.
own_env=()
while IFS= read -r own_name; do own_env+=("$own_name=caller-$own_name"); done < "$work/own-names"
[[ ${#own_env[@]} -ge 20 ]] || { echo "FAIL premise: netlify_deploy.sh has ${#own_env[@]} variables of its own; expected 20 or more" >&2; exit 1; }
mkdir "$work/pybin"
# shellcheck disable=SC2016 # "$@" is the stand-in's
printf '#!/bin/sh\n/usr/bin/env > "%s"\nexec "%s" "$@"\n' "$work/py.env" "$(command -v python3)" > "$work/pybin/python3"
chmod +x "$work/pybin/python3"
stage s1b "$work/prj" PATH="$work/pybin:$real_path" "${own_env[@]}"
reached="$(own_reached < "$work/py.env" || echo '(no record) ')"
if [[ "$rc" != 0 || "$(out s1b files)" != 7 ]]; then
  bad "stage with the script's own names exported by the caller: exit $rc, files '$(out s1b files)'"; show s1b
elif [[ -n "$reached" ]]; then
  bad "stage: the caller's export of the script's own ${reached}reached python3"
else
  echo "ok   stage: no variable name of the script that the caller exported reaches python3"
fi
stage s2 "$work/prj" PAYLOAD_EXCLUDES=" drafts , .well-known ,, /current"
unpack
if [[ "$rc" != 0 || "$(out s2 files)" != 5 || -e "$work/in/payload/.well-known" || -e "$work/in/payload/current" ]]; then
  bad "stage with an exclude for .well-known: exit $rc, files '$(out s2 files)'"; show s2
else
  echo "ok   stage: a caller's exclude can leave .well-known out, and the list takes spaces and empty items"
fi
stage s3 "$work/prj" PAYLOAD_EXCLUDES=""
if [[ "$rc" != 0 || "$(out s3 files)" != 8 ]]; then bad "stage with no excludes: exit $rc, files '$(out s3 files)'; expected 8"; show s3
else echo "ok   stage: with no excludes the drafts directory is packed too"; fi

project; ln -s /etc/hostname "$work/prj/site/host.txt"
stage s4 "$work/prj"; stage_refused s4 "an absolute symlink" "is absolute or holds '..'"
project; ln -s ../netlify.toml "$work/prj/site/config.txt"
stage s5 "$work/prj"; stage_refused s5 "a symlink that leaves publish_dir" "is absolute or holds '..'"
project; ln -s drafts/note.txt "$work/prj/site/note.txt"
stage s6 "$work/prj"; stage_refused s6 "a symlink to a file that is left out" "points at nothing that is packed"
project; ln -s . "$work/prj/site/loop"
stage s6b "$work/prj"; stage_refused s6b "a symlink to the directory it is in" "or at a directory it is in"
project; mkfifo "$work/prj/site/pipe"
stage s7 "$work/prj"; stage_refused s7 "a fifo" "is a device, fifo or socket"
project; echo x > "$work/prj/site/a#b.html"
stage s8 "$work/prj"; stage_refused s8 "a name with #" "holds # or ?"
project; echo x > "$work/prj/site/a?b.html"
stage s9 "$work/prj"; stage_refused s9 "a name with ?" "holds # or ?"
project; echo x > "$work/prj/site/a"$'\t'"b.html"
stage s10 "$work/prj"; stage_refused s10 "a name with a control character" "holds a control character or a backslash"
project; echo x > "$work/prj/site/a\\b.html"
stage s11 "$work/prj"; stage_refused s11 "a name with a backslash" "holds a control character or a backslash"
project; cp "$work/prj/netlify.toml" "$work/prj/site/netlify.toml"
stage s12 "$work/prj"; stage_refused s12 "a netlify.toml at the top of publish_dir" "publish_dir holds a netlify.toml at the top"
stage s12b "$work/prj" PAYLOAD_EXCLUDES="drafts,/netlify.toml"
if [[ "$rc" != 0 || "$(out s12b files)" != 6 ]]; then bad "stage with that netlify.toml excluded: exit $rc"; show s12b
else echo "ok   stage: a netlify.toml in publish_dir can be left out with payload_excludes"; fi
project; mkdir "$work/prj/site/sub"; echo x > "$work/prj/site/sub/netlify.toml"
stage s12c "$work/prj"
if [[ "$rc" != 0 || "$(out s12c files)" != 7 ]]; then bad "a netlify.toml below the top of publish_dir: exit $rc"; show s12c
else echo "ok   stage: a netlify.toml below the top of publish_dir is a file like any other"; fi
project; rm -rf "$work/prj/site"; mkdir "$work/prj/site"; echo x > "$work/prj/site/.hidden"
stage s13 "$work/prj"; stage_refused s13 "a publish_dir with nothing to deploy" "there is no file to deploy"
project; rm -rf "$work/prj/site"
stage s14 "$work/prj"; stage_refused s14 "no publish_dir" "publish_dir is not a directory"
project; mkdir "$work/outside"; echo x > "$work/outside/index.html"
stage s15 "$work/prj" SOURCE_DIR=../outside; stage_refused s15 "a publish_dir outside the checkout" "publish_dir resolves outside the checkout"
stage s16 "$work/prj" PROJECT_DIR=../outside; stage_refused s16 "a working_directory outside the checkout" "working_directory resolves outside the checkout"
stage s17 "$work/prj" PAYLOAD_EXCLUDES="a"$'\n'"b"; stage_refused s17 "payload_excludes of two lines" "payload_excludes holds a control character"
rm -rf "$work/pack"; mkdir "$work/pack"
RUN_CWD="$work/prj" run s18 "$script" stage SOURCE_DIR=site PROJECT_DIR=. SOURCE_ROOT="$work/prj" OUT_DIR="$work/prj/site/assets"
if [[ "$rc" != 1 ]] || ! grep -q "OUT_DIR is inside publish_dir" "$work/s18.log"; then bad "stage into publish_dir: exit $rc"; show s18
else echo "ok   stage refused: an OUT_DIR inside publish_dir"; fi

# ---------------------------------------------------------------------- plan
plan() {
  local c="$1"; shift
  run "$c" "$lib/netlify_deploy.sh" plan PAYLOAD_DIR="$payload" DEPLOY_SITE_ID="$site" DEPLOY_PRODUCTION=true \
    NETLIFY_AUTH_TOKEN="$token" "$@"
}
plan p1
if [[ "$rc" != 0 || "$(out p1 files)" != 7 || "$(out p1 deployed)" != false || -n "$(out p1 url)" || -n "$(out p1 deploy_id)" ]]; then
  bad "plan on the fixture's payload: exit $rc, files '$(out p1 files)', deployed '$(out p1 deployed)'"; show p1
elif [[ -s "$work/stub.api" ]]; then
  bad "plan contacted the API: $(api kinds)"
elif ! grep -q "This step sent nothing" "$work/p1.summary" || grep -q -F -- "$token" "$work/p1.log" "$work/p1.out" "$work/p1.summary"; then
  bad "plan wrote no summary, or printed the token"
elif [[ -n "$(left_in_rt)" ]]; then
  bad "plan left a directory in RUNNER_TEMP"
else
  echo "ok   plan: the payload and the settings are checked, 7 files reported, and Netlify is not contacted"
fi
plan p2 DEPLOY_SITE_ID=; refused p2 "no site_id" "site_id is empty"
plan p3 DEPLOY_SITE_ID=ci-helpers-fixture.netlify.app; refused p3 "a site name for site_id" "site_id is not a Netlify site ID"
plan p4 DEPLOY_SITE_ID=01234567-89AB-CDEF-0123-456789ABCDEF; refused p4 "a site_id in upper case" "site_id is not a Netlify site ID"
plan p5 DEPLOY_SITE_ID="$site/../../accounts"; refused p5 "a site_id with a path in it" "site_id is not a Netlify site ID"
plan p6 DEPLOY_SITE_ID="$site"$'\n'"$site"; refused p6 "a site_id of two lines" "site_id is not a Netlify site ID"
plan p7 DEPLOY_PRODUCTION=yes; refused p7 "a production that is not true or false" "production must be true or false"
plan p8 PAYLOAD_DIR="$work/no-such"; refused p8 "no payload" "PAYLOAD_DIR is not a directory"
# A payload the pack step did not make.
cp_payload() { chmod -R u+w "$work/cp" 2>/dev/null || true; rm -rf "$work/cp"; cp -RP "$payload" "$work/cp"; }
both_refuse() {  # <label> <message>: plan and deploy both refuse, with no request
  plan pr PAYLOAD_DIR="$work/cp"; refused pr "plan: $1" "$2"
  run dr "$lib/netlify_deploy.sh" deploy PAYLOAD_DIR="$work/cp" DEPLOY_SITE_ID="$site" NETLIFY_AUTH_TOKEN="$token"
  refused dr "deploy: $1" "$2"
}
cp_payload; ln -s index.html "$work/cp/link.html"; both_refuse "a symlink in the payload" "'link.html' is a symlink"
cp_payload; ln -s /etc "$work/cp/etc"; both_refuse "a symlink to a directory of the runner's" "'etc' is a symlink"
cp_payload; echo "KEY=value" > "$work/cp/.env"; both_refuse "a dot file in the payload" "'.env' starts with a dot"
cp_payload; mkdir "$work/cp/assets/.git"; both_refuse "a dot directory below the top" "'assets/.git' starts with a dot"
cp_payload; echo '[[redirects]]' > "$work/cp/netlify.toml"; both_refuse "a netlify.toml at the top of the payload" "publish_dir holds a netlify.toml at the top"
cp_payload; echo x > "$work/cp/a#b"; both_refuse "a name with # in the payload" "holds # or ?"
cp_payload; mkfifo "$work/cp/pipe"; both_refuse "a fifo in the payload" "'pipe' is not a regular file"
rm -rf "$work/cp"; mkdir -p "$work/cp/empty"; both_refuse "a payload with no file" "there is no file to deploy"
rm -rf "$work/cp"

# -------------------------------------------------------------------- deploy
# deploy <case> [NAME=value ...]: every setting and the secret set, then the
# overrides. The lower-case names are the script's own variables, exported
# by the caller: none may change what the API process gets.
deploy() {
  local c="$1"; shift
  run "$c" "$lib/netlify_deploy.sh" deploy PAYLOAD_DIR="$payload" DEPLOY_SITE_ID="$site" DEPLOY_PRODUCTION=true \
    NETLIFY_AUTH_TOKEN="$token" NETLIFY_API_URL="http://127.0.0.1:$other_port" NETLIFY_SITE_ID=other \
    HTTPS_PROXY="http://127.0.0.1:$other_port" https_proxy="http://127.0.0.1:$other_port" \
    HTTP_PROXY="http://127.0.0.1:$other_port" http_proxy="http://127.0.0.1:$other_port" ALL_PROXY="http://127.0.0.1:$other_port" \
    SSL_CERT_FILE=/dev/null PYTHONPATH="$work/hostile-py" PYTHONSTARTUP="$work/hostile-py/start.py" \
    'BASH_FUNC_probe%%=() { :; }' \
    token=env-token api_origin="http://127.0.0.1:$other_port" api_script=/bin/false api_home=/usr py=/bin/false \
    site_id=other target=draft payload=/ production=false files=0 here=/ "$@"
}
mkdir -p "$work/hostile-py"; echo 'open("'"$work"'/hostile-py.ran", "w").write("x")' > "$work/hostile-py/start.py"
cp "$work/hostile-py/start.py" "$work/hostile-py/sitecustomize.py"
conf "{\"token\": \"$token\"}"
deploy d1 NETLIFY_AUTH_TOKEN=; refused d1 "no token" "netlify_auth_token is not set"
deploy d2 NETLIFY_AUTH_TOKEN=$'  \n'; refused d2 "a token of white space" "netlify_auth_token is not set"
deploy d3 NETLIFY_AUTH_TOKEN="first${token}"$'\n'"second"; refused d3 "a token of two lines" "holds white space, a control character"
deploy d3b NETLIFY_AUTH_TOKEN="Bearer ${token}"; refused d3b "a token of two words" "holds white space, a control character"
deploy d3c NETLIFY_AUTH_TOKEN="tok$(printf '\303\251')n"; refused d3c "a token that is not ASCII" "a character that is not ASCII"
deploy d4 DEPLOY_SITE_ID=--help; refused d4 "a setting plan refuses, in deploy too" "site_id is not a Netlify site ID"
deploy d5 NETLIFY_AUTH_TOKEN= NETLIFY_TOKEN="$token"; refused d5 "a token under a name the workflow does not set" "netlify_auth_token is not set"

# The digests the payload holds, as the API is told them.
digests() {
  python3 - "$1" <<'PY'
import hashlib, json, os, sys
root = sys.argv[1]
found = {}
for base, _, names in os.walk(root):
    for name in names:
        full = os.path.join(base, name)
        found["/" + os.path.relpath(full, root)] = hashlib.sha1(open(full, "rb").read()).hexdigest()
print(json.dumps(found, sort_keys=True))
PY
}
sent() { python3 -c 'import json,sys; b=json.loads(sys.argv[1]); print(json.dumps(b["files"], sort_keys=True)); print(b["draft"], b["async"], sorted(b))' "$(api create)"; }

deploy d6 NETLIFY_AUTH_TOKEN="$token"$'\r\n'
dep1="$(out d6 deploy_id)"
if [[ "$rc" != 0 || "$(out d6 deployed)" != true || "$(out d6 files)" != 7 || ! "$dep1" =~ ^dep[0-9]+$ ]]; then
  bad "deploy to the stand-in: exit $rc, deployed '$(out d6 deployed)', deploy_id '$dep1'"; show d6
elif [[ "$(out d6 url)" != "https://ci-helpers-fixture.netlify.app" ]]; then
  bad "a production deploy reported the url '$(out d6 url)'"
elif [[ "$(sent | sed -n 1p)" != "$(digests "$payload")" ]]; then
  bad "the digest sent is not the sha1 of every file of the payload: $(sent | sed -n 1p)"
elif [[ "$(sent | sed -n 2p)" != "False True ['async', 'draft', 'files']" ]]; then
  bad "the deploy was created as: $(sent | sed -n 2p)"
elif [[ "$(api uploads)" != ".well-known/security.txt _headers _redirects assets/app.css index.html" ]]; then
  bad "the files uploaded: $(api uploads); expected each distinct file once"
elif [[ "$(api kinds)" != "create poll upload upload upload upload upload poll" ]]; then
  bad "the requests were: $(api kinds)"
elif [[ "$(api auth)" != "Bearer $token" ]]; then
  bad "a request went without the token as its Authorization header, or with its line end"
elif [[ "$(api leak "$token")" != 0 ]]; then
  bad "the token is in a path or a body"
elif [[ "$(api agents)" != "ci-helpers-netlify-deploy" ]]; then
  bad "the requests name the client as: $(api agents)"
elif [[ -s "$work/other.api" || -e "$work/hostile-py.ran" ]]; then
  bad "a proxy or an address of the caller's environment was used, or a Python start file of the caller's ran"
elif grep -q -F -- "$token" "$work/d6.log" "$work/d6.out" "$work/d6.summary"; then
  bad "the token is in the output"
elif [[ -n "$(left_in_rt)" ]]; then
  bad "deploy left its private directory in RUNNER_TEMP"
elif ! grep -q "Deployed \`$site\` (production), deploy \`$dep1\`: 7 file(s), 5 uploaded" "$work/d6.summary"; then
  bad "deploy wrote no summary"; cat "$work/d6.summary"
else
  echo "ok   deploy: the sha1 of every file, then each distinct file once; the token in the Authorization header only; nothing left"
fi
deploy d7 DEPLOY_PRODUCTION=false
if [[ "$rc" != 0 || "$(sent | sed -n 2p)" != "True True ['async', 'draft', 'files']" ]] \
   || [[ "$(out d7 url)" != "https://$(out d7 deploy_id)--ci-helpers-fixture.netlify.app" ]] || ! grep -q "(draft)" "$work/d7.summary"; then
  bad "a draft deploy: exit $rc, created as '$(sent | sed -n 2p)', url '$(out d7 url)'"; show d7
else
  echo "ok   deploy: production false creates a draft deploy and reports the deploy's own URL"
fi
index_sha="$(python3 -c 'import hashlib,sys; print(hashlib.sha1(open(sys.argv[1],"rb").read()).hexdigest())' "$payload/index.html")"
conf "{\"token\": \"$token\", \"known\": [\"$index_sha\"], \"preparing_polls\": 2, \"processing_polls\": 2}"
deploy d8
if [[ "$rc" != 0 || "$(api uploads)" != ".well-known/security.txt _headers _redirects assets/app.css" ]]; then
  bad "a deploy where Netlify holds a file already: exit $rc, uploaded: $(api uploads)"; show d8
elif [[ "$(api count poll)" -lt 6 ]] || ! grep -q "4 uploaded" "$work/d8.summary"; then
  bad "a deploy that is slow to prepare and to process was read $(api count poll) time(s)"
else
  echo "ok   deploy: a file Netlify already holds is not uploaded, and a deploy that is slow to prepare and process is waited for"
fi
all_known="$(python3 -c 'import json,sys; print(json.dumps(sorted(set(json.loads(sys.argv[1]).values()))))' "$(digests "$payload")")"
conf "{\"token\": \"$token\", \"known\": $all_known}"
deploy d8b
if [[ "$rc" != 0 || "$(out d8b deployed)" != true || "$(api count upload)" != 0 ]] || ! grep -q "0 uploaded" "$work/d8b.summary"; then
  bad "a deploy where Netlify holds every file: exit $rc, $(api count upload) upload(s)"; show d8b
else
  echo "ok   deploy: a deploy of files Netlify already holds uploads nothing and is still a deploy"
fi
conf "{\"token\": \"$token\", \"final_state\": \"error\"}"
deploy d9
if [[ "$rc" != 1 || "$(out d9 deployed)" == true || -n "$(out d9 url)" ]] || ! grep -q "Netlify reports the deploy failed: the stand-in was told to fail this deploy" "$work/d9.log"; then
  bad "a deploy Netlify reports as failed: exit $rc, deployed '$(out d9 deployed)'"; show d9
elif [[ "$(api count cancel)" != 1 || -n "$(left_in_rt)" ]] || grep -q -F -- "$token" "$work/d9.log" "$work/d9.out" "$work/d9.summary"; then
  bad "a failed deploy was not cancelled, or left its private directory or the token in the output"
else
  echo "ok   deploy: a deploy Netlify reports as failed fails the step with its message, is cancelled and reports nothing"
fi
conf '{"token": "another-token"}'
deploy d10
if [[ "$rc" != 1 || "$(api kinds)" != "create" ]] || ! grep -q "Netlify refused netlify_auth_token (401)" "$work/d10.log"; then
  bad "a token Netlify refuses: exit $rc, requests: $(api kinds)"; show d10
elif grep -q -F -- "$token" "$work/d10.log" "$work/d10.out" "$work/d10.summary"; then
  bad "a refused token is printed"
else
  echo "ok   deploy: a token Netlify refuses fails after one request, and is not printed"
fi
conf "{\"token\": \"$token\", \"redirect\": {\"create\": \"http://127.0.0.1:$other_port/api/v1/sites/$site/deploys\"}}"
deploy d11
if [[ "$rc" != 1 || -s "$work/other.api" || "$(api kinds)" != "create" ]] || ! grep -q "answered a redirect (307). It is not followed" "$work/d11.log"; then
  bad "a redirect on the first request: exit $rc, requests: $(api kinds), followed: $(wc -l < "$work/other.api")"; show d11
else
  echo "ok   deploy: a redirect is an error, and the token is not sent where it points"
fi
conf "{\"token\": \"$token\", \"redirect\": {\"upload\": \"http://127.0.0.1:$other_port/files\"}}"
deploy d12
if [[ "$rc" != 1 || -s "$work/other.api" || "$(api count upload)" != 1 || "$(api count cancel)" != 1 ]]; then
  bad "a redirect on an upload: exit $rc, requests: $(api kinds), followed: $(wc -l < "$work/other.api")"; show d12
else
  echo "ok   deploy: a redirect on an upload is not followed either, and the deploy is cancelled"
fi
conf "{\"token\": \"$token\", \"fail\": {\"upload\": [500, 2], \"poll\": [503, 1]}}"
deploy d13
if [[ "$rc" != 0 || "$(api count upload)" != 7 || "$(out d13 deployed)" != true ]]; then
  bad "an upload answered 500 twice: exit $rc, $(api count upload) upload requests; expected 7 and a deploy"; show d13
else
  echo "ok   deploy: an upload and a read that are answered 5xx are tried again"
fi
conf "{\"token\": \"$token\", \"fail\": {\"create\": [429, 1], \"upload\": [429, 1]}}"
deploy d14
if [[ "$rc" != 0 || "$(api count create)" != 2 || "$(api count upload)" != 6 ]]; then
  bad "a 429: exit $rc, $(api count create) create and $(api count upload) upload requests; expected 2 and 6"; show d14
else
  echo "ok   deploy: a 429 is waited out, on the create too"
fi
# A create that gets no clear answer may have made a deploy: it is not sent
# again, nothing can cancel it, and the step says so. A create Netlify
# refuses made none.
for how in '"fail": {"create": [500, 1]}' '"drop": {"create": 1}' "\"redirect\": {\"create\": \"http://127.0.0.1:$other_port/api/v1/sites/$site/deploys\"}"; do
  conf "{\"token\": \"$token\", $how}"
  deploy d15
  if [[ "$rc" != 1 || "$(api kinds)" != "create" || "$(out d15 deployed)" == true || -s "$work/other.api" ]] \
     || ! grep -q "It is not sent again: Netlify may have taken it" "$work/d15.log" \
     || ! grep -q "A deploy may have been created, and nothing cancelled it" "$work/d15.log" || grep -q "No deploy was created" "$work/d15.log"; then
    bad "a create with no clear answer ($how): exit $rc, requests: $(api kinds); expected one request and a step that says a deploy may exist"; show d15
  fi
done
echo "ok   deploy: a create that gets a 5xx, no answer or a redirect is not sent twice, and the step says a deploy may have been created"
conf "{\"token\": \"$token\", \"fail\": {\"create\": [422, 1]}}"
deploy d15b
if [[ "$rc" != 1 || "$(api kinds)" != "create" ]] || ! grep -q "No deploy was created" "$work/d15b.log" || grep -q "may have been created" "$work/d15b.log"; then
  bad "a create Netlify refuses: exit $rc, requests: $(api kinds); expected a step that says no deploy was created"; show d15b
else
  echo "ok   deploy: a create Netlify refuses fails the step, which says no deploy was created"
fi
conf "{\"token\": \"$token\", \"final_state\": \"error\", \"drop\": {\"cancel\": 1}}"
deploy d15c
if [[ "$rc" != 1 || "$(api count cancel)" != 1 ]] || ! grep -q "the cancel got no clear answer: it may or may not be cancelled" "$work/d15c.log" \
   || ! grep -q "the deploy failed (above) after it was created" "$work/d15c.log" || grep -q "could not be cancelled" "$work/d15c.log"; then
  bad "a cancel with no answer: exit $rc, $(api count cancel) cancel request(s); expected 1 and a line that says it may be cancelled"; show d15c
else
  echo "ok   deploy: a cancel that gets no answer is not sent again, and is not reported as not cancelled"
fi
conf "{\"token\": \"$token\", \"drop\": {\"upload\": 1}}"
deploy d15d
if [[ "$rc" != 0 || "$(api count upload)" != 6 || "$(api count create)" != 1 || "$(out d15d deployed)" != true ]]; then
  bad "an upload whose answer is lost: exit $rc, $(api count upload) upload requests; expected 6 and a deploy"; show d15d
else
  echo "ok   deploy: an upload whose answer is lost is sent again: the same file to the same path"
fi
# shellcheck disable=SC2016  # the text is meant to reach the script unexpanded
conf "{\"token\": \"$token\", \"ssl_url\": \"https://x.netlify.app\$(id)\"}"
deploy d16
if [[ "$rc" != 0 || "$(out d16 deployed)" != true || -n "$(out d16 url)" ]]; then
  bad "a deploy whose URL is not a plain https URL: exit $rc, url '$(out d16 url)'; expected an empty url"; show d16
else
  echo "ok   deploy: a URL of the API that is not a plain https URL is not passed on"
fi
conf "{\"token\": \"$token\", \"extra_required\": [\"$(printf '%040d' 7)\"]}"
deploy d17
if [[ "$rc" != 1 || "$(api count upload)" != 0 || "$(api count cancel)" != 1 ]] || ! grep -q "asks for a file that is not in the payload" "$work/d17.log"; then
  bad "an API that asks for a digest the payload does not hold: exit $rc, requests: $(api kinds)"; show d17
else
  echo "ok   deploy: a digest the payload does not hold is refused, and nothing is uploaded"
fi
conf "{\"token\": \"$token\"}"
# Names that need escaping in the upload path.
rm -rf "$work/odd"; mkdir "$work/odd"
echo one > "$work/odd/a b.txt"; echo two > "$work/odd/50%.txt"; echo three > "$work/odd/"$'\xc3\xbc'".txt"; echo four > "$work/odd/a+b&c=d.txt"
deploy d18 PAYLOAD_DIR="$work/odd"
if [[ "$rc" != 0 || "$(api count upload)" != 4 || "$(sent | sed -n 1p)" != "$(digests "$work/odd")" ]]; then
  bad "a payload with names that need escaping: exit $rc, $(api count upload) upload(s)"; show d18
elif [[ "$(api uploads)" != "%C3%BC.txt 50%25.txt a%20b.txt a%2Bb%26c%3Dd.txt" ]]; then
  bad "the upload paths were: $(api uploads)"
else
  echo "ok   deploy: a space, a percent sign and a non-ASCII letter in a name are escaped in the upload path"
fi
run u1 "$script" publish
if [[ "$rc" != 2 ]]; then bad "an unknown mode: exit $rc; expected 2"; else echo "ok   an unknown mode is a usage error"; fi

# The process with the token: the real script, with a recorder in the place
# of netlify_api.py. It shows what the script hands that process.
rec="$work/rec"; mkdir "$rec"
cp "$script" "$root/scripts/netlify_site_check.py" "$rec/"
cat > "$rec/netlify_api.py" <<PY
import json, os, stat, sys
json.dump({"argv": sys.argv[1:], "env": dict(os.environ), "cwd": os.getcwd(), "stdin": sys.stdin.read(),
           "path": os.listdir(os.environ["PATH"]), "flags": [sys.flags.isolated, sys.flags.ignore_environment],
           "mode": oct(stat.S_IMODE(os.stat(os.path.dirname(os.environ["HOME"])).st_mode))},
          open("$work/rec.json", "w"))
print("deploy_id=rec1"); print("url=https://rec.netlify.app"); print("uploaded=3")
PY
run d20 "$rec/netlify_deploy.sh" deploy PAYLOAD_DIR="$payload" DEPLOY_SITE_ID="$site" DEPLOY_PRODUCTION=false \
  NETLIFY_AUTH_TOKEN="$token" NETLIFY_API_URL=http://192.0.2.1 NODE_OPTIONS=--inspect DEPLOY_OTHER=1 \
  'BASH_FUNC_probe%%=() { :; }' token=env-token api_origin=http://192.0.2.1 api_script=/bin/false api_home=/usr \
  py=/bin/false site_id=other target=production payload=/ here=/
if [[ "$rc" != 0 || "$(out d20 deploy_id)" != rec1 || "$(out d20 url)" != "https://rec.netlify.app" ]]; then
  bad "deploy with the recorder: exit $rc"; show d20
elif ! python3 - "$work/rec.json" "$token" "$site" "$payload" "$rt" > "$work/rec.log" 2>&1 <<'PY'
import json, re, sys
r = json.load(open(sys.argv[1]))
token, site, payload, rt = sys.argv[2:]
errs = []
if r["argv"] != ["deploy", "https://api.netlify.com", site, "draft", payload]:
    errs.append(f"arguments: {r['argv']}")
if sorted(r["env"]) != ["HOME", "LANG", "NETLIFY_AUTH_TOKEN", "PATH", "TMPDIR"]:
    errs.append(f"environment: {sorted(r['env'])}")
if r["env"].get("NETLIFY_AUTH_TOKEN") != token:
    errs.append("the token is not the secret's value")
home = r["env"].get("HOME", "")
if not re.fullmatch(re.escape(rt) + r"/netlify-deploy\.[A-Za-z0-9]+/home", home) or r["mode"] != "0o700":
    errs.append(f"HOME is {home} in a {r['mode']} directory")
if r["env"].get("PATH") != home + "/bin" or r["path"]:
    errs.append(f"PATH is {r['env'].get('PATH')} holding {r['path']}")
if r["cwd"] != home or r["stdin"] != "" or r["flags"] != [1, 1]:
    errs.append(f"cwd {r['cwd']}, stdin {r['stdin']!r}, flags {r['flags']}")
print("\n".join(errs))
sys.exit(1 if errs else 0)
PY
then
  bad "the process with the token was started with: $(tr '\n' ';' < "$work/rec.log")"
elif [[ -n "$(left_in_rt)" ]]; then
  bad "deploy left its private directory in RUNNER_TEMP"
else
  echo "ok   deploy: one process gets the token, the real API address, an emptied environment, an empty PATH and a private HOME"
fi

# netlify_api.py by itself: the addresses it refuses, and a deploy that
# never gets ready.
api_py() {  # api_py <case> <origin> [python code run first]
  local c="$1" origin="$2"
  : > "$work/stub.api"
  rc=0
  env -i NETLIFY_AUTH_TOKEN="$token" /usr/bin/python3 -I -c "
import sys
sys.path.insert(0, sys.argv[1])
import netlify_api
${3:-}
sys.exit(netlify_api.main(['netlify_api.py', 'deploy', sys.argv[2], sys.argv[3], 'production', sys.argv[4]]))
" "$lib" "$origin" "$site" "$payload" > "$work/$c.out" 2> "$work/$c.log" || rc=$?
}
# An address with credentials in it, put together here.
with_login="https://user:pw$(printf '\100')api.netlify.com"
for origin in "http://192.0.2.1" "http://localhost:$port" "$with_login" "https://api.netlify.com/other" "ftp://api.netlify.com" "api.netlify.com" "https://api.netlify.com:port" "https://[api" \
              "https://api.netlify.com:0" "https://api.netlif$(printf '\357\275\231').com" "https://api.netlify.com:65536"; do
  api_py a1 "$origin"
  if [[ "$rc" != 1 || -s "$work/stub.api" ]] || ! grep -q "the API origin is not https://<host>" "$work/a1.log"; then
    bad "netlify_api.py takes the origin $origin: exit $rc"; show a1
  fi
done
echo "ok   netlify_api.py: plain http for 127.0.0.1 only, an ASCII host, a port of 1-65535, and no credentials or path in the address"
conf "{\"token\": \"$token\", \"processing_polls\": 100000}"
api_py a2 "http://127.0.0.1:$port" "netlify_api.READY_TIMEOUT = 1"
if [[ "$rc" != 1 || "$(api count cancel)" != 1 || "$(tail -n 1 "$work/a2.out")" != created=true ]] || grep -q -E '^(deploy_id|url|uploaded|state)=' "$work/a2.out" \
   || ! grep -q "the deploy is still 'processing' after 1 seconds" "$work/a2.log"; then
  bad "a deploy that never gets ready: exit $rc, requests: $(api kinds)"; show a2
else
  echo "ok   netlify_api.py: a deploy that does not get ready in time fails and is cancelled"
fi
conf "{\"token\": \"$token\", \"preparing_polls\": 100000}"
api_py a3 "http://127.0.0.1:$port" "netlify_api.PREPARE_TIMEOUT = 1"
if [[ "$rc" != 1 || "$(api count upload)" != 0 || "$(api count cancel)" != 1 ]] || ! grep -q "the deploy is still 'preparing' after 1 seconds" "$work/a3.log"; then
  bad "a deploy that never gets prepared: exit $rc, requests: $(api kinds)"; show a3
else
  echo "ok   netlify_api.py: a deploy Netlify does not prepare in time fails before any upload"
fi
conf "{\"token\": \"$token\", \"fail\": {\"upload\": [429, 100000]}}"
api_py a4 "http://127.0.0.1:$port" "netlify_api.RATE_WAITS = 2"
if [[ "$rc" != 1 || "$(api count upload)" != 3 ]] || ! grep -q "still answers 429" "$work/a4.log"; then
  bad "an API that answers 429 for good: exit $rc, $(api count upload) upload requests; expected 3"; show a4
else
  echo "ok   netlify_api.py: a 429 that does not end fails the deploy"
fi
# An answer to the create that is too long to read, or that names no
# deploy: a deploy may exist. A 429 that does not end: none does.
conf "{\"token\": \"$token\"}"
api_py a4b "http://127.0.0.1:$port" "netlify_api.LIMIT = 100"
if [[ "$rc" != 1 || "$(api kinds)" != "create" || "$(tail -n 1 "$work/a4b.out")" != created=maybe ]] || ! grep -q "more than 100 bytes. It is not sent again: Netlify may have taken it" "$work/a4b.log"; then
  bad "a create answered with too long an answer: exit $rc, requests: $(api kinds), stdout: $(tr '\n' ' ' < "$work/a4b.out")"; show a4b
fi
conf "{\"token\": \"$token\", \"fail\": {\"create\": [202, 1]}}"
api_py a4c "http://127.0.0.1:$port"
if [[ "$rc" != 1 || "$(api kinds)" != "create" || "$(tail -n 1 "$work/a4c.out")" != created=maybe ]] || ! grep -q "answered 202 with no usable deploy id. Netlify may have created a deploy" "$work/a4c.log"; then
  bad "a create answered 202 with no deploy: exit $rc, requests: $(api kinds), stdout: $(tr '\n' ' ' < "$work/a4c.out")"; show a4c
fi
# JSON nested too deep to parse is not JSON: on the create a deploy may
# exist, on a read the deploy fails cleanly. Neither is a traceback.
conf "{\"token\": \"$token\", \"deep\": [\"create\"]}"
api_py a4e "http://127.0.0.1:$port"
if [[ "$rc" != 1 || "$(api kinds)" != "create" || "$(tail -n 1 "$work/a4e.out")" != created=maybe ]] || grep -q -E 'Traceback|stopped on' "$work/a4e.log" \
   || ! grep -q "answered 200 with no usable deploy id. Netlify may have created a deploy" "$work/a4e.log"; then
  bad "a create answered with JSON nested 100000 deep: exit $rc, requests: $(api kinds), stdout: $(tr '\n' ' ' < "$work/a4e.out")"; show a4e
fi
conf "{\"token\": \"$token\", \"deep\": [\"poll\"]}"
api_py a4f "http://127.0.0.1:$port"
if [[ "$rc" != 1 || "$(api count poll)" == 0 || "$(api count upload)" != 0 ]] || grep -q -E 'Traceback|stopped on' "$work/a4f.log" || ! grep -q '::error::netlify_api' "$work/a4f.log"; then
  bad "a read answered with JSON nested 100000 deep: exit $rc, requests: $(api kinds)"; show a4f
else
  echo "ok   netlify_api.py: JSON nested too deep is not JSON, on a write and on a read"
fi
# A Retry-After int() refuses: not a traceback, the default wait.
for after in "$(printf '\302\262')" "$(printf '9%.0s' {1..5000})"; do
  conf "{\"token\": \"$token\", \"fail\": {\"create\": [429, 1]}, \"retry_after\": \"$after\"}"
  api_py a4g "http://127.0.0.1:$port" "import time; time.sleep = lambda s: print(f'wait={s}')"
  if [[ "$rc" != 0 || "$(api count create)" != 2 ]] || ! grep -q '^wait=15$' "$work/a4g.out" || grep -q -E 'Traceback|stopped on' "$work/a4g.log"; then
    bad "a 429 with Retry-After '${after:0:8}': exit $rc, requests: $(api kinds)"; show a4g
  fi
done
echo "ok   netlify_api.py: a Retry-After that is not a short ASCII number waits the default"
conf "{\"token\": \"$token\", \"fail\": {\"create\": [429, 100000]}}"
api_py a4d "http://127.0.0.1:$port" "netlify_api.RATE_WAITS = 1"
if [[ "$rc" != 1 || "$(api kinds)" != "create create" || "$(tail -n 1 "$work/a4d.out")" != created=false ]]; then
  bad "a create answered 429 for good: exit $rc, requests: $(api kinds), stdout: $(tr '\n' ' ' < "$work/a4d.out")"; show a4d
else
  echo "ok   netlify_api.py: created=maybe after a create with no clear answer, created=false after one that was not taken"
fi
conf "{\"token\": \"$token\"}"
rc=0; env -i /usr/bin/python3 -I "$lib/netlify_api.py" deploy "http://127.0.0.1:$port" "$site" production "$payload" > "$work/a5.log" 2>&1 || rc=$?
if [[ "$rc" != 1 ]] || ! grep -q "NETLIFY_AUTH_TOKEN is empty" "$work/a5.log"; then bad "netlify_api.py with no token: exit $rc"; show a5
else echo "ok   netlify_api.py: no token, no request"; fi
# Without the script's check before it: a symlink is not read, whatever it points at.
rm -rf "$work/linked"; mkdir "$work/linked"; echo x > "$work/linked/index.html"; ln -s /etc/hostname "$work/linked/host.txt"
: > "$work/stub.api"
rc=0; env -i NETLIFY_AUTH_TOKEN="$token" /usr/bin/python3 -I "$lib/netlify_api.py" deploy "http://127.0.0.1:$port" "$site" production "$work/linked" > "$work/a6.log" 2>&1 || rc=$?
if [[ "$rc" != 1 || -s "$work/stub.api" ]] || ! grep -q "'host.txt' is not a regular file that can be read" "$work/a6.log"; then
  bad "netlify_api.py on a payload with a symlink: exit $rc, requests: $(api kinds)"; show a6
else
  echo "ok   netlify_api.py: a symlink in the payload is not read, and nothing is sent"
fi
# A token that is not printable ASCII: refused, not sent and not a traceback.
: > "$work/stub.api"
rc=0; env -i NETLIFY_AUTH_TOKEN="tok$(printf '\342\200\231')en" LANG=C.UTF-8 /usr/bin/python3 -I "$lib/netlify_api.py" deploy "http://127.0.0.1:$port" "$site" production "$payload" > "$work/a7.log" 2>&1 || rc=$?
if [[ "$rc" != 1 || -s "$work/stub.api" ]] || grep -q -E 'Traceback|stopped on' "$work/a7.log" || ! grep -q "not one word of printable ASCII" "$work/a7.log"; then
  bad "netlify_api.py with a token that is not ASCII: exit $rc, requests: $(api kinds)"; show a7
else
  echo "ok   netlify_api.py: a token that is not printable ASCII is refused before any request"
fi
# A name that is not UTF-8: refused before the deploy is created.
rm -rf "$work/latin"; mkdir "$work/latin"; echo x > "$work/latin/index.html"; echo y > "$work/latin/$(printf 'caf\351.html')"
: > "$work/stub.api"
rc=0; env -i NETLIFY_AUTH_TOKEN="$token" LANG=C.UTF-8 /usr/bin/python3 -I "$lib/netlify_api.py" deploy "http://127.0.0.1:$port" "$site" production "$work/latin" > "$work/a8.log" 2>&1 || rc=$?
if [[ "$rc" != 1 || -s "$work/stub.api" ]] || grep -q -E 'Traceback|stopped on' "$work/a8.log" || ! grep -q "is not a UTF-8 name" "$work/a8.log"; then
  bad "netlify_api.py on a name that is not UTF-8: exit $rc, requests: $(api kinds)"; show a8
else
  echo "ok   netlify_api.py: a name that is not UTF-8 is refused before any request"
fi
rc=0; /usr/bin/python3 -I "$lib/netlify_api.py" deploy > /dev/null 2>&1 || rc=$?
if [[ "$rc" != 2 ]]; then bad "netlify_api.py with no arguments: exit $rc; expected 2"; else echo "ok   netlify_api.py: a usage error is exit 2"; fi

# ------------------------------------------ functions the caller exported
fn_setup "$script"
fn_premise "$script" plan
conf "{\"token\": \"$token\"}"
stage f1 "$work/prj" "${fn_env[@]}"; fn_case f1 "stage"
plan f2 "${fn_env[@]}"; fn_case f2 "plan"
deploy f3 "${fn_env[@]}"; fn_case f3 "deploy"

# ---------------------------------------------- the workflow's steps, as written
if [[ ! -x /usr/bin/rsync && ! -x /bin/rsync ]]; then
  bad "rsync is not in /usr/bin or /bin: the workflow's pack step needs it"
else
  # The library checkout as actions/checkout leaves it: the scripts, the pins
  # and a HEAD detached at the workflow's commit. The working tree's files,
  # so an uncommitted script is the one that runs, with the stand-in's
  # address in the copy.
  ws="$work/ws"; wrt="$work/wrt"; wf_sha=0123456789abcdef0123456789abcdef01234567
  mkdir -p "$ws/.ci-helpers-scripts/.git" "$wrt" "$work/hostile"
  cp -R "$root/scripts" "$ws/.ci-helpers-scripts/scripts"
  cp "$lib/netlify_deploy.sh" "$ws/.ci-helpers-scripts/scripts/netlify_deploy.sh"
  cp "$root/toolchain-pins.env" "$root/scanner-pins.env" "$ws/.ci-helpers-scripts/"
  echo "$wf_sha" > "$ws/.ci-helpers-scripts/.git/HEAD"
  : > "$work/iso.out"
  ( cd "$ws" && env -i PATH=/usr/bin:/bin HOME="$work/home" WF_SHA="$wf_sha" RUNNER_TEMP="$wrt" \
      GITHUB_OUTPUT="$work/iso.out" /bin/sh -e "$work/isolate.sh" ) > "$work/iso.log" 2>&1 \
    || { bad "the isolate step failed"; show iso; }
  wlib="$(out iso lib)"; lib_hash="$(out iso hash)"
  # A python3, a netlify and the rest first on the step's PATH: the deploy
  # step must start none of them.
  for tool in python3 python netlify ntl node npx npm curl git; do
    printf '#!/bin/sh\necho "%s" >> "%s"\nexit 97\n' "$tool" "$work/hostile.calls" > "$work/hostile/$tool"
    chmod +x "$work/hostile/$tool"
  done
  : > "$work/hostile.calls"

  # wstep <case> <script> [NAME=value ...]: a step's run script under
  # /bin/sh -e with the step's env keys and nothing of this shell's.
  wstep() {
    local c="$1" which="$2" key; shift 2
    local -a envs=()
    while IFS= read -r key; do envs+=("$key="); done < "$work/$which.env"
    : > "$work/$c.out"; : > "$work/$c.summary"; : > "$work/stub.api"; : > "$work/other.api"
    rc=0
    ( cd "$ws" && env -i PATH="$work/hostile:/usr/bin:/bin" HOME="$work/home" CI=true GITHUB_ACTIONS=true \
        GITHUB_WORKSPACE="$ws" RUNNER_OS=Linux RUNNER_ARCH=X64 RUNNER_TOOL_CACHE="$work/tc" "${envs[@]}" \
        LIB="$wlib" LIB_HASH="$lib_hash" RUNNER_TEMP="$wrt" DECOY_SECRET=decoy-value \
        GITHUB_OUTPUT="$work/$c.out" GITHUB_STEP_SUMMARY="$work/$c.summary" "$@" \
        /bin/sh -e "$work/$which.sh" ) < "$work/stdin" > "$work/$c.log" 2>&1 || rc=$?
  }
  manifest_of() { awk '/^manifest<</ { d = substr($0, 11); on = 1; next } on && $0 == d { on = 0 } on' "$work/$1.out"; }
  # The build job's pack step on a checkout, with the build job's PATH and
  # the project in a working_directory below the workspace.
  src="$work/checkout"; mkdir -p "$src/web"; cp -RP "$fixture/." "$src/web/"
  wpack() {  # wpack <case> [NAME=value ...]
    local c="$1"; shift
    wstep "$c" pack PATH=/usr/bin:/bin GITHUB_WORKSPACE="$src" WORKDIR=web PUBLISH_DIR=site \
      PAYLOAD_EXCLUDES="drafts" RUN_ID=7 RUN_ATTEMPT=2 "$@"
  }
  wpack w0
  manifest="$(manifest_of w0)"
  if [[ "$rc" != 0 || ! "$(out w0 artifact)" =~ ^netlify-deploy-7-2-[0-9a-f]{16}$ || "$(out w0 files)" != 6 ]] \
     || [[ "$manifest" != "$(cd "$wrt/netlify-deploy-out" && sha ./payload.tar.gz)" ]]; then
    bad "the pack step on the fixture: exit $rc, artifact '$(out w0 artifact)', files '$(out w0 files)', manifest '$manifest'"; show w0
  else
    echo "ok   the workflow's pack step writes one tarball of publish_dir, its sha256 manifest and a run-specific artifact name"
  fi
  wpack w0b WORKDIR=../outside
  if [[ "$rc" == 0 || -n "$(out w0b artifact)" ]]; then bad "the pack step must refuse a working_directory outside the workspace: exit $rc"; show w0b
  else echo "ok   the workflow's pack step refuses a working_directory outside the workspace and names no artifact"; fi
  for dir in "" /etc ../.. ../../home; do
    wpack w0c PUBLISH_DIR="$dir"
    if [[ "$rc" == 0 || -n "$(out w0c artifact)" ]] || ! grep -q -e "publish_dir is empty or absolute" -e "publish_dir resolves outside the checkout" -e "publish_dir is not a directory" "$work/w0c.log"; then
      bad "the pack step must refuse the publish_dir '$dir': exit $rc"; show w0c
    fi
  done
  echo "ok   the workflow's pack step refuses a publish_dir that is empty, absolute or outside the workspace"
  mkdir -p "$src/web/netlify/functions"; echo x > "$src/web/netlify/functions/hello.js"
  wpack w0d
  rm -rf "$src/web/netlify"
  if [[ "$rc" == 0 || -n "$(out w0d artifact)" ]] || ! grep -q "the project has functions in netlify/functions" "$work/w0d.log"; then
    bad "the pack step must refuse a project with functions: exit $rc"; show w0d
  else
    echo "ok   the workflow's pack step refuses a project with functions, and names no artifact"
  fi

  # What upload-artifact and download-artifact do between the jobs.
  wpack w0e
  manifest="$(manifest_of w0e)"
  cp -R "$wrt/netlify-deploy-out" "$wrt/netlify-deploy-in"

  wplan() {  # wplan <case> [NAME=value ...]
    local c="$1"; shift
    wstep "$c" plan MANIFEST="$manifest" DEPLOY_SITE_ID="$site" DEPLOY_PRODUCTION=true "$@"
  }
  wplan w1
  if [[ "$rc" != 0 || "$(out w1 files)" != 6 || "$(out w1 deployed)" != false || ! -f "$wrt/netlify-deploy-payload/payload/.well-known/security.txt" ]]; then
    bad "the check step on the fixture's payload: exit $rc, files '$(out w1 files)'"; show w1
  elif [[ -s "$work/stub.api" || -s "$work/hostile.calls" ]]; then
    bad "the check step contacted the API, or ran $(tr '\n' ' ' < "$work/hostile.calls")from the caller's PATH"
  else
    echo "ok   the workflow's check step verifies and unpacks the payload, reports 6 files and contacts nothing"
  fi
  wplan w2 MANIFEST="${manifest/[0-9a-f]/z}"
  if [[ "$rc" == 0 ]]; then bad "the check step accepts a manifest that is not a sha256 list"; show w2
  else echo "ok   the workflow's check step refuses a malformed manifest"; fi
  wrong="$(printf 'tampered' | sha | cut -d' ' -f1)"
  wplan w3 MANIFEST="$wrong  ./payload.tar.gz"
  if [[ "$rc" == 0 || -n "$(out w3 files)" ]]; then
    bad "the check step accepts a tarball that is not the one the build listed"; show w3
  else echo "ok   the workflow's check step refuses a tarball whose sha256 is not the manifest's"; fi
  wplan w4 DEPLOY_SITE_ID="ci-helpers-fixture"
  if [[ "$rc" != 1 ]] || ! grep -q "site_id is not a Netlify site ID" "$work/w4.log"; then
    bad "the check step must refuse a bad site_id, in a dry run too: exit $rc"; show w4
  else echo "ok   the workflow's check step refuses a bad setting before the step with the secret"; fi

  # A tarball that was not made by the pack step: a relative symlink, which
  # scripts/safe_untar.py unpacks, and a dot file.
  wdeploy() {  # wdeploy <case> [NAME=value ...]
    local c="$1"; shift
    wstep "$c" dep PAYLOAD_DIR="$wrt/netlify-deploy-payload/payload" DEPLOY_SITE_ID="$site" \
      DEPLOY_PRODUCTION=true NETLIFY_AUTH_TOKEN="$token" \
      NETLIFY_API_URL="http://127.0.0.1:$other_port" HTTPS_PROXY="http://127.0.0.1:$other_port" \
      HTTP_PROXY="http://127.0.0.1:$other_port" http_proxy="http://127.0.0.1:$other_port" "$@"
  }
  for planted in link dot; do
    rm -rf "$work/evil"; mkdir -p "$work/evil/out"; cp -RP "$payload" "$work/evil/payload"
    if [[ "$planted" == link ]]; then ln -s index.html "$work/evil/payload/copy.html"; msg="'copy.html' is a symlink"
    else echo "KEY=value" > "$work/evil/payload/.env"; msg="'.env' starts with a dot"; fi
    (cd "$work/evil" && tar -czf out/payload.tar.gz payload)
    evil="$(cd "$work/evil/out" && sha ./payload.tar.gz)"
    rm -rf "$wrt/netlify-deploy-in"; cp -R "$work/evil/out" "$wrt/netlify-deploy-in"
    wplan w4b MANIFEST="$evil"
    if [[ "$rc" != 1 || -n "$(out w4b files)" ]] || ! grep -q -F "$msg" "$work/w4b.log"; then
      bad "the check step must refuse a payload with a $planted the pack step never leaves: exit $rc"; show w4b
    fi
    wdeploy w4c
    if [[ "$rc" != 1 || -s "$work/stub.api" ]] || ! grep -q -F "$msg" "$work/w4c.log"; then
      bad "the deploy step must refuse that payload too, with no request: exit $rc"; show w4c
    fi
  done
  echo "ok   the workflow's check and deploy steps refuse a payload the pack step did not make, before any request"
  # The fixture's payload again, for the deploy step.
  wpack w4d
  manifest="$(manifest_of w4d)"
  rm -rf "$wrt/netlify-deploy-in"; cp -R "$wrt/netlify-deploy-out" "$wrt/netlify-deploy-in"
  wplan w5
  : > "$work/hostile.calls"
  wdeploy w6
  if [[ "$rc" != 0 || "$(out w6 deployed)" != true || "$(out w6 url)" != "https://ci-helpers-fixture.netlify.app" || ! "$(out w6 deploy_id)" =~ ^dep[0-9]+$ ]]; then
    bad "the deploy step on the fixture's payload: exit $rc, deployed '$(out w6 deployed)', url '$(out w6 url)'"; show w6
  elif [[ -s "$work/hostile.calls" ]]; then
    bad "the deploy step ran $(tr '\n' ' ' < "$work/hostile.calls")from the caller's PATH"
  elif [[ "$(api auth)" != "Bearer $token" || "$(api count upload)" != 5 || -s "$work/other.api" ]]; then
    bad "the deploy step sent $(api count upload) file(s) as '$(api auth)', or used an address of the step's environment"
  elif grep -q -F -e "$token" -e decoy-value "$work/w6.log" "$work/w6.out" "$work/w6.summary" \
       || grep -r -q -F -e "$token" "$wrt" \
       || [[ -n "$(find "$wrt" -mindepth 1 -maxdepth 1 -name 'netlify-deploy.*' ! -name 'netlify-deploy-*' -print -quit)" ]]; then
    bad "the deploy step: the token is in the output or on disk afterwards"; show w6
  else
    echo "ok   the workflow's deploy step deploys from the clean environment with the token, starts nothing of the caller's PATH and leaves no token"
  fi
  wdeploy w7 NETLIFY_AUTH_TOKEN=
  if [[ "$rc" != 1 || -s "$work/stub.api" ]] || ! grep -q "netlify_auth_token is not set" "$work/w7.log"; then
    bad "the deploy step with no token: exit $rc; expected 1 and no request"; show w7
  else
    echo "ok   the workflow's deploy step with no token fails before any request"
  fi
  wdeploy w8 LIB_HASH=1111111111111111111111111111111111111111111111111111111111111111
  if [[ "$rc" != 1 || -s "$work/stub.api" ]] || ! grep -q "changed since it was verified" "$work/w8.log"; then
    bad "the deploy step with another library hash: exit $rc; expected 1 and no request"; show w8
  else
    echo "ok   the workflow's deploy step runs nothing from a library copy that changed"
  fi
  ( cd "$ws" && env -i PATH=/usr/bin:/bin HOME="$work/home" LIB_0="$wlib" LIB_1="" /bin/sh -e "$work/release.sh" ) \
    > "$work/rel.log" 2>&1 || { bad "the release step failed"; show rel; }
  if [[ -e "$wlib" ]]; then bad "the release step left the library copy"; fi
fi

if [[ "$fail" != 0 ]]; then exit 1; fi
echo "ok: netlify-deploy verdicts: the wiring, the project, the payload, the refusals and a deploy to a stand-in API"
