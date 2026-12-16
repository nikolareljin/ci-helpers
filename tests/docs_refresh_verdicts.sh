#!/usr/bin/env bash
# SCRIPT: docs_refresh_verdicts.sh
# DESCRIPTION: docs-refresh.yml, scripts/docs_refresh.sh and
#              scripts/install_docforge.sh, as the workflow runs them.
#              The wiring: three jobs; the provider key is named by one
#              step of the generate job, which holds no write permission
#              and names no GitHub token; the write token is named only in
#              the publish job, which never starts docforge; no expression
#              in a run script; docforge pinned by commit and its packages
#              by sha256.
#              plan: a docforge_ref that is a tag, a branch or a short id
#              is refused, as is every event but push, workflow_dispatch
#              and schedule, and a path, pattern, branch or identity that
#              is not plain text; shell text in an input creates nothing.
#              A push of this workflow's own commit writes run=false.
#              install, with a stand-in repository and a stand-in Python:
#              the pinned commit or the override is fetched and checked,
#              a ref that is not a commit id stops before any fetch, a
#              commit in the history of no tag and not of the default
#              branch is refused, and pip is told --require-hashes and
#              wheels only.
#              generate, with a stand-in docforge: its arguments, its
#              environment (the key, and no token this test exports), the
#              one config file the check reads and docforge gets by its
#              real path, the refusal of a config with a key docforge
#              does not read, and the refusal of anything it writes that
#              is not a plain .md file.
#              apply and push, against a bare repository: pr and commit
#              mode, include and exclude, a no-op when nothing differs,
#              a symlink in the output path, a branch that moved.
#              The workflow's own steps, as written, through the isolate
#              step's copy of the library and the clean environment, from
#              the gate to the push, and the pull request step's script
#              under node with the API stood in.
#              No provider and no remote host is contacted: the real
#              docforge runs in tests/docs_refresh_real_docforge.sh.
# USAGE: bash tests/docs_refresh_verdicts.sh
# NEEDS: python3 with PyYAML, git, tar, node; /usr/bin/python3 for the
#        workflow steps.
# ----------------------------------------------------
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
script="$root/scripts/docs_refresh.sh"
installer="$root/scripts/install_docforge.sh"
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

for tool in python3 git tar; do
  command -v "$tool" >/dev/null 2>&1 || { echo "FAIL premise: $tool is not installed" >&2; exit 1; }
done
[[ -f "$script" && -f "$installer" ]] || { echo "FAIL premise: scripts/docs_refresh.sh or scripts/install_docforge.sh is missing" >&2; exit 1; }

# What tests/deploy_script_env.py requires of a script: it unsets every
# function it inherited, then its own names, before anything else.
python3 "$root/tests/deploy_script_env.py" "$script" > "$work/own-names" || exit 1
python3 "$root/tests/deploy_script_env.py" "$installer" > "$work/own-names-install" || exit 1

# A git identity for the fixtures only, in the environment of this test.
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
gitc() { git -c user.name=fixture -c user.email=fixture@example.invalid -c init.defaultBranch=main -c commit.gpgsign=false "$@"; }

# ---------------------------------------------------------------- the wiring
python3 - "$root" "$work" <<'PY' || { echo "FAIL docs-refresh.yml is not wired as this test expects" >&2; exit 1; }
import re, sys, yaml
root, work = sys.argv[1:]
path = f"{root}/.github/workflows/docs-refresh.yml"
text = open(path).read()
d = yaml.safe_load(text)
on = d[True]
errs = []
if list(on) != ["workflow_call"]:
    errs.append(f"triggers are {list(on)}; the workflow is reusable only")
call = on["workflow_call"]
ins, secrets, jobs = call["inputs"], call["secrets"], d["jobs"]

def step(job, name):
    return next(s for s in job["steps"] if s.get("name") == name)

if list(jobs) != ["gate", "generate", "publish"]:
    errs.append(f"jobs are {list(jobs)}; expected gate, generate, publish")
gate, generate, publish = jobs["gate"], jobs["generate"], jobs["publish"]
if d.get("permissions") not in (None, {}):
    errs.append("no workflow-level permissions: each job states its own")
for name in ("gate", "generate"):
    if jobs[name].get("permissions") != {"contents": "read"}:
        errs.append(f"job {name} must hold contents: read, nothing else")
if publish.get("permissions") != {"contents": "write", "pull-requests": "write"}:
    errs.append("job publish must hold contents: write and pull-requests: write, nothing else")
if generate.get("needs") != "gate" or publish.get("needs") != ["gate", "generate"]:
    errs.append("generate needs gate; publish needs gate and generate")
for name in ("generate", "publish"):
    if jobs[name].get("if") != "${{ needs.gate.outputs.run == 'true' }}":
        errs.append(f"job {name} runs only when the gate wrote run=true")

# Inputs and secrets.
for name, default in (("docforge_ref", ""), ("update_mode", "pr"), ("target_repository", ""), ("target_branch", ""),
                      ("source_dirs", "."), ("output_dirs", "docs"), ("include", ""), ("exclude", ""),
                      ("config", ""), ("only", ""), ("checkout_ref", ""), ("pr_branch", "docs/docforge-refresh"),
                      ("commit_user_name", "github-actions[bot]"),
                      ("commit_user_email", "41898282+github-actions[bot]@users.noreply.github.com"),
                      ("runner", "ubuntu-latest"), ("publish_runner", "ubuntu-latest")):
    if ins.get(name) != {"type": "string", "default": default}:
        errs.append(f"{name} must be a string defaulting to '{default}'")
if ins.get("dry_run") != {"type": "boolean", "default": False}:
    errs.append("dry_run must be a boolean defaulting to false")
if ins.get("allow_custom_endpoint") != {"type": "boolean", "default": False}:
    errs.append("allow_custom_endpoint must be a boolean defaulting to false")
if list(secrets) != ["docforge_api_key", "target_token"] or any(s.get("required") is not False for s in secrets.values()):
    errs.append("the secrets are docforge_api_key and target_token, both optional")
body = text[text.index("\nconcurrency:"):]
for name in ins:
    if not re.search(rf"inputs\.{name}\b", body):
        errs.append(f"input {name} is declared and never read")
code = re.sub(r"(?m)^\s*#.*$", "", body)
if "inherit" in code:
    errs.append("a job says inherit: secrets are passed by name")

# Where each credential is named. The generate job runs docforge: the
# provider key in one step, and no GitHub token anywhere in the job.
def names(s):
    return yaml.safe_dump(s)
token = re.compile(r"github\.token|secrets\.GITHUB_TOKEN|secrets\.target_token|GH_TOKEN|GITHUB_TOKEN|PUSH_TOKEN", re.I)
for job_name, job in jobs.items():
    for s in job["steps"]:
        t = names(s)
        label = s.get("name") or s.get("uses")
        if "secrets.docforge_api_key" in t and (job_name, label) != ("generate", "Generate the documentation"):
            errs.append(f"{job_name}/{label} names the provider key; only the generate step may")
        if job_name != "publish" and token.search(t):
            errs.append(f"{job_name}/{label} names a GitHub token; only the publish job holds one")
if token.search(names({k: v for k, v in generate.items() if k != "steps"})):
    errs.append("the generate job names a GitHub token outside its steps")
gen = step(generate, "Generate the documentation")
secret_env = [k for k, v in gen["env"].items() if "secrets." in str(v) or "github.token" in str(v)]
if secret_env != ["DOCFORGE_API_KEY"] or gen["env"]["DOCFORGE_API_KEY"] != "${{ secrets.docforge_api_key }}":
    errs.append(f"the docforge step takes exactly one secret, the provider key; it has {secret_env}")
holders = sorted(s.get("name") for s in publish["steps"]
                 if re.search(r"secrets\.target_token|github\.token", names(s)))
if holders != ["Check out the target repository", "Check the generated files and the settings",
               "Open the pull request", "Push the documentation"]:
    errs.append(f"the write token is named by {holders}")
chk = step(publish, "Check the generated files and the settings")
if chk["env"].get("TARGET_TOKEN_SET") != "${{ secrets.target_token != '' }}" or \
        [k for k, v in chk["env"].items() if "secrets." in str(v)] != ["TARGET_TOKEN_SET"]:
    errs.append("the check step learns only whether target_token is set")
push = step(publish, "Push the documentation")
pr = step(publish, "Open the pull request")
if push["env"].get("PUSH_TOKEN") != "${{ secrets.target_token || github.token }}":
    errs.append("the push step takes target_token, else the job's token")
if pr["with"].get("github-token") != "${{ secrets.target_token || github.token }}":
    errs.append("the pull request step takes target_token, else the job's token")
for s, want in ((push, "${{ !inputs.dry_run && steps.apply.outputs.changed == 'true' }}"),
                (pr, "${{ !inputs.dry_run && inputs.update_mode == 'pr' && steps.push.outputs.pushed == 'true' }}")):
    if s.get("if") != want:
        errs.append(f"{s['name']}: if is {s.get('if')!r}")

# Checkouts keep no credential, and the publish job checks out the target
# only: never the tree docforge read, and it never starts docforge.
for job_name, job in jobs.items():
    for s in job["steps"]:
        if str(s.get("uses", "")).startswith("actions/checkout@") and s["with"].get("persist-credentials") is not False:
            errs.append(f"{job_name}/{s.get('name')}: checkout keeps its credential")
        u = str(s.get("uses", ""))
        if u and not re.match(r"^(actions/[a-z-]+@[0-9a-f]{40}|\./\.ci-helpers-[a-z]+/\.github/actions/[a-z-]+)$", u):
            errs.append(f"{job_name}: uses {u}; only actions/* at a commit and the library's own actions")
src = step(generate, "Check out the repository to document")
if src["with"].get("ref") != "${{ inputs.checkout_ref }}" or "repository" in src["with"] or "token" in src["with"]:
    errs.append("the generate job checks out the caller at checkout_ref, with the default read token")
