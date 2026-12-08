#!/usr/bin/env bash
# SCRIPT: wp_release_zip_verdicts.sh
# DESCRIPTION: Runs the steps of wp-release-zip.yml in the order and under the
#              conditions the workflow gives them: wp-build.yml's "Verify the
#              payload" and "Hash the package" with the vendored
#              ci_wp_verify_dist.sh and a real gitleaks, then the upload
#              job's "Check the package and the tag", "Look up the release"
#              and "Attach the zip and its manifest" against a stand-in gh
#              that keeps one repository's releases, tags and assets. For the
#              clean package the publication-check action itself runs between
#              them, in both modes, so the steps read what it really hands
#              over; the other cases get copies laid out the same way.
#              tests/fixtures/wp-plugin-dist ends with <slug>.zip and
#              <slug>-manifest.txt on its release, and a second run replaces
#              them. A package with a credential, and one above the size
#              limit, stop at the verify step: gh is never called and the
#              release has no asset. A changed download, a missing release, a
#              tag on another commit and a bad tag name stop before the
#              upload. A dry run uploads nothing.
#              The upload job cannot run in a self-test without writing to a
#              release, so this is where it is driven.
# USAGE: [GITLEAKS_BIN=/path/to/gitleaks] bash tests/wp_release_zip_verdicts.sh
# NEEDS: gitleaks 8.19 or newer (GITLEAKS_BIN, else on PATH), rsync, zip,
#        unzip, jq, git, node and npm (the publication-check action installs
#        its dependencies), python3 with PyYAML.
# ----------------------------------------------------
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
sh="$root/vendor/script-helpers/scripts"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail=0
bad() { echo "FAIL $*"; fail=1; }

gl="${GITLEAKS_BIN:-$(command -v gitleaks || true)}"
[[ -n "$gl" && -x "$gl" ]] || { echo "FAIL no gitleaks: set GITLEAKS_BIN or put one on PATH" >&2; exit 1; }
for tool in rsync zip unzip jq git node npm python3; do
  command -v "$tool" >/dev/null || { echo "FAIL $tool is not installed" >&2; exit 1; }
done

# ------------------------------------------------------------------ wiring
# Also writes each step's run script and env keys to $work/steps.
mkdir "$work/steps"
python3 - "$root" "$work/steps" <<'PY' || { echo "FAIL wp-release-zip.yml is not wired as this test expects" >&2; exit 1; }
import sys, yaml
root, out = sys.argv[1:]
wf = f"{root}/.github/workflows"
d = yaml.safe_load(open(f"{wf}/wp-release-zip.yml"))
b = yaml.safe_load(open(f"{wf}/wp-build.yml"))
call = d[True]["workflow_call"]
ins = call["inputs"]
build, upload = d["jobs"]["build"], d["jobs"]["upload"]
bjob = b["jobs"]["build"]
bcall = b[True]["workflow_call"]
errs = []

def step(job, name):
    return next(s for s in job["steps"] if s.get("name") == name)

def save(key, s):
    if "${{" in s["run"]:
        errs.append(f"{s['name']}: an expression is spliced into the run script")
    open(f"{out}/{key}.sh", "w").write(s["run"])
    open(f"{out}/{key}.env", "w").write("\n".join(s.get("env") or {}) + "\n")

# wp-build.yml: the id and the two hashes a later job needs, taken after the
# checks and before the upload.
verify, hashes, up = step(bjob, "Verify the payload"), step(bjob, "Hash the package"), step(bjob, "Upload the package")
save("verify", verify); save("hash", hashes)
names = [s.get("name") for s in bjob["steps"]]
order = ["Verify the payload", "Verify", "Check publication files", "Hash the package", "Upload the package"]
if [n for n in names if n in order] != order:
    errs.append(f"wp-build steps out of order: {[n for n in names if n in order]}")
if hashes.get("id") != "hash" or up.get("id") != "upload":
    errs.append("wp-build: the hash step must be id hash and the upload step id upload")
# No status function in either condition, so success() is implied: a failed
# hash step skips the upload.
want_if = "${{ (inputs.upload_artifact) && steps.ci_publication_check_1.outcome == 'success' }}"
if hashes.get("if") != want_if or up.get("if") != want_if:
    errs.append(f"wp-build: the hash step and the upload must both run only if: {want_if}")
paths = "${{ steps.ci_publication_check_1.outputs.paths }}"
if hashes["env"].get("CHECKED") != paths or up["with"].get("path") != paths:
    errs.append("wp-build: the hash step must read the checked copies the upload sends")
bpub = step(bjob, "Check publication files")
if bpub["with"].get("mode") != "artifact" or "steps.build.outputs.artifact_path }}" not in bpub["with"].get("paths", "") \
        or "steps.dist.outputs.manifest }}" not in bpub["with"].get("paths", ""):
    errs.append("wp-build: the publication check must run in artifact mode on the zip and the manifest")
want = {"artifact_id": "steps.upload.outputs.artifact-id",
        "package_zip_sha256": "steps.hash.outputs.package_zip_sha256",
        "manifest_sha256": "steps.hash.outputs.manifest_sha256"}
for name, src in want.items():
    if bjob["outputs"].get(name) != f"${{{{ {src} }}}}":
        errs.append(f"wp-build: job output {name} must be {src}")
    if bcall["outputs"].get(name, {}).get("value") != f"${{{{ jobs.build.outputs.{name} }}}}":
        errs.append(f"wp-build: no workflow output {name}")
