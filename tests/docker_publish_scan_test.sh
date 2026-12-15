#!/usr/bin/env bash
# SCRIPT: docker_publish_scan_test.sh
# DESCRIPTION: docker-hub-publish.yml and artifactory-docker-publish.yml are
#              one job each that calls docker-multiarch.yml with the scan
#              before the push on, and take the same inputs. In
#              docker-multiarch.yml the scan runs in the build job, which
#              holds no secret, before the layout is uploaded; a failed scan
#              leaves no step that uploads and the push job, which needs the
#              build job and has no status function in its `if:`, does not
#              start. docker_scan_oci.sh scans every platform image of a
#              layout, skips attestations, fails on a finding or on a Trivy
#              error, and only warns on a finding when told to;
#              docker_publish_plan.sh derives the tags and the push decision.
#              Trivy is stubbed: it records its argv and answers from the
#              layout it is given.
# USAGE: bash tests/docker_publish_scan_test.sh
# ----------------------------------------------------
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail=0
ok() { echo "ok   $*"; }
bad() { echo "FAIL $*"; fail=1; }

# --- the workflows' shape -----------------------------------------------------
if python3 - "$root" <<'PY'
import re, sys, yaml
root = sys.argv[1]
bad = 0
def err(m):
    global bad
    print(f"FAIL {m}"); bad = 1
def load(name):
    d = yaml.safe_load(open(f"{root}/.github/workflows/{name}"))
    return d, d.get("on", d.get(True))["workflow_call"]
STATUS = re.compile(r"\b(always|failure|cancelled)\s*\(")

engine, call = load("docker-multiarch.yml")
ins = call["inputs"]
for name, want in (("scan_before_push", False), ("dry_run", False), ("scan_after_build", True),
                   ("fail_on_scan_findings", False), ("push_latest", False), ("tag_sha", False),
                   ("tag_branch", False), ("tag", ""), ("tag_suffix", ""), ("extra_tags", ""),
                   ("publish_ref_pattern", ""), ("push_on_pull_request", True)):
    if name not in ins:
        err(f"docker-multiarch.yml has no input {name}")
    elif ins[name].get("default") != want or ins[name].get("required"):
        err(f"docker-multiarch.yml: {name} defaults to {ins[name].get('default')!r}, not {want!r}; a current caller would change")
b, p = engine["jobs"]["build"], engine["jobs"]["push"]
steps = b["steps"]
ids = [s.get("id") for s in steps]
names = [s.get("name") for s in steps]
def at(key):
    return ids.index(key) if key in ids else names.index(key)
try:
    plan, built, tinst, scan, stage, upload = (at("plan"), at("build"), at("trivy_pre"), at("scan_pre"),
                                               at("stage"), at("Upload the image layout"))
except ValueError as e:
    err(f"the build job lacks a step: {e}"); sys.exit(1)
if not plan < built < tinst < scan < stage < upload:
    err("the build job does not run plan, build, install Trivy, scan, split, upload in that order")
for i in (tinst, scan):
    if steps[i].get("if") != "${{ inputs.scan_before_push }}":
        err(f"step {steps[i]['name']!r} is not gated on scan_before_push alone: {steps[i].get('if')!r}")
if "docker_scan_oci.sh" not in steps[scan]["run"] or 'LAYOUT="$RUNNER_TEMP/docker-multiarch-out"' not in steps[scan]["run"]:
    err("the scan step does not run docker_scan_oci.sh on the layout the build wrote")
if (steps[scan].get("env") or {}).get("FAIL_ON_FINDINGS") != "${{ inputs.fail_on_scan_findings }}" \
        or (steps[scan].get("env") or {}).get("SEVERITY") != "${{ inputs.trivy_severity }}":
    err("the scan step does not take the severity and the fail policy from the inputs")
for s in steps:
    if "continue-on-error" in s:
        err(f"build step {s.get('name')!r} sets continue-on-error; a failed scan could go on")
if "continue-on-error" in b or "continue-on-error" in p:
    err("a job sets continue-on-error")
# After a failed scan, a step runs only with a status function in its `if:`.
# None of those may publish the layout.
for s in steps[scan + 1:]:
    cond = str(s.get("if", ""))
    runs_after_failure = bool(STATUS.search(cond)) and "success()" not in cond
    publishes = "upload-artifact" in str(s.get("uses", "")) or "artifact_parts.sh" in str(s.get("run", ""))
    if runs_after_failure and publishes:
        err(f"step {s.get('name')!r} publishes the layout and runs after a failed scan")
