#!/usr/bin/env bash
# SCRIPT: npm_publish_verdicts.sh
# DESCRIPTION: npm-publish.yml and scripts/npm_publish.sh, as the workflow
#              runs them.
#              The wiring: two jobs, `contents: read` for pack and
#              `contents: read` plus `id-token: write` for publish, the one
#              secret optional and read by one step that dry_run skips, no
#              expression in a run script, no caller checkout in the publish
#              job, `--ignore-scripts` on the publish.
#              stage: the name, version and sha256 of what `npm pack` made;
#              no tarball, two, a private package, a member outside
#              package/, a member twice and a link are refused.
#              plan: a tarball whose sha256, name or version is not the pack
#              job's, a bad dist_tag (npm's semver decides), a prerelease
#              under latest, a bad access, a plain-http registry that is
#              not loopback and
#              provenance off npmjs are refused before the registry is
#              asked; a version the registry has is refused.
#              publish with a stand-in npm: the arguments, the token only in
#              npm's environment, trusted publishing needing the OIDC
#              variables and npm 11.5.1.
#              publish with the real npm against tests/npm_registry_stub.py:
#              the version arrives with the tarball's integrity, a second
#              publish is refused before any PUT, a wrong token fails, the
#              package's lifecycle scripts (which exit 1) do not run, and
#              the token is in no log and nothing is left in RUNNER_TEMP;
#              a registry that serves other bytes fails, and one that lists
#              nothing without a credential is asked again with it.
#              The workflow's own steps, as written, through the isolate
#              step's copy of the library and the clean environment.
#              No real registry is contacted.
# USAGE: bash tests/npm_publish_verdicts.sh
# NEEDS: python3 with PyYAML, node and npm on PATH, tar.
# ----------------------------------------------------
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
script="$root/scripts/npm_publish.sh"
fixture="$root/tests/fixtures/npm-publish"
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

for tool in python3 node npm tar; do
  command -v "$tool" >/dev/null 2>&1 || { echo "FAIL premise: $tool is not installed" >&2; exit 1; }
done
node_bin="$(command -v node)"
node_dir="$(cd "$(dirname "$node_bin")" && pwd -P)"

python3 "$root/tests/deploy_script_env.py" "$script" > /dev/null || exit 1

# ---------------------------------------------------------------- the wiring
python3 - "$root" "$work" <<'PY' || { echo "FAIL npm-publish.yml is not wired as this test expects" >&2; exit 1; }
import re, sys, yaml
root, work = sys.argv[1:]
text = open(f"{root}/.github/workflows/npm-publish.yml").read()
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
if pack.get("permissions") != {"contents": "read"}:
    errs.append("pack must hold contents: read, nothing else")
if pub.get("permissions") != {"contents": "read", "id-token": "write"}:
    errs.append("publish must hold contents: read and id-token: write, nothing else")
if pub.get("needs") != "pack":
    errs.append("publish must need pack")
for name, default in (("dry_run", False), ("provenance", True)):
    if ins[name] != {"type": "boolean", "default": default}:
        errs.append(f"{name} must be a boolean defaulting to {str(default).lower()}")
for name, default in (("build_command", ""), ("dist_tag", "latest"), ("access", ""), ("environment", ""),
                      ("registry_url", "https://registry.npmjs.org/"), ("node_version", "24"),
                      ("working_directory", ".")):
    if ins[name] != {"type": "string", "default": default}:
        errs.append(f"{name} must be a string defaulting to '{default}'")
if list(secrets) != ["npm_token"] or secrets["npm_token"].get("required") is not False:
    errs.append("the one secret is npm_token, optional: trusted publishing and a dry run need none")
body = text[text.index("\nconcurrency:"):]
for name in ins:
    if not re.search(rf"inputs\.{name}\b", body):
        errs.append(f"input {name} is declared and never read")
