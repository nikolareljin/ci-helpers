#!/usr/bin/env bash
# SCRIPT: ssh_deploy_verdicts.sh
# DESCRIPTION: ssh-deploy.yml and scripts/ssh_deploy.sh, as the workflow
#              runs them.
#              The wiring: two jobs, `contents: read` each, the four
#              secrets optional and read by one step that dry_run skips,
#              no expression in a run script, no way to switch host key
#              checking off.
#              stage: sync_excludes are left out, the execute bit and a
#              relative symlink survive the tarball and
#              scripts/safe_untar.py, and a source outside the checkout, an
#              absolute or `..` symlink, a fifo and an empty tree are
#              refused.
#              tools: rsync and openssh-client from apt-get, non-interactive,
#              only when one is missing; without apt-get, a named failure.
#              plan: the remote paths a deploy refuses, with no ssh and no
#              rsync started.
#              deploy with a stand-in ssh and rsync: an empty
#              ssh_known_hosts, a missing secret, a host that is an option,
#              and a key OpenSSH cannot read are refused before any
#              connection; ssh is started with StrictHostKeyChecking=yes
#              against the private known_hosts file only, the key is a 0600
#              file and not in ssh's arguments or environment, and nothing
#              is left in RUNNER_TEMP.
#              deploy against a local sshd on 127.0.0.1 that accepts one
#              key: the files, modes and links arrive, a second run sends
#              nothing, sync_delete removes what sync_excludes does not
#              keep, post_deploy_command runs in remote_path and stops at
#              its first failing line, and a host key that is not the
#              pinned one, or an account that does not accept the key,
#              sends nothing.
#              The workflow's own steps, as written, through the isolate
#              step's copy of the library and the clean environment.
#              No real host is contacted.
# USAGE: [SSH_DEPLOY_REQUIRE_SSHD=1] bash tests/ssh_deploy_verdicts.sh
# NEEDS: python3 with PyYAML, rsync, tar, ssh-keygen. sshd (/usr/sbin/sshd)
#        and ssh for the cases against a server, and /usr/bin/ssh and
#        /usr/bin/rsync for the workflow steps: without them those cases
#        are skipped, or fail when SSH_DEPLOY_REQUIRE_SSHD=1.
# ----------------------------------------------------
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
script="$root/scripts/ssh_deploy.sh"
fixture="$root/tests/fixtures/ssh-deploy"
work="$(mktemp -d)"
work="$(cd "$work" && pwd -P)"
server_pid=""
cleanup() {
  if [[ -n "$server_pid" ]]; then kill "$server_pid" 2>/dev/null || true; fi
  chmod -R u+w "$work" 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT
fail=0
bad() { echo "FAIL $*"; fail=1; }
show() { sed 's/^/     | /' "$work/$1.log"; }
out() { sed -n "s/^$2=//p" "$work/$1.out" | tail -n 1; }

for tool in python3 rsync tar ssh-keygen; do
  command -v "$tool" >/dev/null 2>&1 || { echo "FAIL premise: $tool is not installed" >&2; exit 1; }
done

# ---------------------------------------------------------------- the wiring
# The run scripts and the env keys of the steps, once. An expression in a
# run script would run unrendered here.
python3 - "$root" "$work" <<'PY' || { echo "FAIL ssh-deploy.yml is not wired as this test expects" >&2; exit 1; }
import re, sys, yaml
root, work = sys.argv[1:]
path = f"{root}/.github/workflows/ssh-deploy.yml"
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

# Inputs and secrets.
if ins["remote_path"].get("required") is not True:
    errs.append("remote_path must be required")
for name, default in (("dry_run", False), ("sync_delete", False)):
    if ins[name] != {"type": "boolean", "default": default}:
        errs.append(f"{name} must be a boolean defaulting to {str(default).lower()}")
for name, default in (("build_command", ""), ("source_dir", "."), ("sync_excludes", ".git,node_modules"),
                      ("post_deploy_command", ""), ("post_deploy_shell", "sh"), ("environment", "")):
    if ins[name] != {"type": "string", "default": default}:
        errs.append(f"{name} must be a string defaulting to '{default}'")
if ins["ssh_port"] != {"type": "number", "default": 22}:
    errs.append("ssh_port must be a number defaulting to 22")
if sorted(secrets) != ["ssh_host", "ssh_key", "ssh_known_hosts", "ssh_user"]:
    errs.append("the secrets are ssh_host, ssh_user, ssh_key and ssh_known_hosts, nothing else")
for name, spec in secrets.items():
    if spec.get("required") is not False:
        errs.append(f"{name} must be optional: a dry run needs none")
body = text[text.index("\nconcurrency:"):]
for name in ins:
    if not re.search(rf"inputs\.{name}\b", body):
        errs.append(f"input {name} is declared and never read")
code = re.sub(r"(?m)^\s*#.*$", "", body)
if "inherit" in code:
    errs.append("a job says inherit: the secrets are passed by name")

# Host key checking cannot be switched off, here or in the script, and no
# host key is fetched at run time.
src = open(f"{root}/scripts/ssh_deploy.sh").read()
src_code = re.sub(r"(?m)^\s*#.*$", "", src)
for label, t in (("ssh-deploy.yml", code), ("ssh_deploy.sh", src_code)):
    for m in re.finditer(r"StrictHostKeyChecking[= ]+(\S+)", t):
        if m.group(1).strip("'\"") != "yes":
            errs.append(f"{label} sets StrictHostKeyChecking to {m.group(1)}")
    if re.search(r"(?m)(^|[;&|(]|\$\()\s*ssh-keyscan\b", t):
        errs.append(f"{label} runs ssh-keyscan: the host key is pinned, never fetched")
    if "accept-new" in t:
        errs.append(f"{label} names accept-new")
for want in ("-o StrictHostKeyChecking=yes", "-o UserKnownHostsFile=./known_hosts",
             "-o GlobalKnownHostsFile=/dev/null", "-F /dev/null", "-o BatchMode=yes"):
    if want not in src_code:
        errs.append(f"ssh_deploy.sh does not pass {want}")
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
    errs.append(f"ssh_deploy.sh does not unset its own {sorted(own - unset)} before its first assignment: "
                "a caller's export of that name would reach every child")
if unset - own:
    errs.append(f"ssh_deploy.sh unsets {sorted(unset - own)}, which it never assigns")
open(f"{work}/own-names", "w").write("".join(f"{name}\n" for name in sorted(own)))
for name in ins:
    if re.search(r"ssh_(opt|arg|flag|config)|strict|host_key_check", name):
        errs.append(f"input {name} looks like a way to change how ssh checks the host")

# build: the caller's code, no secret.
if "secrets." in str(build):
    errs.append("the build job names a secret")
pack = step(build, "Pack and list the payload")
build_step = step(build, "Build")
if build_step.get("if") != "${{ inputs.build_command != '' }}" or build_step["env"] != {"BUILD_COMMAND": "${{ inputs.build_command }}"}:
    errs.append("the Build step takes build_command from its env, only when it is set")
if build["outputs"] != {"artifact": "${{ steps.stage.outputs.artifact }}", "manifest": "${{ steps.stage.outputs.manifest }}"}:
    errs.append("build must hand over the artifact name and the manifest")

# deploy: no checkout of the caller, the secrets in one step.
names = [s.get("name") for s in deploy["steps"]]
want = ["Check out ci-helpers scripts", "Isolate ci-helpers scripts", "Download the payload",
        "Check the payload and the settings", "Install rsync and OpenSSH when missing", "Deploy over SSH",
        "Release ci-helpers library copy"]
if names != want:
    errs.append(f"deploy steps are {names}")
for s in deploy["steps"]:
    if "checkout" in str(s.get("uses", "")) and s["with"].get("repository") != "${{ job.workflow_repository }}":
        errs.append("the deploy job checks out something other than the library")
isolate = step(deploy, "Isolate ci-helpers scripts")
plan = step(deploy, "Check the payload and the settings")
ssh = step(deploy, "Deploy over SSH")
tools = step(deploy, "Install rsync and OpenSSH when missing")
if tools.get("if") != "${{ !inputs.dry_run }}" or any(k.startswith("SSH_") for k in tools["env"]):
    errs.append("the install step is skipped by dry_run and reads no secret")
if not tools["run"].rstrip().endswith('. "$run_lib/scripts/lib_path.sh" secret\n/bin/bash "$run_lib/scripts/ssh_deploy.sh" tools\nCI_HELPERS_RUN\n)"'):
    errs.append("the install step must run ssh_deploy.sh tools with the SSH step's PATH (lib_path.sh secret)")
release = step(deploy, "Release ci-helpers library copy")
for s in (pack, build_step, isolate, plan, tools, ssh, release):
    if "${{" in s["run"]:
        errs.append(f"{s['name']}: an expression is spliced into the run script")
for s in deploy["steps"]:
    if s is not ssh and "secrets." in str(s):
        errs.append(f"deploy step {s.get('name')} names a secret")
if ssh.get("if") != "${{ !inputs.dry_run }}" or ssh.get("id") != "ssh" or plan.get("id") != "plan":
    errs.append("the SSH step is id ssh and skipped by dry_run; the check step is id plan")
if "if" in plan:
    errs.append("the check step runs in every run, a dry run included")
if deploy.get("environment") != "${{ !inputs.dry_run && inputs.environment || '' }}":
    errs.append("the deploy job takes the environment input, except in a dry run")
env = ssh["env"]
for key, value in (("SSH_HOST", "${{ secrets.ssh_host }}"), ("SSH_USER", "${{ secrets.ssh_user }}"),
                   ("SSH_KEY", "${{ secrets.ssh_key }}"), ("SSH_KNOWN_HOSTS", "${{ secrets.ssh_known_hosts }}"),
                   ("REMOTE_PATH", "${{ inputs.remote_path }}"), ("SYNC_DELETE", "${{ inputs.sync_delete }}"),
                   ("SYNC_EXCLUDES", "${{ inputs.sync_excludes }}"), ("SSH_PORT", "${{ inputs.ssh_port }}"),
                   ("POST_DEPLOY_COMMAND", "${{ inputs.post_deploy_command }}"),
                   ("POST_DEPLOY_SHELL", "${{ inputs.post_deploy_shell }}"),
                   ("PAYLOAD_DIR", "${{ runner.temp }}/ssh-deploy-payload/payload")):
    if env.get(key) != value:
        errs.append(f"the SSH step must set {key} to {value}")
    if not key.startswith("SSH_") or key == "SSH_PORT":
        if key != "PAYLOAD_DIR" and plan["env"].get(key) != value:
            errs.append(f"the check step must read the same {key} as the SSH step")
keep = re.search(r"ci-helpers-env '([A-Za-z0-9_ ]+)' \\\n", ssh["run"])
if not keep:
    errs.append("the SSH step does not start through the keep list")
else:
    kept = keep.group(1).split()
    mine = [k for k, v in env.items() if v != ""]
    for k in mine:
        if k not in kept:
            errs.append(f"{k} is in the SSH step's env and not in its keep list: the script would not see it")
    for k in kept:
        if k not in mine and k not in ("HOME", "STEP_PATH", "GITHUB_OUTPUT", "GITHUB_STEP_SUMMARY",
                                       "GITHUB_ACTIONS", "RUNNER_TEMP", "CI"):
            errs.append(f"{k} is kept for the SSH step and nothing sets it")
if '. "$run_lib/scripts/lib_path.sh" secret\n' not in ssh["run"]:
    errs.append("the SSH step holds a secret: its PATH must be lib_path.sh secret")
if not ssh["run"].rstrip().endswith('/bin/bash "$run_lib/scripts/ssh_deploy.sh" deploy\nCI_HELPERS_RUN\n)"'):
    errs.append("the SSH step must end by running ssh_deploy.sh deploy from the checked copy")
for k in plan["env"]:
    if plan["env"][k] != "" and k not in ("LIB", "LIB_HASH") and f'{k}="${k}"' not in plan["run"]:
        errs.append(f"{k} is in the check step's env and not passed into its clean environment")
for k in pack["env"]:
    if pack["env"][k] != "" and k not in ("LIB", "LIB_HASH") and f'{k}="${k}"' not in pack["run"]:
        errs.append(f"{k} is in the pack step's env and not passed into its clean environment")

# Concurrency: one deploy per target, never cancelled.
conc = d.get("concurrency") or {}
if conc.get("cancel-in-progress") != "${{ inputs.dry_run }}":
    errs.append("only a dry run may be cancelled")
if "inputs.concurrency_key || inputs.remote_path" not in str(conc.get("group")) or "inputs.dry_run && github.ref || 'deploy'" not in str(conc.get("group")):
    errs.append("deploys to one remote_path share a group; dry runs key on the ref")
outs = call["outputs"]
for name, value in (("deployed", "${{ jobs.deploy.outputs.deployed || 'false' }}"), ("files", "${{ jobs.deploy.outputs.files }}")):
    if outs.get(name, {}).get("value") != value:
        errs.append(f"output {name} must be {value}")
if deploy["outputs"] != {"deployed": "${{ steps.ssh.outputs.deployed }}", "files": "${{ steps.plan.outputs.files }}"}:
    errs.append("the deploy job reports deployed from the SSH step and files from the check step")

for key, s in (("pack", pack), ("isolate", isolate), ("plan", plan), ("ssh", ssh), ("release", release)):
    open(f"{work}/{key}.sh", "w").write(s["run"])
    open(f"{work}/{key}.env", "w").write("".join(f"{k}\n" for k, v in s["env"].items() if v == ""))
for e in errs:
    print(f"FAIL {e}")
sys.exit(1 if errs else 0)
PY
echo "ok   ssh-deploy.yml: two jobs with contents: read, the secrets in one step that dry_run skips, host key checking fixed at yes"

# ------------------------------------------------------------------ the tools
rt="$work/rt"; mkdir -p "$rt" "$work/home" "$work/stub"
real_path="$PATH"
# Stand-ins that record how they were started and do nothing.
cat > "$work/stub/ssh" <<'EOF'
#!/bin/sh
{ printf 'ssh'; for a in "$@"; do printf ' [%s]' "$a"; done; printf '\n'; } >> "$CALLS"
/usr/bin/env > "$CALLS.env"
{ /usr/bin/stat -c '%a' . 2>/dev/null || /usr/bin/stat -f '%Lp' .; } > "$CALLS.dirmode"
{ /usr/bin/stat -c '%a' ./key 2>/dev/null || /usr/bin/stat -f '%Lp' ./key; } > "$CALLS.keymode"
/bin/cat ./known_hosts > "$CALLS.known"
exit 0
EOF
cat > "$work/stub/rsync" <<'EOF'
#!/bin/sh
{ printf 'rsync'; for a in "$@"; do printf ' [%s]' "$a"; done; printf '\n'; } >> "$CALLS"
/usr/bin/env > "$CALLS.rsync-env"
exit 0
EOF
chmod +x "$work/stub/ssh" "$work/stub/rsync"

# run <case> <mode> [NAME=value ...]: the script with nothing of this
# shell's environment. PATH_FOR picks the tools, RUN_CWD the directory.
# stdin holds a line: nothing on the host may read it.
PATH_FOR="$real_path"
RUN_CWD="$work"
echo "the runner's stdin" > "$work/stdin"
run() {
  local c="$1" mode="$2"; shift 2
  : > "$work/$c.out"; : > "$work/$c.summary"; : > "$work/$c.calls"
  rc=0
  ( cd "$RUN_CWD" && env -i PATH="$PATH_FOR" HOME="$work/home" RUNNER_TEMP="$rt" CALLS="$work/$c.calls" \
      GITHUB_OUTPUT="$work/$c.out" GITHUB_STEP_SUMMARY="$work/$c.summary" "$@" \
      /bin/bash "$script" "$mode" ) < "$work/stdin" > "$work/$c.log" 2>&1 || rc=$?
}
refused() {  # refused <case> <label> <message>
  if [[ "$rc" != 1 ]] || ! grep -q -F -- "$3" "$work/$1.log"; then
    bad "$2: exit $rc; expected 1 and '$3'"; show "$1"
  elif [[ -s "$work/$1.calls" ]]; then
    bad "$2: refused, but ssh or rsync was started first"
  elif [[ -n "$(find "$rt" -mindepth 1 -maxdepth 1 -name 'ssh-deploy.*' -print -quit)" ]]; then
    bad "$2: refused, and a key directory is left in RUNNER_TEMP"
  else
    echo "ok   refused: $2"
  fi
}

# --------------------------------------------------------------------- stage
src="$work/checkout"; mkdir -p "$src"
cp -R "$fixture/site" "$src/site"
mkdir -p "$src/site/node_modules/dep" "$src/site/.git"
echo x > "$src/site/node_modules/dep/index.js"; echo x > "$src/site/.git/HEAD"
echo 'a b' > "$src/site/name with space.txt"
# What a library checkout leaves at the root of a caller's tree.
mkdir -p "$src/site/.ci-helpers-publication/.github"; echo x > "$src/site/.ci-helpers-publication/.github/f"
# stage <case> <source dir> <excludes>: into a fresh $work/pack each time.
stage() {
  rm -rf "$work/pack"; mkdir "$work/pack"
  RUN_CWD="$src" run "$1" stage SOURCE_DIR="$2" SOURCE_ROOT="$src" OUT_DIR="$work/pack" SYNC_EXCLUDES="$3"
}
unpack() {  # the deploy job's side: $work/pack into a fresh $work/in
  rm -rf "$work/in"; mkdir "$work/in"
  /usr/bin/env python3 -I "$root/scripts/safe_untar.py" "$work/pack/payload.tar.gz" "$work/in" payload > /dev/null
}
listing() { (cd "$1" && find . -mindepth 1 | LC_ALL=C sort | tr '\n' ' '); }

stage s1 site ".git, node_modules ,drafts"
want="./bin ./bin/run.sh ./index.html ./latest ./name with space.txt "
if [[ "$rc" != 0 || "$(out s1 files)" != 3 ]]; then
  bad "stage of the fixture: exit $rc, files '$(out s1 files)'; expected 0 and 3"; show s1
elif ! unpack || [[ "$(listing "$work/in/payload")" != "$want" ]]; then
  bad "the payload holds '$(listing "$work/in/payload" 2>/dev/null)'; expected '$want'"
elif [[ ! -x "$work/in/payload/bin/run.sh" || -x "$work/in/payload/index.html" ]]; then
  bad "the execute bit did not survive the payload as it was"
elif [[ ! -L "$work/in/payload/latest" || "$(readlink "$work/in/payload/latest")" != index.html ]]; then
  bad "the relative symlink did not survive the payload"
elif [[ -n "$(find "$work/pack" -mindepth 1 ! -name payload.tar.gz -print -quit)" ]]; then
  bad "stage left something besides payload.tar.gz in OUT_DIR"
else
  echo "ok   stage: sync_excludes and the library's checkout are left out; the execute bit, a relative symlink and a name with a space survive"
fi
# The fixture's payload, kept for the cases below.
mv "$work/in" "$work/fixture.in"
payload="$work/fixture.in/payload"
stage s2 site ""
if [[ "$rc" != 0 || "$(out s2 files)" != 6 ]]; then
  bad "stage with no excludes: exit $rc, files '$(out s2 files)'; expected 0 and 6"; show s2
else
  echo "ok   stage with no excludes packs every file"
fi

stage_refused() {  # <case> <label> <message>
  if [[ "$rc" != 1 ]] || ! grep -q -F -- "$3" "$work/$1.log"; then
    bad "$2: exit $rc; expected 1 and '$3'"; show "$1"
  elif [[ -n "$(find "$work/pack" -mindepth 1 -print -quit)" ]]; then
    bad "$2: refused, and something is left in OUT_DIR"
  else
    echo "ok   refused: $2"
  fi
}
mkdir "$work/outside"; echo secret > "$work/outside/file"
stage s3 ../outside ""
stage_refused s3 "a source_dir outside the checkout" "source_dir resolves outside the checkout"
ln -s "$work/outside" "$src/escape"
stage s4 escape ""
stage_refused s4 "a source_dir that is a symlink out of the checkout" "source_dir resolves outside the checkout"
rm "$src/escape"
stage s5 missing ""
stage_refused s5 "a source_dir that does not exist" "source_dir is not a directory"
mkdir -p "$src/abs"; echo x > "$src/abs/f"; ln -s /etc/passwd "$src/abs/passwd"
stage s6 abs ""
stage_refused s6 "an absolute symlink" "the symlink 'passwd' is absolute or holds '..'"
mkdir -p "$src/up/d"; echo x > "$src/up/f"; ln -s ../../outside/file "$src/up/d/out"
stage s7 up ""
stage_refused s7 "a symlink with .." "the symlink 'd/out' is absolute or holds '..'"
stage s7b up "d"
if [[ "$rc" != 0 || "$(out s7b files)" != 1 ]]; then
  bad "the same tree with the link excluded: exit $rc; expected 0"; show s7b
else
  echo "ok   a refused symlink can be left out with sync_excludes"
fi
mkdir -p "$src/pipe"; echo x > "$src/pipe/f"; mkfifo "$src/pipe/fifo"
stage s8 pipe ""
stage_refused s8 "a fifo" "'fifo' is a device, fifo or socket"
mkdir -p "$src/empty/only"; echo x > "$src/empty/only/f"
stage s9 empty "only"
stage_refused s9 "a tree with no file after the excludes" "holds no file after sync_excludes"
stage s10 site $'a\nb'
stage_refused s10 "excludes with a line break" "sync_excludes holds a control character"
mkdir -p "$src/ctl"; echo x > "$src/ctl/f"; echo x > "$src/ctl/"$'two\nlines'
stage s11 ctl ""
stage_refused s11 "a file name with a line break" "holds a control character or a backslash"
mkdir -p "$src/bs"; echo x > "$src/bs/f"; echo x > "$src/bs/"'back\slash'
stage s12 bs ""
stage_refused s12 "a file name with a backslash" "holds a control character or a backslash ('back\slash')"

# ---------------------------------------------------------------------- plan
PATH_FOR="$work/stub:$real_path"
plan() { run "$1" plan PAYLOAD_DIR="$payload" REMOTE_PATH="$2" "${@:3}"; }
n=0
for p in /srv/app /var/www/html /var/www/example.org/ /home/deploy/app /opt/my-service/releases /usr/share/nginx/html "/srv/my app"; do
  n=$((n + 1)); plan "p$n" "$p"
  if [[ "$rc" != 0 || "$(out "p$n" deployed)" != false || "$(out "p$n" files)" != 3 || -s "$work/p$n.calls" ]]; then
    bad "plan for remote_path '$p': exit $rc, deployed '$(out "p$n" deployed)', files '$(out "p$n" files)'; expected 0, false, 3 and no ssh"; show "p$n"
  fi
done
[[ "$fail" != 0 ]] || echo "ok   plan accepts $n ordinary remote paths, reports files and deployed=false, and starts neither ssh nor rsync"
if ! grep -q -F "remote_path: /var/www/example.org" "$work/p3.log" || grep -q -F "example.org/" "$work/p3.log"; then
  bad "plan does not drop the trailing slash of remote_path"; show p3
fi
if ! grep -q -F "Checked. This step sent nothing." "$work/p1.summary"; then bad "plan writes no summary"; fi

while IFS='|' read -r p msg; do
  n=$((n + 1)); plan "p$n" "$p"
  refused "p$n" "remote_path '$p'" "$msg"
done <<'EOF'
|remote_path is empty
/|remote_path is /
//|remote_path is /
/srv|is a top-level directory
/home/|is a top-level directory
/root|is a top-level directory
srv/app|must be an absolute path
~/app|must be an absolute path
./app|must be an absolute path
-oProxyCommand=x|must be an absolute path
/srv/app/../../etc|holds an empty, . or .. segment
/srv/./app|holds an empty, . or .. segment
/srv//app|holds an empty, . or .. segment
/home/deploy|is a home directory
/Users/deploy/|is a home directory
/home/deploy/.ssh|is an SSH configuration directory
/srv/app/.ssh/keys|is an SSH configuration directory
/etc/ssh|is an SSH configuration directory
/proc/1|is under a system directory
/boot/efi|is under a system directory
/usr/local|is a shared system directory
/var/lib|is a shared system directory
/usr/bin|is a shared system directory
EOF
n=$((n + 1)); plan "p$n" $'/srv/app\n/etc'
refused "p$n" "a remote_path with a line break" "holds a line break or another control character"
n=$((n + 1)); plan "p$n" /srv/app SSH_PORT=0
refused "p$n" "ssh_port 0" "ssh_port must be a number from 1 to 65535"
n=$((n + 1)); plan "p$n" /srv/app SSH_PORT=70000
refused "p$n" "ssh_port 70000" "ssh_port must be a number from 1 to 65535"
n=$((n + 1)); plan "p$n" /srv/app SSH_PORT="22 -oStrictHostKeyChecking=no"
refused "p$n" "an ssh_port that carries an option" "ssh_port must be a number from 1 to 65535"
n=$((n + 1)); plan "p$n" /srv/app SYNC_DELETE=yes
refused "p$n" "sync_delete that is not true or false" "sync_delete must be true or false"
n=$((n + 1)); plan "p$n" /srv/app POST_DEPLOY_SHELL="sh -c id;"
refused "p$n" "a post_deploy_shell that is not sh or bash" "post_deploy_shell must be sh or bash"
mkdir -p "$work/nofile/payload/dir"
n=$((n + 1)); run "p$n" plan PAYLOAD_DIR="$work/nofile/payload" REMOTE_PATH=/srv/app
refused "p$n" "a payload with no file" "the payload holds no file"

# ------------------------------------------- deploy, before any connection
ssh-keygen -q -t ed25519 -N '' -C deploy -f "$work/user_key"
ssh-keygen -q -t ed25519 -N '' -C host -f "$work/host_key"
ssh-keygen -q -t ed25519 -N '' -C other-host -f "$work/other_host_key"
ssh-keygen -q -t ed25519 -N 'passphrase' -C locked -f "$work/locked_key"
key="$(cat "$work/user_key")"
known_stub="deploy.example.org $(cut -d' ' -f1,2 "$work/host_key.pub")"
# The script's own variable names, exported by the caller: deploy gets
# every one, and none may reach ssh or rsync. `_` is the shell's own.
own_env=()
while IFS= read -r own_name; do own_env+=("$own_name=caller-$own_name"); done < "$work/own-names"
[[ ${#own_env[@]} -ge 20 ]] || { echo "FAIL premise: ssh_deploy.sh has ${#own_env[@]} variables of its own; expected 20 or more" >&2; exit 1; }
# own_reached < <env record>: the lower-case names in it. An empty record
# is reported too, and the callers report a missing one: neither shows
# that nothing reached the tool.
own_reached() {
  local line seen=0
  while IFS= read -r line; do
    seen=1
    line="${line%%=*}"
    if [[ "$line" != _ && "$line" =~ ^[a-z_][a-z0-9_]*$ ]]; then printf '%s ' "$line"; fi
  done
  [[ "$seen" == 1 ]] || printf '(an empty record) '
}
# deploy <case> [NAME=value ...]: every secret set, then the overrides.
deploy() {
  local c="$1"; shift
  run "$c" deploy PAYLOAD_DIR="$payload" REMOTE_PATH="${REMOTE:-/srv/app}" SSH_HOST="${HOST:-deploy.example.org}" \
    SSH_USER="${LOGIN:-deploy}" SSH_KEY="$key" SSH_KNOWN_HOSTS="${KNOWN:-$known_stub}" "${own_env[@]}" "$@"
}
deploy k1 SSH_KNOWN_HOSTS=
refused k1 "an empty ssh_known_hosts" "ssh_known_hosts is empty"
deploy k2 SSH_KNOWN_HOSTS=$' \n\t\n'
refused k2 "an ssh_known_hosts of white space" "ssh_known_hosts is empty"
deploy k3 SSH_KNOWN_HOSTS="# only a comment"
refused k3 "an ssh_known_hosts with no key line" "ssh_known_hosts holds no host key line"
deploy k4 SSH_KNOWN_HOSTS="StrictHostKeyChecking no"
refused k4 "an ssh_known_hosts that is an ssh option" "ssh_known_hosts holds no host key line"
deploy k5 SSH_KEY=
refused k5 "no ssh_key" "ssh_host, ssh_user and ssh_key are not all set"
deploy k6 SSH_HOST=
refused k6 "no ssh_host" "ssh_host, ssh_user and ssh_key are not all set"
deploy k7 SSH_USER=
refused k7 "no ssh_user" "ssh_host, ssh_user and ssh_key are not all set"
deploy k8 SSH_HOST="-oProxyCommand=touch $work/pwned"
refused k8 "an ssh_host that is an ssh option" "ssh_host is not a host name or an IP address"
deploy k9 SSH_HOST="root@deploy.example.org"
refused k9 "an ssh_host with user@" "ssh_host is not a host name or an IP address"
deploy k10 SSH_HOST="deploy.example.org:2222"
refused k10 "an ssh_host with a port" "ssh_host is not a host name or an IP address"
deploy k11 SSH_USER="-oProxyCommand=x"
refused k11 "an ssh_user that is an ssh option" "ssh_user is not an account name"
deploy k12 SSH_USER="deploy user"
refused k12 "an ssh_user with a space" "ssh_user is not an account name"
deploy k13 SSH_KEY="not a key"
refused k13 "an ssh_key that is not a key" "ssh_key is not a private key OpenSSH can read without a passphrase"
deploy k14 SSH_KEY="$(cat "$work/locked_key")"
refused k14 "an ssh_key with a passphrase" "ssh_key is not a private key OpenSSH can read without a passphrase"
deploy k15 REMOTE_PATH=/
refused k15 "deploy to /" "remote_path is /"
[[ ! -e "$work/pwned" ]] || bad "an ssh_host that is an option was run"
for c in k1 k5 k13; do
  if grep -q -F -e "deploy.example.org" -e "$(sed -n 2p "$work/user_key")" "$work/$c.log"; then
    bad "a refusal prints the host or the key"; show "$c"
  fi
done

# ------------------------------------------------ tools: install when missing
# A bin with the basics and stand-ins for apt-get and sudo; apt-get install
# drops stand-in ssh, ssh-keygen and rsync into it.
tb="$work/toolbin"; mkdir -p "$tb"
for t in bash env uname id; do ln -s "$(command -v "$t")" "$tb/$t"; done
cat > "$tb/apt-get" <<EOF
#!$tb/bash
echo "apt-get \$* uid=\$(id -u) frontend=\$DEBIAN_FRONTEND" >> "\$CALLS"
if [[ "\$1" == install ]]; then for t in ssh ssh-keygen rsync; do printf '#!/bin/sh\n' > "$tb/\$t"; /bin/chmod +x "$tb/\$t"; done; fi
EOF
# shellcheck disable=SC2016  # the stand-in expands it
printf '#!%s\necho "sudo $*" >> "$CALLS"\n[ "$1" = -n ] && shift\nexec "$@"\n' "$tb/bash" > "$tb/sudo"
chmod +x "$tb/apt-get" "$tb/sudo"
tools_case() {  # tools_case <case>: the tools mode with only $tb on PATH
  : > "$work/$1.calls"; rc=0
  env -i PATH="$tb" CALLS="$work/$1.calls" "$tb/bash" "$script" tools > "$work/$1.log" 2>&1 || rc=$?
}
tools_case t1
if [[ "$rc" != 0 || ! -x "$tb/rsync" || ! -x "$tb/ssh" ]] \
   || ! grep -q "apt-get update -q uid=.* frontend=noninteractive" "$work/t1.calls" \
   || ! grep -q "apt-get install -y -q --no-install-recommends rsync openssh-client uid=.* frontend=noninteractive" "$work/t1.calls"; then
  bad "tools with ssh and rsync missing and apt-get present: exit $rc; expected a non-interactive install"; show t1; cat "$work/t1.calls"
elif [[ "$(id -u)" != 0 ]] && ! grep -q "^sudo -n env DEBIAN_FRONTEND=noninteractive apt-get install" "$work/t1.calls"; then
  bad "tools must run apt-get through sudo -n when not root: $(cat "$work/t1.calls")"
else
  echo "ok   tools installs rsync and openssh-client with apt-get, non-interactive, when they are missing"
fi
tools_case t2
if [[ "$rc" != 0 || -s "$work/t2.calls" ]]; then
  bad "tools with every tool present must install nothing: exit $rc, $(cat "$work/t2.calls")"; show t2
else
  echo "ok   tools runs no apt-get when ssh, ssh-keygen and rsync are installed"
fi
rm -f "$tb/rsync" "$tb/apt-get"
tools_case t3
if [[ "$rc" != 1 ]] || ! grep -q "rsync not on PATH and no apt-get" "$work/t3.log"; then
  bad "tools with rsync missing and no apt-get: exit $rc; expected 1 naming rsync"; show t3
else
  echo "ok   tools without apt-get fails and names the missing tool"
fi

# ----------------------------------- deploy, as ssh and rsync are started
deploy a1 SSH_PORT=2222 SYNC_DELETE=true SYNC_EXCLUDES=".env, storage" POST_DEPLOY_COMMAND="echo done" \
  SSH_KEY="$(printf '%s\r\n' "$(sed 's/$/\r/' "$work/user_key")")" SSH_HOST=$'deploy.example.org\n'
calls="$work/a1.calls"
if [[ "$rc" != 0 || "$(out a1 deployed)" != true || "$(out a1 files)" != 3 ]]; then
  bad "deploy with stand-in tools: exit $rc, deployed '$(out a1 deployed)'"; show a1
else
  mkdir_call="$(sed -n 1p "$calls")"; rsync_call="$(sed -n 2p "$calls")"; post_call="$(sed -n 3p "$calls")"
  for want in "[-F] [/dev/null]" "[-i] [./key]" "[-p] [2222]" "[StrictHostKeyChecking=yes]" \
              "[UserKnownHostsFile=./known_hosts]" "[GlobalKnownHostsFile=/dev/null]" "[BatchMode=yes]" \
              "[IdentitiesOnly=yes]" "[IdentityAgent=none]" "[ForwardAgent=no]" "[--] [deploy@deploy.example.org]"; do
    [[ "$mkdir_call" == *"$want"* && "$post_call" == *"$want"* ]] || bad "ssh is started without $want: $mkdir_call"
  done
  [[ "$mkdir_call" == *"[sh -c '"*"mkdir -p -- \"\$1\""*"' sh '/srv/app']" ]] || bad "the first connection must create remote_path: $mkdir_call"
  [[ "$post_call" == *"[cd -- '/srv/app' && exec sh -ec 'echo done']" ]] || bad "the post command: $post_call"
  for want in "[--delete]" "[--exclude=.env]" "[--exclude=storage]" "[--protect-args]" "[--checksum]" "[--executability]" \
              "StrictHostKeyChecking=yes" "UserKnownHostsFile=./known_hosts" "[--] [$payload/] [deploy@deploy.example.org:/srv/app/]"; do
    [[ "$rsync_call" == *"$want"* ]] || bad "rsync is started without $want: $rsync_call"
  done
  [[ "$(wc -l < "$calls" | tr -d ' ')" == 3 ]] || bad "expected three commands (mkdir, rsync, post); got: $(cat "$calls")"
  if grep -q -F -e "$(sed -n 2p "$work/user_key")" "$calls" "$calls.env" "$work/a1.log" "$work/a1.out" "$work/a1.summary"; then
    bad "the key is in ssh's arguments or environment, or in the output"
  fi
  if grep -q "^SSH_KEY=" "$calls.env"; then bad "SSH_KEY is in the environment ssh was started with"; fi
  reached="$(own_reached < "$calls.env" || echo '(no record) ')"
  [[ -z "$reached" ]] || bad "the caller's export of the script's own ${reached}reached ssh"
  reached="$(own_reached < "$calls.rsync-env" || echo '(no record) ')"
  [[ -z "$reached" ]] || bad "the caller's export of the script's own ${reached}reached rsync"
  [[ "$(cat "$calls.keymode")" == 600 && "$(cat "$calls.dirmode")" == 700 ]] \
    || bad "the key file is $(cat "$calls.keymode") in a $(cat "$calls.dirmode") directory; expected 600 in 700"
  [[ "$(cat "$calls.known")" == "$known_stub" ]] || bad "the known_hosts file ssh read is not ssh_known_hosts"
  [[ -z "$(find "$rt" -mindepth 1 -print -quit)" ]] || bad "the key directory is left in RUNNER_TEMP after the deploy"
  [[ "$fail" != 0 ]] || echo "ok   deploy starts ssh with StrictHostKeyChecking=yes on the pinned file only, the key a 0600 file that is gone afterwards"
fi
deploy a2
if [[ "$rc" != 0 ]] || grep -q -F -- "[--delete]" "$work/a2.calls" || [[ "$(wc -l < "$work/a2.calls" | tr -d ' ')" != 2 ]]; then
  bad "the defaults must not delete and must run no post command"; cat "$work/a2.calls"
else
  echo "ok   by default nothing is deleted on the host and no command is run there"
fi
deploy a3 SSH_HOST="2001:db8::10"
if [[ "$rc" != 0 ]] || ! grep -q -F "[deploy@[2001:db8::10]:/srv/app/]" "$work/a3.calls"; then
  bad "an IPv6 host must be bracketed for rsync"; cat "$work/a3.calls"
else
  echo "ok   an IPv6 ssh_host is bracketed for rsync"
fi
# A failing ssh: exit 255 is the connection, anything else the command.
# shellcheck disable=SC2016  # the stand-in expands it
printf '#!/bin/sh\necho x >> "$CALLS"\nexit 255\n' > "$work/stub/ssh"
deploy a4
if [[ "$rc" != 1 || "$(out a4 deployed)" == true ]] || ! grep -q "cannot open the SSH connection" "$work/a4.log" \
   || grep -q rsync "$work/a4.calls" || [[ -n "$(find "$rt" -mindepth 1 -print -quit)" ]]; then
  bad "a failed connection: exit $rc; expected 1, no rsync and no key left"; show a4
else
  echo "ok   a connection that fails stops the deploy before rsync, and the key is removed"
fi

# ------------------------------------------------- deploy, against an sshd
sshd_bin=""
for candidate in /usr/sbin/sshd /usr/local/sbin/sshd; do
  if [[ -x "$candidate" ]]; then sshd_bin="$candidate"; break; fi
done
if [[ -z "$sshd_bin" ]] || ! command -v ssh >/dev/null 2>&1; then
  if [[ "${SSH_DEPLOY_REQUIRE_SSHD:-}" == 1 ]]; then
    bad "sshd or ssh is missing and SSH_DEPLOY_REQUIRE_SSHD=1"
  else
    echo "SKIP the cases against a server: sshd is not installed (they run in the ssh-deploy-real-verdicts leg)"
  fi
  if [[ "$fail" != 0 ]]; then exit 1; fi
  echo "ok: ssh-deploy verdicts without a server: the wiring, the payload, the refusals and how ssh is started"
  exit 0
fi

PATH_FOR="$real_path"
me="$(id -un)"
port="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
cp "$work/user_key.pub" "$work/authorized_keys"; chmod 600 "$work/authorized_keys"
cat > "$work/sshd_config" <<EOF
Port $port
ListenAddress 127.0.0.1
HostKey $work/host_key
PidFile $work/sshd.pid
AuthorizedKeysFile $work/authorized_keys
StrictModes no
UsePAM no
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
LogLevel ERROR
SetEnv HOME=$work/remote/account
EOF
"$sshd_bin" -D -e -f "$work/sshd_config" > "$work/sshd.log" 2>&1 &
server_pid=$!
known="[127.0.0.1]:$port $(cut -d' ' -f1,2 "$work/host_key.pub")"
up=0
for _ in $(seq 1 50); do
  if ssh -F /dev/null -i "$work/user_key" -p "$port" -o BatchMode=yes -o StrictHostKeyChecking=yes \
       -o UserKnownHostsFile="$work/probe_known" -o GlobalKnownHostsFile=/dev/null -o IdentitiesOnly=yes \
       "$me@127.0.0.1" true 2>/dev/null; then up=1; break; fi
  printf '%s\n' "$known" > "$work/probe_known"
  sleep 0.2
done
if [[ "$up" != 1 ]]; then
  echo "FAIL premise: the local sshd on 127.0.0.1:$port accepts no login as $me" >&2
  sed 's/^/     | /' "$work/sshd.log" >&2
  exit 1
fi

HOST=127.0.0.1; LOGIN="$me"; KNOWN="$known"
site="$work/remote/my site's dir"
mkdir -p "$work/remote"
remote_listing() { listing "$site"; }

REMOTE="$site" deploy d1 SSH_PORT="$port" POST_DEPLOY_COMMAND=$'pwd > where.txt\nif read line; then echo "$line" > stdin.txt; fi\necho "it\'s done" > marker.txt'
want="./bin ./bin/run.sh ./index.html ./latest ./marker.txt ./name with space.txt ./where.txt "
if [[ "$rc" != 0 || "$(out d1 deployed)" != true || "$(remote_listing)" != "$want" ]]; then
  bad "a deploy to a new directory: exit $rc, deployed '$(out d1 deployed)', remote '$(remote_listing 2>/dev/null)'"; show d1
elif ! cmp -s "$payload/index.html" "$site/index.html" || [[ ! -x "$site/bin/run.sh" || -x "$site/index.html" ]] \
     || [[ "$(readlink "$site/latest")" != index.html ]]; then
  bad "the content, the execute bit or the symlink did not arrive as packed"
elif [[ "$(cat "$site/where.txt")" != "$site" || "$(cat "$site/marker.txt")" != "it's done" ]]; then
  bad "post_deploy_command did not run every line in remote_path: where.txt '$(cat "$site/where.txt")'"
elif [[ -e "$site/stdin.txt" ]]; then
  bad "post_deploy_command read the runner's stdin"
elif ! grep -q "Deployed 3 file(s)" "$work/d1.summary"; then
  bad "the deploy writes no summary"
elif grep -q -F -e "$(sed -n 2p "$work/user_key")" "$work/d1.log" "$work/d1.out" "$work/d1.summary" \
     || [[ -n "$(find "$rt" -mindepth 1 -print -quit)" ]]; then
  bad "the key is in the output, or something is left in RUNNER_TEMP"; show d1
else
  echo "ok   a deploy creates remote_path (with a space and a quote), sends files, modes and links, and runs the post command there"
fi

chmod 750 "$site"; echo "host only" > "$site/.env"; echo stale > "$site/stale.txt"; mkdir "$site/storage"; echo log > "$site/storage/app.log"
REMOTE="$site" deploy d2 SSH_PORT="$port"
if [[ "$rc" != 0 ]] || grep -q '^[<>]f' "$work/d2.log" || [[ ! -f "$site/stale.txt" ]]; then
  bad "a second deploy of the same payload must send no file and delete none: exit $rc"; show d2
elif [[ "$(stat -c '%a' "$site" 2>/dev/null || stat -f '%Lp' "$site")" != 750 ]]; then
  bad "the deploy changed the mode of remote_path itself"
else
  echo "ok   a second deploy sends no unchanged file, deletes nothing and leaves the mode of remote_path alone"
fi
REMOTE="$site" deploy d3 SSH_PORT="$port" SYNC_DELETE=true SYNC_EXCLUDES=".env,storage"
if [[ "$rc" != 0 || -e "$site/stale.txt" || -e "$site/marker.txt" || ! -f "$site/.env" || ! -f "$site/storage/app.log" || ! -f "$site/index.html" ]]; then
  bad "sync_delete: exit $rc, remote '$(remote_listing)'; expected stale.txt gone, .env and storage kept"; show d3
else
  echo "ok   sync_delete removes what is not in the payload and keeps what sync_excludes names"
fi

echo changed >> "$site/index.html"
REMOTE="$site" deploy d4 SSH_PORT="$port" POST_DEPLOY_COMMAND=$'echo one > one.txt\nfalse\necho two > two.txt'
if [[ "$rc" != 1 || "$(out d4 deployed)" == true || ! -f "$site/one.txt" || -e "$site/two.txt" ]] \
   || ! grep -q "post_deploy_command exited 1" "$work/d4.log" || ! cmp -s "$payload/index.html" "$site/index.html"; then
  bad "a post command with a failing line: exit $rc; expected 1, the files sent, and nothing run after the failing line"; show d4
else
  echo "ok   post_deploy_command stops at its first failing line and fails the deploy"
fi
# shellcheck disable=SC2016  # the host's bash expands it
REMOTE="$site" deploy d5 SSH_PORT="$port" POST_DEPLOY_SHELL=bash POST_DEPLOY_COMMAND='[[ -f index.html ]] && echo "$BASH_VERSION" > bash.txt'
if [[ "$rc" != 0 || ! -s "$site/bash.txt" ]]; then
  bad "post_deploy_shell bash: exit $rc"; show d5
else
  echo "ok   post_deploy_shell bash runs the command with bash"
fi

# The account's home (HOME set by sshd), by another name or through a
# symlink, and a directory above it, are refused with nothing sent.
mkdir -p "$work/remote/account/.ssh"; echo key > "$work/remote/account/.ssh/authorized_keys"
ln -s account "$work/remote/alias"
home_ok=1
for c in "m1 $work/remote/account" "m2 $work/remote/alias" "m3 $work/remote"; do
  REMOTE="${c#* }" deploy "${c%% *}" SSH_PORT="$port" SYNC_DELETE=true
  if [[ "$rc" != 1 || "$(out "${c%% *}" deployed)" == true || -e "$work/remote/account/index.html" || ! -f "$work/remote/account/.ssh/authorized_keys" ]] \
     || ! grep -q "is the home directory of ssh_user" "$work/${c%% *}.log"; then
    bad "remote_path ${c#* } is or holds the account's home: exit $rc; expected 1 and nothing sent"; show "${c%% *}"; home_ok=0
  fi
done
[[ "$home_ok" != 1 ]] || echo "ok   refused, nothing sent: remote_path is the account's home, a symlink to it, or a directory above it"

# The pinned key is the only one accepted.
no_send() {  # no_send <case> <label> <dir that must not exist>
  if [[ "$rc" != 1 || "$(out "$1" deployed)" == true || -e "$3" ]] || ! grep -q "cannot open the SSH connection" "$work/$1.log" \
     || [[ -n "$(find "$rt" -mindepth 1 -print -quit)" ]]; then
    bad "$2: exit $rc; expected 1, nothing created on the host and no key left"; show "$1"
  else
    echo "ok   refused, nothing sent: $2"
  fi
}
REMOTE="$work/remote/h1" KNOWN="[127.0.0.1]:$port $(cut -d' ' -f1,2 "$work/other_host_key.pub")" deploy h1 SSH_PORT="$port"
no_send h1 "the host presents a key that is not the pinned one" "$work/remote/h1"
REMOTE="$work/remote/h2" KNOWN="[deploy.example.org]:$port $(cut -d' ' -f1,2 "$work/host_key.pub")" deploy h2 SSH_PORT="$port"
no_send h2 "ssh_known_hosts pins the key for another host name" "$work/remote/h2"
# OpenSSH also reads a line without the port for a host on another port:
# the key is the pinned one either way.
REMOTE="$work/remote/h3" KNOWN="127.0.0.1 $(cut -d' ' -f1,2 "$work/host_key.pub")" deploy h3 SSH_PORT="$port"
if [[ "$rc" != 0 || ! -f "$work/remote/h3/index.html" ]]; then
  bad "a known_hosts line without the port, same key: exit $rc; expected a deploy"; show h3
else
  echo "ok   a known_hosts line that names the host without its port pins the same key"
fi
ssh-keygen -q -t ed25519 -N '' -C stranger -f "$work/stranger_key"
REMOTE="$work/remote/h4" deploy h4 SSH_PORT="$port" SSH_KEY="$(cat "$work/stranger_key")"
no_send h4 "the account does not accept the key" "$work/remote/h4"
# A known_hosts in the account's own home must not be read.
mkdir -p "$work/home/.ssh"; printf '%s\n' "$known" > "$work/home/.ssh/known_hosts"
printf 'Host *\n  StrictHostKeyChecking no\n  UserKnownHostsFile %s\n' "$work/home/.ssh/known_hosts" > "$work/home/.ssh/config"
REMOTE="$work/remote/h5" KNOWN="[127.0.0.1]:$port $(cut -d' ' -f1,2 "$work/other_host_key.pub")" deploy h5 SSH_PORT="$port"
no_send h5 "an ssh config and a known_hosts in the runner's home do not replace the pinned key" "$work/remote/h5"

# ---------------------------------------------- the workflow's steps, as written
if [[ ! -x /usr/bin/ssh || ! -x /usr/bin/rsync || ! -x /usr/bin/ssh-keygen || ! -x /usr/bin/python3 ]]; then
  if [[ "${SSH_DEPLOY_REQUIRE_SSHD:-}" == 1 ]]; then
    bad "/usr/bin/ssh, rsync, ssh-keygen or python3 is missing and SSH_DEPLOY_REQUIRE_SSHD=1"
  else
    echo "SKIP the workflow's steps: they run /usr/bin/ssh and /usr/bin/rsync (they run in the ssh-deploy-real-verdicts leg)"
  fi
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
  # An ssh and an rsync first on the step's PATH: the SSH step must not run them.
  for tool in ssh rsync ssh-keygen; do
    printf '#!/bin/sh\necho "%s" >> "%s"\nexit 97\n' "$tool" "$work/hostile.calls" > "$work/hostile/$tool"
    chmod +x "$work/hostile/$tool"
  done

  # wstep <case> <script> [NAME=value ...]: a step's run script under
  # /bin/sh -e with the step's env keys and nothing of this shell's.
  wstep() {
    local c="$1" which="$2" key; shift 2
    local -a envs=()
    while IFS= read -r key; do envs+=("$key="); done < "$work/$which.env"
    : > "$work/$c.out"; : > "$work/$c.summary"
    rc=0
    ( cd "$ws" && env -i PATH="$work/hostile:/usr/bin:/bin" HOME="$work/home" CI=true GITHUB_ACTIONS=true \
        GITHUB_WORKSPACE="$ws" RUNNER_OS=Linux RUNNER_ARCH=X64 RUNNER_TOOL_CACHE="$work/tc" "${envs[@]}" \
        LIB="$lib" LIB_HASH="$lib_hash" RUNNER_TEMP="$wrt" DECOY_SECRET=decoy-value \
        GITHUB_OUTPUT="$work/$c.out" GITHUB_STEP_SUMMARY="$work/$c.summary" "$@" \
        /bin/sh -e "$work/$which.sh" ) > "$work/$c.log" 2>&1 || rc=$?
  }
  sha() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$@"; else shasum -a 256 "$@"; fi; }
  # The build job's pack step on the checkout, with the build job's PATH.
  wstep w0 pack PATH=/usr/bin:/bin GITHUB_WORKSPACE="$src" WORKDIR=. SOURCE_DIR=site \
    SYNC_EXCLUDES=".git, node_modules ,drafts" RUN_ID=7 RUN_ATTEMPT=2
  manifest="$(awk '/^manifest<</ { d = substr($0, 11); on = 1; next } on && $0 == d { on = 0 } on' "$work/w0.out")"
  if [[ "$rc" != 0 || ! "$(out w0 artifact)" =~ ^ssh-deploy-7-2-[0-9a-f]{16}$ || "$(out w0 files)" != 3 ]] \
     || [[ "$manifest" != "$(cd "$wrt/ssh-deploy-out" && sha ./payload.tar.gz)" ]]; then
    bad "the pack step on the fixture: exit $rc, artifact '$(out w0 artifact)', manifest '$manifest'"; show w0
  else
    echo "ok   the workflow's pack step writes one tarball, its sha256 manifest and a run-specific artifact name"
  fi
  # What upload-artifact and download-artifact do between the jobs.
  cp -R "$wrt/ssh-deploy-out" "$wrt/ssh-deploy-in"
  wstep w0b pack PATH=/usr/bin:/bin GITHUB_WORKSPACE="$src" WORKDIR=. SOURCE_DIR=../outside SYNC_EXCLUDES="" RUN_ID=7 RUN_ATTEMPT=2
  if [[ "$rc" == 0 || -n "$(out w0b artifact)" ]] || ! grep -q "source_dir resolves outside the checkout" "$work/w0b.log"; then
    bad "the pack step must refuse a source_dir outside the workspace: exit $rc"; show w0b
  else
    echo "ok   the workflow's pack step refuses a source_dir outside the workspace and names no artifact"
  fi
  wsite="$work/remote/from-the-steps"

  wstep w1 plan MANIFEST="$manifest" REMOTE_PATH="$wsite" SSH_PORT="$port" SYNC_DELETE=false SYNC_EXCLUDES=".git" \
    POST_DEPLOY_COMMAND="" POST_DEPLOY_SHELL=sh
  if [[ "$rc" != 0 || "$(out w1 files)" != 3 || "$(out w1 deployed)" != false || ! -x "$wrt/ssh-deploy-payload/payload/bin/run.sh" || -e "$wsite" ]]; then
    bad "the check step on the fixture's payload: exit $rc, files '$(out w1 files)'"; show w1
  else
    echo "ok   the workflow's check step verifies and unpacks the payload, reports 3 files and sends nothing"
  fi
  wstep w2 plan MANIFEST="${manifest/[0-9a-f]/z}" REMOTE_PATH="$wsite" SSH_PORT="$port" SYNC_DELETE=false SYNC_EXCLUDES="" \
    POST_DEPLOY_COMMAND="" POST_DEPLOY_SHELL=sh
  if [[ "$rc" == 0 ]]; then bad "the check step accepts a manifest that is not a sha256 list"; show w2
  else echo "ok   the workflow's check step refuses a malformed manifest"; fi
  wrong="$(printf 'tampered' | sha | cut -d' ' -f1)"
  wstep w3 plan MANIFEST="$wrong  ./payload.tar.gz" REMOTE_PATH="$wsite" SSH_PORT="$port" SYNC_DELETE=false SYNC_EXCLUDES="" \
    POST_DEPLOY_COMMAND="" POST_DEPLOY_SHELL=sh
  if [[ "$rc" == 0 || -n "$(out w3 files)" ]]; then
    bad "the check step accepts a tarball that is not the one the build listed"; show w3
  else echo "ok   the workflow's check step refuses a tarball whose sha256 is not the manifest's"; fi
  wstep w4 plan MANIFEST="$manifest" REMOTE_PATH=/home/deploy SSH_PORT="$port" SYNC_DELETE=false SYNC_EXCLUDES="" \
    POST_DEPLOY_COMMAND="" POST_DEPLOY_SHELL=sh
  if [[ "$rc" != 1 ]] || ! grep -q "is a home directory" "$work/w4.log"; then
    bad "the check step must refuse a home directory, in a dry run too: exit $rc"; show w4
  else echo "ok   the workflow's check step refuses a dangerous remote_path before the step with the secrets"; fi

  # The payload again, for the SSH step.
  wstep w5 plan MANIFEST="$manifest" REMOTE_PATH="$wsite" SSH_PORT="$port" SYNC_DELETE=false SYNC_EXCLUDES="" \
    POST_DEPLOY_COMMAND="" POST_DEPLOY_SHELL=sh
  : > "$work/hostile.calls"
  wstep w6 ssh PAYLOAD_DIR="$wrt/ssh-deploy-payload/payload" REMOTE_PATH="$wsite" SSH_PORT="$port" SYNC_DELETE=false \
    SYNC_EXCLUDES="" POST_DEPLOY_COMMAND='env > env.txt' POST_DEPLOY_SHELL=sh \
    SSH_HOST=127.0.0.1 SSH_USER="$me" SSH_KEY="$key" SSH_KNOWN_HOSTS="$known"
  if [[ "$rc" != 0 || "$(out w6 deployed)" != true || ! -x "$wsite/bin/run.sh" || ! -f "$wsite/env.txt" ]]; then
    bad "the SSH step on the fixture's payload: exit $rc, deployed '$(out w6 deployed)'"; show w6
  elif [[ -s "$work/hostile.calls" ]]; then
    bad "the SSH step ran $(tr '\n' ' ' < "$work/hostile.calls")from the caller's PATH, not from /usr/bin"
  elif grep -q -F -e "$(sed -n 2p "$work/user_key")" -e decoy-value "$work/w6.log" "$work/w6.out" "$work/w6.summary" "$wsite/env.txt" \
       || grep -r -q -F -e "$(sed -n 2p "$work/user_key")" "$wrt" \
       || [[ -n "$(find "$wrt" -mindepth 1 -maxdepth 1 -name 'ssh-deploy.*' -print -quit)" ]]; then
    bad "the SSH step: the key is in the output or on disk afterwards, or a variable outside the keep list reached the script"; show w6
  else
    echo "ok   the workflow's SSH step deploys from the clean environment with /usr/bin/ssh and /usr/bin/rsync, and leaves no key"
  fi
  wstep w7 ssh PAYLOAD_DIR="$wrt/ssh-deploy-payload/payload" REMOTE_PATH="$work/remote/w7" SSH_PORT="$port" SYNC_DELETE=false \
    SYNC_EXCLUDES="" POST_DEPLOY_COMMAND="" POST_DEPLOY_SHELL=sh \
    SSH_HOST=127.0.0.1 SSH_USER="$me" SSH_KEY="$key" SSH_KNOWN_HOSTS=
  if [[ "$rc" != 1 || -e "$work/remote/w7" ]] || ! grep -q "ssh_known_hosts is empty" "$work/w7.log"; then
    bad "the SSH step with no ssh_known_hosts: exit $rc; expected 1 and nothing sent"; show w7
  else
    echo "ok   the workflow's SSH step with no ssh_known_hosts fails before it connects"
  fi
  wstep w8 ssh PAYLOAD_DIR="$wrt/ssh-deploy-payload/payload" REMOTE_PATH="$work/remote/w8" SSH_PORT="$port" SYNC_DELETE=false \
    SYNC_EXCLUDES="" POST_DEPLOY_COMMAND="" POST_DEPLOY_SHELL=sh \
    SSH_HOST=127.0.0.1 SSH_USER="$me" SSH_KEY="$key" SSH_KNOWN_HOSTS="$known" \
    LIB_HASH=1111111111111111111111111111111111111111111111111111111111111111
  if [[ "$rc" != 1 || -e "$work/remote/w8" ]] || ! grep -q "changed since it was verified" "$work/w8.log"; then
    bad "the SSH step with another library hash: exit $rc; expected 1 and nothing sent"; show w8
  else
    echo "ok   the workflow's SSH step runs nothing from a library copy that changed"
  fi
  ( cd "$ws" && env -i PATH=/usr/bin:/bin HOME="$work/home" LIB_0="$lib" LIB_1="" /bin/sh -e "$work/release.sh" ) \
    > "$work/rel.log" 2>&1 || { bad "the release step failed"; show rel; }
  if [[ -e "$lib" ]]; then bad "the release step left the library copy"; fi
fi

if [[ "$fail" != 0 ]]; then exit 1; fi
echo "ok: ssh-deploy verdicts: the wiring, the payload, the refusals, the pinned host key and a deploy to a local sshd"
