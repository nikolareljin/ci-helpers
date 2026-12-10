#!/usr/bin/env bash
# SCRIPT: vscode_publish_verdicts.sh
# DESCRIPTION: vscode-publish.yml and scripts/vscode_publish.sh, as the
#              workflow runs them.
#              The wiring: a gate job with no permissions that sees each
#              token only as `!= ''`, a pack job with `contents: read` and
#              no secret, each token in one step of its own job that
#              dry_run skips, no caller checkout in a publish job, vsce and
#              ovsx installed by the library with `npm ci --ignore-scripts`,
#              the release by create-github-release.yml.
#              gate, the step as written: one token publishes to that
#              registry and skips the other, a dry run checks both, no
#              token at all fails.
#              stage: the id, version and sha256 of a .vsix; no .vsix, two,
#              a prerelease version, a member twice, a path outside the
#              package, a link and a manifest that is not the package.json's
#              are refused.
#              plan against tests/vscode_registry_stub.py: a .vsix whose
#              sha256, id or version is not the pack job's is refused, a
#              version either registry has is refused, a registry that
#              answers 500 is refused.
#              publish with a stand-in vsce and ovsx: the arguments, the
#              token only in the tool's environment and never in argv, the
#              other registry's token not passed, nothing of the step's
#              environment passed, nothing left in RUNNER_TEMP; no token, an
#              existing version or a failing tool is refused, a version not
#              listed afterwards is a warning.
#              No real registry is contacted.
# USAGE: bash tests/vscode_publish_verdicts.sh
# ----------------------------------------------------
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
script="$root/scripts/vscode_publish.sh"
wf="$root/.github/workflows/vscode-publish.yml"
work="$(mktemp -d)"
work="$(cd "$work" && pwd -P)"
server_pid=""
cleanup() {
  if [[ -n "$server_pid" ]]; then kill "$server_pid" 2>/dev/null || true; fi
  rm -rf "$work"
}
trap cleanup EXIT
fail=0
bad() { echo "FAIL $*"; fail=1; }
show() { sed 's/^/     | /' "$work/$1.log"; }
out() { sed -n "s/^$2=//p" "$work/$1.out" | tail -n 1; }

for tool in python3 node; do
  command -v "$tool" >/dev/null 2>&1 || { echo "FAIL premise: $tool is not installed" >&2; exit 1; }
done
node_bin="$(command -v node)"
node_bin="$(cd "$(dirname "$node_bin")" && pwd -P)/$(basename "$node_bin")"

python3 "$root/tests/deploy_script_env.py" "$script" > /dev/null || exit 1
python3 "$root/tests/deploy_script_env.py" "$root/scripts/setup_vscode_publish.sh" > /dev/null || exit 1

# ---------------------------------------------------------------- the wiring
python3 - "$wf" "$work" <<'PY' || { echo "FAIL vscode-publish.yml is not wired as this test expects" >&2; exit 1; }
import re, sys, yaml
wf, work = sys.argv[1], sys.argv[2]
text = open(wf).read()
doc = yaml.safe_load(text)
jobs = doc["jobs"]
errs = []
def err(m): errs.append(m)
secrets = doc[True]["workflow_call"]["secrets"]
if set(secrets) != {"vsce_pat", "ovsx_pat"} or any(s.get("required") for s in secrets.values()):
    err("the secrets are not vsce_pat and ovsx_pat, both optional")
if set(jobs) != {"gate", "pack", "marketplace", "openvsx", "release"}:
    err(f"jobs are {sorted(jobs)}")
