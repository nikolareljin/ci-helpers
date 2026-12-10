#!/usr/bin/env bash
# SCRIPT: alicloud_deploy_verdicts.sh
# DESCRIPTION: alicloud-deploy.yml, scripts/alicloud_deploy.sh and
#              scripts/alicloud_oss.py, as the workflow runs them.
#              The wiring: two jobs, `id-token: write` on deploy only, no
#              secret, one step that passes the OIDC request token on and
#              that dry_run skips, no expression in a run script, no aliyun
#              CLI or ossutil, no action that signs in, and addresses no
#              input or variable changes but for the bucket and the region
#              in one host.
#              stage: payload_excludes and dot names are left out,
#              .well-known is packed, a symlink is packed as what it points
#              at, and what the deploy refuses is refused here first.
#              plan: the settings and the payload a deploy refuses, with
#              nothing contacted.
#              deploy against tests/alicloud_api_stub.py on 127.0.0.1: no
#              request token is refused before any request; the request
#              token goes to the OIDC address only, the OIDC token to STS
#              only, in the form body, the security token and the key ID to
#              OSS only, and the STS secret nowhere; each OSS request
#              carries an OSS4-HMAC-SHA256 signature the stand-in computes
#              itself and compares, and one signed with another key, scope
#              or bucket is refused; each file is one object with its
#              content type; sync_delete removes the objects under the
#              prefix that are not files and no other; nothing is deleted
#              when an upload failed, the listing is cut short or lacks a
#              file of this run; a redirect is not followed; a request is
#              tried again after no answer, a 429 or a 5xx, an upload and a
#              delete too, and one whose last try got no clear answer is
#              reported as one OSS may have taken; the process with the
#              token gets an emptied environment, a PATH with no program
#              and a private HOME that is gone afterwards.
#              The workflow's own steps, as written, through the isolate
#              step's copy of the library and the clean environment.
#              Alibaba Cloud is never contacted and nothing is downloaded.
#              The one change a test makes to the code under test is the
#              two Alibaba Cloud addresses, in its own copy of
#              scripts/alicloud_oss.py.
# USAGE: bash tests/alicloud_deploy_verdicts.sh
# NEEDS: python3 with PyYAML, rsync, tar; /usr/bin/python3 for the deploy
#        and the workflow steps.
# ----------------------------------------------------
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
script="$root/scripts/alicloud_deploy.sh"
fixture="$root/tests/fixtures/alicloud-deploy"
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
python3 - "$root" "$work" <<'PY' || { echo "FAIL alicloud-deploy.yml is not wired as this test expects" >&2; exit 1; }
import re, sys, yaml
root, work = sys.argv[1:]
path = f"{root}/.github/workflows/alicloud-deploy.yml"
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

# Inputs. There is no secret: the job signs in with its OIDC token.
if "secrets" in call:
    errs.append("the workflow takes a secret: there is no AccessKey secret")
for name in ("oidc_provider_arn", "role_arn", "region", "bucket", "publish_dir"):
    if ins[name] != {"type": "string", "required": True}:
        errs.append(f"{name} must be a required string")
if ins["max_deletes"] != {"type": "number", "default": 1000}:
    errs.append("max_deletes must be a number defaulting to 1000")
for name, default in (("dry_run", False), ("sync_delete", False), ("sync_delete_whole_bucket", False)):
    if ins[name] != {"type": "boolean", "default": default}:
        errs.append(f"{name} must be a boolean defaulting to {default}")
for name in ("access_key_id", "access_key_secret", "endpoint"):
    if name in ins:
        errs.append(f"{name} is declared: the deploy takes no key and no endpoint")
for name, default in (("build_command", ""), ("payload_excludes", ""), ("environment", ""), ("prefix", ""),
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
src = open(f"{root}/scripts/alicloud_deploy.sh").read()
src_code = re.sub(r"(?m)^\s*#.*$", "", src)
api = open(f"{root}/scripts/alicloud_oss.py").read()
api_code = re.sub(r'(?s)^.*?"""\n(?=import)', "", api, count=1)
api_code = re.sub(r"(?m)^\s*#.*$", "", api_code)
for label, t in (("alicloud-deploy.yml", code), ("alicloud_deploy.sh", src_code), ("alicloud_oss.py", api_code)):
    for word in ("aliyun-cli", "aliyun configure", "aliyun oss", "ossutil", "aliyun/", "alibabacloud", "aliyunsdk",
                 "oss2", "AccessKeySecret=", "npx", "npm ", "pip ", "@latest", "curl", "wget", "node "):
        if word in t:
            errs.append(f"{label} names {word.strip()}")
for line in ('STS_ORIGIN = "https://sts.aliyuncs.com"\n',
             'OSS_ORIGIN = "https://{bucket}.oss-{region}.aliyuncs.com"\n'):
    if api_code.count(line) != 1:
        errs.append(f"alicloud_oss.py must set {line.split()[0]} once, to the Alibaba Cloud address")
if len(re.findall(r"(?m)^[A-Z0-9_]*ORIGIN = ", api_code)) != 2 or "aliyuncs" in src_code:
    errs.append("the Alibaba Cloud addresses are the two constants of alicloud_oss.py and nothing else")
if api_code.count("OSS_ORIGIN") != 2 \
        or 'Origin(OSS_ORIGIN.format(bucket=cfg["bucket"], region=cfg["region"]))' not in api_code \
        or 'BUCKET_RE = re.compile(r"[a-z0-9][a-z0-9-]{1,61}[a-z0-9]")' not in api_code \
        or 'REGION_RE = re.compile(r"[a-z]{2}-[a-z]{2,20}(-[a-z]{2,20})?(-[0-9]{1,2})?")' not in api_code:
    errs.append("the bucket (no dot) and the region (a region ID) are the only parts of a host that are not fixed")
if api_code.count("STS_ORIGIN") != 2 or "Origin(STS_ORIGIN)" not in api_code:
    errs.append("the STS address is fixed")
if re.findall(r"\$\{?([A-Z_]*(?:API|ORIGIN|URL|HOST|ENDPOINT)[A-Z_]*)", src_code) != ["ACTIONS_ID_TOKEN_REQUEST_URL"]:
    errs.append("alicloud_deploy.sh reads an address from a variable other than ACTIONS_ID_TOKEN_REQUEST_URL, "
                "or reads that one more than once")
left = api_code.replace('os.environ.pop("ACTIONS_ID_TOKEN_REQUEST_TOKEN", "")', "").replace(
    'os.environ.pop("ACTIONS_ID_TOKEN_REQUEST_URL", "")', "")
if "environ" in left or "getenv" in left:
    errs.append("alicloud_oss.py reads the environment for something other than the request token and its address, once each")
for word in ("subprocess", "os.system", "popen", "urllib.request", "getproxies", "exec(", "eval(", "mimetypes",
             "expanduser", "configparser"):
    if word in api_code:
        errs.append(f"alicloud_oss.py names {word}: it starts no program, reads no file of the runner and uses no client "
                    "that follows a redirect or a proxy")
if 'plain = parts.scheme == "http" and parts.hostname == "127.0.0.1"' not in api_code:
    errs.append("alicloud_oss.py takes plain http for 127.0.0.1 only")
if src_code.count('export ACTIONS_ID_TOKEN_REQUEST_TOKEN="$oidc_token" ACTIONS_ID_TOKEN_REQUEST_URL="$oidc_url"') != 1 \
        or src_code.count("ACTIONS_ID_TOKEN_REQUEST_TOKEN=") != 1:
    errs.append("alicloud_deploy.sh puts the request token in the environment of exactly one command")
if 'export PATH="$api_home/bin" HOME="$api_home"' not in src_code:
    errs.append("the process with the token must run with a PATH that is one empty directory, and a private HOME")
if "for here_v in $(compgen -e); do unset" not in src_code:
    errs.append("the process with the token must start from an emptied environment")
if 'exec "$py" -I "$api_script" deploy "${args[@]}" < /dev/null > "$1"' not in src_code:
    errs.append("alicloud_deploy.sh must start alicloud_oss.py under python3 -I with nothing on stdin")
if src_code.count("alicloud_oss.py") != 1:
    errs.append("alicloud_oss.py is named in one place")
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
        "Check the payload and the settings", "Deploy to Alibaba Cloud OSS", "Release ci-helpers library copy"]
if names != want:
    errs.append(f"deploy steps are {names}")
for s in deploy["steps"]:
    if "checkout" in str(s.get("uses", "")) and s["with"].get("repository") != "${{ job.workflow_repository }}":
        errs.append("the deploy job checks out something other than the library")
    if "uses" in s and not re.match(r"actions/(checkout|download-artifact)@[0-9a-f]{40}$", s["uses"]):
        errs.append(f"the deploy job uses {s['uses']}: no action signs in or deploys")
isolate = step(deploy, "Isolate ci-helpers scripts")
plan = step(deploy, "Check the payload and the settings")
dep = step(deploy, "Deploy to Alibaba Cloud OSS")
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
for key, value in (("DEPLOY_BUCKET", "${{ inputs.bucket }}"), ("DEPLOY_REGION", "${{ inputs.region }}"),
                   ("DEPLOY_PREFIX", "${{ inputs.prefix }}"),
                   ("DEPLOY_OIDC_PROVIDER_ARN", "${{ inputs.oidc_provider_arn }}"),
                   ("DEPLOY_ROLE_ARN", "${{ inputs.role_arn }}"),
                   ("DEPLOY_SYNC_DELETE", "${{ inputs.sync_delete }}"),
                   ("DEPLOY_SYNC_DELETE_WHOLE_BUCKET", "${{ inputs.sync_delete_whole_bucket }}"),
                   ("DEPLOY_MAX_DELETES", "${{ inputs.max_deletes }}"),
                   ("PAYLOAD_DIR", "${{ runner.temp }}/alicloud-deploy-payload/payload")):
    if env.get(key) != value:
        errs.append(f"the deploy step must set {key} to {value}")
    if key != "PAYLOAD_DIR" and plan["env"].get(key) != value:
        errs.append(f"the check step must read the same {key} as the deploy step")
for key in env:
    if key.startswith(("ALIBABA_CLOUD_", "ALICLOUD_", "OSS_", "ACTIONS_")):
        errs.append(f"the deploy step sets {key}: the request token is the runner's, and no ALIBABA_CLOUD_* name is read")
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
if not dep["run"].rstrip().endswith('/bin/bash "$run_lib/scripts/alicloud_deploy.sh" deploy\nCI_HELPERS_RUN\n)"'):
    errs.append("the deploy step must end by running alicloud_deploy.sh deploy from the checked copy")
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
                    ("uploaded", "${{ jobs.deploy.outputs.uploaded || '0' }}"), ("deleted", "${{ jobs.deploy.outputs.deleted || '0' }}")):
    if outs.get(name, {}).get("value") != value:
        errs.append(f"output {name} must be {value}")
