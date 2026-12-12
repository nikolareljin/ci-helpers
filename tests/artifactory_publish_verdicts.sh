#!/usr/bin/env bash
# SCRIPT: artifactory_publish_verdicts.sh
# DESCRIPTION: artifactory-publish.yml, scripts/artifactory_publish.sh and
#              scripts/artifactory_api.py, as the workflow runs them.
#              The wiring: two jobs with `contents: read`, the secrets read
#              by one step that dry_run skips, no expression in a run
#              script, no caller checkout in the publish job.
#              stage: the files a pattern matches and their manifest; no
#              match, an absolute or `..` pattern, a folder, a symlink, two
#              files with one name, a bad name and a file over the cap are
#              refused.
#              plan: a changed manifest or file, a plain-http or user-info
#              URL, a bad repository or target path are refused before
#              Artifactory is asked; a file that exists is refused unless
#              allow_overwrite; a server that wants a credential is noted.
#              publish against tests/artifactory_stub.py: the files arrive
#              by checksum deploy and read back; a second publish is refused
#              before any PUT; overwrite, a wrong token, basic auth, two
#              credentials and none. A 5xx, a redirect, a non-JSON answer,
#              JSON nested past the parser's limit
#              and a lost answer to an upload are sent once and reported as
#              unsure; a 429 is waited out; a read-back of other bytes
#              fails. build_info: the build-info is PUT once, after every
#              file is read back, with each file's sha256 and sha1; a bad
#              name, number or URL is refused before anything is sent; a
#              5xx or a lost answer to it is sent once and reported as
#              unsure; a failed upload sends none; none without the input.
#              The credential is in no log.
#              The workflow's own steps, as written, through the isolate
#              step's copy of the library and the clean environment.
#              No real Artifactory is contacted.
# USAGE: bash tests/artifactory_publish_verdicts.sh
# NEEDS: python3 with PyYAML.
# ----------------------------------------------------
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
script="$root/scripts/artifactory_publish.sh"
work="$(mktemp -d)"
work="$(cd "$work" && pwd -P)"
pids=()
cleanup() {
  local p
  for p in ${pids[@]+"${pids[@]}"}; do kill "$p" 2>/dev/null || true; done
  chmod -R u+w "$work" 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT
fail=0
bad() { echo "FAIL $*"; fail=1; }
show() { sed 's/^/     | /' "$work/$1.log"; }
out() { sed -n "s/^$2=//p" "$work/$1.out" | tail -n 1; }

python3 "$root/tests/deploy_script_env.py" "$script" > /dev/null || exit 1

# ---------------------------------------------------------------- the wiring
python3 - "$root" "$work" <<'PY' || { echo "FAIL artifactory-publish.yml is not wired as this test expects" >&2; exit 1; }
import re, sys, yaml
root, work = sys.argv[1:]
text = open(f"{root}/.github/workflows/artifactory-publish.yml").read()
d = yaml.safe_load(text)
call = d[True]["workflow_call"]
ins, secrets, jobs = call["inputs"], call["secrets"], d["jobs"]
errs = []

def step(job, name):
    return next(s for s in job["steps"] if s.get("name") == name)

if list(jobs) != ["pack", "publish"]:
    errs.append(f"jobs are {list(jobs)}; expected pack, publish")
pack, pub = jobs["pack"], jobs["publish"]
if d.get("permissions") not in (None, {}):
    errs.append("no workflow-level permissions: each job states its own")
for name, job in (("pack", pack), ("publish", pub)):
    if job.get("permissions") != {"contents": "read"}:
        errs.append(f"{name} must hold contents: read, nothing else")
if pub.get("needs") != "pack":
    errs.append("publish must need pack")
for name in ("dry_run", "allow_overwrite", "build_info"):
    if ins[name] != {"type": "boolean", "default": False}:
        errs.append(f"{name} must be a boolean defaulting to false")
if sorted(secrets) != ["artifactory_password", "artifactory_token", "artifactory_user"] \
        or any(s.get("required") is not False for s in secrets.values()):
    errs.append("the secrets are artifactory_token, artifactory_user and artifactory_password, all optional")
body = text[text.index("\nconcurrency:"):]
for name in ins:
    if not re.search(rf"inputs\.{name}\b", body):
        errs.append(f"input {name} is declared and never read")
if "inherit" in re.sub(r"(?m)^\s*#.*$", "", body):
    errs.append("a job says inherit: the secrets are passed by name")
if "secrets." in str(pack):
    errs.append("the pack job names a secret")
names = [s.get("name") for s in pub["steps"]]
want = ["Check out ci-helpers scripts", "Isolate ci-helpers scripts", "Download the files",
        "Check the files and the settings", "Publish", "Release ci-helpers library copy"]
if names != want:
    errs.append(f"publish steps are {names}")
for s in pub["steps"]:
    if "checkout" in str(s.get("uses", "")) and s["with"].get("repository") != "${{ job.workflow_repository }}":
        errs.append("the publish job checks out something other than the library")
plan, publish = step(pub, "Check the files and the settings"), step(pub, "Publish")
for s in pub["steps"]:
    if s is not publish and "secrets." in str(s):
        errs.append(f"publish step {s.get('name')} names a secret")
if publish.get("if") != "${{ !inputs.dry_run }}" or publish.get("id") != "publish" or "if" in plan:
    errs.append("the Publish step is id publish and skipped by dry_run; the check step always runs")
if pub.get("environment") != "${{ !inputs.dry_run && inputs.environment || '' }}":
    errs.append("the publish job takes the environment input, except in a dry run")
for k in ("ARTIFACTORY_TOKEN", "ARTIFACTORY_USER", "ARTIFACTORY_PASSWORD"):
    if publish["env"].get(k) != "${{ secrets.%s }}" % k.lower():
        errs.append(f"the Publish step reads {k.lower()} as {k}")
for k in ("EXPECT_MANIFEST_SHA256", "PUBLISH_BASE_URL", "PUBLISH_REPOSITORY", "PUBLISH_TARGET_PATH",
          "ALLOW_OVERWRITE", "MAX_FILE_BYTES", "BUILD_INFO", "BUILD_NAME", "BUILD_NUMBER", "BUILD_URL"):
    if publish["env"].get(k) != plan["env"].get(k) or not plan["env"].get(k):
        errs.append(f"the check step and the Publish step must read the same {k}")
keep = re.search(r"ci-helpers-env '([A-Za-z0-9_ ]+)' \\\n", publish["run"])
if not keep:
    errs.append("the Publish step does not start through the keep list")
else:
    kept = keep.group(1).split()
    for k, v in publish["env"].items():
        if v != "" and k not in kept:
            errs.append(f"{k} is in the Publish step's env and not in its keep list")
if '. "$run_lib/scripts/lib_path.sh" secret\n' not in publish["run"]:
    errs.append("the Publish step holds a secret: its PATH must be lib_path.sh secret")
if '/bin/bash "$run_lib/scripts/artifactory_publish.sh" publish\n' not in publish["run"]:
    errs.append("the Publish step must run artifactory_publish.sh publish from the checked copy")
stage = step(pack, "Collect the files")
for s in pack["steps"] + pub["steps"]:
    if "${{" in s.get("run", ""):
        errs.append(f"{s['name']}: an expression is spliced into the run script")
for s in (stage, plan):
    for k, v in s["env"].items():
        if v != "" and k not in ("LIB", "LIB_HASH") and f'{k}="${k}"' not in s["run"]:
            errs.append(f"{k} is in the {s['name']} step's env and not passed into its clean environment")
if (d.get("concurrency") or {}).get("cancel-in-progress") != "${{ inputs.dry_run }}":
    errs.append("only a dry run may be cancelled")
if call["outputs"]["build_info"]["value"] != "${{ jobs.publish.outputs.build_info || 'false' }}":
    errs.append("output build_info must default to false")
if call["outputs"]["published"]["value"] != "${{ jobs.publish.outputs.published || 'false' }}":
    errs.append("output published must default to false")
for key, s in (("isolate", step(pub, "Isolate ci-helpers scripts")), ("stage", stage), ("plan", plan), ("publish", publish)):
    open(f"{work}/{key}.sh", "w").write(s["run"])
    open(f"{work}/{key}.env", "w").write("".join(f"{k}\n" for k, v in s["env"].items() if v == ""))
for e in errs:
    print(f"FAIL {e}")
sys.exit(1 if errs else 0)
PY
echo "ok   artifactory-publish.yml: two jobs with contents: read, the secrets in one step that dry_run skips"

# run <case> <mode> [NAME=value ...]: the script with nothing of this
# shell's environment.
rt="$work/rt"; mkdir -p "$rt" "$work/home"
run() {
  local c="$1" mode="$2"; shift 2
  : > "$work/$c.out"
  rc=0
  ( cd "$work" && env -i PATH="/usr/bin:/bin" HOME="$work/home" RUNNER_TEMP="$rt" \
      GITHUB_OUTPUT="$work/$c.out" "$@" /bin/bash "$script" "$mode" ) > "$work/$c.log" 2>&1 || rc=$?
}
refused() {  # refused <case> <label> <message>
  if [[ "$rc" != 1 ]] || ! grep -q -F -- "$3" "$work/$1.log"; then
    bad "$2: exit $rc, expected 1 with '$3'"; show "$1"
  else
    echo "ok   $2"
  fi
}

# ---------------------------------------------------------------- stage
src="$work/src"; mkdir -p "$src/dist/sub" "$src/other"
printf 'alpha\n' > "$src/dist/app-1.0.0.tar.gz"
printf 'beta\n' > "$src/dist/app-1.0.0.zip"
printf 'alpha\n' > "$src/other/same-bytes.bin"
fresh() { rm -rf "$work/o"; mkdir "$work/o"; }
fresh
run s1 stage SOURCE_PATTERNS=$'dist/*.tar.gz\n  dist/*.zip  \n\nother/*' WORK_DIR="$src" OUT_DIR="$work/o"
if [[ "$rc" != 0 || "$(out s1 files)" != 3 || ! "$(out s1 manifest_sha256)" =~ ^[0-9a-f]{64}$ ]] \
    || [[ "$(ls "$work/o/files" | tr '\n' ' ')" != "app-1.0.0.tar.gz app-1.0.0.zip same-bytes.bin " ]] \
    || ! grep -q "  app-1.0.0.zip$" "$work/o/manifest"; then
  bad "stage: exit $rc, files '$(out s1 files)'"; show s1
else
  echo "ok   stage copies the three matches and writes a manifest of their sha256"
fi
cp -R "$work/o" "$work/payload"
manifest_sum="$(out s1 manifest_sha256)"

fresh; run s2 stage SOURCE_PATTERNS='dist/*.jar' WORK_DIR="$src" OUT_DIR="$work/o"
refused s2 "stage refuses a pattern that matches nothing" "matches no file"
fresh; run s3 stage SOURCE_PATTERNS='/etc/*' WORK_DIR="$src" OUT_DIR="$work/o"
refused s3 "stage refuses an absolute pattern" "is absolute or holds"
fresh; run s4 stage SOURCE_PATTERNS='../src/dist/*' WORK_DIR="$src" OUT_DIR="$work/o"
refused s4 "stage refuses a pattern with .." "is absolute or holds"
fresh; run s5 stage SOURCE_PATTERNS='dist/*' WORK_DIR="$src" OUT_DIR="$work/o"
refused s5 "stage refuses a folder" "'dist/sub' is not a regular file"
ln -s app-1.0.0.zip "$src/dist/link.zip"
fresh; run s6 stage SOURCE_PATTERNS='dist/*.zip' WORK_DIR="$src" OUT_DIR="$work/o"
refused s6 "stage refuses a symlink" "is a symlink"
rm "$src/dist/link.zip"
cp "$src/dist/app-1.0.0.zip" "$src/other/app-1.0.0.zip"
fresh; run s7 stage SOURCE_PATTERNS=$'dist/*.zip\nother/*.zip' WORK_DIR="$src" OUT_DIR="$work/o"
refused s7 "stage refuses two files with one name" "two files are named 'app-1.0.0.zip'"
rm "$src/other/app-1.0.0.zip"
printf 'x' > "$src/other/a;b.bin"
fresh; run s8 stage SOURCE_PATTERNS='other/*;*' WORK_DIR="$src" OUT_DIR="$work/o"
refused s8 "stage refuses a name Artifactory reads as a matrix parameter" "holds a character other than letters"
rm "$src/other/a;b.bin"
# The size is checked before the file is read: 64 GiB of holes would take
# minutes to hash.
mkdir "$work/big"; truncate -s 64G "$work/big/huge.bin"
rc=0; timeout 20 python3 -I "$root/scripts/artifactory_api.py" manifest "$work/big" 1 > "$work/big.log" 2>&1 || rc=$?
refused big "a file over max_file_bytes is refused before it is read" "over max_file_bytes (1)"
rm -rf "$work/big"
rc=0; python3 -I "$root/scripts/artifactory_api.py" manifest "$src/dist" $'\xc2\xb2' > "$work/sup.log" 2>&1 || rc=$?
refused sup "a limit that is a digit but not 0-9 is refused with a message" "max_file_bytes is not a positive number"
fresh; run s9 stage SOURCE_PATTERNS='dist/*.zip' WORK_DIR="$src" OUT_DIR="$work/o" MAX_FILE_BYTES=3
refused s9 "stage refuses a file over max_file_bytes" "over max_file_bytes (3)"

# ---------------------------------------------------------------- the server
token="art-stand-in-token-$$-$RANDOM"
basic_user="ci-bot"; basic_pass="pw-$$-$RANDOM"
server() {  # server <name> <fault> [anon]: starts a stub, sets base
  : > "$work/$1.port"; : > "$work/$1.reqs"
  python3 -I "$root/tests/artifactory_stub.py" "$work/$1.port" "$work/$1.reqs" "$token" "$basic_user:$basic_pass" "$2" ${3:-} &
  pids+=($!)
  for _ in $(seq 1 50); do [[ -s "$work/$1.port" ]] && break; sleep 0.1; done
  [[ -s "$work/$1.port" ]] || { echo "FAIL premise: the stand-in Artifactory did not start" >&2; exit 1; }
  base="http://127.0.0.1:$(<"$work/$1.port")/artifactory"
}
puts() { grep -c "^PUT " "$work/$1.reqs" || true; }
settings() {
  echo PAYLOAD_DIR="$work/payload/files" MANIFEST="$work/payload/manifest" EXPECT_MANIFEST_SHA256="$manifest_sum" \
    PUBLISH_BASE_URL="$base" PUBLISH_REPOSITORY=libs-release-local PUBLISH_TARGET_PATH=com/example/app/1.0.0
}

server main none
# shellcheck disable=SC2046
run p1 plan $(settings)
if [[ "$rc" != 0 ]] || ! grep -q "wants a credential to list" "$work/p1.log" || [[ "$(puts main)" != 0 ]]; then
  bad "plan against a server that lists nothing without a credential: exit $rc"; show p1
else
  echo "ok   plan notes a server that wants a credential and sends no PUT"
fi
# shellcheck disable=SC2046
run p2 plan $(settings) EXPECT_MANIFEST_SHA256=0000000000000000000000000000000000000000000000000000000000000000
refused p2 "plan refuses a manifest the pack job did not make" "its sha256 differs"
cp -R "$work/payload" "$work/tampered"; printf 'evil\n' > "$work/tampered/files/app-1.0.0.zip"
# shellcheck disable=SC2046
run p3 plan $(settings) PAYLOAD_DIR="$work/tampered/files"
refused p3 "plan refuses a file that is not the one packed" "its sha256 differs"
# shellcheck disable=SC2046
run p4 plan $(settings) PUBLISH_BASE_URL=http://example.com/artifactory
refused p4 "plan refuses plain http off loopback" "artifactory_url is not https://"
# shellcheck disable=SC2046
run p5 plan $(settings) PUBLISH_BASE_URL=https://user@example.com/artifactory
refused p5 "plan refuses a URL with a user" "artifactory_url is not https://"
# shellcheck disable=SC2046
run p6 plan $(settings) PUBLISH_BASE_URL=https://example.com/artifactory?x=1
refused p6 "plan refuses a URL with a query" "artifactory_url is not https://"
# shellcheck disable=SC2046
run p4b plan $(settings) PUBLISH_BASE_URL=https://ex$'\xc3\xa4'mple.com/artifactory
refused p4b "plan refuses a host name that is not ASCII" "artifactory_url is not https://"
# shellcheck disable=SC2046
run p4c plan $(settings) PUBLISH_BASE_URL=https://[::1]/artifactory
refused p4c "plan refuses an IPv6 literal host" "artifactory_url is not https://"
# shellcheck disable=SC2046
run p4d plan $(settings) PUBLISH_BASE_URL=http://127.0.0.1:9/artifactory
refused p4d "a host that does not answer is named in the message" "GET 127.0.0.1:9/artifactory/api/storage/"
# shellcheck disable=SC2046
run p7 plan $(settings) PUBLISH_REPOSITORY=../etc
refused p7 "plan refuses a bad repository key" "repository is not an Artifactory repository key"
# shellcheck disable=SC2046
run p8 plan $(settings) PUBLISH_TARGET_PATH=com/../../other
refused p8 "plan refuses a target path with .." "target_path holds a segment"
# shellcheck disable=SC2046
run p9 plan $(settings) ALLOW_OVERWRITE=yes
refused p9 "plan refuses an allow_overwrite that is not a boolean" "allow_overwrite must be true or false"

# shellcheck disable=SC2046
run u1 publish $(settings) ARTIFACTORY_TOKEN="$token"
# same-bytes.bin holds app-1.0.0.tar.gz's bytes: it is deployed by checksum alone.
body_puts="$(grep -c '^PUT .* auth$' "$work/main.reqs" || true)"
deploy_puts="$(grep -c '^PUT .* auth deploy$' "$work/main.reqs" || true)"
if [[ "$rc" != 0 || "$(out u1 published)" != true || "$(out u1 uploaded)" != 3 ]]; then
  bad "publish: exit $rc, uploaded '$(out u1 uploaded)'"; show u1
elif [[ "$body_puts" != 2 || "$deploy_puts" != 3 ]]; then
  bad "publish sent $deploy_puts checksum deploys and $body_puts uploads; expected 3 and 2"; cat "$work/main.reqs"
elif ! grep -q "'same-bytes.bin' deployed by checksum" "$work/u1.log" || ! grep -q "read back" "$work/u1.log"; then
  bad "publish does not report the checksum deploy and the read-back"; show u1
else
  echo "ok   publish uploads by checksum deploy, sends bytes only for content Artifactory lacks, and reads each back"
fi
before="$(puts main)"
server anon none anon
anon_base="$base"
base="http://127.0.0.1:$(<"$work/main.port")/artifactory"
# shellcheck disable=SC2046
run u2 publish $(settings) ARTIFACTORY_TOKEN="$token"
refused u2 "a second publish is refused" "already exist at the target"
[[ "$(puts main)" == "$before" ]] || bad "the refused publish sent a PUT"
# shellcheck disable=SC2046
run u3 publish $(settings) ARTIFACTORY_TOKEN="$token" ALLOW_OVERWRITE=true
if [[ "$rc" != 0 || "$(out u3 published)" != true ]] || ! grep -q "is overwritten (allow_overwrite)" "$work/u3.log"; then
  bad "publish with allow_overwrite: exit $rc"; show u3
else
  echo "ok   allow_overwrite replaces files that exist, and says so"
fi
# shellcheck disable=SC2046
run u4 publish $(settings) PUBLISH_TARGET_PATH=t4 ARTIFACTORY_TOKEN=wrong-token
refused u4 "a wrong token fails" "refused the credential (401)"
# shellcheck disable=SC2046
run u5 publish $(settings) PUBLISH_TARGET_PATH=t5 ARTIFACTORY_USER="$basic_user" ARTIFACTORY_PASSWORD="$basic_pass"
if [[ "$rc" != 0 || "$(out u5 published)" != true ]]; then bad "publish with a user and password: exit $rc"; show u5
else echo "ok   publish with a user and password (basic auth)"; fi
# shellcheck disable=SC2046
run u6 publish $(settings) PUBLISH_TARGET_PATH=t6 ARTIFACTORY_TOKEN="$token" ARTIFACTORY_PASSWORD="$basic_pass"
refused u6 "a token and a password together are refused" "pass one"
# shellcheck disable=SC2046
run u7 publish $(settings) PUBLISH_TARGET_PATH=t7
refused u7 "publish with no credential is refused" "no credential"
# shellcheck disable=SC2046
run u8 publish $(settings) PUBLISH_TARGET_PATH=t8 ARTIFACTORY_USER="$basic_user"
refused u8 "a user with no password is refused" "no credential"
# shellcheck disable=SC2046
run u9 publish $(settings) PUBLISH_REPOSITORY=missing-local ARTIFACTORY_TOKEN="$token"
refused u9 "a repository Artifactory does not have fails with a readable message" "knows no such repository or path (404)"

# plan against a server that lists anonymously.
base="$anon_base"
# shellcheck disable=SC2046
run a1 plan $(settings)
if [[ "$rc" != 0 ]]; then bad "plan with nothing at the target: exit $rc"; show a1
else echo "ok   plan passes when nothing is at the target"; fi
# shellcheck disable=SC2046
run a2 publish $(settings) ARTIFACTORY_TOKEN="$token"
# shellcheck disable=SC2046
run a3 plan $(settings)
refused a3 "plan refuses a file that exists, before any secret is read" "already exist at"
# shellcheck disable=SC2046
run a4 plan $(settings) ALLOW_OVERWRITE=true
if [[ "$rc" != 0 ]]; then bad "plan with allow_overwrite and files at the target: exit $rc"; show a4
else echo "ok   plan with allow_overwrite passes over files that exist"; fi

build_env=(BUILD_INFO=true BUILD_NAME=example-app BUILD_NUMBER=12.1 BUILD_URL=https://github.com/example/app/actions/runs/99)
# Writes with no clear answer: sent once, reported as unsure, no build-info.
for f in 5xx redirect nojson deep drop empty201; do
  server "f-$f" "$f"
  # shellcheck disable=SC2046
  run "f-$f" publish $(settings) "${build_env[@]}" ARTIFACTORY_TOKEN="$token"
  sent="$(grep -c '^PUT .* auth$' "$work/f-$f.reqs" || true)"
  if [[ "$rc" != 1 ]] || ! grep -q "the target may have changed" "$work/f-$f.log" \
      || ! grep -q "is not sent again" "$work/f-$f.log" || [[ "$sent" != 1 ]] \
      || grep -q "api/build" "$work/f-$f.reqs" \
      || [[ "$(out "f-$f" published)" != false || "$(out "f-$f" build_info)" != false ]]; then
    bad "an upload answered with $f: exit $rc, $sent upload(s) sent"; show "f-$f"
  else
    echo "ok   an upload answered with $f is sent once and reported as unsure"
  fi
done
grep -q elsewhere.invalid "$work/f-redirect.reqs" && bad "the redirect was followed"
server f-429 429
# shellcheck disable=SC2046
run f-429 publish $(settings) ARTIFACTORY_TOKEN="$token"
if [[ "$rc" != 0 || "$(grep -c '^PUT .* auth$' "$work/f-429.reqs")" != 3 ]] || ! grep -q "429 (rate limited)" "$work/f-429.log"; then
  bad "a 429 on an upload is not waited out and sent again: exit $rc"; show f-429
else
  echo "ok   a 429 on an upload is waited out and the upload sent again"
fi
server f-lie lie
# shellcheck disable=SC2046
run f-lie publish $(settings) ARTIFACTORY_TOKEN="$token"
refused f-lie "a read-back of other bytes fails" "holds other bytes than were sent"

# ---------------------------------------------------------------- build-info
grep -q "api/build" "$work/main.reqs" && bad "a publish without build_info sent a build-info"
[[ "$(out u1 build_info)" == false ]] || bad "a publish without build_info reports build_info '$(out u1 build_info)'"
server b none
# shellcheck disable=SC2046
run b1 publish $(settings) "${build_env[@]}" ARTIFACTORY_TOKEN="$token"
if [[ "$rc" != 0 || "$(out b1 published)" != true || "$(out b1 build_info)" != true ]] \
    || [[ "$(grep -c '^PUT /artifactory/api/build auth build$' "$work/b.reqs")" != 1 ]] \
    || [[ "$(grep '^PUT ' "$work/b.reqs" | tail -n 1)" != "PUT /artifactory/api/build auth build" ]]; then
  bad "publish with build_info: exit $rc, build_info '$(out b1 build_info)'"; show b1; cat "$work/b.reqs"
elif ! sed -n 's/^BODY //p' "$work/b.reqs" > "$work/b.json" || ! python3 - "$work/b.json" "$work/payload/manifest" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1]))
want = dict(reversed(l.split("  ")) for l in open(sys.argv[2]).read().splitlines())
arts = doc["modules"][0]["artifacts"]
assert (doc["name"], doc["number"]) == ("example-app", "12.1"), doc
assert doc["url"] == "https://github.com/example/app/actions/runs/99", doc
assert {a["name"]: a["sha256"] for a in arts} == want, arts
assert all(a["path"] == "com/example/app/1.0.0/" + a["name"] and len(a["sha1"]) == 40 for a in arts), arts
PY
then
  bad "the build-info does not list the files with their sha256"; cat "$work/b.json"