# Every mention of a secret, by job and step.
for jn, job in jobs.items():
    for i, st in enumerate(job.get("steps") or []):
        for k, v in (st.get("env") or {}).items():
            for m in re.finditer(r"secrets\.(\w+)([^}]*)\}\}", str(v)):
                where = (jn, st.get("name"), k, m.group(1), m.group(2).strip())
                if jn == "gate":
                    if where[4] != "!= ''":
                        err(f"gate reads {m.group(1)} as a value, not as `!= ''`")
                elif (jn, where[1], k, where[3]) not in {("marketplace", "Publish", "VSCE_PAT", "vsce_pat"),
                                                          ("openvsx", "Publish", "OVSX_PAT", "ovsx_pat")} or where[4]:
                    err(f"secret {m.group(1)} in {jn} / {st.get('name')} / {k}")
        if "secrets." in str(st.get("run", "")) or "secrets." in str(st.get("with", "")):
            err(f"{jn} / {st.get('name')}: a secret outside env")
    if "secrets." in str(job.get("if", "")):
        err(f"{jn}: a job-level if reads secrets")
if text.count("secrets.vsce_pat }}") != 1 or text.count("secrets.ovsx_pat }}") != 1:
    err("a token is read by more than one step")
if jobs["gate"].get("permissions") != {}:
    err("gate has permissions")
if jobs["pack"].get("permissions") != {"contents": "read"}:
    err("pack is not contents: read")
for jn in ("marketplace", "openvsx"):
    j = jobs[jn]
    if j.get("permissions") != {"contents": "read"}:
        err(f"{jn} is not contents: read")
    if f"needs.gate.outputs.{jn} == 'true'" not in str(j.get("if")):
        err(f"{jn} does not run on the gate's output")
    for st in j["steps"]:
        if str(st.get("uses", "")).startswith("actions/checkout") and "job.workflow_repository" not in str(st.get("with", {}).get("repository", "")):
            err(f"{jn} checks out the caller's repository")
    pub = [s for s in j["steps"] if s.get("name") == "Publish"]
    if len(pub) != 1 or pub[0].get("if") != "${{ !inputs.dry_run }}":
        err(f"{jn}: the Publish step does not skip on dry_run")
    if pub and "lib_path.sh\" secret" not in pub[0]["run"]:
        err(f"{jn}: the Publish step does not take the secret PATH")
    tools = [s for s in j["steps"] if s.get("id") == "tools"]
    if not tools or "setup_vscode_publish.sh" not in tools[0]["run"]:
        err(f"{jn}: vsce and ovsx are not installed by the library")
if "--ignore-scripts" not in open(wf.replace(".github/workflows/vscode-publish.yml", "scripts/setup_vscode_publish.sh")).read():
    err("setup_vscode_publish.sh does not install with --ignore-scripts")
if jobs["release"].get("uses") != "./.github/workflows/create-github-release.yml":
    err("release does not delegate to create-github-release.yml")
if "!inputs.dry_run" not in str(jobs["release"].get("if")):
    err("release runs in a dry run")
gate = [s for s in jobs["gate"]["steps"] if s.get("id") == "gate"][0]
open(f"{work}/gate.sh", "w").write(gate["run"])
if errs:
    print("\n".join("FAIL " + e for e in errs)); sys.exit(1)
PY
echo "ok   vscode-publish.yml: the gate sees booleans, each token in one step that dry_run skips, no caller code where a token is"

# ------------------------------------------------------------------ the gate
# gate <case> <want-mp> <want-ovsx> <have-mp> <have-ovsx> <dry>
gate() {
  local c="$1"; rc=0
  : > "$work/$c.out"
  env -i PATH=/usr/bin:/bin GITHUB_OUTPUT="$work/$c.out" WANT_MARKETPLACE="$2" WANT_OPENVSX="$3" \
    HAVE_MARKETPLACE="$4" HAVE_OPENVSX="$5" DRY_RUN="$6" /bin/bash -e "$work/gate.sh" > "$work/$c.log" 2>&1 || rc=$?
}
expect_gate() {  # expect_gate <case> <label> <rc> <marketplace> <openvsx>
  if [[ "$rc" != "$3" || "$(out "$1" marketplace)" != "$4" || "$(out "$1" openvsx)" != "$5" ]]; then
    bad "gate, $2: exit $rc, marketplace '$(out "$1" marketplace)', openvsx '$(out "$1" openvsx)'"; show "$1"
  else
    echo "ok   gate: $2"
  fi
}
gate g1 true true true false false; expect_gate g1 "only vsce_pat: the Marketplace, Open VSX skipped" 0 true false
grep -q 'no ovsx_pat was passed; openvsx is skipped' "$work/g1.log" || bad "gate: no notice for the skipped registry"
gate g2 true true false true false; expect_gate g2 "only ovsx_pat: Open VSX, the Marketplace skipped" 0 false true
gate g3 true true true true false; expect_gate g3 "both tokens: both" 0 true true
gate g4 true false true true false; expect_gate g4 "publish_openvsx false: the Marketplace only" 0 true false
gate g5 true true false false true; expect_gate g5 "a dry run with no token checks both" 0 true true
gate g6 true true false false false; expect_gate g6 "no token and no dry run fails" 1 false false
grep -q 'nothing to publish' "$work/g6.log" || bad "gate: no reason given for publishing nothing"

