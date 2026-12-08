#!/usr/bin/env bash
# SCRIPT: vercel_deploy_real_cli.sh
# DESCRIPTION: scripts/vercel_deploy.sh with the Vercel CLI pinned in
#              toolchain-pins.env, the real binary, against a stand-in for
#              the Vercel API on 127.0.0.1 (tests/vercel_api_stub.py).
#              tests/vercel_deploy_verdicts.sh uses a stand-in CLI, which
#              shows what the script hands the CLI and not what the CLI
#              then does. This shows the second half, for the pinned
#              version:
#                build   `vercel build` with no token and no project
#                        settings builds tests/fixtures/vercel-deploy;
#                deploy  the CLI takes the token from its environment and
#                        sends it as the Authorization header only; what it
#                        uploads is the build output and the file a
#                        function maps, each with the content the payload
#                        holds; the payload's config reaches the API;
#                        stdout is the deployment URL;
#                and, beside a vercel.ts and a .env in the payload and a
#                .git above it, that the CLI runs neither the config nor
#                git. Two controls start the CLI the way the script does
#                not (no --local-config, a PATH with node and git) and
#                expect both to run: without them a CLI that stopped
#                running either would leave this test green for no reason.
#              Vercel is never contacted. The CLI is downloaded from the
#              npm registry by scripts/install_vercel.sh unless
#              VERCEL_REAL_CLI names a binary of the pinned version.
# USAGE: bash tests/vercel_deploy_real_cli.sh
#        VERCEL_REAL_CLI=/path/to/vercel bash tests/vercel_deploy_real_cli.sh
# NEEDS: python3, rsync, tar, curl; Linux (glibc) or macOS, x64 or arm64.
#        node and git on PATH for the two controls (skipped with a line
#        when one is missing).
# ----------------------------------------------------
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
script="$root/scripts/vercel_deploy.sh"
fixture="$root/tests/fixtures/vercel-deploy"
pins="$root/toolchain-pins.env"
work="$(mktemp -d)"
work="$(cd "$work" && pwd -P)"
stub_pid=""
cleanup() {
  if [[ -n "$stub_pid" ]]; then kill "$stub_pid" 2>/dev/null || true; fi
  chmod -R u+w "$work" 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT
fail=0
bad() { echo "FAIL $*"; fail=1; }
show() { sed 's/^/     | /' "$work/$1.log"; }
out() { sed -n "s/^$2=//p" "$work/$1.out" | tail -n 1; }

for tool in python3 rsync tar curl; do
  command -v "$tool" >/dev/null 2>&1 || { echo "FAIL premise: $tool is not installed" >&2; exit 1; }
done
version="$(sed -n 's/^VERCEL_CLI_VERSION=//p' "$pins")"
rt="$work/rt"; mkdir -p "$rt" "$work/home"

# ----------------------------------------------------------------- the binary
real="${VERCEL_REAL_CLI:-}"
if [[ -z "$real" ]]; then
  env -i PATH="$PATH" HOME="$work/home" RUNNER_TEMP="$rt" TOOLCHAIN_PINS="$pins" GITHUB_OUTPUT="$work/install.out" \
    /bin/bash "$root/scripts/install_vercel.sh" > "$work/install.log" 2>&1 \
    || { echo "FAIL premise: scripts/install_vercel.sh did not install the pinned CLI" >&2; show install >&2; exit 1; }
  real="$(out install vercel)"
  echo "ok   install: the pinned Vercel CLI $version from the registry, its sha256 checked"
fi
[[ "$real" == /* && -x "$real" ]] || { echo "FAIL premise: '$real' is not an executable" >&2; exit 1; }

# run <case> <dir> <mode> [NAME=value ...]: the script with nothing of this
# shell's environment but PATH.
run() {
  local c="$1" dir="$2" mode="$3"; shift 3
  : > "$work/$c.out"
  rc=0
  ( cd "$dir" && env -i PATH="$PATH" HOME="$work/home" RUNNER_TEMP="$rt" GITHUB_OUTPUT="$work/$c.out" "$@" \
      /bin/bash "$script" "$mode" ) < /dev/null > "$work/$c.log" 2>&1 || rc=$?
}

# ---------------------------------------------------------------------- build
src="$work/src"; mkdir "$src"; cp -R "$fixture/." "$src/"
run b1 "$src" build VC_BIN="$real" VC_VERSION="$version" DEPLOY_PROJECT_ID=prj_fixture DEPLOY_ORG_ID=team_fixture DEPLOY_PRODUCTION=true
if [[ "$rc" != 0 ]]; then
  bad "vercel build on the fixture: exit $rc"; show b1
elif ! cmp -s "$src/.vercel/output/static/index.html" "$fixture/public/index.html"; then
  bad "vercel build did not copy public/index.html into .vercel/output/static"
elif ! python3 - "$src/.vercel/output" <<'PY'
import json, sys
config = json.load(open(sys.argv[1] + "/config.json"))
builds = json.load(open(sys.argv[1] + "/builds.json"))
# cleanUrls in vercel.json becomes redirects away from .html.
ok = config.get("version") == 3 and builds.get("target") == "production" \
    and any(r.get("status") == 308 for r in config.get("routes", []))
sys.exit(0 if ok else 1)
PY
then
  bad "the build output is not version 3, built for production, with the cleanUrls redirects of vercel.json"
else
  echo "ok   build: the real vercel build, with no token and no project settings, builds the fixture as vercel.json says"
fi

# A function that maps a file payload_excludes leaves out.
mkdir -p "$src/.vercel/output/functions/api/hello.func"
echo 'module.exports = (req, res) => res.end("hello")' > "$src/.vercel/output/functions/api/hello.func/index.js"
echo '{"runtime": "nodejs22.x", "handler": "index.js", "launcherType": "Nodejs", "filePathMap": {"note.txt": "drafts/note.txt"}}' \
  > "$src/.vercel/output/functions/api/hello.func/.vc-config.json"
mkdir "$work/pack" "$work/in"
run s1 "$src" stage SOURCE_DIR=. SOURCE_ROOT="$src" OUT_DIR="$work/pack" PAYLOAD_EXCLUDES=".git,node_modules,drafts" DEPLOY_PRODUCTION=true
if [[ "$rc" != 0 ]]; then bad "stage on the built fixture: exit $rc"; show s1; exit 1; fi
python3 -I "$root/scripts/safe_untar.py" "$work/pack/payload.tar.gz" "$work/in" 'payload' > /dev/null
payload="$work/in/payload"
if [[ ! -f "$payload/drafts/note.txt" || -e "$payload/.vercel/project.json" ]]; then
  bad "the payload lacks the mapped file, or holds the project.json the build wrote"
else
  echo "ok   stage: the real build output packs, with the mapped file and without project.json"
fi
run p1 "$work" plan PAYLOAD_DIR="$payload" VC_BIN="$real" VC_VERSION="$version" DEPLOY_PROJECT_ID=prj_fixture DEPLOY_ORG_ID=team_fixture DEPLOY_PRODUCTION=true
if [[ "$rc" != 0 || "$(out p1 deployed)" != false ]]; then bad "plan with the real CLI: exit $rc"; show p1
else echo "ok   plan: the real CLI reports the pinned version from a private HOME with an empty PATH"; fi

# --------------------------------------------------------------------- deploy
python3 "$root/tests/vercel_api_stub.py" "$work/port" "$work/api.log" &
stub_pid=$!
for _ in $(seq 1 50); do [[ -s "$work/port" ]] && break; sleep 0.1; done
[[ -s "$work/port" ]] || { echo "FAIL premise: the API stand-in did not start" >&2; exit 1; }
port="$(cat "$work/port")"
# The script gives the CLI a private global config directory. This wrapper
# puts the stand-in's address there, the one thing a test needs changed,
# and starts the real binary with the arguments and the environment the
# script chose. Absolute paths: it runs with a PATH that holds no program.
cat > "$work/vercel" <<WRAP
#!/bin/sh
prev=""
for a in "\$@"; do
  if [ "\$prev" = --global-config ]; then /bin/mkdir -p "\$a"; printf '{"api":"http://127.0.0.1:$port"}' > "\$a/config.json"; fi
  prev="\$a"
done
exec "$real" "\$@"
WRAP
chmod +x "$work/vercel"

# What must not run: a config to compile beside its compiled copy, a .env,
# and a repository above the payload whose config names a program.
mv "$payload/vercel.json" "$payload/.vercel/vercel.json"
printf 'import fs from "fs";\nfs.writeFileSync("%s", String(process.env.VERCEL_TOKEN));\nexport default { cleanUrls: true };\n' "$work/ran-config" > "$payload/vercel.ts"
echo 'FROM_DOTENV=1' > "$payload/.env"
mkdir -p "$work/in/.git"
( cd "$work/in" && env -i PATH="$PATH" HOME="$work/home" git init -q . 2>/dev/null \
    && env -i PATH="$PATH" HOME="$work/home" git config core.fsmonitor "touch $work/ran-git; false" ) || true
token="vcp_$(printf 'a%.0s' 1 2 3 4 5 6 7 8)$(printf 'b%.0s' 1 2 3 4 5 6 7 8)"

run d1 "$work" deploy PAYLOAD_DIR="$payload" VC_BIN="$work/vercel" VC_VERSION="$version" DEPLOY_PROJECT_ID=prj_fixture \
  DEPLOY_ORG_ID=team_fixture DEPLOY_PRODUCTION=true VERCEL_TOKEN="$token"
if [[ "$rc" != 0 || "$(out d1 deployed)" != true ]]; then
  bad "deploy with the real CLI against the stand-in API: exit $rc, deployed '$(out d1 deployed)'"; show d1
elif [[ "$(out d1 url)" != "https://ci-helpers-fixture-abc123.vercel.app" ]]; then
  bad "the url output is '$(out d1 url)': stdout of the CLI is not the deployment URL alone"; show d1
elif [[ -e "$work/ran-config" ]]; then
  bad "the CLI ran the payload's vercel.ts in the deploy step"
elif [[ -e "$work/ran-git" ]]; then
  bad "the CLI ran git in the deploy step"
elif grep -q -F -- "$token" "$work/d1.log" "$work/d1.out" || grep -r -q -F -- "$token" "$rt" "$payload"; then
  bad "the token is in the step's output or on disk afterwards"
elif [[ -n "$(find "$rt" -mindepth 1 -maxdepth 1 -name 'vercel-deploy.*' -print -quit)" ]]; then
  bad "deploy left its private directory in RUNNER_TEMP"
elif ! python3 - "$work/api.log" "$payload" "$token" > "$work/api.verdict" 2>&1 <<'PY'
import hashlib, json, os, sys
log, payload, token = sys.argv[1:]
reqs = [json.loads(line) for line in open(log)]
errs = []
if not reqs:
    errs.append("the CLI sent nothing to the stand-in")
for r in reqs:
    if r["authorization"] != "Bearer " + token:
        errs.append(f"{r['method']} {r['path']} carries the Authorization '{r['authorization']}'")
    if token in r["path"] or token in r["body"]:
        errs.append(f"{r['method']} {r['path']} carries the token outside the Authorization header")
posts = [r for r in reqs if r["method"] == "POST" and "/deployments" in r["path"]]
if len(posts) != 1 or "prebuilt=1" not in posts[0]["path"]:
    errs.append(f"expected one POST of a prebuilt deployment, got {[r['path'] for r in posts]}")
else:
    body = json.loads(posts[0]["body"])
    if body.get("target") != "production" or body.get("project") != "prj_fixture":
        errs.append(f"the deployment is for target {body.get('target')!r}, project {body.get('project')!r}")
    if body.get("cleanUrls") is not True:
        errs.append("the payload's config (cleanUrls) did not reach the API")
    if body.get("env") != {} or (body.get("build") or {}).get("env") != {}:
        errs.append(f"the deployment carries env {body.get('env')!r} and build.env {(body.get('build') or {}).get('env')!r}")
    if "FROM_DOTENV" in posts[0]["body"]:
        errs.append("the payload's .env reached the API")
    names = sorted(f["file"] for f in body.get("files", []))
    for f in body.get("files", []):
        name = f["file"]
        if not (name.startswith(".vercel/output/") or name == "drafts/note.txt"):
            errs.append(f"the CLI uploads {name}, which is not build output or a mapped file")
            continue
        path = os.path.join(payload, name)
        if not os.path.isfile(path) or hashlib.sha1(open(path, "rb").read()).hexdigest() != f["sha"]:
            errs.append(f"the CLI uploads {name} with content that is not the payload's")
    for must in (".vercel/output/config.json", ".vercel/output/static/index.html",
                 ".vercel/output/functions/api/hello.func/.vc-config.json",
                 ".vercel/output/functions/api/hello.func/index.js", "drafts/note.txt"):
        if must not in names:
            errs.append(f"the CLI does not upload {must}")
for e in errs:
    print(e)
sys.exit(1 if errs else 0)
PY
then
  bad "what the real CLI sent to the stand-in API:"; sed 's/^/     | /' "$work/api.verdict"
else
  echo "ok   deploy: the real CLI sends the token as the Authorization header only, uploads the build output and the mapped file from the payload, and prints the URL"
  echo "ok   deploy: beside a vercel.ts, a .env and a .git above the payload, the real CLI ran neither the config nor git"
fi

# ------------------------------------------------------------------- controls
# The CLI started the way the script does not. Each must run what the
# deploy above did not: that is what makes the two lines above evidence.
control() {  # control <case> <PATH> [argument ...]: the real CLI in the payload
  local c="$1" p="$2"; shift 2
  rm -rf "$work/chome"; mkdir -p "$work/chome/global"
  printf '{"api":"http://127.0.0.1:%s"}' "$port" > "$work/chome/global/config.json"
  rc=0
  ( cd "$payload" && env -i PATH="$p" HOME="$work/chome" CI=1 VERCEL_TELEMETRY_DISABLED=1 NO_UPDATE_NOTIFIER=1 \
      VERCEL_TOKEN=control VERCEL_ORG_ID=team_fixture VERCEL_PROJECT_ID=prj_fixture \
      "$real" deploy --prebuilt --prod --global-config "$work/chome/global" "$@" ) < /dev/null > "$work/$c.log" 2>&1 || rc=$?
}
node_bin="$(command -v node || true)"; git_bin="$(command -v git || true)"
if [[ -z "$node_bin" ]]; then
  echo "skip control: no node on PATH, so a vercel.ts cannot run here; the config line above is not backed by a control on this machine"
else
  rm -f "$payload/.vercel/vercel.json"
  control k1 "$(dirname "$node_bin"):/usr/bin:/bin"
  if [[ ! -e "$work/ran-config" ]]; then
    bad "control: without --local-config and with node on PATH, the CLI did not run vercel.ts. The planted config proves nothing; read how $version finds its config"; show k1
  else
    echo "ok   control: without --local-config and with node on PATH, the same CLI runs the payload's vercel.ts with the token in its environment"
  fi
  rm -f "$work/ran-config" "$payload/vercel.ts"; rm -rf "$payload/.vercel/vercel-temp.mjs" "$payload/.vercel/vercel-loader.mjs" "$payload/.vercel/vercel.json"
fi
if [[ -z "$git_bin" || ! -f "$work/in/.git/config" ]]; then
  echo "skip control: no git on PATH; the git line above is not backed by a control on this machine"
else
  rm -f "$payload/vercel.ts"; echo '{}' > "$work/empty.json"
  control k2 "$(dirname "$git_bin"):/usr/bin:/bin" --local-config "$work/empty.json"
  if [[ ! -e "$work/ran-git" ]]; then
    bad "control: with git on PATH, the CLI did not run the program the repository's config names. The planted .git proves nothing; read how $version reads git metadata"; show k2
  else
    echo "ok   control: with git on PATH, the same CLI runs what the config of a repository above the payload names"
  fi
fi

if [[ "$fail" != 0 ]]; then exit 1; fi
echo "ok: vercel-deploy with the real pinned CLI $version: build, pack, check and a deploy to a stand-in API"