else
  echo "ok   build_info PUTs one build-info after every file is read back, with each file's sha256 and sha1"
fi
# shellcheck disable=SC2046
run b2 plan $(settings) BUILD_INFO=true BUILD_NAME= BUILD_NUMBER=1 BUILD_URL=https://github.com/o/r/actions/runs/1
refused b2 "build_info with no build name is refused" "build_name is empty"
# shellcheck disable=SC2046
run b3 plan $(settings) BUILD_INFO=true BUILD_NAME=app BUILD_NUMBER='1;2' BUILD_URL=https://github.com/o/r/actions/runs/1
refused b3 "a build number with a ';' is refused" "build_number is empty"
# shellcheck disable=SC2046
run b4 plan $(settings) BUILD_INFO=true BUILD_NAME=app BUILD_NUMBER=1 BUILD_URL=http://github.com/o/r
refused b4 "a build URL that is not https is refused" "the build URL is not https://"
# shellcheck disable=SC2046
run b5 plan $(settings) BUILD_INFO=true BUILD_NAME=app BUILD_NUMBER=1 BUILD_URL=https://gith$'\xc3\xbc'b.com/o/r
refused b5 "a build URL with a host that is not ASCII is refused" "the build URL is not https://"
# shellcheck disable=SC2046
run b7 plan $(settings) BUILD_INFO=true BUILD_NAME=.github BUILD_NUMBER=1 BUILD_URL=https://github.com/o/.github/actions/runs/1
if [[ "$rc" != 0 ]]; then bad "a build named after a .github repository: exit $rc"; show b7
else echo "ok   a build name that starts with '.' (the .github repository) is taken"; fi
# shellcheck disable=SC2046
run b8 plan $(settings) BUILD_INFO=true BUILD_NAME=.. BUILD_NUMBER=1 BUILD_URL=https://github.com/o/r/actions/runs/1
refused b8 "a build name '..' is refused" "build_name is empty"
# shellcheck disable=SC2046
run b9 plan $(settings) BUILD_INFO=true BUILD_NAME="$(printf 'a%.0s' $(seq 1 201))" BUILD_NUMBER=1 BUILD_URL=https://github.com/o/r/actions/runs/1
refused b9 "a build name over 200 characters is refused" "over 200 characters"
# shellcheck disable=SC2046
run b10 plan $(settings) BUILD_INFO=true BUILD_NAME="$(printf 'a%.0s' $(seq 1 200))" BUILD_NUMBER=1 BUILD_URL=https://github.com/o/r/actions/runs/1
if [[ "$rc" != 0 ]]; then bad "a build name of 200 characters: exit $rc"; show b10
else echo "ok   a build name of 200 characters is taken"; fi
# shellcheck disable=SC2046
run b11 plan $(settings) BUILD_NAME="my app" BUILD_NUMBER=1
if [[ "$rc" != 0 ]]; then bad "a build_name with a space and no build_info: exit $rc"; show b11
else echo "ok   build_name is not checked when build_info is off"; fi
# shellcheck disable=SC2046
run b12 plan $(settings) BUILD_INFO=true BUILD_NAME="my app" BUILD_NUMBER=1 BUILD_URL=https://github.com/o/r/actions/runs/1
refused b12 "a build name with a space is refused with build_info" "build_name, build_number or the build URL holds white space"
# shellcheck disable=SC2046
run b6 plan $(settings) BUILD_INFO=yes
refused b6 "a build_info that is not a boolean is refused" "build_info must be true or false"
# build-slow waits 5 s; CI_HELPERS_TEST_TIMEOUT=1 (127.0.0.1 only) times it out.
for f in build-5xx build-503 build-302 build-drop build-slow build-text build-list; do
  server "$f" "$f"
  # shellcheck disable=SC2046
  run "$f" publish $(settings) "${build_env[@]}" ARTIFACTORY_TOKEN="$token" CI_HELPERS_TEST_TIMEOUT=1
  sent="$(grep -c '^PUT /artifactory/api/build auth build$' "$work/$f.reqs" || true)"
  if [[ "$rc" != 1 || "$(out "$f" published)" != true || "$(out "$f" build_info)" != false || "$sent" != 1 ]] \
      || grep -q elsewhere.invalid "$work/$f.reqs" \
      || { [[ "$f" == build-slow ]] && ! grep -q "timed out" "$work/$f.log"; } \
      || ! grep -q "build-info PUT got no clear answer" "$work/$f.log"; then
    bad "a build-info answered with $f: exit $rc, $sent sent"; show "$f"
  else
    echo "ok   a build-info answered with ${f#build-} is sent once and reported as unsure; the files stay published"
  fi