if "secrets." in yaml.safe_dump(b):
    err("the build job, where the scan runs, reads a secret")
if steps[upload].get("if") != "${{ (success() && steps.plan.outputs.push == 'true') && steps.ci_publication_check_1.outcome == 'success' }}":
    err(f"the upload runs without a planned push, or after a failure: {steps[upload].get('if')!r}")
if p.get("needs") != "build":
    err("the push job does not need the build job")
if p.get("if") != "${{ needs.build.outputs.push == 'true' }}" or STATUS.search(str(p.get("if"))):
    err(f"the push job's if is {p.get('if')!r}: it must start only after the build job passed and planned a push")
if b["outputs"].get("push") != "${{ steps.plan.outputs.push }}" or b["outputs"].get("tags") != "${{ steps.plan.outputs.tags }}":
    err("the build job does not hand on the plan's push and tags")
for s in p["steps"]:
    if s.get("name") in ("Log in to registry", "Push the image layout") and "if" in s:
        err(f"push step {s['name']!r} has an if; it must run only when every step before it passed")
    if s.get("name") == "Push the image layout" and (s.get("env") or {}).get("TAGS") != "${{ needs.build.outputs.tags }}":
        err("the push step does not push the planned tags")
plan_env = steps[plan].get("env") or {}
for k, v in (("TAG", "inputs.tag"), ("DRY_RUN", "inputs.dry_run"), ("PUBLISH_REF_PATTERN", "inputs.publish_ref_pattern"),
             ("REF", "github.ref"), ("HEAD_REF", "github.head_ref"), ("SHA", "github.sha"),
             ("PUSH_LATEST", "inputs.push_latest"), ("EXTRA_TAGS", "inputs.extra_tags"),
             ("EVENT_NAME", "github.event_name"), ("PUSH_ON_PULL_REQUEST", "inputs.push_on_pull_request")):
    if plan_env.get(k) != "${{ " + v + " }}":
        err(f"the plan step's {k} is {plan_env.get(k)!r}")
    if f'{k}="${k}"' not in steps[plan]["run"]:
        err(f"the plan step drops {k} in env -i")

wrappers = {}
for name, registry in (("docker-hub-publish.yml", "docker.io"), ("artifactory-docker-publish.yml", "${{ inputs.registry }}")):
    try:
        d, c = load(name)
    except OSError:
        err(f"{name} does not exist"); continue
    wrappers[name] = c
    if list(d["jobs"]) != ["publish"]:
        err(f"{name}: jobs are {list(d['jobs'])}, not one publish job"); continue
    j = d["jobs"]["publish"]
    if j.get("uses") != "./.github/workflows/docker-multiarch.yml" or "steps" in j:
        err(f"{name} does not call docker-multiarch.yml and nothing else")
    w = j.get("with") or {}
    if w.get("scan_before_push") is not True or w.get("scan_after_build") is not False:
        err(f"{name} does not fix the scan before the push on and the scan after it off")
    if w.get("registry") != registry:
        err(f"{name}: registry is {w.get('registry')!r}")
    if w.get("trivy_severity") != "${{ inputs.scan_severity }}":
        err(f"{name} does not forward scan_severity")
    for k, v in c["inputs"].items():
        if k in ("registry", "repository", "image_name", "scan_severity"):
            continue
        if w.get(k) != "${{ inputs." + k + " }}":
            err(f"{name} does not forward {k}")
        if k not in ins:
            err(f"{name}: docker-multiarch.yml has no input {k}")
    if c["inputs"]["fail_on_scan_findings"].get("default") is not True:
        err(f"{name}: fail_on_scan_findings does not default to true")
    if (c["inputs"].get("push_on_pull_request") or {}).get("default") is not False:
        err(f"{name}: push_on_pull_request does not default to false; a pull request would push")
    if c["inputs"]["dry_run"].get("default") is not False or c["inputs"]["push_latest"].get("default") is not False:
        err(f"{name}: dry_run or push_latest does not default to false")
    if j.get("secrets") != {"registry_token": "${{ secrets.registry_token }}"} or list(c.get("secrets") or {}) != ["registry_token"]:
        err(f"{name} passes or declares a secret other than registry_token")
    if j.get("permissions") != {"contents": "read", "packages": "write"}:
        err(f"{name}: permissions are {j.get('permissions')}")
    if sorted(c["outputs"]) != ["image_digest", "image_ref", "pushed", "tags"]:
        err(f"{name}: outputs are {sorted(c['outputs'])}")
