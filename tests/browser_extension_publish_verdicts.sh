#!/usr/bin/env bash
# SCRIPT: browser_extension_publish_verdicts.sh
# DESCRIPTION: browser-extension-publish.yml and
#              scripts/browser_extension_publish.sh with
#              scripts/browser_extension_publish.py, as the workflow runs them.
#              The wiring: a gate job with no permissions that sees each
#              secret only as `!= ''`, a pack job with `contents: read` and no
#              secret, each store's secrets in one step of its own job that
#              dry_run skips, no caller checkout, no Node and no store CLI in
#              a store job.
#              gate, the step as written: one store's secrets publish to that
#              store and skip the others, some of a store's secrets fail, a
#              dry run checks all, none at all fails.
#              stage: the zip's version, gecko id and sha256; a link, a bad
#              version, a manifest_version 4, a bad gecko id and no
#              manifest.json are refused; a zip with an entry twice, a path
#              outside or a link is refused by info.
#              plan against tests/browser_store_stub.py: a zip whose sha256
#              or version is not the pack job's, bad store ids, a version AMO
#              lists, an AMO 500 and a host other than the store's are
#              refused.
#              publish against the stand-in: Chrome (OAuth, fetchStatus,
#              upload, publish), AMO (JWT, upload, validation, PUT, signing),
#              Edge (ApiKey, upload and publish operations), each with the
#              right credential, no credential in argv or a log; a wrong
#              credential, a version the store has, a 429 tried again, an
#              upload answered 500 or 302 reported as unsure and sent once,
#              AMO signing still pending reported as pending.
#              No real store is contacted.
# USAGE: bash tests/browser_extension_publish_verdicts.sh
# ----------------------------------------------------
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
script="$root/scripts/browser_extension_publish.sh"
wf="$root/.github/workflows/browser-extension-publish.yml"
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
python3 - "$wf" "$work" <<'PY' || { echo "FAIL browser-extension-publish.yml is not wired as this test expects" >&2; exit 1; }
import re, sys, yaml
wf, work = sys.argv[1], sys.argv[2]
text = open(wf).read()
doc = yaml.safe_load(text)
jobs = doc["jobs"]
errs = []
def err(m): errs.append(m)
own = {"chrome": ["chrome_client_id", "chrome_client_secret", "chrome_refresh_token"],
       "firefox": ["amo_api_key", "amo_api_secret"], "edge": ["edge_client_id", "edge_api_key"]}
secrets = doc[True]["workflow_call"]["secrets"]
if set(secrets) != {s for v in own.values() for s in v} or any(s.get("required") for s in secrets.values()):
    err("the secrets are not the seven store secrets, all optional")
if set(jobs) != {"gate", "pack", "chrome", "firefox", "edge"}:
    err(f"jobs are {sorted(jobs)}")
for jn, job in jobs.items():
    for st in job.get("steps") or []:
        for k, v in (st.get("env") or {}).items():
            for m in re.finditer(r"secrets\.(\w+)([^}]*)\}\}", str(v)):
                if jn == "gate":
                    if m.group(2).strip() != "!= ''":
                        err(f"gate reads {m.group(1)} as a value, not as `!= ''`")
                elif st.get("name") != "Publish" or m.group(1) not in own.get(jn, []) \
                        or k != m.group(1).upper() or m.group(2).strip():
                    err(f"secret {m.group(1)} in {jn} / {st.get('name')} / {k}")
        if "secrets." in str(st.get("run", "")) or "secrets." in str(st.get("with", "")):
            err(f"{jn} / {st.get('name')}: a secret outside env")
    if "secrets." in str(job.get("if", "")):
        err(f"{jn}: a job-level if reads secrets")
for s in secrets:
    if text.count(f"secrets.{s} }}}}") != 1:
        err(f"{s} is read by more than one step")
if jobs["gate"].get("permissions") != {}:
    err("gate has permissions")
if jobs["pack"].get("permissions") != {"contents": "read"}:
    err("pack is not contents: read")
