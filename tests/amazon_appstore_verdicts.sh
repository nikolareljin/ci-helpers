#!/usr/bin/env bash
# SCRIPT: amazon_appstore_verdicts.sh
# DESCRIPTION: distribute-amazon-appstore.yml and scripts/amazon_appstore.sh
#              with scripts/amazon_appstore.py, as the workflow runs them.
#              The wiring: a gate job with no permissions that sees each
#              secret only as `!= ''`, a pack job with `contents: read` and
#              no secret, both secrets in one step of the publish job that
#              dry_run skips, no caller checkout and no build tool there,
#              the release by create-github-release.yml after a commit.
#              gate, the step as written: both secrets submit, neither is a
#              notice and fails without dry_run, only one fails.
#              stage: the package, versionCode, versionName and sha256 of
#              an APK (UTF-16 and UTF-8 string pools, names stripped to
#              resource ids, a hex versionCode); an .aab, a link, a text
#              manifest, no manifest, an entry twice, a path outside the
#              package, a first element other than <manifest> and a
#              versionCode that is not an integer are refused, and a
#              string pool of 200000 offsets to one long string and a zip
#              of 2000000 entries are refused within 700 MB.
#              plan: an APK whose sha256, package or versionCode is not the
#              pack job's, and a bad app_id, are refused; no host is asked.
#              publish against tests/amazon_appstore_stub.py: token, edit,
#              APKs, replace with the APK's ETag, commit with the edit's
#              ETag; nocommit leaves the edit open; a versionCode not above
#              the live one, an app in review (412), an open edit, two APKs
#              and a failed validation are refused, and an edit this run
#              made is deleted again; a 429 is waited out; a 500, a
#              redirect, an oversized or a deeply nested answer to the
#              replace, and a 500 to the commit, are unsure and sent once;
#              a wrong secret; a secret echoed URL-encoded is blanked;
#              the secrets in no argv, log or output, and
#              the client's environment holds them and nothing else of the
#              step's; a host other than Amazon's is refused.
#              No real Amazon host is contacted.
# USAGE: bash tests/amazon_appstore_verdicts.sh
# ----------------------------------------------------
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
script="$root/scripts/amazon_appstore.sh"
wf="$root/.github/workflows/distribute-amazon-appstore.yml"
mkapk="$root/tests/fixtures/distribute-amazon-appstore/make_apk.py"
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
python3 - "$wf" "$work" <<'PY' || { echo "FAIL distribute-amazon-appstore.yml is not wired as this test expects" >&2; exit 1; }
import re, sys, yaml
wf, work = sys.argv[1], sys.argv[2]
text = open(wf).read()
doc = yaml.safe_load(text)
jobs = doc["jobs"]
errs = []
def err(m): errs.append(m)
secrets = doc[True]["workflow_call"]["secrets"]
if set(secrets) != {"amazon_client_id", "amazon_client_secret"} or any(s.get("required") for s in secrets.values()):
    err("the secrets are not amazon_client_id and amazon_client_secret, both optional")
if set(jobs) != {"gate", "pack", "publish", "release"}:
    err(f"jobs are {sorted(jobs)}")
allowed = {("publish", "Publish", "AMAZON_CLIENT_ID", "amazon_client_id"),
           ("publish", "Publish", "AMAZON_CLIENT_SECRET", "amazon_client_secret")}
for jn, job in jobs.items():
    for st in job.get("steps") or []:
        for k, v in (st.get("env") or {}).items():
            for m in re.finditer(r"secrets\.(\w+)([^}]*)\}\}", str(v)):
                if jn == "gate":
                    if m.group(2).strip() != "!= ''":
                        err(f"gate reads {m.group(1)} as a value, not as `!= ''`")
                elif (jn, st.get("name"), k, m.group(1)) not in allowed or m.group(2).strip():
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
if "steps" in jobs["gate"] and any("uses" in s for s in jobs["gate"]["steps"]):
    err("gate checks something out")
