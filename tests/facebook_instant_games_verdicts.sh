#!/usr/bin/env bash
# SCRIPT: facebook_instant_games_verdicts.sh
# DESCRIPTION: distribute-facebook-instant-games.yml and
#              scripts/facebook_instant_games.sh with
#              scripts/facebook_instant_games.py, as the workflow runs them.
#              The wiring: a gate job with no permissions that sees each
#              secret only as `!= ''`, a pack job with `contents: read` and no
#              secret, fb_upload_token in the Upload step only and
#              fb_app_secret in the Push step only, both skipped by dry_run,
#              no caller checkout and no Node in the publish job.
#              gate, the step as written: the token is needed unless it is a
#              dry run, the app secret only with push_to_production, app_id,
#              graph_version and release_tag are checked.
#              stage: the sha256, a reproducible zip; a link, a checkout, no
#              index.html, no or a bad fbapp-config.json are refused; info
#              refuses an entry twice, a path outside and a link.
#              plan, upload and push against tests/facebook_instant_games_stub.py:
#              the namespace by token prefix, a token that is neither EAA nor
#              GG refused before a request, no token in a URL, argv or a log,
#              a 429 tried again, an upload or push answered 500 or 302 or
#              with no id reported as unsure and sent once, the bundle polled
#              until listed (paged), a push refused with its message, a host
#              other than Meta's refused. No real Meta host is contacted.
# USAGE: bash tests/facebook_instant_games_verdicts.sh
# ----------------------------------------------------
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
script="$root/scripts/facebook_instant_games.sh"
client="$root/scripts/facebook_instant_games.py"
wf="$root/.github/workflows/distribute-facebook-instant-games.yml"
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

command -v python3 >/dev/null 2>&1 || { echo "FAIL premise: python3 is not installed" >&2; exit 1; }
python3 "$root/tests/deploy_script_env.py" "$script" > /dev/null || exit 1

# ---------------------------------------------------------------- the wiring
python3 - "$wf" "$work" <<'PY' || { echo "FAIL distribute-facebook-instant-games.yml is not wired as this test expects" >&2; exit 1; }
import re, sys, yaml
wf, work = sys.argv[1], sys.argv[2]
text = open(wf).read()
doc = yaml.safe_load(text)
jobs = doc["jobs"]
errs = []
def err(m): errs.append(m)
step_of = {"fb_upload_token": "Upload", "fb_app_secret": "Push to production"}
secrets = doc[True]["workflow_call"]["secrets"]
if set(secrets) != set(step_of) or any(s.get("required") for s in secrets.values()):
    err("the secrets are not fb_upload_token and fb_app_secret, both optional")
if set(jobs) != {"gate", "pack", "publish", "release"}:
    err(f"jobs are {sorted(jobs)}")
for jn, job in jobs.items():
    for st in job.get("steps") or []:
        for k, v in (st.get("env") or {}).items():
            for m in re.finditer(r"secrets\.(\w+)([^}]*)\}\}", str(v)):
                if jn == "gate":
                    if m.group(2).strip() != "!= ''":
                        err(f"gate reads {m.group(1)} as a value, not as `!= ''`")
                elif jn != "publish" or st.get("name") != step_of.get(m.group(1)) \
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
for jn in ("pack", "publish"):
    if jobs[jn].get("permissions") != {"contents": "read"}:
        err(f"{jn} is not contents: read")
if "secrets" in jobs["release"] or "create-github-release.yml" not in jobs["release"].get("uses", ""):
    err("release does not delegate to create-github-release.yml, or passes it secrets")
if jobs["release"].get("with") != {"release_tag": "${{ inputs.release_tag }}", "tag_prefix": "${{ inputs.tag_prefix }}"}:
    err(f"release is not called with release_tag and tag_prefix: {jobs['release'].get('with')}")
if doc[True]["workflow_call"]["inputs"].get("tag_prefix") != {"type": "string", "default": ""}:
    err("tag_prefix is not a string input that defaults to empty")
pj = jobs["publish"]
for st in pj["steps"]:
    if str(st.get("uses", "")).startswith("actions/checkout") and "job.workflow_repository" not in str(st.get("with", {}).get("repository", "")):
        err("publish checks out the caller's repository")
    if "setup-node" in str(st.get("uses", "")) or re.search(r"\b(npm|npx|node|curl)\b", str(st.get("run", ""))):
        err(f"publish / {st.get('name')}: Node, npm or curl in the job with the secrets")