if len(wrappers) == 2:
    hub, art = wrappers["docker-hub-publish.yml"]["inputs"], wrappers["artifactory-docker-publish.yml"]["inputs"]
    only = sorted(set(art) ^ set(hub))
    if only != ["registry", "repository"] or "registry" in hub:
        err(f"the wrappers' inputs differ by {only}, not by registry and repository on the Artifactory one")
    for k in hub:
        if k in art and hub[k] != art[k]:
            err(f"input {k} differs between the wrappers: {hub[k]} / {art[k]}")
    if "docker.io/{0}" not in str(yaml.safe_load(open(f"{root}/.github/workflows/docker-hub-publish.yml"))["jobs"]["publish"]["with"]["image_name"]):
        err("docker-hub-publish.yml does not push to docker.io/<image_name>")
sys.exit(bad)
PY
then ok "wrappers call docker-multiarch.yml with the scan before the push; a failed scan leaves no upload and no push job"
else bad "workflow shape"; fi

# --- docker_publish_plan.sh ---------------------------------------------------
plan="$root/scripts/docker_publish_plan.sh"
sha=0123456789abcdef0123456789abcdef01234567
# expect_plan <label> <rc> <tags> <push> VAR=value...
expect_plan() {
  local label="$1" want_rc="$2" want_tags="$3" want_push="$4" rc=0
  shift 4
  rm -f "$work/out"
  env -i PATH="$PATH" GITHUB_OUTPUT="$work/out" "$@" bash "$plan" > "$work/log" 2>&1 || rc=$?
  if [[ "$rc" != "$want_rc" ]]; then bad "plan: $label (rc=$rc, want $want_rc)"; sed 's/^/     /' "$work/log"; return; fi
  if [[ "$want_rc" == 0 ]]; then
    if ! grep -qx "tags=$want_tags" "$work/out" || ! grep -qx "push=$want_push" "$work/out"; then
      bad "plan: $label"; sed 's/^/     /' "$work/out"; return
    fi
  elif [[ -s "$work/out" ]]; then
    bad "plan: $label wrote outputs and failed"; return
  fi
  ok "plan: $label"
}
expect_plan "a given tag is the only tag, and is pushed" 0 1.2.3 true TAG=1.2.3 REF=refs/heads/main REF_NAME=main REF_TYPE=branch
expect_plan "push_latest adds latest, as before" 0 1.2.3,latest true TAG=1.2.3 PUSH_LATEST=true
expect_plan "a release branch gives its version" 0 1.2.3 true REF=refs/heads/release/1.2.3 REF_NAME=release/1.2.3 REF_TYPE=branch
expect_plan "release/vX.Y.Z gives the version without the v" 0 1.2.3-rc1 true REF_NAME=release/v1.2.3-rc1 REF_TYPE=branch
expect_plan "a branch that only looks like a version is refused" 2 "" "" REF_NAME=1.2.3 REF_TYPE=branch
expect_plan "a pull request from a release branch gives its version" 0 3.1.0 true REF=refs/pull/7/merge REF_NAME=7/merge REF_TYPE=branch HEAD_REF=release/3.1.0
expect_plan "a v tag gives the version without the v" 0 2.0.0 true REF=refs/tags/v2.0.0 REF_NAME=v2.0.0 REF_TYPE=tag
expect_plan "a bare version tag" 0 2.0.0-beta.1 true REF=refs/tags/2.0.0-beta.1 REF_NAME=2.0.0-beta.1 REF_TYPE=tag
expect_plan "tag_suffix makes a release candidate" 0 1.2.3-rc.4 true REF_NAME=release/1.2.3 REF_TYPE=branch TAG_SUFFIX=-rc.4
expect_plan "sha, branch and extra tags, without duplicates" 0 "1.2.3,latest,sha-0123456,release-1.2.3,a,b" true \
  REF_NAME=release/1.2.3 REF_TYPE=branch PUSH_LATEST=true TAG_SHA=true TAG_BRANCH=true "SHA=$sha" "EXTRA_TAGS= a , latest
