#!/usr/bin/env bash
# SCRIPT: vscode_publish_verdicts.sh
# DESCRIPTION: vscode-publish.yml and scripts/vscode_publish.sh with
#              scripts/vscode_publish.py, as the workflow runs them.
#              The wiring: a gate job with no permissions that sees each
#              token only as `!= ''`, a pack job with `contents: read`, no
#              secret and the caller's package_command, each token in one
#              step of its own job that dry_run skips, no caller checkout,
#              no Node and no npm in a publish job, the release by
#              create-github-release.yml.
#              gate, the step as written: one token publishes to that
#              registry and skips the other, a dry run checks both, no
#              token at all fails.
#              stage: the id, version and sha256 of a .vsix; no .vsix, two,
#              a prerelease version, an entry twice (also by case), a path
#              outside the package, a link, a manifest that is not the
#              package.json's and a non-ASCII look-alike id are refused.
#              plan against tests/vscode_registry_stub.py: a .vsix whose
#              sha256, id or version is not the pack job's is refused, a
#              version either registry has is refused, a registry that
#              answers 500 is refused, a host other than the registry's is
#              refused.
#              publish against the stand-in: a new extension (POST), a new
#              version (PUT), Open VSX, each with the right credential, the
#              token in no argv and no log, the other token not passed; a
#              wrong token, a version the registry has, a 429 tried again,
#              and a 500, a redirect, an oversized or a deeply nested answer to
#              the upload
#              reported as unsure and not sent twice.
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

for tool in python3; do
  command -v "$tool" >/dev/null 2>&1 || { echo "FAIL premise: $tool is not installed" >&2; exit 1; }
done

python3 "$root/tests/deploy_script_env.py" "$script" > /dev/null || exit 1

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
    for st in j["steps"]:
        blob = str(st.get("uses", "")) + str(st.get("run", ""))
        if "setup-node" in blob or re.search(r"\b(npm|npx|node|vsce|ovsx)\b", str(st.get("run", ""))):
            err(f"{jn} / {st.get('name')}: Node, npm or a CLI in a job with a token")
pack = jobs["pack"]["steps"]
pk = [s for s in pack if s.get("name") == "Package"]
if not pk or pk[0].get("env", {}).get("PACKAGE_COMMAND") != "${{ inputs.package_command }}" or "VSIX_OUT" not in pk[0]["run"]:
    err("pack does not run package_command with VSIX_OUT")
if "npm ci" in str([s.get("run") for s in pack if s.get("name") != "Build"]):
    err("pack installs something of its own")
if jobs["release"].get("uses") != "./.github/workflows/create-github-release.yml":
    err("release does not delegate to create-github-release.yml")
if "!inputs.dry_run" not in str(jobs["release"].get("if")):
    err("release runs in a dry run")
if jobs["release"].get("with") != {"release_tag": "${{ inputs.tag_prefix }}${{ needs.pack.outputs.version }}",
                                   "tag_prefix": "${{ inputs.tag_prefix }}"}:
    err(f"release is not called with <tag_prefix><version> and tag_prefix: {jobs['release'].get('with')}")
if doc[True]["workflow_call"]["inputs"].get("tag_prefix") != {"type": "string", "default": ""}:
    err("tag_prefix is not a string input that defaults to empty")
gate = [s for s in jobs["gate"]["steps"] if s.get("id") == "gate"][0]
open(f"{work}/gate.sh", "w").write(gate["run"])
# The release version is checked in pack, after stage and before the upload,
# so a version create-github-release.yml refuses fails before any publish.
ids = [s.get("id") for s in jobs["pack"]["steps"]]
rv = [s for s in jobs["pack"]["steps"] if s.get("id") == "release_version"]
if not rv or "stage" not in ids or not ids.index("stage") < ids.index("release_version") \
        or rv[0].get("if") != "${{ inputs.create_release }}" \
        or rv[0].get("env") != {"VERSION": "${{ steps.stage.outputs.version }}"}:
    err("pack has no release_version step after stage, on create_release, reading the staged version")
elif rv[0].get("continue-on-error") or not ids.index("release_version") < \
        [s.get("name") for s in jobs["pack"]["steps"]].index("Upload the payload"):
    err("release_version does not stop pack before the payload upload")
else:
    open(f"{work}/release_version.sh", "w").write(rv[0]["run"])
if errs:
    print("\n".join("FAIL " + e for e in errs)); sys.exit(1)
PY
echo "ok   vscode-publish.yml: the gate sees booleans, each token in one step that dry_run skips, no caller code, Node or CLI where a token is"