want_if = {"Upload": "${{ !inputs.dry_run }}", "Push to production": "${{ !inputs.dry_run && inputs.push_to_production }}"}
for name, cond in want_if.items():
    st = [s for s in pj["steps"] if s.get("name") == name]
    if len(st) != 1 or st[0].get("if") != cond:
        err(f"publish: {name} does not run on `{cond}`")
    elif "lib_path.sh\" secret" not in st[0]["run"]:
        err(f"publish: {name} does not take the secret PATH")
    else:
        own = [k for k, v in step_of.items() if v == name][0].upper()
        other = [k for k, v in step_of.items() if v != name][0].upper()
        if own not in st[0]["run"] or other in st[0]["run"]:
            err(f"publish: {name}'s env scrub does not keep {own} alone")
gate = [s for s in jobs["gate"]["steps"] if s.get("id") == "gate"][0]
open(f"{work}/gate.sh", "w").write(gate["run"])
if errs:
    print("\n".join("FAIL " + e for e in errs)); sys.exit(1)
PY
echo "ok   distribute-facebook-instant-games.yml: the gate sees booleans, each secret in one step that dry_run skips, no caller code or Node where a secret is"

# ------------------------------------------------------------------ the gate
# The gate runs under en_US.UTF-8, where [A-Za-z] matches an e-acute, so a
# gate without LC_ALL=C fails the cases below. Without that locale they pass
# either way, so stop instead.
if ! env -i PATH=/usr/bin:/bin LC_ALL=en_US.UTF-8 /bin/bash -c '[[ "$1" =~ ^[A-Za-z]$ ]]' _ $'\xc3\xa9' 2>/dev/null; then
  echo "FAIL locale en_US.UTF-8 is missing or does not widen [A-Za-z]; the LC_ALL=C cases would prove nothing (sudo locale-gen en_US.UTF-8)"
  exit 1
fi
gate() {  # gate <case> NAME=value ...
  local c="$1"; shift; rc=0
  : > "$work/$c.out"
  env -i PATH=/usr/bin:/bin GITHUB_OUTPUT="$work/$c.out" HAVE_FB_UPLOAD_TOKEN=false HAVE_FB_APP_SECRET=false \
    PUSH=false DRY_RUN=false RELEASE=false RELEASE_TAG= TAG_PREFIX= LC_ALL=en_US.UTF-8 APP_ID=1001 GRAPH_VERSION=v24.0 "$@" \
    /bin/bash -e "$work/gate.sh" > "$work/$c.log" 2>&1 || rc=$?
}
expect_gate() {  # expect_gate <case> <label> <rc> [message]
  if [[ "$rc" != "$3" ]] || { [[ -n "${4:-}" ]] && ! grep -qF -- "$4" "$work/$1.log"; }; then
    bad "gate, $2: exit $rc"; show "$1"
  else
    echo "ok   gate: $2"
  fi
}
gate g1 HAVE_FB_UPLOAD_TOKEN=true; expect_gate g1 "the token uploads" 0
gate g2; expect_gate g2 "no token fails" 1 "no fb_upload_token was passed"
gate g3 DRY_RUN=true; expect_gate g3 "a dry run needs no secret" 0 "a dry run reads no secret"
gate g4 HAVE_FB_UPLOAD_TOKEN=true PUSH=true; expect_gate g4 "a push with no app secret fails" 1 "push_to_production needs fb_app_secret"
gate g5 HAVE_FB_UPLOAD_TOKEN=true PUSH=true HAVE_FB_APP_SECRET=true; expect_gate g5 "a push with both secrets" 0
gate g6 HAVE_FB_UPLOAD_TOKEN=true APP_ID=12a; expect_gate g6 "an app id that is not a number" 1 "app_id is empty or not"
gate g7 HAVE_FB_UPLOAD_TOKEN=true GRAPH_VERSION=24.0; expect_gate g7 "a graph version with no v" 1 "graph_version must look like"
gate g8 HAVE_FB_UPLOAD_TOKEN=true GRAPH_VERSION='v24.0/../me'; expect_gate g8 "a graph version that is a path" 1 "graph_version must look like"
gate g9 HAVE_FB_UPLOAD_TOKEN=true RELEASE=true; expect_gate g9 "create_release with no tag" 1 "create_release needs release_tag"
gate g10 HAVE_FB_UPLOAD_TOKEN=true APP_ID=$'1\xd9\xa1'; expect_gate g10 "an app id with an Arabic-Indic digit" 1 "app_id is empty or not"
gate g11 HAVE_FB_UPLOAD_TOKEN=true RELEASE=true RELEASE_TAG=v1.2.3 TAG_PREFIX=v; expect_gate g11 "a release tag with its prefix" 0
gate g12 HAVE_FB_UPLOAD_TOKEN=true RELEASE=true RELEASE_TAG=1.2.3 TAG_PREFIX=v; expect_gate g12 "a release tag without its prefix" 1 "release_tag does not start with tag_prefix"
# The version after the prefix is checked here, before the upload, not only by the release job.
gate g13 HAVE_FB_UPLOAD_TOKEN=true RELEASE=true RELEASE_TAG=v1.2.3-rc.1 TAG_PREFIX=v; expect_gate g13 "a prefixed candidate" 0
n=13
for t in v1.2 v1.2.3-beta.1 vv1.2.3 v $'v1.2.3\nx' $'v1.\xd9\xa1.3' v1.2.3x; do
  n=$((n + 1)); gate "g$n" HAVE_FB_UPLOAD_TOKEN=true RELEASE=true RELEASE_TAG="$t" TAG_PREFIX=v
  expect_gate "g$n" "release_tag $(printf '%q' "$t") is not prefix + semver" 1 "not tag_prefix followed by a valid semver"