done
for f in build-200 build-201; do
  server "$f" "$f"
  # shellcheck disable=SC2046
  run "$f" publish $(settings) "${build_env[@]}" ARTIFACTORY_TOKEN="$token"
  if [[ "$rc" != 0 || "$(out "$f" published)" != true || "$(out "$f" build_info)" != true ]]; then
    bad "a build-info answered ${f#build-} with no body: exit $rc, build_info '$(out "$f" build_info)'"; show "$f"
  else
    echo "ok   a build-info answered ${f#build-} with no body is taken"
  fi
done
server build-403 build-403
# shellcheck disable=SC2046
run build-403 publish $(settings) "${build_env[@]}" ARTIFACTORY_TOKEN="$token"
if [[ "$rc" != 1 || "$(out build-403 published)" != true || "$(out build-403 build_info)" != false ]] \
    || ! grep -q "Deploy permission on builds is needed" "$work/build-403.log" \
    || ! grep -q "every file was uploaded, but the build-info was not published" "$work/build-403.log"; then
  bad "a build-info refused with 403: exit $rc"; show build-403
else
  echo "ok   a build-info refused with 403 says build deploy permission is needed; the files stay published"
fi
server bf 5xx
# shellcheck disable=SC2046
run bf publish $(settings) "${build_env[@]}" ARTIFACTORY_TOKEN="$token"
if [[ "$rc" != 1 ]] || grep -q "api/build" "$work/bf.reqs" || [[ "$(out bf build_info)" != false ]]; then
  bad "a failed upload with build_info: exit $rc"; show bf
