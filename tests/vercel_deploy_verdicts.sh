#!/usr/bin/env bash
# SCRIPT: vercel_deploy_verdicts.sh
# DESCRIPTION: vercel-deploy.yml, scripts/vercel_deploy.sh,
#              scripts/vercel_output_check.py and scripts/install_vercel.sh,
#              as the workflow runs them.
#              The wiring: two jobs, `contents: read` each, one optional
#              secret read by one step that dry_run skips, no expression in
#              a run script, the CLI pinned by version and sha256, and no
#              way to pass it arguments, the token as an argument or an
#              answer to its questions.
#              install: the tarball is the pinned version's, checked
#              against the pinned sha256 before anything is unpacked; a
#              mismatch leaves nothing; an OS, an architecture, a libc or a
#              pin it does not know is refused before any download.
#              build: `vercel build` runs without the token, with --prod
#              only for production, beside a project.json that holds no
#              settings unless the tree has its own.
#              stage: payload_excludes are left out; .vercel/output and the
#              files a function maps are packed all the same, a link on the
#              way followed; .git and the rest of .vercel never are; modes
#              and a relative symlink survive the tarball and
#              scripts/safe_untar.py.
#              plan: the settings a deploy refuses, with the CLI started
#              for `--version` only and never with the token.
#              the payload: a filePathMap or bulkRedirectsPath that is
#              absolute, holds `..` or leaves the payload through a symlink,
#              a project.json, a .git, an env that is not an object of
#              strings, a config that would have to be compiled, a failed
#              build and a build for the other target are refused in plan
#              and in deploy before the CLI starts.
#              deploy with a stand-in CLI: a missing token is refused
#              before `vercel deploy`; the CLI gets the token in its
#              environment and not in its arguments, `--prebuilt`,
#              `--local-config` and never `--yes`, a PATH with no program,
#              nothing else of the caller's environment, and a private HOME
#              that is gone afterwards.
#              The workflow's own steps, as written, through the isolate
#              step's copy of the library and the clean environment.
#              Vercel is never contacted and nothing is downloaded: the
#              real CLI runs in tests/vercel_deploy_real_cli.sh and in the
#              vercel-deploy dry-run self-test leg.
# USAGE: bash tests/vercel_deploy_verdicts.sh
# NEEDS: python3 with PyYAML, rsync, tar; /usr/bin/python3 for the
#        workflow steps.
# ----------------------------------------------------
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
script="$root/scripts/vercel_deploy.sh"
installer="$root/scripts/install_vercel.sh"
fixture="$root/tests/fixtures/vercel-deploy"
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

# The scripts' own variable names, and what tests/deploy_script_env.py
# requires of a script: it unsets every function it inherited, then its own
# names, before anything else.
python3 "$root/tests/deploy_script_env.py" "$script" > "$work/own-names" || exit 1
python3 "$root/tests/deploy_script_env.py" "$installer" > "$work/own-names-install" || exit 1
fn_env=()  # fn_setup fills it
# shellcheck source=/dev/null
. "$root/tests/deploy_env_cases.sh"

# ---------------------------------------------------------------- the wiring
# The run scripts and the env keys of the steps, once. An expression in a
# run script would run unrendered here.
python3 - "$root" "$work" <<'PY' || { echo "FAIL vercel-deploy.yml is not wired as this test expects" >&2; exit 1; }
import re, sys, yaml
root, work = sys.argv[1:]
path = f"{root}/.github/workflows/vercel-deploy.yml"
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
for name in ("project_id", "org_id"):
    if ins[name] != {"type": "string", "required": True}:
        errs.append(f"{name} must be a required string")
for name, default in (("dry_run", False), ("production", True), ("vercel_build", True)):
    if ins[name] != {"type": "boolean", "default": default}:
        errs.append(f"{name} must be a boolean defaulting to {default}")
for name, default in (("build_command", ""), ("payload_excludes", ".git,node_modules"), ("environment", ""),
                      ("working_directory", "."), ("deploy_runner", "ubuntu-latest"), ("runner", "ubuntu-latest")):
    if ins[name] != {"type": "string", "default": default}:
        errs.append(f"{name} must be a string defaulting to '{default}'")
if list(secrets) != ["vercel_token"] or secrets["vercel_token"].get("required") is not False:
    errs.append("the one secret is vercel_token, optional: a dry run needs none")
body = text[text.index("\nconcurrency:"):]
for name in ins:
    if not re.search(rf"inputs\.{name}\b", body):
        errs.append(f"input {name} is declared and never read")
code = re.sub(r"(?m)^\s*#.*$", "", body)
if "inherit" in code:
    errs.append("a job says inherit: the secret is passed by name")

# The CLI uploads a prebuilt output, answers no question, reads no config
# it finds by itself and never takes the token as an argument; no input
# passes it arguments of the caller's.
src = open(f"{root}/scripts/vercel_deploy.sh").read()
src_code = re.sub(r"(?m)^\s*#.*$", "", src)
for label, t in (("vercel-deploy.yml", code), ("vercel_deploy.sh", src_code)):
    for flag in ("--yes", "--token", "--env", "--build-env", "--force", "--scope", "--name", "--api",
                 "--with-cache", "--debug", "npx", "npm i", "npm install", "@latest"):
        if flag in t:
            errs.append(f"{label} names {flag}")
if "args=(deploy --prebuilt)" not in src_code:
    errs.append("vercel_deploy.sh must start the CLI as deploy --prebuilt")
if 'args+=(--global-config "$cli_home/global" --local-config "$config")' not in src_code:
    errs.append("vercel_deploy.sh must always pass --global-config and --local-config")
if '/vercel_output_check.py" check "$payload" "$target")' not in src_code or '"$py" -I "$here/vercel_output_check.py"' not in src_code:
    errs.append("vercel_deploy.sh must check the payload with vercel_output_check.py under python3 -I")
if not (src_code.index('check "$payload" "$target"') < src_code.index("  read_cli\n  private_home\n  check_cli\n}")):
    errs.append("the payload is checked before the CLI is started at all")
if src_code.count('export VERCEL_TOKEN="$token"') != 1 or src_code.count("VERCEL_TOKEN=") != 1:
    errs.append("vercel_deploy.sh puts the token in the environment of exactly one command")
if 'export PATH="$cli_home/bin" HOME="$cli_home"' not in src_code:
    errs.append("the CLI must run with a PATH that is one empty directory, and a private HOME")
if "for here_v in $(compgen -e); do unset" not in src_code:
    errs.append("the CLI must start from an emptied environment")
started = sorted(set(re.findall(r'"\$vc" (\S+)', src_code)) - {"==", "&&", "]]"})
if started != ['"${@:4}"', '"${args[@]}"']:
    errs.append(f"vercel_deploy.sh starts the CLI as {started}; expected run_cli and vercel build only")
for name in ins:
    if re.search(r"(arg|flag|option|extra|token)", name):
        errs.append(f"input {name} looks like a way to pass CLI arguments or the token")

# The pin: one version, one sha256 per platform.
pins = dict(l.split("=", 1) for l in open(f"{root}/toolchain-pins.env").read().splitlines()
            if re.match(r"^VERCEL_CLI_[A-Z0-9_]+=", l))
if not re.fullmatch(r"\d+\.\d+\.\d+", pins.get("VERCEL_CLI_VERSION", "")):
    errs.append("toolchain-pins.env has no VERCEL_CLI_VERSION X.Y.Z")
for key in ("LINUX_X64", "LINUX_ARM64", "DARWIN_X64", "DARWIN_ARM64"):
    if not re.fullmatch(r"[0-9a-f]{64}", pins.get(f"VERCEL_CLI_SHA256_{key}", "")):
        errs.append(f"toolchain-pins.env has no sha256 in VERCEL_CLI_SHA256_{key}")
if len(set(v for k, v in pins.items() if k != "VERCEL_CLI_VERSION")) != 4:
    errs.append("the four CLI digests are not four different values")
inst = re.sub(r"(?m)^\s*#.*$", "", open(f"{root}/scripts/install_vercel.sh").read())
for label, t in (("vercel-deploy.yml", code), ("install_vercel.sh", inst)):
    if re.search(r"npx|npm (i|install|ci|exec)\b|@latest|/latest\b|vercel\.com/download", t):
        errs.append(f"{label} installs with npm or npx, or fetches a latest release")
if "https://registry.npmjs.org/@vercel/${package}/-/${archive}" not in inst:
    errs.append("install_vercel.sh must fetch the native package tarball of the pinned version from the registry")

# build: the caller's code, no secret.
if "secrets." in str(build):
    errs.append("the build job names a secret")
bnames = [s.get("name") for s in build["steps"]]
for a, b in (("Isolate ci-helpers scripts", "Build"), ("Build", "Install the Vercel CLI"),
             ("Install the Vercel CLI", "Build with vercel build"), ("Build with vercel build", "Pack and list the payload")):
    if not bnames.index(a) < bnames.index(b):
        errs.append(f"build: {a} must come before {b}")
pack = step(build, "Pack and list the payload")
build_step = step(build, "Build")
binstall = step(build, "Install the Vercel CLI")
vbuild = step(build, "Build with vercel build")
if build_step.get("if") != "${{ inputs.build_command != '' }}" or build_step["env"] != {"BUILD_COMMAND": "${{ inputs.build_command }}"}:
    errs.append("the Build step takes build_command from its env, only when it is set")
for s in (binstall, vbuild):
    if s.get("if") != "${{ inputs.vercel_build }}":
        errs.append(f"{s['name']} runs only with vercel_build")
if "if" in pack:
    errs.append("the pack step runs in every run")
if not vbuild["run"].rstrip().endswith('cd "$GITHUB_WORKSPACE"\ncd "$WORKDIR"\n/bin/bash "$run_lib/scripts/vercel_deploy.sh" build\nCI_HELPERS_RUN\n)"'):
    errs.append("the vercel build step must run vercel_deploy.sh build in working_directory from the checked copy")