b,1.2.3"
expect_plan "dry_run plans the tags and no push" 0 1.2.3 false TAG=1.2.3 DRY_RUN=true
expect_plan "a ref outside publish_ref_pattern is not pushed" 0 1.2.3 false TAG=1.2.3 REF=refs/heads/feature/x 'PUBLISH_REF_PATTERN=refs/heads/main|refs/tags/.*'
expect_plan "a ref inside publish_ref_pattern is pushed" 0 1.2.3 true TAG=1.2.3 REF=refs/tags/1.2.3 'PUBLISH_REF_PATTERN=refs/heads/main|refs/tags/.*'
expect_plan "publish_ref_pattern matches the whole ref" 0 1.2.3 false TAG=1.2.3 REF=refs/heads/main-old 'PUBLISH_REF_PATTERN=refs/heads/main|refs/tags/.*'
expect_plan "dry_run wins over a matching ref" 0 1.2.3 false TAG=1.2.3 DRY_RUN=true REF=refs/heads/main PUBLISH_REF_PATTERN=refs/heads/main
expect_plan "a pull request pushes by default, as before" 0 1.2.3 true TAG=1.2.3 REF=refs/pull/7/merge EVENT_NAME=pull_request
expect_plan "a pull request with push_on_pull_request off is not pushed" 0 1.2.3 false TAG=1.2.3 REF=refs/pull/7/merge EVENT_NAME=pull_request PUSH_ON_PULL_REQUEST=false
expect_plan "pull_request_target with push_on_pull_request off is not pushed" 0 1.2.3 false TAG=1.2.3 REF=refs/heads/main EVENT_NAME=pull_request_target PUSH_ON_PULL_REQUEST=false
expect_plan "a push event with push_on_pull_request off is pushed" 0 1.2.3 true TAG=1.2.3 REF=refs/heads/main EVENT_NAME=push PUSH_ON_PULL_REQUEST=false
expect_plan "push_on_pull_request that is not a boolean is refused" 2 "" "" TAG=1.2.3 EVENT_NAME=pull_request PUSH_ON_PULL_REQUEST=no
expect_plan "no tag on a branch that is not release/X.Y.Z is refused" 2 "" "" REF=refs/heads/main REF_NAME=main REF_TYPE=branch
expect_plan "release/ with no version is refused" 2 "" "" REF_NAME=release/next REF_TYPE=branch
expect_plan "a tag that is not a version is refused" 2 "" "" REF_NAME=nightly REF_TYPE=tag
expect_plan "a pull request from another branch does not read the base's tag" 2 "" "" REF_NAME=9/merge REF_TYPE=branch HEAD_REF=feature/x
# shellcheck disable=SC2016  # literal $(id) is the point
for t in '1.2.3;id' '$(id)' '-x' 'a/b' 'a b'; do
  expect_plan "tag '$t' is refused" 2 "" "" "TAG=$t"
  expect_plan "extra tag '$t' is refused" 2 "" "" TAG=1.2.3 "EXTRA_TAGS=$t"
done
expect_plan "a suffix that breaks the tag is refused" 2 "" "" TAG=1.2.3 'TAG_SUFFIX=;id'
expect_plan "tag_sha without a commit is refused" 2 "" "" TAG=1.2.3 TAG_SHA=true SHA=abc
expect_plan "tag_branch on a tag ref is refused" 2 "" "" TAG=1.2.3 TAG_BRANCH=true REF_TYPE=tag REF_NAME=1.2.3
expect_plan "a boolean that is not one is refused, not read as false" 2 "" "" TAG=1.2.3 DRY_RUN=yes
expect_plan "a pattern that is not a regular expression is refused" 2 "" "" TAG=1.2.3 REF=refs/heads/main 'PUBLISH_REF_PATTERN=('
expect_plan "a line break in the ref is refused" 2 "" "" TAG=1.2.3 "REF=refs/heads/main
push=true"