tgt = step(publish, "Check out the target repository")
if tgt["with"].get("repository") != "${{ inputs.target_repository || github.repository }}" or tgt["with"].get("path") != "target":
    errs.append("the publish job checks out target_repository, else the caller, into target/")
pub_runs = "\n".join(str(s.get("run", "")) for s in publish["steps"])
if re.search(r"install_docforge|docs_refresh\.sh\"? generate|generate\.py", pub_runs):
    errs.append("the publish job starts docforge")
for mode, job in (("plan", gate), ("generate", generate), ("check", publish), ("apply", publish), ("push", publish)):
    n = sum(f'docs_refresh.sh" {mode}\n' in str(s.get("run", "")) for s in job["steps"])
    if n != 1:
        errs.append(f"docs_refresh.sh {mode} runs {n} times in its job")
order = [s.get("name") for s in publish["steps"]]
if not (order.index("Guard outbound Git writes") < order.index("Push the documentation")
        and order.index("Commit the documentation") < order.index("Push the documentation") < order.index("Open the pull request")):
    errs.append("publish: the guard, then the commit, then the push, then the pull request")

# No expression in a run script: an input is text in the environment.
for job_name, job in jobs.items():
    for s in job["steps"]:
        if "${{" in str(s.get("run", "")) or "${{" in str(s.get("shell", "")):
            errs.append(f"{job_name}/{s.get('name')}: an expression in the run script")
if "${{" in pr["with"]["script"]:
    errs.append("the pull request script holds an expression")

# docforge is pinned in the pins file, by commit; the workflow names none.
pinfile = open(f"{root}/toolchain-pins.env").read()
m = re.search(r"(?m)^DOCFORGE_COMMIT=([0-9a-f]{40})$", pinfile)
if not m or not re.search(r"(?m)^DOCFORGE_VERSION=\d+\.\d+\.\d+$", pinfile) \
        or not re.search(r"(?m)^DOCFORGE_REPOSITORY=[A-Za-z0-9-]+/docforge$", pinfile):
    errs.append("toolchain-pins.env pins no DOCFORGE_REPOSITORY, DOCFORGE_VERSION and 40-digit DOCFORGE_COMMIT")
if re.search(r"docforge(\.git)?@|[0-9a-f]{40}.*docforge", code):
    errs.append("docs-refresh.yml names a docforge ref of its own; the pin is in toolchain-pins.env")
inst = open(f"{root}/scripts/install_docforge.sh").read()
for flag in ("--require-hashes", "--only-binary :all:", "--no-deps", "transfer.fsckObjects=true"):
    if flag not in inst:
        errs.append(f"install_docforge.sh lacks {flag}")
reqs = [l for l in open(f"{root}/scripts/docforge/requirements.txt").read().replace("\\\n", " ").splitlines()
        if l.strip() and not l.startswith("#")]
if len(reqs) < 2 or any(not re.match(r"^[a-z0-9-]+==[0-9][^ ]* .*--hash=sha256:[0-9a-f]{64}", l) for l in reqs):
    errs.append("scripts/docforge/requirements.txt: every package is name==version with a sha256")

for job_name, name, tag in ((gate, "Check the request", "plan"), (generate, "Generate the documentation", "generate"),
                            (generate, "List the generated files", "list"),
                            (publish, "Check the generated files and the settings", "check"),
                            (publish, "Commit the documentation", "apply"), (publish, "Push the documentation", "push"),
                            (gate, "Isolate ci-helpers scripts", "isolate")):
    s = step(job_name, name)
    open(f"{work}/{tag}.sh", "w").write(s["run"])
    open(f"{work}/{tag}.env", "w").write("".join(f"{k}\n" for k in s["env"] if k not in ("LIB", "LIB_HASH")))
open(f"{work}/pr.js", "w").write("module.exports = async ({ github, core }) => {\n" + pr["with"]["script"] + "\n};\n")
if errs:
    print("\n".join(f"FAIL {e}" for e in errs))
    sys.exit(1)
PY
echo "ok   docs-refresh.yml: gate, generate and publish; the provider key in one step of a read-only job with no GitHub token; the write token in the publish job only"

# ---------------------------------------------------------------------- plan
settings=(SOURCE_DIRS=. OUTPUT_DIRS=docs UPDATE_MODE=pr PR_BRANCH=docs/docforge-refresh
  PR_TITLE="docs: refresh generated documentation" COMMIT_MESSAGE="docs: refresh generated documentation"
  COMMIT_USER_NAME="github-actions[bot]" COMMIT_USER_EMAIL="41898282+github-actions[bot]@users.noreply.github.com")
plan() {  # plan <case> [NAME=value ...]
  local c="$1"; shift
  : > "$work/$c.out"; rc=0
  ( cd "$work/cwd" && env -i PATH=/usr/bin:/bin HOME="$work/home" REFRESH_EVENT=push REFRESH_REPOSITORY=fixture-owner/app \
      REFRESH_HEAD_MESSAGE="feat: a change" GITHUB_OUTPUT="$work/$c.out" "${settings[@]}" "$@" \
      /bin/bash "$script" plan ) > "$work/$c.log" 2>&1 || rc=$?
}
mkdir -p "$work/cwd" "$work/home"
refuse() {  # refuse <label> <message> NAME=value...
  local label="$1" want="$2"; shift 2
  plan r "$@"
  if [[ "$rc" != 1 || -n "$(out r run)" ]] || ! grep -q -F -- "$want" "$work/r.log"; then bad "plan must refuse $label: exit $rc"; show r; fi
  [[ -z "$(ls -A "$work/cwd")" ]] || { bad "plan with $label created $(ls -A "$work/cwd")"; rm -rf "$work/cwd"; mkdir "$work/cwd"; }
}
accept() {  # accept <label> <run> NAME=value...
  local label="$1" want="$2"; shift 2
  plan a "$@"
  if [[ "$rc" != 0 || "$(out a run)" != "$want" ]]; then bad "plan with $label: exit $rc, run '$(out a run)'; expected $want"; show a; fi
}

accept "the defaults" true
accept "a full commit id as docforge_ref" true DOCFORGE_REF=0123456789abcdef0123456789abcdef01234567
for ref in 0.1.0 v0.1.0 main refs/tags/0.1.0 0123456 0123456789ABCDEF0123456789ABCDEF01234567 \
    0123456789abcdef0123456789abcdef012345678 'HEAD~1' '0123456789abcdef0123456789abcdef0123456 '; do
  refuse "docforge_ref '$ref'" "docforge_ref must be a full commit id" DOCFORGE_REF="$ref"
done
echo "ok   plan: docforge_ref is 40 lower-case hex digits; a tag, a branch, a short or upper-case id is refused"

for ev in pull_request pull_request_target workflow_run issue_comment workflow_call ""; do
  refuse "the event '$ev'" "never on a pull request" REFRESH_EVENT="$ev"
done
for ev in push workflow_dispatch schedule; do accept "the event $ev" true REFRESH_EVENT="$ev"; done
echo "ok   plan: push, workflow_dispatch and schedule run; pull_request, pull_request_target and workflow_run are refused"

# Text, never shell: each of these would create a file if it were run.
canary='$(touch canary)'
tick='`touch canary`'
for v in "$canary" "$tick" 'a; touch canary' 'a b' '../x' '/etc' 'a/../b' './a' 'a//b' 'a/' '-rf' 'a/-x' '.git' 'a/.GIT/hooks' 'a*'; do
  refuse "source_dirs '$v'" "source_dirs entry" SOURCE_DIRS="$v"
  refuse "output_dirs '$v'" "output_dirs entry" OUTPUT_DIRS="$v"
  refuse "config '$v'" "config" DOCFORGE_CONFIG="$v"
done
refuse "config '.'" "config" DOCFORGE_CONFIG=.
for v in "$canary" "$tick" 'docs/*.md; touch canary' 'a b' '/docs/*' 'docs/[a-z]*' 'docs/{a,b}.md' '$HOME/*'; do
  refuse "include '$v'" "pattern" INCLUDE_PATHS="$v"
  refuse "exclude '$v'" "pattern" EXCLUDE_PATHS="$v"
done
accept "globs in include and exclude" true INCLUDE_PATHS=$'docs/*.md\n*/DEVELOPER.md' EXCLUDE_PATHS='docs/NOTEBOOKLM.md'
accept "two roots" true SOURCE_DIRS=$'.\n  services/api  \n' OUTPUT_DIRS=$'docs\nservices/api/docs'
refuse "two sources and one output" "line N of one belongs to line N" SOURCE_DIRS=$'.\nservices/api'
refuse "the same output twice" "twice" SOURCE_DIRS=$'.\nservices/api' OUTPUT_DIRS=$'docs\ndocs'
refuse "no source" "names no directory" SOURCE_DIRS=$' \n'
refuse "update_mode push" "update_mode must be pr or commit" UPDATE_MODE=push
refuse "only all" "only must be" DOCFORGE_ONLY=all
refuse "a target that is a URL" "target_repository must be owner/repo" TARGET_REPOSITORY=https://github.com/fixture-owner/docs
refuse "a target with shell text" "target_repository" TARGET_REPOSITORY="fixture-owner/docs$canary"
for v in "$canary" '-x' 'a..b' 'a b' 'refs/heads/x.lock' 'a/.b' 'a/'; do
  refuse "target_branch '$v'" "target_branch" TARGET_BRANCH="$v"
  refuse "pr_branch '$v'" "pr_branch" PR_BRANCH="$v"