else
  echo "ok   a failed upload sends no build-info"
fi

if grep -l -F -e "$token" -e "$basic_pass" "$work"/*.log "$work"/*.out 2>/dev/null | grep -q .; then
  bad "a log or an output holds the credential"
else
  echo "ok   no log and no output holds the credential"
fi
[[ -z "$(ls -A "$rt")" ]] || bad "something is left in RUNNER_TEMP: $(ls -A "$rt")"

# ------------------------------------------- the workflow's steps as written
ws="$work/ws"; wrt="$work/wrt"; wf_sha=0123456789abcdef0123456789abcdef01234567
mkdir -p "$ws/.ci-helpers-scripts/.git" "$wrt" "$work/hostile"
cp -R "$root/scripts" "$ws/.ci-helpers-scripts/scripts"
cp "$root/toolchain-pins.env" "$root/scanner-pins.env" "$ws/.ci-helpers-scripts/"
echo "$wf_sha" > "$ws/.ci-helpers-scripts/.git/HEAD"
mkdir -p "$ws/pkg/dist"; printf 'gamma\n' > "$ws/pkg/dist/tool-2.0.0.tar.gz"
: > "$work/iso.out"
( cd "$ws" && env -i PATH=/usr/bin:/bin HOME="$work/home" WF_SHA="$wf_sha" RUNNER_TEMP="$wrt" \
    GITHUB_OUTPUT="$work/iso.out" /bin/sh -e "$work/isolate.sh" ) > "$work/iso.log" 2>&1 \
  || { bad "the isolate step failed"; show iso; }
lib="$(out iso lib)"; lib_hash="$(out iso hash)"
# A python3 first on the step's PATH: the Publish step does not run it.
printf '#!/bin/sh\necho python3 >> "%s"\nexit 97\n' "$work/hostile.calls" > "$work/hostile/python3"
chmod +x "$work/hostile/python3"
: > "$work/hostile.calls"
wstep() {  # wstep <case> <script> <PATH> [NAME=value ...]
  local c="$1" which="$2" p="$3" key; shift 3
  local -a envs=()
  while IFS= read -r key; do envs+=("$key="); done < "$work/$which.env"
  : > "$work/$c.out"
  rc=0
  ( cd "$ws" && env -i PATH="$p" HOME="$work/home" CI=true GITHUB_ACTIONS=true \
      GITHUB_WORKSPACE="$ws" RUNNER_OS=Linux RUNNER_ARCH=X64 RUNNER_TOOL_CACHE="$work/tc" "${envs[@]}" \
      LIB="$lib" LIB_HASH="$lib_hash" RUNNER_TEMP="$wrt" DECOY_SECRET=decoy-value \
      GITHUB_OUTPUT="$work/$c.out" GITHUB_STEP_SUMMARY="$work/$c.summary" "$@" \
      /bin/sh -e "$work/$which.sh" ) > "$work/$c.log" 2>&1 || rc=$?
}
wstep w1 stage "/usr/bin:/bin" RUN_ID=7 RUN_ATTEMPT=2 SOURCE_PATTERNS='dist/*.tar.gz' WORK_DIR=pkg MAX_FILE_BYTES=1000
if [[ "$rc" != 0 || ! "$(out w1 artifact)" =~ ^artifactory-publish-7-2-[0-9a-f]{16}$ || "$(out w1 files)" != 1 ]]; then
  bad "the workflow's collect step: exit $rc, artifact '$(out w1 artifact)'"; show w1
else
  echo "ok   the workflow's collect step reports the files and a run-specific artifact name"
fi
# What upload-artifact and download-artifact do between the jobs.
cp -R "$wrt/artifactory-publish-out" "$wrt/artifactory-publish-in"
server wf none anon
step_env=(EXPECT_MANIFEST_SHA256="$(out w1 manifest_sha256)" PUBLISH_BASE_URL="$base" PUBLISH_REPOSITORY=generic-local
          PUBLISH_TARGET_PATH=tool/2.0.0 ALLOW_OVERWRITE=false MAX_FILE_BYTES=1000 BUILD_INFO=true BUILD_NAME=tool
          BUILD_NUMBER=3.1 BUILD_URL=https://github.com/example/tool/actions/runs/3)
wstep w2 plan "/usr/bin:/bin" "${step_env[@]}"
if [[ "$rc" != 0 || "$(out w2 published)" != false ]]; then bad "the workflow's check step: exit $rc"; show w2
else echo "ok   the workflow's check step passes and publishes nothing"; fi
wstep w3 publish "$work/hostile:/usr/bin:/bin" "${step_env[@]}" ARTIFACTORY_TOKEN="$token" ARTIFACTORY_USER="" ARTIFACTORY_PASSWORD=""
if [[ "$rc" != 0 || "$(out w3 published)" != true || "$(out w3 uploaded)" != 1 || "$(out w3 build_info)" != true ]]; then
  bad "the workflow's Publish step: exit $rc"; show w3
elif [[ -s "$work/hostile.calls" ]]; then
  bad "the Publish step ran python3 from the step's PATH"
elif grep -q -F -e "$token" -e decoy-value "$work/w3.log" "$work/w3.out"; then
  bad "the Publish step printed the token, or a variable outside its keep list reached it"
else
  echo "ok   the workflow's Publish step uploads and records the build-info with the system python3; no token in its output"
fi
wstep w4 plan "/usr/bin:/bin" "${step_env[@]}"
refused w4 "the workflow's check step refuses a second publish of the same files" "already exist at"

[[ "$fail" == 0 ]] && echo "all artifactory-publish verdicts passed"
exit "$fail"