if jobs["pack"].get("permissions") != {"contents": "read"}:
    err("pack is not contents: read")
j = jobs["publish"]
if j.get("permissions") != {"contents": "read"}:
    err("publish is not contents: read")
if "needs.gate.outputs.publish == 'true'" not in str(j.get("if")):
    err("publish does not run on the gate's output")
for st in j["steps"]:
    if str(st.get("uses", "")).startswith("actions/checkout") and "job.workflow_repository" not in str(st.get("with", {}).get("repository", "")):
        err("publish checks out the caller's repository")
    if re.search(r"\b(gradlew|gradle|java|npm|node|eval)\b", str(st.get("run", ""))) or "setup-" in str(st.get("uses", "")):
        err(f"publish / {st.get('name')}: a build tool or the caller's command in the job with the secrets")
pub = [s for s in j["steps"] if s.get("name") == "Publish"]
if len(pub) != 1 or pub[0].get("if") != "${{ !inputs.dry_run }}":
    err("the Publish step does not skip on dry_run")
if pub and "lib_path.sh\" secret" not in pub[0]["run"]:
    err("the Publish step does not take the secret PATH")
if pub and pub[0]["env"].get("COMMIT") != "${{ inputs.commit }}":
    err("the Publish step does not take the commit input")
chk = [s for s in j["steps"] if s.get("name") == "Check the APK"]
if not chk or "secrets." in str(chk[0]) or "amazon_appstore.sh\" plan" not in chk[0]["run"]:
    err("no secret-free plan step before Publish")
if doc[True]["workflow_call"]["inputs"]["commit"].get("default") is not True:
    err("commit does not default to true")
if jobs["release"].get("uses") != "./.github/workflows/create-github-release.yml":
    err("release does not delegate to create-github-release.yml")
rif = str(jobs["release"].get("if"))
if "!inputs.dry_run" not in rif or "needs.publish.outputs.published == 'true'" not in rif:
    err("release runs in a dry run or without a commit")
if jobs["release"].get("with") != {"release_tag": "${{ inputs.tag_prefix }}${{ needs.pack.outputs.version_name }}",
                                   "tag_prefix": "${{ inputs.tag_prefix }}"}:
    err(f"release is not called with <tag_prefix><versionName> and tag_prefix: {jobs['release'].get('with')}")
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
        or rv[0].get("env") != {"VERSION": "${{ steps.stage.outputs.version_name }}"}:
    err("pack has no release_version step after stage, on create_release, reading the staged version")
elif rv[0].get("continue-on-error") or not ids.index("release_version") < \
        [s.get("name") for s in jobs["pack"]["steps"]].index("Upload the payload"):
    err("release_version does not stop pack before the payload upload")
else:
    open(f"{work}/release_version.sh", "w").write(rv[0]["run"])
if errs:
    print("\n".join("FAIL " + e for e in errs)); sys.exit(1)
PY
echo "ok   distribute-amazon-appstore.yml: the gate sees booleans, the secrets in one step that dry_run skips, no caller code or build tool where they are"

# ------------------------------------------------------------------ the gate
# The gate runs under en_US.UTF-8, where [A-Za-z] matches an e-acute, so a
# gate without LC_ALL=C fails the cases below. Without that locale they pass
# either way, so stop instead.
if ! env -i PATH=/usr/bin:/bin LC_ALL=en_US.UTF-8 /bin/bash -c '[[ "$1" =~ ^[A-Za-z]$ ]]' _ $'\xc3\xa9' 2>/dev/null; then
  echo "FAIL locale en_US.UTF-8 is missing or does not widen [A-Za-z]; the LC_ALL=C cases would prove nothing (sudo locale-gen en_US.UTF-8)"
  exit 1
