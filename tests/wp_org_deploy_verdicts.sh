#!/usr/bin/env bash
# SCRIPT: wp_org_deploy_verdicts.sh
# DESCRIPTION: Runs the steps of wp-org-deploy.yml as the workflow does.
#              "Check the package and the version" on the zip the vendored
#              ci_wp_build.sh makes of tests/fixtures/wp-org-deploy: the
#              version, the name and the sha256 are reported, a tag that is
#              the version passes with or without a leading v, and a tag
#              that is another version fails in a step that calls neither
#              curl nor svn.
#              "Probe the WordPress.org SVN repository" with a stand-in
#              curl: 200 on a tag deploys, 404 skips the upload with a
#              notice, dry_run and a branch skip it, any other answer fails.
#              scripts/wp_org_deploy.sh against a local svnserve that takes
#              one user and one password: /trunk, /tags/<version> and
#              /assets in one commit, a removed file removed, a rerun
#              committing nothing, a released tag never replaced, a wrong
#              password and missing secrets refused, and no trace of either
#              value in the log, the outputs, the summary, the files left
#              behind or any svn command line.
#              "Deploy to WordPress.org" as written, through the isolate
#              step's copy of the library and the clean environment, where
#              /usr/bin/svn exists.
#              The deploy job cannot run in a self-test (it needs a tag, a
#              WordPress.org repository and an account), and a job failing
#              on purpose cannot be expressed with `uses:`, so this is where
#              both are driven.
# USAGE: [WP_ORG_DEPLOY_REQUIRE_SVN=1] bash tests/wp_org_deploy_verdicts.sh
# NEEDS: python3 with PyYAML, zip, unzip, rsync. svn, svnadmin and svnserve
#        for the deploy cases, and /usr/bin/svn for the workflow step:
#        without them those cases are skipped, or fail when
#        WP_ORG_DEPLOY_REQUIRE_SVN=1.
# ----------------------------------------------------
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
sh="$root/vendor/script-helpers/scripts"
fixture="$root/tests/fixtures/wp-org-deploy"
slug=ci-helpers-deploy-fixture
work="$(mktemp -d)"
server_pid=""
cleanup() {
  if [[ -n "$server_pid" ]]; then kill "$server_pid" 2>/dev/null || true; fi
  chmod -R u+w "$work" 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT
fail=0
bad() { echo "FAIL $*"; fail=1; }

# The run scripts and the env keys of the steps, once. An expression in a
# run script would run unrendered here.
python3 - "$root" "$work" <<'PY' || { echo "FAIL wp-org-deploy.yml is not wired as this test expects" >&2; exit 1; }
import re, sys, yaml
root, work = sys.argv[1:]
d = yaml.safe_load(open(f"{root}/.github/workflows/wp-org-deploy.yml"))
call = d[True]["workflow_call"]
ins = call["inputs"]
jobs = d["jobs"]
gate, build, fetch, check, deploy = (jobs[k] for k in ("gate", "build", "fetch", "check", "deploy"))
errs = []

def step(job, name):
    return next(s for s in job["steps"] if s.get("name") == name)

package = step(check, "Check the package and the version")
probe = step(check, "Probe the WordPress.org SVN repository")
isolate = step(deploy, "Isolate ci-helpers scripts")
install = step(deploy, "Install Subversion")
svn = step(deploy, "Deploy to WordPress.org")
release = step(deploy, "Release ci-helpers library copy")
for s in (package, probe, isolate, install, svn, release):
    if "${{" in s["run"]:
        errs.append(f"{s['name']}: an expression is spliced into the run script")

if list(jobs) != ["gate", "build", "fetch", "check", "deploy"]:
    errs.append(f"jobs are {list(jobs)}; expected gate, build, fetch, check, deploy")
if d.get("permissions") not in (None, {}):
    errs.append("no workflow-level permissions: each job states its own")
want = {"gate": {"contents": "read"}, "build": {"contents": "read"}, "fetch": {"contents": "read"}, "check": {}, "deploy": {"contents": "read"}}
for name, perms in want.items():
    if jobs[name].get("permissions") != perms:
        errs.append(f"job {name} must hold permissions {perms}, nothing else")

# Inputs and secrets.
if ins["slug"].get("required") is not True:
    errs.append("slug must be required")
for name, default in (("dry_run", False), ("deploy_prerelease", False), ("verify_dist", True), ("release_gate", True)):
    if ins[name] != {"type": "boolean", "default": default}:
        errs.append(f"{name} must be a boolean defaulting to {str(default).lower()}")
for name, default in (("assets_dir", ".wordpress-org"), ("main_file", ""), ("environment", "")):
    if ins[name] != {"type": "string", "default": default}:
        errs.append(f"{name} must be a string defaulting to '{default}'")
if sorted(call["secrets"]) != ["SVN_PASSWORD", "SVN_USERNAME"]:
    errs.append("the secrets are SVN_USERNAME and SVN_PASSWORD, nothing else")
for name, spec in call["secrets"].items():
    if spec.get("required") is not False:
        errs.append(f"{name} must be optional: a run that does not deploy needs none")
text = open(f"{root}/.github/workflows/wp-org-deploy.yml").read()
body = text[text.index("\njobs:"):]
for name in ins:
    if not re.search(rf"inputs\.{name}\b", text[text.index("\nconcurrency:"):]):
        errs.append(f"input {name} is declared and never read")
if "inherit" in body.replace("# ", ""):
    errs.append("a job says inherit: the secrets are passed by name")

# The two called workflows.
if gate.get("uses") != "./.github/workflows/wp-release-gate.yml" or gate.get("if") != "${{ inputs.release_gate }}":
    errs.append("gate must call wp-release-gate.yml, only when release_gate is on")
if gate["with"].get("main_file") != "${{ inputs.main_file || format('{0}.php', inputs.slug) }}":
    errs.append("the gate must read the same main file as the check job")
if build.get("uses") != "./.github/workflows/wp-build.yml" or build.get("if") != "${{ inputs.release_tag == '' }}":
    errs.append("build must call wp-build.yml, only when release_tag is empty")
bw = build["with"]
if bw.get("zip") is not True or bw.get("upload_artifact") is not True or bw.get("verify_dist") != "${{ inputs.verify_dist }}":
    errs.append("build must zip, upload, and verify the payload as verify_dist says")
if bw.get("artifact_name") != "${{ inputs.artifact_name }}" or bw.get("slug") != "${{ inputs.slug }}":
    errs.append("build must be given the slug and the artifact name")
for job in (gate, build):
    if "secrets" in job:
        errs.append("a called workflow is handed secrets")

# check: no checkout, no secret, the version before the probe.
# The artifact comes from build or from fetch (tests/wp_org_deploy_release_asset_verdicts.sh).
want_if = ("${{ !cancelled() && (needs.build.result == 'success' || needs.fetch.result == 'success') && "
           "(needs.gate.result == 'success' || needs.gate.result == 'skipped') }}")
if check.get("if") != want_if or check.get("needs") != ["gate", "build", "fetch"]:
    errs.append(f"check must need gate, build and fetch and run only if: {want_if}")
names = [s.get("name") for s in check["steps"]]
if names != ["Download the package", "Check the package and the version", "Probe the WordPress.org SVN repository"]:
    errs.append(f"check steps are {names}")
for s in check["steps"]:
    if "secrets." in str(s) or "token" in str(s.get("with") or {}):
        errs.append(f"check step {s.get('name')} names a secret or a token")
if re.search(r"\b(curl|svn|wget)\b", re.sub(r"(?m)^\s*#.*$", "", package["run"])):
    errs.append("the version step must make no request: the probe is the next step")
if package.get("id") != "package" or probe.get("id") != "probe":
    errs.append("the two check steps must be id package and id probe")
if probe["env"].get("SVN_URL") != "https://plugins.svn.wordpress.org/${{ inputs.slug }}/":
    errs.append("the probe must ask plugins.svn.wordpress.org for the slug")
if probe["env"].get("VERSION") != "${{ steps.package.outputs.version }}":
    errs.append("the probe must run after, and read, the version step")
for flag in ("--location", " -L", "--user", " -u "):
    if flag in probe["run"]:
        errs.append(f"the probe's curl must not pass {flag.strip()}")

# deploy: the only job with the credentials, on a tag, never in a dry run.
want_if = ("${{ !cancelled() && needs.check.result == 'success' && needs.check.outputs.mode == 'deploy' && "
           "github.ref_type == 'tag' && !inputs.dry_run && "
           "(inputs.release_tag == '' || inputs.zip_sha256 != '') }}")
if deploy.get("if") != want_if or deploy.get("needs") != ["build", "check"]:
    errs.append(f"deploy must need build and check and run only if: {want_if}")
if deploy.get("environment") != "${{ inputs.environment }}":
    errs.append("deploy must run in the environment the caller names")
names = [s.get("name") for s in deploy["steps"]]
order = ["Check out ci-helpers scripts", "Isolate ci-helpers scripts", "Install Subversion",
         "Checkout the plugin for its assets", "Download the package", "Deploy to WordPress.org",
         "Release ci-helpers library copy"]
if names != order:
    errs.append(f"deploy steps are {names}; expected {order}")
for name, job in jobs.items():
    for s in job.get("steps") or []:
        if "secrets." in str(s) and not (name == "deploy" and s is svn):
            errs.append(f"{name} step {s.get('name')} names a secret")
        uses = str(s.get("uses", ""))
        # The fetch job's publication check is this library's own action,
        # from its checkout at the workflow's commit.
        own = name == "fetch" and uses == "./.ci-helpers-publication/.github/actions/publication-check"
        if uses and not own and not re.fullmatch(r"actions/[a-z-]+@[0-9a-f]{40}", uses):
            errs.append(f"{name} step {s.get('name')} uses {uses}: not one of GitHub's actions at a commit, nor this library's publication check")
        if uses.startswith("actions/checkout@") and (s.get("with") or {}).get("persist-credentials") is not False:
            errs.append(f"a checkout in {name} keeps its credentials")
env = svn["env"]
if env.get("SVN_USERNAME") != "${{ secrets.SVN_USERNAME }}" or env.get("SVN_PASSWORD") != "${{ secrets.SVN_PASSWORD }}":
    errs.append("the deploy step must take the two secrets as environment")
if env.get("SVN_URL") != "https://plugins.svn.wordpress.org/${{ inputs.slug }}":
    errs.append("SVN_URL must be fixed to plugins.svn.wordpress.org: the credentials go nowhere else")
if env.get("ZIP_SHA256") != "${{ needs.check.outputs.sha256 }}" or env.get("VERSION") != "${{ needs.check.outputs.version }}":
    errs.append("the deploy step must take the version and the sha256 the check job recorded")
if env.get("PACKAGE_ZIP") != "${{ runner.temp }}/wp-org-deploy-package/${{ needs.check.outputs.package }}":
    errs.append("the deploy step must take the zip the check job named")
keep = re.search(r"ci-helpers-env '([A-Za-z0-9_ ]+)' \\\n", svn["run"])
if not keep:
    errs.append("the deploy step does not start through the keep list")
else:
    kept = keep.group(1).split()
    mine = [k for k, v in env.items() if v != ""]
    for k in mine:
        if k not in kept:
            errs.append(f"{k} is in the deploy step's env and not in its keep list: the script would not see it")
    for k in kept:
        if k not in mine and k not in ("HOME", "STEP_PATH", "GITHUB_OUTPUT", "GITHUB_STEP_SUMMARY",
                                       "GITHUB_ACTIONS", "RUNNER_TEMP", "CI"):
            errs.append(f"{k} is kept for the deploy step and nothing sets it")
if '. "$run_lib/scripts/lib_path.sh" secret\n' not in svn["run"]:
    errs.append("the deploy step holds a secret: its PATH must be lib_path.sh secret")
if not svn["run"].rstrip().endswith('/bin/bash "$run_lib/scripts/wp_org_deploy.sh"\nCI_HELPERS_RUN\n)"'):
    errs.append("the deploy step must end by running wp_org_deploy.sh from the checked copy")
if re.search(r"\b(SVN_USERNAME|SVN_PASSWORD)\b", svn["run"].replace(keep.group(0) if keep else "", "")):
    errs.append("the deploy step's script names a credential outside the keep list")
co = step(deploy, "Checkout the plugin for its assets")
if co["with"].get("path") != "wp-org-source" or co.get("if") != "${{ inputs.assets_dir != '' }}":
    errs.append("the plugin is checked out to wp-org-source, only when assets_dir is set")

# Concurrency: one deploy per plugin, never cancelled.
conc = d.get("concurrency") or {}
if conc.get("cancel-in-progress") != "${{ !(github.ref_type == 'tag' && !inputs.dry_run) }}":
    errs.append("a run that can deploy must never be cancelled")
if "inputs.concurrency_key || inputs.slug" not in str(conc.get("group")) or "'svn' || github.ref" not in str(conc.get("group")):
    errs.append("deploys of one plugin share a group; other runs key on the ref")
outs = call["outputs"]
for name, value in (("version", "${{ jobs.check.outputs.version }}"), ("svn_repository", "${{ jobs.check.outputs.svn }}"),
                    ("deployed", "${{ jobs.deploy.outputs.deployed || 'false' }}"),
                    ("revision", "${{ jobs.deploy.outputs.revision }}")):
    if outs.get(name, {}).get("value") != value:
        errs.append(f"output {name} must be {value}")
for e in errs:
    print("FAIL", e)
if errs:
    sys.exit(1)
for key, s in (("package", package), ("probe", probe), ("isolate", isolate), ("svn", svn), ("release", release)):
    open(f"{work}/{key}.sh", "w").write(s["run"])
    open(f"{work}/{key}.env", "w").write("\n".join(s["env"]) + "\n")
PY

# show <case>: the log, indented, with "::" broken so that a failing test in a
# workflow run does not replay the annotations as its own.
show() { sed -e 's/^/    /' -e 's/::/: :/g' "$work/$1.log"; }
out() { awk -F= -v k="$2" '$1 == k { v = substr($0, length(k) + 2) } END { print v }' "$work/$1.out"; }
sha() { if command -v sha256sum >/dev/null 2>&1; then sha256sum < "$1" | cut -d' ' -f1; else shasum -a 256 < "$1" | cut -d' ' -f1; fi; }

# ------------------------------------------------------------- the package
# The zip wp-build.yml would upload: the vendored build of the fixture.
cp -R "$fixture" "$work/plugin"
( cd "$work/plugin" && bash "$sh/ci_wp_build.sh" --workdir . --out-dir build --slug "$slug" \
    --composer-command "" --asset-command "" --zip true ) > "$work/build.log" 2>&1 \
  || { echo "FAIL the fixture does not build"; cat "$work/build.log"; exit 1; }
built="$work/plugin/build/${slug}-1.2.0.zip"
[[ -f "$built" ]] || { echo "FAIL the build left no ${slug}-1.2.0.zip"; exit 1; }
if unzip -Z1 "$built" | grep -q -e '\.wordpress-org' -e '/tests/'; then
  echo "FAIL the fixture's zip ships .wordpress-org or tests"; exit 1
fi

# A stand-in curl that records its arguments and answers $STUB_CODE.
mkdir -p "$work/stub"
cat > "$work/stub/curl" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_LOG"
printf '%s' "${STUB_CODE:-000}"
[[ "${STUB_CODE:-000}" != 000 ]] || exit 7
STUB
chmod +x "$work/stub/curl"

# package <case> <dir of zips> [NAME=value ...]: the version step. Outputs in
# $work/<case>.out, log in $work/<case>.log, curl calls in $work/<case>.curl,
# exit code in $rc.
package() {
  local c="$1" dir="$2"; shift 2
  : > "$work/$c.out"; : > "$work/$c.curl"
  rc=0
  env PATH="$work/stub:$PATH" STUB_LOG="$work/$c.curl" SLUG="$slug" MAIN_FILE="" PACKAGE_DIR="$dir" \
      GITHUB_REF_TYPE=branch GITHUB_REF_NAME=main GITHUB_OUTPUT="$work/$c.out" "$@" \
      bash "$work/package.sh" > "$work/$c.log" 2>&1 || rc=$?
}
mkdir "$work/art"; cp "$built" "$work/art/"; echo "includes/greeting.php" > "$work/art/${slug}-1.2.0.manifest.txt"

package p1 "$work/art"
if [[ "$rc" != 0 || "$(out p1 version)" != 1.2.0 || "$(out p1 package)" != "${slug}-1.2.0.zip" \
      || "$(out p1 sha256)" != "$(sha "$built")" ]]; then
  bad "the fixture's zip on a branch: exit $rc, version '$(out p1 version)', package '$(out p1 package)'"; show p1
else
  echo "ok   the built zip: version 1.2.0, its name and its sha256 are reported"
fi

for tag in 1.2.0 v1.2.0; do
  package p2 "$work/art" GITHUB_REF_TYPE=tag GITHUB_REF_NAME="$tag"
  if [[ "$rc" != 0 || "$(out p2 version)" != 1.2.0 ]]; then
    bad "tag $tag for Version 1.2.0: exit $rc"; show p2
  else
    echo "ok   tag $tag is Version 1.2.0"
  fi
done

package p3 "$work/art" GITHUB_REF_TYPE=tag GITHUB_REF_NAME=1.2.1
if [[ "$rc" != 1 || -s "$work/p3.out" || -s "$work/p3.curl" ]] \
   || ! grep -q "the tag is 1.2.1 and ${slug}.php in the zip says Version: 1.2.0; nothing was sent" "$work/p3.log"; then
  bad "tag 1.2.1 for Version 1.2.0: exit $rc; expected 1, no outputs, no request, both versions named"; show p3
else
  echo "ok   a tag that is another version fails before any request, naming both"
fi

package p4 "$work/art" GITHUB_REF_TYPE=tag GITHUB_REF_NAME=nightly-build
if [[ "$rc" != 1 || -s "$work/p4.out" ]] || grep -q nightly "$work/p4.log" || ! grep -q "the tag is not a version" "$work/p4.log"; then
  bad "a tag that is not a version: exit $rc; expected 1 and the name not printed"; show p4
else
  echo "ok   a tag that is not a version fails, and is not printed"
fi

mkdir "$work/two"; cp "$built" "$work/two/"; cp "$built" "$work/two/${slug}-1.1.0.zip"
mkdir "$work/none"
package p6 "$work/none"; rc6=$rc
package p5 "$work/two"
if [[ "$rc" != 1 || "$rc6" != 1 ]] || ! grep -q "holds 2 files" "$work/p5.log" || ! grep -q "holds 0 files" "$work/p6.log"; then
  bad "two zips and no zip: exit $rc and $rc6; expected 1 and 1"; show p5; show p6
else
  echo "ok   two zips, or none, in the artifact fail"
fi

package p7 "$work/art" MAIN_FILE=other.php
if [[ "$rc" != 1 ]] || ! grep -q "the zip has no ${slug}/other.php" "$work/p7.log"; then
  bad "a main_file the zip does not hold: exit $rc"; show p7
else
  echo "ok   a main_file the zip does not hold fails"
fi
for value in "-h.php" "a/b.php" "../x.php" "main.txt"; do
  package p8 "$work/art" MAIN_FILE="$value"
  if [[ "$rc" != 2 ]]; then bad "main_file '$value': exit $rc; expected 2"; show p8; fi
done
for value in "Bad_Slug" "-x" "a/b" "a b" "x-"; do
  package p9 "$work/art" SLUG="$value"
  if [[ "$rc" != 2 ]]; then bad "slug '$value': exit $rc; expected 2"; show p9; fi
done
[[ "$fail" != 0 ]] || echo "ok   a main_file or slug that is a path, an option or not a name is refused"

# A header with CRLF line ends and one with no Version.
zip_of() {  # <dir holding <slug>/> <zip>
  ( cd "$1" && zip -q -r -X "$2" "$slug" )
}
mkdir -p "$work/crlf/$slug" "$work/crlf-art" "$work/nover/$slug" "$work/nover-art"
printf '<?php\r\n/*\r\n * Plugin Name: X\r\n * version: 2.0.1  \r\n */\r\n' > "$work/crlf/$slug/$slug.php"
zip_of "$work/crlf" "$work/crlf-art/${slug}-2.0.1.zip"
printf '<?php\n/*\n * Plugin Name: X\n */\n$version = "1";\n' > "$work/nover/$slug/$slug.php"
zip_of "$work/nover" "$work/nover-art/${slug}-0.zip"
package p11 "$work/nover-art"; rc11=$rc
package p10 "$work/crlf-art" GITHUB_REF_TYPE=tag GITHUB_REF_NAME=v2.0.1
if [[ "$rc" != 0 || "$(out p10 version)" != 2.0.1 || "$rc11" != 1 ]] || ! grep -q "has no Version: header" "$work/p11.log"; then
  bad "CRLF header: exit $rc, version '$(out p10 version)'; no Version: exit $rc11"; show p10; show p11
else
  echo "ok   the Version: header is read as WordPress reads it; a zip without one fails"
fi

# ---------------------------------------------------------------- the probe
# probe <case> <http code> [NAME=value ...]
probe() {
  local c="$1" code="$2"; shift 2
  : > "$work/$c.out"; : > "$work/$c.curl"; : > "$work/$c.summary"
  rc=0
  env PATH="$work/stub:$PATH" STUB_LOG="$work/$c.curl" STUB_CODE="$code" SLUG="$slug" VERSION=1.2.0 DRY_RUN=false \
      DEPLOY_PRERELEASE=false \
      SVN_URL="https://plugins.svn.wordpress.org/${slug}/" GITHUB_REF_TYPE=tag GITHUB_REF_NAME=1.2.0 \
      GITHUB_OUTPUT="$work/$c.out" GITHUB_STEP_SUMMARY="$work/$c.summary" "$@" \
      bash "$work/probe.sh" > "$work/$c.log" 2>&1 || rc=$?
}
probe q1 200
if [[ "$rc" != 0 || "$(out q1 svn)" != exists || "$(out q1 mode)" != deploy ]] || grep -q "::notice::" "$work/q1.log" \
   || [[ "$(wc -l < "$work/q1.curl")" != 1 ]] || ! grep -q -- " https://plugins.svn.wordpress.org/${slug}/\$" "$work/q1.curl"; then
  bad "200 on a tag: exit $rc, svn '$(out q1 svn)', mode '$(out q1 mode)'; expected exists and deploy, one request"; show q1
else
  echo "ok   200 on a tag: the repository exists, the deploy job runs"
fi
probe q2 404
if [[ "$rc" != 0 || "$(out q2 svn)" != missing || "$(out q2 mode)" != skip ]] \
   || ! grep -q "^::notice::WordPress.org upload skipped: plugins.svn.wordpress.org has no repository for ${slug}" "$work/q2.log" \
   || ! grep -q "| Upload | skip |" "$work/q2.summary"; then
  bad "404 on a tag: exit $rc, svn '$(out q2 svn)', mode '$(out q2 mode)'; expected missing, skip and a notice"; show q2
else
  echo "ok   404: no repository, the upload is skipped with a notice"
fi
probe q3 200 DRY_RUN=true
probe q4 200 GITHUB_REF_TYPE=branch GITHUB_REF_NAME=main; rc4=$rc
if [[ "$rc4" != 0 || "$(out q3 mode)" != skip || "$(out q4 mode)" != skip || "$(out q3 svn)" != exists ]] \
   || ! grep -q "^::notice::WordPress.org upload skipped: dry_run is on" "$work/q3.log" \
   || ! grep -q "^::notice::WordPress.org upload skipped: This run is not on a tag" "$work/q4.log"; then
  bad "dry_run and a branch with an existing repository: modes '$(out q3 mode)' and '$(out q4 mode)'; expected skip twice"; show q3; show q4
else
  echo "ok   dry_run, and a run that is not on a tag, skip the upload with a notice"
fi
probe q6 200 VERSION=1.3.0-rc.1 GITHUB_REF_NAME=1.3.0-rc.1
probe q7 200 VERSION=1.3.0-rc.1 GITHUB_REF_NAME=1.3.0-rc.1 DEPLOY_PRERELEASE=true; rc7=$rc
if [[ "$rc7" != 0 || "$(out q6 mode)" != skip || "$(out q7 mode)" != deploy ]] \
   || ! grep -q "^::notice::WordPress.org upload skipped: 1.3.0-rc.1 is a pre-release" "$work/q6.log"; then
  bad "a pre-release on a tag: modes '$(out q6 mode)' and, with deploy_prerelease, '$(out q7 mode)'; expected skip and deploy"; show q6; show q7
else
  echo "ok   a pre-release is not uploaded unless deploy_prerelease is on"
fi
for code in 301 403 500 503 000; do
  probe q5 "$code"
  if [[ "$rc" != 1 || -s "$work/q5.out" ]] || ! grep -q "answered HTTP ${code}; expected 200" "$work/q5.log"; then
    bad "HTTP $code from the probe: exit $rc; expected 1 and no outputs"; show q5
  fi
done
[[ "$fail" != 0 ]] || echo "ok   any answer but 200 and 404 fails: 301, 403, 500, 503, no answer"

# --------------------------------------------------------------- the deploy
need_svn=1
for tool in svn svnadmin svnserve; do
  command -v "$tool" >/dev/null 2>&1 || need_svn=0
done
if [[ "$need_svn" == 0 ]]; then
  if [[ "${WP_ORG_DEPLOY_REQUIRE_SVN:-}" == 1 ]]; then
    bad "svn, svnadmin or svnserve is not installed and WP_ORG_DEPLOY_REQUIRE_SVN=1"
  else
    echo "SKIP the deploy cases: no svn, svnadmin and svnserve (they run in the wp-org-deploy-real-verdicts leg)"
  fi
  if [[ "$fail" != 0 ]]; then exit 1; fi
  echo "ok: wp-org-deploy verdicts on the fixture: the version and the probe (deploy cases skipped)"
  exit 0
fi

# Not credentials of anything: the one account of the server started below.
user='wporg-deploy-user'
pass='not-a-real-pass+word/1 2'
real_svn="$(command -v svn)"
port="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
mkdir "$work/srv"
# repo <name>: a repository laid out as WordPress.org makes one, readable by
# anyone, writable by the one account.
repo() {
  svnadmin create "$work/srv/$1"
  printf '[general]\nanon-access = read\nauth-access = write\npassword-db = passwd\nrealm = wp-org-deploy test\n' \
    > "$work/srv/$1/conf/svnserve.conf"
  printf '[users]\n%s = %s\n' "$user" "$pass" > "$work/srv/$1/conf/passwd"
  svn mkdir -q -m layout "file://$work/srv/$1/trunk" "file://$work/srv/$1/tags" "file://$work/srv/$1/assets"
}
svnserve -d --listen-host 127.0.0.1 --listen-port "$port" -r "$work/srv" --pid-file "$work/svnserve.pid"
for _ in 1 2 3 4 5 6 7 8 9 10; do [[ -s "$work/svnserve.pid" ]] && break; sleep 0.2; done
server_pid="$(cat "$work/svnserve.pid")"
head_rev() { svn info --show-item revision "file://$work/srv/$1"; }
tree() { svn ls -R "file://$work/srv/$1/$2" | LC_ALL=C sort | tr '\n' ' '; }

# An svn that records every command line it is given, then runs the real one.
# With ECHO_CREDENTIALS set, its commit fails after printing the password it
# was given on stdin and the user name in its config: a server or a client
# that repeats them.
mkdir "$work/bin"
cat > "$work/bin/svn" <<'WRAP'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$ARGV_LOG"
if [[ -n "${ECHO_CREDENTIALS:-}" && " $* " == *" commit "* ]]; then
  config=""; previous=""
  for arg in "$@"; do
    if [[ "$previous" == --config-dir ]]; then config="$arg"; fi
    previous="$arg"
  done
  IFS= read -r given || true
  echo "svn: E170001: refused '$(sed -n 's/^username = //p' "$config/servers")' with '${given}'" >&2
  exit 1
fi
exec "$REAL_SVN" "$@"
WRAP
chmod +x "$work/bin/svn"

# deploy <case> <repo> <version> <zip> [NAME=value ...]: scripts/wp_org_deploy.sh
# as the deploy step runs it. svn command lines in $work/<case>.argv.
deploy() {
  local c="$1" name="$2" version="$3" zip="$4"; shift 4
  : > "$work/$c.out"; : > "$work/$c.summary"; : > "$work/$c.argv"
  mkdir -p "$work/$c.tmp"
  rc=0
  env PATH="$work/bin:$PATH" ARGV_LOG="$work/$c.argv" REAL_SVN="$real_svn" \
      SLUG="$slug" VERSION="$version" PACKAGE_ZIP="$zip" ZIP_SHA256="$(sha "$zip")" \
      SVN_URL="svn://127.0.0.1:${port}/${name}" ASSETS_DIR="" ASSETS_ROOT="" \
      SVN_USERNAME="$user" SVN_PASSWORD="$pass" RUNNER_TEMP="$work/$c.tmp" \
      GITHUB_OUTPUT="$work/$c.out" GITHUB_STEP_SUMMARY="$work/$c.summary" "$@" \
      bash "$root/scripts/wp_org_deploy.sh" > "$work/$c.log" 2>&1 || rc=$?
}
# no_trace <case>: neither value, plain, base64 or URL-encoded, in anything
# the step wrote or left behind.
no_trace() {
  local c="$1" needle found=0 f
  while IFS= read -r needle; do
    [[ -n "$needle" ]] || continue
    for f in "$work/$c.log" "$work/$c.out" "$work/$c.summary" "$work/$c.argv"; do
      if grep -q -F -- "$needle" "$f"; then echo "    ${f##*/} holds a credential"; found=1; fi
    done
    if grep -r -q -F -- "$needle" "$work/$c.tmp"; then echo "    a file left in RUNNER_TEMP holds a credential"; found=1; fi
  done < <(python3 - "$user" "$pass" <<'PY'
import base64, sys, urllib.parse
for v in sys.argv[1:]:
    print(v)
    print(base64.b64encode(v.encode()).decode())
    print(urllib.parse.quote(v, safe=""))
    print(urllib.parse.quote_plus(v))
PY
  )
  if [[ -n "$(find "$work/$c.tmp" -mindepth 1 -print -quit)" ]]; then echo "    RUNNER_TEMP is not empty after the step"; found=1; fi
  return "$found"
}

# The package: the built zip plus names svn reads specially or ignores by
# default (@ is a peg revision, *.a and *~ are on its global-ignores list).
mkdir -p "$work/v1"; ( cd "$work/v1" && unzip -q "$built" )
mkdir -p "$work/v1/$slug/assets/img"
echo "retina" > "$work/v1/$slug/assets/img/logo@2x.png"
echo "archive" > "$work/v1/$slug/includes/lib.a"
echo "old" > "$work/v1/$slug/includes/old name.php"
zip_of "$work/v1" "$work/v1.zip"
mkdir -p "$work/assets1"
cp "$fixture/.wordpress-org/icon.svg" "$work/assets1/icon.svg"
printf '\211PNG\r\n\032\n' > "$work/assets1/banner-772x250.png"
printf '\211PNG\r\n\032\n' > "$work/assets1/icon@2x.PNG"
printf '\377\330\377' > "$work/assets1/screenshot-1.jpg"

repo a
deploy a1 a 1.2.0 "$work/v1.zip" ASSETS_DIR="$work/assets1" ASSETS_ROOT="$work"
want_trunk="assets/ assets/img/ assets/img/logo@2x.png ${slug}.php includes/ includes/greeting.php includes/lib.a includes/old name.php readme.txt "
if [[ "$rc" != 0 || "$(out a1 deployed)" != true || "$(out a1 revision)" != 2 || "$(head_rev a)" != 2 ]]; then
  bad "first deploy: exit $rc, deployed '$(out a1 deployed)', revision '$(out a1 revision)'; expected one commit, revision 2"; show a1
elif [[ "$(tree a trunk)" != "$want_trunk" || "$(tree a tags/1.2.0)" != "$want_trunk" \
        || "$(tree a assets)" != "banner-772x250.png icon.svg icon@2x.PNG screenshot-1.jpg " ]]; then
  bad "first deploy: /trunk '$(tree a trunk)', /tags/1.2.0 '$(tree a tags/1.2.0)', /assets '$(tree a assets)'"; show a1
elif [[ "$(svn propget svn:mime-type "file://$work/srv/a/assets/icon@2x.PNG@")" != image/png \
        || "$(svn propget svn:mime-type "file://$work/srv/a/assets/icon.svg")" != image/svg+xml \
        || "$(svn propget svn:mime-type "file://$work/srv/a/assets/screenshot-1.jpg")" != image/jpeg ]]; then
  bad "first deploy: an asset has no image mime type"; show a1
elif [[ "$(svn log -q -r 2 "file://$work/srv/a" | sed -n 2p | cut -d' ' -f3)" != "$user" ]]; then
  bad "first deploy: the commit is not by the account"; show a1
elif ! svn cat "file://$work/srv/a/tags/1.2.0/${slug}.php" | cmp -s - "$work/v1/$slug/$slug.php"; then
  bad "first deploy: the tagged main file is not the zip's"; show a1
else
  echo "ok   a first deploy: /trunk, /tags/1.2.0 and /assets in one commit, by the account, with mime types"
fi
if ! no_trace a1; then bad "first deploy: a credential is in the output"; show a1
elif ! grep -q -- "--password-from-stdin" "$work/a1.argv" || grep -q -e "--username" -e "--password " "$work/a1.argv"; then
  bad "first deploy: the commit does not take the password on stdin, or names the account as an argument"; cat "$work/a1.argv"
else
  echo "ok   neither value is in the log, the outputs, the summary, a file left behind or an svn command line"
fi

deploy a2 a 1.2.0 "$work/v1.zip" ASSETS_DIR="$work/assets1"
if [[ "$rc" != 0 || "$(out a2 deployed)" != false || "$(head_rev a)" != 2 ]] || ! grep -q "already on WordPress.org" "$work/a2.log" \
   || grep -q "commit" "$work/a2.argv"; then
  bad "the same version again: exit $rc, deployed '$(out a2 deployed)', head $(head_rev a); expected 0, false, no commit"; show a2
else
  echo "ok   the same version again: nothing is committed"
fi

# 1.2.1 drops two files and one asset; 1.2.0 stays as it was released.
mkdir -p "$work/v2"; cp -R "$work/v1/$slug" "$work/v2/"
rm "$work/v2/$slug/includes/old name.php"; rm -r "$work/v2/$slug/assets"
sed 's/Version: 1.2.0/Version: 1.2.1/' "$work/v1/$slug/$slug.php" > "$work/v2/$slug/$slug.php"
zip_of "$work/v2" "$work/v2.zip"
cp -R "$work/assets1" "$work/assets2"; rm "$work/assets2/icon@2x.PNG"
deploy a3 a 1.2.1 "$work/v2.zip" ASSETS_DIR="$work/assets2"
want_trunk2="${slug}.php includes/ includes/greeting.php includes/lib.a readme.txt "
if [[ "$rc" != 0 || "$(out a3 deployed)" != true || "$(head_rev a)" != 3 || "$(tree a trunk)" != "$want_trunk2" \
      || "$(tree a tags/1.2.1)" != "$want_trunk2" || "$(tree a tags/1.2.0)" != "$want_trunk" \
      || "$(tree a assets)" != "banner-772x250.png icon.svg screenshot-1.jpg " ]]; then
  bad "the next version: exit $rc, /trunk '$(tree a trunk)', /tags/1.2.1 '$(tree a tags/1.2.1)', /assets '$(tree a assets)'"; show a3
elif ! no_trace a3; then bad "the next version: a credential is in the output"; show a3
else
  echo "ok   the next version: dropped files leave /trunk and /assets, the older tag is untouched"
fi

# No assets directory: /assets is left alone. An old release run again after
# a newer one: nothing is committed, /trunk stays at the newer version.
deploy a4 a 1.2.0 "$work/v1.zip" ASSETS_DIR="$work/no-such-dir"
if [[ "$rc" != 0 || "$(out a4 deployed)" != false || "$(head_rev a)" != 3 || "$(tree a trunk)" != "$want_trunk2" ]]; then
  bad "an older release run again: exit $rc, head $(head_rev a), /trunk '$(tree a trunk)'; expected no commit"; show a4
else
  echo "ok   an older release run again does not roll /trunk back"
fi

# The same version with other files: a released tag is not replaced.
mkdir -p "$work/v3"; cp -R "$work/v2/$slug" "$work/v3/"; echo "changed" >> "$work/v3/$slug/readme.txt"
zip_of "$work/v3" "$work/v3.zip"
deploy a5 a 1.2.1 "$work/v3.zip"
if [[ "$rc" != 1 || "$(head_rev a)" != 3 ]] || ! grep -q "/tags/1.2.1 already exists with other files" "$work/a5.log" \
   || grep -q "commit" "$work/a5.argv"; then
  bad "a released version with other files: exit $rc, head $(head_rev a); expected 1 and no commit"; show a5
else
  echo "ok   a released version with other files is refused"
fi

# A wrong password: no commit, and neither the right nor the wrong value shown.
mkdir -p "$work/v4"; cp -R "$work/v2/$slug" "$work/v4/"
sed 's/Version: 1.2.0/Version: 1.3.0/' "$work/v1/$slug/$slug.php" > "$work/v4/$slug/$slug.php"
zip_of "$work/v4" "$work/v4.zip"
deploy a6 a 1.3.0 "$work/v4.zip" SVN_PASSWORD='wrong-pass word'
if [[ "$rc" != 1 || "$(head_rev a)" != 3 || -s "$work/a6.out" ]] || ! grep -q "the commit to .* failed. Check SVN_USERNAME and SVN_PASSWORD" "$work/a6.log" \
   || grep -q -F -e "$user" -e 'wrong-pass word' "$work/a6.log" "$work/a6.argv" || [[ -n "$(find "$work/a6.tmp" -mindepth 1 -print -quit)" ]]; then
  bad "a wrong password: exit $rc, head $(head_rev a); expected 1, no commit, no value shown, nothing left behind"; show a6
else
  echo "ok   a wrong password fails the commit and shows neither value"
fi
deploy a9 a 1.3.0 "$work/v4.zip" ECHO_CREDENTIALS=1
if [[ "$rc" != 1 || "$(head_rev a)" != 3 ]] || ! grep -q -F "refused '***' with '***'" "$work/a9.log" \
   || grep -q -F -e "$user" -e "$pass" "$work/a9.log"; then
  bad "an svn that repeats the credentials: exit $rc; expected both values replaced in the log"; show a9
else
  echo "ok   an svn that repeats the credentials: both values are replaced before the output is shown"
fi
deploy a7 a 1.3.0 "$work/v4.zip" SVN_USERNAME='someone-else'
if [[ "$rc" != 1 || "$(head_rev a)" != 3 ]] || grep -q -F -e 'someone-else' -e "$pass" "$work/a7.log" "$work/a7.argv"; then
  bad "an unknown account: exit $rc, head $(head_rev a); expected 1, no commit, no value shown"; show a7
else
  echo "ok   an unknown account fails the commit and shows neither value"
fi

# Missing secrets: refused before svn runs at all.
for missing in SVN_USERNAME SVN_PASSWORD; do
  deploy a8 a 1.3.0 "$work/v4.zip" "$missing="
  if [[ "$rc" != 1 || -s "$work/a8.argv" ]] || ! grep -q "SVN_USERNAME and SVN_PASSWORD are not both set" "$work/a8.log"; then
    bad "no $missing: exit $rc; expected 1, a clear message and no svn call"; show a8
  fi
done
[[ "$fail" != 0 ]] || echo "ok   a missing SVN_USERNAME or SVN_PASSWORD is refused before any svn call"

# Refusals that read nothing from the server.
refused() {  # <case> <what> <message>
  if [[ "$rc" != 1 || -s "$work/$1.argv" || "$(head_rev a)" != 3 ]] || ! grep -q -- "$3" "$work/$1.log"; then
    bad "$2: exit $rc; expected 1, '$3' and no svn call"; show "$1"
  else
    echo "ok   $2 is refused before any svn call"
  fi
}
deploy b1 a 1.3.0 "$work/v4.zip" ZIP_SHA256="$(sha "$work/v1.zip")"
refused b1 "a zip that is not the one that was checked" "its sha256 differs"
mkdir -p "$work/out/$slug" "$work/out/other"; echo x > "$work/out/$slug/$slug.php"; echo x > "$work/out/other/x.php"
( cd "$work/out" && zip -q -r -X "$work/outside.zip" "$slug" other )
deploy b2 a 1.3.0 "$work/outside.zip"
refused b2 "a zip with an entry outside the slug directory" "an entry outside ${slug}/"
mkdir -p "$work/link/$slug"; echo x > "$work/link/$slug/$slug.php"; ln -s /etc/hostname "$work/link/$slug/link.php"
( cd "$work/link" && zip -q -r -X --symlinks "$work/link.zip" "$slug" )
deploy b3 a 1.3.0 "$work/link.zip"
refused b3 "a zip with a symlink" "something other than files and directories"
ln -s "$work/assets1" "$work/assets-link"
deploy b4 a 1.3.0 "$work/v4.zip" ASSETS_DIR="$work/assets-link"
refused b4 "an assets directory that is a symlink" "ASSETS_DIR is not a directory"
mkdir -p "$work/checkout"
deploy b5 a 1.3.0 "$work/v4.zip" ASSETS_DIR="$work/assets1" ASSETS_ROOT="$work/checkout"
refused b5 "an assets directory outside the plugin's checkout" "ASSETS_DIR is outside the plugin's checkout"
# Working-copy metadata in what is copied into the working copy: a planted
# .svn, in any case, in the zip or in the assets.
for name in .svn .SVN .Svn; do
  rm -rf "$work/meta"; mkdir -p "$work/meta/$slug/includes/$name"
  echo x > "$work/meta/$slug/$slug.php"; echo x > "$work/meta/$slug/includes/$name/wc.db"
  rm -f "$work/meta.zip"; zip_of "$work/meta" "$work/meta.zip"
  deploy b9 a 1.3.0 "$work/meta.zip"
  refused b9 "a zip with a $name directory" "the zip holds a .svn entry"
done
rm -rf "$work/meta"; mkdir -p "$work/meta/$slug"; echo x > "$work/meta/$slug/$slug.php"; echo x > "$work/meta/$slug/.svn"
rm -f "$work/meta.zip"; zip_of "$work/meta" "$work/meta.zip"
deploy b9 a 1.3.0 "$work/meta.zip"
refused b9 "a zip with a .svn file" "the zip holds a .svn entry"
cp -R "$work/assets1" "$work/assets-meta"; mkdir "$work/assets-meta/.SVN"; echo x > "$work/assets-meta/.SVN/entries"
deploy b10 a 1.3.0 "$work/v4.zip" ASSETS_DIR="$work/assets-meta"
refused b10 "an assets directory with a .svn entry" "ASSETS_DIR holds a .svn entry"
deploy b6 a 1.3.0 "$work/v4.zip" SVN_URL="http://127.0.0.1:${port}/a"
refused b6 "a repository URL that is not https" "SVN_URL must be an https:// URL"
deploy b7 a "1.3.0 --force" "$work/v4.zip"
refused b7 "a version that is not a version" "VERSION must be a version"

deploy b8 a 1.3.0 "$work/v4.zip" SVN_USERNAME='wporg%(deploy)s'
refused b8 "a user name a Subversion config file cannot carry" "SVN_USERNAME holds %("

# A repository with no /assets yet, and a user name with a % in it: the name
# goes into a Subversion config file, where it must stay as it is.
user='wporg%deploy-user'
repo c
svn rm -q -m "no assets yet" "file://$work/srv/c/assets"
deploy c1 c 1.2.0 "$work/v1.zip" ASSETS_DIR="$work/assets1"
if [[ "$rc" != 0 || "$(out c1 deployed)" != true || "$(tree c assets)" != "banner-772x250.png icon.svg icon@2x.PNG screenshot-1.jpg " ]] \
   || [[ "$(svn log -q -r HEAD "file://$work/srv/c" | sed -n 2p | cut -d' ' -f3)" != "$user" ]]; then
  bad "a user name with %, a repository with no /assets: exit $rc, /assets '$(tree c assets)'"; show c1
elif ! no_trace c1; then bad "a user name with %: a credential is in the output"; show c1
else
  echo "ok   a user name with a % commits as itself, and /assets is created when missing"
fi
# A one-letter user name: replacing it in the output must not cost the
# revision ("Committed revision N." holds most letters).
user='e'
repo e
deploy e1 e 1.2.0 "$work/v1.zip"
if [[ "$rc" != 0 || "$(out e1 deployed)" != true || "$(out e1 revision)" != 2 ]]; then
  bad "a one-letter user name: exit $rc, revision '$(out e1 revision)'; expected 2"; show e1
else
  echo "ok   the revision is reported whatever the user name is"
fi
user='wporg-deploy-user'

# ------------------------------------------------- the deploy step, as written
if [[ ! -x /usr/bin/svn || ! -x /usr/bin/unzip ]]; then
  if [[ "${WP_ORG_DEPLOY_REQUIRE_SVN:-}" == 1 ]]; then
    bad "/usr/bin/svn or /usr/bin/unzip is missing and WP_ORG_DEPLOY_REQUIRE_SVN=1"
  else
    echo "SKIP the workflow's deploy step: it runs /usr/bin/svn, which is not installed (it runs in the wp-org-deploy-real-verdicts leg)"
  fi
else
  # The library checkout as actions/checkout leaves it: the scripts, the pins
  # and a HEAD detached at the workflow's commit. The working tree's files,
  # so an uncommitted script is the one that runs.
  ws="$work/ws"; rt="$work/rt"; wf_sha=0123456789abcdef0123456789abcdef01234567
  mkdir -p "$ws/.ci-helpers-scripts/.git" "$rt" "$work/home"
  cp -R "$root/scripts" "$ws/.ci-helpers-scripts/scripts"
  cp "$root/toolchain-pins.env" "$root/scanner-pins.env" "$ws/.ci-helpers-scripts/"
  echo "$wf_sha" > "$ws/.ci-helpers-scripts/.git/HEAD"
  : > "$work/iso.out"
  ( cd "$ws" && env -i PATH=/usr/bin:/bin HOME="$work/home" WF_SHA="$wf_sha" RUNNER_TEMP="$rt" \
      GITHUB_OUTPUT="$work/iso.out" /bin/sh -e "$work/isolate.sh" ) > "$work/iso.log" 2>&1 \
    || { bad "the isolate step failed"; show iso; }
  lib="$(out iso lib)"; lib_hash="$(out iso hash)"

  # step <case> <repo> <version> <zip> [NAME=value ...]: the step's run script
  # under /bin/sh -e with the step's env keys and nothing of this shell's
  # but a decoy, which must not reach svn.
  step() {
    local c="$1" name="$2" version="$3" zip="$4" key; shift 4
    local -a envs=()
    while IFS= read -r key; do envs+=("$key="); done < "$work/svn.env"
    : > "$work/$c.out"; : > "$work/$c.summary"; : > "$work/$c.argv"
    rc=0
    ( cd "$ws" && env -i PATH="$work/bin:/usr/bin:/bin" HOME="$work/home" CI=true GITHUB_ACTIONS=true \
        ARGV_LOG="$work/$c.argv" REAL_SVN=/usr/bin/svn "${envs[@]}" \
        LIB="$lib" LIB_HASH="$lib_hash" SLUG="$slug" VERSION="$version" PACKAGE_ZIP="$zip" ZIP_SHA256="$(sha "$zip")" \
        SVN_URL="svn://127.0.0.1:${port}/${name}" ASSETS_DIR="$fixture/.wordpress-org" ASSETS_ROOT="$fixture" \
        SVN_USERNAME="$user" SVN_PASSWORD="$pass" RUNNER_TEMP="$rt" \
        GITHUB_OUTPUT="$work/$c.out" GITHUB_STEP_SUMMARY="$work/$c.summary" "$@" \
        /bin/sh -e "$work/svn.sh" ) > "$work/$c.log" 2>&1 || rc=$?
  }
  repo d
  step d1 d 1.2.0 "$built"
  if [[ "$rc" != 0 || "$(out d1 deployed)" != true || "$(out d1 revision)" != 2 \
        || "$(tree d tags/1.2.0)" != "${slug}.php includes/ includes/greeting.php readme.txt " \
        || "$(tree d assets)" != "icon.svg " ]] || ! grep -q "Revision: 2" "$work/d1.summary"; then
    bad "the deploy step on the fixture's zip: exit $rc, deployed '$(out d1 deployed)', /tags/1.2.0 '$(tree d tags/1.2.0)'"; show d1
  elif [[ -s "$work/d1.argv" ]]; then
    bad "the deploy step ran an svn from the caller's PATH, not /usr/bin/svn"
  elif grep -q -i "warning" "$work/d1.log"; then
    bad "the deploy step warns about the fixture's assets"; show d1
  elif grep -q -F -e "$user" -e "$pass" "$work/d1.log" "$work/d1.out" "$work/d1.summary" \
       || grep -r -q -F -e "$pass" "$rt" || [[ -n "$(find "$rt" -mindepth 1 -maxdepth 1 ! -name 'ci-helpers-lib.*' -print -quit)" ]]; then
    bad "the deploy step: a credential is in the output, or something is left in RUNNER_TEMP"; show d1; ls -A "$rt"
  else
    echo "ok   the workflow's deploy step: the fixture's zip is committed from the clean environment, with /usr/bin/svn"
  fi
  step d2 d 1.3.0 "$work/v4.zip" SVN_PASSWORD=
  if [[ "$rc" != 1 || "$(head_rev d)" != 2 ]] || ! grep -q "SVN_USERNAME and SVN_PASSWORD are not both set" "$work/d2.log"; then
    bad "the deploy step with no SVN_PASSWORD: exit $rc, head $(head_rev d); expected 1 and no commit"; show d2
  else
    echo "ok   the workflow's deploy step with a secret missing fails clearly"
  fi
  step d3 d 1.3.0 "$work/v4.zip" LIB_HASH=1111111111111111111111111111111111111111111111111111111111111111
  if [[ "$rc" != 1 || "$(head_rev d)" != 2 ]] || ! grep -q "changed since it was verified" "$work/d3.log"; then
    bad "the deploy step with another library hash: exit $rc; expected 1 and no commit"; show d3
  else
    echo "ok   the workflow's deploy step runs nothing from a library copy that changed"
  fi
  ( cd "$ws" && env -i PATH=/usr/bin:/bin HOME="$work/home" LIB_0="$lib" LIB_1="" /bin/sh -e "$work/release.sh" ) \
    > "$work/rel.log" 2>&1 || { bad "the release step failed"; show rel; }
  if [[ -e "$lib" ]]; then bad "the release step left the library copy"; fi
fi

# What the caller exported. wp_org_deploy.sh unsets every function and each
# of its own variable names first (tests/deploy_script_env.py), and with a
# function exported for every command it calls and for the builtins, a first
# deploy to a new repository commits, and none of them runs in the script
# or in svn.
python3 "$root/tests/deploy_script_env.py" "$root/scripts/wp_org_deploy.sh" > /dev/null || fail=1
fn_env=()  # fn_setup fills it
# shellcheck disable=SC2034 # read by tests/deploy_env_cases.sh
real_path="$work/bin:$PATH"
# shellcheck source=/dev/null
. "$root/tests/deploy_env_cases.sh"
fn_setup "$root/scripts/wp_org_deploy.sh"
repo fn
mkdir -p "$work/fn0.tmp"
fn_premise "$root/scripts/wp_org_deploy.sh" "" ARGV_LOG="$work/fn0.argv" REAL_SVN="$real_svn" \
  SLUG="$slug" VERSION=1.2.0 PACKAGE_ZIP="$work/v1.zip" ZIP_SHA256="$(sha "$work/v1.zip")" \
  SVN_URL="svn://127.0.0.1:${port}/fn" ASSETS_DIR="" ASSETS_ROOT="" SVN_USERNAME="$user" SVN_PASSWORD="$pass" \
  RUNNER_TEMP="$work/fn0.tmp"
deploy fn1 fn 1.2.0 "$work/v1.zip" ASSETS_DIR="$work/assets1" ASSETS_ROOT="$work" "${fn_env[@]}"
[[ "$rc" != 0 || "$(out fn1 deployed)" == true ]] || bad "with the caller's functions exported, nothing was deployed"
fn_case fn1 "deploy"

if [[ "$fail" != 0 ]]; then exit 1; fi
echo "ok: wp-org-deploy verdicts on the fixture: the version, the probe, the commit, the refusals and the credentials"