done
n=0
for p in -v .v 'a..b' 'v/' 'v x' 'v$(id)' $'v\nx' $'\xc3\xa9' aaaaaaaaaaaaaaaaaaaaa; do
  n=$((n + 1)); gate "gp$n" HAVE_FB_UPLOAD_TOKEN=true RELEASE=true RELEASE_TAG="${p}1.2.3" TAG_PREFIX="$p"
  expect_gate "gp$n" "tag_prefix $(printf '%q' "$p") is refused" 1 "tag_prefix must be empty"
done

# --------------------------------------------------------------------- stage
# game <name> [link|dirlink|git|lib|noindex|noconfig|badconfig|badnav|nested]: the tree $work/<name>, and $work/<name>.z empty
game() {
  local d="$work/$1"; shift
  python3 - "$d" "$@" <<'PY'
import json, os, shutil, sys
d = sys.argv[1]
how = sys.argv[2] if len(sys.argv) > 2 else ""
for p in (d, d + ".z"):
    shutil.rmtree(p, ignore_errors=True)
os.makedirs(d + "/js"); os.makedirs(d + ".z")
root = d + "/game" if how == "nested" else d
os.makedirs(root, exist_ok=True)
if how != "noindex":
    open(f"{root}/index.html", "w").write("<!doctype html><title>fixture</title>\n")
config = {"instant_games": {"navigation_menu_version": "NAV_FLOATING" if how != "badnav" else "nav_bar"}}
if how == "badconfig":
    open(f"{root}/fbapp-config.json", "w").write("{not json")
elif how != "noconfig":
    open(f"{root}/fbapp-config.json", "w").write(json.dumps(config))
open(f"{d}/js/game.js", "w").write("// nothing\n")
if how == "link":
    os.symlink("/etc/passwd", f"{d}/js/link")
if how == "dirlink":
    os.symlink(f"{d}/js", f"{d}/js2")
if how == "git":
    os.makedirs(f"{d}/.git"); open(f"{d}/.git/config", "w").write("[core]\n")
if how == "lib":
    os.makedirs(f"{d}/.ci-helpers-scripts/scripts")
PY
}
badzip() {  # badzip <file> <twice|outside|link|crc>
  python3 - "$@" <<'PY'
import json, sys, warnings, zipfile
warnings.simplefilter("ignore")
path, how = sys.argv[1:3]
with zipfile.ZipFile(path, "w") as z:
    z.writestr("fbapp-config.json", json.dumps({"instant_games": {"navigation_menu_version": "NAV_BAR"}}))
    z.writestr("index.html", "<html></html>")
    if how == "twice":
        z.writestr("INDEX.html", "2")
    if how == "outside":
        z.writestr("../evil.js", "x")
    if how == "link":
        zi = zipfile.ZipInfo("l.js"); zi.external_attr = 0o120777 << 16; z.writestr(zi, "/etc/passwd")
if how == "crc":
    with zipfile.ZipFile(path) as z:
        off = z.getinfo("fbapp-config.json").header_offset + 30 + len("fbapp-config.json")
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
stage() {  # stage <case> <name> [how]
  local c="$1" n="$2"; shift 2
  game "$n" "$@"
  run "$c" stage SOURCE_DIR="$work/$n" OUT_DIR="$work/$n.z"
}
stage s1 good
good_zip="$work/good.z/bundle.zip"
if [[ "$rc" != 0 || "$(out s1 zip)" != bundle.zip || "$(out s1 sha256)" != "$(sum_of "$good_zip")" ]]; then
  bad "stage of a good bundle: exit $rc"; show s1
else
  echo "ok   stage reports the file name and sha256"
fi
first="$(sum_of "$good_zip")"
stage s1b good
[[ "$(sum_of "$work/good.z/bundle.zip")" == "$first" ]] && echo "ok   stage: the same tree zips to the same sha256" \
  || bad "stage: the zip is not reproducible"
python3 -c 'import sys,zipfile; n=zipfile.ZipFile(sys.argv[1]).namelist(); sys.exit(n != sorted(n) or "index.html" not in n)' "$good_zip" \
  || bad "stage: the zip is not sorted or has no index.html at its root"

stage sr x link; refused sr "a link in the bundle" "is not a regular file"
stage sr x git; refused sr "a checkout (.git) as the bundle" "point bundle_dir at the built game"
stage sr x lib; refused sr "the workspace root, with the library's copy" "point bundle_dir at the built game"
stage sr x noindex; refused sr "no index.html" "has no index.html"
stage sr x nested; refused sr "the game one folder down" "has no index.html"
stage sr x noconfig; refused sr "no fbapp-config.json" "has no fbapp-config.json"
stage sr x badconfig; refused sr "fbapp-config.json that is not JSON" "fbapp-config.json is not JSON"
stage sr x dirlink; refused sr "a link to a directory in the bundle" "is a link; the zip takes files only"
stage sr x badnav; refused sr "a navigation_menu_version in lower case" "must be NAV_BAR or NAV_FLOATING"
game lk; ln -s "$work/lk" "$work/lk-link"
run sr stage SOURCE_DIR="$work/lk-link/" OUT_DIR="$work/lk.z"; refused sr "a link to the bundle, named with a trailing slash" "is not a directory"
for how in twice outside link crc; do
  badzip "$work/bad.zip" "$how"
  rc=0; python3 -I "$client" info "$work/bad.zip" > "$work/bz.log" 2>&1 || rc=$?
  case "$how" in twice) want="twice" ;; outside) want="a path outside" ;; link) want="not a file or a directory" ;; crc) want="cannot be read from the zip" ;; esac
  if [[ "$rc" == 1 ]] && grep -q "$want" "$work/bz.log"; then echo "ok   refused: a zip with $how"; else bad "info: a zip with $how: exit $rc"; show bz; fi
