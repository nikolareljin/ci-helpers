#!/usr/bin/env bash
# SCRIPT: wp_org_deploy_release_asset_verdicts.sh
# DESCRIPTION: Runs the steps wp-org-deploy.yml uses when `release_tag` is
#              set, where the zip is the GitHub Release asset and nothing is
#              built: the fetch job's "Fetch the zip and its manifest from
#              the release" and "Verify the payload", then the check job's
#              "Check the package and the version", against a stand-in gh
#              that serves one repository's release assets, with the
#              vendored ci_wp_verify_dist.sh and a real gitleaks.
#              The assets are made as wp-release-zip.yml makes them, from
#              tests/fixtures/wp-plugin-dist. That zip is taken and its
#              Version: accepted. A run that can deploy with no
#              `zip_sha256`, an asset replaced together with its digest, a
#              zip that is not the one `zip_sha256` names, a download that
#              is not the file GitHub recorded, an
#              asset with no hash to compare with, a zip whose files are not
#              the manifest's, a missing asset, a zip with a credential, and
#              a release_tag that is not the zip's version or the run's tag
#              are refused.
#              No release of this repository carries these assets and a test
#              must not create one, so this is where the mode is driven.
# USAGE: [GITLEAKS_BIN=/path/to/gitleaks] bash tests/wp_org_deploy_release_asset_verdicts.sh
# NEEDS: gitleaks 8.19 or newer (GITLEAKS_BIN, else on PATH), rsync, zip,
#        unzip, jq, git, python3 with PyYAML.
# ----------------------------------------------------
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
sh="$root/vendor/script-helpers/scripts"
slug="wp-plugin-dist"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail=0
bad() { echo "FAIL $*"; fail=1; }

gl="${GITLEAKS_BIN:-$(command -v gitleaks || true)}"
[[ -n "$gl" && -x "$gl" ]] || { echo "FAIL no gitleaks: set GITLEAKS_BIN or put one on PATH" >&2; exit 1; }
for tool in rsync zip unzip jq git python3; do
  command -v "$tool" >/dev/null || { echo "FAIL $tool is not installed" >&2; exit 1; }
done

# ------------------------------------------------------------------ wiring
# Also writes each step's run script and env keys to $work/steps.
mkdir "$work/steps"
python3 - "$root" "$work/steps" <<'PY' || { echo "FAIL wp-org-deploy.yml is not wired as this test expects" >&2; exit 1; }
import sys, yaml
root, out = sys.argv[1:]
d = yaml.safe_load(open(f"{root}/.github/workflows/wp-org-deploy.yml"))
call = d[True]["workflow_call"]
ins = call["inputs"]
jobs = d["jobs"]
build, fetch, check, deploy = (jobs[k] for k in ("build", "fetch", "check", "deploy"))
errs = []

def step(job, name):
    return next(s for s in job["steps"] if s.get("name") == name)

def save(key, s):
    if "${{" in s["run"]:
        errs.append(f"{s['name']}: an expression is spliced into the run script")
    open(f"{out}/{key}.sh", "w").write(s["run"])
    open(f"{out}/{key}.env", "w").write("\n".join(s.get("env") or {}) + "\n")

assets = step(fetch, "Fetch the zip and its manifest from the release")
verify = step(fetch, "Verify the payload")
package = step(check, "Check the package and the version")
save("assets", assets); save("verify", verify); save("package", package)

for name in ("release_tag", "zip_sha256"):
    if ins.get(name) != {"type": "string", "default": ""}:
        errs.append(f"{name} must be a string defaulting to empty (empty release_tag: the workflow builds)")

# One of build and fetch runs, never both.
if build.get("if") != "${{ inputs.release_tag == '' }}" or fetch.get("if") != "${{ inputs.release_tag != '' }}":
    errs.append("build must run only without release_tag and fetch only with it")
if fetch.get("permissions") != {"contents": "read"}:
    errs.append("the fetch job must hold contents: read and nothing else")
if "uses" in fetch or "environment" in fetch:
    errs.append("the fetch job is steps of this workflow, with no environment")
names = [s.get("name") for s in fetch["steps"]]
order = ["Isolate ci-helpers scripts", "Fetch the zip and its manifest from the release",
         "Install gitleaks for the payload check", "Verify the payload", "Check publication files",
         "Upload the package", "Release ci-helpers library copy"]
