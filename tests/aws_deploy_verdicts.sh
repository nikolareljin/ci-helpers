#!/usr/bin/env bash
# SCRIPT: aws_deploy_verdicts.sh
# DESCRIPTION: aws-deploy.yml, scripts/aws_deploy.sh and scripts/aws_s3.py,
#              as the workflow runs them.
#              The wiring: two jobs, `id-token: write` on deploy only, no
#              secret, one step that passes the OIDC request token on and
#              that dry_run skips, no expression in a run script, no AWS
#              CLI, no action that signs in, and addresses no input or
#              variable changes.
#              The signature: the four examples of the S3 documentation.
#              stage: payload_excludes and dot names are left out,
#              .well-known is packed, a symlink is packed as what it points
#              at, and what the deploy refuses is refused here first.
#              plan: the settings and the payload a deploy refuses, with
#              nothing contacted.
#              deploy against tests/aws_api_stub.py on 127.0.0.1, which
#              checks every signature: no request token is refused before
#              any request; the request token goes to the OIDC address
#              only, the OIDC token to STS only, the role's credentials to
#              S3 and CloudFront only; each file is one object with its
#              Content-Type; sync_delete removes the keys under the prefix
#              that are not files and no other; nothing is deleted when an
#              upload failed or the listing is cut short; a redirect is not
#              followed; a 5xx is tried again; the process with the token
#              gets an emptied environment, a PATH with no program and a
#              private HOME that is gone afterwards.
#              The workflow's own steps, as written, through the isolate
#              step's copy of the library and the clean environment.
#              AWS is never contacted and nothing is downloaded. The one
#              change a test makes to the code under test is the three AWS
#              addresses, in its own copy of scripts/aws_s3.py.
# USAGE: bash tests/aws_deploy_verdicts.sh
# NEEDS: python3 with PyYAML, rsync, tar; /usr/bin/python3 for the deploy
#        and the workflow steps.
# ----------------------------------------------------
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
script="$root/scripts/aws_deploy.sh"
fixture="$root/tests/fixtures/aws-deploy"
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
python3 - "$root" "$work" <<'PY' || { echo "FAIL aws-deploy.yml is not wired as this test expects" >&2; exit 1; }
import re, sys, yaml
root, work = sys.argv[1:]
path = f"{root}/.github/workflows/aws-deploy.yml"
text = open(path).read()
d = yaml.safe_load(text)
call = d[True]["workflow_call"]
ins, jobs = call["inputs"], d["jobs"]
errs = []

def step(job, name):
    return next(s for s in job["steps"] if s.get("name") == name)

if list(jobs) != ["build", "deploy"]:
    errs.append(f"jobs are {list(jobs)}; expected build, deploy")
build, deploy = jobs["build"], jobs["deploy"]
if d.get("permissions") not in (None, {}):
    errs.append("no workflow-level permissions: each job states its own")
if build.get("permissions") != {"contents": "read"}:
    errs.append("job build must hold contents: read, nothing else")
if deploy.get("permissions") != {"contents": "read", "id-token": "write"}:
    errs.append("job deploy must hold contents: read and id-token: write, nothing else")
if deploy.get("needs") != "build":
    errs.append("deploy must need build")

# Inputs. There is no secret: the role is assumed with the job's OIDC token.
if "secrets" in call:
    errs.append("the workflow takes a secret: there is no stored AWS key")
for name in ("role_arn", "aws_region", "bucket", "publish_dir"):
    if ins[name] != {"type": "string", "required": True}:
        errs.append(f"{name} must be a required string")
if ins["max_deletes"] != {"type": "number", "default": 1000}:
    errs.append("max_deletes must be a number defaulting to 1000")
for name, default in (("dry_run", False), ("sync_delete", False), ("sync_delete_whole_bucket", False)):
    if ins[name] != {"type": "boolean", "default": default}:
        errs.append(f"{name} must be a boolean defaulting to {default}")
for name, default in (("build_command", ""), ("payload_excludes", ""), ("environment", ""), ("prefix", ""),
                      ("cloudfront_distribution_id", ""), ("invalidation_paths", "/*"),
                      ("working_directory", "."), ("deploy_runner", "ubuntu-latest"), ("runner", "ubuntu-latest")):
    if ins[name] != {"type": "string", "default": default}:
        errs.append(f"{name} must be a string defaulting to '{default}'")
body = text[text.index("\nconcurrency:"):]
for name in ins:
    if not re.search(rf"inputs\.{name}\b", body):
        errs.append(f"input {name} is declared and never read")
code = re.sub(r"(?m)^\s*#.*$", "", body)
if "inherit" in code or "secrets." in code:
    errs.append("a job names a secret or says inherit: the workflow has no secret")

# No CLI, no SDK, no action that signs in, no download, and addresses that
# nothing of the caller's changes.
src = open(f"{root}/scripts/aws_deploy.sh").read()
src_code = re.sub(r"(?m)^\s*#.*$", "", src)
api = open(f"{root}/scripts/aws_s3.py").read()
api_code = re.sub(r'(?s)^.*?"""\n(?=import)', "", api, count=1)
api_code = re.sub(r"(?m)^\s*#.*$", "", api_code)
for label, t in (("aws-deploy.yml", code), ("aws_deploy.sh", src_code), ("aws_s3.py", api_code)):
    for word in ("aws-actions", "awscli", "aws s3", "aws sts", "boto", "npx", "npm ", "pip ", "@latest", "curl", "wget",
                 "node "):
        if word in t:
            errs.append(f"{label} names {word.strip()}")
for line in ('STS_ORIGIN = "https://sts.{region}.amazonaws.com"\n', 'S3_ORIGIN = "https://s3.{region}.amazonaws.com"\n',
             'CLOUDFRONT_ORIGIN = "https://cloudfront.amazonaws.com"\n'):
    if api_code.count(line) != 1:
        errs.append(f"aws_s3.py must set {line.split()[0]} once, to the AWS address")
if len(re.findall(r"(?m)^[A-Z0-9_]*ORIGIN = ", api_code)) != 3 or "amazonaws.com" in src_code:
    errs.append("the AWS addresses are the three constants of aws_s3.py and nothing else")
if re.findall(r"\$\{?([A-Z_]*(?:API|ORIGIN|URL|HOST|ENDPOINT)[A-Z_]*)", src_code) != ["ACTIONS_ID_TOKEN_REQUEST_URL"]:
    errs.append("aws_deploy.sh reads an address from a variable other than ACTIONS_ID_TOKEN_REQUEST_URL, "
                "or reads that one more than once")
left = api_code.replace('os.environ.pop("ACTIONS_ID_TOKEN_REQUEST_TOKEN", "")', "").replace(
    'os.environ.pop("ACTIONS_ID_TOKEN_REQUEST_URL", "")', "")
if "environ" in left or "getenv" in left:
    errs.append("aws_s3.py reads the environment for something other than the request token and its address, once each")
for word in ("subprocess", "os.system", "popen", "urllib.request", "getproxies", "exec(", "eval(", "mimetypes",
             "expanduser", "configparser"):
    if word in api_code:
        errs.append(f"aws_s3.py names {word}: it starts no program, reads no file of the runner and uses no client "
                    "that follows a redirect or a proxy")
if 'plain = parts.scheme == "http" and parts.hostname == "127.0.0.1"' not in api_code:
    errs.append("aws_s3.py takes plain http for 127.0.0.1 only")
if src_code.count('export ACTIONS_ID_TOKEN_REQUEST_TOKEN="$oidc_token" ACTIONS_ID_TOKEN_REQUEST_URL="$oidc_url"') != 1 \
        or src_code.count("ACTIONS_ID_TOKEN_REQUEST_TOKEN=") != 1:
    errs.append("aws_deploy.sh puts the request token in the environment of exactly one command")
if 'export PATH="$api_home/bin" HOME="$api_home"' not in src_code:
    errs.append("the process with the token must run with a PATH that is one empty directory, and a private HOME")
if "for here_v in $(compgen -e); do unset" not in src_code:
    errs.append("the process with the token must start from an emptied environment")
if 'exec "$py" -I "$api_script" deploy "${args[@]}" < /dev/null > "$1"' not in src_code:
    errs.append("aws_deploy.sh must start aws_s3.py under python3 -I with nothing on stdin")
if src_code.count("aws_s3.py") != 1:
    errs.append("aws_s3.py is named in one place")
if not (src_code.index("\nunset -v here nl cr oidc_token ") < src_code.index('oidc_token="${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}"')
        < src_code.index("unset ACTIONS_ID_TOKEN_REQUEST_TOKEN")):
    errs.append("the request token leaves the environment at the top of the script")
for name in ins:
    if re.search(r"(arg|flag|option|extra|token|secret|access|endpoint|url|origin|host)", name):
        errs.append(f"input {name} looks like a way to pass arguments, an address or a key")

# build: the caller's code, no credentials.
if "id-token" in str(build) or "ACTIONS_ID_TOKEN" in str(build):
    errs.append("the build job names the OIDC token")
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

# deploy: no checkout of the caller, the request token passed on by one step.
names = [s.get("name") for s in deploy["steps"]]
want = ["Check out ci-helpers scripts", "Isolate ci-helpers scripts", "Download the payload",
        "Check the payload and the settings", "Deploy to S3", "Release ci-helpers library copy"]
if names != want:
    errs.append(f"deploy steps are {names}")
for s in deploy["steps"]:
    if "checkout" in str(s.get("uses", "")) and s["with"].get("repository") != "${{ job.workflow_repository }}":
        errs.append("the deploy job checks out something other than the library")
    if "uses" in s and not re.match(r"actions/(checkout|download-artifact)@[0-9a-f]{40}$", s["uses"]):
        errs.append(f"the deploy job uses {s['uses']}: no action signs in or deploys")
isolate = step(deploy, "Isolate ci-helpers scripts")
plan = step(deploy, "Check the payload and the settings")
dep = step(deploy, "Deploy to S3")
release = step(deploy, "Release ci-helpers library copy")
for s in (pack, build_step, isolate, plan, dep, release):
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
for key, value in (("DEPLOY_BUCKET", "${{ inputs.bucket }}"), ("DEPLOY_PREFIX", "${{ inputs.prefix }}"),
                   ("DEPLOY_REGION", "${{ inputs.aws_region }}"), ("DEPLOY_ROLE_ARN", "${{ inputs.role_arn }}"),
                   ("DEPLOY_SYNC_DELETE", "${{ inputs.sync_delete }}"),
                   ("DEPLOY_SYNC_DELETE_WHOLE_BUCKET", "${{ inputs.sync_delete_whole_bucket }}"),
                   ("DEPLOY_MAX_DELETES", "${{ inputs.max_deletes }}"),
                   ("DEPLOY_DISTRIBUTION", "${{ inputs.cloudfront_distribution_id }}"),
                   ("DEPLOY_INVALIDATION_PATHS", "${{ inputs.invalidation_paths }}"),
                   ("PAYLOAD_DIR", "${{ runner.temp }}/aws-deploy-payload/payload")):
    if env.get(key) != value:
        errs.append(f"the deploy step must set {key} to {value}")
    if key != "PAYLOAD_DIR" and plan["env"].get(key) != value:
        errs.append(f"the check step must read the same {key} as the deploy step")
for key in env:
    if key.startswith(("AWS_", "ACTIONS_")):
        errs.append(f"the deploy step sets {key}: the request token is the runner's, and no AWS_* name is read")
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
if '. "$run_lib/scripts/lib_path.sh" secret\n' not in dep["run"]:
    errs.append("the deploy step holds a token: its PATH must be lib_path.sh secret")
if not dep["run"].rstrip().endswith('/bin/bash "$run_lib/scripts/aws_deploy.sh" deploy\nCI_HELPERS_RUN\n)"'):
    errs.append("the deploy step must end by running aws_deploy.sh deploy from the checked copy")
for label, s in (("check", plan), ("pack", pack)):
    for k in s["env"]:
        if s["env"][k] != "" and k not in ("LIB", "LIB_HASH") and f'{k}="${k}"' not in s["run"]:
            errs.append(f"{k} is in the {label} step's env and not passed into its clean environment")

# Concurrency: one deploy per bucket, never cancelled.
conc = d.get("concurrency") or {}
if conc.get("cancel-in-progress") != "${{ inputs.dry_run }}":
    errs.append("only a dry run may be cancelled")
