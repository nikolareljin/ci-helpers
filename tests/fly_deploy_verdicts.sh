#!/usr/bin/env bash
# SCRIPT: fly_deploy_verdicts.sh
# DESCRIPTION: fly-deploy.yml, scripts/fly_deploy.sh and
#              scripts/install_flyctl.sh, as the workflow runs them.
#              The wiring: two jobs, `contents: read` each, one optional
#              secret read by one step that dry_run skips, no expression in
#              a run script, flyctl pinned by version and sha256, and no
#              way to build on the runner or to answer flyctl's questions.
#              install: the archive is the pinned release's, checked
#              against the pinned sha256 before anything is unpacked; a
#              mismatch leaves nothing; an OS, an architecture or a pin it
#              does not know is refused before any download.
#              stage: payload_excludes are left out, the execute bit and a
#              relative symlink survive the tarball and
#              scripts/safe_untar.py, and a source outside the checkout, a
#              tree without the config file, an absolute symlink and a fifo
#              are refused.
#              plan: the settings a deploy refuses, with flyctl started for
#              `version` only and never with the token.
#              the config: a file that is not TOML, a `dockerfile`,
#              `ignorefile`, `local_path` or relative `guest_path` that is
#              absolute, holds `..` or leaves the payload through a symlink,
#              any `machine_config` or `compose`, and an unknown key named
#              like a path, are refused in plan and in deploy before flyctl
#              starts; a config the build rewrote is refused by stage.
#              deploy with a stand-in flyctl: a missing token is refused
#              before `flyctl deploy`; flyctl gets the token in its
#              environment and not in its arguments, a private HOME that is
#              gone afterwards, `--remote-only` and never `--yes`; an
#              agent flyctl leaves running is stopped.
#              The workflow's own steps, as written, through the isolate
#              step's copy of the library and the clean environment.
#              Fly.io is never contacted and nothing is downloaded: the
#              real flyctl runs in the fly-deploy dry-run self-test leg.
# USAGE: bash tests/fly_deploy_verdicts.sh
# NEEDS: python3 with PyYAML, rsync, tar; /usr/bin/python3 for the
#        workflow steps.
# ----------------------------------------------------
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
script="$root/scripts/fly_deploy.sh"
installer="$root/scripts/install_flyctl.sh"
fixture="$root/tests/fixtures/fly-deploy"
pins="$root/toolchain-pins.env"
work="$(mktemp -d)"
work="$(cd "$work" && pwd -P)"
cleanup() {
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

# ---------------------------------------------------------------- the wiring
# The run scripts and the env keys of the steps, once. An expression in a
# run script would run unrendered here.
python3 - "$root" "$work" <<'PY' || { echo "FAIL fly-deploy.yml is not wired as this test expects" >&2; exit 1; }
import re, sys, yaml
root, work = sys.argv[1:]
path = f"{root}/.github/workflows/fly-deploy.yml"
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
if ins["app"] != {"type": "string", "required": True}:
    errs.append("app must be a required string")
if ins["dry_run"] != {"type": "boolean", "default": False}:
    errs.append("dry_run must be a boolean defaulting to false")
for name, default in (("build_command", ""), ("config", "fly.toml"), ("image", ""), ("strategy", ""),
                      ("payload_excludes", ".git"), ("environment", ""), ("working_directory", "."),
                      ("deploy_runner", "ubuntu-latest"), ("runner", "ubuntu-latest")):
    if ins[name] != {"type": "string", "default": default}:
        errs.append(f"{name} must be a string defaulting to '{default}'")
if list(secrets) != ["fly_api_token"] or secrets["fly_api_token"].get("required") is not False:
    errs.append("the one secret is fly_api_token, optional: a dry run needs none")
body = text[text.index("\nconcurrency:"):]
for name in ins:
    if not re.search(rf"inputs\.{name}\b", body):
        errs.append(f"input {name} is declared and never read")
code = re.sub(r"(?m)^\s*#.*$", "", body)
if "inherit" in code:
    errs.append("a job says inherit: the secret is passed by name")

# flyctl builds on Fly.io, answers no question and never takes the token as
# an argument; no input passes it arguments of the caller's.
src = open(f"{root}/scripts/fly_deploy.sh").read()
src_code = re.sub(r"(?m)^\s*#.*$", "", src)
for label, t in (("fly-deploy.yml", code), ("fly_deploy.sh", src_code)):
    for flag in ("--yes", "--auto-confirm", "--local-only", "--access-token", "--build-secret", "--now"):
        if flag in t:
            errs.append(f"{label} names {flag}")
    if re.search(r"(?m)(^|[;&|(]|\$\()\s*(docker|podman)\b", t):
        errs.append(f"{label} runs docker: the build is Fly.io's")
if '/usr/bin/python3 -I "$here/fly_config_check.py" "$payload" "$config"' not in src_code:
    errs.append("fly_deploy.sh must check the config with fly_config_check.py under /usr/bin/python3 -I")
if not (src_code.index("fly_config_check.py") < src_code.index('"$flyctl" version')):
    errs.append("the config is checked before flyctl is started at all")
if 'args=(deploy --app "$app" --config "./$config" --remote-only)' not in src_code:
    errs.append("fly_deploy.sh must start flyctl as deploy --app <app> --config ./<config> --remote-only")
started = sorted(m for m in re.findall(r'"\$flyctl" (\S+)', src_code) if m not in ("==", "&&", "]]"))
if started != ['"${args[@]}"', "agent", "version"]:
    errs.append(f"fly_deploy.sh starts flyctl as {started}; expected version, deploy and agent stop on exit")
if src_code.count('FLY_API_TOKEN="$token"') != 1:
    errs.append("fly_deploy.sh passes the token to exactly one command")
# The script's own variable names, from every assignment, `local`,
# `declare`, `for`, `read`, `printf -v` and `mapfile` in it. One the caller
# exported stays exported, with the value the script gives it, unless the
# script unsets it first.
plain = re.sub(r"'[^'\n]*'", "''", src_code)
own = set(re.findall(r"(?m)(?:^|[;&|(]|\b(?:then|do|else)\b)\s*([a-z_][a-z0-9_]*)\+?=", plain))
for rest in re.findall(r"\b(?:(?:local|declare|typeset|readonly)\s+|(?:read|mapfile|readarray)\s+(?=-))([^;<\n]*)", plain):
    rest = re.sub(r'=(?:"[^"]*"|\S*)', "", rest)
    own.update(n for n in re.findall(r"(?:^|\s)([a-z_][a-z0-9_]*)", rest) if n != "_")
own.update(re.findall(r"\bfor\s+([a-z_][a-z0-9_]*)\s+in\b|\bprintf\s+-v\s+([a-z_][a-z0-9_]*)", plain))
own = {n for group in own for n in ([group] if isinstance(group, str) else group) if n}
first = re.search(r"(?m)^[a-z_][a-z0-9_]*=|^[a-z_][a-z0-9_]*\(\)", src_code).start()
unset = set(" ".join(re.findall(r"(?m)^unset -v (.*)$", src_code[:first])).split())
if own - unset:
    errs.append(f"fly_deploy.sh does not unset its own {sorted(own - unset)} before its first assignment: "
                "a caller's export of that name would reach every child")
if unset - own:
    errs.append(f"fly_deploy.sh unsets {sorted(unset - own)}, which it never assigns")
open(f"{work}/own-names", "w").write("".join(f"{name}\n" for name in sorted(own)))
for name in ins:
    if re.search(r"(arg|flag|option|extra|token)", name):
        errs.append(f"input {name} looks like a way to pass flyctl arguments or the token")

# The pin: one version, one sha256 per platform.
pins = dict(l.split("=", 1) for l in open(f"{root}/toolchain-pins.env").read().splitlines()
            if re.match(r"^FLYCTL_[A-Z0-9_]+=", l))
if not re.fullmatch(r"\d+\.\d+\.\d+", pins.get("FLYCTL_VERSION", "")):
    errs.append("toolchain-pins.env has no FLYCTL_VERSION X.Y.Z")
for key in ("LINUX_X86_64", "LINUX_ARM64", "MACOS_X86_64", "MACOS_ARM64"):
    if not re.fullmatch(r"[0-9a-f]{64}", pins.get(f"FLYCTL_SHA256_{key}", "")):
        errs.append(f"toolchain-pins.env has no sha256 in FLYCTL_SHA256_{key}")
if len(set(v for k, v in pins.items() if k != "FLYCTL_VERSION")) != 4:
    errs.append("the four flyctl digests are not four different values")
for label, t in (("fly-deploy.yml", code), ("install_flyctl.sh", open(f"{root}/scripts/install_flyctl.sh").read())):
    if re.search(r"fly\.io/install|releases/latest|checksums\.txt\b.*curl|curl.*checksums", t):
        errs.append(f"{label} fetches an install script, a latest release or a checksums file")

# build: the caller's code, no secret.
if "secrets." in str(build):
    errs.append("the build job names a secret")
pack = step(build, "Pack and list the payload")
build_step = step(build, "Build")
if build_step.get("if") != "${{ inputs.build_command != '' }}" or build_step["env"] != {"BUILD_COMMAND": "${{ inputs.build_command }}"}:
    errs.append("the Build step takes build_command from its env, only when it is set")
record = step(build, "Record the config file")
bnames = [s.get("name") for s in build["steps"]]
if not (bnames.index("Record the config file") < bnames.index("Build") < bnames.index("Pack and list the payload")):
    errs.append("the config is recorded before Build, and packed after it")
for s in build["steps"][:bnames.index("Record the config file")]:
    if "run" in s and s.get("name") not in ("Reserve ci-helpers scripts directory", "Isolate ci-helpers scripts"):
        errs.append(f"build step {s.get('name')} runs a script before the config is recorded")
if record.get("id") != "config" or "if" in record or "${{" in record["run"]:
    errs.append("the record step is id config, runs always and splices no expression")
if record["env"] != {"WORKDIR": "${{ inputs.working_directory }}", "DEPLOY_CONFIG": "${{ inputs.config }}"}:
    errs.append("the record step reads working_directory and config from its env")
if pack["env"].get("CONFIG_SHA256") != "${{ steps.config.outputs.sha256 }}":
    errs.append("the pack step must get the recorded digest as CONFIG_SHA256")
if build["outputs"] != {"artifact": "${{ steps.stage.outputs.artifact }}", "manifest": "${{ steps.stage.outputs.manifest }}"}:
    errs.append("build must hand over the artifact name and the manifest")

# deploy: no checkout of the caller, the secret in one step.
names = [s.get("name") for s in deploy["steps"]]
want = ["Check out ci-helpers scripts", "Isolate ci-helpers scripts", "Download the payload", "Install flyctl",
        "Check the payload and the settings", "Deploy to Fly.io", "Release ci-helpers library copy"]
if names != want:
    errs.append(f"deploy steps are {names}")
for s in deploy["steps"]:
    if "checkout" in str(s.get("uses", "")) and s["with"].get("repository") != "${{ job.workflow_repository }}":
        errs.append("the deploy job checks out something other than the library")
    if "uses" in s and not re.match(r"actions/(checkout|download-artifact)@[0-9a-f]{40}$", s["uses"]):
        errs.append(f"the deploy job uses {s['uses']}: flyctl comes from the pinned script, not from an action")
isolate = step(deploy, "Isolate ci-helpers scripts")
install = step(deploy, "Install flyctl")
plan = step(deploy, "Check the payload and the settings")
fly = step(deploy, "Deploy to Fly.io")
release = step(deploy, "Release ci-helpers library copy")
for s in (pack, build_step, isolate, install, plan, fly, release):
    if "${{" in s["run"]:
        errs.append(f"{s['name']}: an expression is spliced into the run script")
for s in deploy["steps"]:
    if s is not fly and "secrets." in str(s):
        errs.append(f"deploy step {s.get('name')} names a secret")
if fly.get("if") != "${{ !inputs.dry_run }}" or fly.get("id") != "fly" or plan.get("id") != "plan" or install.get("id") != "flyctl":
    errs.append("the deploy step is id fly and skipped by dry_run; the check step is id plan; the install step is id flyctl")
for s in (install, plan):
    if "if" in s:
        errs.append(f"{s['name']} runs in every run, a dry run included")
if not install["run"].rstrip().endswith('export TOOLCHAIN_PINS="$run_lib/toolchain-pins.env"\n/bin/bash "$run_lib/scripts/install_flyctl.sh"\nCI_HELPERS_RUN\n)"'):
    errs.append("the install step must run install_flyctl.sh from the checked copy with the copy's pins file")
if deploy.get("environment") != "${{ !inputs.dry_run && inputs.environment || '' }}":
    errs.append("the deploy job takes the environment input, except in a dry run")
env = fly["env"]
for key, value in (("FLY_API_TOKEN", "${{ secrets.fly_api_token }}"),
                   ("DEPLOY_APP", "${{ inputs.app }}"), ("DEPLOY_CONFIG", "${{ inputs.config }}"),
                   ("DEPLOY_IMAGE", "${{ inputs.image }}"), ("DEPLOY_STRATEGY", "${{ inputs.strategy }}"),
                   ("FLYCTL", "${{ steps.flyctl.outputs.flyctl }}"),
                   ("FLYCTL_VERSION", "${{ steps.flyctl.outputs.version }}"),
                   ("PAYLOAD_DIR", "${{ runner.temp }}/fly-deploy-payload/payload")):
    if env.get(key) != value:
        errs.append(f"the deploy step must set {key} to {value}")
    if key not in ("FLY_API_TOKEN", "PAYLOAD_DIR") and plan["env"].get(key) != value:
        errs.append(f"the check step must read the same {key} as the deploy step")
keep = re.search(r"ci-helpers-env '([A-Za-z0-9_ ]+)' \\\n", fly["run"])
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
if '. "$run_lib/scripts/lib_path.sh" secret\n' not in fly["run"]:
    errs.append("the deploy step holds a secret: its PATH must be lib_path.sh secret")
if not fly["run"].rstrip().endswith('/bin/bash "$run_lib/scripts/fly_deploy.sh" deploy\nCI_HELPERS_RUN\n)"'):
    errs.append("the deploy step must end by running fly_deploy.sh deploy from the checked copy")
for label, s in (("check", plan), ("pack", pack), ("install", install)):
    for k in s["env"]:
        if s["env"][k] != "" and k not in ("LIB", "LIB_HASH") and f'{k}="${k}"' not in s["run"]:
            errs.append(f"{k} is in the {label} step's env and not passed into its clean environment")

# Concurrency: one deploy per app, never cancelled.
conc = d.get("concurrency") or {}
if conc.get("cancel-in-progress") != "${{ inputs.dry_run }}":
    errs.append("only a dry run may be cancelled")
if "inputs.concurrency_key || inputs.app" not in str(conc.get("group")) or "inputs.dry_run && github.ref || 'deploy'" not in str(conc.get("group")):
    errs.append("deploys of one app share a group; dry runs key on the ref")
outs = call["outputs"]
for name, value in (("deployed", "${{ jobs.deploy.outputs.deployed || 'false' }}"), ("files", "${{ jobs.deploy.outputs.files }}")):
    if outs.get(name, {}).get("value") != value:
        errs.append(f"output {name} must be {value}")
if deploy["outputs"] != {"deployed": "${{ steps.fly.outputs.deployed }}", "files": "${{ steps.plan.outputs.files }}"}:
    errs.append("the deploy job reports deployed from the deploy step and files from the check step")

open(f"{work}/record.sh", "w").write(record["run"])
for key, s in (("pack", pack), ("isolate", isolate), ("plan", plan), ("fly", fly), ("release", release)):
    open(f"{work}/{key}.sh", "w").write(s["run"])
    open(f"{work}/{key}.env", "w").write("".join(f"{k}\n" for k, v in s["env"].items() if v == ""))
for e in errs:
    print(f"FAIL {e}")
sys.exit(1 if errs else 0)
PY
echo "ok   fly-deploy.yml: two jobs with contents: read, the secret in one step that dry_run skips, flyctl pinned and never local"

# ------------------------------------------------------------------ the tools
rt="$work/rt"; mkdir -p "$rt" "$work/home" "$work/stub" "$work/bin"
real_path="$PATH"
version="$(sed -n 's/^FLYCTL_VERSION=//p' "$pins")"
# The shape of a Fly.io token (a scheme, a space, two comma-separated parts),
# made here so no token-like literal is in the file.
token="FlyV1 fm2_$(printf 'a%.0s' 1 2 3 4 5 6 7 8),fm2_$(printf 'b%.0s' 1 2 3 4 5 6 7 8)"

# A stand-in flyctl. It records how it was started in files whose paths are
# written into it: the deploy step gives it no variable of this test's.
# $work/stub.conf sets what it reports.
cat > "$work/stub/flyctl" <<EOF
#!/bin/sh
calls="$work/calls"
STUB_VERSION="$version"; STUB_VERSION_RC=0; STUB_DEPLOY_RC=0; STUB_AGENT=0
. "$work/stub.conf"
EOF
cat >> "$work/stub/flyctl" <<'EOF'
{ printf 'flyctl'; for a in "$@"; do printf ' [%s]' "$a"; done; printf '\n'; } >> "$calls"
case "${1:-}" in
  version)
    /usr/bin/env > "$calls.version-env"
    echo "flyctl v$STUB_VERSION linux/amd64 Commit: 0000000 BuildDate: 2026-01-01T00:00:00Z"
    exit "$STUB_VERSION_RC" ;;
  deploy)
    /usr/bin/env > "$calls.env"
    pwd -P > "$calls.cwd"
    /bin/cat > "$calls.stdin"
    { /usr/bin/stat -c '%a' "$HOME/.." 2>/dev/null || /usr/bin/stat -f '%Lp' "$HOME/.."; } > "$calls.homemode"
    # What flyctl's agent leaves behind when a deploy starts one.
    if [ "$STUB_AGENT" = 1 ]; then
      /bin/mkdir -p "$HOME/.fly"
      /usr/bin/python3 -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$HOME/.fly/fly-agent.sock"
    fi
    echo "deploying"
    exit "$STUB_DEPLOY_RC" ;;
  agent)
    /usr/bin/env > "$calls.agent-env" ;;