if bcall["inputs"].get("dist_allow_oversize") != {"type": "boolean", "default": False}:
    errs.append("wp-build: dist_allow_oversize must be a boolean defaulting to false")
if verify["env"].get("ALLOW_OVERSIZE") != "${{ inputs.dist_allow_oversize }}":
    errs.append("wp-build: dist_allow_oversize does not reach the verify step")

# build: wp-build.yml, read-only, with the zip, the checks and the upload on.
if d.get("permissions") not in (None, {}):
    errs.append("no workflow-level permissions: each job states its own")
if build.get("permissions") != {"contents": "read"} or build.get("uses") != "./.github/workflows/wp-build.yml":
    errs.append("the build job must be wp-build.yml with contents: read and nothing else")
w = build["with"]
for name in ("zip", "verify_dist", "upload_artifact"):
    if w.get(name) is not True:
        errs.append(f"the build job must pass {name}: true")
own = {"tag", "dry_run", "concurrency_key"}
renamed = {"level", "rule_levels", "max_size_kb", "warn_size_kb", "allow_oversize", "required_files",
           "extra_forbidden", "allow_entries", "min_pot_strings", "allow_trunk"}
for name in ins:
    if name in own:
        continue
    to = f"dist_{name}" if name in renamed else name
    if w.get(to) != f"${{{{ inputs.{name} }}}}":
        errs.append(f"input {name} does not reach wp-build.yml as {to}")
    if to not in bcall["inputs"]:
        errs.append(f"wp-build.yml has no input {to}")
if ins["tag"] != {"type": "string", "required": True}:
    errs.append("tag must be a required string")
if ins["dry_run"] != {"type": "boolean", "default": False}:
    errs.append("dry_run must be a boolean defaulting to false")
if ins["allow_oversize"] != {"type": "boolean", "default": False}:
    errs.append("allow_oversize must be a boolean defaulting to false")

# upload: the only writer. It needs build with no condition of its own, so a
# failed or skipped build skips it.
if upload.get("permissions") != {"contents": "write"}:
    errs.append("the upload job must hold contents: write and nothing else")
if upload.get("needs") != "build" or "if" in upload:
    errs.append("the upload job must need build and have no if (always() would run it after a failed check)")
names = [s.get("name") for s in upload["steps"]]
order = ["Guard outbound Git writes", "Download the package", "Check the package and the tag",
         "Look up the release", "Check publication files", "Attach the zip and its manifest", "Report the dry run"]
if [n for n in names if n in order] != order:
    errs.append(f"upload steps out of order: {names}")
check, rel, attach = (step(upload, n) for n in order[2:4] + order[5:6])
save("check", check); save("release", rel); save("attach", attach)
dl = step(upload, "Download the package")
if dl["with"].get("artifact-ids") != "${{ needs.build.outputs.artifact_id }}" or "name" in dl["with"]:
    errs.append("the package must be downloaded by the artifact id of this run's build")
for key, src in (("PACKAGE_ZIP", "package_zip"), ("MANIFEST", "manifest"), ("VERSION", "version"),
                 ("ZIP_SHA256", "package_zip_sha256"), ("MANIFEST_SHA256", "manifest_sha256")):
    if check["env"].get(key) != f"${{{{ needs.build.outputs.{src} }}}}":
        errs.append(f"the check step must read {key} from the build job's {src}")
for s in upload["steps"]:
    text = str(s)
    has_token = "github.token" in text or "GH_TOKEN" in text
    if has_token and s is not rel and s is not attach:
        errs.append(f"upload step {s.get('name')} holds a token")
    if "secrets." in text:
        errs.append(f"upload step {s.get('name')} names a secret")
    if "gh release upload" in s.get("run", "") and s is not attach:
        errs.append(f"upload step {s.get('name')} uploads to a release")
    if str(s.get("uses", "")).startswith("actions/checkout@"):
        wth = s.get("with") or {}
        if wth.get("repository") != "${{ job.workflow_repository }}" or wth.get("persist-credentials") is not False:
            errs.append(f"upload step {s.get('name')} checks out something other than this library, or keeps credentials")
for s in (rel, attach):
    if s["env"].get("GH_TOKEN") != "${{ github.token }}":
        errs.append(f"{s['name']}: GH_TOKEN must be the job token")
for s in upload["steps"]:
    run = s.get("run", "")
    if any(f"gh release {verb}" in run for verb in ("create", "edit", "delete")) or "gh api -X" in run or "--method" in run:
        errs.append(f"upload step {s.get('name')} creates, edits or deletes: only the upload writes")
want_if = "${{ (success()) && !inputs.dry_run && steps.ci_publication_check_1.outcome == 'success' }}"
if attach.get("if") != want_if or attach.get("id") != "attach":
    errs.append(f"the attach step must be id attach and run only if: {want_if}")
if attach["env"].get("FILES") != "${{ steps.ci_publication_check_1.outputs.paths }}":
    errs.append("the attach step must take the paths the publication check handed over")
pub = step(upload, "Check publication files")
if pub.get("id") != "ci_publication_check_1" or pub["with"].get("mode") != "release" or "steps.check.outputs.zip }}" not in pub["with"].get("paths", "") \
        or "steps.check.outputs.manifest }}" not in pub["with"].get("paths", ""):
    errs.append("the publication check must run in release mode on the two staged files")
conc = d.get("concurrency") or {}
if conc.get("cancel-in-progress") is not False or "inputs.tag" not in conc.get("group", ""):
    errs.append("runs for one tag must queue, not cancel: an upload cut short leaves one asset of two")