for jn in own:
    j = jobs[jn]
    if j.get("permissions") != {"contents": "read"}:
        err(f"{jn} is not contents: read")
    if f"needs.gate.outputs.{jn} == 'true'" not in str(j.get("if")):
        err(f"{jn} does not run on the gate's output")
    for st in j["steps"]:
        if str(st.get("uses", "")).startswith("actions/checkout") and "job.workflow_repository" not in str(st.get("with", {}).get("repository", "")):
            err(f"{jn} checks out the caller's repository")
        blob = str(st.get("uses", "")) + str(st.get("run", ""))
        if "setup-node" in blob or re.search(r"\b(npm|npx|node|web-ext|chrome-webstore-upload)\b", str(st.get("run", ""))):
            err(f"{jn} / {st.get('name')}: Node, npm or a store CLI in a job with a secret")
    pub = [s for s in j["steps"] if s.get("name") == "Publish"]
    if len(pub) != 1 or pub[0].get("if") != "${{ !inputs.dry_run }}":
        err(f"{jn}: the Publish step does not skip on dry_run")
    if pub and "lib_path.sh\" secret" not in pub[0]["run"]:
        err(f"{jn}: the Publish step does not take the secret PATH")
    for name in own[jn]:
        if pub and name.upper() not in pub[0]["run"]:
            err(f"{jn}: the Publish step's env scrub drops {name.upper()}")
gate = [s for s in jobs["gate"]["steps"] if s.get("id") == "gate"][0]
open(f"{work}/gate.sh", "w").write(gate["run"])
if errs:
    print("\n".join("FAIL " + e for e in errs)); sys.exit(1)
PY
echo "ok   browser-extension-publish.yml: the gate sees booleans, each store's secrets in one step that dry_run skips, no caller code, Node or CLI where a secret is"

# ------------------------------------------------------------------ the gate
# gate <case> <dry> NAME=value ...: every WANT_ and IDS_ true and HAVE_ false unless given.
gate() {
  local c="$1" dry="$2"; shift 2; rc=0
  : > "$work/$c.out"
  local base=(WANT_CHROME=true WANT_FIREFOX=true WANT_EDGE=true)
  for n in CHROME_CLIENT_ID CHROME_CLIENT_SECRET CHROME_REFRESH_TOKEN AMO_API_KEY AMO_API_SECRET EDGE_CLIENT_ID EDGE_API_KEY; do
    base+=("HAVE_$n=false")
  done
  env -i PATH=/usr/bin:/bin GITHUB_OUTPUT="$work/$c.out" "${base[@]}" IDS_CHROME=true IDS_FIREFOX=true IDS_EDGE=true DRY_RUN="$dry" "$@" \
    /bin/bash -e "$work/gate.sh" > "$work/$c.log" 2>&1 || rc=$?
}
expect_gate() {  # expect_gate <case> <label> <rc> <chrome> <firefox> <edge>
  local got="$(out "$1" chrome) $(out "$1" firefox) $(out "$1" edge)"
  if [[ "$rc" != "$3" || "$got" != "$4 $5 $6" ]]; then
    bad "gate, $2: exit $rc, chrome firefox edge = '$got'"; show "$1"
  else
    echo "ok   gate: $2"
  fi
}
amo=(HAVE_AMO_API_KEY=true HAVE_AMO_API_SECRET=true)
chrome=(HAVE_CHROME_CLIENT_ID=true HAVE_CHROME_CLIENT_SECRET=true HAVE_CHROME_REFRESH_TOKEN=true)
edge=(HAVE_EDGE_CLIENT_ID=true HAVE_EDGE_API_KEY=true)
gate g1 false "${amo[@]}"; expect_gate g1 "only AMO's secrets: Firefox, the others skipped" 0 false true false
grep -q 'no secret for chrome was passed' "$work/g1.log" || bad "gate: no notice for a skipped store"
gate g2 false "${chrome[@]}" "${edge[@]}"; expect_gate g2 "Chrome and Edge: both, Firefox skipped" 0 true false true
gate g3 false "${chrome[@]}" "${amo[@]}" "${edge[@]}" WANT_EDGE=false; expect_gate g3 "publish_edge false: Edge off" 0 true true false
gate g4 true; expect_gate g4 "a dry run with no secret checks all three" 0 true true true
gate g5 false; expect_gate g5 "no secret and no dry run fails" 1 false false false
grep -q 'nothing to publish' "$work/g5.log" || bad "gate: no reason given for publishing nothing"
gate g6 false "${amo[@]}" HAVE_CHROME_CLIENT_ID=true HAVE_CHROME_REFRESH_TOKEN=true
expect_gate g6 "only some of Chrome's secrets fails" 1 false true false
grep -q 'chrome has only some of its secrets; missing: chrome_client_secret' "$work/g6.log" || { bad "gate: the missing secret is not named"; show g6; }
gate g7 true HAVE_EDGE_API_KEY=true; expect_gate g7 "some of Edge's secrets fails a dry run too" 1 true true false
gate g8 true IDS_CHROME=false IDS_EDGE=false
expect_gate g8 "a dry run with no store ids checks Firefox only" 0 false true false
grep -q 'a dry run checks chrome only with its store id' "$work/g8.log" || bad "gate: no notice for a dry run that skips a store"
gate g9 false "${chrome[@]}" IDS_CHROME=false; expect_gate g9 "secrets without ids still run the store (it refuses, with the reason)" 0 true false false