esac
exit 0
EOF
chmod +x "$work/stub/flyctl"
: > "$work/stub.conf"
flyctl="$work/stub/flyctl"

# run <case> <mode> [NAME=value ...]: the script with nothing of this
# shell's environment. RUN_CWD is the directory. stdin holds a line:
# flyctl must not get it.
RUN_CWD="$work"
echo "the runner's stdin" > "$work/stdin"
# The script's own variable names, exported by the caller: plan and deploy
# get every one, and none may reach flyctl. `_` is the shell's own.
own_env=()
while IFS= read -r own_name; do own_env+=("$own_name=caller-$own_name"); done < "$work/own-names"
[[ ${#own_env[@]} -ge 20 ]] || { echo "FAIL premise: fly_deploy.sh has ${#own_env[@]} variables of its own; expected 20 or more" >&2; exit 1; }
# own_reached < <env record>: the lower-case names in it. An empty record
# is reported too, and the callers count a missing one: neither shows
# that nothing reached the tool.
own_reached() {
  local line seen=0
  while IFS= read -r line; do
    seen=1
    case "$line" in _=*) ;; [a-z_]*=*) printf '%s ' "${line%%=*}" ;; esac
  done
  [[ "$seen" == 1 ]] || printf '(an empty record) '
}
run() {
  local c="$1" mode="$2"; shift 2
  : > "$work/$c.out"; : > "$work/$c.summary"; : > "$work/calls"
  rm -f "$work/calls.env" "$work/calls.cwd" "$work/calls.stdin" "$work/calls.version-env" "$work/calls.homemode" "$work/calls.agent-env"
  rc=0
  ( cd "$RUN_CWD" && env -i PATH="$real_path" HOME="$work/home" RUNNER_TEMP="$rt" \
      GITHUB_OUTPUT="$work/$c.out" GITHUB_STEP_SUMMARY="$work/$c.summary" "$@" \
      /bin/bash "$script" "$mode" ) < "$work/stdin" > "$work/$c.log" 2>&1 || rc=$?
}
left_in_rt() { find "$rt" -mindepth 1 -maxdepth 1 -name 'fly-deploy.*' -print -quit; }
refused() {  # refused <case> <label> <message>
  if [[ "$rc" != 1 ]] || ! grep -q -F -- "$3" "$work/$1.log"; then
    bad "$2: exit $rc; expected 1 and '$3'"; show "$1"
  elif grep -q '^flyctl \[deploy\]' "$work/calls"; then
    bad "$2: refused, but flyctl deploy was started first"
  elif [[ -n "$(left_in_rt)" ]]; then
    bad "$2: refused, and a private directory is left in RUNNER_TEMP"
  elif grep -q -F -- "$token" "$work/$1.log" "$work/$1.out" "$work/$1.summary"; then
    bad "$2: refused, and the token is in the output"
  else
    echo "ok   refused: $2"
  fi
}

# ------------------------------------------------------------------- install
# A stand-in release archive, a curl that serves it and records the URL, and
# a uname that reports the platform under test.
mkdir -p "$work/pkg"
printf '#!/bin/sh\necho stand-in\n' > "$work/pkg/flyctl"
chmod +x "$work/pkg/flyctl"
tar -czf "$work/fake.tar.gz" -C "$work/pkg" flyctl
fake_sha="$(sha "$work/fake.tar.gz" | cut -d' ' -f1)"
cat > "$work/bin/curl" <<EOF
#!/bin/sh
out=""; url=""
while [ \$# -gt 0 ]; do
  case "\$1" in -o) out="\$2"; shift 2 ;; --proto|--proto-redir|--retry|--retry-delay) shift 2 ;; -*) shift ;; *) url="\$1"; shift ;; esac