# --- docker_scan_oci.sh --------------------------------------------------------
scan="$root/scripts/docker_scan_oci.sh"
# Every layout is built in $work/build, then moved into place: the helpers
# work on fixed paths only.
blob() {  # blob: $work/blob.in -> $work/build/blobs/sha256/<sha256>, prints the hex
  local h; h="$(sha256sum < "$work/blob.in" | cut -d' ' -f1)"
  mkdir -p "$work/build/blobs/sha256"; cp "$work/blob.in" "$work/build/blobs/sha256/$h"; echo "$h"
}
image() {  # image <text>: a config, a layer and a manifest; prints the manifest hex
  local c l
  echo "{\"config\":\"$1\"}" > "$work/blob.in"; c="$(blob)"
  echo "layer $1" > "$work/blob.in"; l="$(blob)"
  printf '{"schemaVersion":2,"mediaType":"application/vnd.oci.image.manifest.v1+json","config":{"digest":"sha256:%s"},"layers":[{"digest":"sha256:%s"}]}' "$c" "$l" > "$work/blob.in"
  blob
}
attest() {  # attest <text>: a manifest of one in-toto layer, as buildx writes; prints its hex
  local c l
  echo '{}' > "$work/blob.in"; c="$(blob)"
  echo "statement $1" > "$work/blob.in"; l="$(blob)"
  printf '{"schemaVersion":2,"mediaType":"application/vnd.oci.image.manifest.v1+json","config":{"digest":"sha256:%s"},"layers":[{"mediaType":"application/vnd.in-toto+json","digest":"sha256:%s"}]}' "$c" "$l" > "$work/blob.in"
  blob
}
M='application/vnd.oci.image.manifest.v1+json'
I='application/vnd.oci.image.index.v1+json'
top() {  # top <mediaType> <hex>: oci-layout and index.json of $work/build
  printf '{"imageLayoutVersion":"1.0.0"}' > "$work/build/oci-layout"
  printf '{"schemaVersion":2,"manifests":[{"mediaType":"%s","digest":"sha256:%s","size":1}]}' "$1" "$2" > "$work/build/index.json"
}
# multi: linux/amd64, linux/arm64 and the attestation buildx adds.
# noimg: the attestation alone. single: one image, no index under the top.
mk_layout() {  # mk_layout multi|noimg|single
  local a b t x
  rm -rf "$work/build"; mkdir -p "$work/build"
  case "$1" in
    multi)
      a="$(image amd64)"; b="$(image arm64)"; t="$(attest attestation)"
      echo "$a" > "$work/digest.amd64"; echo "$b" > "$work/digest.arm64"; echo "$t" > "$work/digest.att"
      printf '{"schemaVersion":2,"mediaType":"%s","manifests":[{"mediaType":"%s","digest":"sha256:%s","size":1,"platform":{"architecture":"amd64","os":"linux"}},{"mediaType":"%s","digest":"sha256:%s","size":1,"platform":{"architecture":"arm64","os":"linux"}},{"mediaType":"%s","digest":"sha256:%s","size":1,"annotations":{"vnd.docker.reference.type":"attestation-manifest","vnd.docker.reference.digest":"sha256:%s"},"platform":{"architecture":"unknown","os":"unknown"}}]}' \
        "$I" "$M" "$a" "$M" "$b" "$M" "$t" "$a" > "$work/blob.in"
      x="$(blob)"; top "$I" "$x"; mv "$work/build" "$work/multi" ;;
    noimg)
      t="$(attest attestation)"
      printf '{"schemaVersion":2,"mediaType":"%s","manifests":[{"mediaType":"%s","digest":"sha256:%s","size":1,"annotations":{"vnd.docker.reference.type":"attestation-manifest"},"platform":{"architecture":"unknown","os":"unknown"}}]}' \
        "$I" "$M" "$t" > "$work/blob.in"
      x="$(blob)"; top "$I" "$x"; mv "$work/build" "$work/noimg" ;;
    unknown)
      a="$(image amd64)"; t="$(image hidden)"
      printf '{"schemaVersion":2,"mediaType":"%s","manifests":[{"mediaType":"%s","digest":"sha256:%s","size":1,"platform":{"architecture":"amd64","os":"linux"}},{"mediaType":"%s","digest":"sha256:%s","size":1,"platform":{"architecture":"unknown","os":"unknown"}}]}' \
        "$I" "$M" "$a" "$M" "$t" > "$work/blob.in"
      x="$(blob)"; top "$I" "$x"; mv "$work/build" "$work/unknown" ;;
    disguised)  # an image annotated as an attestation of the amd64 image
      a="$(image amd64)"; t="$(image hidden)"
      printf '{"schemaVersion":2,"mediaType":"%s","manifests":[{"mediaType":"%s","digest":"sha256:%s","size":1,"platform":{"architecture":"amd64","os":"linux"}},{"mediaType":"%s","digest":"sha256:%s","size":1,"annotations":{"vnd.docker.reference.type":"attestation-manifest","vnd.docker.reference.digest":"sha256:%s"},"platform":{"architecture":"unknown","os":"unknown"}}]}' \
        "$I" "$M" "$a" "$M" "$t" "$a" > "$work/blob.in"
      x="$(blob)"; top "$I" "$x"; mv "$work/build" "$work/disguised" ;;
    stray)  # a real attestation that refers to no image of the index
      a="$(image amd64)"; t="$(attest stray)"
      printf '{"schemaVersion":2,"mediaType":"%s","manifests":[{"mediaType":"%s","digest":"sha256:%s","size":1,"platform":{"architecture":"amd64","os":"linux"}},{"mediaType":"%s","digest":"sha256:%s","size":1,"annotations":{"vnd.docker.reference.type":"attestation-manifest","vnd.docker.reference.digest":"sha256:%064d"},"platform":{"architecture":"unknown","os":"unknown"}}]}' \
        "$I" "$M" "$a" "$M" "$t" 0 > "$work/blob.in"
      x="$(blob)"; top "$I" "$x"; mv "$work/build" "$work/stray" ;;
    single)
      x="$(image only)"; echo "$x" > "$work/digest.single"
      top "$M" "$x"; mv "$work/build" "$work/single" ;;
    *) return 1 ;;
  esac
}
mk_layout multi
mk_layout single
mk_layout unknown
mk_layout disguised
mk_layout stray