# ------------------------------------------------------------- the zips
# ext <name> <version> <gecko-id> [link|mv4|nomanifest]: the tree $work/<name>, and $work/<name>.z empty
ext() {
  [[ "$1" =~ ^[a-z0-9.-]+$ ]] || { echo "FAIL premise: ext name '$1'" >&2; exit 1; }
  local d="$work/$1"; shift
  python3 - "$d" "$@" <<'PY'
import json, os, shutil, sys
d, ver, gecko = sys.argv[1:4]
# A fresh tree and an empty $d.z for the zip.
for p in (d, d + ".z"):
    shutil.rmtree(p, ignore_errors=True)
os.makedirs(d + "/icons"); os.makedirs(d + ".z")
how = sys.argv[4] if len(sys.argv) > 4 else ""
m = {"manifest_version": 4 if how == "mv4" else 3, "name": "fixture", "version": ver}
if gecko:
    m["browser_specific_settings"] = {"gecko": {"id": gecko}}
if how != "nomanifest":
    open(f"{d}/manifest.json", "w").write(json.dumps(m))
open(f"{d}/background.js", "w").write("// nothing\n")
open(f"{d}/icons/a.txt", "w").write("a\n")
if how == "link":
    os.symlink("/etc/passwd", f"{d}/icons/link")
if how in ("mv2float", "geckonull"):
    m = json.loads(open(f"{d}/manifest.json").read())
    if how == "mv2float":
        m["manifest_version"] = 2.0
    else:
        m["browser_specific_settings"] = {"gecko": {"id": None}}
    open(f"{d}/manifest.json", "w").write(json.dumps(m))
if how == "badname":
    open(os.fsencode(d) + b"/a\xff.js", "w").write("1")
if how == "git":
    os.makedirs(f"{d}/.git"); open(f"{d}/.git/config", "w").write("[core]\n")
if how == "lib":
    os.makedirs(f"{d}/.ci-helpers-scripts/scripts")
PY
}
# badzip <file> <twice|outside|link>
badzip() {
  python3 - "$@" <<'PY'
import json, sys, warnings, zipfile
warnings.simplefilter("ignore")
path, how = sys.argv[1:3]
with zipfile.ZipFile(path, "w") as z:
    z.writestr("manifest.json", json.dumps({"manifest_version": 3, "name": "x", "version": "1.0"}))
    z.writestr("a.js", "1")
    if how == "twice":
        z.writestr("A.js", "2")
    if how == "outside":
        z.writestr("../evil.js", "x")
    if how == "link":
        zi = zipfile.ZipInfo("l.js"); zi.external_attr = 0o120777 << 16; z.writestr(zi, "/etc/passwd")
if how == "crc":
    # One byte of the stored manifest.json changed: its CRC no longer matches.
    with zipfile.ZipFile(path) as z:
        off = z.getinfo("manifest.json").header_offset + 30 + len("manifest.json")
    data = bytearray(open(path, "rb").read()); data[off] ^= 0x01; open(path, "wb").write(bytes(data))
PY
}
sum_of() { python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$1"; }

rt="$work/rt"; mkdir -p "$rt" "$work/home"
run() {
  local c="$1" mode="$2"; shift 2
  : > "$work/$c.out"
  rc=0
  ( cd "$work" && env -i PATH="/usr/bin:/bin" HOME="$work/home" RUNNER_TEMP="$rt" POLL_SECONDS=0 \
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
# stage <case> <name> <version> <gecko> [how]: zips into $work/<name>.out.d
stage() {
  local c="$1" n="$2"; shift 2
  ext "$n" "$@"
  run "$c" stage SOURCE_DIR="$work/$n" OUT_DIR="$work/$n.z"
}
stage s1 good 1.2.3 fixture@ci-helpers.invalid
good_zip="$work/good.z/extension.zip"
if [[ "$rc" != 0 || "$(out s1 version)" != 1.2.3 || "$(out s1 gecko_id)" != fixture@ci-helpers.invalid \
      || "$(out s1 zip)" != extension.zip || "$(out s1 sha256)" != "$(sum_of "$good_zip")" ]]; then
  bad "stage of a good extension: exit $rc"; show s1; cat "$work/s1.out"
else
  echo "ok   stage reports the version, gecko id, file name and sha256"
fi
first="$(sum_of "$good_zip")"
stage s1b good 1.2.3 fixture@ci-helpers.invalid
[[ "$(sum_of "$work/good.z/extension.zip")" == "$first" ]] && echo "ok   stage: the same tree zips to the same sha256" \
  || bad "stage: the zip is not reproducible"
python3 -c 'import sys,zipfile; n=zipfile.ZipFile(sys.argv[1]).namelist(); sys.exit(n != sorted(n) or "manifest.json" not in n)' "$good_zip" \
  || bad "stage: the zip is not sorted or has no manifest.json at its root"

stage sr x 1.0 "" link; refused sr "a link in the extension" "is not a regular file"
stage sr x 1.0 "" git; refused sr "a checkout (.git) as the extension" "point extension_dir at the built extension"
stage sr x 1.0 "" lib; refused sr "the workspace root, with the library's copy" "point extension_dir at the built extension"
stage sr x 1.0.0.0.0 ""; refused sr "five version parts" "is not 1 to 4 dot-separated"
stage sr x 1.65536 ""; refused sr "a part over 65535" "is not 1 to 4 dot-separated"
stage sr x 01.0 ""; refused sr "a leading zero" "is not 1 to 4 dot-separated"
stage sr x 1.0-beta ""; refused sr "a prerelease suffix" "is not 1 to 4 dot-separated"
stage sr x $'1.\u0661' ""; refused sr "an Arabic-Indic digit" "is not 1 to 4 dot-separated"
stage sr x 1.0 "" mv4; refused sr "manifest_version 4" "manifest_version is not 2 or 3"
stage sr x 1.0 "no-at-sign"; refused sr "a gecko id that is neither email-like nor a uuid" "gecko id"
stage sr x 1.0 $'f\u212aoo@x.invalid'; refused sr "a gecko id with a Kelvin sign" "gecko id"
stage sr x 1.0 "" nomanifest; refused sr "no manifest.json" "has no manifest.json"
stage sr x 1.0 "" mv2float; refused sr "manifest_version 2.0, a float" "manifest_version is not 2 or 3"
stage sr x 1.0 "" geckonull; refused sr "a gecko id that is null" "gecko id None"
stage sr x 1.0 "" badname; refused sr "a file name that is not UTF-8" "is not a UTF-8 file name"
ext lk 1.0 ""; ln -s "$work/lk" "$work/lk-link"
run sr stage SOURCE_DIR="$work/lk-link/" OUT_DIR="$work/lk.z"; refused sr "a link to the extension, named with a trailing slash" "is not a directory"
rc=0; python3 -I "$root/scripts/browser_extension_publish.py" zip "$work/lk-link/" "$work/lk.z/x.zip" > "$work/bz.log" 2>&1 || rc=$?
if [[ "$rc" == 1 ]] && grep -q "is not a directory" "$work/bz.log"; then echo "ok   refused: zip of a link named with a trailing slash"; else bad "zip: a link with a trailing slash: exit $rc"; show bz; fi
for how in twice outside link crc; do
  badzip "$work/bad.zip" "$how"
  rc=0; python3 -I "$root/scripts/browser_extension_publish.py" info "$work/bad.zip" > "$work/bz.log" 2>&1 || rc=$?
  case "$how" in twice) want="twice" ;; outside) want="a path outside" ;; link) want="not a file or a directory" ;; crc) want="cannot be read from the zip" ;; esac
  if [[ "$rc" == 1 ]] && grep -q "$want" "$work/bz.log"; then echo "ok   refused: a zip with $how"; else bad "info: a zip with $how: exit $rc"; show bz; fi