done
echo "\$url" >> "$work/curl.calls"
cp "$work/fake.tar.gz" "\$out"
EOF
cat > "$work/bin/uname" <<EOF
#!/bin/sh
. "$work/uname.conf"
case "\$1" in -s) echo "\$FAKE_OS" ;; -m) echo "\$FAKE_ARCH" ;; esac
EOF
chmod +x "$work/bin/curl" "$work/bin/uname"
platform() { printf 'FAKE_OS=%s\nFAKE_ARCH=%s\n' "$1" "$2" > "$work/uname.conf"; }
write_pins() {  # write_pins <version> <linux x86_64 digest>
  printf '# a comment\nFLYCTL_VERSION=%s\nFLYCTL_SHA256_LINUX_X86_64=%s\nFLYCTL_SHA256_MACOS_ARM64=%s\n' "$1" "$2" "$fake_sha" > "$work/pins.env"
}
install() {  # install <case>
  local c="$1"; shift
  : > "$work/$c.out"; : > "$work/curl.calls"
  rm -rf "$work/irt"; mkdir "$work/irt"
  rc=0
  env -i PATH="$work/bin:$real_path" HOME="$work/home" RUNNER_TEMP="$work/irt" GITHUB_OUTPUT="$work/$c.out" \
    TOOLCHAIN_PINS="$work/pins.env" "$@" /bin/bash "$installer" > "$work/$c.log" 2>&1 || rc=$?
}
install_refused() {  # <case> <label> <exit> <message> <curl may have run: yes|no>
  if [[ "$rc" != "$3" ]] || ! grep -q -F -- "$4" "$work/$1.log"; then
    bad "install: $2: exit $rc; expected $3 and '$4'"; show "$1"
  elif [[ -n "$(find "$work/irt" -mindepth 1 -print -quit)" ]]; then
    bad "install: $2: refused, and something is left in RUNNER_TEMP"
  elif [[ -n "$(out "$1" flyctl)" ]]; then
    bad "install: $2: refused, and a flyctl path was written to the outputs"
  elif [[ "$5" == no && -s "$work/curl.calls" ]]; then
    bad "install: $2: refused, but only after a download"
  else
    echo "ok   install refused: $2"
  fi
}

platform Linux x86_64; write_pins 9.8.7 "$fake_sha"
install i1
bin="$(out i1 flyctl)"
if [[ "$rc" != 0 || "$(out i1 version)" != 9.8.7 || ! -x "$bin" || "$bin" != "$work/irt/flyctl."*/bin/flyctl ]]; then
  bad "install on Linux x86_64: exit $rc, flyctl '$bin'"; show i1
elif [[ "$(cat "$work/curl.calls")" != "https://github.com/superfly/flyctl/releases/download/v9.8.7/flyctl_9.8.7_Linux_x86_64.tar.gz" ]]; then
  bad "install on Linux x86_64 fetched $(cat "$work/curl.calls")"
elif [[ -n "$(find "$work/irt" -name '*.tar.gz' -print -quit)" ]]; then
  bad "install leaves the archive beside the binary"
else
  echo "ok   install: the pinned release archive for Linux x86_64, its sha256 checked, one binary in a private directory"
fi
platform Darwin arm64
install i2
if [[ "$rc" != 0 || "$(cat "$work/curl.calls")" != "https://github.com/superfly/flyctl/releases/download/v9.8.7/flyctl_9.8.7_macOS_arm64.tar.gz" ]]; then
  bad "install on macOS arm64: exit $rc, fetched $(cat "$work/curl.calls")"; show i2
else
  echo "ok   install: macOS arm64 takes its own archive and its own pin"
fi
platform Linux x86_64; write_pins 9.8.7 "$(printf '%064d' 1)"
install i3; install_refused i3 "an archive that is not the pinned one" 1 "checksum mismatch" yes
platform Linux aarch64; write_pins 9.8.7 "$fake_sha"
install i4; install_refused i4 "a platform with no pin" 2 "no sha256 pinned for flyctl_9.8.7_Linux_arm64.tar.gz" no
platform Linux riscv64
install i5; install_refused i5 "an architecture flyctl is not pinned for" 2 "unsupported architecture" no
platform MINGW64_NT-10.0 x86_64
install i6; install_refused i6 "an OS flyctl is not pinned for" 2 "unsupported runner OS" no
platform Linux x86_64; write_pins latest "$fake_sha"
install i7; install_refused i7 "a version that is not X.Y.Z" 2 "not X.Y.Z" no
write_pins 9.8.7 "$fake_sha"
install i8 TOOLCHAIN_PINS="$work/no-such-file"; install_refused i8 "no pins file" 2 "TOOLCHAIN_PINS is not a file" no
# An archive without the binary.
mv "$work/pkg/flyctl" "$work/pkg/other"; tar -czf "$work/fake.tar.gz" -C "$work/pkg" other
write_pins 9.8.7 "$(sha "$work/fake.tar.gz" | cut -d' ' -f1)"
install i9; install_refused i9 "an archive with no flyctl in it" 1 "cannot unpack flyctl" yes

# --------------------------------------------------------------------- stage
src="$work/checkout"; mkdir -p "$src"
cp -R "$fixture/." "$src/"
echo 8 > "$src/BUILD"
# What a library checkout leaves at the root of a caller's tree.
mkdir -p "$src/.ci-helpers-publication/vendor" "$src/.git"
echo x > "$src/.ci-helpers-publication/vendor/file"; echo x > "$src/.git/config"
# stage <case> <source dir> <excludes> [NAME=value ...]: into a fresh $work/pack.
stage() {
  local c="$1" dir="$2" ex="$3"; shift 3
  rm -rf "$work/pack"; mkdir "$work/pack"
  RUN_CWD="$dir" run "$c" stage SOURCE_DIR=. SOURCE_ROOT="$src" OUT_DIR="$work/pack" PAYLOAD_EXCLUDES="$ex" "$@"
}
unpack() {  # the deploy job's side: $work/pack into a fresh $work/in
  rm -rf "$work/in"; mkdir "$work/in"
  python3 -I "$root/scripts/safe_untar.py" "$work/pack/payload.tar.gz" "$work/in" 'payload' > /dev/null
}
listing() { (cd "$1" && find . -mindepth 1 | LC_ALL=C sort | tr '\n' ' '); }

stage s1 "$src" ".git, drafts ,"
want="./BUILD ./Dockerfile ./README.md ./bin ./bin/run.sh ./fly.toml ./latest "
if [[ "$rc" != 0 || "$(out s1 files)" != 5 ]]; then
  bad "stage on the fixture: exit $rc, files '$(out s1 files)'"; show s1