# The stub Trivy: one line of argv per call, then the manifest digest of the
# layout it was given. STUB_FIND: a digest that has findings (the exit code
# the script asked for). STUB_ERROR: a digest Trivy fails on, with 1, as the
# real one does for its own errors.
mkdir -p "$work/bin" "$work/cache"
cat > "$work/bin/trivy" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$TRIVY_LOG"
code=0; input=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --exit-code) code="$2"; shift 2 ;;
    --input) input="$2"; shift 2 ;;
    *) shift ;;
  esac
done
[[ -f "$input/oci-layout" && -d "$input/blobs/sha256" ]] || { echo "stub: no layout at '$input'" >&2; exit 1; }
d="$(python3 -c 'import json,sys; m=json.load(open(sys.argv[1]))["manifests"]; assert len(m)==1; print(m[0]["digest"][7:])' "$input/index.json")" || exit 1
[[ -f "$input/blobs/sha256/$d" ]] || { echo "stub: manifest $d not readable through the layout" >&2; exit 1; }
echo "$d" >> "$TRIVY_SEEN"
if [[ "$d" == "${STUB_ERROR:-}" ]]; then echo "stub: FATAL" >&2; exit 1; fi
if [[ "$d" == "${STUB_FIND:-}" ]]; then echo "stub: CVE-0000-0000 HIGH"; exit "$code"; fi
exit 0
SH
chmod +x "$work/bin/trivy"
export TRIVY_LOG="$work/trivy.log" TRIVY_SEEN="$work/trivy.seen"
run_scan() {  # run_scan <layout> [VAR=value...] -> rc
  local layout="$1"; shift
  : > "$TRIVY_LOG"; : > "$TRIVY_SEEN"; rm -f "$work/out"
  local rc=0
  env LAYOUT="$layout" TRIVY_PATH="$work/bin/trivy" CACHE_DIR="$work/cache" GITHUB_OUTPUT="$work/out" "$@" \
    bash "$scan" > "$work/log" 2>&1 || rc=$?
  echo "$rc"
}
amd="$(cat "$work/digest.amd64")"; arm="$(cat "$work/digest.arm64")"; att="$(cat "$work/digest.att")"

rc="$(run_scan "$work/multi")"
if [[ "$rc" == 0 && "$(wc -l < "$TRIVY_SEEN")" == 2 ]] && grep -qx "$amd" "$TRIVY_SEEN" && grep -qx "$arm" "$TRIVY_SEEN" \
    && ! grep -qx "$att" "$TRIVY_SEEN" && grep -qx "platforms=2" "$work/out" && grep -qx "findings=false" "$work/out"; then
  ok "scan: every platform image is scanned, the attestation is not, and a clean image passes"
else bad "scan: clean multi-platform layout (rc=$rc)"; sed 's/^/     /' "$work/log"; fi
# The flags every Trivy call here carries: no telemetry, no update check, no
# network for the database, vulnerabilities only, an exit code for findings
# that Trivy's own errors do not use.
flags_ok=1
while IFS= read -r line; do
  for f in "--disable-telemetry" "--skip-version-check" "--skip-db-update" "--offline-scan" "--scanners vuln" \
           "--severity CRITICAL,HIGH" "--exit-code 10" "--ignore-unfixed" "--cache-dir $work/cache" " image "; do
    [[ " $line " == *"$f"* ]] || { flags_ok=0; echo "     missing '$f' in: $line"; }
  done