done

# --------------------------------------------------------------------- stores
: > "$work/store.log"
sec="stand-in-$$-$RANDOM"
item_a="$(printf 'a%.0s' $(seq 32))"; item_b="$(printf 'b%.0s' $(seq 32))"
item_c="$(printf 'c%.0s' $(seq 32))"; item_d="$(printf 'd%.0s' $(seq 32))"
edge_a="a0000000-0000-0000-0000-000000000001"; edge_b="b0000000-0000-0000-0000-000000000001"
item_e="$(printf 'e%.0s' $(seq 32))"; edge_c="c0000000-0000-0000-0000-000000000001"
STUB_SECRET="$sec" python3 -I "$root/tests/browser_store_stub.py" "$work/port" "$work/store.log" \
  "chrome:$item_a@1.0.0" "firefox:old@ci-helpers.invalid@1.0.0" "firefox:hidden@ci-helpers.invalid@1.0.0" &
server_pid=$!
for _ in $(seq 1 50); do [[ -s "$work/port" ]] && break; sleep 0.1; done
[[ -s "$work/port" ]] || { echo "FAIL premise: the stand-in store did not start" >&2; exit 1; }
base="http://127.0.0.1:$(cat "$work/port")"
urls=(GOOGLE_OAUTH_URL="$base" CHROME_API_URL="$base" AMO_URL="$base" EDGE_API_URL="$base")
creds=(CHROME_CLIENT_ID="$sec" CHROME_CLIENT_SECRET="$sec" CHROME_REFRESH_TOKEN="$sec"
       AMO_API_KEY="key-$sec" AMO_API_SECRET="$sec" EDGE_CLIENT_ID="client-$sec" EDGE_API_KEY="$sec")