if "inputs.concurrency_key || inputs.bucket }}" not in str(conc.get("group")) or "inputs.prefix" in str(conc.get("group")) \
        or "inputs.dry_run && github.ref || 'deploy'" not in str(conc.get("group")):
    errs.append("deploys to one bucket share a group, whatever the prefix; dry runs key on the ref")
outs = call["outputs"]
for name, value in (("deployed", "${{ jobs.deploy.outputs.deployed || 'false' }}"), ("files", "${{ jobs.deploy.outputs.files }}"),
                    ("uploaded", "${{ jobs.deploy.outputs.uploaded || '0' }}"), ("deleted", "${{ jobs.deploy.outputs.deleted || '0' }}"),
                    ("invalidation_id", "${{ jobs.deploy.outputs.invalidation_id }}")):
    if outs.get(name, {}).get("value") != value:
        errs.append(f"output {name} must be {value}")
if deploy["outputs"] != {"deployed": "${{ steps.deploy.outputs.deployed }}", "files": "${{ steps.plan.outputs.files }}",
                         "uploaded": "${{ steps.deploy.outputs.uploaded }}", "deleted": "${{ steps.deploy.outputs.deleted }}",
                         "invalidation_id": "${{ steps.deploy.outputs.invalidation_id }}"}:
    errs.append("the deploy job reports files from the check step and the rest from the deploy step")

for key, s in (("pack", pack), ("isolate", isolate), ("plan", plan), ("dep", dep), ("release", release)):
    open(f"{work}/{key}.sh", "w").write(s["run"])
    open(f"{work}/{key}.env", "w").write("".join(f"{k}\n" for k, v in s["env"].items() if v == ""))
for e in errs:
    print(f"FAIL {e}")
sys.exit(1 if errs else 0)
PY
echo "ok   aws-deploy.yml: two jobs, id-token: write on deploy only, no secret, one step passes the request token on and dry_run skips it, no CLI, and addresses nothing changes"

# -------------------------------------------------------------- the signature
# The four examples of "Authenticating Requests: Using the Authorization
# Header (AWS Signature Version 4)" in the S3 API reference, with the
# example secret key that page prints. It is AWS's documentation value and
# opens nothing. The access key ID is no part of a signature, so the page's
# is not repeated here.
if ! python3 -I -B - "$root/scripts" > "$work/sig.log" 2>&1 <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
import aws_s3 as a
doc_id = "EXAMPLE-ID"
doc_pair = "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"
date, host, empty = "20130524T000000Z", "examplebucket.s3.amazonaws.com", a.EMPTY_SHA256
body = a.digest_hex(b"Welcome to Amazon S3.")
cases = (
    ("GET Object", "GET", "/test.txt", [], {"range": "bytes=0-9"}, empty,
     "f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41"),
    ("PUT Object", "PUT", a.quote("/test$file.text", safe="/"), [],
     {"date": "Fri, 24 May 2013 00:00:00 GMT", "x-amz-storage-class": "REDUCED_REDUNDANCY"}, body,
     "98ad721746da40c64f1a55b78f14c238d841ea1380cd77a1b5971af0ece108bd"),
    ("GET Bucket Lifecycle", "GET", "/", [("lifecycle", "")], {}, empty,
     "fea454ca298b7da1c68078a5d1bdbfbbe0d65c699e0f91ac7a200a0136783543"),
    ("Get Bucket (List Objects)", "GET", "/", [("prefix", "J"), ("max-keys", "2")], {}, empty,
     "34b48302e7b5fa45bde8084f4b7868a86f0a534bc59db6670ed5711ef69dc6f7"),
)
errs = 0
for label, method, path, query, extra, payload, want in cases:
    headers = dict(extra, **{"host": host, "x-amz-date": date, "x-amz-content-sha256": payload})
    got = a.sign(method, path, query, headers, payload, doc_id, doc_pair, "us-east-1", "s3", date)
    if not got.endswith(f"Signature={want}") or f"Credential={doc_id}/20130524/us-east-1/s3/aws4_request" not in got:
        print(f"{label}: {got}")
        errs += 1
if a.quote("/test$file.text", safe="/") != "/test%24file.text" or a.quote("a b/~_-.+*", safe="/") != "a%20b/~_-.%2B%2A":
    print("quote does not encode as Signature Version 4 states")
    errs += 1
sys.exit(1 if errs else 0)
PY
then bad "the signature is not the one AWS documents"; show sig
else echo "ok   aws_s3.py signs the four examples of the S3 documentation as AWS does"; fi

if ! python3 -I -B - "$root/scripts" > "$work/types.log" 2>&1 <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
import aws_s3 as a
want = {"index.html": "text/html", "a/b/APP.JS": "text/javascript", "x.min.css": "text/css", "data.json": "application/json",
        "logo.svg": "image/svg+xml", "f.woff2": "font/woff2", "m.wasm": "application/wasm", "site.webmanifest": "application/manifest+json",
        ".well-known/security.txt": "text/plain", ".well-known/apple-app-site-association": "application/json",
        "LICENSE": "application/octet-stream", "archive.tar.gz": "application/gzip", "odd.unknownext": "application/octet-stream",
        "dir.d/noext": "application/octet-stream"}
bad = {k: a.content_type(k) for k, v in want.items() if a.content_type(k) != v}
print(bad)
sys.exit(1 if bad else 0)
PY
then bad "the Content-Type of a name"; show types
else echo "ok   aws_s3.py names a Content-Type by the last extension, and application/octet-stream for the rest"; fi

# ------------------------------------------------------------------ the tools
rt="$work/rt"; mkdir -p "$rt" "$work/home"
real_path="$PATH"
bucket=ci-helpers-fixture-site
region=eu-west-1
role="arn:aws:iam::123456789012:role/ci-helpers-fixture-deploy"
dist=E1A2B3C4D5E6F7
# Made here so no token-like literal is in the file.
rtoken="rq_$(printf 'a%.0s' 1 2 3 4 5 6 7 8)$(printf 'b%.0s' 1 2 3 4 5 6 7 8)"

# The stand-in services, and a second set that must never hear a request:
# a redirect, a proxy and the caller's AWS_* variables point there.
start_stub() {  # start_stub <name>
  : > "$work/$1.api"; echo '{}' > "$work/$1.conf"
  python3 "$root/tests/aws_api_stub.py" "$work/$1.port" "$work/$1.api" "$work/$1.conf" "$work/$1.api.creds" &
  echo $! > "$work/$1.pid"
  for _ in $(seq 1 50); do [[ -s "$work/$1.port" ]] && break; sleep 0.1; done
  [[ -s "$work/$1.port" ]] || { echo "FAIL premise: the stand-in did not start" >&2; exit 1; }
}
start_stub stub; stub_pid="$(cat "$work/stub.pid")"
read -r oidc_port sts_port s3_port cf_port dump_port < "$work/stub.port"
start_stub other; other_pid="$(cat "$work/other.pid")"
read -r other_port _ < "$work/other.port"
oidc_url="http://127.0.0.1:$oidc_port/token?api-version=2.0"
base="\"request_token\": \"$rtoken\", \"role\": \"$role\", \"bucket\": \"$bucket\", \"region\": \"$region\", \"distribution\": \"$dist\""
nonce=0
conf() { nonce=$((nonce + 1)); printf '{%s, "nonce": %s%s}\n' "$base" "$nonce" "${1:+, $1}" > "$work/stub.conf"; }

# The scripts with the one change: the three AWS addresses.
lib="$work/lib"; mkdir "$lib"
cp "$script" "$lib/"
sed -e "s#^STS_ORIGIN = \"https://sts.{region}.amazonaws.com\"\$#STS_ORIGIN = \"http://127.0.0.1:$sts_port\"#" \
    -e "s#^S3_ORIGIN = \"https://s3.{region}.amazonaws.com\"\$#S3_ORIGIN = \"http://127.0.0.1:$s3_port\"#" \
    -e "s#^CLOUDFRONT_ORIGIN = \"https://cloudfront.amazonaws.com\"\$#CLOUDFRONT_ORIGIN = \"http://127.0.0.1:$cf_port\"#" \
    "$root/scripts/aws_s3.py" > "$lib/aws_s3.py"
if [[ "$(diff "$root/scripts/aws_s3.py" "$lib/aws_s3.py" | grep -c '^[<>]')" != 6 ]]; then
  echo "FAIL premise: the test's copy of aws_s3.py differs from the script by more than the three addresses" >&2; exit 1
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
elif q == "puts":
    print(" ".join(urllib.parse.unquote(e["path"]).split("/", 2)[2] for e in log if e["kind"] == "put"))
elif q == "rawputs":
    print(" ".join(e["path"].split("/", 2)[2] for e in log if e["kind"] == "put"))
elif q == "deletes":
    print(" ".join(sorted(urllib.parse.unquote(e["path"]).split("/", 2)[2] for e in log if e["kind"] == "delete")))
elif q == "batch":
    print(next(e["body"] for e in log if e["kind"] == "invalidate"))
elif q == "agents":
    print(" ".join(sorted(set(str(e["headers"].get("user-agent")) for e in log))))
elif q == "form":
    form = urllib.parse.parse_qs(next(e["body"] for e in log if e["kind"] == "sts"))
    print(" ".join(f"{k}={v[0]}" for k, v in sorted(form.items()) if k != "WebIdentityToken"))
elif q == "leaks":
    # Each secret in the one place it belongs, and nowhere else in a request.
    request_token = sys.argv[3]
    creds = json.load(open(sys.argv[1] + ".creds")) if os.path.exists(sys.argv[1] + ".creds") else {}
    found = []
    for e in log:
        h = dict(e["headers"])
        where = e["service"]
        if where == "oidc" and h.get("authorization") == f"bearer {request_token}":
            h.pop("authorization")
        if where in ("s3", "cloudfront"):
            if h.get("x-amz-security-token") == creds.get("token"):
                h.pop("x-amz-security-token")
            h["authorization"] = h.get("authorization", "").replace(f"Credential={creds.get('id')}/", "Credential=/")
        rest = json.dumps([e["path"], h, e.get("body", "")])
        if where == "sts" and creds.get("jwt"):
            rest = rest.replace(urllib.parse.quote(creds["jwt"]), "", 1)
        for name, value in [("the request token", request_token)] + [(k, v) for k, v in creds.items()]:
            if value and (value in rest or urllib.parse.quote(value, safe="") in rest):
                found.append(f"{name} in a {e['kind']} request to {where}")
    print("; ".join(sorted(set(found))))
PY
}
objects() { python3 -c 'import sys, urllib.request; print(urllib.request.urlopen(f"http://127.0.0.1:{sys.argv[1]}/").read().decode())' "$dump_port"; }
keys() { python3 -c 'import json, sys; print(" ".join(sorted(json.loads(sys.argv[1]))))' "$(objects)"; }
# expected <dir> [prefix]: the bucket a deploy of that directory makes.
expected() {
  python3 -I -B - "$root/scripts" "$1" "${2:-}" <<'PY'
import hashlib, json, sys
sys.path.insert(0, sys.argv[1])
import aws_s3
print(json.dumps({key: {"sha256": hashlib.sha256(open(path, "rb").read()).hexdigest(), "type": ctype, "size": size}
                  for key, path, size, ctype in aws_s3.files_of(sys.argv[2], sys.argv[3])}, sort_keys=True))
PY
}
# secrets_in <file ...>: a line when the request token, the OIDC token or a
# credential STS handed out is in one of the files.
secrets_in() {
  python3 - "$work/stub.api.creds" "$rtoken" "$@" <<'PY'
import json, os, sys
values = {"the request token": sys.argv[2]}
if os.path.exists(sys.argv[1]):
    creds = json.load(open(sys.argv[1]))
    values.update({"the secret key": creds["key"], "the session token": creds["token"], "the OIDC token": creds["jwt"]})
for path in sys.argv[3:]:
    text = open(path, errors="replace").read() if os.path.isfile(path) else ""
    for name, value in values.items():
        if value in text:
            print(f"{name} is in {os.path.basename(path)}")
PY
}

