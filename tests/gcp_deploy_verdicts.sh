#!/usr/bin/env bash
# SCRIPT: gcp_deploy_verdicts.sh
# DESCRIPTION: gcp-deploy.yml, scripts/gcp_deploy.sh and scripts/gcp_run.py,
#              as the workflow runs them.
#              The wiring: one job with `id-token: write`, no secret, no
#              checkout of the caller, one step that passes the OIDC request
#              token on and that dry_run skips, no expression in a run
#              script, no gcloud, no action that signs in, and addresses no
#              input or variable changes.
#              The rules: an image is taken by digest from Artifact
#              Registry and by nothing else; a service is sent back as it
#              was read but for one image.
#              plan: the settings a deploy refuses, with nothing contacted.
#              deploy against tests/gcp_api_stub.py on 127.0.0.1: no
#              request token is refused before any request; each token goes
#              to its one service; the service keeps every field but the
#              image; a write carries the etag that was read; a service
#              with several containers needs `container`; a missing service
#              needs `create`; a failed operation, a revision that is not
#              ready and a rollout longer than wait_seconds fail the step;
#              a redirect is not followed; a 5xx is tried again; the
#              process with the token gets an emptied environment, a PATH
#              with no program and a private HOME that is gone afterwards.
#              The workflow's own steps, as written, through the isolate
#              step's copy of the library and the clean environment.
#              Google is never contacted and nothing is downloaded. The one
#              change a test makes to the code under test is the three
#              Google addresses, in its own copy of scripts/gcp_run.py.
# USAGE: bash tests/gcp_deploy_verdicts.sh
# NEEDS: python3 with PyYAML; /usr/bin/python3 for the deploy and the
#        workflow steps.
# ----------------------------------------------------
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
script="$root/scripts/gcp_deploy.sh"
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

# The script's own variable names, and what tests/deploy_script_env.py
# requires of a script: it unsets every function it inherited, then its own
# names, before anything else.
python3 "$root/tests/deploy_script_env.py" "$script" > "$work/own-names" || exit 1
fn_env=()  # fn_setup fills it
# shellcheck source=/dev/null
. "$root/tests/deploy_env_cases.sh"

# ---------------------------------------------------------------- the wiring
# The run scripts and the env keys of the steps, once. An expression in a
# run script would run unrendered here.
python3 - "$root" "$work" <<'PY' || { echo "FAIL gcp-deploy.yml is not wired as this test expects" >&2; exit 1; }
import re, sys, yaml
root, work = sys.argv[1:]
path = f"{root}/.github/workflows/gcp-deploy.yml"
text = open(path).read()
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
if deploy.get("permissions") != {"contents": "read", "id-token": "write"}:
    errs.append("job deploy must hold contents: read and id-token: write, nothing else")

# Inputs. There is no secret: the service account is acted as with the job's OIDC token.
if "secrets" in call:
    errs.append("the workflow takes a secret: there is no service account key")
for name in ("workload_identity_provider", "service_account", "project", "region", "service", "image"):
    if ins[name] != {"type": "string", "required": True}:
        errs.append(f"{name} must be a required string")
if ins["wait_seconds"] != {"type": "number", "default": 900}:
    errs.append("wait_seconds must be a number defaulting to 900")
for name in ("dry_run", "create"):
    if ins[name] != {"type": "boolean", "default": False}:
        errs.append(f"{name} must be a boolean defaulting to false")
for name, default in (("container", ""), ("audience", ""), ("environment", ""), ("concurrency_key", ""),
                      ("runner", "ubuntu-latest")):
    if ins[name] != {"type": "string", "default": default}:
        errs.append(f"{name} must be a string defaulting to '{default}'")
body = text[text.index("\nconcurrency:"):]
for name in ins:
    if not re.search(rf"inputs\.{name}\b", body):
        errs.append(f"input {name} is declared and never read")
code = re.sub(r"(?m)^\s*#.*$", "", body)
if "inherit" in code or "secrets." in code:
    errs.append("the job names a secret or says inherit: the workflow has no secret")

# No CLI, no client library, no action that signs in, no download, and
# addresses that nothing of the caller's changes.
src = open(f"{root}/scripts/gcp_deploy.sh").read()
src_code = re.sub(r"(?m)^\s*#.*$", "", src)
api = open(f"{root}/scripts/gcp_run.py").read()
api_code = re.sub(r'(?s)^.*?"""\n(?=import)', "", api, count=1)
api_code = re.sub(r"(?m)^\s*#.*$", "", api_code)
for label, t in (("gcp-deploy.yml", code), ("gcp_deploy.sh", src_code), ("gcp_run.py", api_code)):
    for word in ("google-github-actions", "gcloud", "gsutil", "google.auth", "google.cloud", "googleapiclient", "npx",
                 "npm ", "pip ", "@latest", "curl", "wget", "node ", "docker "):
        if word in t:
            errs.append(f"{label} names {word.strip()}")
for line in ('STS_ORIGIN = "https://sts.googleapis.com"\n', 'IAM_ORIGIN = "https://iamcredentials.googleapis.com"\n',
             'RUN_ORIGIN = "https://run.googleapis.com"\n'):
    if api_code.count(line) != 1:
        errs.append(f"gcp_run.py must set {line.split()[0]} once, to the Google address")
if len(re.findall(r"(?m)^[A-Z0-9_]*ORIGIN = ", api_code)) != 3 or "googleapis.com" in src_code:
    errs.append("the Google addresses are the three constants of gcp_run.py and nothing else")
if re.findall(r"Origin\(([^)]*)\)", api_code) != ["url", "STS_ORIGIN", "IAM_ORIGIN", "RUN_ORIGIN"]:
    errs.append("gcp_run.py opens a connection to something other than the runner's OIDC address and the three constants")
if re.findall(r"\$\{?([A-Z_]*(?:API|ORIGIN|URL|HOST|ENDPOINT)[A-Z_]*)", src_code) != ["ACTIONS_ID_TOKEN_REQUEST_URL"]:
    errs.append("gcp_deploy.sh reads an address from a variable other than ACTIONS_ID_TOKEN_REQUEST_URL, "
                "or reads that one more than once")
left = api_code.replace('os.environ.pop("ACTIONS_ID_TOKEN_REQUEST_TOKEN", "")', "").replace(
    'os.environ.pop("ACTIONS_ID_TOKEN_REQUEST_URL", "")', "")
if "environ" in left or "getenv" in left:
    errs.append("gcp_run.py reads the environment for something other than the request token and its address, once each")
for word in ("subprocess", "os.system", "popen", "urllib.request", "getproxies", "exec(", "eval(", "expanduser",
             "configparser", "open("):
    if word in api_code:
        errs.append(f"gcp_run.py names {word}: it starts no program, reads no file of the runner and uses no client "
                    "that follows a redirect or a proxy")
if 'plain = parts.scheme == "http" and parts.hostname == "127.0.0.1"' not in api_code:
    errs.append("gcp_run.py takes plain http for 127.0.0.1 only")
if "ssl.create_default_context()" not in api_code or "_create_unverified_context" in api_code or "CERT_NONE" in api_code \
        or "check_hostname" in api_code:
    errs.append("gcp_run.py checks the certificate of every host with the default context")
if src_code.count('export ACTIONS_ID_TOKEN_REQUEST_TOKEN="$oidc_token" ACTIONS_ID_TOKEN_REQUEST_URL="$oidc_url"') != 1 \
        or src_code.count("ACTIONS_ID_TOKEN_REQUEST_TOKEN=") != 1:
    errs.append("gcp_deploy.sh puts the request token in the environment of exactly one command")
if 'export PATH="$api_home/bin" HOME="$api_home"' not in src_code:
    errs.append("the process with the token must run with a PATH that is one empty directory, and a private HOME")
if "for here_v in $(compgen -e); do unset" not in src_code:
    errs.append("the process with the token must start from an emptied environment")
if 'exec "$py" -I "$api_script" deploy "${args[@]}" < /dev/null > "$1"' not in src_code:
    errs.append("gcp_deploy.sh must start gcp_run.py under python3 -I with nothing on stdin")
if src_code.count("gcp_run.py") != 1:
    errs.append("gcp_run.py is named in one place")
if not (src_code.index("\nunset -v here nl cr oidc_token ") < src_code.index('oidc_token="${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}"')
        < src_code.index("unset ACTIONS_ID_TOKEN_REQUEST_TOKEN")):
    errs.append("the request token leaves the environment at the top of the script")
for name in ins:
    if re.search(r"(arg|flag|option|extra|token|secret|key|access|endpoint|url|origin|host|credential)", name) \
            and name != "concurrency_key":
        errs.append(f"input {name} looks like a way to pass arguments, an address or a key")

# deploy: no checkout of the caller, the request token passed on by one step.
names = [s.get("name") for s in deploy["steps"]]
want = ["Check out ci-helpers scripts", "Isolate ci-helpers scripts", "Check the settings", "Deploy to Cloud Run",
        "Release ci-helpers library copy"]
if names != want:
    errs.append(f"deploy steps are {names}")
for s in deploy["steps"]:
    if "uses" in s and (not re.match(r"actions/checkout@[0-9a-f]{40}$", s["uses"])
                        or s["with"].get("repository") != "${{ job.workflow_repository }}"
                        or s["with"].get("ref") != "${{ job.workflow_sha }}"
                        or s["with"].get("persist-credentials") is not False):
        errs.append(f"the deploy job uses {s['uses']} for something other than the library at the workflow's commit")
isolate = step(deploy, "Isolate ci-helpers scripts")
plan = step(deploy, "Check the settings")
dep = step(deploy, "Deploy to Cloud Run")
release = step(deploy, "Release ci-helpers library copy")
for s in (isolate, plan, dep, release):
    if "${{" in s["run"]:
        errs.append(f"{s['name']}: an expression is spliced into the run script")
# The runner offers the request token to every step of a job with
# id-token: write. Only the deploy step lets it through.
for s in (isolate, plan):
    if "ACTIONS_ID_TOKEN" in str(s) or "exec /usr/bin/env -i " not in s["run"]:
        errs.append(f"{s['name']} must start from an emptied environment that holds no request token")
if "ACTIONS_ID_TOKEN" in str(release) or re.sub(r"\s+", " ", release["run"]).strip() != \
        'for d in "$LIB_0" "$LIB_1"; do if [ -n "$d" ] && [ -d "$d" ]; then /bin/chmod -R u+w "$d"; /bin/rm -rf -- "$d"; fi done':
    errs.append("the release step runs /bin/chmod and /bin/rm on the library copy and nothing else")
if dep.get("if") != "${{ !inputs.dry_run }}" or dep.get("id") != "deploy" or plan.get("id") != "plan":
    errs.append("the deploy step is id deploy and skipped by dry_run; the check step is id plan")
if "if" in plan:
    errs.append("the check step runs in every run, a dry run included")