done < "$TRIVY_LOG"
if [[ "$flags_ok" == 1 && -s "$TRIVY_LOG" ]]; then ok "scan: Trivy runs offline, without telemetry, for vulnerabilities only"; else bad "scan: Trivy flags"; fi

# An unknown/unknown manifest is skipped only as the attestation buildx
# marks: one without the annotation would be pushed and never scanned.
# The attestation annotation is not trusted on its own: an image under it,
# or an attestation of no image here, is refused.
rc="$(run_scan "$work/disguised")"
if [[ "$rc" == 1 ]] && grep -q "not an in-toto statement" "$work/log"; then
  ok "scan: an image annotated as an attestation is refused"
else bad "scan: disguised attestation (rc=$rc)"; sed 's/^/     /' "$work/log"; fi
rc="$(run_scan "$work/stray")"
if [[ "$rc" == 1 ]] && grep -q "refers to no image" "$work/log"; then
  ok "scan: an attestation of no image in the index is refused"
else bad "scan: stray attestation (rc=$rc)"; sed 's/^/     /' "$work/log"; fi
rc="$(run_scan "$work/unknown")"
if [[ "$rc" == 1 ]] && grep -q "unknown/unknown" "$work/log"; then
  ok "scan: an unknown/unknown manifest that is not an attestation is refused"
else bad "scan: unannotated unknown/unknown manifest (rc=$rc)"; sed 's/^/     /' "$work/log"; fi
# The finding is in the second platform only: a scan of the layout as a whole
# reads the first image and would pass.
rc="$(run_scan "$work/multi" "STUB_FIND=$arm")"
if [[ "$rc" == 1 && "$(wc -l < "$TRIVY_SEEN")" == 2 ]] && grep -q "nothing is pushed" "$work/log" && grep -qx "findings=true" "$work/out"; then
  ok "scan: a finding in the second platform fails the scan"
else bad "scan: finding in arm64 (rc=$rc)"; sed 's/^/     /' "$work/log"; fi
rc="$(run_scan "$work/multi" "STUB_FIND=$amd")"
if [[ "$rc" == 1 && "$(wc -l < "$TRIVY_SEEN")" == 2 ]]; then ok "scan: a finding in the first platform fails it, after the second was scanned too"
else bad "scan: finding in amd64 (rc=$rc)"; fi
rc="$(run_scan "$work/multi" "STUB_FIND=$arm" FAIL_ON_FINDINGS=false)"
if [[ "$rc" == 0 ]] && grep -q "^::warning::" "$work/log" && grep -qx "findings=true" "$work/out"; then
  ok "scan: fail_on_scan_findings false warns and passes"
else bad "scan: warn policy (rc=$rc)"; sed 's/^/     /' "$work/log"; fi
# A scan that did not run is not a pass, whatever the policy.
for policy in true false; do
  rc="$(run_scan "$work/multi" "STUB_ERROR=$arm" "FAIL_ON_FINDINGS=$policy")"
  if [[ "$rc" == 1 ]] && grep -q "did not finish" "$work/log" && [[ ! -s "$work/out" ]]; then
    ok "scan: a Trivy error fails the scan (fail_on_scan_findings $policy)"
  else bad "scan: Trivy error with policy $policy (rc=$rc)"; sed 's/^/     /' "$work/log"; fi
done
rc="$(run_scan "$work/multi" SEVERITY=LOW,MEDIUM IGNORE_UNFIXED=false)"
if [[ "$rc" == 0 ]] && grep -q -- "--severity LOW,MEDIUM" "$TRIVY_LOG" && ! grep -q -- "--ignore-unfixed" "$TRIVY_LOG"; then
  ok "scan: the severity list and ignore_unfixed reach Trivy"
else bad "scan: severity (rc=$rc)"; fi
rc="$(run_scan "$work/single" "STUB_FIND=$(cat "$work/digest.single")")"
if [[ "$rc" == 1 && "$(wc -l < "$TRIVY_SEEN")" == 1 ]]; then ok "scan: a single-platform layout is scanned"
else bad "scan: single image (rc=$rc)"; sed 's/^/     /' "$work/log"; fi