done

# ---------------------------------------------------------------------- Meta
: > "$work/meta.log"
sec="stand-in-$$-$RANDOM"
STUB_SECRET="$sec" python3 -I "$root/tests/facebook_instant_games_stub.py" "$work/port" "$work/meta.log" &
server_pid=$!
for _ in $(seq 1 50); do [[ -s "$work/port" ]] && break; sleep 0.1; done
[[ -s "$work/port" ]] || { echo "FAIL premise: the stand-in did not start" >&2; exit 1; }
base="http://127.0.0.1:$(cat "$work/port")"
urls=(FB_GRAPH_URL="$base" FB_RUPLOAD_URL="$base" FB_ASSETS_URL="$base")
one=(ZIP="$good_zip" EXPECT_SHA256="$first" GRAPH_VERSION=v24.0 "${urls[@]}")
calls() { wc -l < "$work/meta.log" | tr -d ' '; }
sent() { grep -c -E "^POST /(fb_game_bundle|gg_graph_api)/" "$work/meta.log" || true; }

run p0 plan "${one[@]}" APP_ID=1001
if [[ "$rc" != 0 ]] || ! grep -q "Would upload the bundle to app 1001" "$work/p0.log"; then bad "plan: exit $rc"; show p0; else echo "ok   plan: a good zip passes"; fi
[[ "$(calls)" == 0 ]] || bad "plan sent a request"
run p1 plan "${one[@]}" APP_ID=1001 EXPECT_SHA256="$(printf x | sha256sum | cut -d' ' -f1)"; refused p1 "a zip that is not the pack job's" "its sha256 differs"
run p2 plan "${one[@]}" APP_ID=abc; refused p2 "a malformed app id" "app_id is empty or not"
run p2 plan "${one[@]}" APP_ID=1001 GRAPH_VERSION=v24; refused p2 "a malformed graph version" "graph_version must look like"