# ------------------------------------------------------------------ the gate
# The gate runs under en_US.UTF-8, where [A-Za-z] matches an e-acute, so a
# gate without LC_ALL=C fails the cases below. Without that locale they pass
# either way, so stop instead.
if ! env -i PATH=/usr/bin:/bin LC_ALL=en_US.UTF-8 /bin/bash -c '[[ "$1" =~ ^[A-Za-z]$ ]]' _ $'\xc3\xa9' 2>/dev/null; then
  echo "FAIL locale en_US.UTF-8 is missing or does not widen [A-Za-z]; the LC_ALL=C cases would prove nothing (sudo locale-gen en_US.UTF-8)"
  exit 1
fi
# gate <case> <want-mp> <want-ovsx> <have-mp> <have-ovsx> <dry> [tag_prefix]
gate() {
  local c="$1"; rc=0
  : > "$work/$c.out"
  env -i PATH=/usr/bin:/bin LC_ALL=en_US.UTF-8 GITHUB_OUTPUT="$work/$c.out" WANT_MARKETPLACE="$2" WANT_OPENVSX="$3" \
    HAVE_MARKETPLACE="$4" HAVE_OPENVSX="$5" DRY_RUN="$6" TAG_PREFIX="${7:-}" /bin/bash -e "$work/gate.sh" > "$work/$c.log" 2>&1 || rc=$?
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
# tag_prefix is checked before anything is published.
n=0
for p in v release- ext.v_2 aaaaaaaaaaaaaaaaaaaa; do
  n=$((n + 1)); gate "gp$n" true true true true false "$p"; expect_gate "gp$n" "tag_prefix '$p' is accepted" 0 true true
done
for p in -v .v 'a..b' 'v/' 'v x' 'v$(id)' $'v\nx' $'\xc3\xa9' aaaaaaaaaaaaaaaaaaaaa; do
  n=$((n + 1)); gate "gp$n" true true true true false "$p"
  if [[ "$rc" != 1 ]] || ! grep -q 'tag_prefix must be empty' "$work/gp$n.log" || [[ -s "$work/gp$n.out" ]]; then
    bad "gate: tag_prefix $(printf '%q' "$p") is not refused before any output"; show "gp$n"
  else
    echo "ok   gate: tag_prefix $(printf '%q' "$p") is refused"
  fi
done

# The release version: what create-github-release.yml accepts after tag_prefix.
relver() {  # relver <version> <rc>
  rc=0
  env -i PATH=/usr/bin:/bin LC_ALL=en_US.UTF-8 VERSION="$1" /bin/bash -e "$work/release_version.sh" > "$work/rv.log" 2>&1 || rc=$?
  if [[ "$rc" != "$2" ]] || { [[ "$2" == 1 ]] && ! grep -q 'create_release needs a' "$work/rv.log"; }; then
    bad "release version $(printf '%q' "$1"): exit $rc, want $2"; cat "$work/rv.log"
  else
    echo "ok   release version $(printf '%q' "$1"): exit $rc"
  fi
}
for v in 1.2.3 10.0.0-rc1 1.2.3-rc.4; do relver "$v" 0; done
for v in '' 1.2 1.2.3-beta.1 v1.2.3 1.2.3+build $'1.2.3\nx' $'1.\xd9\xa1.3'; do relver "$v" 1; done
# The refused value is echoed with only A-Z a-z 0-9 . _ + - kept, so it
# cannot start a workflow command or split the error line.
relver $'1.2\n::warning::x%0Ay' 1
if grep -q '::warning::' "$work/rv.log" || grep -q '%0A' "$work/rv.log" || [[ "$(wc -l < "$work/rv.log")" != 1 ]]; then
  bad "release version: the refused value reaches the log unmasked"; cat "$work/rv.log"
else
  echo "ok   release version: the refused value is masked in the error"
fi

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
    if how == "casetwice":
        z.writestr("extension/Extension.js", "// again\n")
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
stage_refused "a member twice by case" "twice" pub ext 1.0.0 casetwice
stage_refused "a path outside the package" "a path outside the package" pub ext 1.0.0 outside
stage_refused "a link" "not a file or a directory" pub ext 1.0.0 link
stage_refused "a manifest that is not the package.json's" "extension.vsixmanifest names" pub ext 1.0.0 mismatch
stage_refused "no extension/package.json" "has no extension/package.json" pub ext 1.0.0 nopkg
stage_refused "a publisher with a dot" "is not one the registries take" pub.x ext 1.0.0
stage_refused "a publisher with a Kelvin sign" "is not one the registries take" $'\u212a'pub ext 1.0.0
rm -rf "$work/sr"; mkdir "$work/sr"
run sr stage OUT_DIR="$work/sr"; refused sr "no .vsix" "package_command wrote no .vsix"
vsix "$work/sr/a.vsix" pub ext 1.0.0; vsix "$work/sr/b.vsix" pub ext 1.0.0
run sr stage OUT_DIR="$work/sr"; refused sr "two .vsix files" "found 2 entries"
rm -rf "$work/sr"; mkdir "$work/sr"; printf 'not a zip' > "$work/sr/x.vsix"
run sr stage OUT_DIR="$work/sr"; refused sr "a file that is not a zip" "cannot be read as a zip"

# -------------------------------------------------------------- registries
: > "$work/registry.log"
vsce_token="vsce-stand-in-$$-$RANDOM"
STUB_TOKEN="$vsce_token" python3 -I "$root/tests/vscode_registry_stub.py" "$work/port" "$work/registry.log" \
  "marketplace:pub.old@1.0.0" "openvsx:pub.old@1.0.0" &
server_pid=$!
for _ in $(seq 1 50); do [[ -s "$work/port" ]] && break; sleep 0.1; done
[[ -s "$work/port" ]] || { echo "FAIL premise: the stand-in registry did not start" >&2; exit 1; }
base="http://127.0.0.1:$(cat "$work/port")"
urls=(MARKETPLACE_URL="$base" OPENVSX_URL="$base")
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
run p5 plan "${good[@]}" REGISTRY=openvsx OPENVSX_URL=http://example.invalid; refused p5 "a plain-http registry that is not loopback" "must be https://open-vsx.org"
run p5 plan "${good[@]}" REGISTRY=marketplace MARKETPLACE_URL=https://evil.example; refused p5 "another https host" "must be https://marketplace.visualstudio.com"
run p5 plan "${good[@]}" REGISTRY=marketplace MARKETPLACE_URL=http://127.0.0.1:99999; refused p5 "a loopback port over 65535" "must be https://marketplace.visualstudio.com"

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
# One token for both registries: the stand-in checks the shape of each
# credential (Basic OAuth:<token> for the Marketplace, Bearer for Open VSX).
pub=(LISTED_TRIES=1 "${urls[@]}")
other_token="other-stand-in-$$-$RANDOM"
mk() {  # mk <name> <version>: sets one=(...) for that .vsix
  vsix "$work/$1-$2.vsix" pub "$1" "$2"
  one=(VSIX="$work/$1-$2.vsix" EXPECT_SHA256="$(sum_of "$work/$1-$2.vsix")" EXPECT_ID="pub.$1" EXPECT_VERSION="$2")
}
writes() { grep -c -E "^(PUT|POST) /(_apis/gallery|api/-/publish)" "$work/registry.log" || true; }
leak() {  # leak <case>: the token anywhere it must not be
  if grep -q -F -e "$vsce_token" -e "$other_token" "$work/$1.log" "$work/$1.out"; then bad "$1: a token is in the log or the outputs"; fi
}
ok_pub() {  # ok_pub <case> <label> <method> <path-start>
  if [[ "$rc" != 0 || "$(out "$1" published)" != true ]] || ! grep -q "^Published " "$work/$1.log"; then
    bad "$2: exit $rc"; show "$1"
  elif ! tail -n 3 "$work/registry.log" | grep -q "^$3 $4.* auth=ok$"; then
    bad "$2: the stand-in saw no $3 $4 with the right credential"; tail -n 5 "$work/registry.log"
  elif [[ -n "$(find "$rt" -mindepth 1 -maxdepth 1 -print -quit)" ]]; then
    bad "$2: something is left in RUNNER_TEMP"
  else
    echo "ok   publish: $2"
  fi
  leak "$1"
}

mk fresh 1.0.0
run u1 publish "${one[@]}" "${pub[@]}" REGISTRY=marketplace VSCE_PAT="$vsce_token" OVSX_PAT="$other_token"
ok_pub u1 "a new extension on the Marketplace is created (POST)" POST "/_apis/gallery/publishers/pub/extensions?api-version=7.2-preview.2"
mk fresh 1.0.1
run u2 publish "${one[@]}" "${pub[@]}" REGISTRY=marketplace VSCE_PAT="$vsce_token"
ok_pub u2 "a new version on the Marketplace is an update (PUT)" PUT "/_apis/gallery/publishers/pub/extensions/fresh?api-version=7.2-preview.2"
run u3 publish "${one[@]}" "${pub[@]}" REGISTRY=openvsx OVSX_PAT="$vsce_token" VSCE_PAT="$other_token"
ok_pub u3 "Open VSX takes the .vsix (POST /api/-/publish)" POST "/api/-/publish"
n="$(writes)"
run u4 publish "${one[@]}" "${pub[@]}" REGISTRY=openvsx OVSX_PAT="$vsce_token"; refused u4 "a second publish of one version" "is already on"
[[ "$(writes)" == "$n" ]] || bad "publish: a second publish reached the upload"
mk fresh 1.0.2
run u5 publish "${one[@]}" "${pub[@]}" REGISTRY=marketplace VSCE_PAT="$other_token"; refused u5 "a wrong token" "HTTP 401"
leak u5
run u6 publish "${one[@]}" "${pub[@]}" REGISTRY=marketplace OVSX_PAT="$vsce_token"; refused u6 "the Marketplace with no VSCE_PAT" "no VSCE_PAT"
run u7 publish "${one[@]}" "${pub[@]}" REGISTRY=openvsx OVSX_PAT="two words"; refused u7 "a token with whitespace" "OVSX_PAT holds whitespace"

mk flaky 1.0.0
run u8 publish "${one[@]}" "${pub[@]}" REGISTRY=openvsx OVSX_PAT="$vsce_token"
ok_pub u8 "a 429 is waited out and tried again" POST "/api/-/publish"
[[ "$(grep -c '^POST /api/-/publish auth=ok' "$work/registry.log")" -ge 2 ]] || bad "publish: the 429 was not tried again"

for mode in lost moved huge deep; do
  mk "$mode" 1.0.0
  n="$(writes)"
  run u9 publish "${one[@]}" "${pub[@]}" REGISTRY=openvsx OVSX_PAT="$vsce_token"
  if [[ "$rc" != 1 ]] || ! grep -q "may have taken pub.$mode@1.0.0" "$work/u9.log" || [[ -n "$(out u9 published)" ]]; then
    bad "publish, $mode: not reported as unsure (exit $rc)"; show u9
  elif [[ "$(( $(writes) - n ))" != 1 ]]; then
    bad "publish, $mode: the upload was sent $(( $(writes) - n )) times"
  else
    echo "ok   publish: an upload answered '$mode' is unsure and sent once"
  fi
  leak u9
done

# A version the registry does not list after the upload is a warning, not
# a failure: the upload was taken.
mk hidden 1.0.0
run u10 publish "${one[@]}" "${pub[@]}" REGISTRY=openvsx OVSX_PAT="$vsce_token"
if [[ "$rc" != 0 || "$(out u10 published)" != true ]] || ! grep -q "::warning::.*does not list it yet" "$work/u10.log"; then
  bad "publish: a version not listed afterwards is not a warning (exit $rc)"; show u10
else
  echo "ok   publish: a version the registry does not list yet is a warning"
fi

# The client's environment, read from /proc while it waits out a 429: the
# token of its registry and nothing else of the step's.
mk slow 1.0.0
run u12 publish "${one[@]}" "${pub[@]}" REGISTRY=openvsx OVSX_PAT="$vsce_token" VSCE_PAT="$other_token" STRAY_FROM_STEP=1 &
job=$!
cpid=""
for _ in $(seq 1 40); do
  cpid="$(pgrep -f 'vscode_publish[.]py publish openvsx .*slow' | head -n 1 || true)"
  [[ -z "$cpid" ]] || break
  sleep 0.1
done
names=""
if [[ -n "$cpid" ]]; then names="$(tr '\0' '\n' < "/proc/$cpid/environ" | sed 's/=.*//' | sort | tr '\n' ' ')"; fi
wait "$job" || true
extra="$(printf '%s\n' $names | grep -v -x -E 'OVSX_PAT|MARKETPLACE_URL|OPENVSX_URL|PATH|LANG|PWD|SHLVL|_' || true)"
if [[ -z "$cpid" ]]; then
  bad "publish: the client was not seen while it waited"
elif [[ " $names " != *" OVSX_PAT "* || -n "$extra" ]]; then
  bad "publish: the client's environment is '$names'"
else
  echo "ok   publish: the client's environment holds its token and nothing else of the step's"
fi

# The token never reaches argv: the client is started with the registry,
# the file and the extension only.
client_line="$(grep -E '^  client=\(python3 ' "$script" || true)"
if [[ -z "$client_line" || "$client_line" == *PAT* || "$client_line" == *token* ]]; then
  bad "publish: the client is not started with argv free of the token: $client_line"
else
  echo "ok   publish: the client's argv holds no token"
fi

exit "$fail"