if [n for n in names if n in order] != order:
    errs.append(f"fetch steps out of order: {names}")
for s in fetch["steps"]:
    text = str(s)
    if "secrets." in text:
        errs.append(f"fetch step {s.get('name')} names a secret")
    if ("github.token" in text or "GH_TOKEN" in text) and s is not assets:
        errs.append(f"fetch step {s.get('name')} holds a token")
    run = s.get("run", "")
    if any(w in run for w in ("gh release upload", "gh release create", "gh release edit", "gh release delete", "svn ")):
        errs.append(f"fetch step {s.get('name')} writes to a release or calls svn")
    if str(s.get("uses", "")).startswith("actions/checkout@") and (s.get("with") or {}).get("persist-credentials") is not False:
        errs.append("a checkout in the fetch job keeps its credentials")
env = assets["env"]
if assets.get("id") != "assets" or env.get("GH_TOKEN") != "${{ github.token }}":
    errs.append("the fetch step must be id assets and read with the job token")
if env.get("RELEASE_TAG") != "${{ inputs.release_tag }}" or env.get("EXPECT_SHA256") != "${{ inputs.zip_sha256 }}" \
        or env.get("SLUG") != "${{ inputs.slug }}" or env.get("DRY_RUN") != "${{ inputs.dry_run }}":
    errs.append("the fetch step must take slug, release_tag, zip_sha256 and dry_run as environment")
if verify.get("if") != "${{ inputs.verify_dist }}" or verify["env"].get("PACKAGE_ZIP") != "${{ steps.assets.outputs.zip }}":
    errs.append("the verify step must check the fetched zip, when verify_dist is on")
if verify.get("working-directory") != "${{ inputs.working_directory }}":
    errs.append("the verify step must run from working_directory (.wp-guards.yml is read there)")
for name in ins:
    if name.startswith("dist_") and not any(f"inputs.{name} " in str(v) for v in verify["env"].values()):
        errs.append(f"input {name} does not reach the fetch job's verify step")
pub = step(fetch, "Check publication files")
up = step(fetch, "Upload the package")
if pub["with"].get("mode") != "artifact" or pub["with"].get("paths") != "${{ steps.assets.outputs.zip }}":
    errs.append("the publication check must run in artifact mode on the fetched zip")
if up.get("if") != "${{ (success()) && steps.ci_publication_check_1.outcome == 'success' }}" \
        or up["with"].get("path") != "${{ steps.ci_publication_check_1.outputs.paths }}" \
        or up["with"].get("name") != "${{ inputs.artifact_name }}":
    errs.append("the upload must send the checked copy under artifact_name, only after every step passed")
if fetch.get("outputs") != {"sha256": "${{ steps.assets.outputs.sha256 }}"}:
    errs.append("the fetch job must report the sha256 of the zip it took")

# check and deploy take the artifact of whichever job ran.
penv = package["env"]
if penv.get("RELEASE_TAG") != "${{ inputs.release_tag }}" or penv.get("FETCHED_SHA256") != "${{ needs.fetch.outputs.sha256 }}":
    errs.append("the version step must know release_tag and the sha256 the fetch job reported")
if "needs.fetch.result == 'success'" not in check.get("if", "") or "fetch" not in check.get("needs", []):
    errs.append("check must run after a fetch as after a build")
if "needs.check.outputs.mode == 'deploy'" not in deploy.get("if", "") or "github.ref_type == 'tag'" not in deploy.get("if", ""):
    errs.append("deploy must still run only for mode deploy, on a tag")
if not deploy.get("if", "").endswith("&& !inputs.dry_run && (inputs.release_tag == '' || inputs.zip_sha256 != '') }}"):
    errs.append("deploy must not run for a release zip without zip_sha256")
if step(deploy, "Deploy to WordPress.org")["env"].get("ZIP_SHA256") != "${{ needs.check.outputs.sha256 }}":
    errs.append("the deploy step must be given the sha256 the check job recorded")

for e in errs:
    print(f"FAIL {e}")
sys.exit(1 if errs else 0)
PY
echo "ok   wiring: fetch in place of build, read-only, token in one step, check and deploy unchanged"