# upload <case> <app> <token> [NAME=value ...]
upload() { local c="$1" app="$2" tok="$3"; shift 3; run "$c" upload "${one[@]}" APP_ID="$app" FB_UPLOAD_TOKEN="$tok" "$@"; }
upload u1 1001 "EAA$sec"
bid="$(out u1 bundle_instance_id)"
if [[ "$rc" != 0 || "$(out u1 uploaded)" != true || ! "$bid" =~ ^9[0-9]{14}$ ]] || ! grep -q '^POST /fb_game_bundle/upload:' "$work/meta.log"; then
  bad "upload with an EAA token: exit $rc"; show u1
else
  echo "ok   upload: an EAA token goes to fb_game_bundle and reports the bundle id"
fi
upload u2 1001 "GG$sec"
if [[ "$rc" != 0 ]] || ! grep -q '^POST /gg_graph_api/upload:' "$work/meta.log"; then bad "upload with a GG token: exit $rc"; show u2; else echo "ok   upload: a GG token goes to gg_graph_api"; fi
n="$(calls)"
upload u3 1001 "XYZ$sec"; refused u3 "a token that is neither EAA nor GG" "starts with neither EAA"
[[ "$(calls)" == "$n" ]] && echo "ok   upload: an unknown token prefix sends nothing" || bad "upload: a request went out for an unknown token prefix"
upload u4 1001 "EAAwrong"; refused u4 "a wrong token" "opened no upload session"
upload u5 1001 "EAA$sec x"; refused u5 "a token with a space" "FB_UPLOAD_TOKEN holds whitespace"
n="$(sent)"
upload u6 1002 "EAA$sec"; refused u6 "an upload answered 500" "may have taken the bundle"
[[ "$(sent)" == "$((n + 1))" ]] && echo "ok   upload: an upload answered 500 is sent once" || bad "upload: an upload answered 500 was sent again"
n="$(sent)"
upload u7 1008 "EAA$sec"; refused u7 "an upload answered 302" "may have taken the bundle"
[[ "$(sent)" == "$((n + 1))" ]] && echo "ok   upload: a redirect is not followed and not sent again" || bad "upload: a 302 was followed or sent again"
upload u8 1009 "EAA$sec"; refused u8 "an upload that names no bundle id" "may have taken the bundle"
n="$(sent)"
upload u9 1003 "EAA$sec"
[[ "$rc" == 0 && "$(sent)" == "$((n + 2))" ]] && echo "ok   upload: a 429 is tried again" || { bad "upload after a 429: exit $rc"; show u9; }
upload u10 1001 "EAA$sec" FB_GRAPH_URL=http://example.invalid; refused u10 "a plain-http Graph host that is not loopback" "must be https://graph.facebook.com"
upload u11 1001 "EAA$sec" FB_RUPLOAD_URL=https://rupload.facebook.com.example.invalid; refused u11 "a host that only starts with Meta's" "must be https://rupload.facebook.com"
upload u12 1001 "EAA$sec" FB_GRAPH_URL=$'https://graph.faceb\xd0\xbeok.com'; refused u12 "a host with a Cyrillic o" "not ASCII"
run u13 upload "${one[@]}" APP_ID=1001; refused u13 "no token" "no FB_UPLOAD_TOKEN"

# push <case> <app> <bundle> [NAME=value ...]
push() { local c="$1" app="$2" b="$3"; shift 3; run "$c" push "${urls[@]}" APP_ID="$app" BUNDLE_INSTANCE_ID="$b" FB_APP_SECRET="app-$sec" "$@"; }
push q1 1001 "$bid"
[[ "$rc" == 0 && "$(out q1 pushed)" == true ]] && echo "ok   push: a listed bundle is pushed" || { bad "push: exit $rc"; show q1; }
upload u20 1004 "EAA$sec"; b4="$(out u20 bundle_instance_id)"
push q2 1004 "$b4"
[[ "$rc" == 0 && "$(grep -c '^GET /instant-games/assets/1004/bundles' "$work/meta.log")" == 3 ]] \
  && echo "ok   push: the list is asked until the bundle is in it" || { bad "push: polling, exit $rc"; show q2; }