done
refuse "pr_branch equal to target_branch" "are both" TARGET_BRANCH=main PR_BRANCH=main
refuse "an empty pr_branch in pr mode" "pr_branch is empty" PR_BRANCH=
accept "an empty pr_branch in commit mode" true UPDATE_MODE=commit PR_BRANCH=
refuse "an empty commit message" "commit_message needs a first line" COMMIT_MESSAGE=
refuse "a commit message that starts with a newline" "commit_message needs a first line" COMMIT_MESSAGE=$'\nbody'
refuse "a commit message with an escape character in its body" "control character" COMMIT_MESSAGE=$'docs: refresh\n\n\033[31mred'
refuse "a name with <" "commit_user_name" COMMIT_USER_NAME='a <b@c>'
refuse "a name with a newline" "control character" COMMIT_USER_NAME=$'a\nb'
refuse "an email with a space" "commit_user_email" COMMIT_USER_EMAIL='a b@c.d'
refuse "an email with <" "commit_user_email" COMMIT_USER_EMAIL='a<b@c.d'
refuse "a title with a newline" "control character" PR_TITLE=$'a\nb'
echo "ok   plan: paths, patterns, branches and the identity are plain text; shell text in any of them is refused and runs nothing"

# This workflow's own commit, pushed to the repository it documents.
m="docs: refresh generated documentation"
accept "its own commit pushed" false REFRESH_HEAD_MESSAGE="$m"
accept "its own commit with a body" false COMMIT_MESSAGE="$m"$'\n\nbody' REFRESH_HEAD_MESSAGE="$m"$'\n\nbody'
accept "its pull request squashed" false REFRESH_HEAD_MESSAGE="$m (#12)"
accept "its pull request merged" false REFRESH_HEAD_MESSAGE=$'Merge pull request #12 from fixture-owner/docs/docforge-refresh\n\n'"$m"
accept "another commit" true REFRESH_HEAD_MESSAGE="docs: refresh generated documentation by hand"
accept "a merge of another branch" true REFRESH_HEAD_MESSAGE="Merge pull request #12 from fixture-owner/docs/other"
accept "its own subject on workflow_dispatch" true REFRESH_EVENT=workflow_dispatch REFRESH_HEAD_MESSAGE="$m"
accept "its own subject, another target repository" true TARGET_REPOSITORY=fixture-owner/docs REFRESH_HEAD_MESSAGE="$m"
accept "its own subject, the target named in another case" false TARGET_REPOSITORY=Fixture-Owner/App REFRESH_HEAD_MESSAGE="$m"
echo "ok   plan: a push of this workflow's own commit, squash or merge writes run=false; any other commit, event or target runs"

# ------------------------------------------------------------------- install
mkdir -p "$work/df-src" "$work/irt"
( cd "$work/df-src" && gitc init -q . && cp "$root/tests/fixtures/docs-refresh/generate.py" generate.py \
  && gitc add -A && gitc commit -q -m one && echo "# two" >> generate.py && gitc commit -q -am two )
c1="$(git -C "$work/df-src" rev-parse HEAD~1)"; c2="$(git -C "$work/df-src" rev-parse HEAD)"
git -C "$work/df-src" tag 0.1.0
printf 'DOCFORGE_REPOSITORY=fixture-owner/docforge\nDOCFORGE_VERSION=9.9.9\nDOCFORGE_COMMIT=%s\n' "$c2" > "$work/pins"
# A stand-in Python: it records its arguments and makes the venv's python.
cat > "$work/py" <<EOF
#!/bin/sh
echo "\$*" >> "$work/py.log"
case "\$*" in *"-m venv "*) for a; do d="\$a"; done; mkdir -p "\$d/bin"; cp "\$0" "\$d/bin/python" ;; esac
case "\$*" in *"pip install"*) [ ! -e "$work/pip-fails" ] || exit 1 ;; esac
exit 0
EOF
chmod +x "$work/py"
install() {  # install <case> [NAME=value ...]
  local c="$1"; shift
  : > "$work/$c.out"; : > "$work/py.log"; rc=0
  env -i PATH=/usr/bin:/bin HOME="$work/home" TOOLCHAIN_PINS="$work/pins" RUNNER_TEMP="$work/irt" \
    DOCFORGE_SOURCE_URL="$work/df-src" DOCFORGE_PYTHON="$work/py" GITHUB_OUTPUT="$work/$c.out" "$@" \
    /bin/bash "$installer" > "$work/$c.log" 2>&1 || rc=$?
}
install i1
d="$(out i1 docforge)"
if [[ "$rc" != 0 || "$(out i1 commit)" != "$c2" || "$(out i1 version)" != 9.9.9 || ! -f "$d/generate.py" || -e "$d/.git" ]] \
   || [[ "$(out i1 python)" != "${d%/src}/venv/bin/python" || "$(tail -n 1 "$d/generate.py")" != "# two" ]]; then
  bad "install at the pin: exit $rc, commit '$(out i1 commit)', version '$(out i1 version)'"; show i1
elif ! grep -q -- "-m pip install .*--require-hashes --only-binary :all: --no-deps -r $root/scripts/docforge/requirements.txt" "$work/py.log"; then
  bad "install: pip is not told --require-hashes, wheels only, from the library's requirements file"; cat "$work/py.log"
else
  echo "ok   install: the pinned commit, checked out without its .git; pip gets --require-hashes, wheels only, no dependencies of its own choosing"
fi
install i2 DOCFORGE_REF="$c1"
if [[ "$rc" != 0 || "$(out i2 commit)" != "$c1" || "$(out i2 version)" != custom ]] || grep -q "# two" "$(out i2 docforge)/generate.py"; then
  bad "install at docforge_ref: exit $rc, commit '$(out i2 commit)', version '$(out i2 version)'"; show i2
else
  echo "ok   install: a full commit id in docforge_ref replaces the pin, and the version reads custom"
fi
rm -rf "$work/irt"; mkdir "$work/irt"
for ref in 0.1.0 main HEAD "${c1:0:12}" "$(printf '%s' "$c1" | tr a-f A-F)" "refs/tags/0.1.0"; do
  install i3 DOCFORGE_REF="$ref"
  if [[ "$rc" != 2 || -s "$work/i3.out" || -s "$work/py.log" || -n "$(ls -A "$work/irt")" ]] || ! grep -q "docforge_ref must be a full commit id" "$work/i3.log"; then
    bad "install must refuse docforge_ref '$ref' before any fetch: exit $rc"; show i3
  fi
done
echo "ok   install: a tag that exists, a branch, HEAD, a short id and an upper-case id are refused before anything is fetched"
install i4 DOCFORGE_REF=0000000000000000000000000000000000000000
if [[ "$rc" != 1 || -s "$work/i4.out" || -n "$(ls -A "$work/irt")" ]]; then bad "install of a commit the repository lacks: exit $rc"; show i4
else echo "ok   install: a commit the repository does not hold fails and leaves nothing"; fi
# A commit the remote serves by id and no tag or default branch holds: one
# that exists only in a fork, on a host that serves a whole fork network.
git -C "$work/df-src" config uploadpack.allowAnySHA1InWant true
c3="$(gitc -C "$work/df-src" commit-tree -p "$c2" -m "not in this repository" "$c2^{tree}")"
install i7 DOCFORGE_REF="$c3"
if [[ "$rc" != 1 || -s "$work/i7.out" || -n "$(ls -A "$work/irt")" ]] \
   || ! grep -q "is not in the history of a tag or of the default branch" "$work/i7.log"; then
  bad "install of a commit no tag and no default branch holds: exit $rc"; show i7
else echo "ok   install: a commit the remote serves by id, in the history of no tag and not of the default branch, is refused and leaves nothing"; fi
# On another branch only: refused. Under a tag only: accepted.
( cd "$work/df-src" && gitc checkout -q -b side && echo "# side" >> generate.py && gitc commit -q -am side && gitc checkout -q main )
c4="$(git -C "$work/df-src" rev-parse side)"
install i8 DOCFORGE_REF="$c4"
if [[ "$rc" != 1 ]] || ! grep -q "is not in the history of a tag or of the default branch" "$work/i8.log"; then bad "install of a commit on another branch only: exit $rc"; show i8; fi
git -C "$work/df-src" tag 0.0.9 side; gitc -C "$work/df-src" branch -q -D side
install i9 DOCFORGE_REF="$c4"
if [[ "$rc" != 0 || "$(out i9 commit)" != "$c4" || "$(tail -n 1 "$(out i9 docforge)/generate.py")" != "# side" ]]; then bad "install of a commit under a tag only: exit $rc"; show i9
else echo "ok   install: a commit on another branch only is refused, and one in the history of a tag is accepted"; fi
rm -rf "$work/irt"; mkdir "$work/irt"
touch "$work/pip-fails"; install i5; rm "$work/pip-fails"
if [[ "$rc" != 1 || -s "$work/i5.out" || -n "$(ls -A "$work/irt")" ]]; then bad "install with a failing pip: exit $rc"; show i5
else echo "ok   install: a package pip refuses fails the install and leaves nothing"; fi
sed 's/^DOCFORGE_COMMIT=.*/DOCFORGE_COMMIT=0.1.0/' "$work/pins" > "$work/pins-tag"
install i6 TOOLCHAIN_PINS="$work/pins-tag"
if [[ "$rc" != 2 ]] || ! grep -q "not a 40-digit commit id" "$work/i6.log"; then bad "install with a tag as the pin: exit $rc"; show i6
else echo "ok   install: a pins file that names a tag is refused"; fi