outs = {"version": "build", "artifact_id": "build", "zip_name": "upload", "manifest_name": "upload",
        "zip_sha256": "upload", "uploaded": "upload", "release_url": "upload"}
for name, job in outs.items():
    if call["outputs"].get(name, {}).get("value") != f"${{{{ jobs.{job}.outputs.{name} }}}}":
        errs.append(f"the workflow has no {name} output from {job}")
if upload["outputs"].get("uploaded") != "${{ steps.attach.outputs.uploaded || 'false' }}":
    errs.append("uploaded must be false when the attach step did not run")
if upload["outputs"].get("release_url") != "${{ steps.release.outputs.url }}":
    errs.append("release_url must be the URL the release step read")

for e in errs:
    print(f"FAIL {e}")
sys.exit(1 if errs else 0)
PY
echo "ok   wiring: read-only build, one writer that needs it, download by id, token in two steps"

# ---------------------------------------------------------------- stand-in
# gh for one repository, o/r. State in $GH_STATE: release.<tag> holds "draft"
# or "published", tag.<tag> the tag's commit, assets.<tag>/ the uploaded
# files. Every call is one line in $GH_LOG. Like gh: a release that does not
# exist is "release not found", a tag that does not exist is HTTP 422, an
# asset name already on the release is refused without --clobber, and --jq
# cannot read a field --json did not ask for.
mkdir "$work/bin"
cat > "$work/bin/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
echo "$*" >> "$GH_LOG"
[[ -n "${GH_TOKEN:-}" ]] || { echo "gh: To use GitHub CLI in a GitHub Actions workflow, set the GH_TOKEN environment variable." >&2; exit 4; }
key() { printf '%s' "$1" | tr '/' '_'; }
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
    [[ -z "${GH_BROKEN:-}" ]] || { echo "HTTP 502: Bad Gateway (https://api.github.com/graphql)" >&2; exit 1; }
    f="$GH_STATE/release.$(key "$tag")"
    [[ -f "$f" ]] || { echo "release not found" >&2; exit 1; }
    for name in url isDraft assets; do
      [[ ",$fields," == *",$name,"* || "$expr" != *".$name"* ]] || { echo "gh: $name not in --json" >&2; exit 1; }
    done
    assets="[]"
    if [[ -d "$GH_STATE/assets.$(key "$tag")" ]]; then
      assets="$(cd "$GH_STATE/assets.$(key "$tag")" && for a in *; do [[ -f "$a" ]] || continue
        jq -n --arg n "$a" --argjson s "$(wc -c < "$a" | tr -d ' ')" '{name: $n, size: $s}'; done | jq -s .)"
    fi
    draft=false; [[ "$(cat "$f")" != draft ]] || draft=true
    jq -n --arg url "https://github.com/o/r/releases/tag/${tag}" --argjson draft "$draft" --argjson assets "$assets" \
      '{url: $url, isDraft: $draft, assets: $assets}' | jq -r "$expr"
    ;;
  "api repos/o/r/commits/tags/"*)
    tag="${2#repos/o/r/commits/tags/}"
    [[ "${3:-} ${4:-}" == "--jq .sha" ]] || { echo "gh stand-in: api called without --jq .sha" >&2; exit 1; }
    f="$GH_STATE/tag.$(key "$tag")"
    if [[ ! -f "$f" ]]; then
      printf '{"message":"No commit found for SHA: tags/%s","status":"422"}' "$tag"
      echo "gh: No commit found for SHA: tags/${tag} (HTTP 422)" >&2
      exit 1
    fi
    cat "$f"
    ;;
  "release upload")
    tag="$3"; shift 3; clobber=false; files=()
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --repo) [[ "$2" == o/r ]] || { echo "gh: wrong repository $2" >&2; exit 1; }; shift 2 ;;
        --clobber) clobber=true; shift ;;
        -*) echo "gh stand-in: unknown option $1" >&2; exit 1 ;;
        *) files+=("$1"); shift ;;
      esac
    done
    [[ -f "$GH_STATE/release.$(key "$tag")" ]] || { echo "release not found" >&2; exit 1; }
    dir="$GH_STATE/assets.$(key "$tag")"; mkdir -p "$dir"
    for f in "${files[@]}"; do
      [[ -f "$f" ]] || { echo "gh: no such file $f" >&2; exit 1; }
      name="$(basename "$f")"
      if [[ -e "$dir/$name" && "$clobber" != true ]]; then
        echo "HTTP 422: Validation Failed: asset under the same name already exists: [$name]" >&2; exit 1
      fi
      [[ -n "${GH_DROPS:-}" && "$name" == "$GH_DROPS" ]] || cp "$f" "$dir/$name"
    done
    ;;
  *) echo "gh stand-in: unexpected call: $*" >&2; exit 1 ;;
esac
GH
chmod +x "$work/bin/gh"

# The publication-check action, from a copy: it installs its dependencies
# into its own directory. It finds script-helpers three levels up.
lib="$work/lib"
mkdir -p "$lib/.github/actions" "$lib/vendor"
cp -R "$root/.github/actions/publication-check" "$lib/.github/actions/"
cp -R "$root/vendor/script-helpers" "$lib/vendor/"