# run <case> <script> <mode> [NAME=value ...]: the script with nothing of
# this shell's environment. RUN_CWD is the directory. stdin holds a line.
RUN_CWD="$work"
echo "the runner's stdin" > "$work/stdin"
run() {
  local c="$1" s="$2" mode="$3"; shift 3
  : > "$work/$c.out"; : > "$work/$c.summary"; : > "$work/stub.api"; : > "$work/other.api"; rm -f "$work/stub.api.creds"
  rc=0
  ( cd "$RUN_CWD" && env -i PATH="$real_path" HOME="$work/home" RUNNER_TEMP="$rt" \
      GITHUB_OUTPUT="$work/$c.out" GITHUB_STEP_SUMMARY="$work/$c.summary" "$@" \
      /bin/bash "$s" "$mode" ) < "$work/stdin" > "$work/$c.log" 2>&1 || rc=$?
}
left_in_rt() { find "$rt" -mindepth 1 -maxdepth 1 -name 'aws-deploy.*' -print -quit; }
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

# --------------------------------------------------------------------- stage
# stage <case> <project dir> [NAME=value ...]: publish_dir is site.
stage() {
  local c="$1" dir="$2"; shift 2
  rm -rf "$work/pack"; mkdir "$work/pack"
  RUN_CWD="$dir" run "$c" "$script" stage SOURCE_DIR=site SOURCE_ROOT="$dir" OUT_DIR="$work/pack" \
    PAYLOAD_EXCLUDES="drafts" ACTIONS_ID_TOKEN_REQUEST_TOKEN="$rtoken" "$@"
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
unpack() {  # the deploy job's side: $work/pack into a fresh $work/in
  chmod -R u+w "$work/in" 2>/dev/null || true; rm -rf "$work/in"; mkdir "$work/in"
  python3 -I "$root/scripts/safe_untar.py" "$work/pack/payload.tar.gz" "$work/in" 'payload' > /dev/null
}
listing() { (cd "$1" && find . -mindepth 1 | LC_ALL=C sort | tr '\n' ' '); }
project
# What a checkout and a build leave in a publish directory.
mkdir -p "$work/prj/site/.git" "$work/prj/site/assets/.cache" "$work/prj/site/__MACOSX" "$work/prj/site/.aws"
echo "[core]" > "$work/prj/site/.git/config"; echo "KEY=value" > "$work/prj/site/.env"
echo x > "$work/prj/site/assets/.cache/x"; echo x > "$work/prj/site/__MACOSX/x"; echo '[default]' > "$work/prj/site/.aws/credentials"
ln -s assets "$work/prj/site/current"
stage s1 "$work/prj"
if [[ "$rc" != 0 || "$(out s1 files)" != 8 ]]; then
  bad "stage on the fixture: exit $rc, files '$(out s1 files)'; expected 8"; show s1
else
  unpack
  want="./.well-known ./.well-known/security.txt ./404.html ./assets ./assets/app.css ./assets/app.js ./current ./current/app.css ./current/app.js ./index.html ./latest.html "
  if [[ "$(listing "$work/in/payload")" != "$want" ]]; then
    bad "stage packed: $(listing "$work/in/payload")"
  elif [[ -L "$work/in/payload/latest.html" || -L "$work/in/payload/current" ]] \
       || ! cmp -s "$work/in/payload/latest.html" "$fixture/site/index.html"; then
    bad "stage left a symlink in the payload, or latest.html is not the file it pointed at"
  elif grep -q -F -- "$rtoken" "$work/s1.log"; then
    bad "stage printed the request token"
  else
    echo "ok   stage: the excludes, dot names and __MACOSX are left out, .well-known is packed, a symlink is packed as what it points at"
  fi
fi
project; stage s1b "$work/prj"; unpack
payload="$work/payload"; rm -rf "$payload"; cp -RP "$work/in/payload" "$payload"
if [[ "$rc" != 0 || "$(out s1b files)" != 6 ]]; then bad "stage on the fixture as it is: exit $rc, files '$(out s1b files)'; expected 6"; show s1b; fi
# The script's own variable names, exported by the caller, and a python3
# first on PATH that records its environment: stage runs the payload check
# with it where the system has no /usr/bin/python3, and with the system's
# otherwise, so the record is taken from tar.
own_env=()
while IFS= read -r own_name; do own_env+=("$own_name=caller-$own_name"); done < "$work/own-names"
[[ ${#own_env[@]} -ge 30 ]] || { echo "FAIL premise: aws_deploy.sh has ${#own_env[@]} variables of its own; expected 30 or more" >&2; exit 1; }
mkdir "$work/tarbin"
# shellcheck disable=SC2016 # "$@" is the stand-in's
printf '#!/bin/sh\n/usr/bin/env > "%s"\nexec "%s" "$@"\n' "$work/tar.env" "$(command -v tar)" > "$work/tarbin/tar"
chmod +x "$work/tarbin/tar"
stage s1c "$work/prj" PATH="$work/tarbin:$real_path" "${own_env[@]}"
reached="$(own_reached < "$work/tar.env" || echo '(no record) ')"
if [[ "$rc" != 0 || "$(out s1c files)" != 6 ]]; then
  bad "stage with the script's own names exported by the caller: exit $rc, files '$(out s1c files)'"; show s1c
elif [[ -n "$reached" ]]; then
  bad "stage: the caller's export of the script's own ${reached}reached tar"
else
  echo "ok   stage: no variable name of the script that the caller exported reaches tar"
fi
stage s2 "$work/prj" PAYLOAD_EXCLUDES=" drafts , .well-known ,, /latest.html"
unpack
if [[ "$rc" != 0 || "$(out s2 files)" != 4 || -e "$work/in/payload/.well-known" || -e "$work/in/payload/latest.html" ]]; then
  bad "stage with an exclude for .well-known: exit $rc, files '$(out s2 files)'"; show s2
else
  echo "ok   stage: a caller's exclude can leave .well-known out, and the list takes spaces and empty items"
fi
stage s3 "$work/prj" PAYLOAD_EXCLUDES=""
if [[ "$rc" != 0 || "$(out s3 files)" != 7 ]]; then bad "stage with no excludes: exit $rc, files '$(out s3 files)'; expected 7"; show s3
else echo "ok   stage: with no excludes the drafts directory is packed too"; fi

project; ln -s /etc/hostname "$work/prj/site/host.txt"
stage s4 "$work/prj"; stage_refused s4 "an absolute symlink" "is absolute or holds '..'"
project; ln -s ../README.md "$work/prj/site/readme.txt"
stage s5 "$work/prj"; stage_refused s5 "a symlink that leaves publish_dir" "is absolute or holds '..'"
project; ln -s drafts/note.txt "$work/prj/site/note.txt"
stage s6 "$work/prj"; stage_refused s6 "a symlink to a file that is left out" "points at nothing that is packed"
project; ln -s . "$work/prj/site/loop"
stage s6b "$work/prj"; stage_refused s6b "a symlink to the directory it is in" "or at a directory it is in"
project; mkfifo "$work/prj/site/pipe"
stage s7 "$work/prj"; stage_refused s7 "a fifo" "is a device, fifo or socket"
project; echo x > "$work/prj/site/a"$'\t'"b.html"
stage s10 "$work/prj"; stage_refused s10 "a name with a control character" "holds a control character or a backslash"
project; echo x > "$work/prj/site/a\\b.html"
stage s11 "$work/prj"; stage_refused s11 "a name with a backslash" "holds a control character or a backslash"
project; long="$(printf 'k%.0s' $(seq 1 250))"; mkdir -p "$work/prj/site/$long/$long/$long/$long"; echo x > "$work/prj/site/$long/$long/$long/$long/$long.html"
stage s12 "$work/prj"; stage_refused s12 "a path longer than an S3 key" "is over 1024 bytes"
project; rm -rf "$work/prj/site"; mkdir "$work/prj/site"; echo x > "$work/prj/site/.hidden"
stage s13 "$work/prj"; stage_refused s13 "a publish_dir with nothing to deploy" "there is no file to deploy"
project; rm -rf "$work/prj/site"
stage s14 "$work/prj"; stage_refused s14 "no publish_dir" "publish_dir is not a directory"
project; mkdir "$work/outside"; echo x > "$work/outside/index.html"
stage s15 "$work/prj" SOURCE_DIR=../outside; stage_refused s15 "a publish_dir outside the checkout" "publish_dir resolves outside the checkout"
stage s17 "$work/prj" PAYLOAD_EXCLUDES="a"$'\n'"b"; stage_refused s17 "payload_excludes of two lines" "payload_excludes holds a control character"
rm -rf "$work/pack"; mkdir "$work/pack"
RUN_CWD="$work/prj" run s18 "$script" stage SOURCE_DIR=site SOURCE_ROOT="$work/prj" OUT_DIR="$work/prj/site/assets"
if [[ "$rc" != 1 ]] || ! grep -q "OUT_DIR is inside publish_dir" "$work/s18.log"; then bad "stage into publish_dir: exit $rc"; show s18
else echo "ok   stage refused: an OUT_DIR inside publish_dir"; fi

# ---------------------------------------------------------------------- plan
settings=(DEPLOY_BUCKET="$bucket" DEPLOY_PREFIX="" DEPLOY_REGION="$region" DEPLOY_ROLE_ARN="$role"
          DEPLOY_SYNC_DELETE=false DEPLOY_SYNC_DELETE_WHOLE_BUCKET=true DEPLOY_MAX_DELETES=1000
          DEPLOY_DISTRIBUTION="" DEPLOY_INVALIDATION_PATHS="/*")
plan() {
  local c="$1"; shift
  run "$c" "$lib/aws_deploy.sh" plan PAYLOAD_DIR="$payload" "${settings[@]}" \
    ACTIONS_ID_TOKEN_REQUEST_TOKEN="$rtoken" ACTIONS_ID_TOKEN_REQUEST_URL="$oidc_url" "$@"
}
conf
plan p1 DEPLOY_PREFIX=site/v1/ DEPLOY_DISTRIBUTION="$dist"
if [[ "$rc" != 0 || "$(out p1 files)" != 6 || "$(out p1 deployed)" != false || "$(out p1 uploaded)" != 0 || -n "$(out p1 invalidation_id)" ]]; then
  bad "plan on the fixture's payload: exit $rc, files '$(out p1 files)', deployed '$(out p1 deployed)'"; show p1
elif [[ -s "$work/stub.api" ]]; then
  bad "plan contacted something: $(api kinds)"
elif ! grep -q "This step sent nothing" "$work/p1.summary" || ! grep -q "s3://$bucket/site/v1/" "$work/p1.summary" \
     || grep -q -F -- "$rtoken" "$work/p1.log" "$work/p1.out" "$work/p1.summary"; then
  bad "plan wrote no summary, or printed the request token"; cat "$work/p1.summary"
elif [[ -n "$(left_in_rt)" ]]; then
  bad "plan left a directory in RUNNER_TEMP"
else
  echo "ok   plan: the payload and the settings are checked, 6 files reported, and nothing is contacted"
fi
plan p1b DEPLOY_SYNC_DELETE= DEPLOY_INVALIDATION_PATHS= DEPLOY_SYNC_DELETE_WHOLE_BUCKET= DEPLOY_MAX_DELETES=
if [[ "$rc" != 0 ]] || ! grep -qx "sync_delete: false" "$work/p1b.log" || ! grep -qx "max_deletes: 1000" "$work/p1b.log"; then bad "plan with sync_delete, max_deletes and invalidation_paths unset: exit $rc"; show p1b
else echo "ok   plan: sync_delete defaults to false, max_deletes to 1000 and invalidation_paths to /*"; fi
# sync_delete with an empty prefix reaches every key of the bucket: it takes
# a second setting that says so.
plan p1c DEPLOY_SYNC_DELETE=true DEPLOY_PREFIX= DEPLOY_SYNC_DELETE_WHOLE_BUCKET=false
refused p1c "plan: sync_delete with an empty prefix and no sync_delete_whole_bucket" "would delete every key of the bucket"
plan p1d DEPLOY_SYNC_DELETE=true DEPLOY_PREFIX= DEPLOY_SYNC_DELETE_WHOLE_BUCKET=
refused p1d "plan: sync_delete with an empty prefix and sync_delete_whole_bucket unset" "would delete every key of the bucket"
ok=1
plan p1e DEPLOY_SYNC_DELETE=true DEPLOY_PREFIX= DEPLOY_SYNC_DELETE_WHOLE_BUCKET=true; [[ "$rc" == 0 ]] || ok=0
plan p1f DEPLOY_SYNC_DELETE=true DEPLOY_PREFIX=site DEPLOY_SYNC_DELETE_WHOLE_BUCKET=false; [[ "$rc" == 0 ]] || ok=0
plan p1g DEPLOY_SYNC_DELETE=false DEPLOY_PREFIX= DEPLOY_SYNC_DELETE_WHOLE_BUCKET=false; [[ "$rc" == 0 ]] || ok=0
if [[ "$ok" != 1 ]]; then bad "plan must take sync_delete with a prefix, with sync_delete_whole_bucket, and an empty prefix with no sync_delete"; show p1e; show p1f; show p1g
else echo "ok   plan: sync_delete passes with a prefix or with sync_delete_whole_bucket; an empty prefix with no sync_delete needs neither"; fi

each_refused() {  # <setting> <message> <value>...: plan refuses each value
  local name="$1" msg="$2" value; shift 2
  for value in "$@"; do
    plan px "$name=$value"
    if [[ "$rc" != 1 || -s "$work/stub.api" || "$(out px deployed)" == true ]] || ! grep -q -F -- "$msg" "$work/px.log"; then
      bad "plan takes $name '$value': exit $rc; expected 1 and '$msg'"; show px
    fi
  done
  echo "ok   refused: $# value(s) of $name that are not one ($msg)"
}
plan p2 DEPLOY_BUCKET=; refused p2 "no bucket" "bucket is empty"
each_refused DEPLOY_BUCKET "bucket is not an S3 bucket name" "My-Bucket" "ab" "arn:aws:s3:::$bucket" "s3://$bucket" "$bucket/key" \
  "a..b" "a.-b" "-abc" "abc-" "a_b_c" "$bucket.s3.amazonaws.com/x" "$bucket"$'\n'"other" "$(printf 'b%.0s' $(seq 1 64))" "--help"
each_refused DEPLOY_BUCKET "bucket is an IP address, or a name S3 keeps" "192.0.2.10" "xn--bcher-kva" "site--x-s3" "site-s3alias" "site--ol-s3"
each_refused DEPLOY_PREFIX "prefix is not a key prefix" "/site" "site//v1" "../other" "site/../other" "site/./v1" "site v1" "site//" 'site\v1' \
  "site"$'\n'"v1" "site?x=1" "site/*"
plan p3 DEPLOY_PREFIX="site/v1"
if [[ "$rc" != 0 ]] || ! grep -qx "target: s3://$bucket/site/v1/" "$work/p3.log"; then bad "plan with a prefix: exit $rc"; show p3
else echo "ok   plan: a prefix with or without a slash at its end names the same keys"; fi
each_refused DEPLOY_REGION "aws_region is not a region of the aws partition" "" "us_east_1" "US-EAST-1" "cn-north-1" "us-gov-west-1" \
  "us-east-1.example.com" "us-east-1/x" "us-east-1:8443" "us-east-1#" "eu-west-1"$'\n'"x" "127.0.0.1" "us-east-1 "
plan p4 DEPLOY_ROLE_ARN=; refused p4 "no role_arn" "role_arn is empty"
each_refused DEPLOY_ROLE_ARN "role_arn is not the ARN of an IAM role" "ci-helpers-fixture-deploy" "arn:aws:iam::123456789012:user/deploy" \
  "arn:aws:iam::12345:role/deploy" "arn:aws-cn:iam::123456789012:role/deploy" "arn:aws:iam::123456789012:role/" \
  "arn:aws:iam::123456789012:role/de ploy" "arn:aws:iam::123456789012:role/deploy&Action=GetCallerIdentity" "$role"$'\n'"$role"
each_refused DEPLOY_DISTRIBUTION "cloudfront_distribution_id is not a distribution ID" "e1a2b3c4d5e6f7" "d111111abcdef8.cloudfront.net" \
  "E1A2/../X" "arn:aws:cloudfront::123456789012:distribution/$dist" "E1A2B3 C4D5E6F7" "SHORT"
each_refused DEPLOY_INVALIDATION_PATHS "invalidation_paths holds a path" "index.html" "/a/*/b" "/*, images/*" "/caf$(printf '\303\251')"
each_refused DEPLOY_INVALIDATION_PATHS "invalidation_paths is empty" " , "
each_refused DEPLOY_SYNC_DELETE "sync_delete must be true or false" "yes" "1" "True"
each_refused DEPLOY_SYNC_DELETE_WHOLE_BUCKET "sync_delete_whole_bucket must be true or false" "yes" "1" "True"
each_refused DEPLOY_MAX_DELETES "max_deletes must be a whole number" "-1" "1.5" "1e3" "all" "10 0" "1000001" "99999999" "+5"
plan p8 PAYLOAD_DIR="$work/no-such"; refused p8 "no payload" "PAYLOAD_DIR is not a directory"

# A payload the pack step did not make.
deploy_env=(ACTIONS_ID_TOKEN_REQUEST_TOKEN="$rtoken" ACTIONS_ID_TOKEN_REQUEST_URL="$oidc_url")
cp_payload() { chmod -R u+w "$work/cp" 2>/dev/null || true; rm -rf "$work/cp"; cp -RP "$payload" "$work/cp"; }
both_refuse() {  # <label> <message>: plan and deploy both refuse, with no request
  plan pr PAYLOAD_DIR="$work/cp"; refused pr "plan: $1" "$2"
  run dr "$lib/aws_deploy.sh" deploy PAYLOAD_DIR="$work/cp" "${settings[@]}" DEPLOY_SYNC_DELETE=true "${deploy_env[@]}"
  refused dr "deploy: $1" "$2"
}
conf '"objects": ["keep/me.txt", "old.html"]'
cp_payload; ln -s index.html "$work/cp/link.html"; both_refuse "a symlink in the payload" "'link.html' is a symlink"
cp_payload; ln -s /etc "$work/cp/etc"; both_refuse "a symlink to a directory of the runner's" "'etc' is a symlink"
cp_payload; echo "KEY=value" > "$work/cp/.env"; both_refuse "a dot file in the payload" "'.env' starts with a dot"
cp_payload; mkdir "$work/cp/assets/.git"; both_refuse "a dot directory below the top" "'assets/.git' starts with a dot"
cp_payload; mkfifo "$work/cp/pipe"; both_refuse "a fifo in the payload" "'pipe' is not a regular file"
rm -rf "$work/cp"; mkdir -p "$work/cp/empty"; both_refuse "a payload with no file, with sync_delete" "there is no file to deploy"
if [[ "$(keys)" != "keep/me.txt old.html" ]]; then bad "an empty payload with sync_delete changed the bucket: $(keys)"
else echo "ok   an empty payload with sync_delete is refused before any request: the bucket is as it was"; fi
rm -rf "$work/cp"

# -------------------------------------------------------------------- deploy
# deploy <case> [NAME=value ...]: every setting and the request token set,
# then the overrides. The AWS_* names, the proxies and the lower-case names
# (the script's own variables) are the caller's: none may change what the
# process that deploys gets.
deploy() {
  local c="$1"; shift
  run "$c" "$lib/aws_deploy.sh" deploy PAYLOAD_DIR="$payload" "${settings[@]}" "${deploy_env[@]}" \
    AWS_ACCESS_KEY_ID=caller-key-id AWS_SECRET_ACCESS_KEY=caller-secret AWS_SESSION_TOKEN=caller-session \
    AWS_ENDPOINT_URL="http://127.0.0.1:$other_port" AWS_ENDPOINT_URL_S3="http://127.0.0.1:$other_port" \
    AWS_REGION=ap-south-1 AWS_ROLE_ARN="arn:aws:iam::999999999999:role/other" AWS_PROFILE=other \
    AWS_WEB_IDENTITY_TOKEN_FILE="$work/stdin" AWS_CONFIG_FILE="$work/stdin" AWS_CA_BUNDLE=/dev/null \
    HTTPS_PROXY="http://127.0.0.1:$other_port" https_proxy="http://127.0.0.1:$other_port" \
    HTTP_PROXY="http://127.0.0.1:$other_port" http_proxy="http://127.0.0.1:$other_port" ALL_PROXY="http://127.0.0.1:$other_port" \
    SSL_CERT_FILE=/dev/null PYTHONPATH="$work/hostile-py" PYTHONSTARTUP="$work/hostile-py/start.py" \
    'BASH_FUNC_probe%%=() { :; }' \
    oidc_token=env-token oidc_url="http://127.0.0.1:$other_port/token" api_script=/bin/false api_home=/usr py=/bin/false \
    bucket=other prefix=other region=ap-south-1 role=other delete=true distribution=EOTHER000000 paths=/other \
    payload=/ target=other files=0 here=/ "$@"
}
mkdir -p "$work/hostile-py"; echo 'open("'"$work"'/hostile-py.ran", "w").write("x")' > "$work/hostile-py/start.py"
cp "$work/hostile-py/start.py" "$work/hostile-py/sitecustomize.py"
conf
deploy d1 ACTIONS_ID_TOKEN_REQUEST_TOKEN=; refused d1 "no request token" "the job has no OIDC request token"
deploy d1b ACTIONS_ID_TOKEN_REQUEST_URL=; refused d1b "no address to ask for the OIDC token" "the job has no OIDC request token"
deploy d2 ACTIONS_ID_TOKEN_REQUEST_TOKEN=$'  \n'; refused d2 "a request token of white space" "the job has no OIDC request token"
deploy d3 ACTIONS_ID_TOKEN_REQUEST_TOKEN="first${rtoken}"$'\n'"second"; refused d3 "a request token of two lines" "holds white space, a control character"
deploy d3c ACTIONS_ID_TOKEN_REQUEST_TOKEN="tok$(printf '\303\251')n"; refused d3c "a request token that is not ASCII" "a character that is not ASCII"
deploy d4 DEPLOY_BUCKET=--help; refused d4 "a setting plan refuses, in deploy too" "bucket is not an S3 bucket name"
deploy d5 ACTIONS_ID_TOKEN_REQUEST_TOKEN= ACTIONS_RUNTIME_TOKEN="$rtoken" AWS_WEB_IDENTITY_TOKEN="$rtoken"
refused d5 "a token under a name the runner does not use for it" "the job has no OIDC request token"
for origin in "http://192.0.2.1/token?x=1" "http://localhost:$oidc_port/token?x=1" "https://user:pw$(printf '\100')127.0.0.1/token" \
    "ftp://127.0.0.1/token" "127.0.0.1:$oidc_port/token" "https://127.0.0.1:port/token" "https://[127" \
    "https://127.0.0.1:0/token" "https://127.0.0.1:65536/token"; do
  deploy d5b ACTIONS_ID_TOKEN_REQUEST_URL="$origin"
  if [[ "$rc" != 1 || -s "$work/stub.api" || -s "$work/other.api" ]] || ! grep -q "an address is not https://<host>" "$work/d5b.log"; then
    bad "the request token would go to $origin: exit $rc"; show d5b
  fi
done
echo "ok   refused: an address for the OIDC token that is not https, or plain http anywhere but 127.0.0.1, holds a login, a host that is not ASCII or a port outside 1-65535"

conf '"objects": ["keep/me.txt", "old.html", "assets/old.css"]'
deploy d6 ACTIONS_ID_TOKEN_REQUEST_TOKEN="$rtoken"$'\r\n'
want_bucket="$(python3 -c 'import json,sys; b=json.loads(sys.argv[1]); b.update({k: {"sha256": "", "type": "", "size": 0} for k in sys.argv[2:]}); print(json.dumps(b, sort_keys=True))' "$(expected "$payload")" keep/me.txt old.html assets/old.css)"
if [[ "$rc" != 0 || "$(out d6 deployed)" != true || "$(out d6 files)" != 6 || "$(out d6 uploaded)" != 6 || "$(out d6 deleted)" != 0 || -n "$(out d6 invalidation_id)" ]]; then
  bad "deploy to the stand-in: exit $rc, deployed '$(out d6 deployed)', uploaded '$(out d6 uploaded)', deleted '$(out d6 deleted)'"; show d6
elif [[ "$(objects)" != "$want_bucket" ]]; then
  bad "the bucket does not hold each file as one object with its sha256 and Content-Type, beside what was there: $(objects)"
elif [[ "$(api kinds)" != "oidc sts put put put put put put" ]]; then
  bad "the requests were: $(api kinds); expected no listing, no delete and no invalidation"
elif [[ "$(api puts)" != ".well-known/security.txt assets/app.css assets/app.js 404.html index.html latest.html" ]]; then
  bad "the uploads were in the order: $(api puts); expected the pages last"
elif [[ "$(api form)" != "Action=AssumeRoleWithWebIdentity DurationSeconds=3600 RoleArn=$role RoleSessionName=ci-helpers-aws-deploy Version=2011-06-15" ]]; then
  bad "STS was asked: $(api form)"
elif [[ -n "$(api leaks "$rtoken")" ]]; then
  bad "a secret went where it does not belong: $(api leaks "$rtoken")"
elif [[ "$(api agents)" != "ci-helpers-aws-deploy" ]]; then
  bad "the requests name the client as: $(api agents)"
elif [[ -s "$work/other.api" || -e "$work/hostile-py.ran" ]]; then
  bad "a proxy or an address of the caller's environment was used, or a Python start file of the caller's ran"
elif [[ -n "$(secrets_in "$work/d6.log" "$work/d6.out" "$work/d6.summary")" ]] || grep -q -e caller-secret -e caller-session "$work/d6.log"; then
  bad "a token or a key is in the output: $(secrets_in "$work/d6.log" "$work/d6.out" "$work/d6.summary")"
elif [[ -n "$(left_in_rt)" ]]; then
  bad "deploy left its private directory in RUNNER_TEMP"
elif ! grep -q "Deployed to \`s3://$bucket/\`: 6 file(s) uploaded, 0 key(s) deleted." "$work/d6.summary"; then
  bad "deploy wrote no summary"; cat "$work/d6.summary"
else
  echo "ok   deploy: each file one object with its Content-Type, pages last; each token and key to its one service; nothing deleted, nothing left"
fi

# sync_delete under a prefix, and an invalidation.
conf '"objects": ["keep/me.txt", "site/v1/old.html", "site/v1/assets/old.css", "site/v1/index.html", "site/v10/index.html", "site/v1.txt", "site/v1", "old.html"]'
deploy d7 DEPLOY_PREFIX=site/v1 DEPLOY_SYNC_DELETE=true DEPLOY_DISTRIBUTION="$dist" DEPLOY_INVALIDATION_PATHS="/site/v1/*, /index.html /a&b<c>"
want_bucket="$(python3 -c 'import json,sys; b=json.loads(sys.argv[1]); b.update({k: {"sha256": "", "type": "", "size": 0} for k in sys.argv[2:]}); print(json.dumps(b, sort_keys=True))' "$(expected "$payload" site/v1)" keep/me.txt site/v10/index.html site/v1.txt site/v1 old.html)"
if [[ "$rc" != 0 || "$(out d7 deployed)" != true || "$(out d7 uploaded)" != 6 || "$(out d7 deleted)" != 2 || ! "$(out d7 invalidation_id)" =~ ^ISTANDIN[0-9]+$ ]]; then
  bad "deploy with sync_delete and an invalidation: exit $rc, deleted '$(out d7 deleted)', invalidation '$(out d7 invalidation_id)'"; show d7
elif [[ "$(api deletes)" != "site/v1/assets/old.css site/v1/old.html" ]]; then
  bad "the keys deleted were: $(api deletes)"
elif [[ "$(objects)" != "$want_bucket" ]]; then
  bad "the bucket after sync_delete: $(keys)"
elif [[ "$(api kinds)" != "oidc sts put put put put put put list delete delete invalidate" ]]; then
  bad "the requests were: $(api kinds); expected every upload before the listing, the deletes and the invalidation"
elif [[ "$(api batch)" != *"<Paths><Quantity>3</Quantity><Items><Path>/site/v1/*</Path><Path>/index.html</Path><Path>/a&amp;b&lt;c&gt;</Path></Items></Paths>"* ]]; then
  bad "the invalidation batch was: $(api batch)"
elif [[ -n "$(api leaks "$rtoken")" || -n "$(secrets_in "$work/d7.log" "$work/d7.out" "$work/d7.summary")" ]]; then
  bad "a secret went where it does not belong: $(api leaks "$rtoken") $(secrets_in "$work/d7.log" "$work/d7.out" "$work/d7.summary")"
elif ! grep -q "2 key(s) deleted. CloudFront invalidation \`$(out d7 invalidation_id)\`" "$work/d7.summary"; then
  bad "deploy wrote no summary of the deletes and the invalidation"; cat "$work/d7.summary"
else
  echo "ok   deploy: sync_delete removes the keys under the prefix that are not files, and no key beside it (site/v10, site/v1.txt); the invalidation names the paths"
fi
# The same deploy with an empty prefix and no sync_delete_whole_bucket: no request.
conf '"objects": ["keep/me.txt", "old.html"]'
deploy d7b DEPLOY_SYNC_DELETE=true DEPLOY_SYNC_DELETE_WHOLE_BUCKET=false
refused d7b "deploy: sync_delete with an empty prefix and no sync_delete_whole_bucket" "would delete every key of the bucket"
if [[ "$(keys)" != "keep/me.txt old.html" ]]; then bad "that refusal changed the bucket: $(keys)"; fi
# max_deletes: one key too many deletes none; the files are uploaded.
five='"objects": ["stale/1.txt", "stale/2.txt", "stale/3.txt", "stale/4.txt", "zz.txt"]'
conf "$five"
deploy d7c DEPLOY_SYNC_DELETE=true DEPLOY_MAX_DELETES=4
if [[ "$rc" != 1 || "$(api count delete)" != 0 || "$(api count list)" != 1 || "$(out d7c deployed)" != false || "$(out d7c uploaded)" != 6 || "$(out d7c deleted)" != 0 ]] \
   || ! grep -q "would delete 5 key(s), more than max_deletes (4); nothing was deleted. The first is 'stale/1.txt'" "$work/d7c.log" \
   || [[ "$(keys)" != *"stale/1.txt stale/2.txt stale/3.txt stale/4.txt zz.txt" ]]; then
  bad "5 keys to delete with max_deletes 4: exit $rc, $(api count delete) delete(s), bucket: $(keys)"; show d7c
else
  echo "ok   deploy: one key more than max_deletes deletes none, and the message counts them and names the first"
fi
conf "$five, \"again\": 1"
deploy d7d DEPLOY_SYNC_DELETE=true DEPLOY_MAX_DELETES=5
if [[ "$rc" != 0 || "$(out d7d deleted)" != 5 || "$(objects)" != "$(expected "$payload")" ]]; then bad "5 keys to delete with max_deletes 5: exit $rc, deleted '$(out d7d deleted)'"; show d7d
else echo "ok   deploy: as many keys as max_deletes are deleted"; fi
conf '"objects": ["zz.txt"]'
deploy d7e DEPLOY_SYNC_DELETE=true DEPLOY_MAX_DELETES=0
if [[ "$rc" != 1 || "$(api count delete)" != 0 ]] || ! grep -q "more than max_deletes (0)" "$work/d7e.log"; then bad "max_deletes 0 with a key to delete: exit $rc"; show d7e; fi
conf
deploy d7f DEPLOY_SYNC_DELETE=true DEPLOY_MAX_DELETES=0
if [[ "$rc" != 0 || "$(out d7f deleted)" != 0 ]]; then bad "max_deletes 0 with nothing to delete: exit $rc"; show d7f
else echo "ok   deploy: max_deletes 0 lets a run through only when it has nothing to delete"; fi
# A listing of several pages.
many="$(python3 -c 'import json; print(json.dumps([f"stale/{i:03d}.txt" for i in range(7)] + ["zz.txt"]))')"
conf "\"objects\": $many, \"page_size\": 3"
deploy d8 DEPLOY_SYNC_DELETE=true
if [[ "$rc" != 0 || "$(out d8 deleted)" != 8 || "$(api count list)" -lt 4 || "$(objects)" != "$(expected "$payload")" ]]; then
  bad "a listing of several pages: exit $rc, deleted '$(out d8 deleted)', $(api count list) list request(s), bucket: $(keys)"; show d8
else
  echo "ok   deploy: a listing of several pages is read to its end, and the bucket then holds the payload and nothing else"
fi
conf '"objects": ["old.html", "stale/1.txt"], "list_cut": true'
deploy d9 DEPLOY_SYNC_DELETE=true
if [[ "$rc" != 1 || "$(api count delete)" != 0 || "$(out d9 deployed)" != false || "$(out d9 uploaded)" != 6 ]] || ! grep -q "the answer is cut short and names no next page" "$work/d9.log" \
   || ! grep -q "after every file was uploaded" "$work/d9.log"; then
  bad "a listing that is cut short: exit $rc, $(api count delete) delete(s)"; show d9
else
  echo "ok   deploy: a listing that cannot be read whole deletes nothing, and the step says the files are uploaded"
fi
conf '"objects": ["site/old.html"], "list_extra": "elsewhere/keep.txt"'
deploy d10 DEPLOY_SYNC_DELETE=true DEPLOY_PREFIX=site
if [[ "$rc" != 1 || "$(api count delete)" != 0 ]] || ! grep -q "the answer holds a key outside the prefix" "$work/d10.log"; then
  bad "a listing with a key outside the prefix: exit $rc, $(api count delete) delete(s)"; show d10
else
  echo "ok   deploy: a listing that names a key outside the prefix deletes nothing"
fi
conf '"objects": ["old.html"], "fail": {"put": [403, 100000]}'
deploy d11 DEPLOY_SYNC_DELETE=true DEPLOY_DISTRIBUTION="$dist"
if [[ "$rc" != 1 || "$(api kinds)" != "oidc sts put" || "$(out d11 deployed)" != false || "$(out d11 uploaded)" != 0 || "$(keys)" != "old.html" ]] \
   || ! grep -q "AWS answered 403" "$work/d11.log" || ! grep -q "s3:PutObject" "$work/d11.log" || ! grep -q "nothing was deleted" "$work/d11.log"; then
  bad "an upload AWS refuses: exit $rc, requests: $(api kinds), bucket: $(keys)"; show d11
elif [[ -n "$(secrets_in "$work/d11.log" "$work/d11.out" "$work/d11.summary")" || -n "$(left_in_rt)" ]]; then
  bad "a failed deploy left a secret in the output or its private directory"
else
  echo "ok   deploy: an upload AWS refuses stops the deploy: no listing, no delete, no invalidation"
fi
conf '"objects": ["old.html"], "fail": {"oidc": [500, 1], "sts": [503, 1], "put": [500, 2], "list": [503, 1], "delete": [500, 1], "invalidate": [502, 1]}'
deploy d12 DEPLOY_SYNC_DELETE=true DEPLOY_DISTRIBUTION="$dist"
if [[ "$rc" != 0 || "$(out d12 deployed)" != true || "$(api count put)" != 8 || "$(api count invalidate)" != 2 || "$(objects)" != "$(expected "$payload")" ]]; then
  bad "requests answered 5xx: exit $rc, requests: $(api kinds)"; show d12
else
  echo "ok   deploy: a request that is answered 5xx is tried again, each try signed anew"
fi
# An answer that repeats what it was sent: the message is printed without it.
conf '"fail": {"put": [403, 1]}, "echo": true'
deploy d11b
if [[ "$rc" != 1 ]] || ! grep -q "AWS answered 403: StandIn - \*\*\* is the session token of this request" "$work/d11b.log" \
   || [[ -n "$(secrets_in "$work/d11b.log" "$work/d11b.out" "$work/d11b.summary")" ]]; then
  bad "an answer of AWS that holds the session token: exit $rc, $(secrets_in "$work/d11b.log")"; show d11b
else
  echo "ok   deploy: a session token in an answer of AWS is blanked in the message that is printed"
fi
for code in IDPCommunicationError Throttling; do
  conf "\"fail\": {\"sts\": [400, 2]}, \"fail_code\": \"$code\""
  deploy d12c
  if [[ "$rc" != 0 || "$(api count sts)" != 3 || "$(out d12c deployed)" != true ]]; then
    bad "STS answering 400 $code twice: exit $rc, $(api count sts) request(s) to STS; expected 3 and a deploy"; show d12c
  fi
done
conf '"fail": {"sts": [400, 1]}, "fail_code": "ValidationError"'
deploy d12d
if [[ "$rc" != 1 || "$(api kinds)" != "oidc sts" ]]; then bad "STS answering another 400: exit $rc, requests: $(api kinds); expected one request to STS"; show d12d
else echo "ok   deploy: STS answering IDPCommunicationError or Throttling is asked again, any other 400 is not"; fi
conf '"fail": {"put": [500, 100000]}'
deploy d12b
if [[ "$rc" != 1 || "$(api count put)" != 4 ]] || ! grep -q "answered 500" "$work/d12b.log"; then
  bad "an upload answered 500 for good: exit $rc, $(api count put) upload request(s); expected 4"; show d12b
else
  echo "ok   deploy: a 5xx that does not end fails the deploy after four tries"
fi
for kind in oidc sts put; do
  conf "\"redirect\": {\"$kind\": \"http://127.0.0.1:$other_port/elsewhere\"}"
  deploy d13
  if [[ "$rc" != 1 || -s "$work/other.api" || "$(api count "$kind")" != 1 ]] || ! grep -q "answered a redirect (307)" "$work/d13.log"; then
    bad "a redirect on $kind: exit $rc, requests: $(api kinds), followed: $(wc -l < "$work/other.api")"; show d13
  elif [[ "$kind" == put ]] && ! grep -q "The bucket is in another region than aws_region" "$work/d13.log"; then
    bad "a redirect from S3 does not say the bucket is in another region"; show d13
  fi
done
echo "ok   deploy: a redirect is an error at each service, and no token or key is sent where it points"
conf
deploy d14 DEPLOY_ROLE_ARN="arn:aws:iam::123456789012:role/another"
if [[ "$rc" != 1 || "$(api kinds)" != "oidc sts" ]] || ! grep -q "STS answered 403: AccessDenied - Not authorized to perform sts:AssumeRoleWithWebIdentity" "$work/d14.log" \
   || ! grep -q "trust policy" "$work/d14.log"; then
  bad "a role AWS does not hand out: exit $rc, requests: $(api kinds)"; show d14
elif [[ -n "$(secrets_in "$work/d14.log" "$work/d14.out")" ]]; then
  bad "a refused role: $(secrets_in "$work/d14.log" "$work/d14.out")"
else
  echo "ok   deploy: a role STS refuses fails with its message and the trust policy to look at; S3 is not contacted"
fi
printf '{"request_token": "another", "role": "%s", "bucket": "%s"}\n' "$role" "$bucket" > "$work/stub.conf"
deploy d15
if [[ "$rc" != 1 || "$(api kinds)" != "oidc" ]] || ! grep -q "asking GitHub for the OIDC token: answered 401" "$work/d15.log"; then
  bad "a request token GitHub refuses: exit $rc, requests: $(api kinds)"; show d15
else
  echo "ok   deploy: a request token GitHub refuses fails after one request, and STS is not contacted"
fi
conf '"audience": "another-audience"'
deploy d16
if [[ "$rc" != 1 || "$(api kinds)" != "oidc sts" ]] || ! grep -q "InvalidIdentityToken - Incorrect token audience" "$work/d16.log" \
   || [[ -n "$(secrets_in "$work/d16.log")" ]]; then
  bad "an OIDC token for another audience: exit $rc"; show d16
else
  echo "ok   deploy: STS refusing the OIDC token fails the deploy with its message"
fi
conf
deploy d17 DEPLOY_BUCKET=another-bucket
if [[ "$rc" != 1 || "$(api kinds)" != "oidc sts put" ]] || ! grep -q "AWS answered 404: NoSuchBucket" "$work/d17.log"; then
  bad "a bucket that is not there: exit $rc, requests: $(api kinds)"; show d17
else
  echo "ok   deploy: a bucket that is not there fails on the first upload"
fi
conf '"fail": {"invalidate": [403, 1]}'
deploy d17b DEPLOY_DISTRIBUTION="$dist"
if [[ "$rc" != 1 || "$(out d17b deployed)" != false || "$(out d17b uploaded)" != 6 || -n "$(out d17b invalidation_id)" ]] \
   || ! grep -q "after every file was uploaded" "$work/d17b.log" || ! grep -q "cloudfront:CreateInvalidation" "$work/d17b.log"; then
  bad "an invalidation AWS refuses: exit $rc, deployed '$(out d17b deployed)', uploaded '$(out d17b uploaded)'"; show d17b
else
  echo "ok   deploy: an invalidation AWS refuses fails the step, which says the files are uploaded"
fi
conf
deploy d17c DEPLOY_DISTRIBUTION=EOTHER0000000
if [[ "$rc" != 1 ]] || ! grep -q "AWS answered 404: NoSuchDistribution" "$work/d17c.log"; then
  bad "a distribution that is not there: exit $rc"; show d17c
else
  echo "ok   deploy: a distribution that is not there fails with AWS's message"
fi
# Names that need escaping in a key, uploaded and deleted.
rm -rf "$work/odd"; mkdir -p "$work/odd/[id]"
echo one > "$work/odd/a b.txt"; echo two > "$work/odd/50%.txt"; echo three > "$work/odd/"$'\xc3\xbc'".txt"; echo four > "$work/odd/a+b&c=d.txt"
echo five > "$work/odd/[id]/page~1.js"; echo six > "$work/odd/it's (1)*.txt"
conf "\"objects\": [\"old file+1.txt\", \"$(printf '\303\244')lt.txt\", \"x/a&b=c;d.txt\", \"50%25.txt\"]"
deploy d18 PAYLOAD_DIR="$work/odd" DEPLOY_SYNC_DELETE=true
if [[ "$rc" != 0 || "$(out d18 uploaded)" != 6 || "$(out d18 deleted)" != 4 || "$(objects)" != "$(expected "$work/odd")" ]]; then
  bad "a payload and a bucket with names that need escaping: exit $rc, deleted '$(out d18 deleted)', bucket: $(keys)"; show d18
elif [[ "$(api rawputs)" != "50%25.txt %5Bid%5D/page~1.js a%20b.txt a%2Bb%26c%3Dd.txt it%27s%20%281%29%2A.txt %C3%BC.txt" ]]; then
  bad "the upload paths were: $(api rawputs)"
else
  echo "ok   deploy: a space, a percent sign, a plus and a non-ASCII letter in a key are escaped, signed, uploaded and deleted as that key"
fi
# A write that gets no clear answer. A PUT and a DELETE name their key and
# every try of the invalidation carries one CallerReference, so a write is
# tried again; when the last try gets no clear answer either, the step does
# not say it did not happen. The counts are the writes AWS answered.
invalidations() { python3 -c 'import json, sys, urllib.request; print(len(json.load(urllib.request.urlopen(f"http://127.0.0.1:{sys.argv[1]}/invalidations"))))' "$dump_port"; }
conf '"objects": ["old.html"], "drop": {"put": 1, "delete": 1, "invalidate": 1}'
deploy d19 DEPLOY_SYNC_DELETE=true DEPLOY_DISTRIBUTION="$dist"
if [[ "$rc" != 0 || "$(out d19 deployed)" != true || "$(api count put)" != 7 || "$(api count delete)" != 2 || "$(api count invalidate)" != 2 \
      || "$(objects)" != "$(expected "$payload")" || "$(out d19 uploaded)" != 6 || "$(out d19 deleted)" != 1 ]]; then
  bad "a write whose first answer is lost: exit $rc, requests: $(api kinds)"; show d19
elif [[ "$(invalidations)" != 1 ]] || ! python3 - "$work/stub.api" <<'PY'
import json, re, sys
bodies = [json.loads(l)["body"] for l in open(sys.argv[1]) if l.strip() and json.loads(l)["kind"] == "invalidate"]
sys.exit(0 if len(bodies) == 2 and bodies[0] == bodies[1] and re.search(r"<CallerReference>[^<]+</CallerReference>", bodies[0]) else 1)
PY
then
  bad "an invalidation whose first answer is lost: $(invalidations) invalidation(s) made; expected 1, both tries with one CallerReference"; show d19
else
  echo "ok   deploy: a write whose answer is lost is sent again as the same request: one object, one delete, one invalidation"
fi
for how in '"fail": {"invalidate": [503, 100000]}' '"drop": {"invalidate": 100000}'; do
  conf "$how"
  deploy d19b DEPLOY_DISTRIBUTION="$dist"
  if [[ "$rc" != 1 || "$(api count invalidate)" != 4 || "$(out d19b deployed)" != false || "$(out d19b uploaded)" != 6 || -n "$(out d19b invalidation_id)" ]] \
     || ! grep -q "AWS may have taken it" "$work/d19b.log" || ! grep -q "the invalidation got no clear answer and may have been created" "$work/d19b.log" \
     || grep -q "did not finish" "$work/d19b.log"; then
    bad "an invalidation with no clear answer ($how): exit $rc, $(api count invalidate) request(s)"; show d19b
  elif [[ "$how" == *drop* && "$(invalidations)" != 1 ]]; then
    bad "the stand-in made $(invalidations) invalidation(s) of the dropped requests; expected 1"
  fi
done
conf '"fail": {"invalidate": [200, 1]}'
deploy d19f DEPLOY_DISTRIBUTION="$dist"
if [[ "$rc" != 1 || "$(api count invalidate)" != 1 || -n "$(out d19f invalidation_id)" ]] || ! grep -q "the answer names no invalidation. CloudFront may have made one" "$work/d19f.log" \
   || ! grep -q "the invalidation got no clear answer and may have been created" "$work/d19f.log"; then
  bad "an invalidation answered 200 with no ID: exit $rc, $(api count invalidate) request(s)"; show d19f
fi
echo "ok   deploy: an invalidation that gets no answer or a 5xx four times, or a 2xx with no ID, fails the step, which says it may have been created"
# An answer nested 100000 deep is not an answer: on the invalidation a
# write may have happened, on a read the step fails. Neither is a traceback
# or the catch-all "stopped on RecursionError".
conf '"deep": ["invalidate"]'
deploy d19g DEPLOY_DISTRIBUTION="$dist"
if [[ "$rc" != 1 || "$(api count invalidate)" != 1 || -n "$(out d19g invalidation_id)" ]] || grep -q -E 'Traceback|stopped on' "$work/d19g.log" \
   || ! grep -q "the invalidation got no clear answer and may have been created" "$work/d19g.log"; then
  bad "an invalidation answered with XML nested 100000 deep: exit $rc, $(api count invalidate) request(s)"; show d19g
fi
for kind in oidc list; do
  conf "\"objects\": [\"old.html\"], \"deep\": [\"$kind\"]"
  deploy d19h DEPLOY_SYNC_DELETE=true
  if [[ "$rc" != 1 || "$(api count delete)" != 0 ]] || grep -q -E 'Traceback|stopped on' "$work/d19h.log" || ! grep -q '::error::' "$work/d19h.log"; then
    bad "a $kind read answered nested 100000 deep: exit $rc, requests: $(api kinds)"; show d19h
  fi
done
echo "ok   deploy: an answer nested 100000 deep is no answer: the invalidation may exist, a token or listing read fails cleanly"
conf '"objects": ["old.html"], "drop": {"delete": 100000}'
deploy d19c DEPLOY_SYNC_DELETE=true
if [[ "$rc" != 1 || "$(api count delete)" != 4 || "$(out d19c uploaded)" != 6 || "$(out d19c deleted)" != 0 || "$(objects)" != "$(expected "$payload")" ]] \
   || ! grep -q "one more delete got no clear answer, so that key may be gone too" "$work/d19c.log"; then
  bad "a delete with no answer: exit $rc, $(api count delete) delete(s), deleted '$(out d19c deleted)', bucket: $(keys)"; show d19c
else
  echo "ok   deploy: a delete that gets no answer four times fails the step, which says the key may be gone"
fi
# A deploy that fails part way reports the writes that were answered.
conf '"fail": {"put": [403, 100000, 2]}'
deploy d19d
if [[ "$rc" != 1 || "$(api count put)" != 3 || "$(out d19d uploaded)" != 2 || "$(out d19d deployed)" != false ]] || ! grep -q "nothing was deleted" "$work/d19d.log"; then
  bad "an upload refused after two files: exit $rc, uploaded '$(out d19d uploaded)'; expected 2"; show d19d
fi
conf '"objects": ["old/1.txt", "old/2.txt"], "fail": {"delete": [403, 100000, 1]}'
deploy d19e DEPLOY_SYNC_DELETE=true
if [[ "$rc" != 1 || "$(api count delete)" != 2 || "$(out d19e uploaded)" != 6 || "$(out d19e deleted)" != 1 || "$(keys)" != *"old/2.txt"* || "$(keys)" == *"old/1.txt"* ]] \
   || ! grep -q "after every file was uploaded" "$work/d19e.log"; then
  bad "a delete refused after one key: exit $rc, deleted '$(out d19e deleted)'; expected 1, bucket: $(keys)"; show d19e
else
  echo "ok   deploy: a deploy that fails part way reports the files and the keys AWS answered for, not 0"
fi
# An answer to a write that is too long to read is no clear answer either.
if ! python3 -I -B - "$root/scripts" > "$work/long.log" 2>&1 <<'PY'
import http.server, sys, threading
sys.path.insert(0, sys.argv[1])
import aws_s3 as a

class Long(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def answer(self):
        self.rfile.read(int(self.headers.get("content-length") or 0))
        if self.path == "/lost":
            self.close_connection = True
            return
        self.send_response(200)
        self.send_header("content-length", "64")
        self.end_headers()
        self.wfile.write(b"x" * 64)
    do_GET = do_PUT = answer

server = http.server.HTTPServer(("127.0.0.1", 0), Long)
threading.Thread(target=server.serve_forever, daemon=True).start()
a.LIMIT = 10
origin = a.Origin(f"http://127.0.0.1:{server.server_address[1]}")
errs = []
# The shell refuses these first; Origin refuses them by itself too.
for bad in ("https://s3.us-east-1.amaz\uff4fnaws.com", "https://127.0.0.1:0", "https://127.0.0.1:65536"):
    try:
        a.Origin(bad)
        errs.append(f"Origin takes {bad!a}")
    except a.Failed:
        pass
try:
    origin.call("w", "PUT", "/", dict, body=b"x", write=True)
    errs.append("a long answer to a write was taken")
except a.Unsure as exc:
    if "AWS may have taken it" not in str(exc):
        errs.append(f"the message of a long answer to a write: {exc}")
except a.Failed as exc:
    errs.append(f"a long answer to a write is not Unsure: {exc}")
try:
    origin.call("r", "GET", "/", dict)
    errs.append("a long answer to a read was taken")
except a.Unsure:
    errs.append("a long answer to a read is Unsure")
except a.Failed:
    pass
# Credentials that are too old: before the first try nothing was sent; for a
# second try, the first may have been taken.
a.time.sleep = lambda seconds: None
for lost, label in ((0, "before the first try"), (1, "for the second try")):
    calls = []

    def old_after():
        calls.append(1)
        if len(calls) > lost:
            raise a.Failed("the credentials are old.")
        return {}
    try:
        origin.call("w", "PUT", "/lost", old_after, body=b"x", write=True)
        errs.append(f"credentials too old {label}: the write was taken")
    except a.Unsure as exc:
        if not lost or str(exc) != "the credentials are old. AWS may have taken it":
            errs.append(f"credentials too old {label}: Unsure: {exc}")
    except a.Failed as exc:
        if lost:
            errs.append(f"credentials too old {label}: not Unsure: {exc}")
print("\n".join(errs))
sys.exit(1 if errs else 0)
PY
then bad "aws_s3.py on an answer that is too long, or on credentials that are too old to try again"; show long
else echo "ok   aws_s3.py: a write answered too long an answer, or not tried again for old credentials, got no clear answer; a read failed"; fi
run u1 "$script" publish
if [[ "$rc" != 2 ]]; then bad "an unknown mode: exit $rc; expected 2"; else echo "ok   an unknown mode is a usage error"; fi

# The process with the token: the real script, with a recorder in the place
# of aws_s3.py for the deploy. It shows what the script hands that process.
rec="$work/rec"; mkdir "$rec"
cp "$script" "$rec/"
cat > "$rec/aws_s3.py" <<PY
import json, os, runpy, stat, sys
if sys.argv[1] != "deploy":
    sys.argv[0] = "$root/scripts/aws_s3.py"
    runpy.run_path(sys.argv[0], run_name="__main__")
    raise SystemExit(0)
json.dump({"argv": sys.argv[1:], "env": dict(os.environ), "cwd": os.getcwd(), "stdin": sys.stdin.read(),
           "path": os.listdir(os.environ["PATH"]), "flags": [sys.flags.isolated, sys.flags.ignore_environment],
           "mode": oct(stat.S_IMODE(os.stat(os.path.dirname(os.environ["HOME"])).st_mode))},
          open("$work/rec.json", "w"))
print("uploaded=6"); print("deleted=3"); print("invalidation_id=IREC1"); print("state=done")
PY
run d20 "$rec/aws_deploy.sh" deploy PAYLOAD_DIR="$payload" "${settings[@]}" DEPLOY_PREFIX=site/ DEPLOY_SYNC_DELETE=true \
  DEPLOY_DISTRIBUTION="$dist" "${deploy_env[@]}" AWS_ACCESS_KEY_ID=caller-key-id AWS_ENDPOINT_URL=http://192.0.2.1 \
  NODE_OPTIONS=--inspect DEPLOY_OTHER=1 'BASH_FUNC_probe%%=() { :; }' oidc_token=env-token oidc_url=http://192.0.2.1 \
  api_script=/bin/false api_home=/usr py=/bin/false bucket=other region=other role=other delete=false payload=/ here=/
if [[ "$rc" != 0 || "$(out d20 deleted)" != 3 || "$(out d20 invalidation_id)" != IREC1 || "$(out d20 deployed)" != true ]]; then
  bad "deploy with the recorder: exit $rc"; show d20
elif ! python3 - "$work/rec.json" "$rtoken" "$oidc_url" "$payload" "$rt" "$bucket" "$region" "$role" "$dist" > "$work/rec.log" 2>&1 <<'PY'
import json, re, sys
r = json.load(open(sys.argv[1]))
token, url, payload, rt, bucket, region, role, dist = sys.argv[2:]
errs = []
want = ["deploy", f"payload={payload}", f"bucket={bucket}", "prefix=site", f"region={region}", f"role={role}",
        f"distribution={dist}", "paths=/*", "delete=true", "whole=true", "max=1000"]
if r["argv"] != want:
    errs.append(f"arguments: {r['argv']}")
if sorted(r["env"]) != ["ACTIONS_ID_TOKEN_REQUEST_TOKEN", "ACTIONS_ID_TOKEN_REQUEST_URL", "HOME", "LANG", "PATH", "TMPDIR"]:
    errs.append(f"environment: {sorted(r['env'])}")
if r["env"].get("ACTIONS_ID_TOKEN_REQUEST_TOKEN") != token or r["env"].get("ACTIONS_ID_TOKEN_REQUEST_URL") != url:
    errs.append("the request token or its address is not the runner's")
home = r["env"].get("HOME", "")
if not re.fullmatch(re.escape(rt) + r"/aws-deploy\.[A-Za-z0-9]+/home", home) or r["mode"] != "0o700":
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
# A process that prints its counts and then fails, or ends without saying done.
sed -i.bak 's/print("state=done")/sys.exit(1)/' "$rec/aws_s3.py"; rm "$rec/aws_s3.py.bak"
run d21 "$rec/aws_deploy.sh" deploy PAYLOAD_DIR="$payload" "${settings[@]}" "${deploy_env[@]}"
if [[ "$rc" != 1 || "$(out d21 deployed)" != false ]]; then bad "a deploy process that fails after its counts: exit $rc, deployed '$(out d21 deployed)'"; show d21
else echo "ok   deploy: a process that fails is not reported as a deploy, whatever it printed"; fi
sed -i.bak 's/sys.exit(1)/pass/' "$rec/aws_s3.py"; rm "$rec/aws_s3.py.bak"
run d22 "$rec/aws_deploy.sh" deploy PAYLOAD_DIR="$payload" "${settings[@]}" "${deploy_env[@]}"
if [[ "$rc" != 1 || "$(out d22 deployed)" != false ]]; then bad "a deploy process that ends without state=done: exit $rc, deployed '$(out d22 deployed)'"; show d22
else echo "ok   deploy: a process that exits 0 without state=done is not reported as a deploy"; fi

# aws_s3.py by itself.
args=("payload=$payload" "bucket=$bucket" "prefix=" "region=$region" "role=$role" "distribution=" "paths=/*" "delete=true" "whole=true" "max=1000")
conf '"objects": ["old.html"]'
: > "$work/stub.api"
rc=0; env -i /usr/bin/python3 -I "$lib/aws_s3.py" deploy "${args[@]}" > "$work/a5.log" 2>&1 || rc=$?
if [[ "$rc" != 1 || -s "$work/stub.api" ]] || ! grep -q "the job has no OIDC request token" "$work/a5.log"; then bad "aws_s3.py with no request token: exit $rc"; show a5
else echo "ok   aws_s3.py: no request token, no request"; fi
# Without the script's check before it: a symlink is not read, whatever it points at.
rm -rf "$work/linked"; mkdir "$work/linked"; echo x > "$work/linked/index.html"; ln -s /etc/hostname "$work/linked/host.txt"
rc=0; env -i ACTIONS_ID_TOKEN_REQUEST_TOKEN="$rtoken" ACTIONS_ID_TOKEN_REQUEST_URL="$oidc_url" /usr/bin/python3 -I "$lib/aws_s3.py" deploy "payload=$work/linked" "${args[@]:1}" > "$work/a6.log" 2>&1 || rc=$?
if [[ "$rc" != 1 || -s "$work/stub.api" ]] || ! grep -q "'host.txt' is a symlink" "$work/a6.log"; then
  bad "aws_s3.py on a payload with a symlink: exit $rc, requests: $(api kinds)"; show a6
else
  echo "ok   aws_s3.py: a symlink in the payload is not read, and nothing is sent"
fi
rm -rf "$work/none"; mkdir "$work/none"
rc=0; env -i ACTIONS_ID_TOKEN_REQUEST_TOKEN="$rtoken" ACTIONS_ID_TOKEN_REQUEST_URL="$oidc_url" /usr/bin/python3 -I "$lib/aws_s3.py" deploy "payload=$work/none" "${args[@]:1}" > "$work/a7.log" 2>&1 || rc=$?
if [[ "$rc" != 1 || -s "$work/stub.api" || "$(keys)" != "old.html" ]] || ! grep -q "there is no file to deploy" "$work/a7.log"; then
  bad "aws_s3.py with delete=true on an empty payload: exit $rc, requests: $(api kinds), bucket: $(keys)"; show a7
else
  echo "ok   aws_s3.py: an empty payload with delete=true is refused before any request, without the script's check before it"
fi
# delete=true at the top of the bucket without whole=true: no request.
rc=0; env -i ACTIONS_ID_TOKEN_REQUEST_TOKEN="$rtoken" ACTIONS_ID_TOKEN_REQUEST_URL="$oidc_url" /usr/bin/python3 -I "$lib/aws_s3.py" deploy "${args[@]:0:8}" whole=false max=1000 > "$work/a7b.log" 2>&1 || rc=$?
if [[ "$rc" != 1 || -s "$work/stub.api" || "$(keys)" != "old.html" ]] || ! grep -q "would delete every key of the bucket" "$work/a7b.log"; then
  bad "aws_s3.py with delete=true, an empty prefix and whole=false: exit $rc, requests: $(api kinds)"; show a7b
else
  echo "ok   aws_s3.py: delete=true with an empty prefix and whole=false is refused before any request, without the script's check before it"
fi
# A name that is not UTF-8: refused before any request, not a traceback.
rm -rf "$work/latin"; mkdir "$work/latin"; echo x > "$work/latin/index.html"; echo y > "$work/latin/$(printf 'caf\351.html')"
rc=0; env -i ACTIONS_ID_TOKEN_REQUEST_TOKEN="$rtoken" ACTIONS_ID_TOKEN_REQUEST_URL="$oidc_url" LANG=C.UTF-8 /usr/bin/python3 -I "$lib/aws_s3.py" deploy "payload=$work/latin" "${args[@]:1}" > "$work/a8.log" 2>&1 || rc=$?
if [[ "$rc" != 1 || -s "$work/stub.api" ]] || grep -q Traceback "$work/a8.log" || ! grep -q "is not UTF-8" "$work/a8.log"; then
  bad "aws_s3.py on a name that is not UTF-8: exit $rc, requests: $(api kinds)"; show a8
else
  echo "ok   aws_s3.py: a name that is not UTF-8 is refused before any request"
fi
# Credentials past their life: said so, before any upload or delete.
conf '"objects": ["old.html"]'
: > "$work/stub.api"
rc=0; env -i ACTIONS_ID_TOKEN_REQUEST_TOKEN="$rtoken" ACTIONS_ID_TOKEN_REQUEST_URL="$oidc_url" /usr/bin/python3 -I -B -c '
import sys
sys.path.insert(0, sys.argv[1])
import aws_s3
aws_s3.LIFETIME = -1
sys.exit(aws_s3.main(["aws_s3.py", "deploy"] + sys.argv[2:]))' "$lib" "${args[@]}" > "$work/a8b.log" 2>&1 || rc=$?
if [[ "$rc" != 1 || "$(api kinds)" != "oidc sts" || "$(keys)" != "old.html" ]] || ! grep -q "are not renewed" "$work/a8b.log"; then
  bad "credentials past their life: exit $rc, requests: $(api kinds)"; show a8b
else
  echo "ok   aws_s3.py: credentials past their life sign nothing, and the message says they are not renewed"
fi
# An answer with a document type declaration is not parsed.
if ! python3 -I -B - "$root/scripts" > "$work/a9.log" 2>&1 <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
import aws_s3 as a
bomb = b'<?xml version="1.0"?><!DOCTYPE l [<!ENTITY a "aaaaaaaaaa"><!ENTITY b "&a;&a;&a;&a;&a;&a;&a;&a;">]><ListBucketResult><Key>&b;</Key></ListBucketResult>'
try:
    a.tree(bomb)
except a.Failed:
    pass
else:
    sys.exit("an answer with a DOCTYPE was parsed")
if a.message(bomb) != "" or a.tree(b"not xml") is not None or a.first(a.tree(b"<E><Code>X</Code></E>"), "Code") != "X":
    sys.exit("tree, first or message")
a.hidden.append("s3cr3t-value")
if "s3cr3t-value" in a.clean("AWS said s3cr3t-value\x1b[31m") or "\x1b" in a.clean("a\x1bb"):
    sys.exit("clean leaves a secret or a control character")
PY
then bad "aws_s3.py on a hostile answer"; show a9
else echo "ok   aws_s3.py: an answer with a document type declaration is refused, and a message is cut to printable text with no secret"; fi
usage_is() {  # the arguments are a usage error
  rc=0; /usr/bin/python3 -I "$lib/aws_s3.py" "$@" > /dev/null 2>&1 || rc=$?
  if [[ "$rc" != 2 ]]; then bad "aws_s3.py $*: exit $rc; expected 2"; fi
}
usage_is; usage_is check; usage_is payload; usage_is deploy "payload=$payload"; usage_is publish "${args[@]}"
usage_is check "${args[@]}" extra=1
usage_is check "${args[@]:0:9}" remove=true
# A setting given twice, and one missing.
usage_is check "${args[@]:0:9}" "bucket=$bucket"
echo "ok   aws_s3.py: a usage error is exit 2"

# ------------------------------------------ functions the caller exported
fn_setup "$script"
fn_premise "$script" plan
conf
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
  # addresses in the copy.
  ws="$work/ws"; wrt="$work/wrt"; wf_sha=0123456789abcdef0123456789abcdef01234567
  mkdir -p "$ws/.ci-helpers-scripts/.git" "$wrt" "$work/hostile"
  cp -R "$root/scripts" "$ws/.ci-helpers-scripts/scripts"
  cp "$lib/aws_s3.py" "$ws/.ci-helpers-scripts/scripts/aws_s3.py"
  cp "$root/toolchain-pins.env" "$root/scanner-pins.env" "$ws/.ci-helpers-scripts/"
  echo "$wf_sha" > "$ws/.ci-helpers-scripts/.git/HEAD"
  : > "$work/iso.out"
  ( cd "$ws" && env -i PATH=/usr/bin:/bin HOME="$work/home" WF_SHA="$wf_sha" RUNNER_TEMP="$wrt" \
      GITHUB_OUTPUT="$work/iso.out" /bin/sh -e "$work/isolate.sh" ) > "$work/iso.log" 2>&1 \
    || { bad "the isolate step failed"; show iso; }
  wlib="$(out iso lib)"; lib_hash="$(out iso hash)"
  # A python3, an aws and the rest first on the step's PATH: the deploy
  # step must start none of them.
  for tool in python3 python aws node npx npm curl git; do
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
  conf
  wpack w0
  manifest="$(manifest_of w0)"
  if [[ "$rc" != 0 || ! "$(out w0 artifact)" =~ ^aws-deploy-7-2-[0-9a-f]{16}$ || "$(out w0 files)" != 6 ]] \
     || [[ "$manifest" != "$(cd "$wrt/aws-deploy-out" && sha ./payload.tar.gz)" ]]; then
    bad "the pack step on the fixture: exit $rc, artifact '$(out w0 artifact)', files '$(out w0 files)', manifest '$manifest'"; show w0
  else
    echo "ok   the workflow's pack step writes one tarball of publish_dir, its sha256 manifest and a run-specific artifact name"
  fi
  mkdir -p "$work/outside-ws"
  for dir in ../outside-ws /etc ../..; do
    wpack w0b WORKDIR="$dir"
    if [[ "$rc" == 0 || -n "$(out w0b artifact)" ]]; then bad "the pack step must refuse the working_directory '$dir': exit $rc"; show w0b; fi
  done
  echo "ok   the workflow's pack step refuses a working_directory outside the workspace and names no artifact"
  for dir in "" /etc ../.. ../../home; do
    wpack w0c PUBLISH_DIR="$dir"
    if [[ "$rc" == 0 || -n "$(out w0c artifact)" ]] || ! grep -q -e "publish_dir is empty or absolute" -e "publish_dir resolves outside the checkout" -e "publish_dir is not a directory" "$work/w0c.log"; then
      bad "the pack step must refuse the publish_dir '$dir': exit $rc"; show w0c
    fi
  done
  echo "ok   the workflow's pack step refuses a publish_dir that is empty, absolute or outside the workspace"

  # What upload-artifact and download-artifact do between the jobs.
  wpack w0e
  manifest="$(manifest_of w0e)"
  cp -R "$wrt/aws-deploy-out" "$wrt/aws-deploy-in"

  wsettings=(DEPLOY_BUCKET="$bucket" DEPLOY_PREFIX="site" DEPLOY_REGION="$region" DEPLOY_ROLE_ARN="$role"
             DEPLOY_SYNC_DELETE=true DEPLOY_SYNC_DELETE_WHOLE_BUCKET=false DEPLOY_MAX_DELETES=50
             DEPLOY_DISTRIBUTION="$dist" DEPLOY_INVALIDATION_PATHS="/*")
  wplan() {  # wplan <case> [NAME=value ...]
    local c="$1"; shift
    wstep "$c" plan MANIFEST="$manifest" "${wsettings[@]}" "$@"
  }
  wplan w1
  if [[ "$rc" != 0 || "$(out w1 files)" != 6 || "$(out w1 deployed)" != false || ! -f "$wrt/aws-deploy-payload/payload/.well-known/security.txt" ]]; then
    bad "the check step on the fixture's payload: exit $rc, files '$(out w1 files)'"; show w1
  elif [[ -s "$work/stub.api" || -s "$work/hostile.calls" ]]; then
    bad "the check step contacted something, or ran $(tr '\n' ' ' < "$work/hostile.calls")from the caller's PATH"
  else
    echo "ok   the workflow's check step verifies and unpacks the payload, reports 6 files and contacts nothing, with the request token on offer"
  fi
  wplan w2 MANIFEST="${manifest/[0-9a-f]/z}"
  if [[ "$rc" == 0 ]]; then bad "the check step accepts a manifest that is not a sha256 list"; show w2
  else echo "ok   the workflow's check step refuses a malformed manifest"; fi
  wrong="$(printf 'tampered' | sha | cut -d' ' -f1)"
  wplan w3 MANIFEST="$wrong  ./payload.tar.gz"
  if [[ "$rc" == 0 || -n "$(out w3 files)" ]]; then
    bad "the check step accepts a tarball that is not the one the build listed"; show w3
  else echo "ok   the workflow's check step refuses a tarball whose sha256 is not the manifest's"; fi
  wplan w4 DEPLOY_BUCKET="s3://$bucket"
  if [[ "$rc" != 1 ]] || ! grep -q "bucket is not an S3 bucket name" "$work/w4.log"; then
    bad "the check step must refuse a bad bucket, in a dry run too: exit $rc"; show w4
  else echo "ok   the workflow's check step refuses a bad setting before the step with the token"; fi
  wplan w4e DEPLOY_PREFIX=
  if [[ "$rc" != 1 ]] || ! grep -q "would delete every key of the bucket" "$work/w4e.log"; then
    bad "the check step must refuse sync_delete with an empty prefix and no sync_delete_whole_bucket: exit $rc"; show w4e
  else echo "ok   the workflow's check step refuses sync_delete with an empty prefix, in a dry run too"; fi

  wdeploy() {  # wdeploy <case> [NAME=value ...]
    local c="$1"; shift
    wstep "$c" dep PAYLOAD_DIR="$wrt/aws-deploy-payload/payload" "${wsettings[@]}" \
      AWS_ACCESS_KEY_ID=caller-key-id AWS_SECRET_ACCESS_KEY=caller-secret AWS_ENDPOINT_URL="http://127.0.0.1:$other_port" \
      HTTPS_PROXY="http://127.0.0.1:$other_port" HTTP_PROXY="http://127.0.0.1:$other_port" http_proxy="http://127.0.0.1:$other_port" "$@"
  }
  # A tarball that was not made by the pack step: a relative symlink, which
  # scripts/safe_untar.py unpacks, and a dot file.
  for planted in link dot; do
    rm -rf "$work/evil"; mkdir -p "$work/evil/out"; cp -RP "$payload" "$work/evil/payload"
    if [[ "$planted" == link ]]; then ln -s index.html "$work/evil/payload/copy.html"; msg="'copy.html' is a symlink"
    else echo "KEY=value" > "$work/evil/payload/.env"; msg="'.env' starts with a dot"; fi
    (cd "$work/evil" && tar -czf out/payload.tar.gz payload)
    evil="$(cd "$work/evil/out" && sha ./payload.tar.gz)"
    rm -rf "$wrt/aws-deploy-in"; cp -R "$work/evil/out" "$wrt/aws-deploy-in"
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
  rm -rf "$wrt/aws-deploy-in"; cp -R "$wrt/aws-deploy-out" "$wrt/aws-deploy-in"
  wplan w5
  : > "$work/hostile.calls"
  conf '"objects": ["site/old.html", "keep.txt"]'
  wdeploy w6
  want_bucket="$(python3 -c 'import json,sys; b=json.loads(sys.argv[1]); b["keep.txt"] = {"sha256": "", "type": "", "size": 0}; print(json.dumps(b, sort_keys=True))' "$(expected "$wrt/aws-deploy-payload/payload" site)")"
  if [[ "$rc" != 0 || "$(out w6 deployed)" != true || "$(out w6 uploaded)" != 6 || "$(out w6 deleted)" != 1 || ! "$(out w6 invalidation_id)" =~ ^ISTANDIN[0-9]+$ ]]; then
    bad "the deploy step on the fixture's payload: exit $rc, deployed '$(out w6 deployed)', deleted '$(out w6 deleted)'"; show w6
  elif [[ -s "$work/hostile.calls" ]]; then
    bad "the deploy step ran $(tr '\n' ' ' < "$work/hostile.calls")from the caller's PATH"
  elif [[ "$(objects)" != "$want_bucket" || -n "$(api leaks "$rtoken")" || -s "$work/other.api" ]]; then
    bad "the deploy step left the bucket as $(keys), or sent a secret elsewhere ($(api leaks "$rtoken")), or used an address of the step's environment"
  elif [[ -n "$(secrets_in "$work/w6.log" "$work/w6.out" "$work/w6.summary")" ]] || grep -q -F -e decoy-value -e caller-secret "$work/w6.log" "$work/w6.out" "$work/w6.summary" \
       || grep -r -q -F -e "$rtoken" "$wrt" \
       || [[ -n "$(find "$wrt" -mindepth 1 -maxdepth 1 -name 'aws-deploy.*' ! -name 'aws-deploy-*' -print -quit)" ]]; then
    bad "the deploy step: a token or a key is in the output or on disk afterwards"; show w6
  else
    echo "ok   the workflow's deploy step deploys from the clean environment with the runner's request token, starts nothing of the caller's PATH and leaves no token"
  fi
  wdeploy w7 ACTIONS_ID_TOKEN_REQUEST_TOKEN=
  if [[ "$rc" != 1 || -s "$work/stub.api" ]] || ! grep -q "the job has no OIDC request token" "$work/w7.log"; then
    bad "the deploy step with no request token: exit $rc; expected 1 and no request"; show w7
  else
    echo "ok   the workflow's deploy step with no request token fails before any request"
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
echo "ok: aws-deploy verdicts: the wiring, the signature, the payload, the refusals and a deploy to stand-in services"