ids=(CHROME_PUBLISHER_ID=pub-1 CHROME_EXTENSION_ID="$item_a" AMO_CHANNEL=listed EDGE_PRODUCT_ID="$edge_a")
# mk <name> <version> <gecko>: one=(...) for that zip
mk() {
  local n="$1-$2"
  stage mk "$n" "$2" "$3"
  [[ "$rc" == 0 ]] || { bad "premise: mk $n did not stage"; show mk; }
  one=(ZIP="$work/$n.z/extension.zip" EXPECT_SHA256="$(sum_of "$work/$n.z/extension.zip")" EXPECT_VERSION="$2" EXPECT_GECKO_ID="$3" "${urls[@]}" "${ids[@]}")
}

# ---------------------------------------------------------------------- plan
mk new 2.0.0 new@ci-helpers.invalid
for st in chrome firefox edge; do
  run p0 plan "${one[@]}" STORE="$st"
  if [[ "$rc" != 0 ]] || ! grep -q "Would publish version 2.0.0" "$work/p0.log"; then
    bad "plan, $st, a new version: exit $rc"; show p0
  else
    echo "ok   plan, $st: a version the store does not list passes"
  fi
done
grep -q 'Edge Add-ons API has no call that reads the published version' "$work/p0.log" || bad "plan, edge: no notice that the version is not checked"
run p1 plan "${one[@]}" STORE=chrome EXPECT_SHA256="$(printf x | sha256sum | cut -d' ' -f1)"; refused p1 "a zip that is not the pack job's" "its sha256 differs"
run p2 plan "${one[@]}" STORE=chrome EXPECT_VERSION=2.0.1; refused p2 "a version the pack job did not report" "the pack job reported"
run p2 plan "${one[@]}" STORE=chrome EXPECT_GECKO_ID=other@x; refused p2 "a gecko id the pack job did not report" "the pack job reported"
run p3 plan "${one[@]}" STORE=safari; refused p3 "an unknown store" "STORE must be chrome, firefox or edge"
run p3 plan "${one[@]}" STORE=chrome CHROME_EXTENSION_ID=zzz; refused p3 "a malformed Chrome item id" "chrome_extension_id is not"
run p3 plan "${one[@]}" STORE=chrome CHROME_PUBLISHER_ID=; refused p3 "no Chrome publisher id" "chrome_publisher_id is empty"
run p3 plan "${one[@]}" STORE=edge EDGE_PRODUCT_ID=not-a-guid; refused p3 "a malformed Edge product id" "edge_product_id is not"
run p3 plan "${one[@]}" STORE=firefox AMO_CHANNEL=public; refused p3 "an unknown AMO channel" "amo_channel must be"
run p4 plan "${one[@]}" STORE=firefox AMO_URL=http://example.invalid; refused p4 "a plain-http AMO that is not loopback" "must be https://addons.mozilla.org"
run p4 plan "${one[@]}" STORE=firefox AMO_URL=https://addons.mozilla.org.evil.example; refused p4 "a look-alike AMO host" "must be https://addons.mozilla.org"
run p4 plan "${one[@]}" STORE=firefox AMO_URL=$'https://addons.mozilla.\u043erg'; refused p4 "a non-ASCII AMO host" "not ASCII"
mk nogecko 2.0.0 ""
run p5 plan "${one[@]}" STORE=firefox; refused p5 "Firefox with no gecko id" "names no browser_specific_settings.gecko.id"
mk old 1.0.0 old@ci-helpers.invalid
run p6 plan "${one[@]}" STORE=firefox; refused p6 "a version AMO lists" "is already on Firefox AMO"
mk broken 1.0.0 broken@ci-helpers.invalid
run p7 plan "${one[@]}" STORE=firefox; refused p7 "AMO answers 500" "gave no clear answer"

