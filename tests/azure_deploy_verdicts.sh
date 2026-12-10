#!/usr/bin/env bash
# SCRIPT: azure_deploy_verdicts.sh
# DESCRIPTION: azure-deploy.yml, scripts/azure_deploy.sh and
#              scripts/azure_blob.py, as the workflow runs them.
#              The wiring: two jobs, `id-token: write` on deploy only, no
#              secret, one step that passes the OIDC request token on and
#              that dry_run skips, no expression in a run script, no Azure
#              CLI, no action that signs in, and addresses no input or
#              variable changes but for the storage account in one host.
#              stage: payload_excludes and dot names are left out,
#              .well-known is packed, a symlink is packed as what it points
#              at, and what the deploy refuses is refused here first.
#              plan: the settings and the payload a deploy refuses, with
#              nothing contacted.
#              deploy against tests/azure_api_stub.py on 127.0.0.1: no
#              request token is refused before any request; the request
#              token goes to the OIDC address only, the OIDC token to
#              Microsoft Entra only, as the client assertion and with no
#              secret, the access token to the Blob service only; each file
#              is one block blob with its content type; sync_delete removes
#              the blobs under the prefix that are not files and no other;
#              nothing is deleted when an upload failed, the listing is cut
#              short or lacks a file of this run; a redirect is not
#              followed; a request is tried again after no answer, a 429 or
#              a 5xx, an upload and a delete too, and one whose last try
#              got no clear answer is reported as one Azure may have taken;
#              the process with the token gets an emptied environment, a
#              PATH with no program and a private HOME that is gone
#              afterwards.
#              The workflow's own steps, as written, through the isolate
#              step's copy of the library and the clean environment.
#              Azure is never contacted and nothing is downloaded. The one
#              change a test makes to the code under test is the two Azure
#              addresses, in its own copy of scripts/azure_blob.py.
# USAGE: bash tests/azure_deploy_verdicts.sh
# NEEDS: python3 with PyYAML, rsync, tar; /usr/bin/python3 for the deploy
#        and the workflow steps.
# ----------------------------------------------------
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
script="$root/scripts/azure_deploy.sh"
fixture="$root/tests/fixtures/azure-deploy"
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
python3 - "$root" "$work" <<'PY' || { echo "FAIL azure-deploy.yml is not wired as this test expects" >&2; exit 1; }
import re, sys, yaml
root, work = sys.argv[1:]
path = f"{root}/.github/workflows/azure-deploy.yml"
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
    errs.append("the workflow takes a secret: there is no client secret and no storage key")
for name in ("tenant_id", "client_id", "storage_account", "publish_dir"):
    if ins[name] != {"type": "string", "required": True}:
        errs.append(f"{name} must be a required string")
if ins["max_deletes"] != {"type": "number", "default": 1000}:
    errs.append("max_deletes must be a number defaulting to 1000")
for name, default in (("dry_run", False), ("sync_delete", False), ("sync_delete_whole_container", False)):
    if ins[name] != {"type": "boolean", "default": default}:
        errs.append(f"{name} must be a boolean defaulting to {default}")
if "subscription_id" in ins:
    errs.append("subscription_id is declared: no request of this deploy names a subscription")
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
src = open(f"{root}/scripts/azure_deploy.sh").read()
src_code = re.sub(r"(?m)^\s*#.*$", "", src)
api = open(f"{root}/scripts/azure_blob.py").read()
api_code = re.sub(r'(?s)^.*?"""\n(?=import)', "", api, count=1)
api_code = re.sub(r"(?m)^\s*#.*$", "", api_code)
for label, t in (("azure-deploy.yml", code), ("azure_deploy.sh", src_code), ("azure_blob.py", api_code)):
    for word in ("azure/login", "azure/cli", "Azure/", "azcopy", "az storage", "az login", "az account", "msal",
                 "azure.identity", "azure.storage", "client_secret", "AccountKey", "SharedKey", "npx", "npm ", "pip ",
                 "@latest", "curl", "wget", "node "):
        if word in t:
            errs.append(f"{label} names {word.strip()}")
for line in ('LOGIN_ORIGIN = "https://login.microsoftonline.com"\n',
             'BLOB_ORIGIN = "https://{account}.blob.core.windows.net"\n'):
    if api_code.count(line) != 1:
        errs.append(f"azure_blob.py must set {line.split()[0]} once, to the Azure address")
if len(re.findall(r"(?m)^[A-Z0-9_]*ORIGIN = ", api_code)) != 2 or "windows.net" in src_code or "microsoftonline" in src_code:
    errs.append("the Azure addresses are the two constants of azure_blob.py and nothing else")
if api_code.count("BLOB_ORIGIN") != 2 or 'Origin(BLOB_ORIGIN.format(account=cfg["account"]))' not in api_code \
        or 'ACCOUNT_RE = re.compile(r"[a-z0-9]{3,24}")' not in api_code:
    errs.append("the storage account, 3 to 24 lowercase letters and digits, is the one part of a host that is not fixed")
if api_code.count("LOGIN_ORIGIN") != 2 or "Origin(LOGIN_ORIGIN)" not in api_code:
    errs.append("the tenant is in the path of the token address, never in its host")
if re.findall(r"\$\{?([A-Z_]*(?:API|ORIGIN|URL|HOST|ENDPOINT)[A-Z_]*)", src_code) != ["ACTIONS_ID_TOKEN_REQUEST_URL"]:
    errs.append("azure_deploy.sh reads an address from a variable other than ACTIONS_ID_TOKEN_REQUEST_URL, "
                "or reads that one more than once")
left = api_code.replace('os.environ.pop("ACTIONS_ID_TOKEN_REQUEST_TOKEN", "")', "").replace(
    'os.environ.pop("ACTIONS_ID_TOKEN_REQUEST_URL", "")', "")
if "environ" in left or "getenv" in left:
    errs.append("azure_blob.py reads the environment for something other than the request token and its address, once each")
for word in ("subprocess", "os.system", "popen", "urllib.request", "getproxies", "exec(", "eval(", "mimetypes",
             "expanduser", "configparser", "hashlib", "hmac"):
    if word in api_code:
        errs.append(f"azure_blob.py names {word}: it starts no program, reads no file of the runner and uses no client "
                    "that follows a redirect or a proxy")
if 'plain = parts.scheme == "http" and parts.hostname == "127.0.0.1"' not in api_code:
    errs.append("azure_blob.py takes plain http for 127.0.0.1 only")
if src_code.count('export ACTIONS_ID_TOKEN_REQUEST_TOKEN="$oidc_token" ACTIONS_ID_TOKEN_REQUEST_URL="$oidc_url"') != 1 \
        or src_code.count("ACTIONS_ID_TOKEN_REQUEST_TOKEN=") != 1:
    errs.append("azure_deploy.sh puts the request token in the environment of exactly one command")
if 'export PATH="$api_home/bin" HOME="$api_home"' not in src_code:
    errs.append("the process with the token must run with a PATH that is one empty directory, and a private HOME")
if "for here_v in $(compgen -e); do unset" not in src_code:
    errs.append("the process with the token must start from an emptied environment")
if 'exec "$py" -I "$api_script" deploy "${args[@]}" < /dev/null > "$1"' not in src_code:
    errs.append("azure_deploy.sh must start azure_blob.py under python3 -I with nothing on stdin")
if src_code.count("azure_blob.py") != 1:
    errs.append("azure_blob.py is named in one place")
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
        "Check the payload and the settings", "Deploy to Azure Storage", "Release ci-helpers library copy"]
if names != want:
    errs.append(f"deploy steps are {names}")
for s in deploy["steps"]:
    if "checkout" in str(s.get("uses", "")) and s["with"].get("repository") != "${{ job.workflow_repository }}":
        errs.append("the deploy job checks out something other than the library")
    if "uses" in s and not re.match(r"actions/(checkout|download-artifact)@[0-9a-f]{40}$", s["uses"]):
        errs.append(f"the deploy job uses {s['uses']}: no action signs in or deploys")
isolate = step(deploy, "Isolate ci-helpers scripts")
plan = step(deploy, "Check the payload and the settings")
dep = step(deploy, "Deploy to Azure Storage")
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
for key, value in (("DEPLOY_STORAGE_ACCOUNT", "${{ inputs.storage_account }}"), ("DEPLOY_PREFIX", "${{ inputs.prefix }}"),
                   ("DEPLOY_TENANT_ID", "${{ inputs.tenant_id }}"), ("DEPLOY_CLIENT_ID", "${{ inputs.client_id }}"),
                   ("DEPLOY_SYNC_DELETE", "${{ inputs.sync_delete }}"),
                   ("DEPLOY_SYNC_DELETE_WHOLE_CONTAINER", "${{ inputs.sync_delete_whole_container }}"),
                   ("DEPLOY_MAX_DELETES", "${{ inputs.max_deletes }}"),
                   ("PAYLOAD_DIR", "${{ runner.temp }}/azure-deploy-payload/payload")):
    if env.get(key) != value:
        errs.append(f"the deploy step must set {key} to {value}")
    if key != "PAYLOAD_DIR" and plan["env"].get(key) != value:
        errs.append(f"the check step must read the same {key} as the deploy step")
for key in env:
    if key.startswith(("AZURE_", "ARM_", "AZCOPY_", "ACTIONS_")):
        errs.append(f"the deploy step sets {key}: the request token is the runner's, and no AZURE_* name is read")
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
if not dep["run"].rstrip().endswith('/bin/bash "$run_lib/scripts/azure_deploy.sh" deploy\nCI_HELPERS_RUN\n)"'):
    errs.append("the deploy step must end by running azure_deploy.sh deploy from the checked copy")
for label, s in (("check", plan), ("pack", pack)):
    for k in s["env"]:
        if s["env"][k] != "" and k not in ("LIB", "LIB_HASH") and f'{k}="${k}"' not in s["run"]:
            errs.append(f"{k} is in the {label} step's env and not passed into its clean environment")

# Concurrency: one deploy per storage account, never cancelled.
conc = d.get("concurrency") or {}
if conc.get("cancel-in-progress") != "${{ inputs.dry_run }}":
    errs.append("only a dry run may be cancelled")