# publication <case> <mode> <paths>: runs the action as the workflow step
# does and prints its `paths` output. Fails when the action refuses.
publication() {
  local c="$1" mode="$2" paths="$3" o="$work/$1.pub.$2.out"
  : > "$o"; : > "$work/$c.pub.state"; mkdir -p "$work/$c.ws"
  ( cd "$work/$c.ws" && env "RUNNER_TEMP=$work/$c.tmp" "GITHUB_WORKSPACE=$work/$c.ws" "GITHUB_OUTPUT=$o" \
      "GITHUB_STATE=$work/$c.pub.state" "GITLEAKS_BIN=$gl" "INPUT_MODE=$mode" "INPUT_PATHS=$paths" \
      INPUT_METADATA= INPUT_BODY_PATH= INPUT_INCLUDE_HIDDEN_FILES=false INPUT_WORKING_DIRECTORY= \
      INPUT_FAIL_ON_UNMATCHED_FILES=true node "$lib/.github/actions/publication-check/index.cjs" ) >>"$work/$c.log" 2>&1 || return 1
  awk '/^paths<</ { on = 1; end = substr($0, 8); next } on && $0 == end { on = 0 } on' "$o"
}

# The same hand-over without the action, in the layout it uses: artifact
# mode is one directory with each file under its name; release mode is one
# "<directory>/*" per file. The clean case checks that this is the layout.
copies_artifact() {
  local d="$work/$1.tmp/checked-artifact/payload" f; shift
  mkdir -p "$d"
  for f in "$@"; do cp "$f" "$d/"; done
  echo "$d"
}
copies_release() {
  local d="$work/$1.tmp/checked-release/payload" f n=0; shift
  for f in "$@"; do
    mkdir -p "$d/00000$n"; cp "$f" "$d/00000$n/"; echo "$d/00000$n/*"; n=$((n + 1))
  done
}

# show <log>: indented, with "::" broken so that a failing test in a workflow
# run does not replay the annotations as its own.
show() { sed -e 's/^/    /' -e 's/::/: :/g' "$work/$1.log"; }
out() { awk -F= -v k="$2" '$1 == k { sub(/^[^=]*=/, ""); v = $0 } END { print v }' "$work/$1.out" 2>/dev/null; }
sha256() { if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }

# The clean package, built as wp-build.yml builds it.
clean="$work/wp-plugin-dist"
cp -R "$root/tests/fixtures/wp-plugin-dist" "$clean"
( cd "$clean" && bash "$sh/ci_wp_build.sh" --workdir . --out-dir build --slug wp-plugin-dist \
    --composer-command "" --asset-command "" --zip true ) >"$work/build.log" 2>&1 \
  || { show build; echo "FAIL could not build wp-plugin-dist" >&2; exit 1; }

sha="1111111111111111111111111111111111111111"
other="2222222222222222222222222222222222222222"

# run_step <step> <case> <dir> NAME=value...: one step, every env key of it
# set (empty unless given), the stand-in gh first on PATH. Output file
# $work/<case>.<step>.out, log appended to $work/<case>.log, exit code in $rc.
run_step() {
  local s="$1" c="$2" dir="$3" name; shift 3
  local -a envs=()
  while IFS= read -r name; do [[ -z "$name" ]] || envs+=("$name="); done < "$work/steps/$s.env"
  : > "$work/$c.$s.out"
  rc=0
  ( cd "$dir" && env "${envs[@]}" "PATH=$work/bin:$PATH" "RUNNER_TEMP=$work/$c.tmp" \
      "GITHUB_OUTPUT=$work/$c.$s.out" GITHUB_REPOSITORY=o/r "GITHUB_SHA=$sha" \
      "GH_LOG=$work/$c.gh.log" "GH_STATE=$work/$c.gh" CI=true GITHUB_ACTIONS=true \
      "$@" bash "$work/steps/$s.sh" ) >>"$work/$c.log" 2>&1 || rc=$?
}

# new_case <case> [release state] [tag commit]: a plugin directory with a
# copy of the clean package, and a repository with release 1.2.0 on $sha
# unless told otherwise ("none" for either). $p is the staged tree.
new_case() {
  local c="$1" state="${2:-published}" commit="${3:-$sha}"
  mkdir -p "$work/$c/build" "$work/$c.gh" "$work/$c.tmp"
  cp -R "$clean/build/wp-plugin-dist" "$clean/build/wp-plugin-dist-1.2.0.zip" "$work/$c/build/"
  : > "$work/$c.log"; : > "$work/$c.gh.log"; : > "$work/$c.out"
  [[ "$state" == none ]] || echo "$state" > "$work/$c.gh/release.1.2.0"
  [[ "$commit" == none ]] || echo "$commit" > "$work/$c.gh/tag.1.2.0"
  p="$work/$c/build/wp-plugin-dist"
}
rezip() { ( cd "$work/$1/build" && rm -f wp-plugin-dist-1.2.0.zip && zip -qry wp-plugin-dist-1.2.0.zip wp-plugin-dist ); }

# The build job: verify, the publication check (the action itself with
# REAL_ACTION=1), then hash. stage is "verify" when the package was refused
# there; a later job never starts.
# build_job <case> [verify env...]
build_job() {
  local c="$1"; shift
  stage=verify
  run_step verify "$c" "$work/$c" "PACKAGE_DIR=$work/$c/build/wp-plugin-dist" \
    "PACKAGE_ZIP=$work/$c/build/wp-plugin-dist-1.2.0.zip" SLUG=wp-plugin-dist \
    "GITLEAKS_BIN=$gl" "HELPER=$sh/ci_wp_verify_dist.sh" "$@"
  [[ "$rc" == 0 ]] || return 0
  local manifest zip="$work/$c/build/wp-plugin-dist-1.2.0.zip" checked
  manifest="$(awk -F= '$1 == "manifest" { print $2 }' "$work/$c.verify.out")"
  stage=publication
  if [[ "${REAL_ACTION:-}" == 1 ]]; then
    checked="$(publication "$c" artifact "$zip"$'\n'"$manifest")" || { rc=1; return 0; }
  else
    checked="$(copies_artifact "$c" "$zip" "$manifest")"
  fi
  echo "$checked" > "$work/$c.checked-artifact"
  stage=hash
  run_step hash "$c" "$work/$c" "PACKAGE_ZIP=$zip" "MANIFEST=$manifest" "CHECKED=$checked"
  [[ "$rc" == 0 ]] || return 0
  cp "$work/$c.hash.out" "$work/$c.out"
  stage=built
}