if deploy.get("environment") != "${{ !inputs.dry_run && inputs.environment || '' }}":
    errs.append("the deploy job takes the environment input, except in a dry run")
env = dep["env"]
pairs = (("DEPLOY_WORKLOAD_IDENTITY_PROVIDER", "workload_identity_provider"), ("DEPLOY_SERVICE_ACCOUNT", "service_account"),
         ("DEPLOY_PROJECT", "project"), ("DEPLOY_REGION", "region"), ("DEPLOY_SERVICE", "service"),
         ("DEPLOY_IMAGE", "image"), ("DEPLOY_CONTAINER", "container"), ("DEPLOY_AUDIENCE", "audience"),
         ("DEPLOY_CREATE", "create"), ("DEPLOY_WAIT_SECONDS", "wait_seconds"))
for key, name in pairs:
    value = "${{ inputs.%s }}" % name
    if env.get(key) != value:
        errs.append(f"the deploy step must set {key} to {value}")
    if plan["env"].get(key) != value:
        errs.append(f"the check step must read the same {key} as the deploy step")
    if f"${{{key}:-" not in src:
        errs.append(f"gcp_deploy.sh does not read {key}")
if sorted(re.findall(r"\$\{(DEPLOY_[A-Z_]+):-", src)) != sorted(k for k, _ in pairs):
    errs.append("gcp_deploy.sh reads a DEPLOY_* setting the workflow does not set")
for key in env:
    if key.startswith(("GOOGLE_", "CLOUDSDK_", "GCLOUD_", "ACTIONS_")):
        errs.append(f"the deploy step sets {key}: the request token is the runner's, and no name of Google's tools is read")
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
        if k not in mine and k not in ("HOME", "STEP_PATH", "GITHUB_OUTPUT", "GITHUB_STEP_SUMMARY", "GITHUB_ACTIONS",
                                       "RUNNER_TEMP", "CI", "ACTIONS_ID_TOKEN_REQUEST_URL",
                                       "ACTIONS_ID_TOKEN_REQUEST_TOKEN"):
            errs.append(f"{k} is kept for the deploy step and nothing sets it")
    for k in ("ACTIONS_ID_TOKEN_REQUEST_URL", "ACTIONS_ID_TOKEN_REQUEST_TOKEN"):
        if k not in kept:
            errs.append(f"{k} is not in the deploy step's keep list: the script could not ask for the OIDC token")
if text.count("ACTIONS_ID_TOKEN_REQUEST_TOKEN") != 2:
    errs.append("ACTIONS_ID_TOKEN_REQUEST_TOKEN is named in one comment and one keep list")
for s in (plan, dep):
    if '. "$run_lib/scripts/lib_path.sh" secret\n' not in s["run"]:
        errs.append(f"{s['name']}: its PATH must be lib_path.sh secret; the job is offered the request token and "
                    "needs no tool of the step's PATH")
if not dep["run"].rstrip().endswith('/bin/bash "$run_lib/scripts/gcp_deploy.sh" deploy\nCI_HELPERS_RUN\n)"'):
    errs.append("the deploy step must end by running gcp_deploy.sh deploy from the checked copy")
if not plan["run"].rstrip().endswith('/bin/bash "$run_lib/scripts/gcp_deploy.sh" plan\nCI_HELPERS_RUN\n)"'):
    errs.append("the check step must end by running gcp_deploy.sh plan from the checked copy")
for k in plan["env"]:
    if plan["env"][k] != "" and k not in ("LIB", "LIB_HASH") and f'{k}="${k}"' not in plan["run"]:
        errs.append(f"{k} is in the check step's env and not passed into its clean environment")

# Concurrency: one deploy per service, never cancelled.
conc = d.get("concurrency") or {}
if conc.get("cancel-in-progress") != "${{ inputs.dry_run }}":
    errs.append("only a dry run may be cancelled")
group = str(conc.get("group"))
if "inputs.concurrency_key || format('{0}/{1}/{2}', inputs.project, inputs.region, inputs.service) }}" not in group \
        or "inputs.image" in group or "inputs.dry_run && github.ref || 'deploy'" not in group:
    errs.append("deploys to one service share a group, whatever the image; dry runs key on the ref")
outs = call["outputs"]
for name, value in (("deployed", "${{ jobs.deploy.outputs.deployed || 'false' }}"), ("target", "${{ jobs.deploy.outputs.target }}"),
                    ("url", "${{ jobs.deploy.outputs.url }}"), ("revision", "${{ jobs.deploy.outputs.revision }}")):
    if outs.get(name, {}).get("value") != value:
        errs.append(f"output {name} must be {value}")
if deploy["outputs"] != {"deployed": "${{ steps.deploy.outputs.deployed }}", "target": "${{ steps.plan.outputs.target }}",
                         "url": "${{ steps.deploy.outputs.url }}", "revision": "${{ steps.deploy.outputs.revision }}"}:
    errs.append("the deploy job reports target from the check step and the rest from the deploy step")

for key, s in (("isolate", isolate), ("plan", plan), ("dep", dep), ("release", release)):
    open(f"{work}/{key}.sh", "w").write(s["run"])
    open(f"{work}/{key}.env", "w").write("".join(f"{k}\n" for k, v in s["env"].items() if v == ""))
for e in errs:
    print(f"FAIL {e}")
sys.exit(1 if errs else 0)
PY
echo "ok   gcp-deploy.yml: one job with id-token: write, no secret, no checkout of the caller, one step passes the request token on and dry_run skips it, no gcloud, and addresses nothing changes"

# ------------------------------------------------------------------ the rules
digest="$(printf 'a%.0s' $(seq 1 64))"
old_digest="$(printf 'b%.0s' $(seq 1 64))"
if ! python3 -I -B - "$root/scripts" "$digest" > "$work/rules.log" 2>&1 <<'PY'
import copy, json, sys
sys.path.insert(0, sys.argv[1])
import gcp_run as g
digest = sys.argv[2]
errs = []
good = [f"us-central1-docker.pkg.dev/fixture-project/apps/web@sha256:{digest}",
        f"europe-docker.pkg.dev/fixture-project/apps/team/web_api.v2@sha256:{digest}",
        f"northamerica-northeast1-docker.pkg.dev/fixture-project/a/b--c@sha256:{digest}"]
for image in good:
    try:
        g.check_image(image)
    except g.Failed as exc:
        errs.append(f"refused {image}: {exc}")
base = "us-central1-docker.pkg.dev/fixture-project/apps/web"
refused = {
    "is not named by digest": [f"{base}:latest", f"{base}:1.2.3", base, f"{base}:sha256-{digest}"],
    "holds a tag or a port in front of its digest": [f"{base}:1.2.3@sha256:{digest}", f"{base}:latest@sha256:{digest}",
                                                     f"us-central1-docker.pkg.dev:443/fixture-project/apps/web@sha256:{digest}"],
    "is not an image of Artifact Registry named by digest": [
        f"{base}@sha256:{digest[:63]}", f"{base}@sha256:{digest}0", f"{base}@sha256:{digest.upper()}",
        f"{base}@sha512:{digest}{digest}", f"{base}@{digest}", f"gcr.io/fixture-project/web@sha256:{digest}",
        f"docker.io/library/nginx@sha256:{digest}", f"nginx@sha256:{digest}", f"ghcr.io/fixture/web@sha256:{digest}",
        f"https://{base}@sha256:{digest}", f"//{base}@sha256:{digest}", f"evil.example/{base}@sha256:{digest}",
        f"us-central1-docker.pkg.dev.evil.example/fixture-project/apps/web@sha256:{digest}",
        f"us-central1-docker.pkg.dev/fixture-project/web@sha256:{digest}",
        f"us-central1-docker.pkg.dev/fixture-project/apps/../web@sha256:{digest}",
        f"us-central1-docker.pkg.dev/fixture-project/apps/Web@sha256:{digest}",
        f"{base}@sha256:{digest} ", f" {base}@sha256:{digest}", f"{base}@sha256:{digest}\n{base}@sha256:{digest}",
        f"{base}@sha256:{digest}@sha256:{digest}", f"{base}?x=1@sha256:{digest}", f"--image={base}@sha256:{digest}"],
    "image is empty": [""],
}
for msg, images in refused.items():
    for image in images:
        try:
            g.check_image(image)
        except g.Failed as exc:
            if msg not in str(exc):
                errs.append(f"{image!r} refused with: {exc}")
        else:
            errs.append(f"took {image!r}")

# A service is sent back as it was read, but for one image, the fields
# Cloud Run sets and a fixed revision name.
cfg = g.settings({"provider": "projects/123456789012/locations/global/workloadIdentityPools/github/providers/ci-helpers",
                  "account": "noreply-deployer@fixture-project.iam.gserviceaccount.com", "project": "fixture-project",
                  "region": "us-central1", "service": "web", "image": good[0], "container": "", "audience": "",
                  "create": "false", "wait": "30"})
if cfg["audience"] != "https://iam.googleapis.com/" + cfg["provider"]:
    errs.append(f"the default audience is {cfg['audience']}")
service = {"name": "projects/1234/locations/us-central1/services/web", "etag": '"e1"', "labels": {"team": "x"},
           "ingress": "INGRESS_TRAFFIC_ALL", "traffic": [{"type": g.LATEST, "percent": 100}],
           "template": {"revision": "web-fixed", "serviceAccount": "noreply-runtime@fixture-project.iam.gserviceaccount.com",
                        "scaling": {"maxInstanceCount": 3},
                        "containers": [{"image": "old", "env": [{"name": "A", "value": "1"}], "ports": [{"containerPort": 8080}]}]},
           "futureField": {"kept": True}}
service.update({key: "set by Cloud Run" for key in g.OUTPUT_ONLY})
before = copy.deepcopy(service)
body = g.changed(service, cfg)
want = copy.deepcopy({k: v for k, v in before.items() if k not in g.OUTPUT_ONLY})
want["name"] = cfg["name"]
del want["template"]["revision"]
want["template"]["containers"][0]["image"] = good[0]
if body != want:
    errs.append(f"changed() made {json.dumps(body, sort_keys=True)}")
if service != before:
    errs.append("changed() wrote to the service it was given")
two = {"etag": "\"e2\"", "template": {"containers": [{"name": "app", "image": "x"}, {"name": "proxy", "image": "y"}]}}
try:
    g.changed(two, cfg)
except g.Failed as exc:
    if "has 2 containers (app, proxy)" not in str(exc):
        errs.append(f"two containers: {exc}")
else:
    errs.append("changed() chose a container of two")
picked = g.changed(two, dict(cfg, container="proxy"))["template"]["containers"]
if [c["image"] for c in picked] != ["x", good[0]]:
    errs.append(f"container=proxy changed {picked}")