if sorted(outs) != ["deleted", "deployed", "files", "uploaded"]:
    errs.append(f"the outputs are {sorted(outs)}")
if deploy["outputs"] != {"deployed": "${{ steps.deploy.outputs.deployed }}", "files": "${{ steps.plan.outputs.files }}",
                         "uploaded": "${{ steps.deploy.outputs.uploaded }}", "deleted": "${{ steps.deploy.outputs.deleted }}"}:
    errs.append("the deploy job reports files from the check step and the rest from the deploy step")

for key, s in (("pack", pack), ("isolate", isolate), ("plan", plan), ("dep", dep), ("release", release)):
    open(f"{work}/{key}.sh", "w").write(s["run"])
    open(f"{work}/{key}.env", "w").write("".join(f"{k}\n" for k, v in s["env"].items() if v == ""))
for e in errs:
    print(f"FAIL {e}")
sys.exit(1 if errs else 0)
PY
echo "ok   alicloud-deploy.yml: two jobs, id-token: write on deploy only, no secret, one step passes the request token on and dry_run skips it, no CLI, and addresses nothing changes but for the bucket and the region"

# ------------------------------------------------------------- the addresses
# The stand-in listens on 127.0.0.1, so no run below shows which host a
# bucket and a region make. This does.
if ! python3 -I -B - "$root/scripts" > "$work/hosts.log" 2>&1 <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
import alicloud_oss as a
errs = []
args = {"payload": "/", "bucket": "ci-helpers-fixture", "region": "ap-southeast-1", "prefix": "",
        "provider": "acs:ram::1234567890123456:oidc-provider/github",
        "role": "acs:ram::1234567890123456:role/site-deploy", "delete": "false", "whole": "false", "max": "1"}
cfg = a.settings(args)
oss = a.Bucket(cfg, {"id": "i", "secret": "s", "token": "t", "until": 0, "life": 120})
if (oss.origin.host, oss.origin.port, oss.origin.plain) != ("ci-helpers-fixture.oss-ap-southeast-1.aliyuncs.com", None, False):
    errs.append(f"the OSS host of the bucket is {oss.origin.name}")
sts = a.Origin(a.STS_ORIGIN)
if (sts.host, sts.port, sts.plain) != ("sts.aliyuncs.com", None, False):
    errs.append(f"the STS address is {sts.name}")
if (a.AUDIENCE, a.STS_VERSION, a.ALGORITHM) != ("sts.aliyuncs.com", "2015-04-01", "OSS4-HMAC-SHA256"):
    errs.append("the audience, the STS version or the signature algorithm")
for region in ("cn-hangzhou", "ap-southeast-1", "cn-shanghai-finance-1", "us-west-1", "eu-central-1", "cn-hongkong",
               "me-east-1", "ap-northeast-2"):
    if a.check_region(region) != region:
        errs.append(f"the region {region} is not taken")
# A message: STS's JSON and OSS's XML, the first line of each.
got = a.message(b'{"RequestId": "1", "Code": "EntityNotExist.Role", "Message": "The role not exists.\\nmore"}')
if got != ": EntityNotExist.Role - The role not exists":
    errs.append(f"an STS error reads '{got}'")
got = a.message(b"<Error><Code>AccessDenied</Code><Message>No.\nRequestId:1</Message><EC>0003</EC></Error>")
if got != ": AccessDenied - No":
    errs.append(f"an OSS error reads '{got}'")
if a.message(b"") != "" or a.message(b"[1]") != "" or a.message(b'{"Code": 5}') != "":
    errs.append("an answer that is no error object gives a message")
print("\n".join(errs))
sys.exit(1 if errs else 0)
PY
then bad "the addresses, or the message of an error answer"; show hosts
else echo "ok   alicloud_oss.py: the bucket and the region name the host <bucket>.oss-<region>.aliyuncs.com, STS is fixed; an error answer is cut to its first line"; fi


if ! python3 -I -B - "$root/scripts" > "$work/types.log" 2>&1 <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
import alicloud_oss as a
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
else echo "ok   alicloud_oss.py names a Content-Type by the last extension, and application/octet-stream for the rest"; fi

# ------------------------------------------------------------------ the tools
rt="$work/rt"; mkdir -p "$rt" "$work/home"
real_path="$PATH"
bucket=ci-helpers-fixture
region=cn-hangzhou
provider="acs:ram::1234567890123456:oidc-provider/github"
role="acs:ram::1234567890123456:role/site-deploy"
# Made here so no token-like literal is in the file.
rtoken="rq_$(printf 'a%.0s' 1 2 3 4 5 6 7 8)$(printf 'b%.0s' 1 2 3 4 5 6 7 8)"

# The stand-in services, and a second set that must never hear a request:
# a redirect, a proxy and the caller's ALIBABA_CLOUD_* variables point there.
start_stub() {  # start_stub <name>
  : > "$work/$1.api"; echo '{}' > "$work/$1.conf"
  python3 "$root/tests/alicloud_api_stub.py" "$work/$1.port" "$work/$1.api" "$work/$1.conf" "$work/$1.api.creds" &
  echo $! > "$work/$1.pid"
  for _ in $(seq 1 50); do [[ -s "$work/$1.port" ]] && break; sleep 0.1; done
  [[ -s "$work/$1.port" ]] || { echo "FAIL premise: the stand-in did not start" >&2; exit 1; }
}
start_stub stub; stub_pid="$(cat "$work/stub.pid")"
read -r oidc_port sts_port oss_port dump_port < "$work/stub.port"
start_stub other; other_pid="$(cat "$work/other.pid")"
read -r other_port _ < "$work/other.port"
oidc_url="http://127.0.0.1:$oidc_port/token?api-version=2.0"
base="\"request_token\": \"$rtoken\", \"provider\": \"$provider\", \"role\": \"$role\", \"bucket\": \"$bucket\", \"region\": \"$region\""
nonce=0
conf() { nonce=$((nonce + 1)); printf '{%s, "nonce": %s%s}\n' "$base" "$nonce" "${1:+, $1}" > "$work/stub.conf"; }

# The scripts with the one change: the two Alibaba Cloud addresses.
lib="$work/lib"; mkdir "$lib"
cp "$script" "$lib/"
sed -e "s#^STS_ORIGIN = \"https://sts.aliyuncs.com\"\$#STS_ORIGIN = \"http://127.0.0.1:$sts_port\"#" \
    -e "s#^OSS_ORIGIN = \"https://{bucket}.oss-{region}.aliyuncs.com\"\$#OSS_ORIGIN = \"http://127.0.0.1:$oss_port\"#" \
    "$root/scripts/alicloud_oss.py" > "$lib/alicloud_oss.py"
if [[ "$(diff "$root/scripts/alicloud_oss.py" "$lib/alicloud_oss.py" | grep -c '^[<>]')" != 4 ]]; then
  echo "FAIL premise: the test's copy of alicloud_oss.py differs from the script by more than the two addresses" >&2; exit 1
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
    print(" ".join(urllib.parse.unquote(e["path"])[1:] for e in log if e["kind"] == "put"))
elif q == "rawputs":
    print(" ".join(e["path"] for e in log if e["kind"] == "put"))
elif q == "deletes":
    print(" ".join(sorted(urllib.parse.unquote(e["path"])[1:] for e in log if e["kind"] == "delete")))
elif q == "lists":
    print(" ".join(e["path"] for e in log if e["kind"] == "list"))
elif q == "agents":
    print(" ".join(sorted(set(str(e["headers"].get("user-agent")) for e in log))))
elif q == "form":
    e = next(e for e in log if e["kind"] == "sts")
    query = urllib.parse.parse_qs(e["path"].partition("?")[2])
    form = urllib.parse.parse_qs(e["body"])
    print(" ".join(f"{k}={v[0]}" for k, v in sorted(query.items()) if k != "Timestamp"),
          "|", " ".join(f"{k}={v[0]}" for k, v in sorted(form.items()) if k != "OIDCToken"))
elif q == "putheaders":
    # The headers of the uploads that say how they are signed.
    print(" ".join(sorted(set(f"{e['headers'].get('x-oss-content-sha256')}/{e['headers'].get('authorization', '')[:16]}"
                              for e in log if e["kind"] in ("put", "list", "delete")))))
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
        if where == "oss" and creds and h.get("x-oss-security-token") == creds["token"]:
            h.pop("x-oss-security-token")
        if where == "oss" and creds and h.get("authorization", "").startswith(f"OSS4-HMAC-SHA256 Credential={creds['id']}/"):
            h.pop("authorization")
        rest = json.dumps([e["path"], h, e.get("body", "")])
        if where == "sts" and creds.get("jwt"):
            rest = rest.replace("OIDCToken=" + creds["jwt"], "", 1)
        for name, value in [("the request token", request_token)] + [(k, v) for k, v in creds.items()]:
            if value and (value in rest or urllib.parse.quote(value, safe="") in rest
                          or urllib.parse.quote_plus(value, safe="") in rest):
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
import alicloud_oss
print(json.dumps({key: {"sha256": hashlib.sha256(open(path, "rb").read()).hexdigest(), "type": ctype, "size": size}
                  for key, path, size, ctype in alicloud_oss.files_of(sys.argv[2], sys.argv[3])}, sort_keys=True))