if build["outputs"] != {"artifact": "${{ steps.stage.outputs.artifact }}", "manifest": "${{ steps.stage.outputs.manifest }}"}:
    errs.append("build must hand over the artifact name and the manifest")

# deploy: no checkout of the caller, the secret in one step.
names = [s.get("name") for s in deploy["steps"]]
want = ["Check out ci-helpers scripts", "Isolate ci-helpers scripts", "Download the payload", "Install the Vercel CLI",
        "Check the payload and the settings", "Deploy to Vercel", "Release ci-helpers library copy"]
if names != want:
    errs.append(f"deploy steps are {names}")
for s in deploy["steps"]:
    if "checkout" in str(s.get("uses", "")) and s["with"].get("repository") != "${{ job.workflow_repository }}":
        errs.append("the deploy job checks out something other than the library")
    if "uses" in s and not re.match(r"actions/(checkout|download-artifact)@[0-9a-f]{40}$", s["uses"]):
        errs.append(f"the deploy job uses {s['uses']}: the CLI comes from the pinned script, not from an action")
isolate = step(deploy, "Isolate ci-helpers scripts")
install = step(deploy, "Install the Vercel CLI")
plan = step(deploy, "Check the payload and the settings")
dep = step(deploy, "Deploy to Vercel")
release = step(deploy, "Release ci-helpers library copy")
for s in (pack, build_step, binstall, vbuild, isolate, install, plan, dep, release):
    if "${{" in s["run"]:
        errs.append(f"{s['name']}: an expression is spliced into the run script")
for s in deploy["steps"]:
    if s is not dep and "secrets." in str(s):
        errs.append(f"deploy step {s.get('name')} names a secret")
if dep.get("if") != "${{ !inputs.dry_run }}" or dep.get("id") != "deploy" or plan.get("id") != "plan" or install.get("id") != "vercel":
    errs.append("the deploy step is id deploy and skipped by dry_run; the check step is id plan; the install step is id vercel")
for s in (install, plan):
    if "if" in s:
        errs.append(f"{s['name']} runs in every run, a dry run included")
for s in (install, binstall):
    if not s["run"].rstrip().endswith('export TOOLCHAIN_PINS="$run_lib/toolchain-pins.env"\n/bin/bash "$run_lib/scripts/install_vercel.sh"\nCI_HELPERS_RUN\n)"'):
        errs.append("an install step must run install_vercel.sh from the checked copy with the copy's pins file")
if deploy.get("environment") != "${{ !inputs.dry_run && inputs.environment || '' }}":
    errs.append("the deploy job takes the environment input, except in a dry run")
env = dep["env"]
for key, value in (("VERCEL_TOKEN", "${{ secrets.vercel_token }}"),
                   ("DEPLOY_PROJECT_ID", "${{ inputs.project_id }}"), ("DEPLOY_ORG_ID", "${{ inputs.org_id }}"),
                   ("DEPLOY_PRODUCTION", "${{ inputs.production }}"),
                   ("VC_BIN", "${{ steps.vercel.outputs.vercel }}"),
                   ("VC_VERSION", "${{ steps.vercel.outputs.version }}"),
                   ("PAYLOAD_DIR", "${{ runner.temp }}/vercel-deploy-payload/payload")):
    if env.get(key) != value:
        errs.append(f"the deploy step must set {key} to {value}")
    if key not in ("VERCEL_TOKEN", "PAYLOAD_DIR") and plan["env"].get(key) != value:
        errs.append(f"the check step must read the same {key} as the deploy step")
    if key.startswith("DEPLOY_") and vbuild["env"].get(key) != value:
        errs.append(f"the vercel build step must read the same {key} as the deploy step")
if pack["env"].get("DEPLOY_PRODUCTION") != "${{ inputs.production }}":
    errs.append("the pack step must know the target the output was built for")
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
if not dep["run"].rstrip().endswith('/bin/bash "$run_lib/scripts/vercel_deploy.sh" deploy\nCI_HELPERS_RUN\n)"'):
    errs.append("the deploy step must end by running vercel_deploy.sh deploy from the checked copy")
for label, s in (("check", plan), ("pack", pack), ("install", install), ("build install", binstall), ("vercel build", vbuild)):
    for k in s["env"]:
        if s["env"][k] != "" and k not in ("LIB", "LIB_HASH") and f'{k}="${k}"' not in s["run"]:
            errs.append(f"{k} is in the {label} step's env and not passed into its clean environment")

# Concurrency: one deploy per project, never cancelled.
conc = d.get("concurrency") or {}
if conc.get("cancel-in-progress") != "${{ inputs.dry_run }}":
    errs.append("only a dry run may be cancelled")
if "inputs.concurrency_key || inputs.project_id" not in str(conc.get("group")) or "inputs.dry_run && github.ref || 'deploy'" not in str(conc.get("group")):
    errs.append("deploys of one project share a group; dry runs key on the ref")
outs = call["outputs"]
for name, value in (("deployed", "${{ jobs.deploy.outputs.deployed || 'false' }}"), ("files", "${{ jobs.deploy.outputs.files }}"),
                    ("url", "${{ jobs.deploy.outputs.url }}")):
    if outs.get(name, {}).get("value") != value:
        errs.append(f"output {name} must be {value}")
if deploy["outputs"] != {"deployed": "${{ steps.deploy.outputs.deployed }}", "files": "${{ steps.plan.outputs.files }}",
                         "url": "${{ steps.deploy.outputs.url }}"}:
    errs.append("the deploy job reports deployed and url from the deploy step and files from the check step")

for key, s in (("pack", pack), ("vbuild", vbuild), ("isolate", isolate), ("plan", plan), ("dep", dep), ("release", release)):
    open(f"{work}/{key}.sh", "w").write(s["run"])
    open(f"{work}/{key}.env", "w").write("".join(f"{k}\n" for k, v in s["env"].items() if v == ""))
for e in errs:
    print(f"FAIL {e}")
sys.exit(1 if errs else 0)
PY
echo "ok   vercel-deploy.yml: two jobs with contents: read, the secret in one step that dry_run skips, the CLI pinned and given no argument of the caller's"

# ------------------------------------------------------------------ the tools
rt="$work/rt"; mkdir -p "$rt" "$work/home" "$work/stub" "$work/bin"
real_path="$PATH"
version="$(sed -n 's/^VERCEL_CLI_VERSION=//p' "$pins")"
# Made here so no token-like literal is in the file.
token="vcp_$(printf 'a%.0s' 1 2 3 4 5 6 7 8)$(printf 'b%.0s' 1 2 3 4 5 6 7 8)"

# A stand-in CLI. It records how it was started in files whose paths are
# written into it: the deploy step gives it no variable of this test's.
# $work/stub.conf sets what it reports. Absolute paths only: it is started
# with a PATH that holds no program. bash, not sh: dash drops an exported
# function from the environment it hands on, and the test must see one.
cat > "$work/stub/vercel" <<EOF
#!/bin/bash
calls="$work/calls"
STUB_VERSION="$version"; STUB_VERSION_RC=0; STUB_DEPLOY_RC=0; STUB_BUILD_RC=0; STUB_BUILD_OUTPUT=1
STUB_URL="https://ci-helpers-fixture-abc123.vercel.app"
. "$work/stub.conf"
EOF
cat >> "$work/stub/vercel" <<'EOF'
{ printf 'vercel'; for a in "$@"; do printf ' [%s]' "$a"; done; printf '\n'; } >> "$calls"
case "${1:-}" in
  --version)
    /usr/bin/env > "$calls.version-env"
    echo "Vercel CLI $STUB_VERSION (native)" >&2
    echo "$STUB_VERSION"
    exit "$STUB_VERSION_RC" ;;
  build)
    /usr/bin/env > "$calls.build-env"
    /bin/cat .vercel/project.json > "$calls.project" 2>/dev/null
    if [ "$STUB_BUILD_OUTPUT" = 1 ]; then
      /bin/mkdir -p .vercel/output/static
      echo '{"version": 3}' > .vercel/output/config.json
    fi
    exit "$STUB_BUILD_RC" ;;
  deploy)
    /usr/bin/env > "$calls.env"
    pwd -P > "$calls.cwd"
    /bin/cat > "$calls.stdin"
    { /usr/bin/stat -c '%a' "$HOME/.." 2>/dev/null || /usr/bin/stat -f '%Lp' "$HOME/.."; } > "$calls.homemode"
    /bin/ls -A "$PATH" > "$calls.path-listing" 2>&1
    while [ $# -gt 0 ]; do
      if [ "$1" = --local-config ]; then /bin/cat "$2" > "$calls.config"; echo "$2" > "$calls.config-path"; fi
      shift
    done
    echo "Deploying" >&2
    printf '%s' "$STUB_URL"
    exit "$STUB_DEPLOY_RC" ;;
esac
exit 0
EOF
chmod +x "$work/stub/vercel"
: > "$work/stub.conf"
vc="$work/stub/vercel"

# run <case> <mode> [NAME=value ...]: the script with nothing of this
# shell's environment. RUN_CWD is the directory. stdin holds a line: the
# CLI must not get it.
RUN_CWD="$work"
echo "the runner's stdin" > "$work/stdin"
run() {
  local c="$1" mode="$2"; shift 2
  : > "$work/$c.out"; : > "$work/$c.summary"; : > "$work/calls"
  rm -f "$work/calls.env" "$work/calls.cwd" "$work/calls.stdin" "$work/calls.version-env" "$work/calls.homemode" \
    "$work/calls.build-env" "$work/calls.project" "$work/calls.config" "$work/calls.config-path" "$work/calls.path-listing"
  rc=0
  ( cd "$RUN_CWD" && env -i PATH="$real_path" HOME="$work/home" RUNNER_TEMP="$rt" \
      GITHUB_OUTPUT="$work/$c.out" GITHUB_STEP_SUMMARY="$work/$c.summary" "$@" \
      /bin/bash "$script" "$mode" ) < "$work/stdin" > "$work/$c.log" 2>&1 || rc=$?
}
left_in_rt() { find "$rt" -mindepth 1 -maxdepth 1 -name 'vercel-deploy.*' -print -quit; }
refused() {  # refused <case> <label> <message>
  if [[ "$rc" != 1 ]] || ! grep -q -F -- "$3" "$work/$1.log"; then
    bad "$2: exit $rc; expected 1 and '$3'"; show "$1"
  elif grep -q '^vercel \[deploy\]' "$work/calls"; then
    bad "$2: refused, but vercel deploy was started first"
  elif [[ -n "$(left_in_rt)" ]]; then
    bad "$2: refused, and a private directory is left in RUNNER_TEMP"
  elif grep -q -F -- "$token" "$work/$1.log" "$work/$1.out" "$work/$1.summary"; then
    bad "$2: refused, and the token is in the output"
  else
    echo "ok   refused: $2"
  fi
}

# ------------------------------------------------------------------- install
# A stand-in tarball, a curl that serves it and records the URL, and a
# uname and an ldd that report the platform under test.
mkdir -p "$work/pkg/package/bin"
printf '#!/bin/sh\necho stand-in\n' > "$work/pkg/package/bin/vercel"
chmod +x "$work/pkg/package/bin/vercel"
echo '{}' > "$work/pkg/package/package.json"
tar -czf "$work/fake.tgz" -C "$work/pkg" package
fake_sha="$(sha "$work/fake.tgz" | cut -d' ' -f1)"
cat > "$work/bin/curl" <<EOF
#!/bin/sh
out=""; url=""
while [ \$# -gt 0 ]; do
  case "\$1" in -o) out="\$2"; shift 2 ;; --proto|--proto-redir|--retry|--retry-delay) shift 2 ;; -*) shift ;; *) url="\$1"; shift ;; esac