else
  unpack
  if [[ "$(listing "$work/in/payload")" != "$want" ]]; then
    bad "the payload holds '$(listing "$work/in/payload")'; expected '$want'"
  elif [[ ! -x "$work/in/payload/bin/run.sh" || "$(readlink "$work/in/payload/latest")" != bin/run.sh ]]; then
    bad "the payload lost the execute bit of bin/run.sh or the symlink latest"
  elif [[ -n "$(find "$work/pack" -mindepth 1 ! -name payload.tar.gz -print -quit)" ]]; then
    bad "stage left something beside payload.tar.gz in OUT_DIR"
  else
    echo "ok   stage: 5 files, the excludes and the library checkouts left out, the mode and the link kept"
  fi
fi
payload="$work/payload"; rm -rf "$payload"; cp -RP "$work/in/payload" "$payload"

stage_refused() {  # <case> <label> <message>
  if [[ "$rc" != 1 ]] || ! grep -q -F -- "$3" "$work/$1.log"; then
    bad "stage: $2: exit $rc; expected 1 and '$3'"; show "$1"
  elif [[ -e "$work/pack/payload.tar.gz" || -n "$(out "$1" files)" ]]; then
    bad "stage: $2: refused, but a payload was written"
  else
    echo "ok   stage refused: $2"
  fi
}
mkdir -p "$work/outside"; cp "$fixture/fly.toml" "$work/outside/"
stage s2 "$work/outside" ""; stage_refused s2 "an app directory outside the checkout" "resolves outside the checkout"
mkdir -p "$src/empty-app"; echo x > "$src/empty-app/Dockerfile"
stage s3 "$src/empty-app" ""; stage_refused s3 "an app directory without fly.toml" "there is no fly.toml in the app directory"
stage s4 "$src" "" DEPLOY_CONFIG=fly.production.toml; stage_refused s4 "a config input that names no file" "there is no fly.production.toml"
stage s5 "$src" "" DEPLOY_CONFIG=../fly.toml; stage_refused s5 "a config with a .. segment" "holds an empty, . or .. segment"
stage s6 "$src" "" DEPLOY_CONFIG=/etc/hostname; stage_refused s6 "an absolute config" "must be a path relative to the app directory"
stage s7 "$src" "fly.toml"; stage_refused s7 "excludes that leave the config out" "there is no fly.toml in the app directory"
mkdir -p "$src/linked"; cp "$fixture/fly.toml" "$src/linked/"; ln -s /etc/hostname "$src/linked/abs"
stage s8 "$src/linked" ""; stage_refused s8 "an absolute symlink" "is absolute or holds '..'"
rm "$src/linked/abs"; ln -s ../fly.toml "$src/linked/up"
stage s9 "$src/linked" ""; stage_refused s9 "a symlink that points up" "is absolute or holds '..'"
rm "$src/linked/up"; rm "$src/linked/fly.toml"; ln -s ../fly.toml "$src/linked/fly.toml"
stage s10 "$src/linked" "" ; stage_refused s10 "a config that is a symlink out of the app directory" "is absolute or holds '..'"
rm -rf "$src/linked"; mkdir -p "$src/pipe"; cp "$fixture/fly.toml" "$src/pipe/"; mkfifo "$src/pipe/fifo"
stage s11 "$src/pipe" ""; stage_refused s11 "a fifo" "is a device, fifo or socket"
stage s12 "$src/pipe" "fifo"
if [[ "$rc" != 0 || "$(out s12 files)" != 1 ]]; then bad "stage with the fifo excluded: exit $rc"; show s12
else echo "ok   stage: what payload_excludes names is not read at all"; fi
rm -rf "$src/pipe" "$src/empty-app"
good_sha="$(sha "$src/fly.toml" | cut -d' ' -f1)"
stage s13 "$src" ".git,drafts" CONFIG_SHA256="$good_sha"
if [[ "$rc" != 0 || "$(out s13 files)" != 5 ]]; then bad "stage with the config's own digest: exit $rc"; show s13
else echo "ok   stage: a config that is the one recorded before the build passes"; fi
stage s14 "$src" ".git,drafts" CONFIG_SHA256="$(printf 'another config' | sha | cut -d' ' -f1)"
stage_refused s14 "a config the build rewrote" "fly.toml changed after the checkout"

# ---------------------------------------------------------------------- plan
RUN_CWD="$work"
# plan <case> [NAME=value ...]: every setting valid, then the overrides.
plan() {
  local c="$1"; shift
  run "$c" plan PAYLOAD_DIR="$payload" DEPLOY_APP=ci-helpers-fixture DEPLOY_CONFIG=fly.toml DEPLOY_IMAGE= \
    DEPLOY_STRATEGY= FLYCTL="$flyctl" FLYCTL_VERSION="$version" FLY_API_TOKEN="$token" FLY_ACCESS_TOKEN="$token" \
    "${own_env[@]}" "$@"
}
plan p1
if [[ "$rc" != 0 || "$(out p1 files)" != 5 || "$(out p1 deployed)" != false ]]; then
  bad "plan on the fixture's payload: exit $rc, files '$(out p1 files)', deployed '$(out p1 deployed)'"; show p1
elif [[ "$(cat "$work/calls")" != "flyctl [version]" ]]; then
  bad "plan started flyctl as: $(tr '\n' ';' < "$work/calls"); expected version only"
elif grep -q -e '^FLY_API_TOKEN=' -e '^FLY_ACCESS_TOKEN=' -e fm2_ "$work/calls.version-env"; then
  bad "plan gave flyctl the token"
elif [[ -n "$(own_reached < "$work/calls.version-env" || echo missing)" ]]; then
  bad "plan: the caller's export of the script's own $(own_reached < "$work/calls.version-env")reached flyctl version"
elif grep -q "^HOME=$work/home\$" "$work/calls.version-env" || ! grep -q "^HOME=$rt/fly-deploy\..*/home\$" "$work/calls.version-env"; then
  bad "plan ran flyctl with the runner's HOME, not a private one"
elif ! grep -q '^FLY_NO_UPDATE_CHECK=1$' "$work/calls.version-env" || ! grep -q '^FLY_SEND_METRICS=false$' "$work/calls.version-env"; then
  bad "plan ran flyctl with its update check or its metrics on"
elif [[ -n "$(left_in_rt)" ]]; then
  bad "plan left its private directory in RUNNER_TEMP"
elif grep -q -F -- "$token" "$work/p1.log" "$work/p1.out" "$work/p1.summary"; then
  bad "plan printed the token"
elif ! grep -q "Checked. This step sent nothing." "$work/p1.summary"; then
  bad "plan wrote no summary"
else
  echo "ok   plan: 5 files, deployed=false, flyctl started for version only, without the token, in a private HOME"
fi
for bad_app in "" "Ci-Helpers" "-app" "app-" "my app" "--help" "app.name" "app/name" "$(printf 'a%.0s' $(seq 1 64))"; do
  plan p2 DEPLOY_APP="$bad_app"
  if [[ -z "$bad_app" ]]; then refused p2 "an empty app" "app is empty"
  else refused p2 "app '$bad_app'" "app is not a Fly.io app name"; fi
done
plan p3 DEPLOY_APP="$(printf 'a%.0s' $(seq 1 63))"
if [[ "$rc" != 0 ]]; then bad "plan refuses a 63-character app name"; show p3; else echo "ok   plan: a 63-character app name passes"; fi
for bad_image in "-i" "--image=x" "my image" "img;id" "\$(id)"; do
  plan p4 DEPLOY_IMAGE="$bad_image"; refused p4 "image '$bad_image'" "image is not an image reference"
done
for good_image in "registry.fly.io/ci-helpers-fixture:v1" "ghcr.io/owner/app@sha256:$(printf '%064d' 1)" "localhost:5000/app:1"; do
  plan p5 DEPLOY_IMAGE="$good_image"
  if [[ "$rc" != 0 ]]; then bad "plan refuses the image '$good_image'"; show p5; fi
done
echo "ok   plan: a tag, a digest and a registry with a port pass as image"
for bad_strategy in "blue" "ROLLING" "rolling --yes" "-x"; do
  plan p6 DEPLOY_STRATEGY="$bad_strategy"; refused p6 "strategy '$bad_strategy'" "strategy must be empty, rolling, immediate, canary or bluegreen"
done
for good_strategy in rolling immediate canary bluegreen; do
  plan p7 DEPLOY_STRATEGY="$good_strategy"
  if [[ "$rc" != 0 ]]; then bad "plan refuses the strategy '$good_strategy'"; show p7; fi
done
echo "ok   plan: the four strategies pass"
plan p8 DEPLOY_CONFIG=other.toml; refused p8 "a config that is not in the payload" "there is no other.toml in the app directory"
plan p9 DEPLOY_CONFIG=bin/../fly.toml; refused p9 "a config with a .. segment" "holds an empty, . or .. segment"
plan p10 DEPLOY_CONFIG=--config; refused p10 "a config that is an option" "must be a path relative to the app directory"
plan p11 DEPLOY_CONFIG=latest; refused p11 "a config that is a symlink" "there is no latest in the app directory"
plan p12 PAYLOAD_DIR="$work/no-such-dir"; refused p12 "no payload" "PAYLOAD_DIR is not a directory"
plan p13 FLYCTL=; refused p13 "no flyctl" "FLYCTL is not the flyctl binary"
plan p14 FLYCTL=stub/flyctl; refused p14 "a relative flyctl path" "FLYCTL is not the flyctl binary"
ln -s "$flyctl" "$work/stub/link"
plan p15 FLYCTL="$work/stub/link"; refused p15 "a flyctl that is a symlink" "FLYCTL is not the flyctl binary"
plan p16 FLYCTL_VERSION=9.9.9; refused p16 "a flyctl that reports another version" "the flyctl binary is not the pinned 9.9.9"
plan p17 FLYCTL_VERSION="${version%?}"; refused p17 "a version that is a prefix of the binary's" "the flyctl binary is not the pinned"
plan p18 FLYCTL_VERSION=; refused p18 "no flyctl version" "FLYCTL_VERSION is not a release version"
echo "STUB_VERSION_RC=1" > "$work/stub.conf"
plan p19; refused p19 "a flyctl that does not start" "the flyctl binary does not start on this runner"
: > "$work/stub.conf"