for hostile in ({}, {"template": {}}, {"template": {"containers": []}}, {"template": {"containers": ["x"]}}, {"template": []}):
    try:
        g.changed(hostile, cfg)
    except g.Failed:
        pass
    else:
        errs.append(f"changed() took {hostile}")

# What is reported from the service after the change: a run.app URL or
# none, and a revision name or a failure.
rev = "projects/fixture-project/locations/us-central1/services/web/revisions/web-00002-abc"
after = {"template": {"containers": [{"image": good[0]}]}, "latestReadyRevision": rev, "latestCreatedRevision": rev}
for uri, kept in (("https://web-abcdefghij-uc.a.run.app", True), ("https://web-123456789012.us-central1.run.app", True),
                  ("https://evil.example/", False), ("https://web.run.app.evil.example", False),
                  ("http://web-abcdefghij-uc.a.run.app", False), ("https://web.run.app/$(id)", False),
                  ("https://web.run.app\nurl=https://evil.example", False), ("javascript:alert(1)//.run.app", False),
                  (None, False), (7, False)):
    got = g.result(dict(after, uri=uri), cfg, 0)
    if got != (uri if kept else "", "web-00002-abc"):
        errs.append(f"result() with the uri {uri!r}: {got}")
for label, broken in (("another image", dict(after, template={"containers": [{"image": "old"}]})),
                      ("no container", dict(after, template={"containers": []})),
                      ("a revision that is not ready", dict(after, latestReadyRevision=rev.replace("00002", "00001"))),
                      ("no ready revision", dict(after, latestReadyRevision="", latestCreatedRevision="")),
                      ("a revision name that is not one", dict(after, latestReadyRevision="Web 9;id", latestCreatedRevision="Web 9;id"))):
    try:
        g.result(broken, cfg, 0)
    except g.Failed:
        pass
    else:
        errs.append(f"result() took a service with {label}")

# The one thing taken from an answer and put in an address.
for name in ("projects/fixture-project/locations/us-central1/operations/abc-123_X",
             "projects/123456789012/locations/us-central1/operations/0f3c"):
    if g.operation_of({"name": name}, cfg, "x") != name or g.operation_of({"name": name, "done": True}, cfg, "x") is not None:
        errs.append(f"operation_of on {name}")
for name in ("projects/fixture-project/locations/europe-west1/operations/abc", "operations/abc",
             "projects/fixture-project/locations/us-central1/operations/../services/web",
             "projects/fixture-project/locations/us-central1/operations/abc?x=1",
             "projects/fixture-project/locations/us-central1/operations/abc/../../x",
             "https://evil.example/v2/projects/p/locations/us-central1/operations/abc",
             "projects/fixture-project/locations/us-central1/operations/abc\n", "", None, 7):
    try:
        g.operation_of({"name": name}, cfg, "x")
    except g.Failed:
        pass
    else:
        errs.append(f"operation_of took {name!r}")
if g.message(b'{"error": {"code": 403, "message": "no", "status": "PERMISSION_DENIED"}}') != ": PERMISSION_DENIED - no" \
        or g.message(b'{"error": "invalid_grant", "error_description": "bad"}') != ": invalid_grant - bad" \
        or g.message(b"<html>") != "" or g.message(b'[1]') != "" or g.message(b'{"error": {"message": 5}}') != "":
    errs.append("message() on an error answer")
g.hidden.append("t0ken-value")
if "t0ken-value" in g.clean("Google said t0ken-value\x1b[31m") or "\x1b" in g.clean("a\x1bb"):
    errs.append("clean leaves a token or a control character")
print("\n".join(errs))
sys.exit(1 if errs else 0)
PY
then bad "the rules of gcp_run.py"; show rules
else echo "ok   gcp_run.py: an image is taken by digest from Artifact Registry only; a service goes back as it was read but for one image; an operation name is checked"; fi

# ------------------------------------------------------------------ the tools
rt="$work/rt"; mkdir -p "$rt" "$work/home"
real_path="$PATH"
provider="projects/123456789012/locations/global/workloadIdentityPools/github/providers/ci-helpers"
# No such project and no such accounts. The names start with noreply: a
# service account is named like an email address, and none of these is a
# mailbox.
account="noreply-deployer@fixture-project.iam.gserviceaccount.com"
project=fixture-project
region=us-central1
image="us-central1-docker.pkg.dev/fixture-project/apps/web@sha256:$digest"
old_image="us-central1-docker.pkg.dev/fixture-project/apps/web@sha256:$old_digest"
target="projects/$project/locations/$region/services/web"
# Made here so no token-like literal is in the file.
rtoken="rq_$(printf 'a%.0s' 1 2 3 4 5 6 7 8)$(printf 'b%.0s' 1 2 3 4 5 6 7 8)"

# The stand-in services, and a second set that must never hear a request:
# a redirect, a proxy and the caller's variables point there.
start_stub() {  # start_stub <name>
  : > "$work/$1.api"; echo '{}' > "$work/$1.conf"
  python3 "$root/tests/gcp_api_stub.py" "$work/$1.port" "$work/$1.api" "$work/$1.conf" "$work/$1.api.creds" &
  echo $! > "$work/$1.pid"
  for _ in $(seq 1 50); do [[ -s "$work/$1.port" ]] && break; sleep 0.1; done
  [[ -s "$work/$1.port" ]] || { echo "FAIL premise: the stand-in did not start" >&2; exit 1; }
}
start_stub stub; stub_pid="$(cat "$work/stub.pid")"
read -r oidc_port sts_port iam_port run_port dump_port < "$work/stub.port"
start_stub other; other_pid="$(cat "$work/other.pid")"
read -r other_port _ < "$work/other.port"
oidc_url="http://127.0.0.1:$oidc_port/token?api-version=2.0"
base="\"request_token\": \"$rtoken\", \"provider\": \"$provider\", \"account\": \"$account\", \"project\": \"$project\", \"region\": \"$region\""
# The service a deploy changes, with what a deploy must leave alone, and a
# second service beside it.
latest='{"type": "TRAFFIC_TARGET_ALLOCATION_TYPE_LATEST", "percent": 100}'
# web_json <traffic entry> [<a field and a comma>]
web_json() {
  printf '{%s"labels": {"team": "x"}, "ingress": "INGRESS_TRAFFIC_INTERNAL_ONLY", "traffic": [%s], ' "${2:-}" "$1"
  printf '"template": {"revision": "web-fixed", "serviceAccount": "noreply-runtime@fixture-project.iam.gserviceaccount.com", '
  printf '"scaling": {"maxInstanceCount": 3}, "containers": [{"image": "%s", "env": [{"name": "MODE", "value": "live"}], ' "$old_image"
  printf '"ports": [{"containerPort": 8080}]}]}}'
}
web="$(web_json "$latest")"
beside="{\"template\": {\"containers\": [{\"image\": \"$old_image\"}]}}"
services="\"services\": {\"web\": $web, \"beside\": $beside}"
nonce=0
conf() { nonce=$((nonce + 1)); printf '{%s, "nonce": %s%s}\n' "$base" "$nonce" "${1:+, $1}" > "$work/stub.conf"; }

# The scripts with the one change: the three Google addresses.
lib="$work/lib"; mkdir "$lib"
cp "$script" "$lib/"
sed -e "s#^STS_ORIGIN = \"https://sts.googleapis.com\"\$#STS_ORIGIN = \"http://127.0.0.1:$sts_port\"#" \
    -e "s#^IAM_ORIGIN = \"https://iamcredentials.googleapis.com\"\$#IAM_ORIGIN = \"http://127.0.0.1:$iam_port\"#" \
    -e "s#^RUN_ORIGIN = \"https://run.googleapis.com\"\$#RUN_ORIGIN = \"http://127.0.0.1:$run_port\"#" \
    "$root/scripts/gcp_run.py" > "$lib/gcp_run.py"
if [[ "$(diff "$root/scripts/gcp_run.py" "$lib/gcp_run.py" | grep -c '^[<>]')" != 6 ]]; then
  echo "FAIL premise: the test's copy of gcp_run.py differs from the script by more than the three addresses" >&2; exit 1
fi

# api <query>: what the stand-in heard since the last run.
api() {
  python3 - "$work/stub.api" "$@" <<'PY'
import json, os, sys, urllib.parse
log = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
q = sys.argv[2]
if q == "count":
    print(sum(1 for e in log if e["kind"] == sys.argv[3]))
elif q == "kinds":
    print(" ".join(e["kind"] for e in log))
elif q == "agents":
    print(" ".join(sorted(set(str(e["headers"].get("user-agent")) for e in log))))
elif q == "audience":
    print(urllib.parse.parse_qs(next(e["path"] for e in log if e["kind"] == "oidc").split("?", 1)[1])["audience"][0])
elif q == "body":
    print(json.dumps(json.loads(next(e["body"] for e in log if e["kind"] == sys.argv[3])), sort_keys=True))
elif q == "lifetime":
    print(json.loads(next(e["body"] for e in log if e["kind"] == "iam"))["lifetime"])
elif q == "leaks":
    # Each token in the one place it belongs, and nowhere else in a request.
    request_token = sys.argv[3]
    creds = json.load(open(sys.argv[1] + ".creds")) if os.path.exists(sys.argv[1] + ".creds") else {}
    home = {"oidc": request_token, "iam": creds.get("federated"), "run": creds.get("access")}
    found = []
    for e in log:
        h = dict(e["headers"])
        where, body = e["service"], e.get("body", "")
        if where in home and h.get("authorization", "").lower() in (f"bearer {home[where]}".lower(),):
            h.pop("authorization")
        if where == "sts" and creds.get("jwt"):
            body = body.replace(json.dumps(creds["jwt"]), '""', 1)
        rest = json.dumps([e["path"], h, body])
        for name, value in [("the request token", request_token)] + [(k, v) for k, v in creds.items()]:
            if value and (value in rest or urllib.parse.quote(value, safe="") in rest):
                found.append(f"{name} in a {e['kind']} request to {where}")
    print("; ".join(sorted(set(found))))
PY
}
state() { python3 -c 'import sys, urllib.request; print(urllib.request.urlopen(f"http://127.0.0.1:{sys.argv[1]}/").read().decode())' "$dump_port"; }
# held <service> <path>: a value of a service as the stand-in holds it; the
# path is keys and indexes divided by dots.
held() {
  python3 - "$(state)" "$1" "$2" <<'PY'
import json, sys
value = json.loads(sys.argv[1]).get(sys.argv[2])
for part in sys.argv[3].split("."):
    value = value[int(part)] if part.isdigit() else value[part]
print(value)
PY
}
# unchanged_but_image <before json> <service> <container index> <image>: empty when
# the service differs from what it was by that image and what Cloud Run sets.
unchanged_but_image() {
  python3 - "$1" "$(state)" "$2" "$3" "$4" <<'PY'
import json, sys
before, now, name, index, image = json.loads(sys.argv[1]), json.loads(sys.argv[2]), sys.argv[3], int(sys.argv[4]), sys.argv[5]
old, new = before[name], now[name]
old["template"].pop("revision", None)
old["template"]["containers"][index]["image"] = image
for key in ("etag", "generation", "latestReadyRevision", "latestCreatedRevision"):
    if old.get(key) == new.get(key):
        print(f"{key} is as it was")
    old.pop(key, None); new.pop(key, None)
if old != new:
    print(f"the service is {json.dumps(new, sort_keys=True)}; expected {json.dumps(old, sort_keys=True)}")
for other in before:
    if other != name and before[other] != now.get(other):
        print(f"the service {other} changed")
PY
}
# secrets_in <file ...>: a line when the request token, the OIDC token or a
# token Google handed out is in one of the files.
secrets_in() {
  python3 - "$work/stub.api.creds" "$rtoken" "$@" <<'PY'
import json, os, sys
values = {"the request token": sys.argv[2]}
if os.path.exists(sys.argv[1]):
    creds = json.load(open(sys.argv[1]))
    values.update({"the OIDC token": creds.get("jwt"), "the federated token": creds.get("federated"),
                   "the access token": creds.get("access")})
for path in sys.argv[3:]:
    text = open(path, errors="replace").read() if os.path.isfile(path) else ""
    for name, value in values.items():
        if value and value in text:
            print(f"{name} is in {os.path.basename(path)}")
PY
}