if "inputs.concurrency_key || inputs.storage_account }}" not in str(conc.get("group")) or "inputs.prefix" in str(conc.get("group")) \
        or "inputs.dry_run && github.ref || 'deploy'" not in str(conc.get("group")):
    errs.append("deploys to one storage account share a group, whatever the prefix; dry runs key on the ref")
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
echo "ok   azure-deploy.yml: two jobs, id-token: write on deploy only, no secret, one step passes the request token on and dry_run skips it, no CLI, and addresses nothing changes but for the storage account"

# ------------------------------------------------------------- the addresses
# The stand-in listens on 127.0.0.1, so no run below shows which host a
# storage account or a tenant makes. This does.
if ! python3 -I -B - "$root/scripts" > "$work/hosts.log" 2>&1 <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
import azure_blob as a
errs = []
args = {"payload": "/", "account": "cihelpersfixture", "prefix": "", "tenant": "11111111-2222-3333-4444-555555555555",
        "client": "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE", "delete": "false", "whole": "false", "max": "1"}
cfg = a.settings(args)
blob = a.Blob(cfg, {"token": "t", "until": 0, "life": 120})
if (blob.origin.host, blob.origin.port, blob.origin.plain) != ("cihelpersfixture.blob.core.windows.net", None, False):
    errs.append(f"the Blob service of the account is {blob.origin.name}")
# An ASCII host and a port of 1-65535 only: http.client would IDNA-encode a
# look-alike into another host. The shell refuses these first.
for bad in ("https://login.microsoftonlin\uff45.com", "https://127.0.0.1:0", "https://127.0.0.1:65536"):
    try:
        a.Origin(bad)
        errs.append(f"Origin takes {bad!a}")
    except a.Failed:
        pass
login = a.Origin(a.LOGIN_ORIGIN)
if (login.host, login.port, login.plain) != ("login.microsoftonline.com", None, False):
    errs.append(f"the token address is {login.name}")
if cfg["client"] != "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee":
    errs.append("a client ID in capitals is not sent in lower case")
if (a.AUDIENCE, a.SCOPE, a.CONTAINER) != ("api://AzureADTokenExchange", "https://storage.azure.com/.default", "$web"):
    errs.append("the audience, the scope or the container")
if a.API_VERSION < "2019-12-12":
    errs.append("x-ms-version is older than the one that takes 5000 MiB in one upload")
# A message: Entra's JSON and Storage's XML, the first line of each.
got = a.message(b'{"error": "invalid_client", "error_description": "AADSTS70021: No match.\\r\\nTrace ID: 1"}')
if got != ": invalid_client - AADSTS70021: No match":
    errs.append(f"an Entra error reads '{got}'")
got = a.message(b"<Error><Code>ServerBusy</Code><Message>Busy.\nRequestId:1\nTime:2</Message></Error>")
if got != ": ServerBusy - Busy":
    errs.append(f"a Storage error reads '{got}'")
if a.message(b"") != "" or a.message(b"[1]") != "" or a.message(b'{"error": 5}') != "":
    errs.append("an answer that is no error object gives a message")
print("\n".join(errs))
sys.exit(1 if errs else 0)
PY
then bad "the addresses, or the message of an error answer"; show hosts
else echo "ok   azure_blob.py: the account names the host <account>.blob.core.windows.net, the tenant no host; an error answer is cut to its first line"; fi

if ! python3 -I -B - "$root/scripts" > "$work/types.log" 2>&1 <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
import azure_blob as a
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
else echo "ok   azure_blob.py names a Content-Type by the last extension, and application/octet-stream for the rest"; fi

# ------------------------------------------------------------------ the tools
rt="$work/rt"; mkdir -p "$rt" "$work/home"
real_path="$PATH"
account=cihelpersfixture
tenant=11111111-2222-3333-4444-555555555555
client=aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee
# Made here so no token-like literal is in the file.
rtoken="rq_$(printf 'a%.0s' 1 2 3 4 5 6 7 8)$(printf 'b%.0s' 1 2 3 4 5 6 7 8)"

# The stand-in services, and a second set that must never hear a request:
# a redirect, a proxy and the caller's AZURE_* variables point there.
start_stub() {  # start_stub <name>
  : > "$work/$1.api"; echo '{}' > "$work/$1.conf"
  python3 "$root/tests/azure_api_stub.py" "$work/$1.port" "$work/$1.api" "$work/$1.conf" "$work/$1.api.creds" &
  echo $! > "$work/$1.pid"
  for _ in $(seq 1 50); do [[ -s "$work/$1.port" ]] && break; sleep 0.1; done
  [[ -s "$work/$1.port" ]] || { echo "FAIL premise: the stand-in did not start" >&2; exit 1; }
}
start_stub stub; stub_pid="$(cat "$work/stub.pid")"
read -r oidc_port login_port blob_port dump_port < "$work/stub.port"
start_stub other; other_pid="$(cat "$work/other.pid")"
read -r other_port _ < "$work/other.port"
oidc_url="http://127.0.0.1:$oidc_port/token?api-version=2.0"
base="\"request_token\": \"$rtoken\", \"tenant\": \"$tenant\", \"client\": \"$client\""
nonce=0
conf() { nonce=$((nonce + 1)); printf '{%s, "nonce": %s%s}\n' "$base" "$nonce" "${1:+, $1}" > "$work/stub.conf"; }

# The scripts with the one change: the two Azure addresses.
lib="$work/lib"; mkdir "$lib"
cp "$script" "$lib/"
sed -e "s#^LOGIN_ORIGIN = \"https://login.microsoftonline.com\"\$#LOGIN_ORIGIN = \"http://127.0.0.1:$login_port\"#" \
    -e "s#^BLOB_ORIGIN = \"https://{account}.blob.core.windows.net\"\$#BLOB_ORIGIN = \"http://127.0.0.1:$blob_port\"#" \
    "$root/scripts/azure_blob.py" > "$lib/azure_blob.py"
if [[ "$(diff "$root/scripts/azure_blob.py" "$lib/azure_blob.py" | grep -c '^[<>]')" != 4 ]]; then
  echo "FAIL premise: the test's copy of azure_blob.py differs from the script by more than the two addresses" >&2; exit 1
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
    print(" ".join(e["path"] for e in log if e["kind"] == "put"))
elif q == "deletes":
    print(" ".join(sorted(urllib.parse.unquote(e["path"]).split("/", 2)[2] for e in log if e["kind"] == "delete")))
elif q == "lists":
    print(" ".join(e["path"] for e in log if e["kind"] == "list"))
elif q == "agents":
    print(" ".join(sorted(set(str(e["headers"].get("user-agent")) for e in log))))
elif q == "form":
    form = urllib.parse.parse_qs(next(e["body"] for e in log if e["kind"] == "login"))
    print(next(e["path"] for e in log if e["kind"] == "login"),
          " ".join(f"{k}={v[0]}" for k, v in sorted(form.items()) if k != "client_assertion"))
elif q == "putheaders":
    # The headers of the uploads that say what the blob is.
    print(" ".join(sorted(set(f"{e['headers'].get('x-ms-version')}/{e['headers'].get('x-ms-blob-type')}"
                              for e in log if e["kind"] == "put"))))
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
        if where == "blob" and h.get("authorization") == f"Bearer {creds.get('token')}":
            h.pop("authorization")
        rest = json.dumps([e["path"], h, e.get("body", "")])
        if where == "login" and creds.get("jwt"):
            rest = rest.replace(urllib.parse.quote(creds["jwt"]), "", 1)
        for name, value in [("the request token", request_token)] + [(k, v) for k, v in creds.items()]:
            if value and (value in rest or urllib.parse.quote(value, safe="") in rest):
                found.append(f"{name} in a {e['kind']} request to {where}")
    print("; ".join(sorted(set(found))))