# ------------------------------------------------------------------- publish
writes() { grep -c -E "^(PUT|POST) /(upload/v2|api/v5/addons/upload/|api/v5/addons/addon/|v1/products/.*/draft)" "$work/store.log" || true; }
leak() {
  if grep -q -F -e "$sec" "$work/$1.log" "$work/$1.out"; then bad "$1: a credential is in the log or the outputs"; fi
}
ok_pub() {  # ok_pub <case> <label> <last-request regex>
  if [[ "$rc" != 0 || "$(out "$1" published)" != true ]] || ! grep -q "^Published " "$work/$1.log"; then
    bad "$2: exit $rc"; show "$1"
  elif ! grep -q -E "$3 auth=ok$" "$work/store.log"; then
    bad "$2: the stand-in saw no '$3' with the right credential"; tail -n 6 "$work/store.log"
  elif grep 'auth=bad' "$work/store.log" | grep -q -v -E '^GET /api/v5/addons/addon/[^/]+/versions/'; then
    # The one request without a credential is plan's AMO version read.
    bad "$2: a request went with a wrong credential"; grep 'auth=bad' "$work/store.log"
  elif [[ -n "$(find "$rt" -mindepth 1 -maxdepth 1 -print -quit)" ]]; then
    bad "$2: something is left in RUNNER_TEMP"
  else
    echo "ok   publish: $2"
  fi
  leak "$1"
}

mk fresh 2.0.0 fresh@ci-helpers.invalid
: > "$work/store.log"
run u1 publish "${one[@]}" "${creds[@]}" STORE=chrome
ok_pub u1 "Chrome: token, fetchStatus, upload, publish" "^POST /v2/publishers/pub-1/items/$item_a:publish"
grep -q 'state: PENDING_REVIEW' "$work/u1.log" || bad "publish, chrome: the store's state is not reported"
: > "$work/store.log"
run u2 publish "${one[@]}" "${creds[@]}" STORE=firefox
ok_pub u2 "AMO: JWT, upload, validation, PUT, signed" "^GET /api/v5/addons/addon/fresh@ci-helpers.invalid/versions/2.0.0/"
grep -q '^PUT /api/v5/addons/addon/fresh@ci-helpers.invalid/ auth=ok' "$work/store.log" || bad "publish, firefox: no PUT of the version"
: > "$work/store.log"
run u3 publish "${one[@]}" "${creds[@]}" STORE=edge
ok_pub u3 "Edge: ApiKey, upload operation, publish operation" "^GET /v1/products/$edge_a/submissions/operations/[0-9a-f]+"