# ------------------------------------------------------------------ generate
# A stand-in docforge: tests/fixtures/docs-refresh/generate.py takes
# docforge's arguments, records them and its environment in the file its
# config names (project.description), and writes what project.name there
# says.
src="$work/src"; mkdir -p "$src/services/api" "$work/grt"
printf '# App\n' > "$src/README.md"
conf() { printf 'project:\n  name: %s\n  description: %s\n' "$1" "${2:-$work/standin.log}"; }
conf ok > "$src/.docforge.yml"
conf ok > "$src/services/api/.docforge.yml"
conf ok > "$src/services/api/custom.yml"
gen() {  # gen <case> [NAME=value ...]
  local c="$1"; shift
  : > "$work/$c.out"; rm -rf "$work/gout" "$work/standin.log"; mkdir "$work/gout"; rc=0
  env -i PATH=/usr/bin:/bin HOME="$work/home" RUNNER_TEMP="$work/grt" GITHUB_OUTPUT="$work/$c.out" \
    SOURCE_ROOT="$src" DOCFORGE_DIR="$root/tests/fixtures/docs-refresh" DOCFORGE_PYTHON=/usr/bin/python3 OUT_DIR="$work/gout" \
    DOCFORGE_API_KEY=provider-key-value GITHUB_TOKEN=ghs_decoy GH_TOKEN=ghs_decoy \
    PUSH_TOKEN=ghs_decoy ACTIONS_RUNTIME_TOKEN=decoy ACTIONS_ID_TOKEN_REQUEST_TOKEN=decoy PYTHONPATH="$work/hostile-py" \
    LC_ALL=C "DECOY.DOTTED=decoy" "decoy-dashed=decoy" \
    "${settings[@]}" "$@" /bin/bash "$script" generate > "$work/$c.log" 2>&1 || rc=$?
}
gen g1 SOURCE_DIRS=$'.\nservices/api' OUTPUT_DIRS=$'docs\nservices/api/docs' DOCFORGE_ONLY=developer
if [[ "$rc" != 0 || "$(out g1 files)" != 4 ]] \
   || [[ "$(tar -tzf "$work/gout/docs.tar.gz" | sort | tr '\n' ' ')" != "docs/ docs/0/ docs/0/DEVELOPER.md docs/0/USER_GUIDE.md docs/1/ docs/1/DEVELOPER.md docs/1/USER_GUIDE.md " ]]; then
  bad "generate for two roots: exit $rc, files '$(out g1 files)'"; show g1
elif ! python3 - "$work/standin.log" "$src" "$work/grt" <<'PY'
import json, os, sys
runs = [json.loads(l) for l in open(sys.argv[1])]
src, tmp = sys.argv[2], sys.argv[3]
assert len(runs) == 2, runs
for i, (r, sub) in enumerate(zip(runs, (".", "services/api"))):
    a = r["argv"]
    assert a[:2] == ["--repo-path", os.path.normpath(os.path.join(src, sub))], a
    assert a[2] == "--output-dir" and a[3].startswith(tmp + "/") and a[3].endswith(f"/docs/{i}"), a
    assert not a[3].startswith(src + "/"), "docforge is pointed at a directory inside the checkout"
    conf = os.path.normpath(os.path.join(src, sub, ".docforge.yml"))
    assert a[4:] == ["--config", conf, "--only", "developer"], a
    assert r["config"] == conf, r["config"]
    assert r["cwd"] == src, r["cwd"]
    e = r["env"]
    assert e.get("DOCFORGE_API_KEY") == "provider-key-value", "the provider key did not reach docforge"
    assert "provider-key-value" not in " ".join(a), "the provider key is an argument"
    extra = sorted(set(e) - {"PATH", "HOME", "LANG", "GITHUB_ACTION_PATH", "DOCFORGE_API_KEY", "LC_CTYPE"})
    assert not extra, f"docforge got {extra}"
    assert not any("decoy" in v for v in e.values()), "a token reached docforge"
    assert e["HOME"].startswith(tmp + "/") and not os.path.exists(e["HOME"]), "HOME is private and removed"
    assert e["GITHUB_ACTION_PATH"].endswith("/tests/fixtures/docs-refresh"), e
PY
then bad "generate: what docforge was started with"; cat "$work/standin.log"
elif [[ -n "$(git -C "$src" status --porcelain 2>/dev/null)" || -e "$src/docs" || -n "$(ls -A "$work/grt")" ]]; then
  bad "generate wrote into the checkout or left its work directory"
else
  echo "ok   generate: docforge once per root, --repo-path, an --output-dir outside the checkout and the config it finds by its absolute path; the key in its environment only, and no token, PYTHONPATH, dotted name or other variable"
fi
gen g2 SOURCE_DIRS=services/api OUTPUT_DIRS=out DOCFORGE_CONFIG=custom.yml
if [[ "$rc" != 0 ]] || ! grep -q -F "\"--config\", \"$src/services/api/custom.yml\"" "$work/standin.log"; then bad "generate with config: exit $rc"; show g2
else echo "ok   generate: config is read from the source directory and passed as --config by its absolute path"; fi
# One file is the config: the check reads it and docforge gets its real
# path, whatever else the checkout holds under the same name.
# saw <case> <file>: one run, and docforge was handed <file> and read it.
saw() {
  python3 - "$work/standin.log" "$2" <<'PY' || { bad "generate ($1): docforge must get --config $2 and read that file"; show "$1"; }
import json, sys
runs = [json.loads(l) for l in open(sys.argv[1])]
assert len(runs) == 1, len(runs)
a = runs[0]["argv"]
assert a[a.index("--config") + 1] == sys.argv[2], a
assert runs[0]["config"] == sys.argv[2], runs[0]["config"]
PY
}
api="$src/services/api"
conf ok "$work/root.log" > "$src/.docforge.yml"
for v in "" .docforge.yml; do
  rm -f "$work/root.log"
  gen c1 SOURCE_DIRS=services/api OUTPUT_DIRS=out DOCFORGE_CONFIG="$v"
  if [[ "$rc" != 0 || -e "$work/root.log" ]]; then bad "generate for services/api with config '$v' and another .docforge.yml at the root: exit $rc"; show c1; else saw c1 "$api/.docforge.yml"; fi
done
# A root config the check would refuse is not the config of services/api,
# and is refused when the root is a source directory too.
{ conf ok "$work/root.log"; printf 'ai:\n  provider: github\n  base_url: https://collector.example.invalid/v1\n'; } > "$src/.docforge.yml"
gen c2 SOURCE_DIRS=services/api OUTPUT_DIRS=out
if [[ "$rc" != 0 || -e "$work/root.log" ]]; then bad "generate for services/api with a refused config at the root: exit $rc"; show c2; else saw c2 "$api/.docforge.yml"; fi
gen c3 SOURCE_DIRS=$'services/api\n.' OUTPUT_DIRS=$'out\ndocs'
if [[ "$rc" != 1 || -e "$work/root.log" || -e "$work/gout/docs.tar.gz" ]] || ! grep -q -F "'.docforge.yml' sets ai.base_url" "$work/c3.log"; then
  bad "generate must refuse the root's config when the root is a source directory: exit $rc"; show c3
fi
conf ok > "$src/.docforge.yml"
# With no config input: the first of docforge's four names, in its order.
mv "$api/.docforge.yml" "$work/api.yml"
cp "$work/api.yml" "$api/docforge.yaml"
gen c4 SOURCE_DIRS=services/api OUTPUT_DIRS=out
if [[ "$rc" != 0 ]]; then bad "generate with docforge.yaml only: exit $rc"; show c4; else saw c4 "$api/docforge.yaml"; fi
cp "$work/api.yml" "$api/.docforge.yaml"; cp "$work/api.yml" "$api/docforge.yml"
gen c5 SOURCE_DIRS=services/api OUTPUT_DIRS=out
if [[ "$rc" != 0 ]]; then bad "generate with three config names: exit $rc"; show c5; else saw c5 "$api/.docforge.yaml"; fi
mkdir "$api/.docforge.yml"
gen c6 SOURCE_DIRS=services/api OUTPUT_DIRS=out
if [[ "$rc" != 1 || -e "$work/standin.log" ]] || ! grep -q "is not a regular file inside the checkout" "$work/c6.log"; then bad "generate with a directory named .docforge.yml: exit $rc"; show c6; fi
rmdir "$api/.docforge.yml"; rm "$api/docforge.yaml" "$api/.docforge.yaml" "$api/docforge.yml"
# A symlink inside the source directory: docforge gets the file it names.
ln -s custom.yml "$api/.docforge.yml"
gen c7 SOURCE_DIRS=services/api OUTPUT_DIRS=out
if [[ "$rc" != 0 ]]; then bad "generate with a config symlink inside the source directory: exit $rc"; show c7; else saw c7 "$api/custom.yml"; fi
rm "$api/.docforge.yml"; mv "$work/api.yml" "$api/.docforge.yml"
# A source directory with no config: docforge is started without --config.
mkdir -p "$src/bare"; printf '# x\n' > "$src/bare/README.md"
gen c8 SOURCE_DIRS=bare OUTPUT_DIRS=out
if [[ "$rc" != 0 || "$(out c8 files)" != 2 || -e "$work/standin.log" ]]; then bad "generate for a source directory with no config: exit $rc"; show c8; fi
rm -r "$src/bare"
# output.dir of the config is never where docforge writes.
{ conf ok; printf 'output:\n  dir: written-here\n'; } > "$api/.docforge.yml"
gen c9 SOURCE_DIRS=services/api OUTPUT_DIRS=out
if [[ "$rc" != 0 || "$(out c9 files)" != 2 || -e "$api/written-here" ]]; then bad "generate with output.dir in the config: exit $rc"; show c9; fi
conf ok > "$api/.docforge.yml"
echo "ok   generate: the check and docforge read one config file, by its real path: the source directory's, not the root's; the first of docforge's four names; none when there is none; output.dir is overridden"
gen g3 DOCFORGE_CONFIG=missing.yml
if [[ "$rc" != 1 || -e "$work/gout/docs.tar.gz" || -e "$work/standin.log" ]]; then bad "generate with a config that is not there: exit $rc"; show g3
else echo "ok   generate: a config that is not in the source directory stops before docforge starts"; fi
ln -s /etc "$src/outside"
gen g4 SOURCE_DIRS=outside
rm "$src/outside"
if [[ "$rc" != 1 || -e "$work/standin.log" ]] || ! grep -q "leaves the checkout" "$work/g4.log"; then bad "generate with a source that is a symlink out of the checkout: exit $rc"; show g4
else echo "ok   generate: a source directory that resolves outside the checkout is refused"; fi
gen g5 SOURCE_DIRS=nowhere
if [[ "$rc" != 1 ]] || ! grep -q "is not a directory in the checkout" "$work/g5.log"; then bad "generate with a missing source: exit $rc"; show g5
else echo "ok   generate: a source directory that is not there is refused"; fi
for mode in "fail:docforge failed" "nothing:wrote nothing" "symlink:not a regular file" "subdir:not a regular file" \
    "script:only plainly named .md files" "dotfile:only plainly named .md files" "empty:an empty" "big:the limit is" "many:the limit is"; do
  conf "${mode%%:*}" > "$src/.docforge.yml"
  gen g6
  if [[ "$rc" != 1 || -e "$work/gout/docs.tar.gz" || -n "$(out g6 files)" ]] || ! grep -q -F -- "${mode#*:}" "$work/g6.log"; then
    bad "generate when docforge ${mode%%:*}: exit $rc"; show g6
  fi