code = re.sub(r"(?m)^\s*#.*$", "", body)
if "inherit" in code:
    errs.append("a job says inherit: the secret is passed by name")

if "secrets." in str(pack):
    errs.append("the pack job names a secret")
names = [s.get("name") for s in pub["steps"]]
want = ["Check out ci-helpers scripts", "Isolate ci-helpers scripts", "Setup Node", "Download the tarball",
        "Check the tarball and the settings", "Publish", "Release ci-helpers library copy"]
if names != want:
    errs.append(f"publish steps are {names}")
for s in pub["steps"]:
    if "checkout" in str(s.get("uses", "")) and s["with"].get("repository") != "${{ job.workflow_repository }}":
        errs.append("the publish job checks out something other than the library")
    if s.get("uses", "").startswith("actions/setup-node") and (s["with"].get("cache") != "" or s["with"].get("package-manager-cache") is not False):
        errs.append("setup-node in the publish job restores a cache")
    if "run" in s and re.search(r"(?m)(^|[;&|]\s*)\s*npm\b", s["run"]):
        errs.append(f"publish step {s.get('name')} runs npm itself: only npm_publish.sh does")
plan, publish = step(pub, "Check the tarball and the settings"), step(pub, "Publish")
for s in pub["steps"]:
    if s is not publish and "secrets." in str(s):
        errs.append(f"publish step {s.get('name')} names a secret")
if publish.get("if") != "${{ !inputs.dry_run }}" or publish.get("id") != "publish" or plan.get("id") != "plan" or "if" in plan:
    errs.append("the Publish step is id publish and skipped by dry_run; the check step is id plan and always runs")
if pub.get("environment") != "${{ !inputs.dry_run && inputs.environment || '' }}":
    errs.append("the publish job takes the environment input, except in a dry run")
if publish["env"].get("NPM_TOKEN") != "${{ secrets.npm_token }}" or publish["env"].get("NODE_BIN") != "${{ steps.plan.outputs.node }}":
    errs.append("the Publish step reads npm_token as NPM_TOKEN and the node the check step found")
for k in ("TARBALL_NAME", "EXPECT_SHA256", "EXPECT_NAME", "EXPECT_VERSION", "REGISTRY_URL", "DIST_TAG", "ACCESS", "PROVENANCE"):
    if publish["env"].get(k) != plan["env"].get(k) or not plan["env"].get(k):
        errs.append(f"the check step and the Publish step must read the same {k}")
keep = re.search(r"ci-helpers-env '([A-Za-z0-9_ ]+)' \\\n", publish["run"])
if not keep:
    errs.append("the Publish step does not start through the keep list")
else:
    kept = keep.group(1).split()
    mine = [k for k, v in publish["env"].items() if v != ""]
    for k in mine:
        if k not in kept:
            errs.append(f"{k} is in the Publish step's env and not in its keep list")
    for k in ("ACTIONS_ID_TOKEN_REQUEST_URL", "ACTIONS_ID_TOKEN_REQUEST_TOKEN", "GITHUB_WORKFLOW_REF", "GITHUB_SHA",
              "GITHUB_REPOSITORY", "GITHUB_SERVER_URL", "RUNNER_ENVIRONMENT"):
        if k not in kept:
            errs.append(f"{k} is not kept for the Publish step: trusted publishing or provenance needs it")
if '. "$run_lib/scripts/lib_path.sh" secret\n' not in publish["run"]:
    errs.append("the Publish step holds a secret: its PATH must be lib_path.sh secret")
if '/bin/bash "$run_lib/scripts/npm_publish.sh" publish\n' not in publish["run"]:
    errs.append("the Publish step must run npm_publish.sh publish from the checked copy")
stage = step(pack, "Describe the tarball")
for s in pack["steps"] + pub["steps"]:
    if "${{" in s.get("run", ""):
        errs.append(f"{s['name']}: an expression is spliced into the run script")