# What download-artifact leaves for the upload job.
download() {
  local c="$1" in
  in="${work:?}/${c:?}.tmp/wp-release-zip-in"
  rm -rf "$in"; mkdir -p "$in"
  cp "$work/$c/build/wp-plugin-dist-1.2.0.zip" "$work/$c/build/wp-plugin-dist-1.2.0.manifest.txt" "$in/"
}

# The upload job after the download: check, look up, the publication check
# (the action itself with REAL_ACTION=1), attach unless dry. stage names the
# step that stopped the job, or is "attached" or "dry".
# upload_job <case> [NAME=value for every step...]
upload_job() {
  local c="$1"; shift
  local tag=1.2.0 slug=wp-plugin-dist dry=false kv
  for kv in "$@"; do
    case "$kv" in IN_TAG=*) tag="${kv#IN_TAG=}" ;; IN_SLUG=*) slug="${kv#IN_SLUG=}" ;; DRY_RUN=*) dry="${kv#DRY_RUN=}" ;; esac
  done
  stage=check
  run_step check "$c" "$work" "PACKAGE_ZIP=/runner/build/wp-plugin-dist-1.2.0.zip" \
    "MANIFEST=/runner/build/wp-plugin-dist-1.2.0.manifest.txt" VERSION=1.2.0 \
    "ZIP_SHA256=$(out "$c" package_zip_sha256)" "MANIFEST_SHA256=$(out "$c" manifest_sha256)" \
    "IN_SLUG=$slug" "IN_TAG=$tag" "$@"
  [[ "$rc" == 0 ]] || return 0
  cat "$work/$c.check.out" >> "$work/$c.out"
  stage=release
  run_step release "$c" "$work" GH_TOKEN=t "IN_TAG=$tag" "DRY_RUN=$dry" "$@"
  [[ "$rc" == 0 ]] || return 0
  cat "$work/$c.release.out" >> "$work/$c.out"
  local files="${FILES_OVERRIDE:-}"
  stage=publication
  if [[ -n "$files" ]]; then :
  elif [[ "${REAL_ACTION:-}" == 1 ]]; then
    files="$(publication "$c" release "$(out "$c" zip)"$'\n'"$(out "$c" manifest)")" || { rc=1; return 0; }
  else
    files="$(copies_release "$c" "$(out "$c" zip)" "$(out "$c" manifest)")"
  fi
  echo "$files" > "$work/$c.checked-release"
  if [[ "$dry" == true ]]; then stage=dry; return 0; fi
  stage=attach
  run_step attach "$c" "$work" GH_TOKEN=t "IN_TAG=$tag" "FILES=$files" \
    "ZIP_NAME=$(out "$c" zip_name)" "MANIFEST_NAME=$(out "$c" manifest_name)" "ZIP_SHA256=$(out "$c" zip_sha256)" "$@"
  [[ "$rc" == 0 ]] || return 0
  cat "$work/$c.attach.out" >> "$work/$c.out"
  stage=attached
}

assets() { ( cd "$work/$1.gh/assets.${2:-1.2.0}" 2>/dev/null && ls | tr '\n' ' ' ) || true; }
uploads() { grep -c '^release upload ' "$work/$1.gh.log" || true; }
calls() { wc -l < "$work/$1.gh.log" | tr -d ' '; }
both="wp-plugin-dist-manifest.txt wp-plugin-dist.zip "

# stopped <case> <stage> <text>: the job stopped at that step with that
# message, and nothing was uploaded.
stopped() {
  local c="$1" want="$2" text="$3"
  if [[ "$stage" != "$want" || "$rc" == 0 || "$(uploads "$c")" != 0 || -n "$(assets "$c")" ]]; then
    bad "$c: stage $stage exit $rc, $(uploads "$c") uploads, assets '$(assets "$c")'; expected to stop at $want with no upload"; show "$c"
  elif ! grep -qF -- "$text" "$work/$c.log"; then
    bad "$c: the log does not say: $text"; show "$c"
  else
    echo "ok   $c: stopped at $want, nothing uploaded"
  fi
}

# ------------------------------------------------------------ clean package
# With the publication-check action itself between the steps, in both modes.
new_case clean
REAL_ACTION=1 build_job clean MIN_POT_STRINGS=2 REQUIRED_FILES=includes/thing.php
[[ "$stage" == built ]] || { bad "clean: the build job stopped at $stage (exit $rc)"; show clean; }
download clean
REAL_ACTION=1 upload_job clean
# What the action handed over is laid out as the other cases lay it out.
pub="$work/clean.tmp/publication-[A-Za-z0-9]+/payload"
if ! grep -qxE "$pub" "$work/clean.checked-artifact" \
     || [[ "$(tr '\n' ' ' < "$work/clean.checked-release" | sed -E "s|$pub|P|g")" != "P/000000/* P/000001/* " ]]; then
  bad "clean: the publication check handed over '$(tr '\n' ' ' < "$work/clean.checked-artifact")' and '$(tr '\n' ' ' < "$work/clean.checked-release")'"