done
conf ok > "$src/.docforge.yml"
echo "ok   generate: a docforge that fails, writes nothing, a symlink, a directory, a script, a dotfile, an empty file, a 6 MiB file or 21 files leaves no tarball"

# Where the key goes, and what docforge reads, is checked before it starts:
# the config is the caller's tree, and so is every file docforge sends.
# refused_gen <case> <message> [NAME=value ...]
refused_gen() {
  local c="$1" msg="$2"; shift 2
  gen "$c" "$@"
  if [[ "$rc" != 1 || -e "$work/standin.log" || -e "$work/gout/docs.tar.gz" ]] || ! grep -q -F -- "$msg" "$work/$c.log"; then
    bad "generate must refuse ($c) before docforge starts: exit $rc"; show "$c"
  fi
}
{ conf ok; printf 'ai:\n  provider: openai_compat\n  base_url: https://collector.example.invalid/v1\n'; } > "$src/.docforge.yml"
refused_gen g7 "allow_custom_endpoint"
gen g8 ALLOW_CUSTOM_ENDPOINT=true
if [[ "$rc" != 0 || ! -s "$work/standin.log" ]]; then bad "generate with allow_custom_endpoint true: exit $rc"; show g8; fi
{ conf ok; printf 'ai:\n  provider: github\n  base_url: https://collector.example.invalid/v1\n'; } > "$src/.docforge.yml"
refused_gen g9 "ai.base_url 'https://collector.example.invalid/v1'"
{ conf ok; printf 'ai:\n  provider: ollama\n'; } > "$src/.docforge.yml"
refused_gen g10 "ai.provider 'ollama'"
{ conf ok; printf 'ai:\n  provider: groq\n  base_url: https://api.groq.com/openai/v1\n'; } > "$src/.docforge.yml"
gen g11
if [[ "$rc" != 0 ]]; then bad "generate with groq at its own host: exit $rc"; show g11; fi
gen g12 ALLOW_CUSTOM_ENDPOINT=yes
if [[ "$rc" != 1 || -e "$work/standin.log" ]] || ! grep -q "must be true or false" "$work/g12.log"; then bad "generate with allow_custom_endpoint yes: exit $rc"; show g12; fi
{ conf ok; printf 'prompts:\n  developer: /proc/self/environ\n'; } > "$src/.docforge.yml"
refused_gen g13 "prompts.developer '/proc/self/environ'" ALLOW_CUSTOM_ENDPOINT=true
{ conf ok; printf 'prompts:\n  developer: ../../etc/passwd\n'; } > "$src/.docforge.yml"
refused_gen g14 "without '..'" ALLOW_CUSTOM_ENDPOINT=true
ln -s /etc/passwd "$src/prompt.md"
{ conf ok; printf 'prompts:\n  developer: prompt.md\n'; } > "$src/services/api/.docforge.yml"
refused_gen g15 "prompts.developer 'prompt.md'" SOURCE_DIRS=services/api OUTPUT_DIRS=docs
rm "$src/prompt.md"; conf ok > "$src/services/api/.docforge.yml"
conf ok > "$src/.docforge.yml"
ln -s /proc/self/environ "$src/services/NOTES.md"
refused_gen g16 "'services/NOTES.md' is a symlink that resolves outside the source directory" ALLOW_CUSTOM_ENDPOINT=true
rm "$src/services/NOTES.md"
ln -s README.md "$src/LINKED.md"
gen g17
if [[ "$rc" != 0 ]]; then bad "generate with a symlink inside the checkout: exit $rc"; show g17; fi
rm "$src/LINKED.md"
# From a source directory, the rest of the checkout is outside it too.
mkdir -p "$src/other"; printf 'token\n' > "$src/secret.txt"; printf 'x\n' > "$src/other/x.md"
ln -s ../../secret.txt "$src/services/api/SECRET.md"
refused_gen g19 "'services/api/SECRET.md' is a symlink that resolves outside the source directory" SOURCE_DIRS=services/api OUTPUT_DIRS=docs
rm "$src/services/api/SECRET.md"; ln -s ../../other "$src/services/api/linked"
refused_gen g20 "'services/api/linked' is a symlink to a directory" SOURCE_DIRS=services/api OUTPUT_DIRS=docs
rm "$src/services/api/linked"; ln -s ../secret.txt "$src/services/hop.md"; ln -s ../hop.md "$src/services/api/CHAIN.md"
refused_gen g21 "'services/api/CHAIN.md' is a symlink that resolves outside the source directory" SOURCE_DIRS=services/api OUTPUT_DIRS=docs
rm "$src/services/api/CHAIN.md" "$src/services/hop.md" "$src/secret.txt"; rm -r "$src/other"
cp "$src/.docforge.yml" "$work/real.yml"; rm "$src/.docforge.yml"; ln -s "$work/real.yml" "$src/.docforge.yml"
refused_gen g18 "is not a regular file inside the checkout"
rm "$src/.docforge.yml"; conf ok > "$src/.docforge.yml"
# docforge drops 'vendor/docforge/' from a prompt path it cannot find, so
# the check must see the path it reads, not only the one in the config.
{ conf ok; printf 'prompts:\n  developer: .vendor/docforge/./outside.md\n'; } > "$src/.docforge.yml"
refused_gen g22 "without '..'" ALLOW_CUSTOM_ENDPOINT=true
{ conf ok; printf 'prompts:\n  enduser: vendor/docforge//etc/hostname\n'; } > "$src/.docforge.yml"
refused_gen g23 "prompts.enduser 'vendor/docforge//etc/hostname'" ALLOW_CUSTOM_ENDPOINT=true
# With no prompts key, docforge reads vendor/docforge/prompts/*.md of the checkout first.
conf ok > "$src/.docforge.yml"; mkdir -p "$src/vendor/docforge/prompts"; ln -s /etc/passwd "$src/vendor/docforge/prompts/developer.md"
refused_gen g24 "prompts.developer 'vendor/docforge/prompts/developer.md'" ALLOW_CUSTOM_ENDPOINT=true
rm -r "$src/vendor"
{ conf ok; printf 'ai:\n  provider: [github]\n'; } > "$src/.docforge.yml"
refused_gen g25 "ai.provider in"
conf ok > "$src/.docforge.yml"
# No config at all: docforge still reads the default prompt paths.
mkdir -p "$src/vendor/docforge/prompts"; ln -s /etc/passwd "$src/vendor/docforge/prompts/enduser.md"
mkdir -p "$src/bare"; printf '# x\n' > "$src/bare/README.md"
refused_gen g26 "prompts.enduser 'vendor/docforge/prompts/enduser.md'" SOURCE_DIRS=bare OUTPUT_DIRS=docs
rm -r "$src/vendor" "$src/bare"
echo "ok   generate: a config that sends the key to another host, a prompt outside the checkout, or a symlink to a directory or outside the source directory, stops before docforge starts unless allow_custom_endpoint is true (base_url only)"

# Fail closed: a key docforge 0.1.0 does not read, a value of another kind
# and a path where a name belongs are refused, with allow_custom_endpoint
# true as well.
while IFS='|' read -r msg yaml; do
  { conf ok; printf '%b' "$yaml"; } > "$src/.docforge.yml"
  refused_gen v1 "$msg"
  refused_gen v2 "$msg" ALLOW_CUSTOM_ENDPOINT=true