fi
# gate <case> <have-id> <have-secret> <dry> [tag_prefix]
gate() {
  local c="$1"; rc=0
  : > "$work/$c.out"
  env -i PATH=/usr/bin:/bin LC_ALL=en_US.UTF-8 GITHUB_OUTPUT="$work/$c.out" HAVE_AMAZON_CLIENT_ID="$2" \
    HAVE_AMAZON_CLIENT_SECRET="$3" DRY_RUN="$4" TAG_PREFIX="${5:-}" /bin/bash -e "$work/gate.sh" > "$work/$c.log" 2>&1 || rc=$?
}
expect_gate() {  # expect_gate <case> <label> <rc> <publish> [log text]
  if [[ "$rc" != "$3" || "$(out "$1" publish)" != "$4" ]] || { [[ $# -gt 4 ]] && ! grep -q -F -- "$5" "$work/$1.log"; }; then
    bad "gate, $2: exit $rc, publish '$(out "$1" publish)'"; show "$1"
  else
    echo "ok   gate: $2"
  fi
}
gate g1 true true false; expect_gate g1 "both secrets: submit" 0 true
gate g2 false false true; expect_gate g2 "neither, dry run: a notice, the APK checked" 0 true "::notice::"
gate g3 false false false; expect_gate g3 "neither, no dry run: a notice, then fails" 1 "" "nothing to submit"
grep -q "::notice::" "$work/g3.log" || bad "gate: neither secret gave no notice"
gate g4 true false false; expect_gate g4 "only amazon_client_id fails" 1 "" "missing: amazon_client_secret"
gate g5 false true true; expect_gate g5 "only amazon_client_secret fails, dry run too" 1 "" "missing: amazon_client_id"
gate g6 true true true; expect_gate g6 "both secrets, dry run" 0 true
# tag_prefix is checked before anything is submitted.
n=0
for p in v release- ext.v_2 aaaaaaaaaaaaaaaaaaaa; do
  n=$((n + 1)); gate "gp$n" true true false "$p"; expect_gate "gp$n" "tag_prefix '$p' is accepted" 0 true
done
for p in -v .v 'a..b' 'v/' 'v x' 'v$(id)' $'v\nx' $'\xc3\xa9' aaaaaaaaaaaaaaaaaaaaa; do
  n=$((n + 1)); gate "gp$n" true true false "$p"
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

# --------------------------------------------------------------------- stage
apk() { python3 "$mkapk" "$@"; }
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

for how in plain utf8 stripped hexcode; do
  rm -rf "$work/st" "$work/packed"; mkdir "$work/st" "$work/packed"
  apk "$work/st/app-release.apk" com.example.fixture 42 1.2.3 "$how"
  run s1 stage SOURCE_APK="$work/st/app-release.apk" OUT_DIR="$work/packed"
  if [[ "$rc" != 0 || "$(out s1 package)" != com.example.fixture || "$(out s1 version_code)" != 42 \
        || "$(out s1 version_name)" != 1.2.3 || "$(out s1 apk)" != app.apk \
        || "$(out s1 sha256)" != "$(sum_of "$work/st/app-release.apk")" ]] || ! cmp -s "$work/st/app-release.apk" "$work/packed/app.apk"; then
    bad "stage of a good APK ($how): exit $rc"; show s1; cat "$work/s1.out"
  else
    echo "ok   stage ($how): the package, versionCode, versionName and sha256 of the copy"
  fi
done
rm -rf "$work/packed"; mkdir "$work/packed"
apk "$work/st/noname.apk" com.example.fixture 42 -
run s2 stage SOURCE_APK="$work/st/noname.apk" OUT_DIR="$work/packed"
if [[ "$rc" != 0 || "$(out s2 version_code)" != 42 || -n "$(out s2 version_name)" ]] || ! grep -q '^version_name=$' "$work/s2.out"; then
  bad "stage of an APK with no versionName: exit $rc"; show s2
else
  echo "ok   stage: no versionName is reported empty"
fi

stage_refused() {  # stage_refused <label> <message> <make_apk args after the file...>
  local label="$1" msg="$2"; shift 2
  rm -rf "$work/sr" "$work/so"; mkdir "$work/sr" "$work/so"
  apk "$work/sr/x.apk" "$@"
  run sr stage SOURCE_APK="$work/sr/x.apk" OUT_DIR="$work/so"
  rm -rf "$work/so"
  refused sr "$label" "$msg"
}
stage_refused "a text manifest" "not Android binary XML" com.e.x 1 1.0 text
stage_refused "no AndroidManifest.xml" "has no AndroidManifest.xml" com.e.x 1 1.0 nomanifest
stage_refused "an entry twice" "twice" com.e.x 1 1.0 twice
stage_refused "a path outside the package" "a path outside the package" com.e.x 1 1.0 outside
stage_refused "a first element other than <manifest>" "is not <manifest>" com.e.x 1 1.0 notmanifest
stage_refused "a versionCode that is a string" "versionCode is not an integer" com.e.x 1 1.0 strcode
stage_refused "versionCode 0" "versionCode is not an integer" com.e.x 0 1.0
stage_refused "versionCode over 2100000000" "versionCode is not an integer" com.e.x 2100000001 1.0
stage_refused "a package with no dot" "is not a Java package name" nodot 1 1.0
stage_refused "a package with a Kelvin sign" "is not a Java package name" $'com.Kelvin' 1 1.0
rm -rf "$work/sr" "$work/so"; mkdir "$work/sr" "$work/so"
apk "$work/sr/x.aab" com.e.x 1 1.0
run sr stage SOURCE_APK="$work/sr/x.aab" OUT_DIR="$work/so"; rm -rf "$work/so"; refused sr "an .aab" "the Appstore takes no Android App Bundle"
mkdir "$work/so"; ln -s "$work/sr/x.aab" "$work/sr/l.apk"
run sr stage SOURCE_APK="$work/sr/l.apk" OUT_DIR="$work/so"; rm -rf "$work/so"; refused sr "a link" "is not a file"
mkdir "$work/so"
run sr stage SOURCE_APK="$work/sr/none.apk" OUT_DIR="$work/so"; rm -rf "$work/so"; refused sr "no APK at apk_path" "is not a file"
mkdir "$work/so"; printf 'not a zip' > "$work/sr/z.apk"
run sr stage SOURCE_APK="$work/sr/z.apk" OUT_DIR="$work/so"; rm -rf "$work/so"; refused sr "a file that is not a zip" "cannot be read as a zip"

# ---------------------------------------------------------------------- plan
mkdir -p "$work/apks"
mk() {  # mk <app-suffix> <versionCode>: sets one=(...) for app com.t.<suffix>
  apk "$work/apks/$1-$2.apk" "com.t.$1" "$2" 1.0.0
  one=(APK="$work/apks/$1-$2.apk" EXPECT_SHA256="$(sum_of "$work/apks/$1-$2.apk")" EXPECT_PACKAGE="com.t.$1"
       EXPECT_VERSION_CODE="$2" APP_ID="com.t.$1")
}
mk fresh 11
run p0 plan "${one[@]}"
if [[ "$rc" != 0 ]] || ! grep -q "Would replace the APK of com.t.fresh with com.t.fresh versionCode 11" "$work/p0.log"; then
  bad "plan, a good APK: exit $rc"; show p0
else
  echo "ok   plan: the pack job's APK passes"
fi
run p1 plan "${one[@]}" EXPECT_SHA256="$(printf tampered | sum_of /dev/stdin)"; refused p1 "an APK that is not the pack job's" "its sha256 differs"
run p2 plan "${one[@]}" EXPECT_VERSION_CODE=12; refused p2 "a versionCode the pack job did not report" "the pack job reported"
run p3 plan "${one[@]}" EXPECT_PACKAGE=com.t.other; refused p3 "a package the pack job did not report" "the pack job reported"
run p4 plan "${one[@]}" APP_ID='com.t.x/../y'; refused p4 "an app_id with a path" "app_id is not an Appstore app id"
run p5 plan "${one[@]}" APP_ID=''; refused p5 "no app_id" "app_id is not an Appstore app id"
run p6 plan "${one[@]}" APP_ID=amzn1.devportal.mobileapp.0123456789abcdef0123456789abcdef
[[ "$rc" == 0 ]] && echo "ok   plan: an amzn1.devportal.mobileapp id passes" || { bad "plan: an amzn1 app id is refused"; show p6; }

# ------------------------------------------------------------------- publish
: > "$work/amazon.log"
cid="amzn1.application-oa2-client.stand-in-$$-$RANDOM"
csec="stand-in-secret-$$-$RANDOM"
STUB_CLIENT_ID="$cid" STUB_CLIENT_SECRET="$csec" python3 -I "$root/tests/amazon_appstore_stub.py" "$work/port" "$work/amazon.log" &
server_pid=$!
for _ in $(seq 1 50); do [[ -s "$work/port" ]] && break; sleep 0.1; done
[[ -s "$work/port" ]] || { echo "FAIL premise: the stand-in Amazon did not start" >&2; exit 1; }
base="http://127.0.0.1:$(cat "$work/port")"
creds=(AMAZON_CLIENT_ID="$cid" AMAZON_CLIENT_SECRET="$csec" AMAZON_AUTH_URL="$base" AMAZON_API_URL="$base")
writes() { grep -c -E "^(PUT|POST|DELETE) /api/appstore/.*/(replace|commit|edits(/[^/ ]+)?) " "$work/amazon.log" || true; }
count() { grep -c -E "$1" "$work/amazon.log" || true; }
leak() {  # leak <case>: a secret anywhere it must not be
  if grep -q -F -e "$csec" -e "$cid" "$work/$1.log" "$work/$1.out"; then bad "$1: a secret is in the log or the outputs"; fi
}
clean_rt() { [[ -z "$(find "$rt" -mindepth 1 -maxdepth 1 -print -quit)" ]] || bad "$1: something is left in RUNNER_TEMP"; }

mk fresh 11
run u1 publish "${one[@]}" "${creds[@]}" COMMIT=true
if [[ "$rc" != 0 || "$(out u1 published)" != true || ! "$(out u1 edit_id)" =~ ^edit-[0-9a-f]{8}$ ]] \
     || ! grep -q "^Submitted com.t.fresh versionCode 11" "$work/u1.log"; then
  bad "publish and commit: exit $rc"; show u1
elif ! grep -q -E '^PUT /api/appstore/v1/applications/com.t.fresh/edits/edit-[0-9a-f]+/apks/apk-1/replace auth=ok if-match="a-' "$work/amazon.log" \
     || ! grep -q -E '^POST /api/appstore/v1/applications/com.t.fresh/edits/edit-[0-9a-f]+/commit auth=ok if-match="e-' "$work/amazon.log"; then
  bad "publish: the replace or the commit did not carry its ETag"; cat "$work/amazon.log"
else
  echo "ok   publish: token, edit, replace with the APK's ETag, commit with the edit's ETag"
fi
leak u1; clean_rt u1

mk fresh 12
run u2 publish "${one[@]}" "${creds[@]}" COMMIT=false
if [[ "$rc" != 0 || -n "$(out u2 published)" ]] || ! grep -q "the edit is open, not submitted" "$work/u2.log" \
     || [[ "$(count '^POST /api/appstore/v1/applications/com.t.fresh/edits/[^/]+/commit')" != 1 ]]; then
  bad "publish, commit false: exit $rc"; show u2
else
  echo "ok   publish: commit false replaces the APK and leaves the edit open"
fi
mk fresh 13
run u3 publish "${one[@]}" "${creds[@]}" COMMIT=true; refused u3 "a run while an edit is open" "has an open edit"

mk lower 10
n="$(count ' /replace|/replace ')"
run u4 publish "${one[@]}" "${creds[@]}" COMMIT=true; refused u4 "a versionCode equal to the live one" "is not above the live versionCode 10"
grep -q "Deleted edit" "$work/u4.log" || bad "publish: the edit of a refused versionCode was not deleted"
[[ "$(count 'replace')" == "$n" ]] || bad "publish: a refused versionCode reached the replace"
mk lower 9
run u4 publish "${one[@]}" "${creds[@]}" COMMIT=true; refused u4 "a versionCode below the live one" "is not above the live versionCode 10"
mk lower 11
run u4 publish "${one[@]}" "${creds[@]}" COMMIT=true
[[ "$rc" == 0 ]] && echo "ok   publish: the deleted edit lets the next run create one" || { bad "publish: a run after a refusal failed"; show u4; }

mk review 11; run u5 publish "${one[@]}" "${creds[@]}" COMMIT=true; refused u5 "an app in review (412)" "the app is in review"
mk open 11; run u5 publish "${one[@]}" "${creds[@]}" COMMIT=true; refused u5 "an edit someone left open" "has an open edit (someone-else)"
mk two 11; run u5 publish "${one[@]}" "${creds[@]}" COMMIT=true; refused u5 "an app with two APKs" "the edit holds 2 APKs"
mk invalid 11; run u5 publish "${one[@]}" "${creds[@]}" COMMIT=true; refused u5 "a commit that fails validation (403)" "the listing has no small icon"
grep -q "Deleted edit" "$work/u5.log" || bad "publish: the edit that failed validation was not deleted"
mk fresh 20
run u6 publish "${one[@]}" "${creds[@]}" AMAZON_CLIENT_SECRET="wrong-$$" COMMIT=true; refused u6 "a wrong client secret" "Client authentication failed"
leak u6
run u7 publish "${one[@]}" "${creds[@]}" AMAZON_CLIENT_SECRET="two words" COMMIT=true; refused u7 "a secret with whitespace" "AMAZON_CLIENT_SECRET holds whitespace"
run u8 publish "${one[@]}" AMAZON_CLIENT_ID="$cid" AMAZON_AUTH_URL="$base" AMAZON_API_URL="$base" COMMIT=true; refused u8 "no client secret" "no AMAZON_CLIENT_SECRET"
run u9 publish "${one[@]}" "${creds[@]}" COMMIT=maybe; refused u9 "COMMIT neither true nor false" "COMMIT must be true or false"
run u10 publish "${one[@]}" "${creds[@]}" AMAZON_API_URL=https://evil.example COMMIT=true; refused u10 "another https host" "must be https://developer.amazon.com"
run u10 publish "${one[@]}" "${creds[@]}" AMAZON_AUTH_URL=http://example.invalid COMMIT=true; refused u10 "a plain-http host that is not loopback" "must be https://api.amazon.com"
run u10 publish "${one[@]}" "${creds[@]}" AMAZON_API_URL=$'https://developer.amazon.coм' COMMIT=true; refused u10 "a non-ASCII look-alike host" "not ASCII"
run u10 publish "${one[@]}" "${creds[@]}" AMAZON_API_URL=http://127.0.0.1:0 COMMIT=true; refused u10 "port 0" "must be https://developer.amazon.com"

mk flaky 11
run u11 publish "${one[@]}" "${creds[@]}" COMMIT=true
if [[ "$rc" != 0 || "$(out u11 published)" != true || "$(count '^PUT .*com.t.flaky/.*/replace')" != 2 ]]; then
  bad "publish: a 429 on the replace was not waited out (exit $rc)"; show u11
else
  echo "ok   publish: a 429 is waited out and tried again"
fi

for mode in lost moved huge deep lostcommit noid; do
  mk "$mode" 11
  n="$(writes)"
  run u12 publish "${one[@]}" "${creds[@]}" COMMIT=true
  what=replace; [[ "$mode" != lostcommit ]] || what=commit; [[ "$mode" != noid ]] || what=edit
  if [[ "$rc" != 1 ]] || ! grep -q "may have taken the $what request for com.t.$mode" "$work/u12.log" || [[ -n "$(out u12 published)" ]]; then
    bad "publish, $mode: not reported as unsure (exit $rc)"; show u12
  elif [[ "$(( $(writes) - n ))" != "$(case "$mode" in lostcommit) echo 3 ;; noid) echo 1 ;; *) echo 2 ;; esac)" ]]; then
    bad "publish, $mode: $(( $(writes) - n )) writes"; tail -n 8 "$work/amazon.log"
  elif grep -q "unexpected error" "$work/u12.log"; then
    bad "publish, $mode: the answer was not read as an answer: an unexpected error"; show u12
  elif grep -q "DELETE /api/appstore/v1/applications/com.t.$mode/" "$work/amazon.log"; then
    bad "publish, $mode: an edit with an unsure write was deleted"
  else
    echo "ok   publish: the $what request answered '$mode' is unsure, sent once, the edit left alone"
  fi
  leak u12; clean_rt u12
done

# The client's environment, read from /proc while it waits out a 429: the
# two secrets and the URLs, nothing else of the step's. /proc shows the
# environment the client started with, before it drops the secrets.
mk slow 11
run u13 publish "${one[@]}" "${creds[@]}" COMMIT=true STRAY_FROM_STEP=1 &
job=$!
cpid=""
for _ in $(seq 1 60); do
  cpid="$(pgrep -f 'amazon_appstore[.]py publish .*slow-11[.]apk' | head -n 1 || true)"
  [[ -z "$cpid" ]] || break
  sleep 0.1
done
names=""; argv=""
if [[ -n "$cpid" ]]; then
  names="$(tr '\0' '\n' < "/proc/$cpid/environ" | sed 's/=.*//' | sort | tr '\n' ' ')"
  argv="$(tr '\0' ' ' < "/proc/$cpid/cmdline")"
fi
wait "$job" || true
extra="$(printf '%s\n' $names | grep -v -x -E 'AMAZON_CLIENT_ID|AMAZON_CLIENT_SECRET|AMAZON_AUTH_URL|AMAZON_API_URL|PATH|LANG|PWD|SHLVL|_' || true)"
if [[ -z "$cpid" ]]; then
  bad "publish: the client was not seen while it waited"
elif [[ " $names " != *" AMAZON_CLIENT_SECRET "* || -n "$extra" ]]; then
  bad "publish: the client's environment is '$names'"
elif [[ "$argv" == *"$csec"* || "$argv" == *"$cid"* ]]; then
  bad "publish: a secret is in the client's argv"
else
  echo "ok   publish: the client's environment holds the secrets and nothing else of the step's, and no secret is in argv"
fi

# /proc shows the environment a process started with, not what it removed
# since, so the client's own drop is checked in the client: after
# take_creds, neither secret is in os.environ (a child would inherit it).
if AMAZON_CLIENT_ID=id-x AMAZON_CLIENT_SECRET=secret-x python3 -I -c '
import os, sys
sys.path.insert(0, sys.argv[1])
import amazon_appstore as a
assert a.take_creds() == ("id-x", "secret-x")
sys.exit(1 if {"AMAZON_CLIENT_ID", "AMAZON_CLIENT_SECRET"} & set(os.environ) else 0)
' "$root/scripts"; then
  echo "ok   publish: the client removes both secrets from its environment once read"
else
  bad "publish: a secret is still in the client's environment after it was read"
fi

# A 401 that echoes the token request holds the secret URL-encoded: it is
# blanked in that form too.
if python3 -I -c '
import sys, urllib.parse
sys.path.insert(0, sys.argv[1])
import amazon_appstore as a
import os
os.environ.update(AMAZON_CLIENT_ID="id-x", AMAZON_CLIENT_SECRET="S3cr+t/Va=l")
a.take_creds()
echo = "body: " + urllib.parse.urlencode({"client_id": "id-x", "client_secret": "S3cr+t/Va=l"})
got = a.clean(echo) + a.clean(urllib.parse.quote("S3cr+t/Va=l", safe=""))
sys.exit(1 if "S3cr" in got else 0)
' "$root/scripts"; then
  echo "ok   publish: a secret echoed URL-encoded is blanked"
else
  bad "publish: a secret echoed URL-encoded is printed"
fi

# Hostile manifests and zips: refused within a memory cap, before the
# amplification. ulimit -v bounds the address space of the client only.
python3 -I - "$work/amp.apk" "$work/many.apk" <<'PY'
import struct, sys, zipfile
# 200000 string offsets that all name one 50000-character UTF-16 string.
count, n = 200000, 50000
offs = struct.pack(f"<{count}I", *([0] * count))
s = struct.pack("<HH", 0x8000 | (n >> 16), n & 0xFFFF) + b"a\x00" * n + b"\0\0"
body = offs + s
pool = struct.pack("<HHIIIIII", 1, 28, 28 + len(body), count, 0, 0, 28 + len(offs), 0) + body
el = struct.pack("<HHIII", 0x0102, 16, 16 + 20 + 20, 0, 0xFFFFFFFF) + struct.pack("<IIHHHHHH", 0xFFFFFFFF, 0, 20, 20, 1, 0, 0, 0) \
    + struct.pack("<IIIHBBI", 0xFFFFFFFF, 1, 1, 8, 0, 3, 1)
axml = struct.pack("<HHI", 3, 8, 8 + len(pool) + len(el)) + pool + el
with zipfile.ZipFile(sys.argv[1], "w", zipfile.ZIP_DEFLATED) as z:
    z.writestr("AndroidManifest.xml", axml)
# 2000000 central directory entries, all naming one local entry (zip64).
N = 2000000
local = struct.pack("<IHHHHHIIIHH", 0x04034b50, 20, 0, 0, 0, 0, 0, 0, 0, 1, 0) + b"x"
cd = b"".join(struct.pack("<IHHHHHHIIIHHHHHII", 0x02014b50, 20, 20, 0, 0, 0, 0, 0, 0, 0, 7, 0, 0, 0, 0, 0, 0)
              + b"%07d" % i for i in range(N))
off = len(local)
tail = struct.pack("<IQHHIIQQQQ", 0x06064b50, 44, 45, 45, 0, 0, N, N, len(cd), off) \
    + struct.pack("<IIQI", 0x07064b50, 0, off + len(cd), 1) \
    + struct.pack("<IHHHHIIH", 0x06054b50, 0, 0, 0xFFFF, 0xFFFF, 0xFFFFFFFF, 0xFFFFFFFF, 0)
open(sys.argv[2], "wb").write(local + cd + tail)
PY
hostile() {  # hostile <label> <apk> <message>
  local rc=0
  ( ulimit -v 700000; exec timeout 60 python3 -I "$root/scripts/amazon_appstore.py" info "$2" ) > "$work/h.log" 2>&1 || rc=$?
  if [[ "$rc" == 1 ]] && grep -q -F -- "$3" "$work/h.log"; then
    echo "ok   stage: $1 is refused within 700 MB"
  else
    bad "stage: $1: exit $rc"; show h
  fi
}
hostile "a string pool of 200000 offsets to one long string" "$work/amp.apk" "over 4096 characters"
hostile "a zip of 2000000 central directory entries" "$work/many.apk" "more than 65535 entries"
rm -f "$work/amp.apk" "$work/many.apk"

exit "$fail"