for s in (stage, plan):
    for k, v in s["env"].items():
        if v != "" and k not in ("LIB", "LIB_HASH") and f'{k}="${k}"' not in s["run"]:
            errs.append(f"{k} is in the {s['name']} step's env and not passed into its clean environment")
conc = d.get("concurrency") or {}
if conc.get("cancel-in-progress") != "${{ inputs.dry_run }}":
    errs.append("only a dry run may be cancelled")
if call["outputs"]["published"]["value"] != "${{ jobs.publish.outputs.published || 'false' }}":
    errs.append("output published must default to false")

src = re.sub(r"(?m)^\s*#.*$", "", open(f"{root}/scripts/npm_publish.sh").read())
if not re.search(r"args=\(publish \"\$TARBALL\" --ignore-scripts ", src):
    errs.append("npm_publish.sh must publish the tarball with --ignore-scripts")
if re.search(r"(?m)(echo|printf|npm_run|>).*\$\{?NPM_TOKEN", re.sub(r"'[^'\n]*'", "''", src)):
    errs.append("npm_publish.sh prints, writes or passes the value of NPM_TOKEN: it may only name it for npm to read")
if "printf '%s:_authToken=${NPM_TOKEN}\\n' \"$auth_key\" > \"$home/npmrc\"" not in src:
    errs.append("npm_publish.sh must write the npmrc with the text ${NPM_TOKEN}, not its value")

for key, s in (("isolate", step(pub, "Isolate ci-helpers scripts")), ("stage", stage), ("plan", plan), ("publish", publish)):
    open(f"{work}/{key}.sh", "w").write(s["run"])
    open(f"{work}/{key}.env", "w").write("".join(f"{k}\n" for k, v in s["env"].items() if v == ""))
for e in errs:
    print(f"FAIL {e}")
sys.exit(1 if errs else 0)
PY
echo "ok   npm-publish.yml: pack with contents: read, publish with id-token: write, the secret in one step that dry_run skips"

# ------------------------------------------------------------ the registry
rt="$work/rt"; mkdir -p "$rt" "$work/home"
token="npm_stand-in-token-$$-$RANDOM"
: > "$work/registry.log"
python3 -I "$root/tests/npm_registry_stub.py" "$work/port" "$work/registry.log" "$token" &
server_pid=$!
for _ in $(seq 1 50); do [[ -s "$work/port" ]] && break; sleep 0.1; done
[[ -s "$work/port" ]] || { echo "FAIL premise: the stand-in registry did not start" >&2; exit 1; }
registry="http://127.0.0.1:$(cat "$work/port")/"
puts() { grep -c '^PUT ' "$work/registry.log" || true; }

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
  elif [[ -n "$(find "$rt" -mindepth 1 -maxdepth 1 -name 'npm-publish.*' -print -quit)" ]]; then
    bad "$2: refused, and a private directory is left in RUNNER_TEMP"
  else
    echo "ok   refused: $2"
  fi
}

# --------------------------------------------------------------------- stage
pkg="$work/pkg"; cp -R "$fixture" "$pkg"; echo 1 > "$pkg/BUILD"
mkdir "$work/packed"
(cd "$pkg" && npm pack --pack-destination "$work/packed" > /dev/null 2>&1) || { echo "FAIL premise: npm pack of the fixture failed" >&2; exit 1; }
run s1 stage OUT_DIR="$work/packed"
tarball="$work/packed/$(out s1 tarball)"
sum="$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$tarball")"
if [[ "$rc" != 0 || "$(out s1 name)" != @ci-helpers-fixture/npm-publish-fixture || "$(out s1 version)" != 0.0.1 \
      || "$(out s1 sha256)" != "$sum" || ! -f "$tarball" ]]; then
  bad "stage of the fixture: exit $rc"; show s1
else
  echo "ok   stage: name, version, tarball and sha256 of what npm pack made"
fi