# ------------------------------------------------------------- the .vsix
# vsix <file> <publisher> <name> <version> [twice|outside|link|mismatch|nopkg]
vsix() {
  python3 - "$@" <<'PY'
import json, sys, warnings, zipfile
warnings.simplefilter("ignore")  # the duplicate member is the point
path, pub, name, ver = sys.argv[1:5]
how = sys.argv[5] if len(sys.argv) > 5 else ""
pkg = json.dumps({"publisher": pub, "name": name, "version": ver, "engines": {"vscode": "^1.90.0"}})
mver = "9.9.9" if how == "mismatch" else ver
manifest = (f'<?xml version="1.0" encoding="utf-8"?><PackageManifest Version="2.0.0">'
            f'<Metadata><Identity Language="en-US" Id="{name}" Version="{mver}" Publisher="{pub}" /></Metadata>'
            f'</PackageManifest>')
with zipfile.ZipFile(path, "w") as z:
    z.writestr("extension.vsixmanifest", manifest)
    z.writestr("[Content_Types].xml", "<Types/>")
    if how != "nopkg":
        z.writestr("extension/package.json", pkg)
    z.writestr("extension/extension.js", "exports.activate = () => {};\n")
    if how == "twice":
        z.writestr("extension/extension.js", "// again\n")
    if how == "outside":
        z.writestr("extension/../../evil.js", "x")
    if how == "link":
        zi = zipfile.ZipInfo("extension/link.js")
        zi.external_attr = (0o120777 << 16)
        z.writestr(zi, "/etc/passwd")
PY
}
sum_of() { python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$1"; }

rt="$work/rt"; mkdir -p "$rt" "$work/home"
# run <case> <mode> [NAME=value ...]: the script with nothing of this
# shell's environment.
run() {
  local c="$1" mode="$2"; shift 2
  : > "$work/$c.out"
  rc=0
  ( cd "$work" && env -i PATH="/usr/bin:/bin" HOME="$work/home" RUNNER_TEMP="$rt" \
      GITHUB_OUTPUT="$work/$c.out" "$@" /bin/bash "$script" "$mode" ) > "$work/$c.log" 2>&1 || rc=$?
}
refused() {  # refused <case> <label> <message>
  if [[ "$rc" != 1 ]] || ! grep -q -F -- "$3" "$work/$1.log"; then
    bad "$2: exit $rc; expected 1 and '$3'"; show "$1"
  elif [[ -n "$(find "$rt" -mindepth 1 -maxdepth 1 -print -quit)" ]]; then
    bad "$2: refused, and something is left in RUNNER_TEMP"
  else
    echo "ok   refused: $2"
  fi
}

# --------------------------------------------------------------------- stage
mkdir "$work/packed"
vsix "$work/packed/fixture-1.2.3.vsix" ci-helpers-fixture vscode-publish-fixture 1.2.3
run s1 stage OUT_DIR="$work/packed"
good_vsix="$work/packed/fixture-1.2.3.vsix"
good_sum="$(sum_of "$good_vsix")"
if [[ "$rc" != 0 || "$(out s1 extension_id)" != ci-helpers-fixture.vscode-publish-fixture || "$(out s1 version)" != 1.2.3 \
      || "$(out s1 vsix)" != fixture-1.2.3.vsix || "$(out s1 sha256)" != "$good_sum" ]]; then
  bad "stage of a good .vsix: exit $rc"; show s1; cat "$work/s1.out"
else
  echo "ok   stage reports the id, version, file name and sha256"
fi

stage_refused() {  # stage_refused <label> <message> <vsix args...>
  local label="$1" msg="$2"; shift 2
  rm -rf "$work/sr"; mkdir "$work/sr"
  vsix "$work/sr/x.vsix" "$@"
  run sr stage OUT_DIR="$work/sr"; refused sr "$label" "$msg"
}
stage_refused "a prerelease version" "is not X.Y.Z" pub ext 1.0.0-rc.1
stage_refused "build metadata" "is not X.Y.Z" pub ext 1.0.0+7
stage_refused "a member twice" "twice" pub ext 1.0.0 twice
stage_refused "a path outside the package" "a path outside the package" pub ext 1.0.0 outside
stage_refused "a link" "not a file or a directory" pub ext 1.0.0 link
stage_refused "a manifest that is not the package.json's" "extension.vsixmanifest names" pub ext 1.0.0 mismatch
stage_refused "no extension/package.json" "has no extension/package.json" pub ext 1.0.0 nopkg
stage_refused "a publisher with a dot" "is not one the registries take" pub.x ext 1.0.0
rm -rf "$work/sr"; mkdir "$work/sr"
run sr stage OUT_DIR="$work/sr"; refused sr "no .vsix" "found 0 entries"
vsix "$work/sr/a.vsix" pub ext 1.0.0; vsix "$work/sr/b.vsix" pub ext 1.0.0
run sr stage OUT_DIR="$work/sr"; refused sr "two .vsix files" "found 2 entries"
rm -rf "$work/sr"; mkdir "$work/sr"; printf 'not a zip' > "$work/sr/x.vsix"
run sr stage OUT_DIR="$work/sr"; refused sr "a file that is not a zip" "cannot be read as a zip"

# -------------------------------------------------------------- registries
: > "$work/registry.log"
python3 -I "$root/tests/vscode_registry_stub.py" "$work/port" "$work/registry.log" \
  "marketplace:pub.old@1.0.0" "openvsx:pub.old@1.0.0" &
server_pid=$!
for _ in $(seq 1 50); do [[ -s "$work/port" ]] && break; sleep 0.1; done
[[ -s "$work/port" ]] || { echo "FAIL premise: the stand-in registry did not start" >&2; exit 1; }
base="http://127.0.0.1:$(cat "$work/port")"
urls=(MARKETPLACE_URL="$base/gallery" OPENVSX_URL="$base/openvsx")
good=(VSIX="$good_vsix" EXPECT_SHA256="$good_sum" EXPECT_ID=ci-helpers-fixture.vscode-publish-fixture EXPECT_VERSION=1.2.3 "${urls[@]}")

# ---------------------------------------------------------------------- plan
for reg in marketplace openvsx; do
  run p0 plan "${good[@]}" REGISTRY="$reg"
  if [[ "$rc" != 0 ]] || ! grep -q "Would publish ci-helpers-fixture.vscode-publish-fixture@1.2.3" "$work/p0.log"; then
    bad "plan, $reg, a new version: exit $rc"; show p0
  else
    echo "ok   plan, $reg: a version the registry does not have passes"
  fi
done
run p1 plan "${good[@]}" REGISTRY=marketplace EXPECT_SHA256="$(printf tampered | sha256sum | cut -d' ' -f1)"
refused p1 "a .vsix that is not the pack job's" "its sha256 differs"
run p2 plan "${good[@]}" REGISTRY=marketplace EXPECT_VERSION=1.2.4; refused p2 "a version the pack job did not report" "the pack job reported"
run p3 plan "${good[@]}" REGISTRY=marketplace EXPECT_ID=other.ext; refused p3 "an id the pack job did not report" "the pack job reported"
run p4 plan "${good[@]}" REGISTRY=npm; refused p4 "an unknown registry" "REGISTRY must be marketplace or openvsx"
run p5 plan "${good[@]}" REGISTRY=openvsx OPENVSX_URL=http://example.invalid; refused p5 "a plain-http registry that is not loopback" "must be https://"

vsix "$work/old.vsix" pub old 1.0.0
old=(VSIX="$work/old.vsix" EXPECT_SHA256="$(sum_of "$work/old.vsix")" EXPECT_ID=pub.old EXPECT_VERSION=1.0.0 "${urls[@]}")
for reg in marketplace openvsx; do
  run p6 plan "${old[@]}" REGISTRY="$reg"; refused p6 "$reg: a version the registry has" "is already on"
done
vsix "$work/broken.vsix" pub broken 1.0.0
broken=(VSIX="$work/broken.vsix" EXPECT_SHA256="$(sum_of "$work/broken.vsix")" EXPECT_ID=pub.broken EXPECT_VERSION=1.0.0 "${urls[@]}")
for reg in marketplace openvsx; do
  run p7 plan "${broken[@]}" REGISTRY="$reg"; refused p7 "$reg: a registry that answers 500" "gave no clear answer"
done

# ------------------------------------------------------------------- publish
# The stand-in tool: records its argv, cwd and environment names, checks the
# token, then lists the version on the stand-in registry (or fails, or
# lists nothing).
tool="$work/tool.js"
cat > "$tool" <<'JS'
const fs = require("fs");
const http = require("http");
const [, , ...args] = process.argv;
const rec = process.env.REC_FILE_FROM_TEST;
const env = Object.keys(process.env).sort();
const token = process.env.VSCE_PAT || process.env.OVSX_PAT || "";
fs.writeFileSync(process.argv[1] + ".rec", JSON.stringify({args, cwd: process.cwd(), env, token,
  cmdline: fs.readFileSync("/proc/self/cmdline", "utf8")}));
const mode = fs.readFileSync(process.argv[1] + ".mode", "utf8").trim();
if (mode === "fail") { console.error("stand-in: refused by the registry"); process.exit(1); }
if (mode === "silent") process.exit(0);
const [reg, base, id, ver] = mode.split(" ");
const u = new URL(`${base}/add/${reg}/${id}/${ver}`);
const req = http.request(u, {method: "POST"}, (r) => { r.resume(); r.on("end", () => process.exit(r.statusCode === 200 ? 0 : 1)); });
req.on("error", () => process.exit(1));
req.end();
JS
# rec <field>: one field of the record; a list prints space-separated.
rec() { python3 -c 'import json,sys; v=json.load(open(sys.argv[1]))[sys.argv[2]]; print(" ".join(v) if isinstance(v, list) else v)' "$tool.rec" "$1"; }

vsce_token="vsce-stand-in-$$-$RANDOM"
ovsx_token="ovsx-stand-in-$$-$RANDOM"
pub=(NODE_BIN="$node_bin" TOOL_JS="$tool" LISTED_TRIES=1)

n=0
for reg in marketplace openvsx; do
  n=$((n + 1))
  ver="2.0.$n"
  vsix "$work/new-$reg.vsix" pub fresh "$ver"
  new=(VSIX="$work/new-$reg.vsix" EXPECT_SHA256="$(sum_of "$work/new-$reg.vsix")" EXPECT_ID=pub.fresh EXPECT_VERSION="$ver" "${urls[@]}")
  if [[ "$reg" == marketplace ]]; then mine="$vsce_token"; var=VSCE_PAT; other=OVSX_PAT; else mine="$ovsx_token"; var=OVSX_PAT; other=VSCE_PAT; fi
  echo "$reg $base pub.fresh $ver" > "$tool.mode"; rm -f "$tool.rec"
  run u1 publish "${new[@]}" "${pub[@]}" REGISTRY="$reg" VSCE_PAT="$vsce_token" OVSX_PAT="$ovsx_token" STRAY_FROM_STEP=1
  if [[ "$rc" != 0 || "$(out u1 published)" != true ]] || ! grep -q "Published pub.fresh@$ver" "$work/u1.log"; then
    bad "publish, $reg: exit $rc"; show u1
  else
    echo "ok   publish, $reg: the tool ran and the registry lists the version"
  fi
  [[ "$(rec args)" == "publish --packagePath $work/new-$reg.vsix" ]] || bad "publish, $reg: arguments $(rec args)"
  [[ "$(rec token)" == "$mine" ]] || bad "publish, $reg: the tool did not get its token"
  rec cmdline | grep -q -F -- "$mine" && bad "publish, $reg: the token is in the tool's argv"
  envs="$(rec env)"
  [[ " $envs " != *" $other "* ]] || bad "publish, $reg: the other registry's token reached the tool"
  [[ " $envs " != *" STRAY_FROM_STEP "* && " $envs " != *" RUNNER_TEMP "* && " $envs " != *" GITHUB_OUTPUT "* ]] \
    || bad "publish, $reg: the step's environment reached the tool: $envs"
  [[ " $envs " == *" $var "* ]] || bad "publish, $reg: no $var in the tool's environment"
  [[ "$(rec cwd)" == "$rt"/vscode-publish.* ]] || bad "publish, $reg: the tool ran in $(rec cwd), not a private directory"
  grep -q -F -e "$vsce_token" -e "$ovsx_token" "$work/u1.log" && bad "publish, $reg: a token is in the log"
  [[ -z "$(find "$rt" -mindepth 1 -maxdepth 1 -print -quit)" ]] || bad "publish, $reg: something is left in RUNNER_TEMP"
  echo "ok   publish, $reg: the token only in the tool's environment, never in argv, nothing else of the step's"

  # The same version again: refused before the tool runs.
  rm -f "$tool.rec"
  run u2 publish "${new[@]}" "${pub[@]}" REGISTRY="$reg" "$var=$mine"; refused u2 "$reg: a second publish of one version" "is already on"
  [[ ! -e "$tool.rec" ]] || bad "publish, $reg: the tool ran for a version the registry has"
done

vsix "$work/n3.vsix" pub fresh 3.0.0
n3=(VSIX="$work/n3.vsix" EXPECT_SHA256="$(sum_of "$work/n3.vsix")" EXPECT_ID=pub.fresh EXPECT_VERSION=3.0.0 "${urls[@]}")
rm -f "$tool.rec"
run u3 publish "${n3[@]}" "${pub[@]}" REGISTRY=marketplace OVSX_PAT="$ovsx_token"; refused u3 "the Marketplace with no VSCE_PAT" "no VSCE_PAT"
[[ ! -e "$tool.rec" ]] || bad "publish: the tool ran with no token"
run u4 publish "${n3[@]}" "${pub[@]}" REGISTRY=openvsx OVSX_PAT="two words"; refused u4 "a token with whitespace" "OVSX_PAT holds whitespace"
echo fail > "$tool.mode"
run u5 publish "${n3[@]}" "${pub[@]}" REGISTRY=openvsx OVSX_PAT="$ovsx_token"; refused u5 "a tool that fails" "publishing pub.fresh@3.0.0 to Open VSX failed"
[[ "$(out u5 published)" == "" ]] || bad "publish: published=true after a failure"
echo silent > "$tool.mode"
run u6 publish "${n3[@]}" "${pub[@]}" REGISTRY=openvsx OVSX_PAT="$ovsx_token"
if [[ "$rc" != 0 || "$(out u6 published)" != true ]] || ! grep -q "::warning::.*does not list it yet" "$work/u6.log"; then
  bad "publish: a version not listed afterwards is not a warning (exit $rc)"; show u6
else
  echo "ok   publish: a version the registry does not list yet is a warning"
fi
run u7 publish "${n3[@]}" REGISTRY=openvsx OVSX_PAT="$ovsx_token" NODE_BIN=node TOOL_JS="$tool"
refused u7 "a relative NODE_BIN" "NODE_BIN must be an absolute path"

exit "$fail"