# -------------------------------------------------------------------- deploy
# deploy <case> [NAME=value ...]: every setting and the secret set, then the overrides.
deploy() {
  local c="$1"; shift
  run "$c" deploy PAYLOAD_DIR="$payload" DEPLOY_APP=ci-helpers-fixture DEPLOY_CONFIG=fly.toml DEPLOY_IMAGE= \
    DEPLOY_STRATEGY= FLYCTL="$flyctl" FLYCTL_VERSION="$version" FLY_API_TOKEN="$token" DEPLOY_OTHER=1 \
    "${own_env[@]}" "$@"
}
deploy d1 FLY_API_TOKEN=; refused d1 "no token" "fly_api_token is not set"
deploy d2 FLY_API_TOKEN=$'  \n'; refused d2 "a token of white space" "fly_api_token is not set"
deploy d3 FLY_API_TOKEN="first${token}"$'\n'"second"; refused d3 "a token of two lines" "holds a line break or another control character"
deploy d4 DEPLOY_APP=--help; refused d4 "a setting plan refuses, in deploy too" "app is not a Fly.io app name"
# FLY_ACCESS_TOKEN is the other name flyctl reads: it is never the token.
deploy d5 FLY_API_TOKEN= FLY_ACCESS_TOKEN="$token"; refused d5 "a token under the name the workflow does not set" "fly_api_token is not set"

deploy d6 FLY_API_TOKEN="$token"$'\r\n'
want="flyctl [version]
flyctl [deploy] [--app] [ci-helpers-fixture] [--config] [./fly.toml] [--remote-only]"
if [[ "$rc" != 0 || "$(out d6 deployed)" != true || "$(out d6 files)" != 5 ]]; then
  bad "deploy with the stand-in flyctl: exit $rc, deployed '$(out d6 deployed)'"; show d6
elif [[ "$(cat "$work/calls")" != "$want" ]]; then
  bad "deploy started flyctl as:"; sed 's/^/     | /' "$work/calls"
elif ! grep -q -x -F "FLY_API_TOKEN=$token" "$work/calls.env"; then
  bad "flyctl deploy did not get the token, without its line end, as FLY_API_TOKEN"
elif grep -q -e '^FLY_API_TOKEN=' -e fm2_ "$work/calls.version-env"; then
  bad "the version check got the token"
elif [[ -n "$(own_reached < "$work/calls.version-env" || echo missing)$(own_reached < "$work/calls.env" || echo missing)" ]]; then
  bad "deploy: the caller's export of the script's own $(own_reached < "$work/calls.version-env")$(own_reached < "$work/calls.env")reached flyctl"
elif grep -q -F -- "$token" "$work/calls" "$work/d6.log" "$work/d6.out" "$work/d6.summary"; then
  bad "the token is an argument of flyctl or in the output"
elif grep -q '^FLY_ACCESS_TOKEN=' "$work/calls.env"; then
  bad "flyctl deploy got FLY_ACCESS_TOKEN"
elif [[ "$(cat "$work/calls.cwd")" != "$payload" ]]; then
  bad "flyctl deploy ran in $(cat "$work/calls.cwd"), not in the payload"
elif [[ -s "$work/calls.stdin" ]]; then
  bad "flyctl deploy could read the runner's stdin"
elif ! grep -q "^HOME=$rt/fly-deploy\..*/home\$" "$work/calls.env" || [[ "$(cat "$work/calls.homemode")" != 700 ]]; then
  bad "flyctl deploy did not run with a private HOME in a 0700 directory"
elif ! grep -q '^FLY_NO_UPDATE_CHECK=1$' "$work/calls.env" || ! grep -q '^FLY_SEND_METRICS=false$' "$work/calls.env"; then
  bad "flyctl deploy ran with its update check or its metrics on"
elif grep -q -E '^FLY_(APP|APP_NAME|CONFIG|IMAGE|STRATEGY|REGION|LOCAL_ONLY)=' "$work/calls.env"; then
  bad "a setting reached flyctl as a FLY_* variable: $(grep -E '^FLY_' "$work/calls.env" | cut -d= -f1 | tr '\n' ' ')"
elif [[ -n "$(left_in_rt)" ]]; then
  bad "deploy left its private directory in RUNNER_TEMP"
elif ! grep -q "Deployed \`ci-helpers-fixture\`" "$work/d6.summary"; then
  bad "deploy wrote no summary"
else
  echo "ok   deploy: flyctl deploy --remote-only in the payload, the token in its environment only, a private HOME removed afterwards"
fi
deploy d7 DEPLOY_IMAGE=registry.fly.io/ci-helpers-fixture:v1 DEPLOY_STRATEGY=bluegreen DEPLOY_CONFIG=bin/../fly.toml
refused d7 "a config with a .. segment, in deploy too" "holds an empty, . or .. segment"
mkdir -p "$payload/deploy"; cp "$payload/fly.toml" "$payload/deploy/staging.toml"
deploy d8 DEPLOY_IMAGE=registry.fly.io/ci-helpers-fixture:v1 DEPLOY_STRATEGY=bluegreen DEPLOY_CONFIG=deploy/staging.toml
want="flyctl [version]
flyctl [deploy] [--app] [ci-helpers-fixture] [--config] [./deploy/staging.toml] [--remote-only] [--image] [registry.fly.io/ci-helpers-fixture:v1] [--strategy] [bluegreen]"
if [[ "$rc" != 0 || "$(cat "$work/calls")" != "$want" ]]; then
  bad "deploy with image, strategy and a config in a directory: exit $rc"; sed 's/^/     | /' "$work/calls"; show d8
else
  echo "ok   deploy: image and strategy are passed as --image and --strategy, still with --remote-only"
fi
rm -rf "$payload/deploy"
echo "STUB_DEPLOY_RC=3" > "$work/stub.conf"
deploy d9
if [[ "$rc" != 1 || "$(out d9 deployed)" == true ]] || ! grep -q "flyctl deploy exited 3" "$work/d9.log"; then
  bad "a failing flyctl deploy: exit $rc, deployed '$(out d9 deployed)'; expected 1 and no deployed=true"; show d9
elif [[ -n "$(left_in_rt)" ]] || grep -q -F -- "$token" "$work/d9.log" "$work/d9.out" "$work/d9.summary"; then
  bad "a failing flyctl deploy left its private directory, or the token in the output"
else
  echo "ok   deploy: a failing flyctl fails the step, reports no deploy and leaves nothing"
fi
echo "STUB_AGENT=1" > "$work/stub.conf"
deploy d10
if [[ "$rc" != 0 || "$(tail -n 1 "$work/calls")" != "flyctl [agent] [stop]" ]]; then
  bad "a deploy that leaves flyctl's agent running: exit $rc, last call '$(tail -n 1 "$work/calls")'; expected agent stop"; show d10
elif grep -q -e '^FLY_API_TOKEN=' -e fm2_ "$work/calls.agent-env" || [[ -n "$(left_in_rt)" ]]; then
  bad "the agent stop got the token, or the private directory is left"
elif [[ -n "$(own_reached < "$work/calls.agent-env" || echo missing)" ]]; then
  bad "the caller's export of the script's own $(own_reached < "$work/calls.agent-env")reached flyctl agent stop"
else
  echo "ok   deploy: an agent flyctl left running is stopped, without the token, before its home is removed"
fi
: > "$work/stub.conf"
run u1 publish
if [[ "$rc" != 2 ]]; then bad "an unknown mode: exit $rc; expected 2"; else echo "ok   an unknown mode is a usage error"; fi