# run <case> <script> <mode> [NAME=value ...]: the script with nothing of
# this shell's environment. stdin holds a line.
echo "the runner's stdin" > "$work/stdin"
run() {
  local c="$1" s="$2" mode="$3"; shift 3
  : > "$work/$c.out"; : > "$work/$c.summary"; : > "$work/stub.api"; : > "$work/other.api"; rm -f "$work/stub.api.creds"
  rc=0
  ( cd "$work" && env -i PATH="$real_path" HOME="$work/home" RUNNER_TEMP="$rt" \
      GITHUB_OUTPUT="$work/$c.out" GITHUB_STEP_SUMMARY="$work/$c.summary" "$@" \
      /bin/bash "$s" "$mode" ) < "$work/stdin" > "$work/$c.log" 2>&1 || rc=$?
}
left_in_rt() { find "$rt" -mindepth 1 -maxdepth 1 -name 'gcp-deploy.*' -print -quit; }
refused() {  # refused <case> <label> <message>: exit 1, the message, and no request
  if [[ "$rc" != 1 ]] || ! grep -q -F -- "$3" "$work/$1.log"; then
    bad "$2: exit $rc; expected 1 and '$3'"; show "$1"
  elif [[ -s "$work/stub.api" ]]; then
    bad "$2: refused, but something was contacted first: $(api kinds)"
  elif [[ -n "$(left_in_rt)" ]]; then
    bad "$2: refused, and a private directory is left in RUNNER_TEMP"
  elif grep -q -F -- "$rtoken" "$work/$1.log" "$work/$1.out" "$work/$1.summary"; then
    bad "$2: refused, and the request token is in the output"
  elif [[ "$(out "$1" deployed)" == true ]]; then
    bad "$2: refused, and deployed=true was written"
  else
    echo "ok   refused: $2"
  fi
}
# failed <case> <label> <kinds> <message> [<second message>]: exit 1 after
# exactly those requests, with the message, deployed=false and no token shown.
failed() {
  if [[ "$rc" != 1 || "$(api kinds)" != "$3" || "$(out "$1" deployed)" != false || -n "$(out "$1" revision)" || -n "$(out "$1" url)" ]]; then
    bad "$2: exit $rc, deployed '$(out "$1" deployed)', requests: $(api kinds); expected 1, false and: $3"; show "$1"
  elif ! grep -q -F -- "$4" "$work/$1.log" || ! grep -q -F -- "${5:-$4}" "$work/$1.log"; then
    bad "$2: the log does not say: $4${5:+, and: $5}"; show "$1"
  elif [[ -n "$(secrets_in "$work/$1.log" "$work/$1.out" "$work/$1.summary")" || -n "$(left_in_rt)" || -s "$work/other.api" ]]; then
    bad "$2: a token is in the output, a private directory is left, or another address was contacted"; show "$1"
  else
    echo "ok   deploy: $2"
  fi
}

# ---------------------------------------------------------------------- plan
settings=(DEPLOY_WORKLOAD_IDENTITY_PROVIDER="$provider" DEPLOY_SERVICE_ACCOUNT="$account" DEPLOY_PROJECT="$project"
          DEPLOY_REGION="$region" DEPLOY_SERVICE=web DEPLOY_IMAGE="$image" DEPLOY_CONTAINER="" DEPLOY_AUDIENCE=""
          DEPLOY_CREATE=false DEPLOY_WAIT_SECONDS=60)
plan() {
  local c="$1"; shift
  run "$c" "$lib/gcp_deploy.sh" plan "${settings[@]}" \
    ACTIONS_ID_TOKEN_REQUEST_TOKEN="$rtoken" ACTIONS_ID_TOKEN_REQUEST_URL="$oidc_url" "$@"
}
conf "$services"
plan p1
if [[ "$rc" != 0 || "$(out p1 target)" != "$target" || "$(out p1 deployed)" != false || -n "$(out p1 url)" || -n "$(out p1 revision)" ]]; then
  bad "plan: exit $rc, target '$(out p1 target)', deployed '$(out p1 deployed)'"; show p1
elif [[ -s "$work/stub.api" ]]; then
  bad "plan contacted something: $(api kinds)"
elif ! grep -q "This step sent nothing" "$work/p1.summary" || ! grep -q -F "$target" "$work/p1.summary" \
     || grep -q -F -- "$rtoken" "$work/p1.log" "$work/p1.out" "$work/p1.summary"; then
  bad "plan wrote no summary, or printed the request token"; cat "$work/p1.summary"
elif [[ -n "$(left_in_rt)" ]]; then
  bad "plan left a directory in RUNNER_TEMP"
else
  echo "ok   plan: the settings are checked, the service is named, and nothing is contacted"