fi
want_upload="^release upload 1\.2\.0 --repo o/r --clobber $pub/000000/wp-plugin-dist\.zip $pub/000001/wp-plugin-dist-manifest\.txt$"
if [[ "$stage" != attached || "$(assets clean)" != "$both" \
      || "$(uploads clean)" != 1 || "$(out clean uploaded)" != true ]] || ! grep -qE -- "$want_upload" "$work/clean.gh.log"; then
  bad "clean: stage $stage exit $rc, assets '$(assets clean)', uploaded '$(out clean uploaded)'"; show clean; sed 's/^/    /' "$work/clean.gh.log"
else
  echo "ok   clean: wp-plugin-dist.zip and wp-plugin-dist-manifest.txt are on release 1.2.0"
fi
cmp -s "$work/clean.gh/assets.1.2.0/wp-plugin-dist.zip" "$work/clean/build/wp-plugin-dist-1.2.0.zip" \
  || bad "clean: the zip on the release is not the zip that was built"
want_manifest=$'includes/thing.php\nlanguages/wp-plugin-dist.pot\nreadme.txt\nwp-plugin-dist.php'
[[ "$(cat "$work/clean.gh/assets.1.2.0/wp-plugin-dist-manifest.txt" 2>/dev/null)" == "$want_manifest" ]] \
  || bad "clean: the manifest on the release is not the four files that ship"
if [[ "$(out clean zip_name)" != wp-plugin-dist.zip || "$(out clean manifest_name)" != wp-plugin-dist-manifest.txt \
      || "$(out clean zip_sha256)" != "$(sha256 "$work/clean/build/wp-plugin-dist-1.2.0.zip")" \
      || "$(out clean url)" != "https://github.com/o/r/releases/tag/1.2.0" ]]; then
  bad "clean: outputs: zip_name '$(out clean zip_name)', manifest_name '$(out clean manifest_name)', zip_sha256 '$(out clean zip_sha256)', url '$(out clean url)'"
fi
if grep -qv '^release view \|^release upload \|^api repos/o/r/commits/tags/' "$work/clean.gh.log"; then
  bad "clean: gh was called for something other than two reads and the upload"; sed 's/^/    /' "$work/clean.gh.log"
fi

# The release again: the two assets are replaced, not refused as duplicates.
# The stand-in refuses a duplicate name without --clobber, as GitHub does.
download clean
REAL_ACTION=1 upload_job clean
if [[ "$stage" != attached || "$(assets clean)" != "$both" || "$(uploads clean)" != 2 ]]; then
  bad "rerun: stage $stage exit $rc, assets '$(assets clean)', $(uploads clean) uploads"; show clean
else
  echo "ok   rerun: the same release takes the two assets again"
fi

# ------------------------------------------------- refused before any upload
# A token made here, so that no credential-shaped text is committed.
new_case secrets
token="ghp_$(LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 36 || true)"
printf '<?php\n$wp_plugin_dist_token = "%s";\n' "$token" > "$p/includes/config.php"; rezip secrets
build_job secrets
if [[ "$stage" != verify || "$rc" != 1 || "$(calls secrets)" != 0 || -n "$(assets secrets)" ]] \
     || ! awk '$1 == "dist.secrets" && $3 == "fail" { found = 1 } END { exit !found }' "$work/secrets.log"; then
  bad "secrets: stage $stage exit $rc, $(calls secrets) gh calls; expected dist.secrets to fail the build job with gh never called"; show secrets
elif grep -qF -- "$token" "$work/secrets.log"; then
  bad "secrets: the log holds the credential"
else
  echo "ok   secrets: the build job fails dist.secrets, gh is never called, the release has no zip"
fi

# Bytes that do not compress, so the zip is above 1 KB.
new_case size
python3 -c 'import hashlib,sys; b=b"x"; out=b""
for _ in range(128): b=hashlib.sha256(b).digest(); out+=b
sys.stdout.buffer.write(out)' > "$p/includes/blob.bin"; rezip size
build_job size MAX_SIZE_KB=1 WARN_SIZE_KB=1
if [[ "$stage" != verify || "$rc" != 1 || "$(calls size)" != 0 || -n "$(assets size)" ]] || ! grep -qF "above the hard limit of 1 KB" "$work/size.log"; then
  bad "size: stage $stage exit $rc, $(calls size) gh calls; expected the size limit to fail the build job with gh never called"; show size
else
  echo "ok   size: a zip above max_size_kb fails the build job, gh is never called, the release has no zip"
fi
# No level lowers the limit.
build_job size MAX_SIZE_KB=1 WARN_SIZE_KB=1 DIST_LEVEL=off WP_GUARDS_RULE_LEVELS=dist.size=off
[[ "$stage" == verify && "$rc" == 1 ]] || { bad "size: level off lowered the hard limit (stage $stage, exit $rc)"; show size; }

# A limit above 25600 KB needs allow_oversize.
new_case oversize
build_job oversize MAX_SIZE_KB=30000
[[ "$stage" == verify && "$rc" == 2 ]] || { bad "oversize: max_size_kb 30000 without allow_oversize: stage $stage exit $rc, expected the verify step to exit 2"; show oversize; }
build_job oversize MAX_SIZE_KB=30000 ALLOW_OVERSIZE=true
if [[ "$stage" != built ]]; then bad "oversize: allow_oversize did not allow max_size_kb 30000 (stage $stage, exit $rc)"; show oversize
else echo "ok   oversize: max_size_kb above 25600 is refused without allow_oversize, taken with it"; fi