mk old 1.0.0 old@ci-helpers.invalid
n="$(writes)"
run u4 publish "${one[@]}" "${creds[@]}" STORE=chrome; refused u4 "Chrome: a version the store has" "is already on the Chrome Web Store"
run u4 publish "${one[@]}" "${creds[@]}" STORE=firefox; refused u4 "AMO: a version the store has" "is already on Firefox AMO"
# An unlisted version: AMO shows it to the key's owner only, so plan passes
# and the Publish step, which asks with the JWT, refuses it.
mk hidden 1.0.0 hidden@ci-helpers.invalid
run u4 plan "${one[@]}" STORE=firefox
[[ "$rc" == 0 ]] || { bad "plan: an unlisted version AMO hides without a key is refused (exit $rc)"; show u4; }
run u4 publish "${one[@]}" "${creds[@]}" STORE=firefox; refused u4 "AMO: an unlisted version the key can see" "is already on AMO"
[[ "$(writes)" == "$n" ]] || bad "publish: a version the store has reached the upload"

mk w 3.0.0 w@ci-helpers.invalid
run u5 publish "${one[@]}" "${creds[@]}" STORE=chrome CHROME_REFRESH_TOKEN=wrong; refused u5 "Chrome: a wrong refresh token" "Google gave no access token"
run u5 publish "${one[@]}" "${creds[@]}" STORE=firefox AMO_API_SECRET=wrong; refused u5 "AMO: a wrong API secret (the JWT does not verify)" "HTTP 401"
run u5 publish "${one[@]}" "${creds[@]}" STORE=edge EDGE_CLIENT_ID=wrong; refused u5 "Edge: a wrong client id" "HTTP 401"
leak u5
run u6 publish "${one[@]}" "${creds[@]}" STORE=edge EDGE_API_KEY=; refused u6 "Edge with no EDGE_API_KEY" "no EDGE_API_KEY"
run u6 publish "${one[@]}" "${creds[@]}" STORE=firefox AMO_API_KEY="two words"; refused u6 "a credential with whitespace" "AMO_API_KEY holds whitespace"

mk async 3.0.0 async@ci-helpers.invalid
: > "$work/store.log"
run u7 publish "${one[@]}" "${creds[@]}" STORE=chrome CHROME_EXTENSION_ID="$item_c"
ok_pub u7 "Chrome: an upload IN_PROGRESS is polled to SUCCEEDED" "^POST /v2/publishers/pub-1/items/$item_c:publish"
: > "$work/store.log"
run u8 publish "${one[@]}" "${creds[@]}" STORE=chrome CHROME_EXTENSION_ID="$item_d"
ok_pub u8 "Chrome: a 429 is waited out and tried again" "^POST /v2/publishers/pub-1/items/$item_d:publish"
[[ "$(grep -c "^POST /upload/v2/publishers/pub-1/items/$item_d:upload auth=ok" "$work/store.log")" == 2 ]] || bad "publish: the 429 was not tried again once"

# Writes with no clear answer: reported as unsure, sent once.
unsure() {  # unsure <case> <label>
  if [[ "$rc" != 1 ]] || ! grep -q "may have taken version" "$work/$1.log" || [[ -n "$(out "$1" published)" ]]; then
    bad "publish, $2: not reported as unsure (exit $rc)"; show "$1"
  elif [[ "$(( $(writes) - n ))" != 1 ]]; then
    bad "publish, $2: the write was sent $(( $(writes) - n )) times"
  else
    echo "ok   publish: $2 is unsure and sent once"
  fi
  leak "$1"
}
mk lost 3.0.0 lost@ci-helpers.invalid
n="$(writes)"; run u9 publish "${one[@]}" "${creds[@]}" STORE=chrome CHROME_EXTENSION_ID="$item_b"; unsure u9 "Chrome: an upload answered 500"
mk moved 3.0.0 moved@ci-helpers.invalid
n="$(writes)"; run u9 publish "${one[@]}" "${creds[@]}" STORE=firefox; unsure u9 "AMO: an upload answered 302"
mk lost 3.0.0 lost@ci-helpers.invalid
# Two writes, the upload and the PUT: only the PUT is unsure, and it is sent once.
n="$(( $(writes) + 1 ))"; run u9 publish "${one[@]}" "${creds[@]}" STORE=firefox; unsure u9 "AMO: the version PUT answered 500"