mkdir "$work/empty"
run s2 stage OUT_DIR="$work/empty"
refused s2 "stage with no tarball" "found 0 entries"
mkdir "$work/two"; cp "$tarball" "$work/two/a.tgz"; cp "$tarball" "$work/two/b.tgz"
run s3 stage OUT_DIR="$work/two"
refused s3 "stage with two tarballs" "found 2 entries"
# Tarballs npm would not make: built here with tarfile.
mk() {  # mk <dir> <kind>
  mkdir -p "$1"
  python3 - "$1/bad.tgz" "$2" <<'PY'
import io, json, sys, tarfile
path, kind = sys.argv[1:]
with tarfile.open(path, "w:gz") as tf:
    def add(name, data):
        ti = tarfile.TarInfo(name); ti.size = len(data); tf.addfile(ti, io.BytesIO(data))
    pkg = {"name": "x-fixture", "version": "1.0.0"}
    if kind == "private":
        pkg["private"] = True
    if kind == "badversion":
        pkg["version"] = "1.0"
    if kind == "buildmeta":
        pkg["version"] = "1.0.0+build.1"
    add("package/package.json", json.dumps(pkg).encode())
    if kind == "escape":
        add("package/../evil.js", b"x")
    if kind == "twice":
        pkg["version"] = "9.9.9"
        add("package/package.json", json.dumps(pkg).encode())
    if kind == "link":
        ti = tarfile.TarInfo("package/link"); ti.type = tarfile.SYMTYPE; ti.linkname = "/etc/passwd"; tf.addfile(ti)
PY
}
for kind in private escape link badversion buildmeta twice; do mk "$work/bad-$kind" "$kind"; done
run s4 stage OUT_DIR="$work/bad-private"; refused s4 "a private package" "private: true"
run s5 stage OUT_DIR="$work/bad-escape"; refused s5 "a member outside package/" "outside package/"
run s6 stage OUT_DIR="$work/bad-link"; refused s6 "a link in the tarball" "not a file or a directory"
run s7 stage OUT_DIR="$work/bad-badversion"; refused s7 "a version that is not semver" "is not a semantic version"
run s8 stage OUT_DIR="$work/bad-buildmeta"; refused s8 "a version with build metadata" "build metadata"
run s9 stage OUT_DIR="$work/bad-twice"; refused s9 "a tarball with package.json twice" "package/package.json' twice"

# ---------------------------------------------------------------------- plan
good=(TARBALL="$tarball" EXPECT_SHA256="$sum" EXPECT_NAME=@ci-helpers-fixture/npm-publish-fixture EXPECT_VERSION=0.0.1
      NODE_BIN="$node_bin" REGISTRY_URL="$registry" PROVENANCE=false)
before="$(wc -l < "$work/registry.log")"
run p1 plan "${good[@]}" EXPECT_SHA256="$(printf tampered | python3 -c 'import hashlib,sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())')"
refused p1 "a tarball that is not the pack job's" "its sha256 differs"
run p2 plan "${good[@]}" EXPECT_VERSION=0.0.2; refused p2 "a version the pack job did not report" "the pack job reported"
run p3 plan "${good[@]}" DIST_TAG=v1; refused p3 "a dist_tag that reads as a version" "reads as a version"
run p3b plan "${good[@]}" DIST_TAG=x; refused p3b "a dist_tag that reads as a range" "reads as a version or a range"
run p3c plan "${good[@]}" DIST_TAG=vv1; refused p3c "a dist_tag npm's semver reads as a range" "reads as a version or a range"
run p4 plan "${good[@]}" DIST_TAG="next tag"; refused p4 "a dist_tag with a space" "must start with a letter"
run p5 plan "${good[@]}" ACCESS=everyone; refused p5 "an access npm does not know" "access must be public, restricted or empty"
run p6 plan "${good[@]}" REGISTRY_URL=http://registry.example.test/; refused p6 "plain http off loopback" "must be https://"
run p7 plan "${good[@]}" PROVENANCE=true; refused p7 "provenance off registry.npmjs.org" "provenance is supported on registry.npmjs.org only"
run p8 plan "${good[@]}" REGISTRY_URL="https://user:pass@registry.example.test/"; refused p8 "a registry_url with credentials" "holds a space, a control character, '@'"
if [[ "$(wc -l < "$work/registry.log")" != "$before" ]]; then
  bad "a refused setting still reached the registry"