# ---------------------------------------------------------- plan, the config
# The config is the caller's and flyctl reads it with the token: a local
# file it names must be inside the payload. cfg <text>: a copy of the
# payload whose fly.toml is <text>.
cfg() {
  chmod -R u+w "$work/cp" 2>/dev/null || true
  rm -rf "$work/cp"; cp -RP "$payload" "$work/cp"
  printf '%s\n' "$1" > "$work/cp/fly.toml"
}
cfg_plan() { plan "$1" PAYLOAD_DIR="$work/cp" "${@:2}"; }
cfg_refused() {  # <label> <message>: plan and deploy both refuse, and flyctl never starts
  cfg_plan c1
  if [[ -s "$work/calls" ]]; then bad "$1: flyctl was started on a refused config: $(tr '\n' ';' < "$work/calls")"; fi
  refused c1 "config with $1" "$2"
  deploy c2 PAYLOAD_DIR="$work/cp"
  refused c2 "config with $1, in deploy too" "$2"
}
base='app = "ci-helpers-fixture"'
cfg "$base"$'\n[build]\n  dockerfile = "/etc/hostname"'
cfg_refused "an absolute build.dockerfile" "build.dockerfile is an absolute path"
cfg "$base"$'\n[build]\n  dockerfile = "../../etc/hostname"'
cfg_refused "a build.dockerfile with .." "build.dockerfile holds a '..' segment"
cfg "$base"$'\n[build]\n  dockerfile = "bin/../../Dockerfile"'
cfg_refused "a build.dockerfile with .. in the middle" "build.dockerfile holds a '..' segment"
cfg "$base"$'\n[build]\n  ignorefile = "/home/runner/.netrc"'
cfg_refused "an absolute build.ignorefile" "build.ignorefile is an absolute path"
cfg "$base"$'\n[build]\n  dockerfile = "~/Dockerfile"'
cfg_refused "a build.dockerfile under ~" "build.dockerfile is an absolute path"
cfg "$base"$'\n[[files]]\n  guest_path = "/data/key"\n  local_path = "/home/runner/.ssh/id_ed25519"'
cfg_refused "an absolute files.local_path" "files[0].local_path is an absolute path"
cfg "$base"$'\n[[files]]\n  guest_path = "/a"\n  raw_value = "eA=="\n[[files]]\n  guest_path = "/b"\n  local_path = "../../../etc/passwd"'
cfg_refused "a second files.local_path with .." "files[1].local_path holds a '..' segment"
cfg "$base"$'\n[processes]\n  app = "run"\n[[machine.files]]\n  guest_path = "/b"\n  local_path = "/etc/passwd"'
cfg_refused "a local_path in a nested section" "machine.files[0].local_path is an absolute path"
cfg "$base"$'\n[[vm]]\n  [[vm.containers]]\n    [[vm.containers.files]]\n      local_path = "/proc/self/environ"'
cfg_refused "a local_path three sections down" "vm[0].containers[0].files[0].local_path is an absolute path"
# A machine config and a compose file name further files (volumes, env
# files, build contexts) nothing here reads: refused whatever they hold.
cfg "$base"$'\n[experimental]\n  machine_config = "/etc/machine.json"'
cfg_refused "an absolute machine_config file" "experimental.machine_config is refused"
cfg "$base"$'\n[experimental]\n  machine_config = "machine.json"'
cfg_refused "a machine_config file in the payload" "experimental.machine_config is refused"
cfg "$base"$'\n[experimental]\n  machine_config = \'{"files": [{"guest_path": "/k", "local_path": "/etc/passwd"}]}\''
cfg_refused "an inline machine_config" "experimental.machine_config is refused"
cfg "$base"$'\n[experimental]\n  machine_config = \' \t{"init": {}}\''
cfg_refused "an inline machine_config after white space" "experimental.machine_config is refused"
cfg "$base"$'\n[processes]\n  app = "run"\n[[vm]]\n  [vm.machine_config]\n    image = "x"'
cfg_refused "a machine_config table in a nested section" "vm[0].machine_config is refused"
cfg "$base"$'\n[build.compose]\n  file = "../compose.yml"'
cfg_refused "a compose file with .." "build.compose is refused"
cfg "$base"$'\n[build.compose]\n  file = "compose.yml"'
cfg_refused "a compose file in the payload" "build.compose is refused"
cfg "$base"$'\n[build.compose]'
cfg_refused "an empty build.compose table" "build.compose is refused"
cfg "$base"$'\n[build]\n  compose = "compose.yml"'
cfg_refused "a compose string" "build.compose is refused"
# [[statics]] reads a relative guest_path on the runner.
cfg "$base"$'\n[[statics]]\n  guest_path = "../../../etc"\n  url_prefix = "/s"'
cfg_refused "a statics guest_path with .." "statics[0].guest_path holds a '..' segment"
cfg "$base"$'\n[[statics]]\n  guest_path = "/app/../../etc"\n  url_prefix = "/s"'
cfg_refused "an absolute guest_path with .." "statics[0].guest_path holds a '..' segment"
cfg "$base"; ln -s /etc "$work/cp/pub"
printf '%s\n' "$base" '[[statics]]' '  guest_path = "pub"' '  url_prefix = "/s"' > "$work/cp/fly.toml"
cfg_refused "a relative statics guest_path through a symlink out of the payload" "statics[0].guest_path resolves outside the app directory"
cfg "$base"$'\n[[statics]]\n  guest_path = 7\n  url_prefix = "/s"'
cfg_refused "a guest_path that is not a string" "statics[0].guest_path is not a string"
# flyctl matches keys without regard to case, and Unicode case folding maps
# U+017F (long s) to s and U+212A (Kelvin sign) to k: a key that is not
# ASCII is refused, so no spelling of a checked key gets past. The bytes
# come from printf, to keep this file ASCII.
long_s="$(printf '\305\277')"; kelvin="$(printf '\342\204\252')"
cfg "$base"; printf '%s\n' "$base" "[build.\"compo${long_s}e\"]" '  file = "/etc/hostname"' > "$work/cp/fly.toml"
cfg_refused "compose spelled with U+017F" "is not letters, digits, _ and -"
cfg "$base"; printf '%s\n' "$base" '[build]' "  \"doc${kelvin}erfile\" = \"/etc/hostname\"" > "$work/cp/fly.toml"
cfg_refused "dockerfile spelled with U+212A" "is not letters, digits, _ and -"
cfg "$base"; printf '%s\n' "$base" '[[files]]' '  guest_path = "/k"' "  \"local_path${long_s}\" = \"/etc/passwd\"" > "$work/cp/fly.toml"
cfg_refused "a non-ASCII key beside the checked ones" "is not letters, digits, _ and -"
cfg "$base"; printf '%s\n' "$base" "[\"${long_s}tatics\"]" '  x = 1' > "$work/cp/fly.toml"
cfg_refused "a non-ASCII section name" "is not letters, digits, _ and -"
cfg "$base"; printf '%s\n' "$base" '[build]' '  "docker file" = "/etc/hostname"' > "$work/cp/fly.toml"
cfg_refused "a key with a space" "is not letters, digits, _ and -"
cfg "$base"$'\n[experimental]\n  "machine_config" = "m.json"'
cfg_refused "machine_config as a quoted key" "experimental.machine_config is refused"
cfg "$base"$'\n[experimental]\n  MACHINE_CONFIG = "m.json"'
cfg_refused "machine_config in capitals" "experimental.MACHINE_CONFIG is refused"
cfg "$base"$'\n[experimental]\n  machine-config = "m.json"'
cfg_refused "machine_config with a hyphen" "experimental.machine-config is refused"
cfg "$base"; printf '%s\n' "$base" '[env]' "  \"NAME_${long_s}\" = \"/etc/x\"" > "$work/cp/fly.toml"
cfg_plan c6
if [[ "$rc" != 0 ]]; then bad "plan refuses a non-ASCII name in a flat [env] table: exit $rc"; show c6
else echo "ok   plan: a flat [env] table keeps its own names, non-ASCII ones too"; fi
# A key this check does not know, with a path's name, is refused: the list
# of keys that may name a file is closed.
cfg "$base"$'\n[build]\n  context_dir = "."'
cfg_refused "an unknown key named like a directory" "build.context_dir is not a key this check knows"
cfg "$base"$'\n[build]\n  env_file = ".env"'
cfg_refused "an unknown key named like a file" "build.env_file is not a key this check knows"
cfg "$base"$'\n[deploy]\n  secrets_path = ["a", "b"]'
cfg_refused "an unknown key holding a list of paths" "deploy.secrets_path is not a key this check knows"
cfg "$base"$'\n[build.env_file]\n  name = "prod"'
cfg_refused "an unknown table named like a file" "build.env_file is not a key this check knows"
cfg "$base"$'\n[[deploy.config]]\n  name = "prod"'
cfg_refused "an unknown list of tables named like a config" "deploy.config is not a key this check knows"
cfg "$base"$'\n[[files]]\n  guest_path = "/k"\n  fly_src = "x"'
cfg_refused "an unknown key named like a source" "files[0].fly_src is not a key this check knows"
cfg "$base"$'\n[[files]]\n  guest_path = "/k"\n  [files.local_path]\n    a = "/etc/passwd"'
cfg_refused "a local_path that is a table" "files[0].local_path is a table"
cfg "$base"$'\n[build]\n  dockerfile = 7'
cfg_refused "a dockerfile that is not a string" "build.dockerfile is not a string"
cfg "$base"$'\n[build]\n  dockerfile = "docker\\\\Dockerfile"'
cfg_refused "a dockerfile with a backslash" "holds a control character or a backslash"
cfg "$base"$'\n[build]\n  dockerfile = "Dockerfile"'; ln -s /etc "$work/cp/esc"
printf '%s\n' "$base" '[build]' '  dockerfile = "esc/hostname"' > "$work/cp/fly.toml"
cfg_refused "a dockerfile through a symlink out of the payload" "build.dockerfile resolves outside the app directory"
cfg "$base"; ln -s /etc/hostname "$work/cp/hosts"
printf '%s\n' "$base" '[[files]]' '  guest_path = "/h"' '  local_path = "hosts"' > "$work/cp/fly.toml"
cfg_refused "a local_path that is a symlink out of the payload" "files[0].local_path resolves outside the app directory"
# A table named like a map of the caller's own names is skipped only when
# it is flat.
cfg "$base"$'\n[env]\n  A = "1"\n[[env.files]]\n  local_path = "/etc/passwd"'
cfg_refused "a local_path under a table named env" "env.files[0].local_path is an absolute path"
cfg "$base"$'\n[build]\n  Dockerfile = "/etc/hostname"'
cfg_refused "a key in another case" "build.Dockerfile is an absolute path"
# flyctl downloads a dockerfile that is an http(s) URL at deploy time.
cfg "$base"$'\n[build]\n  dockerfile = "https://example.com/Dockerfile"'
cfg_refused "a dockerfile that is a URL" "build.dockerfile is a URL"
cfg "$base"$'\n[build]\n  dockerfile = " HTTP:example.com/D"'
cfg_refused "a dockerfile that is a malformed URL" "build.dockerfile is a URL"
# Process group and check names are the caller's: one named like a path
# passes, and the check under it is still read.
cfg "$base"$'\n[processes]\n  config = "run"\n  web_dir = "serve"\n[checks.config]\n  type = "http"\n  port = 80\n  path = "/"'
cfg_plan c7
if [[ "$rc" != 0 ]]; then bad "plan refuses a process or check named config: exit $rc"; show c7
else echo "ok   plan: a process group or a check named like a path passes"; fi
cfg "$base"$'\n[checks.config]\n  machine_config = "m.json"'
cfg_refused "a machine_config under a named check" "checks.config.machine_config is refused"
cfg 'app = "ci-helpers-fixture'
cfg_refused "a file that is not TOML" "fly.toml is not valid TOML"
cfg '{"app": "ci-helpers-fixture", "build": {"dockerfile": "/etc/hostname"}}'
cfg_refused "JSON in a .toml file" "fly.toml is not valid TOML"
cfg "$base"; cp "$work/cp/fly.toml" "$work/cp/fly.json"
cfg_plan c3 DEPLOY_CONFIG=fly.json; refused c3 "a config that is not a .toml file" "does not end in .toml"
cp "$work/cp/fly.toml" "$work/cp/fly.yaml"
cfg_plan c3 DEPLOY_CONFIG=fly.yaml; refused c3 "a YAML config" "does not end in .toml"
# What a real config holds, and must keep passing: relative files, URL
# paths, paths inside the image, inline machine config.
mkdir -p "$work/keep"
cat > "$work/keep/fly.toml" <<'EOF'
app = "ci-helpers-fixture"
primary_region = "ams"