mk edgeodd 3.0.0 edgeodd@ci-helpers.invalid
n="$(writes)"; run u9 publish "${one[@]}" "${creds[@]}" STORE=edge EDGE_PRODUCT_ID="$edge_c"
unsure u9 "Edge: a publish operation status that is neither Succeeded nor Failed"

mk invalid 3.0.0 invalid@ci-helpers.invalid
run u10 publish "${one[@]}" "${creds[@]}" STORE=firefox; refused u10 "AMO: the validator refuses the upload" "validator refused"
grep -q "^PUT /api/v5/addons/addon/invalid@" "$work/store.log" && bad "publish: a refused upload was submitted"

mk pending 3.0.0 pending@ci-helpers.invalid
run u11 publish "${one[@]}" "${creds[@]}" STORE=firefox AMO_SIGN_TIMEOUT=0
if [[ "$rc" != 0 || "$(out u11 published)" != true || "$(out u11 pending)" != signing ]] \
    || ! grep -q '::warning::.*has not signed it yet; it is pending review' "$work/u11.log"; then
  bad "publish: AMO signing still pending is not reported as pending (exit $rc)"; show u11
else
  echo "ok   publish: AMO signing that outlasts AMO_SIGN_TIMEOUT is reported as pending"
fi

mk garbled 3.0.0 garbled@ci-helpers.invalid
run u11 publish "${one[@]}" "${creds[@]}" STORE=firefox AMO_SIGN_TIMEOUT=0
if [[ "$rc" != 0 || "$(out u11 published)" != true || "$(out u11 pending)" != signing ]]; then
  bad "publish: an unreadable AMO file status is not reported as pending (exit $rc)"; show u11
else
  echo "ok   publish: an unreadable AMO file status is reported as pending, not as a failure"
fi

mk rejected 3.0.0 rejected@ci-helpers.invalid
run u14 publish "${one[@]}" "${creds[@]}" STORE=chrome CHROME_EXTENSION_ID="$item_e"
refused u14 "Chrome: a publish answered state REJECTED" "answered state REJECTED"
[[ -z "$(out u14 published)" ]] || bad "publish: a REJECTED Chrome publish set published"

mk same 3.0.0 same@ci-helpers.invalid
run u12 publish "${one[@]}" "${creds[@]}" STORE=edge EDGE_PRODUCT_ID="$edge_b"; refused u12 "Edge: a publish Edge fails (NoModulesUpdated)" "NoModulesUpdated"

# The client's environment, read from /proc while it waits for AMO to sign:
# AMO's credentials and nothing else of the step's, no other store's.
mk slow 3.0.1 pending@ci-helpers.invalid
run u13 publish "${one[@]}" "${creds[@]}" STORE=firefox EXPECT_GECKO_ID=pending@ci-helpers.invalid AMO_SIGN_TIMEOUT=3 POLL_SECONDS=1 STRAY_FROM_STEP=1 &
job=$!
cpid=""
for _ in $(seq 1 60); do
  cpid="$(pgrep -f 'browser_extension_publish[.]py publish firefox .*slow-3[.]0[.]1' | head -n 1 || true)"
  [[ -z "$cpid" ]] || break
  sleep 0.05
done
names=""
if [[ -n "$cpid" ]]; then names="$(tr '\0' '\n' < "/proc/$cpid/environ" | sed 's/=.*//' | sort | tr '\n' ' ')"; fi
wait "$job" || true
extra="$(printf '%s\n' $names | grep -v -x -E 'AMO_API_KEY|AMO_API_SECRET|AMO_URL|AMO_SIGN_TIMEOUT|POLL_SECONDS|PATH|LANG|PWD|SHLVL|_' || true)"
if [[ -z "$cpid" ]]; then
  bad "publish: the client was not seen while it waited"
elif [[ " $names " != *" AMO_API_SECRET "* || -n "$extra" ]]; then
  bad "publish: the client's environment is '$names'"
else
  echo "ok   publish: the client's environment holds AMO's credentials and nothing else of the step's"
fi

client_line="$(grep -E '^  client=\(python3 ' "$script" || true)"
if [[ -z "$client_line" || "$client_line" =~ (KEY|SECRET|TOKEN|CLIENT_ID) ]]; then
  bad "publish: the client is not started with argv free of credentials: $client_line"
else
  echo "ok   publish: the client's argv holds no credential"
fi

exit "$fail"