fi
plan p1b DEPLOY_CREATE= DEPLOY_WAIT_SECONDS=
if [[ "$rc" != 0 ]] || ! grep -qx "create: false" "$work/p1b.log" || ! grep -qx "wait_seconds: 900" "$work/p1b.log"; then bad "plan with create and wait_seconds unset: exit $rc"; show p1b
else echo "ok   plan: create defaults to false and wait_seconds to 900"; fi
# The script's own variable names, exported by the caller, and a sed first
# on PATH that records its environment.
own_env=()
while IFS= read -r own_name; do own_env+=("$own_name=caller-$own_name"); done < "$work/own-names"
[[ ${#own_env[@]} -ge 25 ]] || { echo "FAIL premise: gcp_deploy.sh has ${#own_env[@]} variables of its own; expected 25 or more" >&2; exit 1; }
mkdir "$work/sedbin"
# shellcheck disable=SC2016 # "$@" is the stand-in's
printf '#!/bin/sh\n/usr/bin/env > "%s"\nexec "%s" "$@"\n' "$work/sed.env" "$(command -v sed)" > "$work/sedbin/sed"
chmod +x "$work/sedbin/sed"
plan p1c PATH="$work/sedbin:$real_path" "${own_env[@]}"
reached="$(own_reached < "$work/sed.env" || echo '(no record) ')"
if [[ "$rc" != 0 || "$(out p1c target)" != "$target" ]]; then
  bad "plan with the script's own names exported by the caller: exit $rc, target '$(out p1c target)'"; show p1c
elif [[ -n "$reached" ]]; then
  bad "plan: the caller's export of the script's own ${reached}reached sed"
else
  echo "ok   plan: no variable name of the script that the caller exported reaches sed"
fi

each_refused() {  # <setting> <message> <value>...: plan refuses each value
  local name="$1" msg="$2" value; shift 2
  for value in "$@"; do
    plan px "$name=$value"
    if [[ "$rc" != 1 || -s "$work/stub.api" || "$(out px deployed)" == true || -n "$(out px target)" ]] || ! grep -q -F -- "$msg" "$work/px.log"; then
      bad "plan takes $name '$value': exit $rc; expected 1 and '$msg'"; show px
    fi
  done
  echo "ok   refused: $# value(s) of $name that are not one ($msg)"
}
plan p2 DEPLOY_WORKLOAD_IDENTITY_PROVIDER=; refused p2 "no workload_identity_provider" "workload_identity_provider is empty"
each_refused DEPLOY_WORKLOAD_IDENTITY_PROVIDER "workload_identity_provider is not the name of a provider" \
  "//iam.googleapis.com/$provider" "https://iam.googleapis.com/$provider" "${provider/123456789012/fixture-project}" \
  "${provider/global/us-central1}" "$provider/x" "${provider%/providers/*}" "github" "$provider"$'\n'"$provider" \
  "${provider/github/git hub}" "${provider/github/../x}" "$provider?x=1" "--help"
plan p3 DEPLOY_SERVICE_ACCOUNT=; refused p3 "no service_account" "service_account is empty"
each_refused DEPLOY_SERVICE_ACCOUNT "service_account is not the email of a service account" "deployer" "deployer@example.com" \
  "$account.evil.example" "${account/@fixture-project.iam/-compute@developer}" "${account/noreply/Noreply}" \
  "$account:generateIdToken" "$account/x" "../$account" "$account"$'\n'"$account" "${account/-/ }" "${account/@/@@}" \
  "112233445566778899001"
each_refused DEPLOY_PROJECT "project is not a project ID" "" "123456789012" "Fixture-Project" "short" "fixture_project" \
  "fixture-project/locations/x" "fixture-project-" "example.com:fixture" "fixture-project"$'\n'"x" "-"
each_refused DEPLOY_REGION "region is not a Cloud Run region" "" "us-central1-a" "US-CENTRAL1" "us_central1" "global" "us" \
  "us-central1/services/x" "us-central1.example.com" "us-central1 " "us-central1"$'\n'"x" "127.0.0.1" "-"
plan p4 DEPLOY_SERVICE=; refused p4 "no service" "service is empty"
each_refused DEPLOY_SERVICE "service is not a Cloud Run service name" "Web" "web_api" "1web" "web-" "-web" "web/revisions/x" \
  "$target" "https://web-abcdefghij-uc.a.run.app" "web?x=1" "web"$'\n'"x" "$(printf 'w%.0s' $(seq 1 50))" "web api" ".."
plan p5 DEPLOY_IMAGE=; refused p5 "no image" "image is empty"
each_refused DEPLOY_IMAGE "image is not named by digest" "${image%@*}:latest" "${image%@*}:v1.2.3" "${image%@*}" "nginx:1.27"
each_refused DEPLOY_IMAGE "image holds a tag or a port in front of its digest" "${image%@*}:v1.2.3@${image#*@}"
each_refused DEPLOY_IMAGE "image is not an image of Artifact Registry named by digest" "gcr.io/fixture-project/web@${image#*@}" \
  "docker.io/library/nginx@${image#*@}" "${image%?}" "${image}0" "$image"$'\n'"$image" "--$image"
each_refused DEPLOY_CONTAINER "container is not the name of a container" "App" "app_1" "-app" "app-" "a/b" "app"$'\n'"x" "app 1"
each_refused DEPLOY_AUDIENCE "audience is not one line" "two words" "a"$'\n'"b" "caf$(printf '\303\251')" "$(printf 'a%.0s' $(seq 1 513))"
each_refused DEPLOY_CREATE "create must be true or false" "yes" "1" "True"
each_refused DEPLOY_WAIT_SECONDS "wait_seconds must be a whole number" "0" "29" "3001" "-60" "1.5" "1e2" "60s" "all" "6 0" "+60" "99999"
ok=1
for value in 30 3000 900; do plan pw DEPLOY_WAIT_SECONDS="$value"; [[ "$rc" == 0 ]] || ok=0; done
plan pw DEPLOY_CONTAINER=app-1 DEPLOY_AUDIENCE="https://example.com/custom" DEPLOY_CREATE=true; [[ "$rc" == 0 ]] || ok=0
if [[ "$ok" != 1 ]]; then bad "plan must take wait_seconds 30, 900 and 3000, a container, an audience and create"; show pw
else echo "ok   plan: wait_seconds from 30 to 3000, a container name, an audience and create are taken"; fi

# -------------------------------------------------------------------- deploy
# deploy <case> [NAME=value ...]: every setting and the request token set,
# then the overrides. The names of Google's tools, the proxies and the
# lower-case names (the script's own variables) are the caller's: none may
# change what the process that deploys gets.
deploy_env=(ACTIONS_ID_TOKEN_REQUEST_TOKEN="$rtoken" ACTIONS_ID_TOKEN_REQUEST_URL="$oidc_url")
deploy() {
  local c="$1"; shift
  run "$c" "$lib/gcp_deploy.sh" deploy "${settings[@]}" "${deploy_env[@]}" \
    GOOGLE_APPLICATION_CREDENTIALS="$work/stdin" GOOGLE_GHA_CREDS_PATH="$work/stdin" GOOGLE_OAUTH_ACCESS_TOKEN=caller-access \
    CLOUDSDK_AUTH_ACCESS_TOKEN=caller-access CLOUDSDK_CORE_PROJECT=other-project GOOGLE_CLOUD_PROJECT=other-project \
    CLOUDSDK_API_ENDPOINT_OVERRIDES_RUN="http://127.0.0.1:$other_port/" GCE_METADATA_HOST="127.0.0.1:$other_port" \
    CLOUDSDK_CONFIG="$work/hostile-py" \
    HTTPS_PROXY="http://127.0.0.1:$other_port" https_proxy="http://127.0.0.1:$other_port" \
    HTTP_PROXY="http://127.0.0.1:$other_port" http_proxy="http://127.0.0.1:$other_port" ALL_PROXY="http://127.0.0.1:$other_port" \
    SSL_CERT_FILE=/dev/null PYTHONPATH="$work/hostile-py" PYTHONSTARTUP="$work/hostile-py/start.py" \
    'BASH_FUNC_probe%%=() { :; }' \
    oidc_token=env-token oidc_url="http://127.0.0.1:$other_port/token" api_script=/bin/false api_home=/usr py=/bin/false \
    provider=other account=other project=other-project region=other service=other image=other container=other \
    audience=other create=true wait_seconds=1 target=other here=/ "$@"
}
mkdir -p "$work/hostile-py"; echo 'open("'"$work"'/hostile-py.ran", "w").write("x")' > "$work/hostile-py/start.py"
cp "$work/hostile-py/start.py" "$work/hostile-py/sitecustomize.py"
conf "$services"
deploy d1 ACTIONS_ID_TOKEN_REQUEST_TOKEN=; refused d1 "no request token" "the job has no OIDC request token"
deploy d1b ACTIONS_ID_TOKEN_REQUEST_URL=; refused d1b "no address to ask for the OIDC token" "the job has no OIDC request token"
deploy d2 ACTIONS_ID_TOKEN_REQUEST_TOKEN=$'  \n'; refused d2 "a request token of white space" "the job has no OIDC request token"
deploy d3 ACTIONS_ID_TOKEN_REQUEST_TOKEN="first${rtoken}"$'\n'"second"; refused d3 "a request token of two lines" "holds white space, a control character"
deploy d3c ACTIONS_ID_TOKEN_REQUEST_TOKEN="tok$(printf '\303\251')n"; refused d3c "a request token that is not ASCII" "a character that is not ASCII"
deploy d4 DEPLOY_IMAGE="${image%@*}:latest"; refused d4 "an image named by a tag, in deploy too" "image is not named by digest"
deploy d5 ACTIONS_ID_TOKEN_REQUEST_TOKEN= ACTIONS_RUNTIME_TOKEN="$rtoken" GOOGLE_OAUTH_ACCESS_TOKEN="$rtoken"
refused d5 "a token under a name the runner does not use for it" "the job has no OIDC request token"
for origin in "http://192.0.2.1/token?x=1" "http://localhost:$oidc_port/token?x=1" "https://user:pw$(printf '\100')127.0.0.1/token" \
    "ftp://127.0.0.1/token" "127.0.0.1:$oidc_port/token" "https://127.0.0.1:port/token" "https://[127" \
    "https://127.0.0.1:0/token" "https://127.0.0.1:65536/token"; do
  deploy d5b ACTIONS_ID_TOKEN_REQUEST_URL="$origin"
  if [[ "$rc" != 1 || -s "$work/stub.api" || -s "$work/other.api" ]] || ! grep -q "an address is not https://<host>" "$work/d5b.log"; then
    bad "the request token would go to $origin: exit $rc"; show d5b
  fi
done
echo "ok   refused: an address for the OIDC token that is not https, or plain http anywhere but 127.0.0.1, holds a login or a port outside 1-65535"
# gcp_run.Origin by itself: the shell refuses a non-ASCII address first.
for origin in "https://$(printf '\357\275\205')xample.com/token" "https://127.0.0.1:0/token" "https://127.0.0.1:65536/token"; do
  rc=0; env -i /usr/bin/python3 -I -c 'import sys; sys.path.insert(0, sys.argv[1]); import gcp_run as m
try:
    m.Origin(sys.argv[2])
except m.Failed as exc:
    print(exc); sys.exit(1)' "$lib" "$origin" > "$work/o1.log" 2>&1 || rc=$?
  if [[ "$rc" != 1 ]] || ! grep -q "an address is not https://<host>" "$work/o1.log"; then bad "gcp_run.Origin takes $origin: exit $rc"; show o1; fi
done
echo "ok   gcp_run.Origin: a host that is not ASCII, or a port outside 1-65535, is refused"
if [[ "$(held web template.containers.0.image)" != "$old_image" ]]; then bad "a refused deploy changed the service"; fi

conf "$services, \"pending\": 1"
before="$(state)"
deploy d6 ACTIONS_ID_TOKEN_REQUEST_TOKEN="$rtoken"$'\r\n'
if [[ "$rc" != 0 || "$(out d6 deployed)" != true || "$(out d6 target)" != "$target" || "$(out d6 url)" != "https://web-abcdefghij-uc.a.run.app" \
      || ! "$(out d6 revision)" =~ ^web-[0-9]{5}-abc$ ]]; then
  bad "deploy to the stand-in: exit $rc, deployed '$(out d6 deployed)', url '$(out d6 url)', revision '$(out d6 revision)'"; show d6
elif [[ -n "$(unchanged_but_image "$before" web 0 "$image")" ]]; then
  bad "the service after the deploy: $(unchanged_but_image "$before" web 0 "$image")"
elif [[ "$(held web latestReadyRevision)" != */"$(out d6 revision)" ]]; then
  bad "the revision reported is not the one that is ready"
elif [[ "$(api kinds)" != "oidc sts iam get patch operation operation get" ]]; then
  bad "the requests were: $(api kinds)"
elif [[ "$(api audience)" != "https://iam.googleapis.com/$provider" ]]; then
  bad "the OIDC token was asked for the audience: $(api audience)"
elif [[ "$(api lifetime)" != "360s" ]]; then
  bad "the access token was asked for $(api lifetime); expected wait_seconds and 300 more"
elif [[ -n "$(api leaks "$rtoken")" ]]; then
  bad "a token went where it does not belong: $(api leaks "$rtoken")"
elif [[ "$(api agents)" != "ci-helpers-gcp-deploy" ]]; then
  bad "the requests name the client as: $(api agents)"
elif [[ -s "$work/other.api" || -e "$work/hostile-py.ran" ]]; then
  bad "a proxy or an address of the caller's environment was used, or a Python start file of the caller's ran"
elif [[ -n "$(secrets_in "$work/d6.log" "$work/d6.out" "$work/d6.summary")" ]] || grep -q -e caller-access "$work/d6.log"; then
  bad "a token is in the output: $(secrets_in "$work/d6.log" "$work/d6.out" "$work/d6.summary")"
elif [[ -n "$(left_in_rt)" ]]; then
  bad "deploy left its private directory in RUNNER_TEMP"
elif ! grep -q -F "Deployed \`$image\` to \`$target\` as revision \`$(out d6 revision)\`. URL: https://web-abcdefghij-uc.a.run.app" "$work/d6.summary"; then
  bad "deploy wrote no summary"; cat "$work/d6.summary"
elif grep -q "::warning::" "$work/d6.log"; then
  bad "a deploy to a service whose traffic follows the latest revision warned"; show d6
else
  echo "ok   deploy: the service keeps every field but the image, written with the etag that was read; each token to its one service; the operation is read until done"
fi

# The same image again: the write is sent, Cloud Run makes no revision.
deploy d6b
if [[ "$rc" != 0 || "$(out d6b deployed)" != true || "$(out d6b revision)" != "$(out d6 revision)" || "$(api kinds)" != "oidc sts iam get patch operation operation get" ]]; then
  bad "a deploy of the image the service runs: exit $rc, revision '$(out d6b revision)' after '$(out d6 revision)', requests: $(api kinds)"; show d6b
else echo "ok   deploy: the image the service already runs is written again, and the revision that is ready is reported"; fi

# A provider that lists its own audience.
conf "$services, \"allowed_audience\": \"https://example.com/custom\""
deploy d7 DEPLOY_AUDIENCE="https://example.com/custom"
if [[ "$rc" != 0 || "$(api audience)" != "https://example.com/custom" || "$(out d7 deployed)" != true ]]; then
  bad "deploy with an audience: exit $rc, asked for '$(api audience)'"; show d7
else echo "ok   deploy: audience is the audience the OIDC token is asked for"; fi
deploy d7b
failed d7b "an OIDC token the provider does not take fails at the token exchange" "oidc sts" \
  "invalid_grant - The audience in ID Token does not match the expected audience." "whose audience and attribute condition"
conf "$services"
deploy d7c DEPLOY_WORKLOAD_IDENTITY_PROVIDER="${provider/ci-helpers/another}"
failed d7c "a provider that is not there fails at the token exchange" "oidc sts" "exchanging the OIDC token: Google answered 400: invalid_target"
deploy d7d DEPLOY_SERVICE_ACCOUNT="${account/deployer/another}"
failed d7d "a service account the repository may not act as" "oidc sts iam" "Google answered 403: PERMISSION_DENIED" \
  "roles/iam.workloadIdentityUser on ${account/deployer/another}"
deploy d7e DEPLOY_PROJECT=another-project
failed d7e "a project the service account does not reach" "oidc sts iam get" "Cloud Run answered 403: PERMISSION_DENIED" "roles/run.developer"
conf "$services, \"fail\": {\"oidc\": [401, 9]}"
deploy d7f
failed d7f "a request token GitHub refuses fails after one request" "oidc" "asking GitHub for the OIDC token: answered 401"

# Containers.
two="{\"template\": {\"containers\": [{\"name\": \"app\", \"image\": \"$old_image\"}, {\"name\": \"proxy\", \"image\": \"$old_image\"}]}}"
conf "\"services\": {\"web\": $two, \"beside\": $beside}"
before="$(state)"
deploy d8
failed d8 "a service with two containers and no container named changes nothing" "oidc sts iam get" \
  "the service has 2 containers (app, proxy)" "The service was not changed"
deploy d8b DEPLOY_CONTAINER=sidecar
failed d8b "a container the service does not have changes nothing" "oidc sts iam get" "the service has no container named 'sidecar'. It has: app, proxy"
if [[ "$(state)" != "$before" ]]; then bad "a refused container changed the service"; fi
deploy d8c DEPLOY_CONTAINER=proxy
if [[ "$rc" != 0 || -n "$(unchanged_but_image "$before" web 1 "$image")" ]]; then
  bad "deploy with container=proxy: exit $rc: $(unchanged_but_image "$before" web 1 "$image")"; show d8c
else echo "ok   deploy: container names the one container that gets the image; the other keeps its own"; fi

# A service that is not there.
conf "\"services\": {\"beside\": $beside}"
before="$(state)"
deploy d9
failed d9 "a service that is not there is an error without create" "oidc sts iam get" "there is no service 'web' in projects/$project/locations/$region" \
  "The service was not changed"
if [[ "$(state)" != "$before" ]]; then bad "a deploy to a service that is not there made one, without create"; fi
deploy d9b DEPLOY_CREATE=true DEPLOY_CONTAINER=app
if [[ "$rc" != 0 || "$(out d9b deployed)" != true || "$(api kinds)" != "oidc sts iam get create operation get" ]]; then
  bad "deploy with create: exit $rc, requests: $(api kinds)"; show d9b
elif [[ "$(api body create)" != "{\"template\": {\"containers\": [{\"image\": \"$image\", \"name\": \"app\"}]}}" ]]; then
  bad "the service was created as: $(api body create)"
elif [[ "$(held beside template.containers.0.image)" != "$old_image" ]]; then
  bad "creating a service changed the one beside it"
else echo "ok   deploy: with create a missing service is made of one container with the image and nothing else"; fi
deploy d9c DEPLOY_CREATE=true
if [[ "$rc" != 0 || "$(api kinds)" != "oidc sts iam get patch operation get" ]]; then bad "create on a service that is there: exit $rc, requests: $(api kinds)"; show d9c
else echo "ok   deploy: create changes a service that is there the way a deploy without it does"; fi

# A write that loses a race, and rollouts that do not end well.
conf "$services, \"race\": true"
deploy d10
failed d10 "a service that changed between the read and the write is not overwritten" "oidc sts iam get patch" \
  "Cloud Run answered 409: ABORTED" "The service was not changed"
if [[ "$(held web template.containers.0.image)" != "$old_image" ]]; then bad "a write with an old etag changed the service"; fi
conf "$services, \"gone\": true"
deploy d10b
failed d10b "a service deleted between the read and the write is not made again" "oidc sts iam get patch" \
  "The service was there a moment ago" "The service was not changed"
conf "$services, \"op_error\": \"Revision is not ready: the container failed to start\""
deploy d11
failed d11 "an operation that ends with an error fails the step" "oidc sts iam get patch operation" \
  "Cloud Run did not roll the revision out: Revision is not ready: the container failed to start" "after Cloud Run took the change"
conf "$services, \"not_ready\": true"
deploy d11b
failed d11b "a newest revision that is not ready fails the step" "oidc sts iam get patch operation get" \
  "the newest revision is not ready" "after Cloud Run took the change"
for name in "projects/$project/locations/europe-west1/operations/op-1" "projects/$project/locations/$region/operations/../services/beside" \
    "http://127.0.0.1:$other_port/v2/projects/$project/locations/$region/operations/op-1"; do
  conf "$services, \"operation\": \"$name\""
  deploy d11c
  failed d11c "an operation name that is not one of the region is not read ($name)" "oidc sts iam get patch" \
    "the answer names no operation of $region" "after Cloud Run took the change"
done
# Traffic that names revisions: the deploy passes and says so.
pinned="$(web_json '{"type": "TRAFFIC_TARGET_ALLOCATION_TYPE_REVISION", "revision": "web-00001-abc", "percent": 100}')"
conf "\"services\": {\"web\": $pinned}"
deploy d12
if [[ "$rc" != 0 || "$(out d12 deployed)" != true ]] || ! grep -q "::warning::The revision $(out d12 revision) is ready and gets no traffic" "$work/d12.log" \
   || [[ "$(held web traffic.0.revision)" != web-00001-abc ]]; then
  bad "deploy to a service whose traffic names a revision: exit $rc"; show d12
else echo "ok   deploy: traffic that names revisions is left as it is, and the step warns that the new revision gets none"; fi
# A URL in the answer that is not a run.app address is not reported.
# shellcheck disable=SC2016 # the text is the stand-in's answer, not a command of this script
conf "\"services\": {\"web\": $(web_json "$latest" '"uri": "https://evil.example/$(id)", ')}"
deploy d12b
if [[ "$rc" != 0 || "$(out d12b deployed)" != true || -n "$(out d12b url)" ]] || grep -q "evil.example" "$work/d12b.out" "$work/d12b.summary"; then
  bad "a URL that is not a run.app address: exit $rc, url '$(out d12b url)'"; show d12b
else echo "ok   deploy: a URL in the answer that is not a run.app address is not written to an output"; fi

# Redirects, errors that pass, errors that stay.
for kind in oidc sts iam get patch; do
  conf "$services, \"redirect\": {\"$kind\": \"http://127.0.0.1:$other_port/elsewhere\"}"
  deploy d13
  if [[ "$rc" != 1 || -s "$work/other.api" || "$(out d13 deployed)" != false ]] || ! grep -q "answered a redirect (307)" "$work/d13.log" \
     || [[ "$(api kinds)" != *"$kind" || -n "$(secrets_in "$work/d13.log")" ]]; then
    bad "a redirect of the $kind request: exit $rc, requests: $(api kinds)"; show d13
  fi
done
echo "ok   deploy: a redirect from GitHub, the token exchange, the IAM Credentials API or Cloud Run is not followed, and no token goes there"
conf "$services, \"fail\": {\"sts\": [503, 1], \"iam\": [500, 1], \"get\": [503, 2], \"patch\": [429, 1], \"operation\": [502, 1]}"
deploy d14
if [[ "$rc" != 0 || "$(out d14 deployed)" != true || "$(api kinds)" != "oidc sts sts iam iam get get get patch patch operation operation get" ]]; then
  bad "a 5xx or a 429 that passes: exit $rc, requests: $(api kinds)"; show d14
else echo "ok   deploy: a 5xx and a 429 are tried again, and the deploy goes on"; fi
conf "$services, \"fail\": {\"get\": [503, 9]}"
deploy d14b
failed d14b "a 5xx that stays fails after four tries" "oidc sts iam get get get get" "reading the service: answered 503" "The service was not changed"
conf "$services, \"fail\": {\"patch\": [403, 1]}, \"echo\": true"
deploy d14c
failed d14c "a write Cloud Run refuses names the roles, and a token in its message is blanked" "oidc sts iam get patch" \
  "Cloud Run answered 403: STAND_IN - *** is the token of this request" "roles/iam.serviceAccountUser"
# A read answered with JSON nested 100000 deep is not JSON: a clean failure.
conf "$services, \"deep\": {\"oidc\": 200}"; deploy d14g
failed d14g "an OIDC token answered with JSON nested 100000 deep fails cleanly" "oidc" "the answer holds no token"
conf "$services, \"deep\": {\"get\": 200}"; deploy d14h
failed d14h "a read of the service answered with JSON nested 100000 deep fails cleanly" "oidc sts iam get" "::error::"
if grep -q -E 'Traceback|stopped on' "$work/d14g.log" "$work/d14h.log"; then bad "a read answered with JSON nested 100000 deep: a traceback"; fi
conf "$services, \"fail\": {\"patch\": [400, 1]}"
deploy d14d
failed d14d "a write Cloud Run finds invalid fails with its message" "oidc sts iam get patch" "changing the service: Cloud Run answered 400: STAND_IN" \
  "The service was not changed"
# A write that gets a 5xx, no answer, a redirect or a 2xx that is not the
# answer of a change may have been taken: it is not sent again, and the step
# does not say the service was not changed. The stand-in takes the write it
# drops the answer of.
for kind in patch create; do
  for how in "a 503:\"fail\": {\"$kind\": [503, 1]}" "no answer:\"drop\": {\"$kind\": 1}" "a 202:\"fail\": {\"$kind\": [202, 1]}" \
             "a 503 nested 100000 deep:\"deep\": {\"$kind\": 503}" "a 200 nested 100000 deep:\"deep\": {\"$kind\": 200}" \
             "a redirect:\"redirect\": {\"$kind\": \"http://127.0.0.1:$other_port/elsewhere\"}"; do
    if [[ "$kind" == patch ]]; then conf "$services, ${how#*:}"; deploy d14e
    else conf "\"services\": {}, ${how#*:}"; deploy d14e DEPLOY_CREATE=true; fi
    failed d14e "a $kind that gets ${how%%:*} is not sent again" "oidc sts iam get $kind" "may have taken it" "may have been taken"
    if grep -q -E 'Traceback|stopped on' "$work/d14e.log"; then
      bad "a $kind that gets ${how%%:*}: a traceback"; show d14e
    elif grep -q "The service was not changed" "$work/d14e.log"; then
      bad "a $kind that gets ${how%%:*}: the step says the service was not changed"; show d14e
    elif [[ "$how" == "no answer:"* && "$(held web template.containers.0.image)" != "$image" ]]; then
      bad "premise: the stand-in did not take the $kind it dropped the answer of"
    fi
  done
done
conf "$services, \"no_etag\": true"
deploy d14f
failed d14f "a service read without an etag is not written" "oidc sts iam get" "the answer holds no etag" "The service was not changed"
# A 200 to a write that is not a JSON object, or is too long to read, is no
# clear answer either. To a read each is a failure.
if ! python3 -I -B - "$root/scripts" > "$work/long.log" 2>&1 <<'PY'
import http.server, sys, threading, time
sys.path.insert(0, sys.argv[1])
import gcp_run as g

class Long(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def answer(self):
        self.rfile.read(int(self.headers.get("content-length") or 0))
        self.send_response(200)
        self.send_header("content-length", "64")
        self.end_headers()
        self.wfile.write(b"x" * 64)
    do_GET = do_PATCH = answer

server = http.server.HTTPServer(("127.0.0.1", 0), Long)
threading.Thread(target=server.serve_forever, daemon=True).start()
g.RUN_ORIGIN = f"http://127.0.0.1:{server.server_address[1]}"
errs = []
for limit, label in ((g.LIMIT, "a 200 that is not JSON"), (10, "an answer that is too long")):
    g.LIMIT = limit
    run = g.Run({"account": "x"}, {"until": time.monotonic() + 60, "life": 3600, "token": "t"})
    try:
        run.call("w", "PATCH", "/v2/x", body={})
        errs.append(f"{label} to a write was taken")
    except g.Unsure as exc:
        if "may have taken it" not in str(exc):
            errs.append(f"the message of {label} to a write: {exc}")
    except g.Failed as exc:
        errs.append(f"{label} to a write is not Unsure: {exc}")
    try:
        run.call("r", "GET", "/v2/x")
        errs.append(f"{label} to a read was taken")
    except g.Unsure:
        errs.append(f"{label} to a read is Unsure")
    except g.Failed:
        pass
    run.close()
print("\n".join(errs))
sys.exit(1 if errs else 0)
PY
then bad "gcp_run.py on a 200 that is not the answer of a change"; show long
else echo "ok   gcp_run.py: a 200 to a write that is not JSON or is too long to read is no clear answer; to a read it is a failure"; fi
run u1 "$script" publish
if [[ "$rc" != 2 ]]; then bad "an unknown mode: exit $rc; expected 2"; else echo "ok   an unknown mode is a usage error"; fi
run u2 "$script" stage
if [[ "$rc" != 2 ]]; then bad "the mode stage: exit $rc; expected 2: there is nothing to pack"; fi

# The process with the token: the real script, with a recorder in the place
# of gcp_run.py for the deploy. It shows what the script hands that process.
rec="$work/rec"; mkdir "$rec"
cp "$script" "$rec/"
cat > "$rec/gcp_run.py" <<PY
import json, os, runpy, stat, sys
if sys.argv[1] != "deploy":
    sys.argv[0] = "$root/scripts/gcp_run.py"
    runpy.run_path(sys.argv[0], run_name="__main__")
    raise SystemExit(0)
json.dump({"argv": sys.argv[1:], "env": dict(os.environ), "cwd": os.getcwd(), "stdin": sys.stdin.read(),
           "path": os.listdir(os.environ["PATH"]), "flags": [sys.flags.isolated, sys.flags.ignore_environment],
           "mode": oct(stat.S_IMODE(os.stat(os.path.dirname(os.environ["HOME"])).st_mode))},
          open("$work/rec.json", "w"))
print("sent=true"); print("url=https://web-rec.a.run.app"); print("revision=web-00009-rec"); print("state=done")
PY
run d20 "$rec/gcp_deploy.sh" deploy "${settings[@]}" DEPLOY_CONTAINER=app DEPLOY_CREATE=true DEPLOY_AUDIENCE=aud \
  "${deploy_env[@]}" GOOGLE_APPLICATION_CREDENTIALS=/etc/hostname CLOUDSDK_API_ENDPOINT_OVERRIDES_RUN=http://192.0.2.1/ \
  NODE_OPTIONS=--inspect DEPLOY_OTHER=1 'BASH_FUNC_probe%%=() { :; }' oidc_token=env-token oidc_url=http://192.0.2.1 \
  api_script=/bin/false api_home=/usr py=/bin/false project=other region=other service=other image=other here=/
if [[ "$rc" != 0 || "$(out d20 revision)" != web-00009-rec || "$(out d20 url)" != "https://web-rec.a.run.app" || "$(out d20 deployed)" != true ]]; then
  bad "deploy with the recorder: exit $rc"; show d20
elif ! python3 - "$work/rec.json" "$rtoken" "$oidc_url" "$rt" "$provider" "$account" "$project" "$region" "$image" > "$work/rec.log" 2>&1 <<'PY'
import json, re, sys
r = json.load(open(sys.argv[1]))
token, url, rt, provider, account, project, region, image = sys.argv[2:]
errs = []
want = ["deploy", f"provider={provider}", f"account={account}", f"project={project}", f"region={region}", "service=web",
        f"image={image}", "container=app", "audience=aud", "create=true", "wait=60"]
if r["argv"] != want:
    errs.append(f"arguments: {r['argv']}")
if sorted(r["env"]) != ["ACTIONS_ID_TOKEN_REQUEST_TOKEN", "ACTIONS_ID_TOKEN_REQUEST_URL", "HOME", "LANG", "PATH", "TMPDIR"]:
    errs.append(f"environment: {sorted(r['env'])}")
if r["env"].get("ACTIONS_ID_TOKEN_REQUEST_TOKEN") != token or r["env"].get("ACTIONS_ID_TOKEN_REQUEST_URL") != url:
    errs.append("the request token or its address is not the runner's")
home = r["env"].get("HOME", "")
if not re.fullmatch(re.escape(rt) + r"/gcp-deploy\.[A-Za-z0-9]+/home", home) or r["mode"] != "0o700":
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
  echo "ok   deploy: one process gets the request token, the settings, an emptied environment, an empty PATH and a private HOME"
fi
# A process that prints its result and then fails, ends without saying
# done, or reports a URL or a revision that is not one.
sed -i.bak 's/print("state=done")/sys.exit(1)/' "$rec/gcp_run.py"; rm "$rec/gcp_run.py.bak"
run d21 "$rec/gcp_deploy.sh" deploy "${settings[@]}" "${deploy_env[@]}"
if [[ "$rc" != 1 || "$(out d21 deployed)" != false || -n "$(out d21 url)" || -n "$(out d21 revision)" ]] || ! grep -q "after Cloud Run took the change" "$work/d21.log"; then
  bad "a deploy process that fails after its result: exit $rc, deployed '$(out d21 deployed)', url '$(out d21 url)'"; show d21
else echo "ok   deploy: a process that fails is not reported as a deploy, whatever it printed"; fi
sed -i.bak 's/sys.exit(1)/pass/' "$rec/gcp_run.py"; rm "$rec/gcp_run.py.bak"
run d22 "$rec/gcp_deploy.sh" deploy "${settings[@]}" "${deploy_env[@]}"
if [[ "$rc" != 1 || "$(out d22 deployed)" != false ]]; then bad "a deploy process that ends without state=done: exit $rc, deployed '$(out d22 deployed)'"; show d22
else echo "ok   deploy: a process that exits 0 without state=done is not reported as a deploy"; fi
sed -i.bak -e 's/; pass$/; print("state=done")/' -e 's#url=https://web-rec.a.run.app#url=https://evil.example/x\\nurl=javascript:x#' \
  "$rec/gcp_run.py"; rm "$rec/gcp_run.py.bak"
run d23 "$rec/gcp_deploy.sh" deploy "${settings[@]}" "${deploy_env[@]}"
if [[ "$rc" != 0 || "$(out d23 deployed)" != true || -n "$(out d23 url)" || "$(out d23 revision)" != web-00009-rec ]] || grep -q -e evil.example -e javascript "$work/d23.out" "$work/d23.summary"; then
  bad "a deploy process that reports a URL that is not one: exit $rc, url '$(out d23 url)', revision '$(out d23 revision)'"; show d23
else echo "ok   deploy: a URL that is not a run.app address is written to no output and no summary"; fi
sed -i.bak -e 's/revision=web-00009-rec/revision=web-00009-rec\\nrevision=Web 9;id/' "$rec/gcp_run.py"; rm "$rec/gcp_run.py.bak"
run d24 "$rec/gcp_deploy.sh" deploy "${settings[@]}" "${deploy_env[@]}"
if [[ "$rc" != 1 || "$(out d24 deployed)" != false || -n "$(out d24 url)" || -n "$(out d24 revision)" ]]; then
  bad "a deploy process that reports a revision that is not one: exit $rc, url '$(out d24 url)', revision '$(out d24 revision)'"; show d24
else echo "ok   deploy: a revision that is not one is written to no output, and a deploy with no revision is not one"; fi

# gcp_run.py by itself.
args=("provider=$provider" "account=$account" "project=$project" "region=$region" "service=web" "image=$image" "container=" "audience=" "create=false" "wait=30")
conf "$services"
: > "$work/stub.api"
rc=0; env -i /usr/bin/python3 -I "$lib/gcp_run.py" deploy "${args[@]}" > "$work/a5.log" 2>&1 || rc=$?
if [[ "$rc" != 1 || -s "$work/stub.api" ]] || ! grep -q "the job has no OIDC request token" "$work/a5.log"; then bad "gcp_run.py with no request token: exit $rc"; show a5
else echo "ok   gcp_run.py: no request token, no request"; fi
# A tag, without the script's check before it.
rc=0; env -i ACTIONS_ID_TOKEN_REQUEST_TOKEN="$rtoken" ACTIONS_ID_TOKEN_REQUEST_URL="$oidc_url" /usr/bin/python3 -I "$lib/gcp_run.py" deploy "${args[@]:0:5}" "image=${image%@*}:latest" "${args[@]:6}" > "$work/a6.log" 2>&1 || rc=$?
if [[ "$rc" != 1 || -s "$work/stub.api" ]] || ! grep -q "image is not named by digest" "$work/a6.log"; then
  bad "gcp_run.py with an image named by a tag: exit $rc, requests: $(api kinds)"; show a6
else echo "ok   gcp_run.py: an image named by a tag is refused before any request, without the script's check before it"; fi
# A rollout longer than wait: the step stops watching and says the change was sent.
conf "$services, \"pending\": 99"
: > "$work/stub.api"
rc=0; env -i ACTIONS_ID_TOKEN_REQUEST_TOKEN="$rtoken" ACTIONS_ID_TOKEN_REQUEST_URL="$oidc_url" /usr/bin/python3 -I -B -c '
import sys
sys.path.insert(0, sys.argv[1])
import gcp_run
gcp_run.POLL_FIRST = 31
sys.exit(gcp_run.main(["gcp_run.py", "deploy"] + sys.argv[2:]))' "$lib" "${args[@]}" > "$work/a7.log" 2>&1 || rc=$?
if [[ "$rc" != 1 || "$(api kinds)" != "oidc sts iam get patch" ]] || ! grep -qx "sent=true" "$work/a7.log" || grep -q "state=done" "$work/a7.log" \
   || ! grep -q "Cloud Run did not finish in 30 seconds (wait_seconds)" "$work/a7.log"; then
  bad "a rollout longer than wait: exit $rc, requests: $(api kinds)"; show a7
else echo "ok   gcp_run.py: a rollout longer than wait_seconds fails, and the message says Cloud Run goes on"; fi
# An access token past its life signs nothing more.
conf "$services, \"pending\": 99"
: > "$work/stub.api"
rc=0; env -i ACTIONS_ID_TOKEN_REQUEST_TOKEN="$rtoken" ACTIONS_ID_TOKEN_REQUEST_URL="$oidc_url" /usr/bin/python3 -I -B -c '
import sys
sys.path.insert(0, sys.argv[1])
import gcp_run
real = gcp_run.access_token
def old(cfg, federated):
    creds = real(cfg, federated)
    creds["until"] = gcp_run.time.monotonic() - 1
    return creds
gcp_run.access_token = old
sys.exit(gcp_run.main(["gcp_run.py", "deploy"] + sys.argv[2:]))' "$lib" "${args[@]}" > "$work/a8.log" 2>&1 || rc=$?
if [[ "$rc" != 1 || "$(api kinds)" != "oidc sts iam" ]] || ! grep -q "is not renewed" "$work/a8.log"; then
  bad "an access token past its life: exit $rc, requests: $(api kinds)"; show a8
else echo "ok   gcp_run.py: an access token past its life is sent nowhere, and the message says it is not renewed"; fi
usage_is() {  # the arguments are a usage error
  rc=0; /usr/bin/python3 -I "$lib/gcp_run.py" "$@" > /dev/null 2>&1 || rc=$?
  if [[ "$rc" != 2 ]]; then bad "gcp_run.py $*: exit $rc; expected 2"; fi
}
usage_is; usage_is check; usage_is deploy "image=$image"; usage_is publish "${args[@]}"
usage_is check "${args[@]}" extra=1
usage_is check "${args[@]:0:9}" tag=latest
# A setting given twice, and one missing.
usage_is check "${args[@]:0:9}" "image=$image"
echo "ok   gcp_run.py: a usage error is exit 2"

# ------------------------------------------ functions the caller exported
# lib_path.sh too: the deploy step sources it before the script.
fn_setup "$script" "$root/scripts/lib_path.sh"
fn_premise "$script" plan "${settings[@]}"
conf "$services"
plan f2 "${fn_env[@]}"; fn_case f2 "plan"
deploy f3 "${fn_env[@]}"; fn_case f3 "deploy"

# ---------------------------------------------- the workflow's steps, as written
# The library checkout as actions/checkout leaves it: the scripts, the pins
# and a HEAD detached at the workflow's commit. The working tree's files,
# so an uncommitted script is the one that runs, with the stand-in's
# addresses in the copy.
ws="$work/ws"; wrt="$work/wrt"; wf_sha=0123456789abcdef0123456789abcdef01234567
mkdir -p "$ws/.ci-helpers-scripts/.git" "$wrt" "$work/hostile"
cp -R "$root/scripts" "$ws/.ci-helpers-scripts/scripts"
cp "$lib/gcp_run.py" "$ws/.ci-helpers-scripts/scripts/gcp_run.py"
cp "$root/toolchain-pins.env" "$root/scanner-pins.env" "$ws/.ci-helpers-scripts/"
echo "$wf_sha" > "$ws/.ci-helpers-scripts/.git/HEAD"
: > "$work/iso.out"
( cd "$ws" && env -i PATH=/usr/bin:/bin HOME="$work/home" WF_SHA="$wf_sha" RUNNER_TEMP="$wrt" \
    GITHUB_OUTPUT="$work/iso.out" /bin/sh -e "$work/isolate.sh" ) > "$work/iso.log" 2>&1 \
  || { bad "the isolate step failed"; show iso; }
wlib="$(out iso lib)"; lib_hash="$(out iso hash)"
# A python3, a gcloud and the rest first on the step's PATH: the steps must
# start none of them.
for tool in python3 python gcloud gsutil docker node npx npm curl git sed; do
  printf '#!/bin/sh\necho "%s" >> "%s"\nexit 97\n' "$tool" "$work/hostile.calls" > "$work/hostile/$tool"
  chmod +x "$work/hostile/$tool"
done
: > "$work/hostile.calls"

# wstep <case> <script> [NAME=value ...]: a step's run script under
# /bin/sh -e with the step's env keys and nothing of this shell's. The
# request token is there for every step, as the runner offers it.
wstep() {
  local c="$1" which="$2" key; shift 2
  local -a envs=()
  while IFS= read -r key; do envs+=("$key="); done < "$work/$which.env"
  : > "$work/$c.out"; : > "$work/$c.summary"; : > "$work/stub.api"; : > "$work/other.api"; rm -f "$work/stub.api.creds"
  rc=0
  ( cd "$ws" && env -i PATH="$work/hostile:/usr/bin:/bin" HOME="$work/home" CI=true GITHUB_ACTIONS=true \
      GITHUB_WORKSPACE="$ws" RUNNER_OS=Linux RUNNER_ARCH=X64 RUNNER_TOOL_CACHE="$work/tc" "${envs[@]}" \
      LIB="$wlib" LIB_HASH="$lib_hash" RUNNER_TEMP="$wrt" DECOY_SECRET=decoy-value \
      ACTIONS_ID_TOKEN_REQUEST_TOKEN="$rtoken" ACTIONS_ID_TOKEN_REQUEST_URL="$oidc_url" \
      GOOGLE_APPLICATION_CREDENTIALS="$work/stdin" CLOUDSDK_API_ENDPOINT_OVERRIDES_RUN="http://127.0.0.1:$other_port/" \
      HTTPS_PROXY="http://127.0.0.1:$other_port" HTTP_PROXY="http://127.0.0.1:$other_port" http_proxy="http://127.0.0.1:$other_port" \
      GITHUB_OUTPUT="$work/$c.out" GITHUB_STEP_SUMMARY="$work/$c.summary" "${settings[@]}" "$@" \
      /bin/sh -e "$work/$which.sh" ) < "$work/stdin" > "$work/$c.log" 2>&1 || rc=$?
}
conf "$services"
wstep w1 plan
if [[ "$rc" != 0 || "$(out w1 target)" != "$target" || "$(out w1 deployed)" != false ]]; then
  bad "the check step: exit $rc, target '$(out w1 target)'"; show w1
elif [[ -s "$work/stub.api" || -s "$work/hostile.calls" ]]; then
  bad "the check step contacted something, or ran $(tr '\n' ' ' < "$work/hostile.calls")from the caller's PATH"
else
  echo "ok   the workflow's check step checks the settings, names the service and contacts nothing, with the request token on offer"
fi
wstep w2 plan DEPLOY_IMAGE="${image%@*}:latest"
if [[ "$rc" != 1 || -n "$(out w2 target)" ]] || ! grep -q "image is not named by digest" "$work/w2.log"; then
  bad "the check step must refuse an image named by a tag, in a dry run too: exit $rc"; show w2
else echo "ok   the workflow's check step refuses an image named by a tag before the step with the token"; fi
wstep w3 plan DEPLOY_CREATE=true DEPLOY_WAIT_SECONDS=900 DEPLOY_CONTAINER=""
if [[ "$rc" != 0 ]]; then bad "the check step with the values GitHub renders for a boolean, a number and an empty string: exit $rc"; show w3; fi
: > "$work/hostile.calls"
before="$(state)"
wstep w6 dep
if [[ "$rc" != 0 || "$(out w6 deployed)" != true || ! "$(out w6 revision)" =~ ^web-[0-9]{5}-abc$ || "$(out w6 url)" != "https://web-abcdefghij-uc.a.run.app" ]]; then
  bad "the deploy step: exit $rc, deployed '$(out w6 deployed)', revision '$(out w6 revision)'"; show w6
elif [[ -s "$work/hostile.calls" ]]; then
  bad "the deploy step ran $(tr '\n' ' ' < "$work/hostile.calls")from the caller's PATH"
elif [[ -n "$(unchanged_but_image "$before" web 0 "$image")" || -n "$(api leaks "$rtoken")" || -s "$work/other.api" ]]; then
  bad "the deploy step left the service wrong ($(unchanged_but_image "$before" web 0 "$image")), or sent a token elsewhere ($(api leaks "$rtoken")), or used an address of the step's environment"
elif [[ -n "$(secrets_in "$work/w6.log" "$work/w6.out" "$work/w6.summary")" ]] || grep -q -F -e decoy-value "$work/w6.log" "$work/w6.out" "$work/w6.summary" \
     || grep -r -q -F -e "$rtoken" "$wrt" \
     || [[ -n "$(find "$wrt" -mindepth 1 -maxdepth 1 -name 'gcp-deploy.*' -print -quit)" ]]; then
  bad "the deploy step: a token is in the output or on disk afterwards"; show w6
else
  echo "ok   the workflow's deploy step deploys from the clean environment with the runner's request token, starts nothing of the caller's PATH and leaves no token"
fi
wstep w7 dep ACTIONS_ID_TOKEN_REQUEST_TOKEN=
if [[ "$rc" != 1 || -s "$work/stub.api" ]] || ! grep -q "the job has no OIDC request token" "$work/w7.log"; then
  bad "the deploy step with no request token: exit $rc; expected 1 and no request"; show w7
else
  echo "ok   the workflow's deploy step with no request token fails before any request"
fi
wstep w8 dep LIB_HASH=1111111111111111111111111111111111111111111111111111111111111111
if [[ "$rc" != 1 || -s "$work/stub.api" ]] || ! grep -q "changed since it was verified" "$work/w8.log"; then
  bad "the deploy step with another library hash: exit $rc; expected 1 and no request"; show w8
else
  echo "ok   the workflow's deploy step runs nothing from a library copy that changed"
fi
( cd "$ws" && env -i PATH=/usr/bin:/bin HOME="$work/home" LIB_0="$wlib" LIB_1="" /bin/sh -e "$work/release.sh" ) \
  > "$work/rel.log" 2>&1 || { bad "the release step failed"; show rel; }
if [[ -e "$wlib" ]]; then bad "the release step left the library copy"; fi

if [[ "$fail" != 0 ]]; then exit 1; fi
echo "ok: gcp-deploy verdicts: the wiring, the image rule, the refusals and a deploy to stand-in services"