PY
}
objects() { python3 -c 'import sys, urllib.request; print(urllib.request.urlopen(f"http://127.0.0.1:{sys.argv[1]}/").read().decode())' "$dump_port"; }
keys() { python3 -c 'import json, sys; print(" ".join(sorted(json.loads(sys.argv[1]))))' "$(objects)"; }
# expected <dir> [prefix]: the container a deploy of that directory makes.
expected() {
  python3 -I -B - "$root/scripts" "$1" "${2:-}" <<'PY'
import hashlib, json, sys
sys.path.insert(0, sys.argv[1])
import azure_blob
print(json.dumps({key: {"sha256": hashlib.sha256(open(path, "rb").read()).hexdigest(), "type": ctype, "size": size}
                  for key, path, size, ctype in azure_blob.files_of(sys.argv[2], sys.argv[3])}, sort_keys=True))
PY
}
# secrets_in <file ...>: a line when the request token, the OIDC token or
# the access token Entra handed out is in one of the files.
secrets_in() {
  python3 - "$work/stub.api.creds" "$rtoken" "$@" <<'PY'
import json, os, sys
values = {"the request token": sys.argv[2]}
if os.path.exists(sys.argv[1]):
    creds = json.load(open(sys.argv[1]))
    values.update({"the access token": creds["token"], "the OIDC token": creds["jwt"]})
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
left_in_rt() { find "$rt" -mindepth 1 -maxdepth 1 -name 'azure-deploy.*' -print -quit; }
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
mkdir -p "$work/prj/site/.git" "$work/prj/site/assets/.cache" "$work/prj/site/__MACOSX" "$work/prj/site/.azure"
echo "[core]" > "$work/prj/site/.git/config"; echo "KEY=value" > "$work/prj/site/.env"
echo x > "$work/prj/site/assets/.cache/x"; echo x > "$work/prj/site/__MACOSX/x"; echo '{}' > "$work/prj/site/.azure/msal_token_cache.json"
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
[[ ${#own_env[@]} -ge 30 ]] || { echo "FAIL premise: azure_deploy.sh has ${#own_env[@]} variables of its own; expected 30 or more" >&2; exit 1; }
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
stage s12 "$work/prj"; stage_refused s12 "a path longer than a blob name" "is over 1024 characters or 254 parts"
project; echo x > "$work/prj/site/$long$(printf 'k%.0s' 1 2 3 4 5)"
stage s12b "$work/prj"; stage_refused s12b "a file name longer than one part of a blob name" "is over 254 characters"
project; mkdir "$work/prj/site/v1."; echo x > "$work/prj/site/v1./index.html"
stage s12c "$work/prj"; stage_refused s12c "a directory whose name ends with a dot" "'v1.' ends with a dot"
project; echo x > "$work/prj/site/notes."
stage s12d "$work/prj"; stage_refused s12d "a file whose name ends with a dot" "'notes.' ends with a dot"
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
settings=(DEPLOY_STORAGE_ACCOUNT="$account" DEPLOY_PREFIX="" DEPLOY_TENANT_ID="$tenant" DEPLOY_CLIENT_ID="$client"
          DEPLOY_SYNC_DELETE=false DEPLOY_SYNC_DELETE_WHOLE_CONTAINER=true DEPLOY_MAX_DELETES=1000)
plan() {
  local c="$1"; shift
  run "$c" "$lib/azure_deploy.sh" plan PAYLOAD_DIR="$payload" "${settings[@]}" \
    ACTIONS_ID_TOKEN_REQUEST_TOKEN="$rtoken" ACTIONS_ID_TOKEN_REQUEST_URL="$oidc_url" "$@"
}
conf
plan p1 DEPLOY_PREFIX=site/v1/
if [[ "$rc" != 0 || "$(out p1 files)" != 6 || "$(out p1 deployed)" != false || "$(out p1 uploaded)" != 0 || "$(out p1 deleted)" != 0 ]]; then
  bad "plan on the fixture's payload: exit $rc, files '$(out p1 files)', deployed '$(out p1 deployed)'"; show p1
elif [[ -s "$work/stub.api" ]]; then
  bad "plan contacted something: $(api kinds)"
elif ! grep -q "This step sent nothing" "$work/p1.summary" || ! grep -q -F "\`$account/\$web/site/v1/\`" "$work/p1.summary" \
     || grep -q -F -- "$rtoken" "$work/p1.log" "$work/p1.out" "$work/p1.summary"; then
  bad "plan wrote no summary, or printed the request token"; cat "$work/p1.summary"
elif [[ -n "$(left_in_rt)" ]]; then
  bad "plan left a directory in RUNNER_TEMP"
else
  echo "ok   plan: the payload and the settings are checked, 6 files reported, and nothing is contacted"
fi
plan p1b DEPLOY_SYNC_DELETE= DEPLOY_SYNC_DELETE_WHOLE_CONTAINER= DEPLOY_MAX_DELETES=
if [[ "$rc" != 0 ]] || ! grep -qx "sync_delete: false" "$work/p1b.log" || ! grep -qx "max_deletes: 1000" "$work/p1b.log"; then bad "plan with sync_delete and max_deletes unset: exit $rc"; show p1b
else echo "ok   plan: sync_delete defaults to false and max_deletes to 1000"; fi
# sync_delete with an empty prefix reaches every blob of the container: it takes
# a second setting that says so.
plan p1c DEPLOY_SYNC_DELETE=true DEPLOY_PREFIX= DEPLOY_SYNC_DELETE_WHOLE_CONTAINER=false
refused p1c "plan: sync_delete with an empty prefix and no sync_delete_whole_container" "would delete every blob of the"
plan p1d DEPLOY_SYNC_DELETE=true DEPLOY_PREFIX= DEPLOY_SYNC_DELETE_WHOLE_CONTAINER=
refused p1d "plan: sync_delete with an empty prefix and sync_delete_whole_container unset" "would delete every blob of the"
ok=1
plan p1e DEPLOY_SYNC_DELETE=true DEPLOY_PREFIX= DEPLOY_SYNC_DELETE_WHOLE_CONTAINER=true; [[ "$rc" == 0 ]] || ok=0
plan p1f DEPLOY_SYNC_DELETE=true DEPLOY_PREFIX=site DEPLOY_SYNC_DELETE_WHOLE_CONTAINER=false; [[ "$rc" == 0 ]] || ok=0
plan p1g DEPLOY_SYNC_DELETE=false DEPLOY_PREFIX= DEPLOY_SYNC_DELETE_WHOLE_CONTAINER=false; [[ "$rc" == 0 ]] || ok=0
if [[ "$ok" != 1 ]]; then bad "plan must take sync_delete with a prefix, with sync_delete_whole_container, and an empty prefix with no sync_delete"; show p1e; show p1f; show p1g
else echo "ok   plan: sync_delete passes with a prefix or with sync_delete_whole_container; an empty prefix with no sync_delete needs neither"; fi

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
plan p2 DEPLOY_STORAGE_ACCOUNT=; refused p2 "no storage_account" "storage_account is empty"
each_refused DEPLOY_STORAGE_ACCOUNT "storage_account is not a storage account name" "MyAccount" "ab" "$account.blob.core.windows.net" \
  "https://$account.blob.core.windows.net" "$account/x" "my-account" "my_account" "my.account" "$account"$'\n'"other" \
  "$(printf 'b%.0s' $(seq 1 25))" "--help" "127.0.0.1" "$account:8443" "$account#" "$account " "evil.example.com/" \
  "/subscriptions/x/resourceGroups/y/providers/Microsoft.Storage/storageAccounts/$account" "$account$(printf '\100')evil"
each_refused DEPLOY_PREFIX "prefix is not a name prefix" "/site" "site//v1" "../other" "site/../other" "site/./v1" "site v1" "site//" 'site\v1' \
  "site"$'\n'"v1" "site?x=1" "site/*" "site./v1" "site/v1."
plan p3 DEPLOY_PREFIX="site/v1"
if [[ "$rc" != 0 ]] || ! grep -qxF "target: $account/\$web/site/v1/" "$work/p3.log"; then bad "plan with a prefix: exit $rc"; show p3
else echo "ok   plan: a prefix with or without a slash at its end names the same blobs"; fi
plan p4 DEPLOY_TENANT_ID=; refused p4 "no tenant_id" "tenant_id is empty"
plan p4b DEPLOY_CLIENT_ID=; refused p4b "no client_id" "client_id is empty"
for name in DEPLOY_TENANT_ID DEPLOY_CLIENT_ID; do
  each_refused "$name" "is not an ID of the form" "common" "organizations" "contoso.onmicrosoft.com" "11111111222233334444555555555555" \
    "11111111-2222-3333-4444-55555555555" "11111111-2222-3333-4444-5555555555555" "g1111111-2222-3333-4444-555555555555" \
    "{11111111-2222-3333-4444-555555555555}" "11111111-2222-3333-4444-555555555555/x" "../11111111-2222-3333-4444-555555555555" \
    "11111111-2222-3333-4444-555555555555?x=1" "11111111-2222-3333-4444-555555555555 " "$tenant"$'\n'"$tenant" \
    "https://login.microsoftonline.com/$tenant"
done
plan p4c DEPLOY_TENANT_ID=ABCDEF12-2222-3333-4444-555555555555 DEPLOY_CLIENT_ID=ABCDEF12-BBBB-CCCC-DDDD-EEEEEEEEEEEE
if [[ "$rc" != 0 ]]; then bad "plan with IDs in capitals: exit $rc"; show p4c
else echo "ok   plan: a tenant or client ID in capitals is taken"; fi
each_refused DEPLOY_SYNC_DELETE "sync_delete must be true or false" "yes" "1" "True"
each_refused DEPLOY_SYNC_DELETE_WHOLE_CONTAINER "sync_delete_whole_container must be true or false" "yes" "1" "True"
each_refused DEPLOY_MAX_DELETES "max_deletes must be a whole number" "-1" "1.5" "1e3" "all" "10 0" "1000001" "99999999" "+5"
plan p8 PAYLOAD_DIR="$work/no-such"; refused p8 "no payload" "PAYLOAD_DIR is not a directory"

# A payload the pack step did not make.
deploy_env=(ACTIONS_ID_TOKEN_REQUEST_TOKEN="$rtoken" ACTIONS_ID_TOKEN_REQUEST_URL="$oidc_url")
cp_payload() { chmod -R u+w "$work/cp" 2>/dev/null || true; rm -rf "$work/cp"; cp -RP "$payload" "$work/cp"; }
both_refuse() {  # <label> <message>: plan and deploy both refuse, with no request
  plan pr PAYLOAD_DIR="$work/cp"; refused pr "plan: $1" "$2"
  run dr "$lib/azure_deploy.sh" deploy PAYLOAD_DIR="$work/cp" "${settings[@]}" DEPLOY_SYNC_DELETE=true "${deploy_env[@]}"
  refused dr "deploy: $1" "$2"
}
conf '"objects": ["keep/me.txt", "old.html"]'
cp_payload; ln -s index.html "$work/cp/link.html"; both_refuse "a symlink in the payload" "'link.html' is a symlink"
cp_payload; ln -s /etc "$work/cp/etc"; both_refuse "a symlink to a directory of the runner's" "'etc' is a symlink"
cp_payload; echo "KEY=value" > "$work/cp/.env"; both_refuse "a dot file in the payload" "'.env' starts with a dot"
cp_payload; mkdir "$work/cp/assets/.git"; both_refuse "a dot directory below the top" "'assets/.git' starts with a dot"
cp_payload; mkfifo "$work/cp/pipe"; both_refuse "a fifo in the payload" "'pipe' is not a regular file"
cp_payload; echo x > "$work/cp/assets/app."; both_refuse "a name that ends with a dot" "'assets/app.' ends with a dot"
rm -rf "$work/cp"; mkdir -p "$work/cp/empty"; both_refuse "a payload with no file, with sync_delete" "there is no file to deploy"
if [[ "$(keys)" != "keep/me.txt old.html" ]]; then bad "an empty payload with sync_delete changed the container: $(keys)"
else echo "ok   an empty payload with sync_delete is refused before any request: the container is as it was"; fi
rm -rf "$work/cp"

# -------------------------------------------------------------------- deploy
# deploy <case> [NAME=value ...]: every setting and the request token set,
# then the overrides. The AZURE_* names, the proxies and the lower-case
# names (the script's own variables) are the caller's: none may change what
# the process that deploys gets.
deploy() {
  local c="$1"; shift
  run "$c" "$lib/azure_deploy.sh" deploy PAYLOAD_DIR="$payload" "${settings[@]}" "${deploy_env[@]}" \
    AZURE_CLIENT_ID=99999999-9999-9999-9999-999999999999 AZURE_TENANT_ID=99999999-9999-9999-9999-999999999999 \
    AZURE_CLIENT_SECRET=caller-secret AZURE_STORAGE_KEY=caller-storage-key AZURE_STORAGE_ACCOUNT=otheraccount \
    AZURE_STORAGE_CONNECTION_STRING="BlobEndpoint=http://127.0.0.1:$other_port" AZURE_STORAGE_SAS_TOKEN=caller-sas \
    AZURE_AUTHORITY_HOST="http://127.0.0.1:$other_port" AZURE_FEDERATED_TOKEN_FILE="$work/stdin" AZURE_CONFIG_DIR="$work" \
    IDENTITY_ENDPOINT="http://127.0.0.1:$other_port" MSI_ENDPOINT="http://127.0.0.1:$other_port" \
    HTTPS_PROXY="http://127.0.0.1:$other_port" https_proxy="http://127.0.0.1:$other_port" \
    HTTP_PROXY="http://127.0.0.1:$other_port" http_proxy="http://127.0.0.1:$other_port" ALL_PROXY="http://127.0.0.1:$other_port" \
    SSL_CERT_FILE=/dev/null PYTHONPATH="$work/hostile-py" PYTHONSTARTUP="$work/hostile-py/start.py" \
    'BASH_FUNC_probe%%=() { :; }' \
    oidc_token=env-token oidc_url="http://127.0.0.1:$other_port/token" api_script=/bin/false api_home=/usr py=/bin/false \
    account=other prefix=other tenant=other client=other delete=true whole=true max_deletes=1000000 \
    payload=/ target=other files=0 here=/ "$@"
}
mkdir -p "$work/hostile-py"; echo 'open("'"$work"'/hostile-py.ran", "w").write("x")' > "$work/hostile-py/start.py"
cp "$work/hostile-py/start.py" "$work/hostile-py/sitecustomize.py"
# with_blobs <json of the container> <name>...: that container, with those blobs as they were.
with_blobs() {
  python3 -c 'import json,sys; b=json.loads(sys.argv[1]); b.update({k: {"sha256": "", "type": "", "size": 0} for k in sys.argv[2:]}); print(json.dumps(b, sort_keys=True))' "$@"
}
conf
deploy d1 ACTIONS_ID_TOKEN_REQUEST_TOKEN=; refused d1 "no request token" "the job has no OIDC request token"
deploy d1b ACTIONS_ID_TOKEN_REQUEST_URL=; refused d1b "no address to ask for the OIDC token" "the job has no OIDC request token"
deploy d2 ACTIONS_ID_TOKEN_REQUEST_TOKEN=$'  \n'; refused d2 "a request token of white space" "the job has no OIDC request token"
deploy d3 ACTIONS_ID_TOKEN_REQUEST_TOKEN="first${rtoken}"$'\n'"second"; refused d3 "a request token of two lines" "holds white space, a control character"
deploy d3c ACTIONS_ID_TOKEN_REQUEST_TOKEN="tok$(printf '\303\251')n"; refused d3c "a request token that is not ASCII" "a character that is not ASCII"
deploy d4 DEPLOY_STORAGE_ACCOUNT=--help; refused d4 "a setting plan refuses, in deploy too" "storage_account is not a storage account name"
deploy d5 ACTIONS_ID_TOKEN_REQUEST_TOKEN= ACTIONS_RUNTIME_TOKEN="$rtoken" AZURE_FEDERATED_TOKEN="$rtoken"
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

conf '"objects": ["keep/me.txt", "old.html", "assets/old.css"]'
deploy d6 ACTIONS_ID_TOKEN_REQUEST_TOKEN="$rtoken"$'\r\n'
want_container="$(with_blobs "$(expected "$payload")" keep/me.txt old.html assets/old.css)"
want_form="/$tenant/oauth2/v2.0/token client_assertion_type=urn:ietf:params:oauth:client-assertion-type:jwt-bearer client_id=$client grant_type=client_credentials scope=https://storage.azure.com/.default"
if [[ "$rc" != 0 || "$(out d6 deployed)" != true || "$(out d6 files)" != 6 || "$(out d6 uploaded)" != 6 || "$(out d6 deleted)" != 0 ]]; then
  bad "deploy to the stand-in: exit $rc, deployed '$(out d6 deployed)', uploaded '$(out d6 uploaded)', deleted '$(out d6 deleted)'"; show d6
elif [[ "$(objects)" != "$want_container" ]]; then
  bad "the container does not hold each file as one blob with its sha256 and content type, beside what was there: $(objects)"
elif [[ "$(api kinds)" != "oidc login put put put put put put" ]]; then
  bad "the requests were: $(api kinds); expected no listing and no delete"
elif [[ "$(api puts)" != ".well-known/security.txt assets/app.css assets/app.js 404.html index.html latest.html" ]]; then
  bad "the uploads were in the order: $(api puts); expected the pages last"
elif [[ "$(api rawputs)" != "/\$web/.well-known/security.txt /\$web/assets/app.css /\$web/assets/app.js /\$web/404.html /\$web/index.html /\$web/latest.html" ]]; then
  bad "the upload paths were: $(api rawputs); expected the container as /\$web"
elif [[ "$(api putheaders)" != "2021-08-06/BlockBlob" ]]; then
  bad "the uploads said: $(api putheaders)"
elif [[ "$(api form)" != "$want_form" ]]; then
  bad "Entra was asked: $(api form)"
elif [[ -n "$(api leaks "$rtoken")" ]]; then
  bad "a secret went where it does not belong: $(api leaks "$rtoken")"
elif [[ "$(api agents)" != "ci-helpers-azure-deploy" ]]; then
  bad "the requests name the client as: $(api agents)"
elif [[ -s "$work/other.api" || -e "$work/hostile-py.ran" ]]; then
  bad "a proxy or an address of the caller's environment was used, or a Python start file of the caller's ran"
elif [[ -n "$(secrets_in "$work/d6.log" "$work/d6.out" "$work/d6.summary")" ]] || grep -q -e caller-secret -e caller-storage-key -e caller-sas "$work/d6.log"; then
  bad "a token or a key is in the output: $(secrets_in "$work/d6.log" "$work/d6.out" "$work/d6.summary")"
elif [[ -n "$(left_in_rt)" ]]; then
  bad "deploy left its private directory in RUNNER_TEMP"
elif ! grep -q -F "Deployed to \`$account/\$web/\`: 6 file(s) uploaded, 0 blob(s) deleted." "$work/d6.summary"; then
  bad "deploy wrote no summary"; cat "$work/d6.summary"
else
  echo "ok   deploy: each file one block blob in \$web with its content type, pages last; each token to its one service, the OIDC token as the client assertion; nothing deleted, nothing left"
fi

# sync_delete under a prefix.
conf '"objects": ["keep/me.txt", "site/v1/old.html", "site/v1/assets/old.css", "site/v1/index.html", "site/v10/index.html", "site/v1.txt", "site/v1", "old.html"]'
deploy d7 DEPLOY_PREFIX=site/v1 DEPLOY_SYNC_DELETE=true DEPLOY_SYNC_DELETE_WHOLE_CONTAINER=false
want_container="$(with_blobs "$(expected "$payload" site/v1)" keep/me.txt site/v10/index.html site/v1.txt site/v1 old.html)"
if [[ "$rc" != 0 || "$(out d7 deployed)" != true || "$(out d7 uploaded)" != 6 || "$(out d7 deleted)" != 2 ]]; then
  bad "deploy with sync_delete: exit $rc, deleted '$(out d7 deleted)'"; show d7
elif [[ "$(api deletes)" != "site/v1/assets/old.css site/v1/old.html" ]]; then
  bad "the blobs deleted were: $(api deletes)"
elif [[ "$(objects)" != "$want_container" ]]; then
  bad "the container after sync_delete: $(keys)"
elif [[ "$(api kinds)" != "oidc login put put put put put put list delete delete" ]]; then
  bad "the requests were: $(api kinds); expected every upload before the listing and the deletes"
elif [[ "$(api lists)" != "/\$web?restype=container&comp=list&maxresults=1000&prefix=site%2Fv1%2F" ]]; then
  bad "the listing asked for: $(api lists); expected the prefix with its slash"
elif [[ -n "$(api leaks "$rtoken")" || -n "$(secrets_in "$work/d7.log" "$work/d7.out" "$work/d7.summary")" ]]; then
  bad "a secret went where it does not belong: $(api leaks "$rtoken") $(secrets_in "$work/d7.log" "$work/d7.out" "$work/d7.summary")"
elif ! grep -q "6 file(s) uploaded, 2 blob(s) deleted." "$work/d7.summary"; then
  bad "deploy wrote no summary of the deletes"; cat "$work/d7.summary"
else
  echo "ok   deploy: sync_delete removes the blobs under the prefix that are not files, and no blob beside it (site/v10, site/v1.txt)"
fi
# The same deploy with an empty prefix and no sync_delete_whole_container: no request.
conf '"objects": ["keep/me.txt", "old.html"]'
deploy d7b DEPLOY_SYNC_DELETE=true DEPLOY_SYNC_DELETE_WHOLE_CONTAINER=false
refused d7b "deploy: sync_delete with an empty prefix and no sync_delete_whole_container" "would delete every blob of the"
if [[ "$(keys)" != "keep/me.txt old.html" ]]; then bad "that refusal changed the container: $(keys)"; fi
# max_deletes: one blob too many deletes none; the files are uploaded.
five='"objects": ["stale/1.txt", "stale/2.txt", "stale/3.txt", "stale/4.txt", "zz.txt"]'
conf "$five"
deploy d7c DEPLOY_SYNC_DELETE=true DEPLOY_MAX_DELETES=4
if [[ "$rc" != 1 || "$(api count delete)" != 0 || "$(api count list)" != 1 || "$(out d7c deployed)" != false || "$(out d7c uploaded)" != 6 || "$(out d7c deleted)" != 0 ]] \
   || ! grep -q "would delete 5 blob(s), more than max_deletes (4); nothing was deleted. The first is 'stale/1.txt'" "$work/d7c.log" \
   || [[ "$(keys)" != *"stale/1.txt stale/2.txt stale/3.txt stale/4.txt zz.txt" ]]; then
  bad "5 blobs to delete with max_deletes 4: exit $rc, $(api count delete) delete(s), container: $(keys)"; show d7c
else
  echo "ok   deploy: one blob more than max_deletes deletes none, and the message counts them and names the first"
fi
conf "$five, \"again\": 1"
deploy d7d DEPLOY_SYNC_DELETE=true DEPLOY_MAX_DELETES=5
if [[ "$rc" != 0 || "$(out d7d deleted)" != 5 || "$(objects)" != "$(expected "$payload")" ]]; then bad "5 blobs to delete with max_deletes 5: exit $rc, deleted '$(out d7d deleted)'"; show d7d
else echo "ok   deploy: as many blobs as max_deletes are deleted"; fi
conf '"objects": ["zz.txt"]'
deploy d7e DEPLOY_SYNC_DELETE=true DEPLOY_MAX_DELETES=0
if [[ "$rc" != 1 || "$(api count delete)" != 0 ]] || ! grep -q "more than max_deletes (0)" "$work/d7e.log"; then bad "max_deletes 0 with a blob to delete: exit $rc"; show d7e; fi
conf
deploy d7f DEPLOY_SYNC_DELETE=true DEPLOY_MAX_DELETES=0
if [[ "$rc" != 0 || "$(out d7f deleted)" != 0 ]]; then bad "max_deletes 0 with nothing to delete: exit $rc"; show d7f
else echo "ok   deploy: max_deletes 0 lets a run through only when it has nothing to delete"; fi
# A listing of several pages.
many="$(python3 -c 'import json; print(json.dumps([f"stale/{i:03d}.txt" for i in range(7)] + ["zz.txt"]))')"
conf "\"objects\": $many, \"page_size\": 3"
deploy d8 DEPLOY_SYNC_DELETE=true
if [[ "$rc" != 0 || "$(out d8 deleted)" != 8 || "$(api count list)" -lt 4 || "$(objects)" != "$(expected "$payload")" ]]; then
  bad "a listing of several pages: exit $rc, deleted '$(out d8 deleted)', $(api count list) list request(s), container: $(keys)"; show d8
else
  echo "ok   deploy: a listing of several pages is read to its end, and the container then holds the payload and nothing else"
fi
# A full page as Azure lists it: 1000 blobs with every property and names of
# 900 characters, and a second page.
long_names="$(python3 -c 'import json; print(json.dumps([f"stale/{i:04d}/" + "n" * 890 for i in range(1100)]))')"
conf "\"objects\": $long_names"
deploy d8b DEPLOY_SYNC_DELETE=true DEPLOY_MAX_DELETES=2000
if [[ "$rc" != 0 || "$(out d8b deleted)" != 1100 || "$(api count list)" != 2 || "$(objects)" != "$(expected "$payload")" ]] \
   || [[ "$(api lists)" != *"maxresults=1000 "*"maxresults=1000&marker="* ]]; then
  bad "a listing of 1100 blobs with long names: exit $rc, deleted '$(out d8b deleted)', $(api count list) list request(s)"; show d8b | tail -n 5
else
  echo "ok   deploy: a page of 1000 blobs as Azure lists them, with long names, is read whole, and the next page after it"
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
list_fails d9 '"objects": ["old.html", "stale/1.txt"], "list_cut": true' "it does not say whether there is a next page" "a listing with no NextMarker"
list_fails d9b '"objects": ["old.html", "stale/1.txt"], "list_loop": true' "names the page it is as the next page" "a listing that names its own page as the next"
list_fails d10 '"objects": ["site/old.html"], "list_extra": "elsewhere/keep.txt"' "the answer holds a name outside the prefix" "a listing that names a blob outside the prefix" DEPLOY_PREFIX=site
list_fails d10b '"objects": ["old.html"], "list_skip": "assets/app.js"' "does not hold 'assets/app.js', which this run uploaded" "a listing that lacks a file this run uploaded"
list_fails d10c '"objects": ["old.html"], "fail": {"list": [500, 100000]}' "listing the container: answered 500" "a listing that is answered 500 four times"
if [[ "$(api count list)" != 4 ]]; then bad "a listing answered 500 for good was asked $(api count list) time(s); expected 4"; fi
# Directory entries: an account with a hierarchical namespace lists them.
conf '"objects": ["assets", ".well-known", "olddir", "olddir/x.txt", "old.html"], "list_folders": ["olddir"]'
deploy d10d DEPLOY_SYNC_DELETE=true
if [[ "$rc" != 0 || "$(api deletes)" != "old.html olddir/x.txt" || "$(out d10d deleted)" != 2 ]] || ! grep -q "Left 3 directory entry(ies)" "$work/d10d.log"; then
  bad "a listing with directory entries: exit $rc, deleted: $(api deletes)"; show d10d
else
  echo "ok   deploy: an entry the listing calls a directory, or that is named as a directory of the payload, is not deleted"
fi
# Names the listing percent-encodes.
conf "\"objects\": [\"old file+1.txt\", \"50%25.txt\", \"$(printf '\303\244')lt.txt\"], \"list_encoded\": true"
deploy d10e DEPLOY_SYNC_DELETE=true
if [[ "$rc" != 0 || "$(out d10e deleted)" != 3 || "$(objects)" != "$(expected "$payload")" ]]; then
  bad "a listing with encoded names: exit $rc, deleted '$(out d10e deleted)', container: $(keys)"; show d10e
else
  echo "ok   deploy: a name the listing marks as encoded is decoded before it is compared and deleted"
fi

conf '"objects": ["old.html"], "fail": {"put": [403, 100000]}'
deploy d11 DEPLOY_SYNC_DELETE=true
if [[ "$rc" != 1 || "$(api kinds)" != "oidc login put" || "$(out d11 deployed)" != false || "$(out d11 uploaded)" != 0 || "$(keys)" != "old.html" ]] \
   || ! grep -q "Azure Storage answered 403: StandIn - the stand-in answers 403" "$work/d11.log" || ! grep -q "Storage Blob Data Contributor" "$work/d11.log" \
   || ! grep -q "0 of 6 file(s) were uploaded before it failed" "$work/d11.log" || ! grep -q "nothing was deleted" "$work/d11.log"; then
  bad "an upload Azure refuses: exit $rc, requests: $(api kinds), container: $(keys)"; show d11
elif [[ -n "$(secrets_in "$work/d11.log" "$work/d11.out" "$work/d11.summary")" || -n "$(left_in_rt)" ]]; then
  bad "a failed deploy left a secret in the output or its private directory"
else
  echo "ok   deploy: an upload Azure refuses stops the deploy: no listing, no delete, and the message names the role"
fi
# An answer that repeats what it was sent: the message is printed without it.
conf '"fail": {"put": [403, 1]}, "echo": true'
deploy d11b
if [[ "$rc" != 1 ]] || ! grep -q "Azure Storage answered 403: StandIn - \*\*\* is the access token of this request" "$work/d11b.log" \
   || [[ -n "$(secrets_in "$work/d11b.log" "$work/d11b.out" "$work/d11b.summary")" ]]; then
  bad "an answer of Azure that holds the access token: exit $rc, $(secrets_in "$work/d11b.log")"; show d11b
else
  echo "ok   deploy: an access token in an answer of Azure is blanked in the message that is printed"
fi
# A request that gets a 5xx, a 429 or no answer is tried again, an upload and
# a delete too: each names its blob.
conf '"objects": ["old.html"], "fail": {"oidc": [500, 1], "login": [503, 1], "put": [503, 2], "list": [503, 2], "delete": [429, 1]}, "fail_code": "ServerBusy"'
deploy d12 DEPLOY_SYNC_DELETE=true
if [[ "$rc" != 0 || "$(out d12 deployed)" != true || "$(api count oidc)" != 2 || "$(api count login)" != 2 || "$(api count put)" != 8 \
      || "$(api count list)" != 3 || "$(api count delete)" != 2 || "$(objects)" != "$(expected "$payload")" ]]; then
  bad "requests answered 5xx and 429: exit $rc, requests: $(api kinds)"; show d12
else
  echo "ok   deploy: a request that is answered 5xx or 429 is tried again, an upload answered 503 ServerBusy too"
fi
conf '"objects": ["old.html"], "drop": {"put": 2, "delete": 1, "list": 1}'
deploy d12a DEPLOY_SYNC_DELETE=true
if [[ "$rc" != 0 || "$(out d12a deployed)" != true || "$(api count put)" != 8 || "$(api count delete)" != 2 || "$(objects)" != "$(expected "$payload")" ]]; then
  bad "requests that got no answer: exit $rc, requests: $(api kinds)"; show d12a
else
  echo "ok   deploy: a request that gets no answer is tried again"
fi
# A delete Azure took without answering: the second try finds the blob gone.
conf '"objects": ["old-1.html", "old-2.html"], "drop": {"delete": 1}, "drop_stores": true'
deploy d12a2 DEPLOY_SYNC_DELETE=true
if [[ "$rc" != 0 || "$(out d12a2 deleted)" != 2 || "$(api count delete)" != 3 || "$(objects)" != "$(expected "$payload")" ]] \
   || ! grep -q "the blob is gone after a try that got no clear answer" "$work/d12a2.log"; then
  bad "a delete that was taken and not answered: exit $rc, deleted '$(out d12a2 deleted)', $(api count delete) delete(s) sent"; show d12a2
else
  echo "ok   deploy: a delete that finds the blob gone after a try with no answer counts as that delete"
fi
# A blob that is gone at the first try was not deleted by this run.
conf '"objects": ["old-1.html"], "fail": {"delete": [404, 1]}, "fail_code": "BlobNotFound"'
deploy d12a3 DEPLOY_SYNC_DELETE=true
if [[ "$rc" != 1 || "$(out d12a3 deleted)" != 0 ]] || ! grep -q "Azure Storage answered 404: BlobNotFound" "$work/d12a3.log" || grep -q "may have taken\|no clear answer" "$work/d12a3.log"; then
  bad "a delete answered 404 at its first try: exit $rc, deleted '$(out d12a3 deleted)'"; show d12a3
else
  echo "ok   deploy: a delete answered 404 at its first try fails, and is not reported as unsure"
fi
conf '"fail": {"put": [429, 100000]}'
deploy d12b
if [[ "$rc" != 1 || "$(api count put)" != 4 ]] || ! grep -q "answered 429" "$work/d12b.log" || grep -q "may have taken\|no clear answer" "$work/d12b.log" \
   || ! grep -q "0 of 6 file(s) were uploaded before it failed" "$work/d12b.log"; then
  bad "an upload answered 429 for good: exit $rc, $(api count put) upload request(s); expected 4 and no word of an unsure write"; show d12b
else
  echo "ok   deploy: a 429 that does not end fails the deploy after four tries, as an upload Azure did not take"
fi
# The last try of an upload or a delete with no clear answer: Azure may have
# taken it, and the step says so.
unsure() {  # <case> <label> <uploads sent> <deletes sent> <uploaded> <deleted> <upload|delete>
  local msg="$5 of 6 file(s) were uploaded, and one more upload got no clear answer, so that blob may hold the new file too. Nothing was deleted."
  [[ "$7" == upload ]] || msg="after every file was uploaded: $6 blob(s) were deleted, and one more delete got no clear answer, so that blob may be gone too"
  if [[ "$rc" != 1 || "$(api count put)" != "$3" || "$(api count delete)" != "$4" || "$(out "$1" deployed)" != false \
        || "$(out "$1" uploaded)" != "$5" || "$(out "$1" deleted)" != "$6" ]] \
     || ! grep -q "Azure may have taken it" "$work/$1.log" || ! grep -q -F "$msg" "$work/$1.log"; then
    bad "$2: exit $rc, $(api count put) upload(s) and $(api count delete) delete(s) sent, uploaded '$(out "$1" uploaded)', deleted '$(out "$1" deleted)'"; show "$1"
  else
    echo "ok   deploy: $2 is reported as one Azure may have taken, with $5 uploaded and $6 deleted before it"
  fi
}
conf '"fail": {"put": [500, 100000]}'
deploy d12c DEPLOY_SYNC_DELETE=true; unsure d12c "an upload answered 500 four times" 4 0 0 0 upload
conf '"drop": {"put": 100000}, "drop_stores": true'
deploy d12e DEPLOY_SYNC_DELETE=true; unsure d12e "an upload that got no answer four times" 4 0 0 0 upload
if [[ "$(keys)" != ".well-known/security.txt" ]]; then bad "the stand-in took the upload it did not answer, so the container should hold it: $(keys)"; fi
conf '"fail": {"put": [500, 3]}, "put_status": 200'
deploy d12e2; unsure d12e2 "an upload answered 200 in place of 201" 4 0 0 0 upload
conf '"deep": ["put"]'
deploy d12e3; unsure d12e3 "an upload answered 200 with XML nested 100000 deep" 1 0 0 0 upload
if grep -q -E 'Traceback|stopped on' "$work/d12e3.log"; then bad "an upload answered nested 100000 deep is a crash"; show d12e3; fi
# A read answered nested 100000 deep is no answer: the step fails cleanly,
# not with a traceback or the catch-all "stopped on RecursionError".
for kind in oidc login list; do
  conf "\"objects\": [\"old-1.html\"], \"deep\": [\"$kind\"]"
  deploy d12e4 DEPLOY_SYNC_DELETE=true
  if [[ "$rc" != 1 || "$(api count delete)" != 0 ]] || grep -q -E 'Traceback|stopped on' "$work/d12e4.log" || ! grep -q '::error::' "$work/d12e4.log"; then
    bad "a $kind read answered nested 100000 deep: exit $rc"; show d12e4
  fi
done
echo "ok   deploy: a token, login or listing read answered nested 100000 deep fails cleanly"
conf '"objects": ["old-1.html", "old-2.html", "old-3.html"], "fail": {"delete": [502, 100000]}'
deploy d12f DEPLOY_SYNC_DELETE=true; unsure d12f "a delete answered 502 four times" 6 4 6 0 delete
conf '"objects": ["old-1.html", "old-2.html", "old-3.html"], "delete_status": 200'
deploy d12g DEPLOY_SYNC_DELETE=true; unsure d12g "a delete answered 200 in place of 202" 6 1 6 0 delete
# No connection at any try: nothing was sent, so it is not unsure.
closed_port="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')"
mkdir "$work/lib-closed"; cp "$lib/azure_deploy.sh" "$work/lib-closed/"
sed -e "s#^BLOB_ORIGIN = .*#BLOB_ORIGIN = \"http://127.0.0.1:$closed_port\"#" "$lib/azure_blob.py" > "$work/lib-closed/azure_blob.py"
conf
run d12h "$work/lib-closed/azure_deploy.sh" deploy PAYLOAD_DIR="$payload" "${settings[@]}" "${deploy_env[@]}"
if [[ "$rc" != 1 || "$(api kinds)" != "oidc login" || "$(grep -c "no connection, trying again" "$work/d12h.log")" != 3 ]] \
   || ! grep -q "no connection to 127.0.0.1" "$work/d12h.log" || ! grep -q "The last try sent nothing. A storage account that does not exist has no such host" "$work/d12h.log" \
   || grep -q "may have taken" "$work/d12h.log"; then
  bad "an upload with no connection to the Blob service: exit $rc"; show d12h
else
  echo "ok   deploy: an upload that gets no connection is tried four times and fails as not sent, with the storage account to check"
fi
for kind in oidc login put list delete; do
  conf "\"objects\": [\"old.html\"], \"redirect\": {\"$kind\": \"http://127.0.0.1:$other_port/elsewhere\"}"
  deploy d13 DEPLOY_SYNC_DELETE=true
  if [[ "$rc" != 1 || -s "$work/other.api" || "$(api count "$kind")" != 1 ]] || ! grep -q "answered a redirect (307)" "$work/d13.log"; then
    bad "a redirect on $kind: exit $rc, requests: $(api kinds), followed: $(wc -l < "$work/other.api")"; show d13
  fi
  case "$kind" in
    put|delete)
      if ! grep -q "It is not followed. Azure may have taken it" "$work/d13.log" || ! grep -q "got no clear answer" "$work/d13.log"; then
        bad "a redirect on $kind is not reported as a write Azure may have taken"; show d13
      fi ;;
    *)
      if grep -q "may have taken" "$work/d13.log"; then bad "a redirect on $kind, a read, is reported as a write Azure may have taken"; show d13; fi ;;
  esac
done
echo "ok   deploy: a redirect is an error at each service, no token is sent where it points, and one on an upload or a delete is reported as unsure"
conf
deploy d14 DEPLOY_CLIENT_ID=bbbbbbbb-bbbb-cccc-dddd-eeeeeeeeeeee
if [[ "$rc" != 1 || "$(api kinds)" != "oidc login" ]] || ! grep -q "Microsoft Entra answered 400: unauthorized_client - AADSTS700016: Application was not found in the directory" "$work/d14.log" \
   || ! grep -q "federated credential" "$work/d14.log" || grep -q "Trace ID" "$work/d14.log"; then
  bad "a client ID Entra does not know: exit $rc, requests: $(api kinds)"; show d14
elif [[ -n "$(secrets_in "$work/d14.log" "$work/d14.out")" ]]; then
  bad "a refused client: $(secrets_in "$work/d14.log" "$work/d14.out")"
else
  echo "ok   deploy: a client Entra refuses fails with the first line of its message and the federated credential to look at; Storage is not contacted"
fi
deploy d14b DEPLOY_TENANT_ID=bbbbbbbb-2222-3333-4444-555555555555
if [[ "$rc" != 1 || "$(api kinds)" != "oidc login" ]] || ! grep -q "AADSTS90002: Tenant not found" "$work/d14b.log"; then
  bad "a tenant that is not there: exit $rc, requests: $(api kinds)"; show d14b
else
  echo "ok   deploy: a tenant that is not there fails at Entra with its message"
fi
printf '{"request_token": "another", "tenant": "%s", "client": "%s"}\n' "$tenant" "$client" > "$work/stub.conf"
deploy d15
if [[ "$rc" != 1 || "$(api kinds)" != "oidc" ]] || ! grep -q "asking GitHub for the OIDC token: answered 401" "$work/d15.log"; then
  bad "a request token GitHub refuses: exit $rc, requests: $(api kinds)"; show d15
else
  echo "ok   deploy: a request token GitHub refuses fails after one request, and Entra is not contacted"
fi
conf '"audience": "another-audience"'
deploy d16
if [[ "$rc" != 1 || "$(api kinds)" != "oidc login" ]] || ! grep -q "invalid_client - AADSTS700212: No matching federated identity record" "$work/d16.log" \
   || [[ -n "$(secrets_in "$work/d16.log")" ]]; then
  bad "an OIDC token for another audience: exit $rc"; show d16
else
  echo "ok   deploy: Entra refusing the OIDC token fails the deploy with its message"
fi
conf '"container": "other"'
deploy d17
if [[ "$rc" != 1 || "$(api kinds)" != "oidc login put" ]] || ! grep -q "Azure Storage answered 404: ContainerNotFound" "$work/d17.log" \
   || ! grep -q "enable the static website on the account first" "$work/d17.log"; then
  bad "an account with no \$web container: exit $rc, requests: $(api kinds)"; show d17
else
  echo "ok   deploy: an account with no \$web container fails on the first upload, and the message says to enable the static website"
fi
for life in 5 '"soon"' 'true' 100000 null; do
  conf "\"expires_in\": $life"
  deploy d17b
  if [[ "$rc" != 1 || "$(api kinds)" != "oidc login" ]] || ! grep -q "the answer does not say the token lives 120 to 86400 seconds" "$work/d17b.log" \
     || [[ -n "$(secrets_in "$work/d17b.log" "$work/d17b.out")" ]]; then
    bad "a token answer with expires_in $life: exit $rc, requests: $(api kinds)"; show d17b
  fi
done
conf '"expires_in": "600"'
deploy d17c
if [[ "$rc" != 0 ]] || ! grep -q "for 600 seconds" "$work/d17c.log"; then bad "a token answer with expires_in as a string of digits: exit $rc"; show d17c
else echo "ok   deploy: a token whose life the answer does not state in range is not used; a life in digits is taken"; fi
# Names that need escaping in a blob name, uploaded and deleted.
rm -rf "$work/odd"; mkdir -p "$work/odd/[id]"
echo one > "$work/odd/a b.txt"; echo two > "$work/odd/50%.txt"; echo three > "$work/odd/"$'\xc3\xbc'".txt"; echo four > "$work/odd/a+b&c=d.txt"
echo five > "$work/odd/[id]/page~1.js"; echo six > "$work/odd/it's (1)*\$x#y?.txt"
conf "\"objects\": [\"old file+1.txt\", \"$(printf '\303\244')lt.txt\", \"x/a&b=c;d.txt\", \"50%25.txt\", \"q?x=1#y\"]"
deploy d18 PAYLOAD_DIR="$work/odd" DEPLOY_SYNC_DELETE=true
if [[ "$rc" != 0 || "$(out d18 uploaded)" != 6 || "$(out d18 deleted)" != 5 || "$(objects)" != "$(expected "$work/odd")" ]]; then
  bad "a payload and a container with names that need escaping: exit $rc, deleted '$(out d18 deleted)', container: $(keys)"; show d18
elif [[ "$(api rawputs)" != "/\$web/50%25.txt /\$web/%5Bid%5D/page~1.js /\$web/a%20b.txt /\$web/a%2Bb%26c%3Dd.txt /\$web/it%27s%20%281%29%2A%24x%23y%3F.txt /\$web/%C3%BC.txt" ]]; then
  bad "the upload paths were: $(api rawputs)"
else
  echo "ok   deploy: a space, a percent sign, a plus, a question mark and a non-ASCII letter in a name are escaped, uploaded and deleted as that name"
fi
run u1 "$script" publish
if [[ "$rc" != 2 ]]; then bad "an unknown mode: exit $rc; expected 2"; else echo "ok   an unknown mode is a usage error"; fi

# The process with the token: the real script, with a recorder in the place
# of azure_blob.py for the deploy. It shows what the script hands that process.
rec="$work/rec"; mkdir "$rec"
cp "$script" "$rec/"
cat > "$rec/azure_blob.py" <<PY
import json, os, runpy, stat, sys
if sys.argv[1] != "deploy":
    sys.argv[0] = "$root/scripts/azure_blob.py"
    runpy.run_path(sys.argv[0], run_name="__main__")
    raise SystemExit(0)
json.dump({"argv": sys.argv[1:], "env": dict(os.environ), "cwd": os.getcwd(), "stdin": sys.stdin.read(),
           "path": os.listdir(os.environ["PATH"]), "flags": [sys.flags.isolated, sys.flags.ignore_environment],
           "mode": oct(stat.S_IMODE(os.stat(os.path.dirname(os.environ["HOME"])).st_mode))},
          open("$work/rec.json", "w"))
print("uploaded=6"); print("deleted=3"); print("state=done")
PY
run d20 "$rec/azure_deploy.sh" deploy PAYLOAD_DIR="$payload" "${settings[@]}" DEPLOY_PREFIX=site/ DEPLOY_SYNC_DELETE=true \
  DEPLOY_CLIENT_ID=AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE "${deploy_env[@]}" AZURE_CLIENT_SECRET=caller-secret \
  AZURE_AUTHORITY_HOST=http://192.0.2.1 NODE_OPTIONS=--inspect DEPLOY_OTHER=1 'BASH_FUNC_probe%%=() { :; }' \
  oidc_token=env-token oidc_url=http://192.0.2.1 api_script=/bin/false api_home=/usr py=/bin/false account=other \
  tenant=other client=other delete=false payload=/ here=/
if [[ "$rc" != 0 || "$(out d20 deleted)" != 3 || "$(out d20 uploaded)" != 6 || "$(out d20 deployed)" != true ]]; then
  bad "deploy with the recorder: exit $rc"; show d20
elif ! python3 - "$work/rec.json" "$rtoken" "$oidc_url" "$payload" "$rt" "$account" "$tenant" > "$work/rec.log" 2>&1 <<'PY'
import json, re, sys
r = json.load(open(sys.argv[1]))
token, url, payload, rt, account, tenant = sys.argv[2:]
errs = []
want = ["deploy", f"payload={payload}", f"account={account}", "prefix=site", f"tenant={tenant}",
        "client=AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE", "delete=true", "whole=true", "max=1000"]
if r["argv"] != want:
    errs.append(f"arguments: {r['argv']}")
if sorted(r["env"]) != ["ACTIONS_ID_TOKEN_REQUEST_TOKEN", "ACTIONS_ID_TOKEN_REQUEST_URL", "HOME", "LANG", "PATH", "TMPDIR"]:
    errs.append(f"environment: {sorted(r['env'])}")
if r["env"].get("ACTIONS_ID_TOKEN_REQUEST_TOKEN") != token or r["env"].get("ACTIONS_ID_TOKEN_REQUEST_URL") != url:
    errs.append("the request token or its address is not the runner's")
home = r["env"].get("HOME", "")
if not re.fullmatch(re.escape(rt) + r"/azure-deploy\.[A-Za-z0-9]+/home", home) or r["mode"] != "0o700":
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
sed -i.bak 's/print("state=done")/sys.exit(1)/' "$rec/azure_blob.py"; rm "$rec/azure_blob.py.bak"
run d21 "$rec/azure_deploy.sh" deploy PAYLOAD_DIR="$payload" "${settings[@]}" "${deploy_env[@]}"
if [[ "$rc" != 1 || "$(out d21 deployed)" != false ]]; then bad "a deploy process that fails after its counts: exit $rc, deployed '$(out d21 deployed)'"; show d21
else echo "ok   deploy: a process that fails is not reported as a deploy, whatever it printed"; fi
sed -i.bak 's/sys.exit(1)/pass/' "$rec/azure_blob.py"; rm "$rec/azure_blob.py.bak"
run d22 "$rec/azure_deploy.sh" deploy PAYLOAD_DIR="$payload" "${settings[@]}" "${deploy_env[@]}"
if [[ "$rc" != 1 || "$(out d22 deployed)" != false ]]; then bad "a deploy process that ends without state=done: exit $rc, deployed '$(out d22 deployed)'"; show d22
else echo "ok   deploy: a process that exits 0 without state=done is not reported as a deploy"; fi

# azure_blob.py by itself.
args=("payload=$payload" "account=$account" "prefix=" "tenant=$tenant" "client=$client" "delete=true" "whole=true" "max=1000")
conf '"objects": ["old.html"]'
: > "$work/stub.api"
rc=0; env -i /usr/bin/python3 -I "$lib/azure_blob.py" deploy "${args[@]}" > "$work/a5.log" 2>&1 || rc=$?
if [[ "$rc" != 1 || -s "$work/stub.api" ]] || ! grep -q "the job has no OIDC request token" "$work/a5.log"; then bad "azure_blob.py with no request token: exit $rc"; show a5
else echo "ok   azure_blob.py: no request token, no request"; fi
# Without the script's check before it: a symlink is not read, whatever it points at.
rm -rf "$work/linked"; mkdir "$work/linked"; echo x > "$work/linked/index.html"; ln -s /etc/hostname "$work/linked/host.txt"
rc=0; env -i ACTIONS_ID_TOKEN_REQUEST_TOKEN="$rtoken" ACTIONS_ID_TOKEN_REQUEST_URL="$oidc_url" /usr/bin/python3 -I "$lib/azure_blob.py" deploy "payload=$work/linked" "${args[@]:1}" > "$work/a6.log" 2>&1 || rc=$?
if [[ "$rc" != 1 || -s "$work/stub.api" ]] || ! grep -q "'host.txt' is a symlink" "$work/a6.log"; then
  bad "azure_blob.py on a payload with a symlink: exit $rc, requests: $(api kinds)"; show a6
else
  echo "ok   azure_blob.py: a symlink in the payload is not read, and nothing is sent"
fi
rm -rf "$work/none"; mkdir "$work/none"
rc=0; env -i ACTIONS_ID_TOKEN_REQUEST_TOKEN="$rtoken" ACTIONS_ID_TOKEN_REQUEST_URL="$oidc_url" /usr/bin/python3 -I "$lib/azure_blob.py" deploy "payload=$work/none" "${args[@]:1}" > "$work/a7.log" 2>&1 || rc=$?
if [[ "$rc" != 1 || -s "$work/stub.api" || "$(keys)" != "old.html" ]] || ! grep -q "there is no file to deploy" "$work/a7.log"; then
  bad "azure_blob.py with delete=true on an empty payload: exit $rc, requests: $(api kinds), container: $(keys)"; show a7
else
  echo "ok   azure_blob.py: an empty payload with delete=true is refused before any request, without the script's check before it"
fi
# delete=true at the top of the container without whole=true: no request.
rc=0; env -i ACTIONS_ID_TOKEN_REQUEST_TOKEN="$rtoken" ACTIONS_ID_TOKEN_REQUEST_URL="$oidc_url" /usr/bin/python3 -I "$lib/azure_blob.py" deploy "${args[@]:0:6}" whole=false max=1000 > "$work/a7b.log" 2>&1 || rc=$?
if [[ "$rc" != 1 || -s "$work/stub.api" || "$(keys)" != "old.html" ]] || ! grep -q "would delete every blob of the" "$work/a7b.log"; then
  bad "azure_blob.py with delete=true, an empty prefix and whole=false: exit $rc, requests: $(api kinds)"; show a7b
else
  echo "ok   azure_blob.py: delete=true with an empty prefix and whole=false is refused before any request, without the script's check before it"
fi
# A name that is not UTF-8: refused before any request, not a traceback.
rm -rf "$work/latin"; mkdir "$work/latin"; echo x > "$work/latin/index.html"; echo y > "$work/latin/$(printf 'caf\351.html')"
rc=0; env -i ACTIONS_ID_TOKEN_REQUEST_TOKEN="$rtoken" ACTIONS_ID_TOKEN_REQUEST_URL="$oidc_url" LANG=C.UTF-8 /usr/bin/python3 -I "$lib/azure_blob.py" deploy "payload=$work/latin" "${args[@]:1}" > "$work/a8.log" 2>&1 || rc=$?
if [[ "$rc" != 1 || -s "$work/stub.api" ]] || grep -q Traceback "$work/a8.log" || ! grep -q "is not UTF-8" "$work/a8.log"; then
  bad "azure_blob.py on a name that is not UTF-8: exit $rc, requests: $(api kinds)"; show a8
else
  echo "ok   azure_blob.py: a name that is not UTF-8 is refused before any request"
fi
# A token past its life: said so, before any upload or delete.
conf '"objects": ["old.html"]'
: > "$work/stub.api"
rc=0; env -i ACTIONS_ID_TOKEN_REQUEST_TOKEN="$rtoken" ACTIONS_ID_TOKEN_REQUEST_URL="$oidc_url" /usr/bin/python3 -I -B -c '
import sys
sys.path.insert(0, sys.argv[1])
import azure_blob
azure_blob.SLACK = 10 ** 6
sys.exit(azure_blob.main(["azure_blob.py", "deploy"] + sys.argv[2:]))' "$lib" "${args[@]}" > "$work/a8b.log" 2>&1 || rc=$?
if [[ "$rc" != 1 || "$(api kinds)" != "oidc login" || "$(keys)" != "old.html" ]] || ! grep -q "is not renewed" "$work/a8b.log"; then
  bad "a token past its life: exit $rc, requests: $(api kinds)"; show a8b
else
  echo "ok   azure_blob.py: a token past its life is sent nowhere, and the message says it is not renewed"
fi
# A file that cannot be read to its end is a failed upload, not one Azure
# may have taken: the request was cut off.
conf
: > "$work/stub.api"
if ! /usr/bin/python3 -I -B - "$lib" "$payload/index.html" > "$work/a8c.log" 2>&1 <<'PY'
import io, sys
sys.path.insert(0, sys.argv[1])
import azure_blob as a

class Broken(io.FileIO):
    def read(self, size=-1):
        raise OSError(5, "Input/output error")

a.open_file = lambda path: Broken(path, "rb")
origin = a.Origin(a.BLOB_ORIGIN)
try:
    origin.call("uploading 'index.html'", "PUT", "/$web/index.html", dict, source=sys.argv[2], write=True)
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
else echo "ok   azure_blob.py: a file that cannot be read to its end fails the upload at once, and is not reported as one Azure may have taken"; fi
# An answer with a document type declaration is not parsed.
if ! python3 -I -B - "$root/scripts" > "$work/a9.log" 2>&1 <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
import azure_blob as a
bomb = b'<?xml version="1.0"?><!DOCTYPE l [<!ENTITY a "aaaaaaaaaa"><!ENTITY b "&a;&a;&a;&a;&a;&a;&a;&a;">]><EnumerationResults><Blobs><Blob><Name>&b;</Name></Blob></Blobs><NextMarker /></EnumerationResults>'
try:
    a.tree(bomb)
except a.Failed:
    pass
else:
    sys.exit("an answer with a DOCTYPE was parsed")
if a.message(bomb) != "" or a.tree(b"not xml") is not None or a.first(a.tree(b"<E><Code>X</Code></E>"), "Code") != "X":
    sys.exit("tree, first or message")
a.hidden.append("s3cr3t-value")
if "s3cr3t-value" in a.clean("Azure said s3cr3t-value\x1b[31m") or "\x1b" in a.clean("a\x1bb"):
    sys.exit("clean leaves a secret or a control character")
PY
then bad "azure_blob.py on a hostile answer"; show a9
else echo "ok   azure_blob.py: an answer with a document type declaration is refused, and a message is cut to printable text with no secret"; fi
usage_is() {  # the arguments are a usage error
  rc=0; /usr/bin/python3 -I "$lib/azure_blob.py" "$@" > /dev/null 2>&1 || rc=$?
  if [[ "$rc" != 2 ]]; then bad "azure_blob.py $*: exit $rc; expected 2"; fi
}
usage_is; usage_is check; usage_is payload; usage_is deploy "payload=$payload"; usage_is publish "${args[@]}"
usage_is check "${args[@]}" extra=1
usage_is check "${args[@]:0:7}" remove=true
# A setting given twice, and one missing.
usage_is check "${args[@]:0:7}" "account=$account"
echo "ok   azure_blob.py: a usage error is exit 2"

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
  cp "$lib/azure_blob.py" "$ws/.ci-helpers-scripts/scripts/azure_blob.py"
  cp "$root/toolchain-pins.env" "$root/scanner-pins.env" "$ws/.ci-helpers-scripts/"
  echo "$wf_sha" > "$ws/.ci-helpers-scripts/.git/HEAD"
  : > "$work/iso.out"
  ( cd "$ws" && env -i PATH=/usr/bin:/bin HOME="$work/home" WF_SHA="$wf_sha" RUNNER_TEMP="$wrt" \
      GITHUB_OUTPUT="$work/iso.out" /bin/sh -e "$work/isolate.sh" ) > "$work/iso.log" 2>&1 \
    || { bad "the isolate step failed"; show iso; }
  wlib="$(out iso lib)"; lib_hash="$(out iso hash)"
  # A python3, an az and the rest first on the step's PATH: the deploy
  # step must start none of them.
  for tool in python3 python az azcopy node npx npm curl git; do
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
  if [[ "$rc" != 0 || ! "$(out w0 artifact)" =~ ^azure-deploy-7-2-[0-9a-f]{16}$ || "$(out w0 files)" != 6 ]] \
     || [[ "$manifest" != "$(cd "$wrt/azure-deploy-out" && sha ./payload.tar.gz)" ]]; then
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
  cp -R "$wrt/azure-deploy-out" "$wrt/azure-deploy-in"

  wsettings=(DEPLOY_STORAGE_ACCOUNT="$account" DEPLOY_PREFIX="site" DEPLOY_TENANT_ID="$tenant" DEPLOY_CLIENT_ID="$client"
             DEPLOY_SYNC_DELETE=true DEPLOY_SYNC_DELETE_WHOLE_CONTAINER=false DEPLOY_MAX_DELETES=50)
  wplan() {  # wplan <case> [NAME=value ...]
    local c="$1"; shift
    wstep "$c" plan MANIFEST="$manifest" "${wsettings[@]}" "$@"
  }
  wplan w1
  if [[ "$rc" != 0 || "$(out w1 files)" != 6 || "$(out w1 deployed)" != false || ! -f "$wrt/azure-deploy-payload/payload/.well-known/security.txt" ]]; then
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
  wplan w4 DEPLOY_STORAGE_ACCOUNT="https://$account.blob.core.windows.net"
  if [[ "$rc" != 1 ]] || ! grep -q "storage_account is not a storage account name" "$work/w4.log"; then
    bad "the check step must refuse a bad storage_account, in a dry run too: exit $rc"; show w4
  else echo "ok   the workflow's check step refuses a bad setting before the step with the token"; fi
  wplan w4e DEPLOY_PREFIX=
  if [[ "$rc" != 1 ]] || ! grep -q "would delete every blob of the" "$work/w4e.log"; then
    bad "the check step must refuse sync_delete with an empty prefix and no sync_delete_whole_container: exit $rc"; show w4e
  else echo "ok   the workflow's check step refuses sync_delete with an empty prefix, in a dry run too"; fi

  wdeploy() {  # wdeploy <case> [NAME=value ...]
    local c="$1"; shift
    wstep "$c" dep PAYLOAD_DIR="$wrt/azure-deploy-payload/payload" "${wsettings[@]}" \
      AZURE_CLIENT_ID=99999999-9999-9999-9999-999999999999 AZURE_CLIENT_SECRET=caller-secret AZURE_AUTHORITY_HOST="http://127.0.0.1:$other_port" \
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
    rm -rf "$wrt/azure-deploy-in"; cp -R "$work/evil/out" "$wrt/azure-deploy-in"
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
  rm -rf "$wrt/azure-deploy-in"; cp -R "$wrt/azure-deploy-out" "$wrt/azure-deploy-in"
  wplan w5
  : > "$work/hostile.calls"
  conf '"objects": ["site/old.html", "keep.txt"]'
  wdeploy w6
  want_container="$(python3 -c 'import json,sys; b=json.loads(sys.argv[1]); b["keep.txt"] = {"sha256": "", "type": "", "size": 0}; print(json.dumps(b, sort_keys=True))' "$(expected "$wrt/azure-deploy-payload/payload" site)")"
  if [[ "$rc" != 0 || "$(out w6 deployed)" != true || "$(out w6 uploaded)" != 6 || "$(out w6 deleted)" != 1 ]]; then
    bad "the deploy step on the fixture's payload: exit $rc, deployed '$(out w6 deployed)', deleted '$(out w6 deleted)'"; show w6
  elif [[ -s "$work/hostile.calls" ]]; then
    bad "the deploy step ran $(tr '\n' ' ' < "$work/hostile.calls")from the caller's PATH"
  elif [[ "$(objects)" != "$want_container" || -n "$(api leaks "$rtoken")" || -s "$work/other.api" ]]; then
    bad "the deploy step left the container as $(keys), or sent a secret elsewhere ($(api leaks "$rtoken")), or used an address of the step's environment"
  elif [[ -n "$(secrets_in "$work/w6.log" "$work/w6.out" "$work/w6.summary")" ]] || grep -q -F -e decoy-value -e caller-secret "$work/w6.log" "$work/w6.out" "$work/w6.summary" \
       || grep -r -q -F -e "$rtoken" "$wrt" \
       || [[ -n "$(find "$wrt" -mindepth 1 -maxdepth 1 -name 'azure-deploy.*' ! -name 'azure-deploy-*' -print -quit)" ]]; then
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
echo "ok: azure-deploy verdicts: the wiring, the addresses, the payload, the refusals and a deploy to stand-in services"