# ---------------------------------------------------------------- stand-in
# gh for one repository, o/r. $GH_STATE/<tag>/ holds the assets of that
# release. Like gh: a release that does not exist is "release not found";
# `release view --json assets` reports each asset's name and the digest
# GitHub recorded at upload; `release download` writes the assets the
# patterns match and fails when none does. GH_DIGEST=none drops the digest;
# GH_SERVES=<file> is what a download of the zip writes instead.
mkdir "$work/bin"
cat > "$work/bin/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
echo "$*" >> "$GH_LOG"
[[ -n "${GH_TOKEN:-}" ]] || { echo "gh: To use GitHub CLI in a GitHub Actions workflow, set the GH_TOKEN environment variable." >&2; exit 4; }
key() { printf '%s' "$1" | tr '/' '_'; }
sum() { if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
case "$1 $2" in
  "release view")
    tag="$3"; shift 3; fields=""; expr="."
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --repo) [[ "$2" == o/r ]] || { echo "gh: wrong repository $2" >&2; exit 1; }; shift 2 ;;
        --json) fields="$2"; shift 2 ;;
        --jq) expr="$2"; shift 2 ;;
        *) echo "gh stand-in: unknown option $1" >&2; exit 1 ;;
      esac
    done
    dir="$GH_STATE/$(key "$tag")"
    [[ -d "$dir" ]] || { echo "release not found" >&2; exit 1; }
    [[ "$fields" == assets ]] || { echo "gh stand-in: --json $fields" >&2; exit 1; }
    ( cd "$dir" && for a in *; do [[ -f "$a" ]] || continue
        if [[ "${GH_DIGEST:-}" == none ]]; then jq -n --arg n "$a" '{name: $n, digest: null}'
        else jq -n --arg n "$a" --arg d "sha256:$(sum "$a")" '{name: $n, digest: $d}'; fi
      done ) | jq -s '{assets: .}' | jq -r "$expr"
    ;;
  "release download")
    tag="$3"; shift 3; out=""; patterns=()
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --repo) [[ "$2" == o/r ]] || { echo "gh: wrong repository $2" >&2; exit 1; }; shift 2 ;;
        --dir) out="$2"; shift 2 ;;
        --pattern) patterns+=("$2"); shift 2 ;;
        *) echo "gh stand-in: unknown option $1" >&2; exit 1 ;;
      esac
    done
    dir="$GH_STATE/$(key "$tag")"
    [[ -d "$dir" ]] || { echo "release not found" >&2; exit 1; }
    n=0
    for a in "$dir"/*; do
      [[ -f "$a" ]] || continue
      name="$(basename "$a")"
      for p in "${patterns[@]}"; do
        # shellcheck disable=SC2053
        [[ "$name" == $p ]] || continue
        if [[ -n "${GH_SERVES:-}" && "$name" == *.zip ]]; then cp "$GH_SERVES" "$out/$name"; else cp "$a" "$out/$name"; fi
        n=$((n + 1))
      done
    done
    [[ "$n" -gt 0 ]] || { echo "no assets match the file pattern" >&2; exit 1; }
    ;;
  *) echo "gh stand-in: unexpected call: $*" >&2; exit 1 ;;
esac
GH
chmod +x "$work/bin/gh"

# show <log>: indented, with "::" broken so that a failing test in a workflow
# run does not replay the annotations as its own.
show() { sed -e 's/^/    /' -e 's/::/: :/g' "$work/$1.log"; }
out() { awk -F= -v k="$2" '$1 == k { sub(/^[^=]*=/, ""); v = $0 } END { print v }' "$work/$1.out" 2>/dev/null; }
sha256() { if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
calls() { wc -l < "$work/$1.gh.log" | tr -d ' '; }

# The package as wp-build.yml builds it, and the two release assets as
# wp-release-zip.yml names them: the zip, and the manifest the payload check
# writes.
src="$work/src"
cp -R "$root/tests/fixtures/$slug" "$src"
( cd "$src" && bash "$sh/ci_wp_build.sh" --workdir . --out-dir build --slug "$slug" \
    --composer-command "" --asset-command "" --zip true ) >"$work/build.log" 2>&1 \
  || { show build; echo "FAIL could not build $slug" >&2; exit 1; }
( cd "$src" && GITLEAKS_BIN="$gl" bash "$sh/ci_wp_verify_dist.sh" --zip "build/$slug-1.2.0.zip" --dir "build/$slug" \
    --manifest "build/$slug-1.2.0.manifest.txt" ) >"$work/manifest.log" 2>&1 \
  || { show manifest; echo "FAIL the clean package did not pass the payload check" >&2; exit 1; }
good_zip="$src/build/$slug-1.2.0.zip"
good_manifest="$src/build/$slug-1.2.0.manifest.txt"
good_sum="$(sha256 "$good_zip")"

# Every function below works on the case named in $c, set by assignment
# before the call.
#
# release: a repository whose release $at (1.2.0 unless set) holds the two
# assets, in $assets.
at="1.2.0"
release() {
  assets="$work/$c.gh/$at"
  mkdir -p "$assets" "$work/$c.tmp" "$work/$c.plugin"
  cp "$good_zip" "$assets/$slug.zip"
  cp "$good_manifest" "$assets/$slug-manifest.txt"
  : > "$work/$c.log"; : > "$work/$c.gh.log"; : > "$work/$c.out"
}

# run_step <step> NAME=value...: one step, every env key of it set (empty
# unless given), the stand-in gh first on PATH, from an empty plugin
# directory. Outputs appended to $work/<case>.out, log to $work/<case>.log,
# exit code in $rc.
run_step() {
  local s="$1" name; shift
  local -a envs=()
  while IFS= read -r name; do [[ -z "$name" ]] || envs+=("$name="); done < "$work/steps/$s.env"
  rc=0
  ( cd "$work/$c.plugin" && env "${envs[@]}" "PATH=$work/bin:$PATH" "RUNNER_TEMP=$work/$c.tmp" \
      "GITHUB_OUTPUT=$work/$c.out" GITHUB_REPOSITORY=o/r GITHUB_REF_TYPE=branch GITHUB_REF_NAME=main \
      "GH_LOG=$work/$c.gh.log" "GH_STATE=$work/$c.gh" CI=true GITHUB_ACTIONS=true \
      "$@" bash "$work/steps/$s.sh" ) >>"$work/$c.log" 2>&1 || rc=$?
}

# fetch [NAME=value...]: the fetch step for release 1.2.0 of the slug.
fetch() { : > "$work/$c.out"; run_step assets GH_TOKEN=t "SLUG=$slug" RELEASE_TAG=1.2.0 "$@"; }

# refused <text>: the step failed with that message and reported no zip.
refused() {
  if [[ "$rc" == 0 || -n "$(out "$c" zip)" || -n "$(out "$c" sha256)" ]]; then
    bad "$c: exit $rc, zip '$(out "$c" zip)'; expected the fetch step to refuse"; show "$c"
  elif ! grep -qF -- "$1" "$work/$c.log"; then
    bad "$c: the log does not say: $1"; show "$c"
  else
    echo "ok   $c: refused"
  fi
}

# ------------------------------------------------------- the zip is taken
c="taken"; release
fetch "EXPECT_SHA256=$good_sum"
if [[ "$rc" != 0 || "$(out taken sha256)" != "$good_sum" || "$(out taken zip)" != "$work/taken.tmp/wp-org-release-asset/$slug.zip" ]]; then
  bad "taken: exit $rc, sha256 '$(out taken sha256)', zip '$(out taken zip)'"; show taken
elif ! cmp -s "$(out taken zip)" "$good_zip"; then
  bad "taken: the fetched zip is not the release asset"
else
  echo "ok   taken: $slug.zip of release 1.2.0, the recorded digest and zip_sha256 both match"
fi
if ! grep -qxF -- "release download 1.2.0 --repo o/r --dir $work/taken.tmp/wp-org-release-asset --pattern $slug.zip --pattern $slug-manifest.txt" "$work/taken.gh.log" \
     || grep -qv '^release view \|^release download ' "$work/taken.gh.log"; then
  bad "taken: gh was not called for one listing and one download of the two assets"; sed 's/^/    /' "$work/taken.gh.log"
fi

# The payload check on that zip, then the check job on the artifact it is
# uploaded as.
run_step verify "PACKAGE_ZIP=$(out taken zip)" "SLUG=$slug" "GITLEAKS_BIN=$gl" "HELPER=$sh/ci_wp_verify_dist.sh" \
  MIN_POT_STRINGS=2 REQUIRED_FILES=includes/thing.php
if [[ "$rc" != 0 ]] || awk '$1 ~ /^dist\./ && $3 == "fail" { found = 1 } END { exit !found }' "$work/taken.log"; then
  bad "taken: the payload check did not pass the release zip (exit $rc)"; show taken
else
  echo "ok   taken: the payload check passes the release zip"
fi
mkdir "$work/taken.art"; cp "$(out taken zip)" "$work/taken.art/"
package() { : > "$work/$c.out"; run_step package "SLUG=$slug" "PACKAGE_DIR=$work/taken.art" "$@"; }
for tag in 1.2.0 v1.2.0; do
  package "RELEASE_TAG=$tag" "FETCHED_SHA256=$good_sum"
  if [[ "$rc" != 0 || "$(out taken version)" != 1.2.0 || "$(out taken package)" != "$slug.zip" || "$(out taken sha256)" != "$good_sum" ]]; then
    bad "taken: release_tag $tag: exit $rc, version '$(out taken version)', package '$(out taken package)'"; show taken
  fi
done
package RELEASE_TAG=1.2.0 "FETCHED_SHA256=$good_sum" GITHUB_REF_TYPE=tag GITHUB_REF_NAME=1.2.0
[[ "$rc" == 0 && "$(out taken package)" == "$slug.zip" ]] || { bad "taken: on tag 1.2.0 with release_tag 1.2.0: exit $rc"; show taken; }
echo "ok   taken: the check job reads Version 1.2.0 from $slug.zip, for release_tag 1.2.0 and v1.2.0"

# packaged <text>: the version step failed with that message and reported
# no version.
packaged() {
  if [[ "$rc" == 0 || -n "$(out taken version)" ]] || ! grep -qF -- "$1" "$work/taken.log"; then
    bad "check job: exit $rc, version '$(out taken version)'; expected: $1"; show taken
  else
    echo "ok   check job: refused: $1"
  fi
}
package RELEASE_TAG=1.3.0 "FETCHED_SHA256=$good_sum"
packaged "release_tag does not name Version: 1.2.0"
package RELEASE_TAG=1.2.0 "FETCHED_SHA256=$good_sum" GITHUB_REF_TYPE=tag GITHUB_REF_NAME=1.2.1
packaged "the tag is 1.2.1"
package RELEASE_TAG=v1.2.0 "FETCHED_SHA256=$good_sum" GITHUB_REF_TYPE=tag GITHUB_REF_NAME=1.2.0
packaged "release_tag is not the tag this run is on"
package RELEASE_TAG=1.2.0 "FETCHED_SHA256=${good_sum/[0-9a-f]/g}"
packaged "the zip in the artifact is not the file the fetch job took from the release"
package RELEASE_TAG=1.2.0 FETCHED_SHA256=
packaged "the zip in the artifact is not the file the fetch job took from the release"
# A build's zip beside the release's: which one deploys is not guessed.
cp "$good_zip" "$work/taken.art/"
package RELEASE_TAG=1.2.0 "FETCHED_SHA256=$good_sum"
packaged "expected one"

# -------------------------------------------------------------- the hashes
# zip_sha256 names another file than the one on the release.
c="other-hash"; release
fetch "EXPECT_SHA256=${good_sum/[0-9a-f]/g}"
refused "zip_sha256 is not a sha256"
fetch "EXPECT_SHA256=$(printf 'another zip' | sha256sum | cut -d' ' -f1)"
refused "$slug.zip on release 1.2.0 is not the zip zip_sha256 names; nothing is deployed"

# The download is not the file GitHub recorded, with and without zip_sha256.
c="other-bytes"; release
cp "$good_zip" "$work/other-bytes.served"; echo tail >> "$work/other-bytes.served"
fetch "GH_SERVES=$work/other-bytes.served"
refused "the downloaded $slug.zip is not the file GitHub recorded for the release; nothing is deployed"
fetch "GH_SERVES=$work/other-bytes.served" "EXPECT_SHA256=$(sha256 "$work/other-bytes.served")"
refused "the downloaded $slug.zip is not the file GitHub recorded for the release; nothing is deployed"

# No digest from GitHub: zip_sha256 is then the hash, and one is needed.
c="no-digest"; release
fetch GH_DIGEST=none
refused "GitHub reports no digest for $slug.zip and zip_sha256 is empty"
fetch GH_DIGEST=none "EXPECT_SHA256=$(printf 'another zip' | sha256sum | cut -d' ' -f1)"
refused "is not the zip zip_sha256 names"
fetch GH_DIGEST=none "EXPECT_SHA256=$good_sum"
if [[ "$rc" != 0 || "$(out no-digest sha256)" != "$good_sum" ]]; then bad "no-digest: zip_sha256 alone was not enough (exit $rc)"; show no-digest
else echo "ok   no-digest: with no digest from GitHub, a matching zip_sha256 is taken"; fi

# The digest alone, with no zip_sha256: taken only by a run that cannot
# deploy (a branch, or dry_run). On a tag with dry_run off it is refused
# before gh is called, whatever the digest says.
c="digest-only"; release
fetch
if [[ "$rc" != 0 || "$(out digest-only sha256)" != "$good_sum" ]]; then bad "digest-only: on a branch the recorded digest alone was not enough (exit $rc)"; show digest-only; fi
fetch GITHUB_REF_TYPE=tag GITHUB_REF_NAME=1.2.0 DRY_RUN=true
if [[ "$rc" != 0 || "$(out digest-only sha256)" != "$good_sum" ]]; then bad "digest-only: in a dry run on a tag the recorded digest alone was not enough (exit $rc)"; show digest-only
else echo "ok   digest-only: a run that cannot deploy takes the zip on the recorded digest"; fi
c="must-hash"; release
fetch GITHUB_REF_TYPE=tag GITHUB_REF_NAME=1.2.0 DRY_RUN=false
refused "zip_sha256 is empty. A run that can deploy a release zip needs the sha256 it must have"
if [[ "$(calls must-hash)" != 0 ]]; then bad "must-hash: gh was called before the missing zip_sha256 was refused"; fi
fetch GITHUB_REF_TYPE=tag GITHUB_REF_NAME=1.2.0 DRY_RUN=false "EXPECT_SHA256=$good_sum"
if [[ "$rc" != 0 || "$(out must-hash sha256)" != "$good_sum" ]]; then bad "must-hash: a deploying run with the right zip_sha256 was refused (exit $rc)"; show must-hash; fi

# The asset replaced by someone who can write to the release: another zip,
# its manifest, and the digest GitHub now reports for it all agree. Only
# zip_sha256, which the uploader cannot change, tells the two apart.
c="replaced"; release
mkdir -p "$work/replaced.z"
( cd "$work/replaced.z" && unzip -q "$good_zip" && echo '<?php // not the release' > "$slug/includes/added.php" && zip -qr "$assets/new.zip" "$slug" )
mv "$assets/new.zip" "$assets/$slug.zip"
unzip -Z1 "$assets/$slug.zip" | grep -v '/$' | sed "s|^$slug/||" | LC_ALL=C sort > "$assets/$slug-manifest.txt"
fetch
[[ "$rc" == 0 ]] || { bad "replaced: the replaced asset does not agree with its own digest and manifest, so this case shows nothing (exit $rc)"; show replaced; }
fetch GITHUB_REF_TYPE=tag GITHUB_REF_NAME=1.2.0 DRY_RUN=false "EXPECT_SHA256=$good_sum"
refused "$slug.zip on release 1.2.0 is not the zip zip_sha256 names; nothing is deployed"
fetch GITHUB_REF_TYPE=tag GITHUB_REF_NAME=1.2.0 DRY_RUN=false
refused "zip_sha256 is empty"

# ------------------------------------------------------------ the manifest
c="manifest"; release
echo "includes/extra.php" >> "$assets/$slug-manifest.txt"
fetch
refused "$slug.zip does not hold the files $slug-manifest.txt lists; nothing is deployed"

# A zip with a file the manifest does not list, and one with an entry
# outside <slug>/. Their digests are theirs: GitHub recorded what was sent.
c="added-file"; release
mkdir -p "$work/added-file.z/$slug"; ( cd "$work/added-file.z" && unzip -q "$good_zip" && echo '<?php' > "$slug/late.php" && zip -qr "$assets/new.zip" "$slug" )
mv "$assets/new.zip" "$assets/$slug.zip"
fetch
refused "$slug.zip does not hold the files $slug-manifest.txt lists; nothing is deployed"

c="outside"; release
mkdir -p "$work/outside.z"; ( cd "$work/outside.z" && unzip -q "$good_zip" && echo x > stray.txt && zip -qr "$assets/new.zip" "$slug" stray.txt )
mv "$assets/new.zip" "$assets/$slug.zip"
fetch
refused "$slug.zip holds an entry outside $slug/"

# ------------------------------------------------------------- the release
c="no-manifest"; release
rm "$assets/$slug-manifest.txt"
fetch
refused "release 1.2.0 does not hold $slug.zip and $slug-manifest.txt; run wp-release-zip.yml for it first"

c="no-zip"; release
rm "$assets/$slug.zip"
fetch
refused "release 1.2.0 does not hold $slug.zip and $slug-manifest.txt"

c="no-release"; at="9.9.9"; release; at="1.2.0"
fetch
refused "could not read release 1.2.0"
if grep -q '^release download' "$work/no-release.gh.log"; then bad "no-release: a download was attempted"; fi

# Inputs gh, a URL or the log would misread stop before gh is called.
c="inputs"; release
for t in "-1.2.0" "1.2 .0" "1..2" "a//b" $'1.2.0\n::error::x' '$(id)' ""; do
  fetch "RELEASE_TAG=$t"
  if [[ "$rc" == 0 || "$(calls inputs)" != 0 ]]; then bad "inputs: '$t' was taken as a release tag (exit $rc)"; fi
done
for s in "Wp-Plugin" "wp_plugin" "../x" "-x" "a b" ""; do
  fetch "SLUG=$s"
  if [[ "$rc" == 0 || "$(calls inputs)" != 0 ]]; then bad "inputs: '$s' was taken as a slug (exit $rc)"; fi
done
if grep -q '^::error::x' "$work/inputs.log"; then bad "inputs: a tag with a newline wrote its own annotation"; fi
echo "ok   inputs: a release_tag or slug that is not a name is refused before gh is called"

c="no-token"; release
fetch GH_TOKEN=
[[ "$rc" != 0 && -z "$(out no-token zip)" ]] || bad "no-token: the fetch step passed without a token"

# ------------------------------------------------- the payload check again
# A zip with a credential that reached the release (a rule lowered when it
# was attached): the hashes and the manifest agree, and the payload check
# refuses it here. A token made here, so that none is committed.
c="secret"; release
token="ghp_$(LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 36 || true)"
mkdir -p "$work/secret.z"
( cd "$work/secret.z" && unzip -q "$good_zip" && printf '<?php\n$wp_plugin_dist_token = "%s";\n' "$token" > "$slug/includes/config.php" \
    && zip -qr "$assets/new.zip" "$slug" )
mv "$assets/new.zip" "$assets/$slug.zip"
unzip -Z1 "$assets/$slug.zip" | grep -v '/$' | sed "s|^$slug/||" | LC_ALL=C sort > "$assets/$slug-manifest.txt"
fetch
if [[ "$rc" != 0 ]]; then bad "secret: the fetch step refused a zip whose hash and manifest agree (exit $rc)"; show secret; fi
run_step verify "PACKAGE_ZIP=$(out secret zip)" "SLUG=$slug" "GITLEAKS_BIN=$gl" "HELPER=$sh/ci_wp_verify_dist.sh"
if [[ "$rc" != 1 ]] || ! awk '$1 == "dist.secrets" && $3 == "fail" { found = 1 } END { exit !found }' "$work/secret.log"; then
  bad "secret: exit $rc; expected the payload check to fail dist.secrets on the release zip"; show secret
elif grep -qF -- "$token" "$work/secret.log"; then
  bad "secret: the log holds the credential"
else
  echo "ok   secret: the payload check runs on the release zip and fails dist.secrets"
fi
# Without gitleaks from the install step nothing is checked, and the step says so.
run_step verify "PACKAGE_ZIP=$(out secret zip)" "SLUG=$slug" GITLEAKS_BIN= "HELPER=$sh/ci_wp_verify_dist.sh"
[[ "$rc" != 0 ]] || bad "secret: the verify step passed with no gitleaks"

[[ "$fail" == 0 ]] || exit 1
echo "ok: wp-org-deploy release asset verdicts: the release zip is taken, a zip that is not it is refused"