else
  echo "ok   the refused settings above never reached the registry"
fi
run p9 plan "${good[@]}" DRY_RUN=true
if [[ "$rc" != 0 || "$(out p9 node)" != "$node_dir/node" || ! "$(out p9 npm_version)" =~ ^[0-9]+\. || "$(puts)" != 0 ]]; then
  bad "plan as a dry run: exit $rc, node '$(out p9 node)'"; show p9
elif ! grep -q "(dry-run)" "$work/p9.log"; then
  bad "plan as a dry run did not run npm publish --dry-run"; show p9
else
  echo "ok   plan as a dry run: the checks, npm publish --dry-run, nothing sent"
fi

# A prerelease: the fixture packed again as 0.0.2-rc.1.
pre="$work/pre"; cp -R "$pkg" "$pre"; mkdir "$work/packed-pre"
python3 - "$pre/package.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1])); d["version"] = "0.0.2-rc.1"; open(sys.argv[1], "w").write(json.dumps(d))
PY
(cd "$pre" && npm pack --pack-destination "$work/packed-pre" > /dev/null 2>&1)
run s8 stage OUT_DIR="$work/packed-pre"
pre_tgz="$work/packed-pre/$(out s8 tarball)"; pre_sum="$(out s8 sha256)"
run p10 plan "${good[@]}" TARBALL="$pre_tgz" EXPECT_SHA256="$pre_sum" EXPECT_VERSION=0.0.2-rc.1
refused p10 "a prerelease under latest" "is a prerelease"
run p11 plan "${good[@]}" TARBALL="$pre_tgz" EXPECT_SHA256="$pre_sum" EXPECT_VERSION=0.0.2-rc.1 DIST_TAG=next
if [[ "$rc" == 0 ]]; then echo "ok   a prerelease under next passes plan"; else bad "a prerelease under next: exit $rc"; show p11; fi

# --------------------------------------------- publish with a stand-in npm
# A node directory whose npm records its arguments and its environment.
fake="$work/fake"; mkdir -p "$fake/bin" "$fake/lib/node_modules/npm/bin"
ln -s "$node_bin" "$fake/bin/node"
# npm's semver, which the script asks about dist_tag, next to the stand-in.
mkdir -p "$fake/lib/node_modules/npm/node_modules"
ln -s "$(node -e 'const p = require("path"); console.log(p.dirname(require.resolve("semver/package.json", {paths: [process.argv[1]]})))' "$(dirname "$(readlink -f "$(command -v npm)")")")" \
  "$fake/lib/node_modules/npm/node_modules/semver"
cat > "$fake/lib/node_modules/npm/bin/npm-cli.js" <<'EOF'
const fs = require("fs");
const a = process.argv.slice(2);
if (a[0] === "--version") { console.log(process.env.FAKE_NPM_VERSION || "11.6.0"); process.exit(0); }
fs.appendFileSync(process.env.CALLS, JSON.stringify({argv: a, env: process.env,
  npmrc: fs.readFileSync(process.env.NPM_CONFIG_USERCONFIG, "utf8")}) + "\n");