mk_layout noimg
rc="$(run_scan "$work/noimg")"
if [[ "$rc" == 1 && ! -s "$TRIVY_LOG" ]] && grep -q "no platform image" "$work/log"; then ok "scan: a layout with no platform image fails, it does not pass unscanned"
else bad "scan: no platform image (rc=$rc)"; sed 's/^/     /' "$work/log"; fi
as_index() {  # as_index <layout> attindex|imgindex: that entry's body becomes an index of an unlisted image
  python3 - "$1" "$2" <<'PY'
import hashlib, json, os, sys
root, how = sys.argv[1], sys.argv[2]
B = os.path.join(root, "blobs", "sha256")
def rd(h): return json.load(open(os.path.join(B, h)))
def wr(o):
    b = json.dumps(o).encode(); h = hashlib.sha256(b).hexdigest()
    open(os.path.join(B, h), "wb").write(b); return "sha256:" + h
top = json.load(open(os.path.join(root, "index.json")))
d = rd(top["manifests"][0]["digest"][7:])
# The hidden image: a fresh manifest the index does not list.
hid = {"mediaType": "application/vnd.oci.image.manifest.v1+json", "size": 1,
       "digest": wr({"schemaVersion": 2, "mediaType": "application/vnd.oci.image.manifest.v1+json",
                     "config": {"digest": wr({"hidden": 1})}, "layers": []}),
       "platform": {"os": "linux", "architecture": "amd64"}}
e = d["manifests"][2 if how == "attindex" else 1]
b = rd(e["digest"][7:]); b["mediaType"] = "application/vnd.oci.image.index.v1+json"; b["manifests"] = [hid]
e["digest"] = wr(b)
top["manifests"][0]["digest"] = wr(d)
json.dump(top, open(os.path.join(root, "index.json"), "w"))
PY
}
tamper() {  # tamper <how> -> rc of a scan of a tampered copy
  rm -rf "$work/t"; cp -R "$work/multi" "$work/t"
  case "$1" in
    two) python3 -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); d["manifests"]*=2; json.dump(d,open(p,"w"))' "$work/t/index.json" ;;
    badref) python3 -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); d["manifests"][0]["digest"]="sha256:../../x"; json.dump(d,open(p,"w"))' "$work/t/index.json" ;;
    missing) rm "$work/t/blobs/sha256/$arm" ;;
    version) printf '{"imageLayoutVersion":"9"}' > "$work/t/oci-layout" ;;
    noindex) rm "$work/t/index.json" ;;
    noblobs) rm -rf "$work/t/blobs" ;;
    # skopeo pushes a manifest as the type it reads: a body that is, or also
    # is, an index would push the images it names, and none was scanned.
    attindex|imgindex) as_index "$work/t" "$1" ;;
    type) python3 -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); d["manifests"][0]["mediaType"]="text/plain"; json.dump(d,open(p,"w"))' "$work/t/index.json" ;;
  esac
  run_scan "$work/t"
}
for t in two badref missing version noindex noblobs type attindex imgindex; do
  rc="$(tamper "$t")"
  if [[ "$rc" == 1 && ! -s "$TRIVY_LOG" ]]; then ok "scan: refuses a layout with: $t"; else bad "scan: accepted or misreported: $t (rc=$rc)"; sed 's/^/     /' "$work/log"; fi
done
rc="$(run_scan "$work/nope")"
if [[ "$rc" == 1 ]]; then ok "scan: a missing layout fails"; else bad "scan: missing layout (rc=$rc)"; fi
for setting in "SEVERITY=HIGH;id" "SEVERITY=" "SEVERITY=high" "FAIL_ON_FINDINGS=no" "IGNORE_UNFIXED=1" "TRIVY_PATH=$work/bin/none" "CACHE_DIR=$work/none"; do
  rc="$(run_scan "$work/multi" "$setting")"
  # An empty SEVERITY is the default, not an error.
  want=2; [[ "$setting" == "SEVERITY=" ]] && want=0
  if [[ "$rc" == "$want" ]] && { [[ "$want" == 0 ]] || [[ ! -s "$TRIVY_LOG" ]]; }; then ok "scan: ${setting%%=*} '${setting#*=}' exits $want"
  else bad "scan: $setting (rc=$rc, want $want)"; sed 's/^/     /' "$work/log"; fi
done

exit "$fail"