[build]
  dockerfile = "docker/Dockerfile.prod"
  ignorefile = ".dockerignore.prod"
  [build.args]
    FILE = "/etc/app.conf"

[deploy]
  release_command = "/app/bin/migrate --path /data/../db"

[experimental]
  cmd = ["/run.sh", "--config", "/etc/app/config.toml"]

[env]
  CONFIG_FILE = "/etc/app/config.toml"
  file = "/etc/app/other.conf"
  DOCKERFILE = "/srv/Dockerfile"

[[files]]
  guest_path = "/etc/app/config.toml"
  local_path = "bin/run.sh"

[[files]]
  guest_path = "/etc/app/token"
  secret_name = "APP_TOKEN"

[[mounts]]
  source = "data"
  destination = "/data"

[http_service]
  internal_port = 8080
  [[http_service.checks]]
    path = "/healthz"

[[statics]]
  guest_path = "/app/public"
  url_prefix = "/static"

[[statics]]
  guest_path = "bin"
  url_prefix = "/assets"
  index_document = "index.html"

[metrics]
  port = 9091
  path = "/metrics"
EOF
cfg "$(cat "$work/keep/fly.toml")"
cfg_plan c4
if [[ "$rc" != 0 || "$(cat "$work/calls")" != "flyctl [version]" ]]; then
  bad "plan refuses a config with relative files, URL paths and image paths: exit $rc"; show c4
else
  echo "ok   plan: a config with relative local files, URL paths, image paths and env names like FILE passes"
fi
plan c5
if [[ "$rc" != 0 ]] || ! grep -q "fly.toml: TOML, and every local file it names is inside the app directory" "$work/c5.log"; then
  bad "plan on the fixture's own config: exit $rc"; show c5
else
  echo "ok   plan: the fixture's config passes the check"
fi
chmod -R u+w "$work/cp" 2>/dev/null || true; rm -rf "$work/cp"

# ---------------------------------------------- the workflow's steps, as written
if [[ ! -x /usr/bin/python3 || ! -x /usr/bin/rsync && ! -x /bin/rsync ]]; then
  bad "/usr/bin/python3 or rsync is missing: the workflow's steps need them"