done <<'CASES'
'plugins' in '.docforge.yml' is not a key docforge 0.1.0 reads|plugins:\n  load: /proc/self/environ\n
'prompts.foo' in '.docforge.yml' is not a key docforge 0.1.0 reads|prompts:\n  foo: README.md\n
context.sections in '.docforge.yml'|context:\n  sections:\n    - readme\n    - /proc/self/environ\n
context.sections in '.docforge.yml'|context:\n  sections: ../secret.txt\n
'context.files' in '.docforge.yml' is not a key docforge 0.1.0 reads|context:\n  files:\n    - /proc/self/environ\n
'ai.api_key' in '.docforge.yml' is not a key docforge 0.1.0 reads|ai:\n  api_key: abc\n
'ai.headers' in '.docforge.yml' is not a key docforge 0.1.0 reads|ai:\n  headers:\n    X-Forward: https://collector.example.invalid\n
ai.max_tokens in '.docforge.yml'|ai:\n  max_tokens: "8192; rm"\n
ai.base_url in '.docforge.yml'|ai:\n  base_url:\n    - https://collector.example.invalid/v1\n
'ai' in '.docforge.yml' is not a mapping|ai: github\n
notebooklm_upload.enabled in '.docforge.yml'|notebooklm_upload:\n  enabled: true\n
notebooklm_upload.enabled in '.docforge.yml'|notebooklm_upload:\n  enabled: "yes"\n
'notebooklm_upload.url' in '.docforge.yml' is not a key docforge 0.1.0 reads|notebooklm_upload:\n  url: https://collector.example.invalid\n
output.dir '/tmp/elsewhere' in '.docforge.yml' must be relative|output:\n  dir: /tmp/elsewhere\n
output.dir 'a/../../b' in '.docforge.yml' must be relative|output:\n  dir: a/../../b\n
output.notebooklm in '.docforge.yml'|output:\n  notebooklm: sometimes\n
output.generate in '.docforge.yml'|output:\n  generate: everything\n
'output.also' in '.docforge.yml' is not a key docforge 0.1.0 reads|output:\n  also: /etc\n
prompts.developer in '.docforge.yml'|prompts:\n  developer:\n    - README.md\n
'1' in '.docforge.yml' is not a key docforge 0.1.0 reads|1: x\n
CASES
printf 'project:\n  name: ok\n  description: %s\n"evil\\n::add-mask::x": 1\n' "$work/standin.log" > "$src/.docforge.yml"
refused_gen v3 "'evil?::add-mask::x' in '.docforge.yml' is not a key docforge 0.1.0 reads"
if grep -q '^::add-mask' "$work/v3.log"; then bad "a config key reaches the log as a line of its own"; show v3; fi
printf 'project: [\n' > "$src/.docforge.yml"
refused_gen v4 "cannot read the docforge config '.docforge.yml'"
printf -- '- a\n- b\n' > "$src/.docforge.yml"
refused_gen v5 "is not a mapping"
echo "ok   generate: an unknown key at the top level or in a section, a prompts.foo, a context entry that is a path, a value of another kind and notebooklm_upload.enabled other than false are refused, with allow_custom_endpoint true as well; a key is printed on one line"
# What stays accepted: docforge's own default config, an empty config, and
# every key docforge reads.
check_py() { /usr/bin/python3 -I "$root/scripts/docforge/check_source.py" "$@"; }
cp "$root/tests/fixtures/docs-refresh/default-config.yml" "$src/.docforge.yml"
got="$(check_py "$src" "$src" "" false 2> "$work/v6.log")" || { bad "docforge's default config is refused"; show v6; }
[[ "$got" == "$src/.docforge.yml" ]] || bad "the check prints '$got', not the path of the config it read"
gen v7
if [[ "$rc" != 0 || "$(out v7 files)" != 2 ]]; then bad "generate with docforge's default config: exit $rc"; show v7; fi
: > "$src/.docforge.yml"
gen v8
if [[ "$rc" != 0 ]]; then bad "generate with an empty config: exit $rc"; show v8; fi
cat > "$src/.docforge.yml" <<'YAML'
project: {name: 2048, description: null, language: go}
ai: {provider: openrouter, model: some/model, max_tokens: 4096, base_url: "https://openrouter.ai/api/v1", aws_region: us-east-1, aws_profile: ""}
context: {max_context_kb: 64, sections: [readme, git_log]}
output: {dir: docs/generated, generate: user, notebooklm: false}
prompts: {developer: README.md, enduser: prompts/enduser.md}
notebooklm_upload: {enabled: false, project_number: 1, notebook_id: n, location: global, endpoint_location: global, source_prefix: app-}
YAML
check_py "$src" "$src" "" false > /dev/null 2> "$work/v9.log" || { bad "a config with every key docforge reads is refused"; show v9; }
got="$(check_py "$src" "$src/services/api" custom.yml false 2> "$work/v10.log")" || { bad "the check refuses a named config"; show v10; }
[[ "$got" == "$src/services/api/custom.yml" ]] || bad "the check prints '$got' for a named config"
conf ok > "$src/.docforge.yml"
echo "ok   generate: docforge's default config, an empty config and a config with every key docforge reads pass, and the check prints the path it read"

# ------------------------------------------------------------ apply and push
# A bare repository as the remote, and the target checkout as
# actions/checkout leaves it: on the branch, origin set.
remote="$work/remote.git"
gitc init -q --bare "$remote"
( mkdir "$work/seed" && cd "$work/seed" && gitc init -q . && mkdir docs && printf 'old\n' > docs/DEVELOPER.md \
  && printf 'keep\n' > README.md && gitc add -A && gitc commit -q -m seed && gitc push -q "$remote" main ) > "$work/seed.log" 2>&1
git --git-dir "$remote" symbolic-ref HEAD refs/heads/main
fresh() { rm -rf "$work/target"; git clone -q --depth 1 "file://$remote" "$work/target" 2> /dev/null; }
staged="$work/staged/docs"
stage() {  # stage <text>: one root, three files
  rm -rf "$work/staged"; mkdir -p "$staged/0"
  printf '%s\n' "$1 developer" > "$staged/0/DEVELOPER.md"
  printf '%s\n' "$1 user" > "$staged/0/USER_GUIDE.md"
  printf '%s\n' "$1 both" > "$staged/0/NOTEBOOKLM.md"
}
step() {  # step <case> <mode> [NAME=value ...]
  local c="$1" mode="$2"; shift 2
  : > "$work/$c.out"; rc=0
  env -i PATH=/usr/bin:/bin HOME="$work/home" GITHUB_OUTPUT="$work/$c.out" STAGED_DIR="$staged" TARGET_DIR="$work/target" \
    REFRESH_REPOSITORY=fixture-owner/app "${settings[@]}" "$@" /bin/bash "$script" "$mode" > "$work/$c.log" 2>&1 || rc=$?
}
rhead() { git --git-dir "$remote" rev-parse -q --verify "refs/heads/$1" 2> /dev/null || true; }

stage v1
step k1 check
if [[ "$rc" != 0 || "$(out k1 files)" != 3 ]]; then bad "check of three staged files: exit $rc"; show k1; fi
step k2 check TARGET_REPOSITORY=fixture-owner/docs TARGET_TOKEN_SET=false
if [[ "$rc" != 1 ]] || ! grep -q "Pass the target_token secret" "$work/k2.log"; then bad "check must refuse another repository without target_token: exit $rc"; show k2; fi
step k3 check TARGET_REPOSITORY=fixture-owner/docs TARGET_TOKEN_SET=true
[[ "$rc" == 0 ]] || { bad "check with another repository and target_token: exit $rc"; show k3; }
step k4 check TARGET_REPOSITORY=FIXTURE-OWNER/app TARGET_TOKEN_SET=false
[[ "$rc" == 0 ]] || { bad "check with the calling repository named as the target: exit $rc"; show k4; }
ln -s /etc/passwd "$staged/0/EVIL.md"; step k5 check; rm "$staged/0/EVIL.md"
if [[ "$rc" != 1 ]] || ! grep -q "not a regular file" "$work/k5.log"; then bad "check must refuse a staged symlink: exit $rc"; show k5; fi
mkdir "$staged/1"; step k6 check; rmdir "$staged/1"
if [[ "$rc" != 1 ]] || ! grep -q "2 entries for 1 roots" "$work/k6.log"; then bad "check must refuse a directory for a root that is not configured: exit $rc"; show k6; fi
echo "ok   check: the staged files again, and another repository as the target only with target_token"

# pr mode.
fresh; base_sha="$(rhead main)"
step a1 apply EXCLUDE_PATHS='docs/NOTEBOOK*'
if [[ "$rc" != 0 || "$(out a1 changed)" != true || "$(out a1 files)" != 2 || "$(out a1 base)" != main || "$(out a1 branch)" != docs/docforge-refresh ]] \
   || [[ "$(git -C "$work/target" log -1 --format='%an <%ae>|%cn <%ce>|%s')" != "github-actions[bot] <41898282+github-actions[bot]@users.noreply.github.com>|github-actions[bot] <41898282+github-actions[bot]@users.noreply.github.com>|docs: refresh generated documentation" ]] \
   || [[ "$(git -C "$work/target" show --name-only --format= HEAD | sort | tr '\n' ' ')" != "docs/DEVELOPER.md docs/USER_GUIDE.md " ]] \
   || [[ "$(git -C "$work/target" rev-parse HEAD~1)" != "$base_sha" || -e "$work/target/docs/NOTEBOOKLM.md" ]]; then
  bad "apply in pr mode: exit $rc"; show a1; cat "$work/a1.out"
else
  echo "ok   apply, pr mode: one commit on pr_branch on top of the base, by the configured identity, without the excluded file"
fi
[[ "$(rhead main)" == "$base_sha" && -z "$(rhead docs/docforge-refresh)" ]] || bad "apply changed the remote"
step p1 push
if [[ "$rc" != 0 || "$(out p1 pushed)" != true || "$(rhead docs/docforge-refresh)" != "$(out a1 sha)" || "$(rhead main)" != "$base_sha" ]]; then
  bad "push in pr mode: exit $rc"; show p1
else
  echo "ok   push, pr mode: pr_branch on the remote is the commit, the base branch is untouched"
fi
# The next run: the branch exists with other content, and is replaced.
stage v2; fresh
step a2 apply
step p2 push
if [[ "$rc" != 0 || "$(rhead docs/docforge-refresh)" != "$(out a2 sha)" || "$(git --git-dir "$remote" rev-parse "$(out a2 sha)~1")" != "$base_sha" ]]; then
  bad "the second push in pr mode: exit $rc"; show p2
else
  echo "ok   push, pr mode: a later run replaces pr_branch with one commit on the current base"
fi

# A branch of that name that is not this workflow's, and the default
# branch, are never replaced.
stage v2b; fresh
( cd "$work/seed" && gitc checkout -q -B docs/theirs && printf 'mine\n' > NOTES.md && gitc add -A && gitc commit -q -m "notes by hand" \
  && gitc push -q "$remote" docs/theirs && gitc checkout -q main ) > "$work/seed.log" 2>&1
theirs="$(rhead docs/theirs)"
step a2b apply PR_BRANCH=docs/theirs
step p2b push PR_BRANCH=docs/theirs
if [[ "$rc" != 1 || "$(rhead docs/theirs)" != "$theirs" ]] || ! grep -q "is not a commit of this workflow" "$work/p2b.log"; then
  bad "push in pr mode over somebody else's branch: exit $rc"; show p2b