// After a publish, the registry serves the tarball's integrity.
if (a[0] === "view" && a.includes("dist.integrity") && fs.statSync(process.env.CALLS + ".tgz").size > 0) {
  const data = fs.readFileSync(fs.readFileSync(process.env.CALLS + ".tgz", "utf8"));
  if (process.env.FAKE_INTEGRITY) { console.log(process.env.FAKE_INTEGRITY); process.exit(0); }
  console.log("sha512-" + require("crypto").createHash("sha512").update(data).digest("base64"));
  process.exit(0);
}
if (a[0] === "view") { console.error("npm error code E404"); process.exit(1); }
if (a[0] === "publish") fs.writeFileSync(process.env.CALLS + ".tgz", a[1]);
process.exit(0);
EOF
oidc=(ACTIONS_ID_TOKEN_REQUEST_URL=https://oidc.example.test/token ACTIONS_ID_TOKEN_REQUEST_TOKEN=oidc-request-token)
fake_run() {  # fake_run <case> [NAME=value ...]
  local c="$1"; shift
  : > "$work/$c.calls"; : > "$work/$c.calls.tgz"
  run "$c" publish "${good[@]}" NODE_BIN="$fake/bin/node" CALLS="$work/$c.calls" "$@"
}
fake_run f1 NPM_TOKEN="$token" DIST_TAG=next ACCESS=public PROVENANCE=true REGISTRY_URL=https://registry.npmjs.org/
python3 - "$work/f1.calls" "$token" "$tarball" <<'PY' > "$work/f1.py.log" 2>&1 && echo "ok   publish: the tarball, --ignore-scripts, --tag, --access, --provenance; the token only in npm's environment" || { bad "publish with a token (stand-in npm)"; sed 's/^/     | /' "$work/f1.py.log"; show f1; }
import json, sys
calls = [json.loads(l) for l in open(sys.argv[1])]
token, tgz = sys.argv[2], sys.argv[3]
pub = [c for c in calls if c["argv"][0] == "publish"]
assert len(pub) == 1, calls
a = pub[0]["argv"]
assert a[:2] == ["publish", tgz] and "--ignore-scripts" in a and "--provenance" in a, a
assert a[a.index("--tag") + 1] == "next" and a[a.index("--access") + 1] == "public", a
assert a[a.index("--registry") + 1] == "https://registry.npmjs.org/", a
assert "--dry-run" not in a, a
for c in calls:
    assert not any(token in x for x in c["argv"]), "the token is an argument"
    assert token not in c["npmrc"], "the token is in the npmrc"
assert pub[0]["npmrc"] == "//registry.npmjs.org/:_authToken=${NPM_TOKEN}\n", pub[0]["npmrc"]
assert pub[0]["env"].get("NPM_TOKEN") == token
PY
if [[ "$rc" != 0 || "$(out f1 published)" != true ]] || grep -q -F "$token" "$work/f1.log" "$work/f1.out"; then
  bad "publish with a token: exit $rc, or the token is in the log"; show f1
elif grep -q "integrity was not compared" "$work/f1.log"; then
  bad "publish with a token: the integrity check did not run"; show f1
fi

fake_run f2 "${oidc[@]}" PROVENANCE=true REGISTRY_URL=https://registry.npmjs.org/
python3 - "$work/f2.calls" <<'PY' > "$work/f2.py.log" 2>&1 && echo "ok   publish without a token: trusted publishing, an empty npmrc, the OIDC variables reach npm" || { bad "trusted publishing (stand-in npm)"; sed 's/^/     | /' "$work/f2.py.log"; show f2; }
import json, sys
calls = [json.loads(l) for l in open(sys.argv[1])]
pub = [c for c in calls if c["argv"][0] == "publish"]
assert len(pub) == 1 and pub[0]["npmrc"] == "", calls
assert pub[0]["env"].get("ACTIONS_ID_TOKEN_REQUEST_TOKEN") == "oidc-request-token"
assert "NPM_TOKEN" not in pub[0]["env"] or pub[0]["env"]["NPM_TOKEN"] == ""
PY
[[ "$rc" == 0 ]] || { bad "trusted publishing: exit $rc"; show f2; }
fake_run f3 PROVENANCE=false
refused f3 "no token and no OIDC token" "must grant 'id-token: write'"
[[ ! -s "$work/f3.calls" ]] || bad "no credential: npm was still asked to view or publish"
fake_run f4 "${oidc[@]}" FAKE_NPM_VERSION=10.9.2 PROVENANCE=false
refused f4 "trusted publishing on npm 10" "cannot use trusted publishing (11.5.1 or later)"
fake_run f5 "${oidc[@]}" FAKE_NPM_VERSION=11.5.0 PROVENANCE=false
refused f5 "trusted publishing on npm 11.5.0" "cannot use trusted publishing"
fake_run f6 "${oidc[@]}" FAKE_NPM_VERSION=11.5.1 PROVENANCE=false
if [[ "$rc" == 0 ]]; then echo "ok   trusted publishing on npm 11.5.1"; else bad "trusted publishing on npm 11.5.1: exit $rc"; show f6; fi

fake_run f7 NPM_TOKEN="$token" PROVENANCE=false FAKE_INTEGRITY=sha512-bm90IHRoZSB0YXJiYWxs
refused f7 "a registry whose integrity is not the tarball's" "the registry's integrity for"

# ------------------------------------------------ publish with the real npm
run r1 publish "${good[@]}" NPM_TOKEN=wrong-token
if [[ "$rc" != 1 || "$(puts)" != 1 ]]; then bad "a wrong token: exit $rc, $(puts) PUT(s)"; show r1
else echo "ok   a token the registry does not accept fails the publish"; fi
run r2 publish "${good[@]}" NPM_TOKEN="$token"
want="sha512-$(python3 -c 'import base64,hashlib,sys; print(base64.b64encode(hashlib.sha512(open(sys.argv[1],"rb").read()).digest()).decode())' "$tarball")"
got="$(npm view @ci-helpers-fixture/npm-publish-fixture@0.0.1 dist.integrity --registry "$registry" 2>/dev/null || true)"
if [[ "$rc" != 0 || "$(out r2 published)" != true || "$got" != "$want" ]]; then
  bad "publish to the stand-in registry: exit $rc, integrity '$got'"; show r2
elif grep -q -F "$token" "$work/r2.log" "$work/r2.out"; then
  bad "the token is in the publish step's output"
elif [[ -n "$(find "$rt" -mindepth 1 -maxdepth 1 -print -quit)" ]]; then
  bad "publish left something in RUNNER_TEMP"
else
  echo "ok   publish: the version arrives with the tarball's integrity; the lifecycle scripts (exit 1) did not run; no token in the output"
fi
run r3 publish "${good[@]}" NPM_TOKEN="$token"
refused r3 "a version the registry has" "is already on"
[[ "$(puts)" == 2 ]] || bad "the second publish sent a PUT: $(puts) in all"
run r4 plan "${good[@]}"
refused r4 "plan for a version the registry has" "is already on"

# A registry that lists nothing without a credential: plan cannot tell and
# says so, the publish step asks with the token.
: > "$work/private.log"
python3 -I "$root/tests/npm_registry_stub.py" "$work/private-port" "$work/private.log" "$token" private &
private_pid=$!
for _ in $(seq 1 50); do [[ -s "$work/private-port" ]] && break; sleep 0.1; done
private_registry="http://127.0.0.1:$(cat "$work/private-port")/"
run v1 plan "${good[@]}" REGISTRY_URL="$private_registry"
if [[ "$rc" != 0 ]] || ! grep -q "wants a credential to list" "$work/v1.log"; then bad "plan against a private registry: exit $rc"; show v1
else echo "ok   plan against a registry that lists nothing without a credential: a notice, and the publish step asks"; fi
run v2 publish "${good[@]}" REGISTRY_URL="$private_registry" NPM_TOKEN=wrong-token
refused v2 "a credential the private registry does not accept, before any PUT" "refused to list"
grep -q '^PUT ' "$work/private.log" && bad "a PUT reached the private registry with a wrong token"
run v3 publish "${good[@]}" REGISTRY_URL="$private_registry" NPM_TOKEN="$token"
if [[ "$rc" != 0 || "$(out v3 published)" != true ]]; then bad "publish to a private registry: exit $rc"; show v3
else echo "ok   publish to a registry that lists nothing without a credential"; fi
kill "$private_pid" 2>/dev/null || true

# ------------------------------------------- the workflow's steps as written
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
# A node and a python3 first on the step's PATH: the Publish step runs neither.
for tool in node python3 npm; do
  printf '#!/bin/sh\necho "%s" >> "%s"\nexit 97\n' "$tool" "$work/hostile.calls" > "$work/hostile/$tool"
  chmod +x "$work/hostile/$tool"
done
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
# The pack job's Pack step leaves the tarball here.
mkdir -p "$wrt/npm-publish-out"; cp "$pre_tgz" "$wrt/npm-publish-out/"
wstep w1 stage "/usr/bin:/bin" RUN_ID=7 RUN_ATTEMPT=2
if [[ "$rc" != 0 || ! "$(out w1 artifact)" =~ ^npm-publish-7-2-[0-9a-f]{16}$ || "$(out w1 sha256)" != "$pre_sum" ]]; then
  bad "the workflow's describe step: exit $rc, artifact '$(out w1 artifact)'"; show w1
else
  echo "ok   the workflow's describe step reports the tarball and a run-specific artifact name"
fi
# What upload-artifact and download-artifact do between the jobs.
cp -R "$wrt/npm-publish-out" "$wrt/npm-publish-in"
step_env=(TARBALL_NAME="$(out w1 tarball)" EXPECT_SHA256="$(out w1 sha256)" EXPECT_NAME="$(out w1 name)"
          EXPECT_VERSION="$(out w1 version)" REGISTRY_URL="$registry" DIST_TAG=next ACCESS="" PROVENANCE=false)
wstep w2 plan "$node_dir:/usr/bin:/bin" "${step_env[@]}" DRY_RUN=true
if [[ "$rc" != 0 || "$(out w2 node)" != "$node_dir/node" ]]; then bad "the workflow's check step: exit $rc"; show w2
else echo "ok   the workflow's check step passes a dry run and names the node it found"; fi
wstep w3 plan "$node_dir:/usr/bin:/bin" "${step_env[@]}" TARBALL_NAME="../../etc/passwd" DRY_RUN=true
if [[ "$rc" == 0 ]] || ! grep -q "the pack job named no tarball" "$work/w3.log"; then bad "the check step accepts a tarball name with a path"; show w3
else echo "ok   the workflow's check step refuses a tarball name that is a path"; fi
wstep w4 publish "$work/hostile:$node_dir:/usr/bin:/bin" "${step_env[@]}" NODE_BIN="$(out w2 node)" NPM_TOKEN="$token"
got="$(npm view @ci-helpers-fixture/npm-publish-fixture@0.0.2-rc.1 dist.integrity --registry "$registry" 2>/dev/null || true)"
if [[ "$rc" != 0 || "$(out w4 published)" != true || -z "$got" ]]; then
  bad "the workflow's Publish step: exit $rc"; show w4
elif [[ -s "$work/hostile.calls" ]]; then
  bad "the Publish step ran $(tr '\n' ' ' < "$work/hostile.calls")from the step's PATH"
elif grep -q -F -e "$token" -e decoy-value "$work/w4.log" "$work/w4.out"; then
  bad "the Publish step printed the token, or a variable outside its keep list reached it"
else
  echo "ok   the workflow's Publish step publishes with the checked node, not the step's PATH; no token in its output"
fi

[[ "$fail" == 0 ]] && echo "all npm-publish verdicts passed"
exit "$fail"