done
echo "\$url" >> "$work/curl.calls"
/usr/bin/env > "$work/curl.env"
cp "$work/fake.tgz" "\$out"
EOF
cat > "$work/bin/uname" <<EOF
#!/bin/sh
. "$work/uname.conf"
case "\$1" in -s) echo "\$FAKE_OS" ;; -m) echo "\$FAKE_ARCH" ;; esac
EOF
cat > "$work/bin/ldd" <<EOF
#!/bin/sh
. "$work/uname.conf"
echo "\$FAKE_LDD" >&2
EOF
chmod +x "$work/bin/curl" "$work/bin/uname" "$work/bin/ldd"
platform() { printf 'FAKE_OS=%s\nFAKE_ARCH=%s\nFAKE_LDD="%s"\n' "$1" "$2" "${3:-ldd (GNU libc) 2.39}" > "$work/uname.conf"; }
write_pins() {  # write_pins <version> <linux x64 digest>
  printf '# a comment\nVERCEL_CLI_VERSION=%s\nVERCEL_CLI_SHA256_LINUX_X64=%s\nVERCEL_CLI_SHA256_DARWIN_ARM64=%s\n' "$1" "$2" "$fake_sha" > "$work/pins.env"
}
# The installer's own variable names, exported by the caller: every install
# gets them, and none may reach curl.
own_install_env=()
while IFS= read -r own_name; do own_install_env+=("$own_name=caller-$own_name"); done < "$work/own-names-install"
[[ ${#own_install_env[@]} -ge 10 ]] || { echo "FAIL premise: install_vercel.sh has ${#own_install_env[@]} variables of its own; expected 10 or more" >&2; exit 1; }
install() {  # install <case> [NAME=value ...]
  local c="$1"; shift
  : > "$work/$c.out"; : > "$work/curl.calls"
  rm -rf "$work/irt" "$work/curl.env"; mkdir "$work/irt"
  rc=0
  env -i PATH="$work/bin:$real_path" HOME="$work/home" RUNNER_TEMP="$work/irt" GITHUB_OUTPUT="$work/$c.out" \
    TOOLCHAIN_PINS="$work/pins.env" "${own_install_env[@]}" "$@" /bin/bash "$installer" > "$work/$c.log" 2>&1 || rc=$?
}
install_refused() {  # <case> <label> <exit> <message> <curl may have run: yes|no>
  if [[ "$rc" != "$3" ]] || ! grep -q -F -- "$4" "$work/$1.log"; then
    bad "install: $2: exit $rc; expected $3 and '$4'"; show "$1"
  elif [[ -n "$(find "$work/irt" -mindepth 1 -print -quit)" ]]; then
    bad "install: $2: refused, and something is left in RUNNER_TEMP"
  elif [[ -n "$(out "$1" vercel)" ]]; then
    bad "install: $2: refused, and a CLI path was written to the outputs"
  elif [[ "$5" == no && -s "$work/curl.calls" ]]; then
    bad "install: $2: refused, but only after a download"
  else
    echo "ok   install refused: $2"
  fi
}

platform Linux x86_64; write_pins 9.8.7 "$fake_sha"
install i1
bin="$(out i1 vercel)"
reached="$(own_reached < "$work/curl.env" || echo '(no record) ')"
if [[ "$rc" != 0 || "$(out i1 version)" != 9.8.7 || ! -x "$bin" || "$bin" != "$work/irt/vercel-cli."*/bin/vercel ]]; then
  bad "install on Linux x86_64: exit $rc, CLI '$bin'"; show i1
elif [[ -n "$reached" ]]; then
  bad "install: the caller's export of the script's own ${reached}reached curl"
elif [[ "$(cat "$work/curl.calls")" != "https://registry.npmjs.org/@vercel/vc-native-linux-x64/-/vc-native-linux-x64-9.8.7.tgz" ]]; then
  bad "install on Linux x86_64 fetched $(cat "$work/curl.calls")"
elif [[ "$(find "$(dirname "$(dirname "$bin")")" -mindepth 1 | LC_ALL=C sort | tr '\n' ' ')" != "$(dirname "$bin") $bin " ]]; then
  bad "install leaves something beside the binary: $(find "$(dirname "$(dirname "$bin")")" -mindepth 1 | tr '\n' ' ')"
else
  echo "ok   install: the pinned native package for Linux x64, its sha256 checked, one binary in a private directory"
fi
platform Darwin arm64 ""
install i2
if [[ "$rc" != 0 || "$(cat "$work/curl.calls")" != "https://registry.npmjs.org/@vercel/vc-native-darwin-arm64/-/vc-native-darwin-arm64-9.8.7.tgz" ]]; then
  bad "install on macOS arm64: exit $rc, fetched $(cat "$work/curl.calls")"; show i2
else
  echo "ok   install: macOS arm64 takes its own package and its own pin"
fi
platform Linux x86_64; write_pins 9.8.7 "$(printf '%064d' 1)"
install i3; install_refused i3 "a tarball that is not the pinned one" 1 "checksum mismatch" yes
platform Linux aarch64; write_pins 9.8.7 "$fake_sha"
install i4; install_refused i4 "a platform with no pin" 2 "no sha256 pinned for vc-native-linux-arm64-9.8.7.tgz" no
platform Linux riscv64
install i5; install_refused i5 "an architecture the CLI is not pinned for" 2 "unsupported architecture" no
platform MINGW64_NT-10.0 x86_64
install i6; install_refused i6 "an OS the CLI is not pinned for" 2 "unsupported runner OS" no
platform Linux x86_64 "musl libc (x86_64)"
install i6b; install_refused i6b "a musl runner" 2 "pinned for glibc Linux only" no
platform Linux x86_64; write_pins latest "$fake_sha"
install i7; install_refused i7 "a version that is not X.Y.Z" 2 "not X.Y.Z" no
write_pins 9.8.7 "$fake_sha"
install i8 TOOLCHAIN_PINS="$work/no-such-file"; install_refused i8 "no pins file" 2 "TOOLCHAIN_PINS is not a file" no
# A tarball without the binary.
mv "$work/pkg/package/bin/vercel" "$work/pkg/package/bin/other"; tar -czf "$work/fake.tgz" -C "$work/pkg" package
write_pins 9.8.7 "$(sha "$work/fake.tgz" | cut -d' ' -f1)"
install i9; install_refused i9 "a tarball with no binary in it" 1 "cannot unpack package/bin/vercel" yes

# --------------------------------------------------------------------- build
# The script's own variable names, exported by the caller: every build gets
# them. `vercel build` runs with the step's environment, and none of these
# may be in it.
own_env=()
while IFS= read -r own_name; do own_env+=("$own_name=caller-$own_name"); done < "$work/own-names"
[[ ${#own_env[@]} -ge 20 ]] || { echo "FAIL premise: vercel_deploy.sh has ${#own_env[@]} variables of its own; expected 20 or more" >&2; exit 1; }
# build <case> <dir> [NAME=value ...]
build() {
  local c="$1" dir="$2"; shift 2
  RUN_CWD="$dir" run "$c" build VC_BIN="$vc" VC_VERSION="$version" DEPLOY_PROJECT_ID=prj_fixture DEPLOY_ORG_ID=team_fixture \
    DEPLOY_PRODUCTION=true VERCEL_TOKEN="$token" VERCEL_AUTH_TOKEN="$token" "${own_env[@]}" token="$token" "$@"
}
mkdir -p "$work/b1"; cp -R "$fixture/." "$work/b1/"
build b1 "$work/b1"
reached="$(own_reached < "$work/calls.build-env" || echo '(no record) ')"
if [[ "$rc" != 0 || "$(cat "$work/calls")" != "vercel [--version]"$'\n'"vercel [build] [--prod]" ]]; then
  bad "build: exit $rc, calls: $(tr '\n' ';' < "$work/calls")"; show b1
elif [[ -n "$reached" ]]; then
  bad "build: the caller's export of the script's own ${reached}reached vercel build"
elif [[ "$(cat "$work/calls.project")" != '{"projectId":"prj_fixture","orgId":"team_fixture","settings":{}}' ]]; then
  bad "build ran beside the project.json '$(cat "$work/calls.project")'"
elif grep -q -e '^VERCEL_TOKEN=' -e '^VERCEL_AUTH_TOKEN=' -e vcp_ "$work/calls.build-env" "$work/calls.version-env"; then
  bad "vercel build got a token"
elif ! grep -q '^VERCEL_TELEMETRY_DISABLED=1$' "$work/calls.build-env" || [[ -n "$(left_in_rt)" ]]; then
  bad "vercel build ran with telemetry on, or left a private directory"
else
  echo "ok   build: vercel build --prod without the token, beside a project.json that names the project and holds no settings"
fi
mkdir -p "$work/b2/.vercel"; echo '{"projectId":"own","orgId":"own","settings":{"framework":"nextjs"}}' > "$work/b2/.vercel/project.json"
build b2 "$work/b2" DEPLOY_PRODUCTION=false
if [[ "$rc" != 0 || "$(tail -n 1 "$work/calls")" != "vercel [build]" ]] || ! grep -q '"framework":"nextjs"' "$work/calls.project"; then
  bad "build for preview beside the tree's own project.json: exit $rc, calls: $(tr '\n' ';' < "$work/calls")"; show b2
else
  echo "ok   build: a preview build has no --prod, and a project.json in the tree is kept"
fi
mkdir -p "$work/b3"
echo "STUB_BUILD_RC=4" > "$work/stub.conf"
build b3 "$work/b3"
if [[ "$rc" != 1 ]] || ! grep -q "vercel build exited 4" "$work/b3.log"; then bad "a failing vercel build: exit $rc"; show b3
else echo "ok   build: a failing vercel build fails the step"; fi
echo "STUB_BUILD_OUTPUT=0" > "$work/stub.conf"
mkdir -p "$work/b4"
build b4 "$work/b4"
if [[ "$rc" != 1 ]] || ! grep -q "left no .vercel/output/config.json" "$work/b4.log"; then bad "a build with no output: exit $rc"; show b4
else echo "ok   build: a vercel build that leaves no output fails the step"; fi
: > "$work/stub.conf"
build b5 "$work/b3" VC_VERSION=9.9.9
if [[ "$rc" != 1 ]] || ! grep -q "is not the pinned 9.9.9" "$work/b5.log" || grep -q '^vercel \[build\]' "$work/calls"; then
  bad "build with a CLI of another version: exit $rc"; show b5
else echo "ok   build: a CLI that is not the pinned version builds nothing"; fi

# --------------------------------------------------------------------- stage
# The checkout after the build: the fixture, a build output with a function
# that maps two files under node_modules (one behind a directory link, as
# pnpm lays them out), and what a checkout and a build leave around it.
src="$work/checkout"; mkdir -p "$src"
cp -R "$fixture/." "$src/"
make_output() {  # make_output <dir>: a Build Output API directory, built for production
  mkdir -p "$1/.vercel/output/static" "$1/.vercel/output/functions/api/hello.func"
  echo '{"version": 3, "routes": []}' > "$1/.vercel/output/config.json"
  echo '{"target": "production", "builds": [{"use": "@vercel/static"}]}' > "$1/.vercel/output/builds.json"
  cat "$fixture/public/index.html" > "$1/.vercel/output/static/index.html"
  echo 'module.exports = (req, res) => res.end("hello")' > "$1/.vercel/output/functions/api/hello.func/index.js"
  printf '%s\n' '{"runtime": "nodejs22.x", "handler": "index.js", "filePathMap": {"data.txt": "node_modules/dep/data.txt", "more.txt": "node_modules/linked/data.txt"}}' \
    > "$1/.vercel/output/functions/api/hello.func/.vc-config.json"
}
make_output "$src"
mkdir -p "$src/node_modules/dep" "$src/node_modules/.store/linked" "$src/node_modules/.bin"
echo mapped > "$src/node_modules/dep/data.txt"; echo "not mapped" > "$src/node_modules/dep/other.txt"
echo "mapped through a link" > "$src/node_modules/.store/linked/data.txt"
ln -s .store/linked "$src/node_modules/linked"; ln -s ../dep/other.txt "$src/node_modules/.bin/tool"
echo '{"projectId":"prj_other","orgId":"team_other","settings":{}}' > "$src/.vercel/project.json"
echo 'SECRET=from-vercel-pull' > "$src/.vercel/.env.production.local"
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

stage s1 "$src" "node_modules, drafts ,"
want="./.vercel ./.vercel/output ./.vercel/output/builds.json ./.vercel/output/config.json ./.vercel/output/functions ./.vercel/output/functions/api ./.vercel/output/functions/api/hello.func ./.vercel/output/functions/api/hello.func/.vc-config.json ./.vercel/output/functions/api/hello.func/index.js ./.vercel/output/static ./.vercel/output/static/index.html ./README.md ./bin ./bin/run.sh ./latest ./node_modules ./node_modules/dep ./node_modules/dep/data.txt ./node_modules/linked ./node_modules/linked/data.txt ./public ./public/index.html ./vercel.json "
if [[ "$rc" != 0 || "$(out s1 files)" != 11 ]]; then
  bad "stage on the fixture: exit $rc, files '$(out s1 files)'"; show s1
else
  unpack
  if [[ "$(listing "$work/in/payload")" != "$want" ]]; then
    bad "the payload holds '$(listing "$work/in/payload")'; expected '$want'"
  elif [[ ! -x "$work/in/payload/bin/run.sh" || "$(readlink "$work/in/payload/latest")" != bin/run.sh ]]; then
    bad "the payload lost the execute bit of bin/run.sh or the symlink latest"
  elif [[ -L "$work/in/payload/node_modules/linked" || "$(cat "$work/in/payload/node_modules/linked/data.txt")" != "mapped through a link" ]]; then
    bad "a mapped file behind a directory link was not packed as a file"
  elif [[ -n "$(find "$work/pack" -mindepth 1 ! -name payload.tar.gz -print -quit)" ]]; then
    bad "stage left something beside payload.tar.gz in OUT_DIR"
  else
    echo "ok   stage: 11 files; the excludes, .git, project.json and the pulled env left out; the output and both mapped files packed; the mode and the link kept"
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
mkdir -p "$work/outside"; make_output "$work/outside"
stage s2 "$work/outside" ""; stage_refused s2 "a project directory outside the checkout" "resolves outside the checkout"
mkdir -p "$src/unbuilt"; echo x > "$src/unbuilt/index.html"
stage s3 "$src/unbuilt" ""; stage_refused s3 "a project directory the build left no output in" "there is no .vercel/output in working_directory"
stage s4 "$src" ""; stage_refused s4 "node_modules packed with its .bin links" "is absolute or holds '..'"
mkdir -p "$src/linked"; make_output "$src/linked"; echo '{"version": 3}' > "$src/linked/.vercel/output/functions/api/hello.func/.vc-config.json"
ln -s /etc/hostname "$src/linked/abs"
stage s5 "$src/linked" ""; stage_refused s5 "an absolute symlink" "is absolute or holds '..'"
rm "$src/linked/abs"; ln -s ../vercel.json "$src/linked/.vercel/output/static/up"
stage s6 "$src/linked" ""; stage_refused s6 "a symlink that points up, in the build output" "is absolute or holds '..'"
rm "$src/linked/.vercel/output/static/up"; mkfifo "$src/linked/fifo"
stage s7 "$src/linked" ""; stage_refused s7 "a fifo" "is a device, fifo or socket"
stage s8 "$src/linked" "fifo"
if [[ "$rc" != 0 || "$(out s8 files)" != 5 ]]; then bad "stage with the fifo excluded: exit $rc, files '$(out s8 files)'"; show s8
else echo "ok   stage: what payload_excludes names is not read at all"; fi
rm "$src/linked/fifo"
stage s9 "$src/linked" "output, static, *.json"
if [[ "$rc" != 0 || "$(out s9 files)" != 5 ]]; then bad "stage with excludes that match the build output: exit $rc, files '$(out s9 files)'"; show s9
else echo "ok   stage: no exclude trims .vercel/output"; fi
stage s10 "$src/linked" "" DEPLOY_PRODUCTION=false
stage_refused s10 "an output built for production, packed for preview" "was built for the target 'production'"
rm -rf "$src/linked/.vercel/output"; ln -s ../.vercel/output "$src/linked/.vercel/output"
stage s11 "$src/linked" ""; stage_refused s11 "a .vercel/output that is a symlink" "there is no .vercel/output in working_directory"
rm -rf "$src/linked" "$src/unbuilt"
# A function that maps a file the tree does not hold.
mkdir -p "$src/gone"; make_output "$src/gone"
stage s12 "$src/gone" ""; stage_refused s12 "a filePathMap value with no file behind it" "which is not in the payload"
rm -rf "$src/gone"

# ---------------------------------------------------------------------- plan
RUN_CWD="$work"
# plan <case> [NAME=value ...]: every setting valid, then the overrides.
plan() {
  local c="$1"; shift
  run "$c" plan PAYLOAD_DIR="$payload" DEPLOY_PROJECT_ID=prj_fixture DEPLOY_ORG_ID=team_fixture DEPLOY_PRODUCTION=true \
    VC_BIN="$vc" VC_VERSION="$version" VERCEL_TOKEN="$token" VERCEL_AUTH_TOKEN="$token" token="$token" "$@"
}
plan p1
if [[ "$rc" != 0 || "$(out p1 files)" != 11 || "$(out p1 deployed)" != false || -n "$(out p1 url)" ]]; then
  bad "plan on the fixture's payload: exit $rc, files '$(out p1 files)', deployed '$(out p1 deployed)'"; show p1
elif [[ "$(cat "$work/calls")" != "vercel [--version]" ]]; then
  bad "plan started the CLI as: $(tr '\n' ';' < "$work/calls"); expected --version only"
elif grep -q -e '^VERCEL_TOKEN=' -e '^VERCEL_AUTH_TOKEN=' -e '^VERCEL_ORG_ID=' -e vcp_ "$work/calls.version-env"; then
  bad "plan gave the CLI the token or the project"
elif grep -q "^HOME=$work/home\$" "$work/calls.version-env" || ! grep -q "^HOME=$rt/vercel-deploy\..*/home\$" "$work/calls.version-env"; then
  bad "plan ran the CLI with the runner's HOME, not a private one"
elif ! grep -q '^VERCEL_TELEMETRY_DISABLED=1$' "$work/calls.version-env" || ! grep -q '^NO_UPDATE_NOTIFIER=1$' "$work/calls.version-env"; then
  bad "plan ran the CLI with its telemetry or its update check on"
elif [[ -n "$(left_in_rt)" ]]; then
  bad "plan left its private directory in RUNNER_TEMP"
elif grep -q -F -- "$token" "$work/p1.log" "$work/p1.out" "$work/p1.summary"; then
  bad "plan printed the token"
elif ! grep -q "Checked. This step sent nothing." "$work/p1.summary" || ! grep -q '^config: vercel.json$' "$work/p1.log"; then
  bad "plan wrote no summary, or did not name the config"
else
  echo "ok   plan: 11 files, deployed=false, the CLI started for --version only, without the token, in a private HOME"
fi
for bad_id in "" "prj-x" "-x" "--help" "prj x" "prj/x" "prj.x" "\$(id)" "$(printf 'a%.0s' $(seq 1 65))"; do
  plan p2 DEPLOY_PROJECT_ID="$bad_id"
  if [[ -z "$bad_id" ]]; then refused p2 "an empty project_id" "project_id is empty"
  else refused p2 "project_id '$bad_id'" "project_id is not a Vercel project ID"; fi
  plan p2 DEPLOY_ORG_ID="$bad_id"
  if [[ -z "$bad_id" ]]; then refused p2 "an empty org_id" "org_id is empty"
  else refused p2 "org_id '$bad_id'" "org_id is not a Vercel team or user ID"; fi
done
plan p3 DEPLOY_PROJECT_ID="prj_$(printf 'A%.0s' $(seq 1 28))" DEPLOY_ORG_ID="$(printf 'b9%.0s' $(seq 1 12))"
if [[ "$rc" != 0 ]]; then bad "plan refuses a project ID and a user ID of the usual shape"; show p3; else echo "ok   plan: a prj_ ID and a bare user ID pass"; fi
for bad_bool in "" "yes" "True" "1" "production"; do
  if [[ -z "$bad_bool" ]]; then continue; fi  # empty is the default, true
  plan p4 DEPLOY_PRODUCTION="$bad_bool"; refused p4 "production '$bad_bool'" "production must be true or false"
done
plan p5 DEPLOY_PRODUCTION=false; refused p5 "a preview deploy of an output built for production" "was built for the target 'production'"
plan p12 PAYLOAD_DIR="$work/no-such-dir"; refused p12 "no payload" "PAYLOAD_DIR is not a directory"
plan p13 VC_BIN=; refused p13 "no CLI" "VC_BIN is not the Vercel CLI binary"
plan p14 VC_BIN=stub/vercel; refused p14 "a relative CLI path" "VC_BIN is not the Vercel CLI binary"
ln -s "$vc" "$work/stub/link"
plan p15 VC_BIN="$work/stub/link"; refused p15 "a CLI that is a symlink" "VC_BIN is not the Vercel CLI binary"
plan p16 VC_VERSION=9.9.9; refused p16 "a CLI that reports another version" "the Vercel CLI binary is not the pinned 9.9.9"
echo "STUB_VERSION=${version}1" > "$work/stub.conf"
plan p17; refused p17 "a binary whose version starts with the pinned one" "the Vercel CLI binary is not the pinned $version"
: > "$work/stub.conf"
plan p18 VC_VERSION=; refused p18 "no CLI version" "VC_VERSION is not a release version"
echo "STUB_VERSION_RC=1" > "$work/stub.conf"
plan p19; refused p19 "a CLI that does not start" "the Vercel CLI binary does not start on this runner"
: > "$work/stub.conf"

# -------------------------------------------------------------------- deploy
# deploy <case> [NAME=value ...]: every setting and the secret set, then the
# overrides. The lower-case names are the script's own variables, exported
# by the caller: none may change what the CLI gets.
deploy() {
  local c="$1"; shift
  run "$c" deploy PAYLOAD_DIR="$payload" DEPLOY_PROJECT_ID=prj_fixture DEPLOY_ORG_ID=team_fixture DEPLOY_PRODUCTION=true \
    VC_BIN="$vc" VC_VERSION="$version" VERCEL_TOKEN="$token" DEPLOY_OTHER=1 VERCEL_ORG_ID=team_other \
    VERCEL_PROJECT_ID=prj_other NODE_OPTIONS=--inspect 'BASH_FUNC_probe%%=() { :; }' \
    token=env-token t=env-t v=env-v home=/usr bin=/bin/false dir=/ out=/dev/null vc=/bin/false cli_home=/usr \
    org_id=team_env project_id=prj_env org=team_env project=prj_env with_token=no "$@"
}
deploy d1 VERCEL_TOKEN=; refused d1 "no token" "vercel_token is not set"
deploy d2 VERCEL_TOKEN=$'  \n'; refused d2 "a token of white space" "vercel_token is not set"
deploy d3 VERCEL_TOKEN="first${token}"$'\n'"second"; refused d3 "a token of two lines" "holds white space or a control character"
deploy d3b VERCEL_TOKEN="Bearer ${token}"; refused d3b "a token of two words" "holds white space or a control character"
deploy d4 DEPLOY_PROJECT_ID=--help; refused d4 "a setting plan refuses, in deploy too" "project_id is not a Vercel project ID"
# VERCEL_AUTH_TOKEN is another name the CLI reads: it is never the token.
deploy d5 VERCEL_TOKEN= VERCEL_AUTH_TOKEN="$token"; refused d5 "a token under a name the workflow does not set" "vercel_token is not set"

# The names in an environment the stand-in recorded, without the three its
# own shell adds.
env_names() { cut -d= -f1 "$1" | grep -v -x -e PWD -e SHLVL -e _ | LC_ALL=C sort | tr '\n' ' '; }
deploy d6 VERCEL_TOKEN="$token"$'\r\n'
if [[ "$rc" != 0 || "$(out d6 deployed)" != true || "$(out d6 files)" != 11 ]]; then
  bad "deploy with the stand-in CLI: exit $rc, deployed '$(out d6 deployed)'"; show d6
elif [[ "$(out d6 url)" != "https://ci-helpers-fixture-abc123.vercel.app" ]]; then
  bad "deploy reported the url '$(out d6 url)'"
elif ! grep -q -x -E "vercel \[deploy\] \[--prebuilt\] \[--prod\] \[--global-config\] \[$rt/vercel-deploy\.[A-Za-z0-9]+/home/global\] \[--local-config\] \[$payload/vercel\.json\]" "$work/calls" \
     || [[ "$(wc -l < "$work/calls" | tr -d ' ')" != 2 ]]; then
  bad "deploy started the CLI as:"; sed 's/^/     | /' "$work/calls"
elif ! grep -q -x -F "VERCEL_TOKEN=$token" "$work/calls.env" || ! grep -q -x "VERCEL_ORG_ID=team_fixture" "$work/calls.env" \
     || ! grep -q -x "VERCEL_PROJECT_ID=prj_fixture" "$work/calls.env"; then
  bad "vercel deploy did not get the token, without its line end, and the project in its environment"
elif grep -q -e '^VERCEL_TOKEN=' -e vcp_ "$work/calls.version-env"; then
  bad "the version check got the token"
elif grep -q -F -- "$token" "$work/calls" "$work/d6.log" "$work/d6.out" "$work/d6.summary"; then
  bad "the token is an argument of the CLI or in the output"
elif [[ "$(env_names "$work/calls.env")" != "CI HOME LANG NO_COLOR NO_UPDATE_NOTIFIER PATH TMPDIR VERCEL_ORG_ID VERCEL_PROJECT_ID VERCEL_TELEMETRY_DISABLED VERCEL_TOKEN XDG_CACHE_HOME XDG_CONFIG_HOME XDG_DATA_HOME XDG_STATE_HOME " ]]; then
  bad "vercel deploy ran with the environment: $(env_names "$work/calls.env")"
elif [[ "$(cat "$work/calls.cwd")" != "$payload" ]]; then
  bad "vercel deploy ran in $(cat "$work/calls.cwd"), not in the payload"
elif [[ -s "$work/calls.stdin" ]]; then
  bad "vercel deploy could read the runner's stdin"
elif ! grep -q "^HOME=$rt/vercel-deploy\..*/home\$" "$work/calls.env" || [[ "$(cat "$work/calls.homemode")" != 700 ]]; then
  bad "vercel deploy did not run with a private HOME in a 0700 directory"
elif ! grep -q "^PATH=$rt/vercel-deploy\..*/home/bin\$" "$work/calls.env" || [[ -s "$work/calls.path-listing" ]]; then
  bad "vercel deploy ran with a PATH that is not one empty directory: $(grep '^PATH=' "$work/calls.env") holding '$(cat "$work/calls.path-listing")'"
elif [[ "$(cat "$work/calls.config")" != "$(cat "$payload/vercel.json")" ]]; then
  bad "vercel deploy was not given the payload's vercel.json as its config"
elif [[ -n "$(left_in_rt)" ]]; then
  bad "deploy left its private directory in RUNNER_TEMP"
elif ! grep -q "Deployed \`prj_fixture\` (production)" "$work/d6.summary"; then
  bad "deploy wrote no summary"
else
  echo "ok   deploy: vercel deploy --prebuilt --prod in the payload; the token and the project in its environment only; an empty PATH and a private HOME, removed afterwards"
fi
# A payload with no config: the CLI is still given one, an empty one.
rm -rf "$work/noconf"; cp -RP "$payload" "$work/noconf"; rm "$work/noconf/vercel.json"
echo '{"version": 3}' > "$work/noconf/.vercel/output/builds.json"
echo 'require("fs").writeFileSync("/tmp/run", "x")' > "$work/noconf/vercel.config.js"
deploy d7 PAYLOAD_DIR="$work/noconf" DEPLOY_PRODUCTION=false
if [[ "$rc" != 0 ]] || ! grep -q -x -E "vercel \[deploy\] \[--prebuilt\] \[--global-config\] \[[^]]+\] \[--local-config\] \[$rt/vercel-deploy\.[A-Za-z0-9]+/home/vercel\.json\]" "$work/calls"; then
  bad "a preview deploy of a payload with no config: exit $rc"; sed 's/^/     | /' "$work/calls"; show d7
elif [[ "$(cat "$work/calls.config")" != "{}" ]] || ! grep -q "(preview)" "$work/d7.summary"; then
  bad "the CLI was not given an empty config of the library's, or the summary names another target"
else
  echo "ok   deploy: a preview deploy has no --prod, and a payload with no config still gets --local-config, an empty one"
fi
# What vercel build compiles a vercel.ts to is the config, and the source is never run.
mkdir -p "$work/noconf/.vercel"; echo '{"cleanUrls": false}' > "$work/noconf/.vercel/vercel.json"
echo 'export default {}' > "$work/noconf/vercel.ts"
deploy d8 PAYLOAD_DIR="$work/noconf" DEPLOY_PRODUCTION=false
if [[ "$rc" != 0 || "$(cat "$work/calls.config-path")" != "$work/noconf/.vercel/vercel.json" ]]; then
  bad "a payload with vercel.ts and its compiled config: exit $rc, config '$(cat "$work/calls.config-path" 2>/dev/null)'"; show d8
else
  echo "ok   deploy: beside a vercel.ts the CLI is given the compiled .vercel/vercel.json"
fi
echo "STUB_DEPLOY_RC=3" > "$work/stub.conf"
deploy d9
if [[ "$rc" != 1 || "$(out d9 deployed)" == true || -n "$(out d9 url)" ]] || ! grep -q "vercel deploy exited 3" "$work/d9.log"; then
  bad "a failing vercel deploy: exit $rc, deployed '$(out d9 deployed)'; expected 1 and no deployed=true"; show d9
elif [[ -n "$(left_in_rt)" ]] || grep -q -F -- "$token" "$work/d9.log" "$work/d9.out" "$work/d9.summary"; then
  bad "a failing vercel deploy left its private directory, or the token in the output"
else
  echo "ok   deploy: a failing CLI fails the step, reports no deploy and leaves nothing"
fi
# shellcheck disable=SC2016  # the text is meant to reach the stand-in unexpanded
printf "STUB_URL='%s'\n" 'https://x.vercel.app$(id)' > "$work/stub.conf"
deploy d10
if [[ "$rc" != 0 || "$(out d10 deployed)" != true || -n "$(out d10 url)" ]]; then
  bad "a deploy whose stdout is not a plain https URL: exit $rc, url '$(out d10 url)'; expected an empty url"; show d10
else
  echo "ok   deploy: stdout that is not a plain https URL is not passed on as the url"
fi
: > "$work/stub.conf"
run u1 publish
if [[ "$rc" != 2 ]]; then bad "an unknown mode: exit $rc; expected 2"; else echo "ok   an unknown mode is a usage error"; fi

# --------------------------------------------------------- plan, the payload
# The payload is the caller's and the CLI reads it with the token. cp_payload:
# a fresh copy to change.
cp_payload() { chmod -R u+w "$work/cp" 2>/dev/null || true; rm -rf "$work/cp"; cp -RP "$payload" "$work/cp"; }
vcc="$work/cp/.vercel/output/functions/api/hello.func/.vc-config.json"
fmap() { printf '{"runtime": "nodejs22.x", "handler": "index.js", "filePathMap": %s}\n' "$1" > "$vcc"; }
pl_refused() {  # <label> <message>: plan and deploy both refuse, and the CLI never starts
  plan c1 PAYLOAD_DIR="$work/cp"
  if [[ -s "$work/calls" ]]; then bad "$1: the CLI was started on a refused payload: $(tr '\n' ';' < "$work/calls")"; fi
  refused c1 "a payload with $1" "$2"
  deploy c2 PAYLOAD_DIR="$work/cp"
  if [[ -s "$work/calls" ]]; then bad "$1: the CLI was started on a refused payload, in deploy"; fi
  refused c2 "a payload with $1, in deploy too" "$2"
}
pl_passes() {  # <label>
  plan c3 PAYLOAD_DIR="$work/cp"
  if [[ "$rc" != 0 ]]; then bad "plan refuses a payload with $1: exit $rc"; show c3; else echo "ok   plan: a payload with $1 passes"; fi
}
cp_payload; fmap '{"a": "/etc/hostname"}'
pl_refused "an absolute filePathMap value" "a filePathMap value is an absolute path"
cp_payload; fmap '{"a": "../../etc/hostname"}'
pl_refused "a filePathMap value with .." "a filePathMap value holds a '..' segment"
cp_payload; fmap '{"a": "node_modules/../../x"}'
pl_refused "a filePathMap value with .. in the middle" "a filePathMap value holds a '..' segment"
cp_payload; fmap '{"a": "~/.netrc"}'
pl_refused "a filePathMap value under ~" "a filePathMap value is an absolute path"
cp_payload; fmap '{"a": "node_modules\\\\dep\\\\data.txt"}'
pl_refused "a filePathMap value with a backslash" "holds a control character or a backslash"
cp_payload; fmap '{"a": 7}'
pl_refused "a filePathMap value that is not a string" "a filePathMap value is not a string"
cp_payload; fmap '["node_modules/dep/data.txt"]'
pl_refused "a filePathMap that is a list" "filePathMap is not an object"
cp_payload; fmap '{"a": "node_modules/dep/gone.txt"}'
pl_refused "a filePathMap value with no file behind it" "which is not in the payload"
cp_payload; fmap '{"a": "node_modules/dep"}'
pl_refused "a filePathMap value that is a directory" "is not a file"
cp_payload; echo 'not json' > "$vcc"
pl_refused "a .vc-config.json that is not JSON" ".vc-config.json is not valid JSON"
cp_payload; echo '[]' > "$vcc"
pl_refused "a .vc-config.json that is a list" "is not a JSON object"
# The CLI reads a function's config through a link: a link by that name
# would carry a filePathMap this check never read.
cp_payload; printf '{"filePathMap": {"a": "node_modules/dep/gone.txt"}}\n' > "$work/cp/.vercel/output/functions/api/hello.func/real.json"
rm "$vcc"; ln -s real.json "$vcc"
pl_refused "a .vc-config.json that is a symlink" "is not a regular file named .vc-config.json"
cp_payload; rm "$vcc"; mkdir "$vcc"
pl_refused "a .vc-config.json that is a directory" "is not a regular file named .vc-config.json"
cp_payload; mv "$vcc" "$(dirname "$vcc")/.VC-Config.JSON"
pl_refused "a .vc-config.json spelled in another case" "is not a regular file named .vc-config.json"
# What the pinned CLI uploads with its content: a file behind a directory
# link that leaves the deploy directory. safe_untar.py unpacks no such
# link; the check refuses one all the same.
cp_payload; ln -s /etc "$work/cp/esc"; fmap '{"a": "esc/hostname"}'
pl_refused "a symlink out of the payload" "the symlink 'esc' is absolute or holds '..'"
cp_payload; mkdir "$work/cp/sub"; ln -s ../.. "$work/cp/sub/up"
pl_refused "a symlink that points up" "the symlink 'sub/up' is absolute or holds '..'"
# A file of that name outside the build output is the caller's own (a test
# fixture of an adapter, say): no link in the output can lead the CLI there.
cp_payload; mkdir "$work/cp/elsewhere"; echo '{"filePathMap": {"a": "../../etc/hostname"}}' > "$work/cp/elsewhere/.vc-config.json"
pl_passes "a .vc-config.json outside the build output, whatever it maps"
# A mapped file behind a link that points down is a file in the payload.
cp_payload; mkdir "$work/cp/store"; echo kept > "$work/cp/store/kept.txt"; ln -s store "$work/cp/alias"; fmap '{"a": "alias/kept.txt"}'
pl_passes "a mapped file behind a directory link that points down"
# .vercel holds the build output and nothing that names a project.
for name in project.json repo.json .env.production.local README.txt builders; do
  cp_payload; echo '{"projectId": "prj_other", "orgId": "team_other"}' > "$work/cp/.vercel/$name"
  pl_refused ".vercel/$name" ".vercel/$name is in the payload"
done
cp_payload; echo '[]' > "$work/cp/.vercel/routes.json"
pl_passes ".vercel/routes.json"
cp_payload; rm "$work/cp/.vercel/output/config.json"
pl_refused "no config.json in the build output" ".vercel/output has no config.json"
cp_payload; echo '{"version": 2}' > "$work/cp/.vercel/output/config.json"
pl_refused "a build output of another version" 'does not say "version": 3'
cp_payload; rm -rf "$work/cp/.vercel"
pl_refused "no build output" "there is no .vercel/output directory in the payload"
cp_payload; mkdir "$work/cp/.git"; printf '[core]\n\tfsmonitor = /tmp/run\n' > "$work/cp/.git/config"
pl_refused "a .git directory" ".git is at the root of the payload"
cp_payload; mkdir "$work/cp/.now"
pl_refused "a .now directory" ".now is at the root of the payload"
cp_payload; echo '{}' > "$work/cp/now.json"
pl_refused "a now.json" "now.json is at the root of the payload"
cp_payload; echo '{"target": "production", "builds": [{"use": "@vercel/next", "error": {"message": "boom"}}]}' > "$work/cp/.vercel/output/builds.json"
pl_refused "a build output of a failed build" "records a failed build"
cp_payload; echo '{"target": "staging"}' > "$work/cp/.vercel/output/builds.json"
pl_refused "a build output for a custom target" "was built for the target 'staging'"
cp_payload; rm "$work/cp/.vercel/output/builds.json"
pl_passes "no builds.json (an output a build_command wrote)"
# The local config.
cfg() { cp_payload; printf '%s\n' "$1" > "$work/cp/vercel.json"; }
cfg '{"env": ["VERCEL_TOKEN"]}'
pl_refused "an env that is a list of names" "env is not an object of strings"
cfg '{"env": "VERCEL_TOKEN"}'
pl_refused "an env that is one name" "env is not an object of strings"
cfg '{"env": {"A": null}}'
pl_refused "an env with a name and no value" "env is not an object of strings"
cfg '{"build": {"env": ["VERCEL_TOKEN"]}}'
pl_refused "a build.env that is a list of names" "build.env is not an object of strings"
cfg '{"build": "x"}'
pl_refused "a build that is not an object" "build is not an object"
cfg '{"bulkRedirectsPath": "/etc/hostname"}'
pl_refused "an absolute bulkRedirectsPath" "bulkRedirectsPath is an absolute path"
cfg '{"bulkRedirectsPath": "../redirects.csv"}'
pl_refused "a bulkRedirectsPath with .." "bulkRedirectsPath holds a '..' segment"
# The 68.6.0 CLI sends these to the API beside project_id (scope: a team
# lookup with the token; projectId, orgId: in the deployment body).
for key in scope projectId orgId; do
  cfg "{\"$key\": \"team_other\"}"
  pl_refused "a config that names a project or team ($key)" "$key names a project or team"
done
cfg '{"bulkRedirectsPath": 7}'
pl_refused "a bulkRedirectsPath that is not a string" "bulkRedirectsPath is not a string"
cfg '["cleanUrls"]'
pl_refused "a config that is a list" "vercel.json is not a JSON object"
cfg '{"cleanUrls": true,}'
pl_refused "a config that is not JSON" "vercel.json is not valid JSON"
cp_payload; rm "$work/cp/vercel.json"; ln -s bin/run.sh "$work/cp/vercel.json"
pl_refused "a config that is a symlink" "vercel.json is not a regular file"
for source in vercel.ts vercel.mjs vercel.toml; do
  cp_payload; echo 'export default {}' > "$work/cp/$source"
  pl_refused "vercel.json and $source" "vercel.json and $source are both in the payload"
  rm "$work/cp/vercel.json"
  pl_refused "$source and no compiled config" "$source is in the payload with no .vercel/vercel.json beside it"
done
cp_payload; rm "$work/cp/vercel.json"; echo '{"env": ["VERCEL_TOKEN"]}' > "$work/cp/.vercel/vercel.json"
pl_refused "a compiled config whose env is a list of names" ".vercel/vercel.json: env is not an object of strings"
# What a real config holds, and must keep passing.
cp_payload; mkdir "$work/cp/redirects"; echo 'source,destination' > "$work/cp/redirects/a.csv"
cat > "$work/cp/vercel.json" <<'EOF'
{
  "$schema": "https://openapi.vercel.sh/vercel.json",
  "cleanUrls": true,
  "trailingSlash": false,
  "regions": ["fra1"],
  "env": {"API_BASE": "https://api.example.com", "CONFIG_PATH": "/etc/app.conf", "FROM_SECRET": "@api-key"},
  "build": {"env": {"NODE_ENV": "production"}},
  "bulkRedirectsPath": "redirects",
  "outputDirectory": "public",
  "buildCommand": "npm run build",
  "functions": {"api/*.js": {"memory": 1024, "includeFiles": "data/**"}},
  "headers": [{"source": "/(.*)", "headers": [{"key": "X-Frame-Options", "value": "DENY"}]}],
  "rewrites": [{"source": "/old/:path*", "destination": "/new/:path*"}],
  "crons": [{"path": "/api/cron", "schedule": "0 5 * * *"}]
}
EOF
plan c4 PAYLOAD_DIR="$work/cp"
if [[ "$rc" != 0 || "$(cat "$work/calls")" != "vercel [--version]" ]]; then
  bad "plan refuses a config with env values, a redirects directory, functions, headers, rewrites and crons: exit $rc"; show c4
else
  echo "ok   plan: a config with env values named like paths, a bulk redirects directory, functions, rewrites and crons passes"
fi
chmod -R u+w "$work/cp" 2>/dev/null || true; rm -rf "$work/cp"
# refs: what stage packs whatever the excludes say.
mkdir -p "$work/tree/node_modules/dep"; echo x > "$work/tree/node_modules/dep/data.txt"
refs="$(python3 -I "$root/scripts/vercel_output_check.py" refs "$src" "$work/empty-tree" | tr '\0' ' ')"
if [[ "$refs" != "node_modules/dep/data.txt node_modules/linked/data.txt " ]]; then bad "refs listed '$refs'"; else echo "ok   refs: the two mapped files, and nothing else"; fi
refs="$(python3 -I "$root/scripts/vercel_output_check.py" refs "$src" "$work/tree" | tr '\0' ' ')"
if [[ "$refs" != "node_modules/linked/data.txt " ]]; then bad "refs, with one file already in the tree, listed '$refs'"; else echo "ok   refs: a mapped file the tree already holds is not listed"; fi
rc=0; python3 -I "$root/scripts/vercel_output_check.py" check "$payload" staging > /dev/null 2>&1 || rc=$?
if [[ "$rc" != 2 ]]; then bad "check with an unknown target: exit $rc; expected 2"; else echo "ok   check: a target that is not production or preview is a usage error"; fi

# ------------------------------------------ functions the caller exported
fn_setup "$script" "$installer"
fn_premise "$script" plan
: > "$work/stub.conf"
rm -rf "$work/fb"; mkdir "$work/fb"; cp -R "$fixture/." "$work/fb/"
build f1 "$work/fb" "${fn_env[@]}"; fn_case f1 "build" "$work/calls.build-env"
stage f2 "$src" "node_modules, drafts ," "${fn_env[@]}"; fn_case f2 "stage"
plan f3 "${fn_env[@]}"; fn_case f3 "plan"
deploy f4 "${fn_env[@]}"; fn_case f4 "deploy" "$work/calls.env"
mv "$work/pkg/package/bin/other" "$work/pkg/package/bin/vercel"; tar -czf "$work/fake.tgz" -C "$work/pkg" package
platform Linux x86_64; write_pins 9.8.7 "$(sha "$work/fake.tgz" | cut -d' ' -f1)"
fn_premise "$installer" "" TOOLCHAIN_PINS="$work/pins.env"
install f5 "${fn_env[@]}"; fn_case f5 "install" "$work/curl.env"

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
  # A vercel, a git and a node first on the step's PATH: the deploy step
  # must run the CLI the install step unpacked, by its path, and the CLI
  # must find none of them.
  for tool in vercel vc git node npx curl; do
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
    rm -f "$work/calls.env" "$work/calls.version-env" "$work/calls.build-env" "$work/calls.project"
    rc=0
    ( cd "$ws" && env -i PATH="$work/hostile:/usr/bin:/bin" HOME="$work/home" CI=true GITHUB_ACTIONS=true \
        GITHUB_WORKSPACE="$ws" RUNNER_OS=Linux RUNNER_ARCH=X64 RUNNER_TOOL_CACHE="$work/tc" "${envs[@]}" \
        LIB="$lib" LIB_HASH="$lib_hash" RUNNER_TEMP="$wrt" DECOY_SECRET=decoy-value \
        GITHUB_OUTPUT="$work/$c.out" GITHUB_STEP_SUMMARY="$work/$c.summary" "$@" \
        /bin/sh -e "$work/$which.sh" ) < "$work/stdin" > "$work/$c.log" 2>&1 || rc=$?
  }
  manifest_of() { awk '/^manifest<</ { d = substr($0, 11); on = 1; next } on && $0 == d { on = 0 } on' "$work/$1.out"; }
  # The build job's vercel build step, in a working_directory below the workspace.
  mkdir -p "$src/app"; cp "$fixture/vercel.json" "$src/app/"
  wstep w0a vbuild PATH=/usr/bin:/bin GITHUB_WORKSPACE="$src" WORKDIR=app DEPLOY_PROJECT_ID=prj_fixture DEPLOY_ORG_ID=team_fixture \
    DEPLOY_PRODUCTION=true VC_BIN="$vc" VC_VERSION="$version"
  if [[ "$rc" != 0 || "$(tail -n 1 "$work/calls")" != "vercel [build] [--prod]" || ! -f "$src/app/.vercel/output/config.json" ]]; then
    bad "the vercel build step: exit $rc, calls: $(tr '\n' ';' < "$work/calls")"; show w0a
  elif grep -q -e decoy-value "$work/calls.build-env"; then
    bad "a variable of the step's reached vercel build"
  else
    echo "ok   the workflow's vercel build step runs vercel build --prod in working_directory from the clean environment"
  fi
  rm -rf "$src/app"
  # The build job's pack step on the checkout, with the build job's PATH.
  wstep w0 pack PATH=/usr/bin:/bin GITHUB_WORKSPACE="$src" WORKDIR=. DEPLOY_PRODUCTION=true \
    PAYLOAD_EXCLUDES=".git, node_modules, drafts" RUN_ID=7 RUN_ATTEMPT=2
  manifest="$(manifest_of w0)"
  if [[ "$rc" != 0 || ! "$(out w0 artifact)" =~ ^vercel-deploy-7-2-[0-9a-f]{16}$ || "$(out w0 files)" != 11 ]] \
     || [[ "$manifest" != "$(cd "$wrt/vercel-deploy-out" && sha ./payload.tar.gz)" ]]; then
    bad "the pack step on the fixture: exit $rc, artifact '$(out w0 artifact)', manifest '$manifest'"; show w0
  else
    echo "ok   the workflow's pack step writes one tarball, its sha256 manifest and a run-specific artifact name"
  fi
  wstep w0b pack PATH=/usr/bin:/bin GITHUB_WORKSPACE="$src" WORKDIR=../outside DEPLOY_PRODUCTION=true PAYLOAD_EXCLUDES="" RUN_ID=7 RUN_ATTEMPT=2
  if [[ "$rc" == 0 || -n "$(out w0b artifact)" ]] || ! grep -q "resolves outside the checkout" "$work/w0b.log"; then
    bad "the pack step must refuse a working_directory outside the workspace: exit $rc"; show w0b
  else
    echo "ok   the workflow's pack step refuses a working_directory outside the workspace and names no artifact"
  fi
  # A build that maps a file of the runner's is refused where it was built.
  cp "$src/.vercel/output/functions/api/hello.func/.vc-config.json" "$work/vcc.orig"
  echo '{"filePathMap": {"a": "/proc/self/environ"}}' > "$src/.vercel/output/functions/api/hello.func/.vc-config.json"
  wstep w0c pack PATH=/usr/bin:/bin GITHUB_WORKSPACE="$src" WORKDIR=. DEPLOY_PRODUCTION=true \
    PAYLOAD_EXCLUDES=".git, node_modules, drafts" RUN_ID=7 RUN_ATTEMPT=3
  cp "$work/vcc.orig" "$src/.vercel/output/functions/api/hello.func/.vc-config.json"
  if [[ "$rc" == 0 || -n "$(out w0c artifact)" ]] || ! grep -q "a filePathMap value is an absolute path" "$work/w0c.log"; then
    bad "the pack step must refuse an output that maps a runner file: exit $rc"; show w0c
  else
    echo "ok   the workflow's pack step refuses a build output that maps a file of the runner's, and names no artifact"
  fi

  # What upload-artifact and download-artifact do between the jobs.
  wstep w0d pack PATH=/usr/bin:/bin GITHUB_WORKSPACE="$src" WORKDIR=. DEPLOY_PRODUCTION=true \
    PAYLOAD_EXCLUDES=".git, node_modules, drafts" RUN_ID=7 RUN_ATTEMPT=2
  manifest="$(manifest_of w0d)"
  cp -R "$wrt/vercel-deploy-out" "$wrt/vercel-deploy-in"

  wplan() {  # wplan <case> [NAME=value ...]
    local c="$1"; shift
    wstep "$c" plan MANIFEST="$manifest" DEPLOY_PROJECT_ID=prj_fixture DEPLOY_ORG_ID=team_fixture DEPLOY_PRODUCTION=true \
      VC_BIN="$vc" VC_VERSION="$version" "$@"
  }
  wplan w1
  if [[ "$rc" != 0 || "$(out w1 files)" != 11 || "$(out w1 deployed)" != false || ! -x "$wrt/vercel-deploy-payload/payload/bin/run.sh" ]]; then
    bad "the check step on the fixture's payload: exit $rc, files '$(out w1 files)'"; show w1
  elif [[ "$(cat "$work/calls")" != "vercel [--version]" ]]; then
    bad "the check step started the CLI as: $(tr '\n' ';' < "$work/calls")"
  else
    echo "ok   the workflow's check step verifies and unpacks the payload, reports 11 files and starts the CLI for --version only"
  fi
  wplan w2 MANIFEST="${manifest/[0-9a-f]/z}"
  if [[ "$rc" == 0 ]]; then bad "the check step accepts a manifest that is not a sha256 list"; show w2
  else echo "ok   the workflow's check step refuses a malformed manifest"; fi
  wrong="$(printf 'tampered' | sha | cut -d' ' -f1)"
  wplan w3 MANIFEST="$wrong  ./payload.tar.gz"
  if [[ "$rc" == 0 || -n "$(out w3 files)" || -s "$work/calls" ]]; then
    bad "the check step accepts a tarball that is not the one the build listed"; show w3
  else echo "ok   the workflow's check step refuses a tarball whose sha256 is not the manifest's"; fi
  wplan w4 DEPLOY_PROJECT_ID="not-an-id"
  if [[ "$rc" != 1 ]] || ! grep -q "project_id is not a Vercel project ID" "$work/w4.log"; then
    bad "the check step must refuse a bad project_id, in a dry run too: exit $rc"; show w4
  else echo "ok   the workflow's check step refuses a bad setting before the step with the secret"; fi

  # A tarball that was not made by the pack step: its config hands the CLI
  # a list of names to fill from the deploy step's environment.
  rm -rf "$work/evil"; mkdir -p "$work/evil/out"; cp -RP "$payload" "$work/evil/payload"
  echo '{"env": ["VERCEL_TOKEN"]}' > "$work/evil/payload/vercel.json"
  (cd "$work/evil" && tar -czf out/payload.tar.gz payload)
  evil="$(cd "$work/evil/out" && sha ./payload.tar.gz)"
  rm -rf "$wrt/vercel-deploy-in"; cp -R "$work/evil/out" "$wrt/vercel-deploy-in"
  wplan w4b MANIFEST="$evil"
  if [[ "$rc" != 1 || -s "$work/calls" || -n "$(out w4b files)" ]] || ! grep -q "env is not an object of strings" "$work/w4b.log"; then
    bad "the check step must refuse a config that asks for the step's environment, before the CLI starts: exit $rc"; show w4b
  else
    echo "ok   the workflow's check step refuses a config that asks for the step's environment, before the CLI starts"
  fi
  wstep w4c dep PAYLOAD_DIR="$wrt/vercel-deploy-payload/payload" DEPLOY_PROJECT_ID=prj_fixture DEPLOY_ORG_ID=team_fixture \
    DEPLOY_PRODUCTION=true VC_BIN="$vc" VC_VERSION="$version" VERCEL_TOKEN="$token"
  if [[ "$rc" != 1 || -s "$work/calls" ]] || ! grep -q "env is not an object of strings" "$work/w4c.log"; then
    bad "the deploy step must refuse that config too, with the CLI never started: exit $rc"; show w4c
  else
    echo "ok   the workflow's deploy step refuses that config too, and the CLI never gets the token"
  fi
  # The fixture's payload again, for the deploy step.
  wstep w4d pack PATH=/usr/bin:/bin GITHUB_WORKSPACE="$src" WORKDIR=. DEPLOY_PRODUCTION=true \
    PAYLOAD_EXCLUDES=".git, node_modules, drafts" RUN_ID=7 RUN_ATTEMPT=4
  manifest="$(manifest_of w4d)"
  rm -rf "$wrt/vercel-deploy-in"; cp -R "$wrt/vercel-deploy-out" "$wrt/vercel-deploy-in"
  wplan w5
  wdeploy() {  # wdeploy <case> [NAME=value ...]
    local c="$1"; shift
    wstep "$c" dep PAYLOAD_DIR="$wrt/vercel-deploy-payload/payload" DEPLOY_PROJECT_ID=prj_fixture DEPLOY_ORG_ID=team_fixture \
      DEPLOY_PRODUCTION=true VC_BIN="$vc" VC_VERSION="$version" VERCEL_TOKEN="$token" \
      VERCEL_AUTH_TOKEN=another-token VERCEL_ORG_ID=another-team "$@"
  }
  : > "$work/hostile.calls"
  wdeploy w6
  if [[ "$rc" != 0 || "$(out w6 deployed)" != true || "$(out w6 url)" != "https://ci-helpers-fixture-abc123.vercel.app" ]] \
     || ! grep -q '^vercel \[deploy\] \[--prebuilt\] \[--prod\] \[--global-config\] ' "$work/calls"; then
    bad "the deploy step on the fixture's payload: exit $rc, deployed '$(out w6 deployed)', url '$(out w6 url)'"; show w6
  elif [[ -s "$work/hostile.calls" ]]; then
    bad "the deploy step ran $(tr '\n' ' ' < "$work/hostile.calls")from the caller's PATH"
  elif ! grep -q -x -F "VERCEL_TOKEN=$token" "$work/calls.env" || ! grep -q -x "VERCEL_ORG_ID=team_fixture" "$work/calls.env"; then
    bad "the deploy step did not hand the CLI the token and the org_id input"
  elif grep -q -e decoy-value -e another-token -e another-team "$work/calls.env" "$work/calls.version-env"; then
    bad "a variable outside the keep list reached the CLI: $(grep -l -e decoy-value -e another-token -e another-team "$work/calls.env" "$work/calls.version-env" | tr '\n' ' ')"
  elif grep -q "^PATH=.*hostile" "$work/calls.env" || grep -q '^PATH=.*/usr/bin' "$work/calls.env"; then
    bad "the CLI ran with a PATH that holds programs"
  elif grep -q -F -e "$token" -e decoy-value "$work/w6.log" "$work/w6.out" "$work/w6.summary" \
       || grep -r -q -F -e "$token" "$wrt" \
       || [[ -n "$(find "$wrt" -mindepth 1 -maxdepth 1 -name 'vercel-deploy.*' ! -name 'vercel-deploy-*' -print -quit)" ]]; then
    bad "the deploy step: the token is in the output or on disk afterwards"; show w6
  else
    echo "ok   the workflow's deploy step runs the installed CLI from the clean environment with the token, and leaves none"
  fi
  wdeploy w7 VERCEL_TOKEN=
  if [[ "$rc" != 1 ]] || ! grep -q "vercel_token is not set" "$work/w7.log" || grep -q '^vercel \[deploy\]' "$work/calls"; then
    bad "the deploy step with no token: exit $rc; expected 1 and no vercel deploy"; show w7
  else
    echo "ok   the workflow's deploy step with no token fails before vercel deploy"
  fi
  wdeploy w8 LIB_HASH=1111111111111111111111111111111111111111111111111111111111111111
  if [[ "$rc" != 1 || -s "$work/calls" ]] || ! grep -q "changed since it was verified" "$work/w8.log"; then
    bad "the deploy step with another library hash: exit $rc; expected 1 and no CLI"; show w8
  else
    echo "ok   the workflow's deploy step runs nothing from a library copy that changed"
  fi
  ( cd "$ws" && env -i PATH=/usr/bin:/bin HOME="$work/home" LIB_0="$lib" LIB_1="" /bin/sh -e "$work/release.sh" ) \
    > "$work/rel.log" 2>&1 || { bad "the release step failed"; show rel; }
  if [[ -e "$lib" ]]; then bad "the release step left the library copy"; fi
fi

if [[ "$fail" != 0 ]]; then exit 1; fi
echo "ok: vercel-deploy verdicts: the wiring, the pinned install, the build, the payload, the refusals and a deploy with a stand-in CLI"