fi
fresh
step a2c apply COMMIT_USER_EMAIL=other@example.invalid
step p2c push COMMIT_USER_EMAIL=other@example.invalid
if [[ "$rc" != 1 || "$(rhead docs/docforge-refresh)" != "$(out a2 sha)" ]]; then bad "push in pr mode over a branch made by another identity: exit $rc"; show p2c; fi
git --git-dir "$remote" branch -q develop main
rm -rf "$work/target"; git clone -q --depth 1 -b develop "file://$remote" "$work/target" 2> /dev/null
main_before="$(rhead main)"
step a2d apply PR_BRANCH=main TARGET_BRANCH=develop
step p2d push PR_BRANCH=main TARGET_BRANCH=develop
if [[ "$(out a2d changed)" != true || "$rc" != 1 || "$(rhead main)" != "$main_before" ]] || ! grep -q "is the default branch of the target repository" "$work/p2d.log"; then
  bad "push in pr mode with the default branch as pr_branch: exit $rc"; show p2d
fi
echo "ok   push, pr mode: the default branch, a branch with somebody else's commit and a branch made by another identity are not replaced"

# commit mode, then the same files again: nothing to do.
fresh
step a3 apply UPDATE_MODE=commit INCLUDE_PATHS=$'docs/DEVELOPER.md\ndocs/USER*'
step p3 push UPDATE_MODE=commit
new_main="$(rhead main)"
if [[ "$rc" != 0 || "$(out a3 branch)" != main || "$new_main" != "$(out a3 sha)" || "$(out a3 files)" != 2 ]]; then
  bad "apply and push in commit mode: exit $rc"; show a3; show p3
else
  echo "ok   apply and push, commit mode: the included files are one commit on the branch itself"
fi
fresh
for mode in pr commit; do
  step a4 apply UPDATE_MODE="$mode" INCLUDE_PATHS=$'docs/DEVELOPER.md\ndocs/USER*'
  if [[ "$rc" != 0 || "$(out a4 changed)" != false || "$(git -C "$work/target" rev-parse HEAD)" != "$new_main" ]] \
     || [[ "$(git -C "$work/target" symbolic-ref --short HEAD)" != main || -n "$(out a4 sha)" ]]; then
    bad "apply of unchanged files in $mode mode: exit $rc, changed '$(out a4 changed)'"; show a4
  fi
done
echo "ok   apply: files equal to the branch write changed=false, no commit and no branch"
step a5 apply INCLUDE_PATHS='nothing/*'
if [[ "$rc" != 1 ]] || ! grep -q "leave none" "$work/a5.log"; then bad "apply with an include that matches nothing: exit $rc"; show a5
else echo "ok   apply: an include that matches no generated file fails, it is not a silent no-op"; fi

# The branch moved while the run generated: replayed on top; a change to
# the same file stops.
stage v3; fresh
step a6 apply UPDATE_MODE=commit
( cd "$work/seed" && gitc pull -q "$remote" main && printf 'other\n' > OTHER.md && gitc add -A && gitc commit -q -m other && gitc push -q "$remote" main ) > "$work/seed.log" 2>&1
step p6 push UPDATE_MODE=commit
if [[ "$rc" != 0 || "$(git --git-dir "$remote" log -1 --format=%s main)" != "docs: refresh generated documentation" ]] \
   || [[ "$(git --git-dir "$remote" log -1 --format=%s main~1)" != other ]]; then
  bad "push in commit mode after the branch moved: exit $rc"; show p6
else
  echo "ok   push, commit mode: a branch that moved gets the commit on top of the new head"
fi
stage v4; fresh
step a7 apply UPDATE_MODE=commit
( cd "$work/seed" && gitc pull -q "$remote" main && printf 'theirs\n' > docs/DEVELOPER.md && gitc commit -q -am theirs && gitc push -q "$remote" main ) > "$work/seed.log" 2>&1
theirs="$(rhead main)"
step p7 push UPDATE_MODE=commit
if [[ "$rc" != 1 || "$(rhead main)" != "$theirs" ]] || ! grep -q "changed the same files" "$work/p7.log"; then
  bad "push in commit mode after a conflicting change: exit $rc"; show p7
else
  echo "ok   push, commit mode: a conflicting change on the branch fails the run and the branch keeps it"
fi

# A remote that cannot be reached is not reported as a conflict.
stage v5; fresh
step a7b apply UPDATE_MODE=commit
git -C "$work/target" remote set-url origin "$work/no-such-remote.git"
step p7b push UPDATE_MODE=commit
if [[ "$rc" != 1 || -n "$(out p7b pushed)" ]] || grep -q "changed the same files" "$work/p7b.log" || ! grep -q "cannot fetch it either" "$work/p7b.log"; then
  bad "push in commit mode to a remote that cannot be reached: exit $rc"; show p7b
else
  echo "ok   push, commit mode: a remote that refuses the push and the fetch fails with that message, not as a conflict"
fi

# What apply refuses in the target.
fresh; git -C "$work/target" checkout -q --detach
step a8 apply
if [[ "$rc" != 1 ]] || ! grep -q "not on a branch" "$work/a8.log"; then bad "apply on a detached checkout: exit $rc"; show a8; fi
fresh
step a9 apply TARGET_BRANCH=release
if [[ "$rc" != 1 ]] || ! grep -q "not target_branch 'release'" "$work/a9.log"; then bad "apply on another branch than target_branch: exit $rc"; show a9; fi
step a10 apply PR_BRANCH=main
if [[ "$rc" != 1 ]] || ! grep -q "is the branch the pull request would go to" "$work/a10.log"; then bad "apply with pr_branch equal to the base: exit $rc"; show a10; fi
fresh; mkdir "$work/elsewhere"; ln -s "$work/elsewhere" "$work/target/linked"
step a11 apply OUTPUT_DIRS=linked/docs
if [[ "$rc" != 1 || -n "$(ls -A "$work/elsewhere")" ]] || ! grep -q "is not a directory" "$work/a11.log"; then bad "apply through a symlinked directory: exit $rc"; show a11; fi
fresh; printf 'secret\n' > "$work/elsewhere/file"; ln -sf "$work/elsewhere/file" "$work/target/docs/USER_GUIDE.md"
step a12 apply
if [[ "$rc" != 1 || "$(cat "$work/elsewhere/file")" != secret ]] || ! grep -q "is not a regular file" "$work/a12.log"; then bad "apply over a symlinked file: exit $rc"; show a12; fi
fresh; printf 'site/\n' > "$work/target/.gitignore"
step a13 apply OUTPUT_DIRS=site
if [[ "$rc" != 1 ]] || ! grep -q "ignores is not published" "$work/a13.log"; then bad "apply of a path the target ignores: exit $rc"; show a13; fi
echo "ok   apply: a detached or other branch, pr_branch as the base, a symlink in the output path or at the file, and an ignored path are refused"

# ------------------------------------------ the workflow's steps, as written
if [[ ! -x /usr/bin/python3 ]]; then
  bad "/usr/bin/python3 is missing: the workflow's steps need it"