# The hashes are of the checked copies: one that is missing fails the step.
new_case nocopy
build_job nocopy
rm "$work/nocopy.tmp/checked-artifact/payload/wp-plugin-dist-1.2.0.zip"
run_step hash nocopy "$work/nocopy" "PACKAGE_ZIP=$work/nocopy/build/wp-plugin-dist-1.2.0.zip" \
  "MANIFEST=$work/nocopy/build/wp-plugin-dist-1.2.0.manifest.txt" "CHECKED=$work/nocopy.tmp/checked-artifact/payload"
if [[ "$rc" == 0 ]] || grep -q "package_zip_sha256" "$work/nocopy.hash.out"; then
  bad "nocopy: the hash step passed with no checked copy of the zip"; show nocopy
else
  echo "ok   nocopy: no checked copy of the zip, no hash"
fi

# A rule at warn reports and does not stop the upload.
new_case warn
echo x > "$p/debug.log"; rezip warn
build_job warn WP_GUARDS_RULE_LEVELS=dist.strays=warn
if [[ "$stage" == built ]]; then download warn; upload_job warn; fi
if [[ "$stage" != attached ]] || ! grep -qF "::warning file=debug.log,title=dist.strays::stray file" "$work/warn.log"; then
  bad "warn: stage $stage exit $rc; a rule at warn must report and still attach"; show warn
else
  echo "ok   warn: a rule at warn is reported and the zip is attached"
fi

# ------------------------------------------------------------ the download
# built <case> [state] [commit]: the clean package as the build job left it
# in the first case (the same zip, manifest and hashes), downloaded.
built() {
  new_case "$@"
  cp "$work/clean/build/wp-plugin-dist-1.2.0.manifest.txt" "$work/$1/build/"
  cp "$work/clean.hash.out" "$work/$1.out"
  download "$1"
}

built changed
echo tail >> "$work/changed.tmp/wp-release-zip-in/wp-plugin-dist-1.2.0.zip"
upload_job changed; stopped changed check "the downloaded zip is not the file the build job checked"

built changed-manifest
echo extra.php >> "$work/changed-manifest.tmp/wp-release-zip-in/wp-plugin-dist-1.2.0.manifest.txt"
upload_job changed-manifest; stopped changed-manifest check "the downloaded manifest is not the file the build job wrote"

built extra
echo x > "$work/extra.tmp/wp-release-zip-in/other.zip"
upload_job extra; stopped extra check "the artifact does not hold exactly wp-plugin-dist-1.2.0.zip and wp-plugin-dist-1.2.0.manifest.txt"

built linked
mv "$work/linked.tmp/wp-release-zip-in/wp-plugin-dist-1.2.0.zip" "$work/linked.tmp/real.zip"
ln -s "$work/linked.tmp/real.zip" "$work/linked.tmp/wp-release-zip-in/wp-plugin-dist-1.2.0.zip"
upload_job linked; stopped linked check "the artifact's zip or manifest is not a regular file"

# verify_dist did not run: no manifest, no hashes.
built unverified
upload_job unverified MANIFEST= ; stopped unverified check "the build job reported no zip or no manifest"
upload_job unverified ZIP_SHA256= ; stopped unverified check "the build job reported no sha256"
upload_job unverified MANIFEST_SHA256= ; stopped unverified check "the build job reported no sha256"

built slug
upload_job slug IN_SLUG=another-plugin; stopped slug check "the zip is named for another slug than the slug input"
upload_job slug VERSION=1.3.0; stopped slug check "the zip is not named <slug>-<version>.zip"

# Empty slug input: the name comes from the zip.
built noslug
upload_job noslug IN_SLUG=
if [[ "$stage" != attached || "$(assets noslug)" != "$both" ]]; then bad "noslug: stage $stage exit $rc, assets '$(assets noslug)'"; show noslug
else echo "ok   noslug: with no slug input the assets are named from the zip"; fi

# ------------------------------------------------------------------ the tag
built tags
for t in "-1.2.0" "1.2 .0" "1..2" "1.2.0.lock" "a//b" "1.2.0/" $'1.2.0\n::error::x' "1.2.0;id" '$(id)' "1.2.0#a" ""; do
  upload_job tags "IN_TAG=$t"
  if [[ "$stage" != check || "$rc" == 0 || "$(calls tags)" != 0 ]]; then
    bad "tags: '$t' was taken as a tag (stage $stage, exit $rc)"
  fi
done
if grep -q '^::error::x' "$work/tags.log"; then bad "tags: a tag with a newline wrote its own annotation"; fi
echo "ok   tags: names gh, a URL or the log would misread are refused before gh is called"

built slashed none none
echo published > "$work/slashed.gh/release.plugin_v1.2.0+build@1"; echo "$sha" > "$work/slashed.gh/tag.plugin_v1.2.0+build@1"
upload_job slashed "IN_TAG=plugin/v1.2.0+build@1"
if [[ "$stage" != attached || "$(assets slashed "plugin_v1.2.0+build@1")" != "$both" ]]; then
  bad "slashed: a tag with / + @ was not attached to (stage $stage, exit $rc)"; show slashed
else
  echo "ok   slashed: a tag with '/', '+' and '@' is a tag"
fi

# -------------------------------------------------------------- the release
built norelease none none
upload_job norelease; stopped norelease release "there is no release for tag 1.2.0. Create it first"

built othercommit published "$other"
upload_job othercommit; stopped othercommit release "tag 1.2.0 is not the commit this run built ($sha). Run the workflow on the tag."