upload u21 1010 "EAA$sec"; b10="$(out u21 bundle_instance_id)"
push q3 1010 "$b10"
[[ "$rc" == 0 ]] && echo "ok   push: the bundle is found on the second page" || { bad "push: paging, exit $rc"; show q3; }
upload u22 1005 "EAA$sec"; b5="$(out u22 bundle_instance_id)"
push q4 1005 "$b5"; refused q4 "a push answered 500" "Meta may have pushed bundle"
[[ "$(grep -c '^POST /instant-games/assets/1005/push-to-production' "$work/meta.log")" == 1 ]] && echo "ok   push: a push answered 500 is sent once" || bad "push: sent again"
upload u23 1006 "EAA$sec"; b6="$(out u23 bundle_instance_id)"
push q5 1006 "$b6"; refused q5 "a push answered success false" "publishing checks failed"
upload u24 1007 "EAA$sec"; b7="$(out u24 bundle_instance_id)"
push q6 1007 "$b7" FB_PROCESS_TIMEOUT=0; refused q6 "a bundle never listed" "nothing was pushed"
grep -q '^POST /instant-games/assets/1007/push-to-production' "$work/meta.log" && bad "push: an unlisted bundle was pushed"
push q7 1001 "$bid" FB_APP_SECRET=wrong; refused q7 "a wrong app secret" "HTTP 401"
push q8 1001 "12x"; refused q8 "a bundle id that is not a number" "BUNDLE_INSTANCE_ID is not"

# Answers a client must survive: deep JSON, a list that is not one, a 429
# while polling, a cursor named twice, a 401 that echoes the credential.
upload u25 1012 "EAA$sec"; b12="$(out u25 bundle_instance_id)"
push q9 1012 "$b12"; refused q9 "a bundle list nested 100000 deep" "for the bundle list of app 1012"
grep -q 'RecursionError\|unexpected error' "$work/q9.log" && bad "push: deep JSON was not caught as a refusal"
upload u31 1017 "EAA$sec"; b17="$(out u31 bundle_instance_id)"
push q14 1017 "$b17"; refused q14 "a bundle list answered 500 with deep JSON" "Meta answered 500"
upload u26 1016 "EAA$sec"; b16="$(out u26 bundle_instance_id)"
push q10 1016 "$b16"; refused q10 "a bundle list whose data is not a list" "for the bundle list of app 1016"
upload u27 1015 "EAA$sec"; b15="$(out u27 bundle_instance_id)"
push q11 1015 "$b15"
[[ "$rc" == 0 && "$(grep -c '^GET /instant-games/assets/1015/bundles' "$work/meta.log")" == 2 ]] \
  && echo "ok   push: a 429 while polling is waited out" || { bad "push: a 429 while polling, exit $rc"; show q11; }
upload u28 1014 "EAA$sec"; b14="$(out u28 bundle_instance_id)"
push q12 1014 "$b14"; refused q12 "a bundle list that names the same cursor twice" "the same page cursor twice"
[[ "$(grep -c '^GET /instant-games/assets/1014/bundles' "$work/meta.log")" == 2 ]] \
  && echo "ok   push: a repeated cursor stops the paging at once" || bad "push: a repeated cursor was followed"
upload u29 1013 "EAA$sec"; refused u29 "an upload 401 that echoes the token" "HTTP 401"
push q13 1013 "$bid"; refused q13 "a bundle list 401 that echoes the app secret" "HTTP 401"
grep -q -F '***' "$work/u29.log" && grep -q -F '***' "$work/q13.log" \
  && echo "ok   a credential Meta echoes is blanked" || { bad "an echoed credential was not blanked"; show u29; show q13; }
# Echoed URL-encoded: a credential with `+`, `/` and `|` is blanked in
# every form, not only the raw one.
enc="S3cr+t/$sec"
rc=0; run u32 upload "${one[@]}" APP_ID=1018 FB_UPLOAD_TOKEN="EAA$enc"; refused u32 "an upload 401 that echoes the token URL-encoded" "HTTP 401"
run q15 push "${urls[@]}" APP_ID=1018 BUNDLE_INSTANCE_ID=1 FB_APP_SECRET="$enc"; refused q15 "a list 401 that echoes the app secret URL-encoded" "HTTP 401"
if grep -q -F -e 'S3cr%2B' -e 'S3cr+t' -e "$sec" "$work/u32.log" "$work/q15.log"; then
  bad "an URL-encoded credential was not blanked"; show u32; show q15