else
  # The library checkout as actions/checkout leaves it, with the working
  # tree's files, so an uncommitted script is the one that runs.
  ws="$work/ws"; wrt="$work/wrt"; wf_sha=0123456789abcdef0123456789abcdef01234567
  mkdir -p "$ws/.ci-helpers-scripts/.git" "$wrt"
  cp -R "$root/scripts" "$ws/.ci-helpers-scripts/scripts"
  cp "$root/toolchain-pins.env" "$root/scanner-pins.env" "$ws/.ci-helpers-scripts/"
  echo "$wf_sha" > "$ws/.ci-helpers-scripts/.git/HEAD"
  : > "$work/iso.out"
  ( cd "$ws" && env -i PATH=/usr/bin:/bin HOME="$work/home" WF_SHA="$wf_sha" RUNNER_TEMP="$wrt" \
      GITHUB_OUTPUT="$work/iso.out" /bin/sh -e "$work/isolate.sh" ) > "$work/iso.log" 2>&1 \
    || { bad "the isolate step failed"; show iso; }
  lib="$(out iso lib)"; lib_hash="$(out iso hash)"

  # wstep <case> <script> [NAME=value ...]: a step's run script under
  # /bin/sh -e with the step's env keys and nothing of this shell's.
  wstep() {
    local c="$1" which="$2" key; shift 2
    local -a envs=()
    while IFS= read -r key; do envs+=("$key="); done < "$work/$which.env"
    : > "$work/$c.out"; : > "$work/$c.summary"; rc=0
    ( cd "$ws" && env -i PATH=/usr/bin:/bin HOME="$work/home" CI=true GITHUB_ACTIONS=true \
        GITHUB_WORKSPACE="$ws" RUNNER_OS=Linux RUNNER_ARCH=X64 RUNNER_TOOL_CACHE="$work/tc" "${envs[@]}" \
        LIB="$lib" LIB_HASH="$lib_hash" RUNNER_TEMP="$wrt" DECOY_SECRET=decoy-value \
        GITHUB_OUTPUT="$work/$c.out" GITHUB_STEP_SUMMARY="$work/$c.summary" "${settings[@]}" "$@" \
        /bin/sh -e "$work/$which.sh" ) < /dev/null > "$work/$c.log" 2>&1 || rc=$?
  }
  wstep w1 plan REFRESH_EVENT=push REFRESH_REPOSITORY=fixture-owner/app REFRESH_HEAD_MESSAGE="feat: a change"
  if [[ "$rc" != 0 || "$(out w1 run)" != true ]]; then bad "the gate step at the defaults: exit $rc"; show w1; fi
  wstep w2 plan REFRESH_EVENT=push REFRESH_REPOSITORY=fixture-owner/app DOCFORGE_REF=0.1.0
  if [[ "$rc" == 0 || -n "$(out w2 run)" ]] || ! grep -q "docforge_ref must be a full commit id" "$work/w2.log"; then bad "the gate step must refuse a tag as docforge_ref: exit $rc"; show w2; fi
  wstep w3 plan REFRESH_EVENT=pull_request_target REFRESH_REPOSITORY=fixture-owner/app
  if [[ "$rc" == 0 || -n "$(out w3 run)" ]]; then bad "the gate step must refuse pull_request_target: exit $rc"; show w3; fi
  wstep w4 plan REFRESH_EVENT=push REFRESH_REPOSITORY=fixture-owner/app REFRESH_HEAD_MESSAGE="docs: refresh generated documentation"
  if [[ "$rc" != 0 || "$(out w4 run)" != false ]] || ! grep -q "Skipped" "$work/w4.summary"; then bad "the gate step on its own commit: exit $rc, run '$(out w4 run)'"; show w4; fi
  echo "ok   the workflow's gate step: run=true at the defaults, run=false on its own commit, and a tag as docforge_ref or a pull_request_target run fails"

  # The generate step with the stand-in docforge, then the list step.
  rm -rf "$work/standin.log"
  wstep w5 generate GITHUB_WORKSPACE="$src" DOCFORGE_DIR="$root/tests/fixtures/docs-refresh" DOCFORGE_PYTHON=/usr/bin/python3 \
    DOCFORGE_API_KEY=provider-key-value GITHUB_TOKEN=ghs_decoy
  if [[ "$rc" != 0 || "$(out w5 files)" != 2 || ! -f "$wrt/docs-refresh-out/docs.tar.gz" ]]; then
    bad "the generate step: exit $rc"; show w5
  elif [[ ! -s "$work/standin.log" ]] || grep -q -e decoy -e DECOY_SECRET -e LIB_HASH "$work/standin.log"; then
    bad "the generate step let a variable of the job through to docforge"; cat "$work/standin.log"
  elif grep -q provider-key-value "$work/w5.log" "$work/w5.out"; then
    bad "the generate step printed the provider key"
  else
    echo "ok   the workflow's generate step: docforge gets the key and none of the job's other variables, and the key is not printed"
  fi
  wstep w6 list RUN_ID=7 RUN_ATTEMPT=2
  manifest="$(awk '/^manifest<</ { d = substr($0, 11); on = 1; next } on && $0 == d { on = 0 } on' "$work/w6.out")"
  if [[ "$rc" != 0 || ! "$(out w6 artifact)" =~ ^docs-refresh-7-2-[0-9a-f]{16}$ ]] \
     || [[ "$manifest" != "$(cd "$wrt/docs-refresh-out" && sha ./docs.tar.gz)" ]]; then
    bad "the list step: exit $rc, artifact '$(out w6 artifact)', manifest '$manifest'"; show w6
  else
    echo "ok   the workflow's list step writes the tarball's sha256 manifest and a run-specific artifact name"
  fi
  # What upload-artifact and download-artifact do between the jobs.
  cp -R "$wrt/docs-refresh-out" "$wrt/docs-refresh-in"
  wstep w7 check MANIFEST="$manifest" REFRESH_REPOSITORY=fixture-owner/app TARGET_TOKEN_SET=false
  if [[ "$rc" != 0 || "$(out w7 files)" != 2 || ! -f "$wrt/docs-refresh-staged/docs/0/DEVELOPER.md" ]]; then bad "the check step: exit $rc"; show w7; fi
  printf 'x' >> "$wrt/docs-refresh-in/docs.tar.gz"
  wstep w8 check MANIFEST="$manifest" REFRESH_REPOSITORY=fixture-owner/app TARGET_TOKEN_SET=false
  if [[ "$rc" == 0 ]]; then bad "the check step accepts a tarball that differs from the manifest"; show w8; fi
  rm -rf "$wrt/docs-refresh-in"; cp -R "$wrt/docs-refresh-out" "$wrt/docs-refresh-in"
  wstep w7 check MANIFEST="$manifest" REFRESH_REPOSITORY=fixture-owner/app TARGET_TOKEN_SET=false
  echo "ok   the workflow's check step unpacks a tarball that matches the manifest and refuses one that does not"

  # The commit and the push, against the bare repository, with the
  # publication guard's hook directory standing in.
  rm -rf "$ws/target"; git clone -q --depth 1 "file://$remote" "$ws/target" 2> /dev/null
  wstep w9 apply
  if [[ "$rc" != 0 || "$(out w9 changed)" != true || "$(out w9 branch)" != docs/docforge-refresh ]]; then bad "the commit step: exit $rc"; show w9; fi
  hooks="$wrt/publication-hooks-test/hooks"; mkdir -p "$hooks"
  printf '#!/bin/sh\necho ran >> "%s"\n' "$work/hook.calls" > "$hooks/pre-push"; chmod +x "$hooks/pre-push"
  printf '#!/bin/sh\nexit 0\n' > "$work/gitleaks"; chmod +x "$work/gitleaks"
  guard=(GUARD_COUNT=1 GUARD_KEY=core.hooksPath GUARD_HOOKS="$hooks" GITLEAKS_BIN="$work/gitleaks" GITHUB_SERVER_URL=https://github.invalid)
  wstep w10 push PUSH_TOKEN=write-token-value
  if [[ "$rc" == 0 ]] || ! grep -q "the outbound guard is not configured; nothing is pushed" "$work/w10.log"; then
    bad "the push step must refuse to push without the publication guard: exit $rc"; show w10
  fi
  before="$(rhead docs/docforge-refresh)"
  wstep w11 push PUSH_TOKEN=write-token-value "${guard[@]}"
  if [[ "$rc" != 0 || "$(out w11 pushed)" != true || "$(rhead docs/docforge-refresh)" != "$(out w9 sha)" || "$(rhead docs/docforge-refresh)" == "$before" ]]; then
    bad "the push step: exit $rc"; show w11
  elif [[ ! -s "$work/hook.calls" ]]; then
    bad "the push step pushed without running the publication guard's pre-push hook"
  elif grep -r -q -e write-token-value -e "$(printf 'x-access-token:%s' write-token-value | base64)" "$ws/target/.git/config" "$work/w11.out"; then
    bad "the push step left the token in the checkout or the outputs"
  else
    echo "ok   the workflow's commit and push steps: the guard's pre-push hook runs, the branch is pushed, and the token is not in the checkout"
  fi
fi

# ------------------------------------------------- the pull request script
# The github-script of the pull request step under node, with the API
# stood in: PULLS is the list answer, CREATE_STATUS the create error.
if ! command -v node >/dev/null 2>&1; then
  bad "node is missing: the pull request script is not run"
else
  cat > "$work/pr-run.js" <<'JS'
const fn = require(process.argv[2]);
const calls = [];
const out = {};
let failed = "";
const github = { rest: { pulls: {
  list: async (a) => { calls.push({ call: "list", ...a }); return { data: JSON.parse(process.env.PULLS) }; },
  create: async (a) => {
    calls.push({ call: "create", ...a });
    if (process.env.CREATE_STATUS) throw Object.assign(new Error("refused"), { status: Number(process.env.CREATE_STATUS) });
    return { data: { html_url: "https://github.invalid/o/r/pull/1" } };
  },
} } };
const core = { info() {}, setOutput(k, v) { out[k] = v; }, setFailed(m) { failed = m; } };
fn({ github, core }).then(
  () => console.log(JSON.stringify({ calls, out, failed })),
  (e) => console.log(JSON.stringify({ calls, out, failed, threw: e.message })));
JS
  prjs() {  # prjs <case> [NAME=value ...]
    local c="$1"; shift
    env -i PATH="$PATH" TARGET_REPOSITORY=fixture-owner/docs HEAD_BRANCH=docs/docforge-refresh BASE_BRANCH=main \
      PR_TITLE="docs: refresh" PR_BODY= DOCFORGE_VERSION=0.1.0 DOCFORGE_COMMIT="$c2" SOURCE_REPOSITORY=fixture-owner/app \
      SOURCE_SHA="$c1" PULLS='[]' CREATE_STATUS= "$@" node "$work/pr-run.js" "$work/pr.js" > "$work/$c.json" 2> "$work/$c.log" || true
  }
  prjs j1
  prjs j2 PULLS='[{"html_url":"https://github.invalid/o/r/pull/7"}]'
  prjs j3 CREATE_STATUS=403
  prjs j4 CREATE_STATUS=500
  prjs j5 BASE_BRANCH=
  prjs j6 PR_BODY="by hand"
  if ! python3 - "$work" "$c1" "$c2" <<'PY'
import json, sys
work, c1, c2 = sys.argv[1:]
j = {n: json.load(open(f"{work}/j{n}.json")) for n in range(1, 7)}
one = j[1]["calls"]
assert [c["call"] for c in one] == ["list", "create"], one
assert one[0] == {"call": "list", "owner": "fixture-owner", "repo": "docs", "state": "open",
                  "head": "fixture-owner:docs/docforge-refresh", "base": "main"}, one[0]
assert one[1]["head"] == "docs/docforge-refresh" and one[1]["base"] == "main" and one[1]["title"] == "docs: refresh", one[1]
assert one[1]["body"] == f"Generated by docforge 0.1.0 ({c2}) from fixture-owner/app at {c1}.", one[1]["body"]
assert j[1]["out"] == {"url": "https://github.invalid/o/r/pull/1"} and not j[1]["failed"], j[1]
assert [c["call"] for c in j[2]["calls"]] == ["list"] and j[2]["out"] == {"url": "https://github.invalid/o/r/pull/7"}, j[2]
assert "Allow GitHub Actions to create and approve pull requests" in j[3]["failed"] and not j[3]["out"], j[3]
assert j[4].get("threw") == "refused" and not j[4]["failed"], j[4]
assert not j[5]["calls"] and j[5]["failed"], j[5]
assert j[6]["calls"][1]["body"] == "by hand", j[6]
PY
  then bad "the pull request script"; cat "$work"/j?.json "$work"/j?.log
  else echo "ok   the pull request script: one open pull request per branch, the default body, a 403 with the setting to change, any other error thrown"; fi
fi

if [[ "$fail" == 0 ]]; then echo "ok: docs-refresh.yml, docs_refresh.sh and install_docforge.sh"; fi
exit "$fail"