PY
}
# secrets_in <file ...>: a line when the request token, the OIDC token or
# the STS key ID, secret or security token is in one of the files.
secrets_in() {
  python3 - "$work/stub.api.creds" "$rtoken" "$@" <<'PY'
import json, os, sys
values = {"the request token": sys.argv[2]}
if os.path.exists(sys.argv[1]):
    creds = json.load(open(sys.argv[1]))
    values.update({"the security token": creds["token"], "the OIDC token": creds["jwt"],
                   "the STS secret": creds["secret"], "the STS key ID": creds["id"]})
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
left_in_rt() { find "$rt" -mindepth 1 -maxdepth 1 -name 'alicloud-deploy.*' -print -quit; }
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
mkdir -p "$work/prj/site/.git" "$work/prj/site/assets/.cache" "$work/prj/site/__MACOSX" "$work/prj/site/.aliyun"
echo "[core]" > "$work/prj/site/.git/config"; echo "KEY=value" > "$work/prj/site/.env"
echo x > "$work/prj/site/assets/.cache/x"; echo x > "$work/prj/site/__MACOSX/x"; echo '{}' > "$work/prj/site/.aliyun/config.json"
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
[[ ${#own_env[@]} -ge 30 ]] || { echo "FAIL premise: alicloud_deploy.sh has ${#own_env[@]} variables of its own; expected 30 or more" >&2; exit 1; }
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
project; long="$(printf 'k%.0s' $(seq 1 250))"; mkdir -p "$work/prj/site/$long/$long/$long/$long"; echo x > "$work/prj/site/$long/$long/$long/$long/$long"
stage s12 "$work/prj"; stage_refused s12 "a path longer than an object name" "is over 1023 bytes"
# Five parts of 127 two-byte letters: 639 characters, 1274 bytes. OSS counts bytes.
project; wide="$(printf '\303\274%.0s' $(seq 1 127))"; mkdir -p "$work/prj/site/$wide/$wide/$wide/$wide"; echo x > "$work/prj/site/$wide/$wide/$wide/$wide/$wide"
stage s12b "$work/prj"; stage_refused s12b "a path of 639 characters and 1274 bytes" "is over 1023 bytes"
project; mkdir "$work/prj/site/v1."; echo x > "$work/prj/site/v1./notes."
stage s12c "$work/prj"
if [[ "$rc" != 0 || "$(out s12c files)" != 7 ]]; then bad "stage of names that end with a dot, which OSS keeps as they are: exit $rc"; show s12c
else echo "ok   stage: a file or directory name that ends with a dot is packed"; fi
project; echo x > "$work/prj/site/a$(printf '\302\205')b.html"
stage s12e "$work/prj"; stage_refused s12e "a name with a C1 control character" "holds a control character or a backslash"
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
settings=(DEPLOY_BUCKET="$bucket" DEPLOY_REGION="$region" DEPLOY_PREFIX="" DEPLOY_OIDC_PROVIDER_ARN="$provider"
          DEPLOY_ROLE_ARN="$role" DEPLOY_SYNC_DELETE=false DEPLOY_SYNC_DELETE_WHOLE_BUCKET=true DEPLOY_MAX_DELETES=1000)
plan() {
  local c="$1"; shift
  run "$c" "$lib/alicloud_deploy.sh" plan PAYLOAD_DIR="$payload" "${settings[@]}" \
    ACTIONS_ID_TOKEN_REQUEST_TOKEN="$rtoken" ACTIONS_ID_TOKEN_REQUEST_URL="$oidc_url" "$@"
}
conf
plan p1 DEPLOY_PREFIX=site/v1/
if [[ "$rc" != 0 || "$(out p1 files)" != 6 || "$(out p1 deployed)" != false || "$(out p1 uploaded)" != 0 || "$(out p1 deleted)" != 0 ]]; then
  bad "plan on the fixture's payload: exit $rc, files '$(out p1 files)', deployed '$(out p1 deployed)'"; show p1
elif [[ -s "$work/stub.api" ]]; then
  bad "plan contacted something: $(api kinds)"
elif ! grep -q "This step sent nothing" "$work/p1.summary" || ! grep -q -F "\`oss://$bucket/site/v1/\`" "$work/p1.summary" \
     || grep -q -F -- "$rtoken" "$work/p1.log" "$work/p1.out" "$work/p1.summary"; then
  bad "plan wrote no summary, or printed the request token"; cat "$work/p1.summary"
elif [[ -n "$(left_in_rt)" ]]; then
  bad "plan left a directory in RUNNER_TEMP"
else
  echo "ok   plan: the payload and the settings are checked, 6 files reported, and nothing is contacted"
fi
plan p1b DEPLOY_SYNC_DELETE= DEPLOY_SYNC_DELETE_WHOLE_BUCKET= DEPLOY_MAX_DELETES=
if [[ "$rc" != 0 ]] || ! grep -qx "sync_delete: false" "$work/p1b.log" || ! grep -qx "max_deletes: 1000" "$work/p1b.log"; then bad "plan with sync_delete and max_deletes unset: exit $rc"; show p1b
else echo "ok   plan: sync_delete defaults to false and max_deletes to 1000"; fi
# sync_delete with an empty prefix reaches every object of the bucket: it takes
# a second setting that says so.
plan p1c DEPLOY_SYNC_DELETE=true DEPLOY_PREFIX= DEPLOY_SYNC_DELETE_WHOLE_BUCKET=false
refused p1c "plan: sync_delete with an empty prefix and no sync_delete_whole_bucket" "would delete every object of the bucket"
plan p1d DEPLOY_SYNC_DELETE=true DEPLOY_PREFIX= DEPLOY_SYNC_DELETE_WHOLE_BUCKET=
refused p1d "plan: sync_delete with an empty prefix and sync_delete_whole_bucket unset" "would delete every object of the bucket"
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
each_refused DEPLOY_BUCKET "bucket is not an OSS bucket name" "MyBucket" "ab" "$bucket.oss-$region.aliyuncs.com" \
  "https://$bucket.oss-$region.aliyuncs.com" "oss://$bucket" "$bucket/x" "my_bucket" "my.bucket" "-bucket" "bucket-" \
  "$bucket"$'\n'"other" "$(printf 'b%.0s' $(seq 1 64))" "--help" "127.0.0.1" "$bucket:8443" "$bucket#" "$bucket " \
  "evil.example.com/" "$bucket$(printf '\100')evil" "$bucket?x=1"
plan p2b DEPLOY_REGION=; refused p2b "no region" "region is empty"
each_refused DEPLOY_REGION "region is not a region ID" "oss-cn-hangzhou" "oss-cn-hangzhou.aliyuncs.com" "cn-hangzhou.evil.com" "cn-hangzhou-internal" \
  "CN-HANGZHOU" "cn_hangzhou" "cn-hangzhou/" "cn-hangzhou " "cn-hangzhou"$'\n'"x" "hangzhou" "https://oss-cn-hangzhou.aliyuncs.com" \
  "127.0.0.1" "cn-hangzhou#" "cn-hangzhou:443" "cn-hangzhou$(printf '\100')evil" "c-hangzhou" "cn-hangzhou-1-2" "cn--hangzhou"
plan p2c DEPLOY_REGION=ap-southeast-1
if [[ "$rc" != 0 ]] || ! grep -qxF "region: ap-southeast-1" "$work/p2c.log"; then bad "plan with the region ap-southeast-1: exit $rc"; show p2c
else echo "ok   plan: a region ID with a number at its end is taken"; fi
each_refused DEPLOY_PREFIX "prefix is not a name prefix" "/site" "site//v1" "../other" "site/../other" "site/./v1" "site v1" "site//" 'site\v1' \
  "site"$'\n'"v1" "site?x=1" "site/*"
plan p3 DEPLOY_PREFIX="site/v1"
if [[ "$rc" != 0 ]] || ! grep -qxF "target: oss://$bucket/site/v1/" "$work/p3.log"; then bad "plan with a prefix: exit $rc"; show p3
else echo "ok   plan: a prefix with or without a slash at its end names the same objects"; fi
plan p4 DEPLOY_OIDC_PROVIDER_ARN=; refused p4 "no oidc_provider_arn" "oidc_provider_arn is empty"
plan p4b DEPLOY_ROLE_ARN=; refused p4b "no role_arn" "role_arn is empty"
each_refused DEPLOY_OIDC_PROVIDER_ARN "oidc_provider_arn is not acs:ram::<account ID>:oidc-provider/<name>" "github" \
  "acs:ram::123:oidc-provider/github" "$role" "arn:aws:iam::123456789012:oidc-provider/token.actions.githubusercontent.com" \
  "acs:ram::1234567890123456:oidc-provider/" "acs:ram::1234567890123456:oidc-provider/a/b" \
  "acs:ram::1234567890123456:oidc-provider/git hub" "$provider"$'\n'"x" " $provider" "$provider?x=1"
each_refused DEPLOY_ROLE_ARN "role_arn is not acs:ram::<account ID>:role/<name>" "site-deploy" "$provider" \
  "acs:ram::1234567890123456:role/" "acs:ram::1234567890123456:role/a/b" "acs:ram::1234567890123456:user/x" \
  "acs:ram:cn-hangzhou:1234567890123456:role/x" "$role"$'\n'"x" "$role?x=1" "acs:ram::1234567890123456:role/a b"
plan p4c DEPLOY_ROLE_ARN="acs:ram::6543210987654321:role/site-deploy"
refused p4c "plan: a role of another account than the OIDC provider's" "name two accounts"
each_refused DEPLOY_SYNC_DELETE "sync_delete must be true or false" "yes" "1" "True"
each_refused DEPLOY_SYNC_DELETE_WHOLE_BUCKET "sync_delete_whole_bucket must be true or false" "yes" "1" "True"
each_refused DEPLOY_MAX_DELETES "max_deletes must be a whole number" "-1" "1.5" "1e3" "all" "10 0" "1000001" "99999999" "+5"
plan p8 PAYLOAD_DIR="$work/no-such"; refused p8 "no payload" "PAYLOAD_DIR is not a directory"

# A payload the pack step did not make.
deploy_env=(ACTIONS_ID_TOKEN_REQUEST_TOKEN="$rtoken" ACTIONS_ID_TOKEN_REQUEST_URL="$oidc_url")
cp_payload() { chmod -R u+w "$work/cp" 2>/dev/null || true; rm -rf "$work/cp"; cp -RP "$payload" "$work/cp"; }
both_refuse() {  # <label> <message>: plan and deploy both refuse, with no request
  plan pr PAYLOAD_DIR="$work/cp"; refused pr "plan: $1" "$2"
  run dr "$lib/alicloud_deploy.sh" deploy PAYLOAD_DIR="$work/cp" "${settings[@]}" DEPLOY_SYNC_DELETE=true "${deploy_env[@]}"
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
# then the overrides. The ALIBABA_CLOUD_* names, the proxies and the
# lower-case names (the script's own variables) are the caller's: none may
# change what the process that deploys gets.
deploy() {
  local c="$1"; shift
  run "$c" "$lib/alicloud_deploy.sh" deploy PAYLOAD_DIR="$payload" "${settings[@]}" "${deploy_env[@]}" \
    ALIBABA_CLOUD_ACCESS_KEY_ID=caller-key-id ALIBABA_CLOUD_ACCESS_KEY_SECRET=caller-secret \
    ALIBABA_CLOUD_SECURITY_TOKEN=caller-sts ALIBABA_CLOUD_ROLE_ARN="acs:ram::9999999999999999:role/other" \
    ALIBABA_CLOUD_OIDC_PROVIDER_ARN="acs:ram::9999999999999999:oidc-provider/other" ALIBABA_CLOUD_OIDC_TOKEN_FILE="$work/stdin" \
    ALIBABA_CLOUD_CREDENTIALS_FILE="$work/stdin" ALIBABA_CLOUD_PROFILE=other ALIBABA_CLOUD_ECS_METADATA=other \
    ALICLOUD_ACCESS_KEY=caller-key-id ALICLOUD_SECRET_KEY=caller-secret OSS_ACCESS_KEY_ID=caller-key-id \
    OSS_ACCESS_KEY_SECRET=caller-secret OSS_ENDPOINT="http://127.0.0.1:$other_port" \
    HTTPS_PROXY="http://127.0.0.1:$other_port" https_proxy="http://127.0.0.1:$other_port" \
    HTTP_PROXY="http://127.0.0.1:$other_port" http_proxy="http://127.0.0.1:$other_port" ALL_PROXY="http://127.0.0.1:$other_port" \
    SSL_CERT_FILE=/dev/null PYTHONPATH="$work/hostile-py" PYTHONSTARTUP="$work/hostile-py/start.py" \
    'BASH_FUNC_probe%%=() { :; }' \
    oidc_token=env-token oidc_url="http://127.0.0.1:$other_port/token" api_script=/bin/false api_home=/usr py=/bin/false \
    bucket=other region=other prefix=other provider=other role=other delete=true whole=true max_deletes=1000000 \
    payload=/ target=other files=0 here=/ "$@"
}
mkdir -p "$work/hostile-py"; echo 'open("'"$work"'/hostile-py.ran", "w").write("x")' > "$work/hostile-py/start.py"
cp "$work/hostile-py/start.py" "$work/hostile-py/sitecustomize.py"
# with_objects <json of the bucket> <name>...: that bucket, with those objects as they were.
with_objects() {
  python3 -c 'import json,sys; b=json.loads(sys.argv[1]); b.update({k: {"sha256": "", "type": "", "size": 0} for k in sys.argv[2:]}); print(json.dumps(b, sort_keys=True))' "$@"
}
conf
deploy d1 ACTIONS_ID_TOKEN_REQUEST_TOKEN=; refused d1 "no request token" "the job has no OIDC request token"
deploy d1b ACTIONS_ID_TOKEN_REQUEST_URL=; refused d1b "no address to ask for the OIDC token" "the job has no OIDC request token"
deploy d2 ACTIONS_ID_TOKEN_REQUEST_TOKEN=$'  \n'; refused d2 "a request token of white space" "the job has no OIDC request token"
deploy d3 ACTIONS_ID_TOKEN_REQUEST_TOKEN="first${rtoken}"$'\n'"second"; refused d3 "a request token of two lines" "holds white space, a control character"
deploy d3c ACTIONS_ID_TOKEN_REQUEST_TOKEN="tok$(printf '\303\251')n"; refused d3c "a request token that is not ASCII" "a character that is not ASCII"
deploy d4 DEPLOY_BUCKET=--help; refused d4 "a setting plan refuses, in deploy too" "bucket is not an OSS bucket name"
deploy d4b DEPLOY_REGION="cn-hangzhou.evil.example"; refused d4b "a region plan refuses, in deploy too" "region is not a region ID"
deploy d5 ACTIONS_ID_TOKEN_REQUEST_TOKEN= ACTIONS_RUNTIME_TOKEN="$rtoken" ALIBABA_CLOUD_OIDC_TOKEN="$rtoken"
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
# alicloud_oss.Origin by itself: the shell refuses a non-ASCII address first.
for origin in "https://$(printf '\357\275\205')xample.com/token" "https://127.0.0.1:0/token" "https://127.0.0.1:65536/token"; do
  rc=0; env -i /usr/bin/python3 -I -c 'import sys; sys.path.insert(0, sys.argv[1]); import alicloud_oss as m
try:
    m.Origin(sys.argv[2])
except m.Failed as exc:
    print(exc); sys.exit(1)' "$lib" "$origin" > "$work/o1.log" 2>&1 || rc=$?
  if [[ "$rc" != 1 ]] || ! grep -q "an address is not https://<host>" "$work/o1.log"; then bad "alicloud_oss.Origin takes $origin: exit $rc"; show o1; fi
done
echo "ok   alicloud_oss.Origin: a host that is not ASCII, or a port outside 1-65535, is refused"

conf '"objects": ["keep/me.txt", "old.html", "assets/old.css"]'
deploy d6 ACTIONS_ID_TOKEN_REQUEST_TOKEN="$rtoken"$'\r\n'
want_bucket="$(with_objects "$(expected "$payload")" keep/me.txt old.html assets/old.css)"
want_form="Action=AssumeRoleWithOIDC Format=JSON Version=2015-04-01 | DurationSeconds=3600 OIDCProviderArn=$provider RoleArn=$role RoleSessionName=ci-helpers-alicloud-deploy"
if [[ "$rc" != 0 || "$(out d6 deployed)" != true || "$(out d6 files)" != 6 || "$(out d6 uploaded)" != 6 || "$(out d6 deleted)" != 0 ]]; then
  bad "deploy to the stand-in: exit $rc, deployed '$(out d6 deployed)', uploaded '$(out d6 uploaded)', deleted '$(out d6 deleted)'"; show d6
elif [[ "$(objects)" != "$want_bucket" ]]; then
  bad "the bucket does not hold each file as one object with its sha256 and content type, beside what was there: $(objects)"
elif [[ "$(api kinds)" != "oidc sts put put put put put put" ]]; then
  bad "the requests were: $(api kinds); expected no listing and no delete"
elif [[ "$(api puts)" != ".well-known/security.txt assets/app.css assets/app.js 404.html index.html latest.html" ]]; then
  bad "the uploads were in the order: $(api puts); expected the pages last"
elif [[ "$(api rawputs)" != "/.well-known/security.txt /assets/app.css /assets/app.js /404.html /index.html /latest.html" ]]; then
  bad "the upload paths were: $(api rawputs); expected the object names at the top of the bucket's host"
elif [[ "$(api putheaders)" != "UNSIGNED-PAYLOAD/OSS4-HMAC-SHA256" ]]; then
  bad "the uploads were signed as: $(api putheaders)"
elif [[ "$(api form)" != "$want_form" ]]; then
  bad "STS was asked: $(api form)"
elif [[ -n "$(api leaks "$rtoken")" ]]; then
  bad "a secret went where it does not belong: $(api leaks "$rtoken")"
elif [[ "$(api agents)" != "ci-helpers-alicloud-deploy" ]]; then
  bad "the requests name the client as: $(api agents)"
elif [[ -s "$work/other.api" || -e "$work/hostile-py.ran" ]]; then
  bad "a proxy or an address of the caller's environment was used, or a Python start file of the caller's ran"
elif [[ -n "$(secrets_in "$work/d6.log" "$work/d6.out" "$work/d6.summary")" ]] || grep -q -e caller-secret -e caller-key-id -e caller-sts "$work/d6.log"; then
  bad "a token or a key is in the output: $(secrets_in "$work/d6.log" "$work/d6.out" "$work/d6.summary")"
elif [[ -n "$(left_in_rt)" ]]; then
  bad "deploy left its private directory in RUNNER_TEMP"
elif ! grep -q -F "Deployed to \`oss://$bucket/\`: 6 file(s) uploaded, 0 object(s) deleted." "$work/d6.summary"; then
  bad "deploy wrote no summary"; cat "$work/d6.summary"
else
  echo "ok   deploy: each file one object with its content type, pages last, each request signed (OSS4-HMAC-SHA256, checked by the stand-in); each token to its one service, the STS secret nowhere; nothing deleted, nothing left"
fi

# The stand-in checks the signature, so a deploy that is green above was
# signed right. These show the check is not blind: a key, a scope or a
# bucket that is not the one signed for is refused.
sig_refused() {  # <case> <label> <message>
  if [[ "$rc" != 1 || "$(api kinds)" != "oidc sts put" || "$(out "$1" uploaded)" != 0 ]] || ! grep -q -F -- "$3" "$work/$1.log"; then
    bad "$2: exit $rc, requests: $(api kinds); expected 1, one refused upload and '$3'"; show "$1"
  else
    echo "ok   the stand-in refuses $2"
  fi
}
mkdir "$work/lib-v3"; cp "$lib/alicloud_deploy.sh" "$work/lib-v3/"
sed -e 's/("aliyun_v4" + creds/("aliyun_v3" + creds/' "$lib/alicloud_oss.py" > "$work/lib-v3/alicloud_oss.py"
cmp -s "$lib/alicloud_oss.py" "$work/lib-v3/alicloud_oss.py" && { echo "FAIL premise: the signing key prefix was not found to change" >&2; exit 1; }
conf
run d6s "$work/lib-v3/alicloud_deploy.sh" deploy PAYLOAD_DIR="$payload" "${settings[@]}" "${deploy_env[@]}"
sig_refused d6s "a request signed with another signing key" "OSS answered 403: SignatureDoesNotMatch"
conf '"bucket": "another-bucket"'
deploy d6t
sig_refused d6t "a request signed for another bucket" "OSS answered 403: SignatureDoesNotMatch"
conf '"region": "cn-beijing"'
deploy d6u
sig_refused d6u "a request signed for another region" "OSS answered 400: InvalidArgument"

# sync_delete under a prefix.
conf '"objects": ["keep/me.txt", "site/v1/old.html", "site/v1/assets/old.css", "site/v1/index.html", "site/v10/index.html", "site/v1.txt", "site/v1", "old.html"]'
deploy d7 DEPLOY_PREFIX=site/v1 DEPLOY_SYNC_DELETE=true DEPLOY_SYNC_DELETE_WHOLE_BUCKET=false
want_bucket="$(with_objects "$(expected "$payload" site/v1)" keep/me.txt site/v10/index.html site/v1.txt site/v1 old.html)"
if [[ "$rc" != 0 || "$(out d7 deployed)" != true || "$(out d7 uploaded)" != 6 || "$(out d7 deleted)" != 2 ]]; then
  bad "deploy with sync_delete: exit $rc, deleted '$(out d7 deleted)'"; show d7
elif [[ "$(api deletes)" != "site/v1/assets/old.css site/v1/old.html" ]]; then
  bad "the objects deleted were: $(api deletes)"
elif [[ "$(objects)" != "$want_bucket" ]]; then
  bad "the bucket after sync_delete: $(keys)"
elif [[ "$(api kinds)" != "oidc sts put put put put put put list delete delete" ]]; then
  bad "the requests were: $(api kinds); expected every upload before the listing and the deletes"
elif [[ "$(api lists)" != "/?list-type=2&max-keys=1000&encoding-type=url&prefix=site%2Fv1%2F" ]]; then
  bad "the listing asked for: $(api lists); expected the prefix with its slash"
elif [[ -n "$(api leaks "$rtoken")" || -n "$(secrets_in "$work/d7.log" "$work/d7.out" "$work/d7.summary")" ]]; then
  bad "a secret went where it does not belong: $(api leaks "$rtoken") $(secrets_in "$work/d7.log" "$work/d7.out" "$work/d7.summary")"
elif ! grep -q "6 file(s) uploaded, 2 object(s) deleted." "$work/d7.summary"; then
  bad "deploy wrote no summary of the deletes"; cat "$work/d7.summary"
else
  echo "ok   deploy: sync_delete removes the objects under the prefix that are not files, and no object beside it (site/v10, site/v1.txt)"
fi
# The same deploy with an empty prefix and no sync_delete_whole_bucket: no request.
conf '"objects": ["keep/me.txt", "old.html"]'
deploy d7b DEPLOY_SYNC_DELETE=true DEPLOY_SYNC_DELETE_WHOLE_BUCKET=false
refused d7b "deploy: sync_delete with an empty prefix and no sync_delete_whole_bucket" "would delete every object of the bucket"
if [[ "$(keys)" != "keep/me.txt old.html" ]]; then bad "that refusal changed the bucket: $(keys)"; fi
# max_deletes: one object too many deletes none; the files are uploaded.
five='"objects": ["stale/1.txt", "stale/2.txt", "stale/3.txt", "stale/4.txt", "zz.txt"]'
conf "$five"
deploy d7c DEPLOY_SYNC_DELETE=true DEPLOY_MAX_DELETES=4
if [[ "$rc" != 1 || "$(api count delete)" != 0 || "$(api count list)" != 1 || "$(out d7c deployed)" != false || "$(out d7c uploaded)" != 6 || "$(out d7c deleted)" != 0 ]] \
   || ! grep -q "would delete 5 object(s), more than max_deletes (4); nothing was deleted. The first is 'stale/1.txt'" "$work/d7c.log" \
   || [[ "$(keys)" != *"stale/1.txt stale/2.txt stale/3.txt stale/4.txt zz.txt" ]]; then
  bad "5 objects to delete with max_deletes 4: exit $rc, $(api count delete) delete(s), bucket: $(keys)"; show d7c
else
  echo "ok   deploy: one object more than max_deletes deletes none, and the message counts them and names the first"
fi
conf "$five, \"again\": 1"
deploy d7d DEPLOY_SYNC_DELETE=true DEPLOY_MAX_DELETES=5
if [[ "$rc" != 0 || "$(out d7d deleted)" != 5 || "$(objects)" != "$(expected "$payload")" ]]; then bad "5 objects to delete with max_deletes 5: exit $rc, deleted '$(out d7d deleted)'"; show d7d
else echo "ok   deploy: as many objects as max_deletes are deleted"; fi
conf '"objects": ["zz.txt"]'
deploy d7e DEPLOY_SYNC_DELETE=true DEPLOY_MAX_DELETES=0
if [[ "$rc" != 1 || "$(api count delete)" != 0 ]] || ! grep -q "more than max_deletes (0)" "$work/d7e.log"; then bad "max_deletes 0 with an object to delete: exit $rc"; show d7e; fi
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
# A full page as OSS lists it: 1000 objects with names of 900 characters,
# and a second page.
long_names="$(python3 -c 'import json; print(json.dumps([f"stale/{i:04d}/" + "n" * 890 for i in range(1100)]))')"
conf "\"objects\": $long_names"
deploy d8b DEPLOY_SYNC_DELETE=true DEPLOY_MAX_DELETES=2000
if [[ "$rc" != 0 || "$(out d8b deleted)" != 1100 || "$(api count list)" != 2 || "$(objects)" != "$(expected "$payload")" ]] \
   || [[ "$(api lists)" != *"max-keys=1000&encoding-type=url "*"max-keys=1000&encoding-type=url&continuation-token="* ]]; then
  bad "a listing of 1100 objects with long names: exit $rc, deleted '$(out d8b deleted)', $(api count list) list request(s)"; show d8b | tail -n 5
else
  echo "ok   deploy: a page of 1000 objects with long names is read whole, and the next page after it, by its continuation token"
fi
# A listing that is not whole deletes nothing.
list_fails() {  # <case> <conf> <message> <label> [NAME=value ...]
  local c="$1" extra="$2" msg="$3" label="$4"; shift 4
  conf "$extra"
  deploy "$c" DEPLOY_SYNC_DELETE=true "$@"
  if [[ "$rc" != 1 || "$(api count delete)" != 0 || "$(out "$c" deployed)" != false || "$(out "$c" uploaded)" != 6 || "$(out "$c" deleted)" != 0 ]] \
     || ! grep -q -F -- "$msg" "$work/$c.log" || ! grep -q "after every file was uploaded" "$work/$c.log"; then
    bad "$label: exit $rc, $(api count delete) delete(s); expected 1, none and '$msg'"; show "$c"
  else
    echo "ok   deploy: $label deletes nothing, and the step says the files are uploaded"
  fi
}
list_fails d9 '"objects": ["old.html", "stale/1.txt"], "list_cut": true' "it does not say whether there is a next page" "a listing with no IsTruncated"
list_fails d9b '"objects": ["old.html", "stale/1.txt"], "list_loop": true' "names the page it is as the next page" "a listing that names its own page as the next"
list_fails d10 '"objects": ["site/old.html"], "list_extra": "elsewhere/keep.txt"' "the answer holds a name outside the prefix" "a listing that names an object outside the prefix" DEPLOY_PREFIX=site
list_fails d10b '"objects": ["old.html"], "list_skip": "assets/app.js"' "does not hold 'assets/app.js', which this run uploaded" "a listing that lacks a file this run uploaded"
list_fails d10c '"objects": ["old.html"], "fail": {"list": [500, 100000]}' "listing the bucket: answered 500" "a listing that is answered 500 four times"
if [[ "$(api count list)" != 4 ]]; then bad "a listing answered 500 for good was asked $(api count list) time(s); expected 4"; fi
# Folder objects (names that end with '/', as the console makes them) and
# objects named as a directory of the payload are left.
conf '"objects": ["assets/", "assets", ".well-known", "olddir/", "olddir/x.txt", "old.html"]'
deploy d10d DEPLOY_SYNC_DELETE=true
if [[ "$rc" != 0 || "$(api deletes)" != "old.html olddir/x.txt" || "$(out d10d deleted)" != 2 ]] || ! grep -q "Left 4 folder object(s)" "$work/d10d.log"; then
  bad "a listing with folder objects: exit $rc, deleted: $(api deletes)"; show d10d
else
  echo "ok   deploy: a folder object, or an object named as a directory of the payload, is not deleted"
fi
# Names the listing URL-encodes, and the same names when it does not.
odd_names="\"old file+1.txt\", \"50%.txt\", \"$(printf '\303\244')lt.txt\", \"a&b<c>.txt\", \"q?x=1#y\""
for mode in encoded plain; do
  extra=""; [[ "$mode" == plain ]] && extra=', "list_plain": true'
  conf "\"objects\": [$odd_names]$extra"
  deploy d10e DEPLOY_SYNC_DELETE=true
  if [[ "$rc" != 0 || "$(out d10e deleted)" != 5 || "$(objects)" != "$(expected "$payload")" ]]; then
    bad "a listing with $mode names: exit $rc, deleted '$(out d10e deleted)', bucket: $(keys)"; show d10e
  fi
done
echo "ok   deploy: a name the listing URL-encodes is decoded before it is compared and deleted, and a listing that does not encode is read as it is"

conf '"objects": ["old.html"], "fail": {"put": [403, 100000]}, "fail_code": "AccessDenied"'
deploy d11 DEPLOY_SYNC_DELETE=true
if [[ "$rc" != 1 || "$(api kinds)" != "oidc sts put" || "$(out d11 deployed)" != false || "$(out d11 uploaded)" != 0 || "$(keys)" != "old.html" ]] \
   || ! grep -q "OSS answered 403: AccessDenied - the stand-in answers 403" "$work/d11.log" || ! grep -q "oss:PutObject" "$work/d11.log" \
   || ! grep -q "0 of 6 file(s) were uploaded before it failed" "$work/d11.log" || ! grep -q "nothing was deleted" "$work/d11.log"; then
  bad "an upload OSS refuses: exit $rc, requests: $(api kinds), bucket: $(keys)"; show d11
elif [[ -n "$(secrets_in "$work/d11.log" "$work/d11.out" "$work/d11.summary")" || -n "$(left_in_rt)" ]]; then
  bad "a failed deploy left a secret in the output or its private directory"
else
  echo "ok   deploy: an upload OSS refuses stops the deploy: no listing, no delete, and the message names the RAM actions"
fi
# An answer that repeats what it was sent: the message is printed without it.
conf '"fail": {"put": [403, 1]}, "echo": true'
deploy d11b
if [[ "$rc" != 1 ]] || ! grep -q "OSS answered 403: StandIn - \*\*\* is the security token of this request" "$work/d11b.log" \
   || [[ -n "$(secrets_in "$work/d11b.log" "$work/d11b.out" "$work/d11b.summary")" ]]; then
  bad "an answer of OSS that holds the security token: exit $rc, $(secrets_in "$work/d11b.log")"; show d11b
else
  echo "ok   deploy: a security token in an answer of OSS is blanked in the message that is printed"
fi
# A request that gets a 5xx, a 429 or no answer is tried again, an upload and
# a delete too: each names its object.
conf '"objects": ["old.html"], "fail": {"oidc": [500, 1], "sts": [503, 1], "put": [503, 2], "list": [503, 2], "delete": [429, 1]}, "fail_code": "ServiceUnavailable"'
deploy d12 DEPLOY_SYNC_DELETE=true
if [[ "$rc" != 0 || "$(out d12 deployed)" != true || "$(api count oidc)" != 2 || "$(api count sts)" != 2 || "$(api count put)" != 8 \
      || "$(api count list)" != 3 || "$(api count delete)" != 2 || "$(objects)" != "$(expected "$payload")" ]]; then
  bad "requests answered 5xx and 429: exit $rc, requests: $(api kinds)"; show d12
else
  echo "ok   deploy: a request that is answered 5xx or 429 is tried again, an upload answered 503 too"
fi
conf '"objects": ["old.html"], "drop": {"put": 2, "delete": 1, "list": 1}'
deploy d12a DEPLOY_SYNC_DELETE=true
if [[ "$rc" != 0 || "$(out d12a deployed)" != true || "$(api count put)" != 8 || "$(api count delete)" != 2 || "$(objects)" != "$(expected "$payload")" ]]; then
  bad "requests that got no answer: exit $rc, requests: $(api kinds)"; show d12a
else
  echo "ok   deploy: a request that gets no answer is tried again"
fi
# A delete OSS took without answering: the second try is answered 204, as
# OSS answers a delete of a name that is not there.
conf '"objects": ["old-1.html", "old-2.html"], "drop": {"delete": 1}, "drop_stores": true'
deploy d12a2 DEPLOY_SYNC_DELETE=true
if [[ "$rc" != 0 || "$(out d12a2 deleted)" != 2 || "$(api count delete)" != 3 || "$(objects)" != "$(expected "$payload")" ]]; then
  bad "a delete that was taken and not answered: exit $rc, deleted '$(out d12a2 deleted)', $(api count delete) delete(s) sent"; show d12a2
else
  echo "ok   deploy: a delete that was taken without an answer is tried again and counted once"
fi
# A delete answered 404 is a bucket that is not there, not an object that is gone.
conf '"objects": ["old-1.html"], "fail": {"delete": [404, 1]}, "fail_code": "NoSuchBucket"'
deploy d12a3 DEPLOY_SYNC_DELETE=true
if [[ "$rc" != 1 || "$(out d12a3 deleted)" != 0 ]] || ! grep -q "OSS answered 404: NoSuchBucket" "$work/d12a3.log" || grep -q "may have taken\|no clear answer" "$work/d12a3.log"; then
  bad "a delete answered 404 at its first try: exit $rc, deleted '$(out d12a3 deleted)'"; show d12a3
else
  echo "ok   deploy: a delete answered 404 fails, and is not reported as unsure"
fi
conf '"fail": {"put": [429, 100000]}'
deploy d12b
if [[ "$rc" != 1 || "$(api count put)" != 4 ]] || ! grep -q "answered 429" "$work/d12b.log" || grep -q "may have taken\|no clear answer" "$work/d12b.log" \
   || ! grep -q "0 of 6 file(s) were uploaded before it failed" "$work/d12b.log"; then
  bad "an upload answered 429 for good: exit $rc, $(api count put) upload request(s); expected 4 and no word of an unsure write"; show d12b
else
  echo "ok   deploy: a 429 that does not end fails the deploy after four tries, as an upload OSS did not take"
fi
# The last try of an upload or a delete with no clear answer: OSS may have
# taken it, and the step says so.
unsure() {  # <case> <label> <uploads sent> <deletes sent> <uploaded> <deleted> <upload|delete>
  local msg="$5 of 6 file(s) were uploaded, and one more upload got no clear answer, so that object may hold the new file too. Nothing was deleted."
  [[ "$7" == upload ]] || msg="after every file was uploaded: $6 object(s) were deleted, and one more delete got no clear answer, so that object may be gone too"
  if [[ "$rc" != 1 || "$(api count put)" != "$3" || "$(api count delete)" != "$4" || "$(out "$1" deployed)" != false \
        || "$(out "$1" uploaded)" != "$5" || "$(out "$1" deleted)" != "$6" ]] \
     || ! grep -q "OSS may have taken it" "$work/$1.log" || ! grep -q -F "$msg" "$work/$1.log"; then
    bad "$2: exit $rc, $(api count put) upload(s) and $(api count delete) delete(s) sent, uploaded '$(out "$1" uploaded)', deleted '$(out "$1" deleted)'"; show "$1"
  else
    echo "ok   deploy: $2 is reported as one OSS may have taken, with $5 uploaded and $6 deleted before it"
  fi
}
conf '"fail": {"put": [500, 100000]}'
deploy d12c DEPLOY_SYNC_DELETE=true; unsure d12c "an upload answered 500 four times" 4 0 0 0 upload
conf '"drop": {"put": 100000}, "drop_stores": true'
deploy d12e DEPLOY_SYNC_DELETE=true; unsure d12e "an upload that got no answer four times" 4 0 0 0 upload
if [[ "$(keys)" != ".well-known/security.txt" ]]; then bad "the stand-in took the upload it did not answer, so the bucket should hold it: $(keys)"; fi
conf '"fail": {"put": [500, 3]}, "put_status": 201'
deploy d12e2; unsure d12e2 "an upload answered 201 in place of 200" 4 0 0 0 upload
conf '"objects": ["old-1.html", "old-2.html", "old-3.html"], "fail": {"delete": [502, 100000]}'
deploy d12f DEPLOY_SYNC_DELETE=true; unsure d12f "a delete answered 502 four times" 6 4 6 0 delete
conf '"objects": ["old-1.html", "old-2.html", "old-3.html"], "delete_status": 200'
deploy d12g DEPLOY_SYNC_DELETE=true; unsure d12g "a delete answered 200 in place of 204" 6 1 6 0 delete
# An answer nested 100000 deep is not JSON or XML: an upload answered 500
# with one is still one OSS may have taken; a read fails cleanly.
conf '"deep": {"put": 500}'
deploy d12i DEPLOY_SYNC_DELETE=true; unsure d12i "an upload answered 500 with a body nested 100000 deep" 4 0 0 0 upload
if grep -q -E 'Traceback|stopped on' "$work/d12i.log"; then bad "an upload answered with a deep body: a traceback"; show d12i; fi
for kind in oidc list; do
  conf "\"deep\": {\"$kind\": 200}"
  deploy d12j DEPLOY_SYNC_DELETE=true
  if [[ "$rc" != 1 || "$(api count delete)" != 0 ]] || grep -q -E 'Traceback|stopped on' "$work/d12j.log" || ! grep -q '::error::' "$work/d12j.log"; then
    bad "a $kind answered with a body nested 100000 deep: exit $rc, requests: $(api kinds)"; show d12j
  fi
done
echo "ok   deploy: a read answered with a body nested 100000 deep fails cleanly, before any delete"
# No connection at any try: nothing was sent, so it is not unsure.
closed_port="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')"
mkdir "$work/lib-closed"; cp "$lib/alicloud_deploy.sh" "$work/lib-closed/"
sed -e "s#^OSS_ORIGIN = .*#OSS_ORIGIN = \"http://127.0.0.1:$closed_port\"#" "$lib/alicloud_oss.py" > "$work/lib-closed/alicloud_oss.py"
conf
run d12h "$work/lib-closed/alicloud_deploy.sh" deploy PAYLOAD_DIR="$payload" "${settings[@]}" "${deploy_env[@]}"
if [[ "$rc" != 1 || "$(api kinds)" != "oidc sts" || "$(grep -c "no connection, trying again" "$work/d12h.log")" != 3 ]] \
   || ! grep -q "no connection to 127.0.0.1" "$work/d12h.log" || ! grep -q "The last try sent nothing. A bucket that does not exist, or a region that is not the bucket's, has no such host" "$work/d12h.log" \
   || grep -q "may have taken" "$work/d12h.log"; then
  bad "an upload with no connection to OSS: exit $rc"; show d12h
else
  echo "ok   deploy: an upload that gets no connection is tried four times and fails as not sent, with the bucket and the region to check"
fi
for kind in oidc sts put list delete; do
  conf "\"objects\": [\"old.html\"], \"redirect\": {\"$kind\": \"http://127.0.0.1:$other_port/elsewhere\"}"
  deploy d13 DEPLOY_SYNC_DELETE=true
  if [[ "$rc" != 1 || -s "$work/other.api" || "$(api count "$kind")" != 1 ]] || ! grep -q "answered a redirect (307)" "$work/d13.log"; then
    bad "a redirect on $kind: exit $rc, requests: $(api kinds), followed: $(wc -l < "$work/other.api")"; show d13
  fi
  case "$kind" in
    put|delete)
      if ! grep -q "It is not followed. OSS may have taken it" "$work/d13.log" || ! grep -q "got no clear answer" "$work/d13.log"; then
        bad "a redirect on $kind is not reported as a write OSS may have taken"; show d13
      fi ;;
    *)
      if grep -q "may have taken" "$work/d13.log"; then bad "a redirect on $kind, a read, is reported as a write OSS may have taken"; show d13; fi ;;
  esac
done
echo "ok   deploy: a redirect is an error at each service, no token is sent where it points, and one on an upload or a delete is reported as unsure"
conf
deploy d14 DEPLOY_ROLE_ARN="acs:ram::1234567890123456:role/other-role"
if [[ "$rc" != 1 || "$(api kinds)" != "oidc sts" ]] || ! grep -q "STS answered 404: EntityNotExist.Role - The specified Role not exists" "$work/d14.log" \
   || ! grep -q "trust policy" "$work/d14.log"; then
  bad "a role STS does not know: exit $rc, requests: $(api kinds)"; show d14
elif [[ -n "$(secrets_in "$work/d14.log" "$work/d14.out")" ]]; then
  bad "a refused role: $(secrets_in "$work/d14.log" "$work/d14.out")"
else
  echo "ok   deploy: a role STS refuses fails with the first line of its message and the trust policy to look at; OSS is not contacted"
fi
deploy d14b DEPLOY_OIDC_PROVIDER_ARN="acs:ram::1234567890123456:oidc-provider/other"
if [[ "$rc" != 1 || "$(api kinds)" != "oidc sts" ]] || ! grep -q "EntityNotExist.OIDCProvider" "$work/d14b.log"; then
  bad "an OIDC provider that is not there: exit $rc, requests: $(api kinds)"; show d14b
else
  echo "ok   deploy: an OIDC provider that is not there fails at STS with its message"
fi
printf '{"request_token": "another", "provider": "%s", "role": "%s", "bucket": "%s", "region": "%s"}\n' "$provider" "$role" "$bucket" "$region" > "$work/stub.conf"
deploy d15
if [[ "$rc" != 1 || "$(api kinds)" != "oidc" ]] || ! grep -q "asking GitHub for the OIDC token: answered 401" "$work/d15.log"; then
  bad "a request token GitHub refuses: exit $rc, requests: $(api kinds)"; show d15
else
  echo "ok   deploy: a request token GitHub refuses fails after one request, and STS is not contacted"
fi
conf '"audience": "another-audience"'
deploy d16
if [[ "$rc" != 1 || "$(api kinds)" != "oidc sts" ]] || ! grep -q "AuthenticationFail.OIDCToken.Invalid - The audience of the OIDC token" "$work/d16.log" \
   || [[ -n "$(secrets_in "$work/d16.log")" ]]; then
  bad "an OIDC token for another audience: exit $rc"; show d16
else
  echo "ok   deploy: STS refusing the OIDC token fails the deploy with its message"
fi
conf '"fail": {"put": [404, 1]}, "fail_code": "NoSuchBucket"'
deploy d17
if [[ "$rc" != 1 || "$(api kinds)" != "oidc sts put" ]] || ! grep -q "OSS answered 404: NoSuchBucket" "$work/d17.log" \
   || ! grep -q "is not in $region, or does not exist" "$work/d17.log"; then
  bad "a bucket that is not there: exit $rc, requests: $(api kinds)"; show d17
else
  echo "ok   deploy: a bucket that is not there fails on the first upload, and the message names the region"
fi
for life in '"expires_in": 5' '"expires_in": 100000' '"expires_in": -60' '"expiration": "soon"' '"expiration": 5' \
    '"expiration": "2026-13-01T00:00:00Z"' '"expiration": "2099-01-01T00:00:00+08:00"'; do
  conf "$life"
  deploy d17b
  if [[ "$rc" != 1 || "$(api kinds)" != "oidc sts" ]] || ! grep -q "the answer does not say the STS key lives 120 to 43260 seconds from now" "$work/d17b.log" \
     || [[ -n "$(secrets_in "$work/d17b.log" "$work/d17b.out")" ]]; then
    bad "an STS answer with $life: exit $rc, requests: $(api kinds)"; show d17b
  fi
done
conf '"expires_in": 900'
deploy d17c
if [[ "$rc" != 0 ]] || ! grep -q -E "for (899|900) seconds" "$work/d17c.log"; then bad "an STS key that lives 900 seconds: exit $rc"; show d17c
else echo "ok   deploy: an STS key whose Expiration is not 2 minutes to 12 hours away is not used; one of 15 minutes is"; fi
# Names that need escaping in an object name, uploaded and deleted, each
# request signed over the escaped name.
rm -rf "$work/odd"; mkdir -p "$work/odd/[id]"
echo one > "$work/odd/a b.txt"; echo two > "$work/odd/50%.txt"; echo three > "$work/odd/"$'\xc3\xbc'".txt"; echo four > "$work/odd/a+b&c=d.txt"
echo five > "$work/odd/[id]/page~1.js"; echo six > "$work/odd/it's (1)*\$x#y?.txt"
conf "\"objects\": [\"old file+1.txt\", \"$(printf '\303\244')lt.txt\", \"x/a&b=c;d.txt\", \"50%25.txt\", \"q?x=1#y\"]"
deploy d18 PAYLOAD_DIR="$work/odd" DEPLOY_SYNC_DELETE=true
if [[ "$rc" != 0 || "$(out d18 uploaded)" != 6 || "$(out d18 deleted)" != 5 || "$(objects)" != "$(expected "$work/odd")" ]]; then
  bad "a payload and a bucket with names that need escaping: exit $rc, deleted '$(out d18 deleted)', bucket: $(keys)"; show d18
elif [[ "$(api rawputs)" != "/50%25.txt /%5Bid%5D/page~1.js /a%20b.txt /a%2Bb%26c%3Dd.txt /it%27s%20%281%29%2A%24x%23y%3F.txt /%C3%BC.txt" ]]; then
  bad "the upload paths were: $(api rawputs)"
else
  echo "ok   deploy: a space, a percent sign, a plus, a question mark and a non-ASCII letter in a name are escaped, signed, uploaded and deleted as that name"
fi
run u1 "$script" publish
if [[ "$rc" != 2 ]]; then bad "an unknown mode: exit $rc; expected 2"; else echo "ok   an unknown mode is a usage error"; fi

# The process with the token: the real script, with a recorder in the place
# of alicloud_oss.py for the deploy. It shows what the script hands that process.
rec="$work/rec"; mkdir "$rec"
cp "$script" "$rec/"
cat > "$rec/alicloud_oss.py" <<PY
import json, os, runpy, stat, sys
if sys.argv[1] != "deploy":
    sys.argv[0] = "$root/scripts/alicloud_oss.py"
    runpy.run_path(sys.argv[0], run_name="__main__")
    raise SystemExit(0)
json.dump({"argv": sys.argv[1:], "env": dict(os.environ), "cwd": os.getcwd(), "stdin": sys.stdin.read(),
           "path": os.listdir(os.environ["PATH"]), "flags": [sys.flags.isolated, sys.flags.ignore_environment],
           "mode": oct(stat.S_IMODE(os.stat(os.path.dirname(os.environ["HOME"])).st_mode))},
          open("$work/rec.json", "w"))
print("uploaded=6"); print("deleted=3"); print("state=done")
PY
run d20 "$rec/alicloud_deploy.sh" deploy PAYLOAD_DIR="$payload" "${settings[@]}" DEPLOY_PREFIX=site/ DEPLOY_SYNC_DELETE=true \
  "${deploy_env[@]}" ALIBABA_CLOUD_ACCESS_KEY_SECRET=caller-secret \
  OSS_ENDPOINT=http://192.0.2.1 NODE_OPTIONS=--inspect DEPLOY_OTHER=1 'BASH_FUNC_probe%%=() { :; }' \
  oidc_token=env-token oidc_url=http://192.0.2.1 api_script=/bin/false api_home=/usr py=/bin/false bucket=other \
  region=other provider=other role=other delete=false payload=/ here=/
if [[ "$rc" != 0 || "$(out d20 deleted)" != 3 || "$(out d20 uploaded)" != 6 || "$(out d20 deployed)" != true ]]; then
  bad "deploy with the recorder: exit $rc"; show d20
elif ! python3 - "$work/rec.json" "$rtoken" "$oidc_url" "$payload" "$rt" "$bucket" "$region" "$provider" "$role" > "$work/rec.log" 2>&1 <<'PY'
import json, re, sys
r = json.load(open(sys.argv[1]))
token, url, payload, rt, bucket, region, provider, role = sys.argv[2:]
errs = []
want = ["deploy", f"payload={payload}", f"bucket={bucket}", f"region={region}", "prefix=site", f"provider={provider}",
        f"role={role}", "delete=true", "whole=true", "max=1000"]
if r["argv"] != want:
    errs.append(f"arguments: {r['argv']}")
if sorted(r["env"]) != ["ACTIONS_ID_TOKEN_REQUEST_TOKEN", "ACTIONS_ID_TOKEN_REQUEST_URL", "HOME", "LANG", "PATH", "TMPDIR"]:
    errs.append(f"environment: {sorted(r['env'])}")
if r["env"].get("ACTIONS_ID_TOKEN_REQUEST_TOKEN") != token or r["env"].get("ACTIONS_ID_TOKEN_REQUEST_URL") != url:
    errs.append("the request token or its address is not the runner's")
home = r["env"].get("HOME", "")
if not re.fullmatch(re.escape(rt) + r"/alicloud-deploy\.[A-Za-z0-9]+/home", home) or r["mode"] != "0o700":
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
sed -i.bak 's/print("state=done")/sys.exit(1)/' "$rec/alicloud_oss.py"; rm "$rec/alicloud_oss.py.bak"
run d21 "$rec/alicloud_deploy.sh" deploy PAYLOAD_DIR="$payload" "${settings[@]}" "${deploy_env[@]}"
if [[ "$rc" != 1 || "$(out d21 deployed)" != false ]]; then bad "a deploy process that fails after its counts: exit $rc, deployed '$(out d21 deployed)'"; show d21
else echo "ok   deploy: a process that fails is not reported as a deploy, whatever it printed"; fi
sed -i.bak 's/sys.exit(1)/pass/' "$rec/alicloud_oss.py"; rm "$rec/alicloud_oss.py.bak"
run d22 "$rec/alicloud_deploy.sh" deploy PAYLOAD_DIR="$payload" "${settings[@]}" "${deploy_env[@]}"
if [[ "$rc" != 1 || "$(out d22 deployed)" != false ]]; then bad "a deploy process that ends without state=done: exit $rc, deployed '$(out d22 deployed)'"; show d22
else echo "ok   deploy: a process that exits 0 without state=done is not reported as a deploy"; fi

# alicloud_oss.py by itself.
args=("payload=$payload" "bucket=$bucket" "region=$region" "prefix=" "provider=$provider" "role=$role" "delete=true" "whole=true" "max=1000")
conf '"objects": ["old.html"]'
: > "$work/stub.api"
rc=0; env -i /usr/bin/python3 -I "$lib/alicloud_oss.py" deploy "${args[@]}" > "$work/a5.log" 2>&1 || rc=$?
if [[ "$rc" != 1 || -s "$work/stub.api" ]] || ! grep -q "the job has no OIDC request token" "$work/a5.log"; then bad "alicloud_oss.py with no request token: exit $rc"; show a5
else echo "ok   alicloud_oss.py: no request token, no request"; fi
# Without the script's check before it: a symlink is not read, whatever it points at.
rm -rf "$work/linked"; mkdir "$work/linked"; echo x > "$work/linked/index.html"; ln -s /etc/hostname "$work/linked/host.txt"
rc=0; env -i ACTIONS_ID_TOKEN_REQUEST_TOKEN="$rtoken" ACTIONS_ID_TOKEN_REQUEST_URL="$oidc_url" /usr/bin/python3 -I "$lib/alicloud_oss.py" deploy "payload=$work/linked" "${args[@]:1}" > "$work/a6.log" 2>&1 || rc=$?
if [[ "$rc" != 1 || -s "$work/stub.api" ]] || ! grep -q "'host.txt' is a symlink" "$work/a6.log"; then
  bad "alicloud_oss.py on a payload with a symlink: exit $rc, requests: $(api kinds)"; show a6
else
  echo "ok   alicloud_oss.py: a symlink in the payload is not read, and nothing is sent"
fi
rm -rf "$work/none"; mkdir "$work/none"
rc=0; env -i ACTIONS_ID_TOKEN_REQUEST_TOKEN="$rtoken" ACTIONS_ID_TOKEN_REQUEST_URL="$oidc_url" /usr/bin/python3 -I "$lib/alicloud_oss.py" deploy "payload=$work/none" "${args[@]:1}" > "$work/a7.log" 2>&1 || rc=$?
if [[ "$rc" != 1 || -s "$work/stub.api" || "$(keys)" != "old.html" ]] || ! grep -q "there is no file to deploy" "$work/a7.log"; then
  bad "alicloud_oss.py with delete=true on an empty payload: exit $rc, requests: $(api kinds), bucket: $(keys)"; show a7
else
  echo "ok   alicloud_oss.py: an empty payload with delete=true is refused before any request, without the script's check before it"
fi
# delete=true at the top of the bucket without whole=true: no request.
rc=0; env -i ACTIONS_ID_TOKEN_REQUEST_TOKEN="$rtoken" ACTIONS_ID_TOKEN_REQUEST_URL="$oidc_url" /usr/bin/python3 -I "$lib/alicloud_oss.py" deploy "${args[@]:0:7}" whole=false max=1000 > "$work/a7b.log" 2>&1 || rc=$?
if [[ "$rc" != 1 || -s "$work/stub.api" || "$(keys)" != "old.html" ]] || ! grep -q "would delete every object of the bucket" "$work/a7b.log"; then
  bad "alicloud_oss.py with delete=true, an empty prefix and whole=false: exit $rc, requests: $(api kinds)"; show a7b
else
  echo "ok   alicloud_oss.py: delete=true with an empty prefix and whole=false is refused before any request, without the script's check before it"
fi
# A name that is not UTF-8: refused before any request, not a traceback.
rm -rf "$work/latin"; mkdir "$work/latin"; echo x > "$work/latin/index.html"; echo y > "$work/latin/$(printf 'caf\351.html')"
rc=0; env -i ACTIONS_ID_TOKEN_REQUEST_TOKEN="$rtoken" ACTIONS_ID_TOKEN_REQUEST_URL="$oidc_url" LANG=C.UTF-8 /usr/bin/python3 -I "$lib/alicloud_oss.py" deploy "payload=$work/latin" "${args[@]:1}" > "$work/a8.log" 2>&1 || rc=$?
if [[ "$rc" != 1 || -s "$work/stub.api" ]] || grep -q -E 'Traceback|stopped on' "$work/a8.log" || ! grep -q "is not UTF-8" "$work/a8.log"; then
  bad "alicloud_oss.py on a name that is not UTF-8: exit $rc, requests: $(api kinds)"; show a8
else
  echo "ok   alicloud_oss.py: a name that is not UTF-8 is refused before any request"
fi
# A token past its life: said so, before any upload or delete.
conf '"objects": ["old.html"]'
: > "$work/stub.api"
rc=0; env -i ACTIONS_ID_TOKEN_REQUEST_TOKEN="$rtoken" ACTIONS_ID_TOKEN_REQUEST_URL="$oidc_url" /usr/bin/python3 -I -B -c '
import sys
sys.path.insert(0, sys.argv[1])
import alicloud_oss
alicloud_oss.SLACK = 10 ** 6
sys.exit(alicloud_oss.main(["alicloud_oss.py", "deploy"] + sys.argv[2:]))' "$lib" "${args[@]}" > "$work/a8b.log" 2>&1 || rc=$?
if [[ "$rc" != 1 || "$(api kinds)" != "oidc sts" || "$(keys)" != "old.html" ]] || ! grep -q "is not renewed" "$work/a8b.log"; then
  bad "a token past its life: exit $rc, requests: $(api kinds)"; show a8b
else
  echo "ok   alicloud_oss.py: a token past its life is sent nowhere, and the message says it is not renewed"
fi
# A file that cannot be read to its end is a failed upload, not one OSS
# may have taken: the request was cut off.
conf
: > "$work/stub.api"
if ! /usr/bin/python3 -I -B - "$lib" "$payload/index.html" > "$work/a8c.log" 2>&1 <<'PY'
import io, sys
sys.path.insert(0, sys.argv[1])
import alicloud_oss as a

class Broken(io.FileIO):
    def read(self, size=-1):
        raise OSError(5, "Input/output error")

a.open_file = lambda path: Broken(path, "rb")
origin = a.Origin(a.OSS_ORIGIN)
try:
    origin.call("uploading 'index.html'", "PUT", "/index.html", dict, source=sys.argv[2], write=True)
except a.Unsure as exc:
    sys.exit(f"reported as unsure: {exc}")
except a.Failed as exc:
    if "could not be read to its end" not in str(exc) or "may have taken" in str(exc):
        sys.exit(f"the message is: {exc}")
else:
    sys.exit("no failure")
PY
then bad "an upload of a file that cannot be read: $(tr '\n' ' ' < "$work/a8c.log")"
elif [[ "$(api count put)" -gt 1 ]]; then bad "an upload of a file that cannot be read was sent $(api count put) times"
else echo "ok   alicloud_oss.py: a file that cannot be read to its end fails the upload at once, and is not reported as one OSS may have taken"; fi
# An answer with a document type declaration is not parsed.
if ! python3 -I -B - "$root/scripts" > "$work/a9.log" 2>&1 <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
import alicloud_oss as a
bomb = b'<?xml version="1.0"?><!DOCTYPE l [<!ENTITY a "aaaaaaaaaa"><!ENTITY b "&a;&a;&a;&a;&a;&a;&a;&a;">]><ListBucketResult><IsTruncated>false</IsTruncated><Contents><Key>&b;</Key></Contents></ListBucketResult>'
try:
    a.tree(bomb)
except a.Failed:
    pass
else:
    sys.exit("an answer with a DOCTYPE was parsed")
if a.message(bomb) != "" or a.tree(b"not xml") is not None or a.first(a.tree(b"<E><Code>X</Code></E>"), "Code") != "X":
    sys.exit("tree, first or message")
a.hidden.append("s3cr3t-value")
if "s3cr3t-value" in a.clean("OSS said s3cr3t-value\x1b[31m") or "\x1b" in a.clean("a\x1bb"):
    sys.exit("clean leaves a secret or a control character")
PY
then bad "alicloud_oss.py on a hostile answer"; show a9
else echo "ok   alicloud_oss.py: an answer with a document type declaration is refused, and a message is cut to printable text with no secret"; fi
usage_is() {  # the arguments are a usage error
  rc=0; /usr/bin/python3 -I "$lib/alicloud_oss.py" "$@" > /dev/null 2>&1 || rc=$?
  if [[ "$rc" != 2 ]]; then bad "alicloud_oss.py $*: exit $rc; expected 2"; fi
}
usage_is; usage_is check; usage_is payload; usage_is deploy "payload=$payload"; usage_is publish "${args[@]}"
usage_is check "${args[@]}" extra=1
usage_is check "${args[@]:0:8}" remove=true
# A setting given twice, and one missing.
usage_is check "${args[@]:0:8}" "bucket=$bucket"
echo "ok   alicloud_oss.py: a usage error is exit 2"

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
  cp "$lib/alicloud_oss.py" "$ws/.ci-helpers-scripts/scripts/alicloud_oss.py"
  cp "$root/toolchain-pins.env" "$root/scanner-pins.env" "$ws/.ci-helpers-scripts/"
  echo "$wf_sha" > "$ws/.ci-helpers-scripts/.git/HEAD"
  : > "$work/iso.out"
  ( cd "$ws" && env -i PATH=/usr/bin:/bin HOME="$work/home" WF_SHA="$wf_sha" RUNNER_TEMP="$wrt" \
      GITHUB_OUTPUT="$work/iso.out" /bin/sh -e "$work/isolate.sh" ) > "$work/iso.log" 2>&1 \
    || { bad "the isolate step failed"; show iso; }
  wlib="$(out iso lib)"; lib_hash="$(out iso hash)"
  # A python3, an aliyun and the rest first on the step's PATH: the deploy
  # step must start none of them.
  for tool in python3 python aliyun ossutil ossutil64 node npx npm curl git; do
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
  if [[ "$rc" != 0 || ! "$(out w0 artifact)" =~ ^alicloud-deploy-7-2-[0-9a-f]{16}$ || "$(out w0 files)" != 6 ]] \
     || [[ "$manifest" != "$(cd "$wrt/alicloud-deploy-out" && sha ./payload.tar.gz)" ]]; then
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
  cp -R "$wrt/alicloud-deploy-out" "$wrt/alicloud-deploy-in"

  wsettings=(DEPLOY_BUCKET="$bucket" DEPLOY_REGION="$region" DEPLOY_PREFIX="site" DEPLOY_OIDC_PROVIDER_ARN="$provider"
             DEPLOY_ROLE_ARN="$role" DEPLOY_SYNC_DELETE=true DEPLOY_SYNC_DELETE_WHOLE_BUCKET=false DEPLOY_MAX_DELETES=50)
  wplan() {  # wplan <case> [NAME=value ...]
    local c="$1"; shift
    wstep "$c" plan MANIFEST="$manifest" "${wsettings[@]}" "$@"
  }
  wplan w1
  if [[ "$rc" != 0 || "$(out w1 files)" != 6 || "$(out w1 deployed)" != false || ! -f "$wrt/alicloud-deploy-payload/payload/.well-known/security.txt" ]]; then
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
  wplan w4 DEPLOY_BUCKET="https://$bucket.oss-$region.aliyuncs.com"
  if [[ "$rc" != 1 ]] || ! grep -q "bucket is not an OSS bucket name" "$work/w4.log"; then
    bad "the check step must refuse a bad bucket, in a dry run too: exit $rc"; show w4
  else echo "ok   the workflow's check step refuses a bad setting before the step with the token"; fi
  wplan w4e DEPLOY_PREFIX=
  if [[ "$rc" != 1 ]] || ! grep -q "would delete every object of the bucket" "$work/w4e.log"; then
    bad "the check step must refuse sync_delete with an empty prefix and no sync_delete_whole_bucket: exit $rc"; show w4e
  else echo "ok   the workflow's check step refuses sync_delete with an empty prefix, in a dry run too"; fi

  wdeploy() {  # wdeploy <case> [NAME=value ...]
    local c="$1"; shift
    wstep "$c" dep PAYLOAD_DIR="$wrt/alicloud-deploy-payload/payload" "${wsettings[@]}" \
      ALIBABA_CLOUD_ACCESS_KEY_ID=caller-key-id ALIBABA_CLOUD_ACCESS_KEY_SECRET=caller-secret OSS_ENDPOINT="http://127.0.0.1:$other_port" \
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
    rm -rf "$wrt/alicloud-deploy-in"; cp -R "$work/evil/out" "$wrt/alicloud-deploy-in"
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
  rm -rf "$wrt/alicloud-deploy-in"; cp -R "$wrt/alicloud-deploy-out" "$wrt/alicloud-deploy-in"
  wplan w5
  : > "$work/hostile.calls"
  conf '"objects": ["site/old.html", "keep.txt"]'
  wdeploy w6
  want_bucket="$(python3 -c 'import json,sys; b=json.loads(sys.argv[1]); b["keep.txt"] = {"sha256": "", "type": "", "size": 0}; print(json.dumps(b, sort_keys=True))' "$(expected "$wrt/alicloud-deploy-payload/payload" site)")"
  if [[ "$rc" != 0 || "$(out w6 deployed)" != true || "$(out w6 uploaded)" != 6 || "$(out w6 deleted)" != 1 ]]; then
    bad "the deploy step on the fixture's payload: exit $rc, deployed '$(out w6 deployed)', deleted '$(out w6 deleted)'"; show w6
  elif [[ -s "$work/hostile.calls" ]]; then
    bad "the deploy step ran $(tr '\n' ' ' < "$work/hostile.calls")from the caller's PATH"
  elif [[ "$(objects)" != "$want_bucket" || -n "$(api leaks "$rtoken")" || -s "$work/other.api" ]]; then
    bad "the deploy step left the bucket as $(keys), or sent a secret elsewhere ($(api leaks "$rtoken")), or used an address of the step's environment"

  elif [[ -n "$(secrets_in "$work/w6.log" "$work/w6.out" "$work/w6.summary")" ]] || grep -q -F -e decoy-value -e caller-secret "$work/w6.log" "$work/w6.out" "$work/w6.summary" \
       || grep -r -q -F -e "$rtoken" "$wrt" \
       || [[ -n "$(find "$wrt" -mindepth 1 -maxdepth 1 -name 'alicloud-deploy.*' ! -name 'alicloud-deploy-*' -print -quit)" ]]; then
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
echo "ok: alicloud-deploy verdicts: the wiring, the addresses, the payload, the refusals and a deploy to stand-in services"