# A draft release whose tag does not exist yet: attached, with a notice.
built draft draft none
upload_job draft
if [[ "$stage" != attached || "$(assets draft)" != "$both" ]] \
     || ! grep -qF "::notice::tag 1.2.0 does not exist yet (draft release)" "$work/draft.log"; then
  bad "draft: stage $stage exit $rc, assets '$(assets draft)'"; show draft
else
  echo "ok   draft: a draft release with no tag yet takes the two assets"
fi

built notag published none
upload_job notag; stopped notag release "the release for 1.2.0 is published and its tag cannot be read"

# gh failing for another reason is not "no release", in a dry run either.
built broken
upload_job broken GH_BROKEN=1; stopped broken release "could not read the release for tag 1.2.0"
upload_job broken GH_BROKEN=1 DRY_RUN=true
[[ "$stage" == release && "$rc" != 0 ]] || { bad "broken: a dry run passed with gh failing (stage $stage, exit $rc)"; show broken; }

# ----------------------------------------------------------------- dry run
built dry
upload_job dry DRY_RUN=true
if [[ "$stage" != dry || "$rc" != 0 || "$(uploads dry)" != 0 || -n "$(assets dry)" || "$(out dry url)" != "https://github.com/o/r/releases/tag/1.2.0" ]]; then
  bad "dry: stage $stage exit $rc, $(uploads dry) uploads, url '$(out dry url)'"; show dry
else
  echo "ok   dry run: checked, release found, nothing uploaded"
fi
built dry-norelease none none
upload_job dry-norelease DRY_RUN=true
if [[ "$stage" != dry || "$rc" != 0 || -n "$(out dry-norelease url)" ]] || ! grep -qF "::notice::dry run: there is no release for tag 1.2.0" "$work/dry-norelease.log"; then
  bad "dry-norelease: stage $stage exit $rc; a dry run reports a missing release as a notice"; show dry-norelease
fi
built dry-othercommit published "$other"
upload_job dry-othercommit DRY_RUN=true
if [[ "$stage" != dry || "$rc" != 0 ]] || ! grep -qF "::notice::dry run: tag 1.2.0 is not the commit this run built" "$work/dry-othercommit.log"; then
  bad "dry-othercommit: stage $stage exit $rc; a dry run reports the other commit as a notice"; show dry-othercommit
else
  echo "ok   dry run: a missing release and a tag on another commit are notices"
fi

# ------------------------------------------------------------------ attach
# What the publication check hands over must be the two files and no more.
built handover
upload_job handover DRY_RUN=true
staged="$work/handover.tmp/checked-release/payload"
said="the publication check did not hand over exactly wp-plugin-dist.zip and wp-plugin-dist-manifest.txt"
# The downloaded files, under the names with the version.
FILES_OVERRIDE="$work/handover.tmp/wp-release-zip-in/*" upload_job handover
stopped handover attach "$said"
# The zip alone, and the zip twice.
FILES_OVERRIDE="$staged/000000/*" upload_job handover
stopped handover attach "$said"
FILES_OVERRIDE="$staged/000000/*"$'\n'"$staged/000000/*" upload_job handover
stopped handover attach "$said"
# A third file, on its own line and beside the manifest.
mkdir "$work/handover.tmp/third"; echo x > "$work/handover.tmp/third/notes.txt"
FILES_OVERRIDE="$staged/000000/*"$'\n'"$staged/000001/*"$'\n'"$work/handover.tmp/third/*" upload_job handover
stopped handover attach "$said"
echo x > "$staged/000001/notes.txt"
FILES_OVERRIDE="$staged/000000/*"$'\n'"$staged/000001/*" upload_job handover
stopped handover attach "$said"
rm "$staged/000001/notes.txt"
# A directory with nothing in it.
mkdir "$work/handover.tmp/empty"
FILES_OVERRIDE="$staged/000000/*"$'\n'"$work/handover.tmp/empty/*" upload_job handover
stopped handover attach "$said"
# Another file under the zip's name.
mkdir "$work/handover.tmp/swap"; echo not-the-zip > "$work/handover.tmp/swap/wp-plugin-dist.zip"
FILES_OVERRIDE="$work/handover.tmp/swap/*"$'\n'"$staged/000001/*" upload_job handover
stopped handover attach "the zip to attach is not the file the build job checked"
# And the two as handed over are taken.
FILES_OVERRIDE="$staged/000000/*"$'\n'"$staged/000001/*" upload_job handover
[[ "$stage" == attached && "$(assets handover)" == "$both" ]] || { bad "handover: the two checked copies were not attached (stage $stage, exit $rc)"; show handover; }

# An upload that reports success and leaves an asset missing fails the job.
built dropped
upload_job dropped GH_DROPS=wp-plugin-dist.zip
if [[ "$stage" != attach || "$rc" == 0 || "$(out dropped uploaded)" == true ]] \
     || ! grep -qF "wp-plugin-dist.zip is not on the release with the size that was uploaded" "$work/dropped.log"; then
  bad "dropped: stage $stage exit $rc; an asset missing after the upload must fail the job"; show dropped
else
  echo "ok   read back: an asset missing after the upload fails the job"
fi

# The two steps that call gh hold the token: without it the stand-in refuses,
# as gh does on a runner.
built notoken
upload_job notoken GH_TOKEN=
[[ "$stage" == release && "$rc" != 0 ]] || bad "notoken: the release step passed without a token (stage $stage, exit $rc)"

[[ "$fail" == 0 ]] || exit 1
echo "ok: wp-release-zip verdicts: a clean package is attached and replaced, a refused one never reaches gh"