else
  echo "ok   a credential echoed URL-encoded is blanked"
fi

# The client drops the credential from its environment once read.
rc=0; env -i PATH=/usr/bin:/bin FB_UPLOAD_TOKEN="EAA$sec" FB_APP_SECRET="x" python3 -I -c '
import os, sys
sys.path.insert(0, sys.argv[1])
import facebook_instant_games as f
f.take("FB_UPLOAD_TOKEN")
sys.exit(1 if {"FB_UPLOAD_TOKEN", "FB_APP_SECRET"} & set(os.environ) else 0)' "$root/scripts" || rc=$?
[[ "$rc" == 0 ]] && echo "ok   the client removes both credentials from its environment" || bad "the client keeps a credential in its environment"

# ----------------------------------------------------------------- leaks
if grep -q ' LEAK$' "$work/meta.log"; then bad "a credential was sent in a query string"; else echo "ok   no credential in a URL"; fi
if grep -l -F -- "$sec" "$work"/*.log "$work"/*.out 2>/dev/null | grep -v 'meta.log' | grep -q .; then
  bad "a credential is in a log or an output: $(grep -l -F -- "$sec" "$work"/*.log "$work"/*.out | tr '\n' ' ')"
else
  echo "ok   no credential in a log or an output"
fi
client_line="$(grep -E '^  client=\(python3 ' "$script" || true)"
if [[ -z "$client_line" || "$client_line" =~ (TOKEN|SECRET) ]]; then
  bad "the client is not started with argv free of credentials: $client_line"
else
  echo "ok   the client's argv holds no credential"
fi

# The client's environment: the app secret and nothing else of the step's.
# App 1007 never lists the bundle, so the client is still waiting.
push q30 1007 "$b7" POLL_SECONDS=1 FB_PROCESS_TIMEOUT=3 STRAY_FROM_STEP=1 &
job=$!
cpid=""
for _ in $(seq 1 60); do
  cpid="$(pgrep -f "facebook_instant_games[.]py push 1007 $b7" | head -n 1 || true)"
  [[ -z "$cpid" ]] || break
  sleep 0.05
done
names=""
if [[ -n "$cpid" ]]; then names="$(tr '\0' '\n' < "/proc/$cpid/environ" | sed 's/=.*//' | sort | tr '\n' ' ')"; fi
wait "$job" || true
extra="$(printf '%s\n' $names | grep -v -x -E 'FB_APP_SECRET|FB_ASSETS_URL|FB_PROCESS_TIMEOUT|POLL_SECONDS|PATH|LANG|PWD|SHLVL|_' || true)"
if [[ -z "$cpid" ]]; then
  echo "note the client was not seen while it waited (no /proc here?)"
elif [[ " $names " != *" FB_APP_SECRET "* || -n "$extra" ]]; then
  bad "push: the client's environment is '$names'"
else
  echo "ok   push: the client's environment holds the app secret and nothing else of the step's"
fi

# The upload client's environment: the token, never the app secret.
upload u30 1011 "EAA$sec" FB_APP_SECRET="app-$sec" STRAY_FROM_STEP=1 &
job=$!
cpid=""
for _ in $(seq 1 60); do
  cpid="$(pgrep -f "facebook_instant_games[.]py upload .* 1011 " | head -n 1 || true)"
  [[ -z "$cpid" ]] || break
  sleep 0.05
done
names=""
if [[ -n "$cpid" ]]; then names="$(tr '\0' '\n' < "/proc/$cpid/environ" | sed 's/=.*//' | sort | tr '\n' ' ')"; fi
wait "$job" || true
extra="$(printf '%s\n' $names | grep -v -x -E 'FB_UPLOAD_TOKEN|FB_GRAPH_URL|FB_RUPLOAD_URL|POLL_SECONDS|PATH|LANG|PWD|SHLVL|_' || true)"
if [[ -z "$cpid" ]]; then
  echo "note the upload client was not seen (no /proc here?)"
elif [[ " $names " != *" FB_UPLOAD_TOKEN "* || -n "$extra" ]]; then
  bad "upload: the client's environment is '$names'"
else
  echo "ok   upload: the client's environment holds the token and nothing else of the step's"
fi

exit "$fail"