else
  # The library checkout as actions/checkout leaves it: the scripts, the pins
  # and a HEAD detached at the workflow's commit. The working tree's files,
  # so an uncommitted script is the one that runs.
  ws="$work/ws"; wrt="$work/wrt"; wf_sha=0123456789abcdef0123456789abcdef01234567
  mkdir -p "$ws/.ci-helpers-scripts/.git" "$wrt" "$work/hostile"
  cp -R "$root/scripts" "$ws/.ci-helpers-scripts/scripts"
  cp "$root/toolchain-pins.env" "$root/scanner-pins.env" "$ws/.ci-helpers-scripts/"
  echo "$wf_sha" > "$ws/.ci-helpers-scripts/.git/HEAD"
  : > "$work/iso.out"
  ( cd "$ws" && env -i PATH=/usr/bin:/bin HOME="$work/home" WF_SHA="$wf_sha" RUNNER_TEMP="$wrt" \
      GITHUB_OUTPUT="$work/iso.out" /bin/sh -e "$work/isolate.sh" ) > "$work/iso.log" 2>&1 \
    || { bad "the isolate step failed"; show iso; }
  lib="$(out iso lib)"; lib_hash="$(out iso hash)"
  # A flyctl first on the step's PATH: the deploy step must run the one the
  # install step unpacked, by its path, and nothing from the caller's PATH.
  for tool in flyctl fly curl; do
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
    : > "$work/$c.out"; : > "$work/$c.summary"; : > "$work/calls"
    rm -f "$work/calls.env" "$work/calls.version-env"
    rc=0
    ( cd "$ws" && env -i PATH="$work/hostile:/usr/bin:/bin" HOME="$work/home" CI=true GITHUB_ACTIONS=true \
        GITHUB_WORKSPACE="$ws" RUNNER_OS=Linux RUNNER_ARCH=X64 RUNNER_TOOL_CACHE="$work/tc" "${envs[@]}" \
        LIB="$lib" LIB_HASH="$lib_hash" RUNNER_TEMP="$wrt" DECOY_SECRET=decoy-value \
        GITHUB_OUTPUT="$work/$c.out" GITHUB_STEP_SUMMARY="$work/$c.summary" "$@" \
        /bin/sh -e "$work/$which.sh" ) < "$work/stdin" > "$work/$c.log" 2>&1 || rc=$?
  }
  # The build job's record step, before the build.
  record() {  # record <case> <config>: in $src, as the runner starts a bash step
    : > "$work/$1.out"; rc=0
    ( cd "$src" && env -i PATH=/usr/bin:/bin HOME="$work/home" WORKDIR=. DEPLOY_CONFIG="$2" GITHUB_OUTPUT="$work/$1.out" \
        /bin/bash --noprofile --norc -e -o pipefail "$work/record.sh" ) > "$work/$1.log" 2>&1 || rc=$?
  }
  record r0 fly.toml
  recorded="$(out r0 sha256)"
  if [[ "$rc" != 0 || "$recorded" != "$(sha "$src/fly.toml" | cut -d' ' -f1)" ]]; then
    bad "the record step on the fixture: exit $rc, sha256 '$recorded'"; show r0
  else
    echo "ok   the workflow's record step writes the sha256 of the config in the checkout"
  fi
  record r1 fly.missing.toml
  if [[ "$rc" == 0 || -n "$(out r1 sha256)" ]] || ! grep -q "there is no fly.missing.toml in working_directory" "$work/r1.log"; then
    bad "the record step must fail when the checkout has no config: exit $rc"; show r1
  else
    echo "ok   the workflow's record step fails when the checkout has no config file"
  fi
  ln -s fly.toml "$src/link.toml"; record r2 link.toml; rm "$src/link.toml"
  if [[ "$rc" == 0 ]]; then bad "the record step accepts a config that is a symlink"; show r2
  else echo "ok   the workflow's record step refuses a config that is a symlink"; fi
  # What a build_command does after the record step.
  cp "$src/fly.toml" "$work/fly.toml.orig"
  printf '\n[build]\n  ignorefile = "/home/runner/.netrc"\n' >> "$src/fly.toml"
  wstep w0c pack PATH=/usr/bin:/bin GITHUB_WORKSPACE="$src" WORKDIR=. DEPLOY_CONFIG=fly.toml CONFIG_SHA256="$recorded" \
    PAYLOAD_EXCLUDES=".git, drafts" RUN_ID=7 RUN_ATTEMPT=2
  cp "$work/fly.toml.orig" "$src/fly.toml"
  if [[ "$rc" == 0 || -n "$(out w0c artifact)" ]] || ! grep -q "fly.toml changed after the checkout" "$work/w0c.log"; then
    bad "the pack step must refuse a config the build rewrote: exit $rc"; show w0c
  else
    echo "ok   the workflow's pack step refuses a config that build_command rewrote, and names no artifact"
  fi
  # The build job's pack step on the checkout, with the build job's PATH.
  wstep w0 pack PATH=/usr/bin:/bin GITHUB_WORKSPACE="$src" WORKDIR=. DEPLOY_CONFIG=fly.toml CONFIG_SHA256="$recorded" \
    PAYLOAD_EXCLUDES=".git, drafts" RUN_ID=7 RUN_ATTEMPT=2
  manifest="$(awk '/^manifest<</ { d = substr($0, 11); on = 1; next } on && $0 == d { on = 0 } on' "$work/w0.out")"
  if [[ "$rc" != 0 || ! "$(out w0 artifact)" =~ ^fly-deploy-7-2-[0-9a-f]{16}$ || "$(out w0 files)" != 5 ]] \
     || [[ "$manifest" != "$(cd "$wrt/fly-deploy-out" && sha ./payload.tar.gz)" ]]; then
    bad "the pack step on the fixture: exit $rc, artifact '$(out w0 artifact)', manifest '$manifest'"; show w0
  else
    echo "ok   the workflow's pack step writes one tarball, its sha256 manifest and a run-specific artifact name"
  fi
  # What upload-artifact and download-artifact do between the jobs.
  cp -R "$wrt/fly-deploy-out" "$wrt/fly-deploy-in"
  wstep w0b pack PATH=/usr/bin:/bin GITHUB_WORKSPACE="$src" WORKDIR=../outside DEPLOY_CONFIG=fly.toml CONFIG_SHA256="" PAYLOAD_EXCLUDES="" RUN_ID=7 RUN_ATTEMPT=2
  if [[ "$rc" == 0 || -n "$(out w0b artifact)" ]] || ! grep -q "resolves outside the checkout" "$work/w0b.log"; then
    bad "the pack step must refuse a working_directory outside the workspace: exit $rc"; show w0b
  else
    echo "ok   the workflow's pack step refuses a working_directory outside the workspace and names no artifact"
  fi

  wplan() {  # wplan <case> [NAME=value ...]
    local c="$1"; shift
    wstep "$c" plan MANIFEST="$manifest" DEPLOY_APP=ci-helpers-fixture DEPLOY_CONFIG=fly.toml DEPLOY_IMAGE="" \
      DEPLOY_STRATEGY="" FLYCTL="$flyctl" FLYCTL_VERSION="$version" "$@"
  }
  wplan w1
  if [[ "$rc" != 0 || "$(out w1 files)" != 5 || "$(out w1 deployed)" != false || ! -x "$wrt/fly-deploy-payload/payload/bin/run.sh" ]]; then
    bad "the check step on the fixture's payload: exit $rc, files '$(out w1 files)'"; show w1
  elif [[ "$(cat "$work/calls")" != "flyctl [version]" ]]; then
    bad "the check step started flyctl as: $(tr '\n' ';' < "$work/calls")"
  else
    echo "ok   the workflow's check step verifies and unpacks the payload, reports 5 files and starts flyctl for version only"
  fi
  wplan w2 MANIFEST="${manifest/[0-9a-f]/z}"
  if [[ "$rc" == 0 ]]; then bad "the check step accepts a manifest that is not a sha256 list"; show w2
  else echo "ok   the workflow's check step refuses a malformed manifest"; fi
  wrong="$(printf 'tampered' | sha | cut -d' ' -f1)"
  wplan w3 MANIFEST="$wrong  ./payload.tar.gz"
  if [[ "$rc" == 0 || -n "$(out w3 files)" || -s "$work/calls" ]]; then
    bad "the check step accepts a tarball that is not the one the build listed"; show w3
  else echo "ok   the workflow's check step refuses a tarball whose sha256 is not the manifest's"; fi
  wplan w4 DEPLOY_APP="Not_An_App"
  if [[ "$rc" != 1 ]] || ! grep -q "app is not a Fly.io app name" "$work/w4.log"; then
    bad "the check step must refuse a bad app name, in a dry run too: exit $rc"; show w4
  else echo "ok   the workflow's check step refuses a bad setting before the step with the secret"; fi

  # A payload whose config names a file of the runner's: packed without the
  # recorded digest, as if the commit itself held it.
  printf '\n[[files]]\n  guest_path = "/k"\n  local_path = "/home/runner/.ssh/id_ed25519"\n' >> "$src/fly.toml"
  wstep w4a pack PATH=/usr/bin:/bin GITHUB_WORKSPACE="$src" WORKDIR=. DEPLOY_CONFIG=fly.toml CONFIG_SHA256="" \
    PAYLOAD_EXCLUDES=".git, drafts" RUN_ID=7 RUN_ATTEMPT=3
  cp "$work/fly.toml.orig" "$src/fly.toml"
  evil="$(awk '/^manifest<</ { d = substr($0, 11); on = 1; next } on && $0 == d { on = 0 } on' "$work/w4a.out")"
  rm -rf "$wrt/fly-deploy-in"; cp -R "$wrt/fly-deploy-out" "$wrt/fly-deploy-in"
  wplan w4b MANIFEST="$evil"
  if [[ "$rc" != 1 || -s "$work/calls" || -n "$(out w4b files)" ]] || ! grep -q "files\[0\].local_path is an absolute path" "$work/w4b.log"; then
    bad "the check step must refuse a config that names a runner file, before flyctl starts: exit $rc"; show w4b
  else
    echo "ok   the workflow's check step refuses a config whose local_path is a file of the runner's, before flyctl starts"
  fi
  wstep w4c fly PAYLOAD_DIR="$wrt/fly-deploy-payload/payload" DEPLOY_APP=ci-helpers-fixture DEPLOY_CONFIG=fly.toml \
    DEPLOY_IMAGE="" DEPLOY_STRATEGY="" FLYCTL="$flyctl" FLYCTL_VERSION="$version" FLY_API_TOKEN="$token"
  if [[ "$rc" != 1 || -s "$work/calls" ]] || ! grep -q "files\[0\].local_path is an absolute path" "$work/w4c.log"; then
    bad "the deploy step must refuse that config too, with flyctl never started: exit $rc"; show w4c
  else
    echo "ok   the workflow's deploy step refuses that config too, and flyctl never gets the token"
  fi
  # The fixture's payload again, for the deploy step.
  wstep w4d pack PATH=/usr/bin:/bin GITHUB_WORKSPACE="$src" WORKDIR=. DEPLOY_CONFIG=fly.toml CONFIG_SHA256="$recorded" \
    PAYLOAD_EXCLUDES=".git, drafts" RUN_ID=7 RUN_ATTEMPT=4
  manifest="$(awk '/^manifest<</ { d = substr($0, 11); on = 1; next } on && $0 == d { on = 0 } on' "$work/w4d.out")"
  rm -rf "$wrt/fly-deploy-in"; cp -R "$wrt/fly-deploy-out" "$wrt/fly-deploy-in"
  wplan w5
  wdeploy() {  # wdeploy <case> [NAME=value ...]
    local c="$1"; shift
    wstep "$c" fly PAYLOAD_DIR="$wrt/fly-deploy-payload/payload" DEPLOY_APP=ci-helpers-fixture DEPLOY_CONFIG=fly.toml \
      DEPLOY_IMAGE="" DEPLOY_STRATEGY="" FLYCTL="$flyctl" FLYCTL_VERSION="$version" FLY_API_TOKEN="$token" \
      FLY_ACCESS_TOKEN=another-token FLY_APP=another-app "$@"
  }
  : > "$work/hostile.calls"
  wdeploy w6
  if [[ "$rc" != 0 || "$(out w6 deployed)" != true ]] || ! grep -q '^flyctl \[deploy\] \[--app\] \[ci-helpers-fixture\] \[--config\] \[./fly.toml\] \[--remote-only\]$' "$work/calls"; then
    bad "the deploy step on the fixture's payload: exit $rc, deployed '$(out w6 deployed)'"; show w6
  elif [[ -s "$work/hostile.calls" ]]; then
    bad "the deploy step ran $(tr '\n' ' ' < "$work/hostile.calls")from the caller's PATH"
  elif ! grep -q -x -F "FLY_API_TOKEN=$token" "$work/calls.env"; then
    bad "the deploy step did not hand flyctl the token"
  elif grep -q -e decoy-value -e another-token -e another-app "$work/calls.env" "$work/calls.version-env"; then
    bad "a variable outside the keep list reached flyctl: $(grep -l -e decoy-value -e another-token -e another-app "$work/calls.env" "$work/calls.version-env" | tr '\n' ' ')"
  elif grep -q "^PATH=.*hostile" "$work/calls.env"; then
    bad "flyctl ran with the caller's PATH"
  elif grep -q -F -e "$token" -e decoy-value "$work/w6.log" "$work/w6.out" "$work/w6.summary" \
       || grep -r -q -F -e "$token" "$wrt" \
       || [[ -n "$(find "$wrt" -mindepth 1 -maxdepth 1 -name 'fly-deploy.*' -print -quit)" ]]; then
    bad "the deploy step: the token is in the output or on disk afterwards"; show w6
  else
    echo "ok   the workflow's deploy step runs the installed flyctl from the clean environment with the token, and leaves none"
  fi
  wdeploy w7 FLY_API_TOKEN=
  if [[ "$rc" != 1 ]] || ! grep -q "fly_api_token is not set" "$work/w7.log" || grep -q '^flyctl \[deploy\]' "$work/calls"; then
    bad "the deploy step with no token: exit $rc; expected 1 and no flyctl deploy"; show w7
  else
    echo "ok   the workflow's deploy step with no token fails before flyctl deploy"
  fi
  wdeploy w8 LIB_HASH=1111111111111111111111111111111111111111111111111111111111111111
  if [[ "$rc" != 1 || -s "$work/calls" ]] || ! grep -q "changed since it was verified" "$work/w8.log"; then
    bad "the deploy step with another library hash: exit $rc; expected 1 and no flyctl"; show w8
  else
    echo "ok   the workflow's deploy step runs nothing from a library copy that changed"
  fi
  ( cd "$ws" && env -i PATH=/usr/bin:/bin HOME="$work/home" LIB_0="$lib" LIB_1="" /bin/sh -e "$work/release.sh" ) \
    > "$work/rel.log" 2>&1 || { bad "the release step failed"; show rel; }
  if [[ -e "$lib" ]]; then bad "the release step left the library copy"; fi
fi

if [[ "$fail" != 0 ]]; then exit 1; fi
echo "ok: fly-deploy verdicts: the wiring, the pinned install, the payload, the config, the refusals and a deploy with a stand-in flyctl"
