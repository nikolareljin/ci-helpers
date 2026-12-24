#!/usr/bin/env bash
# SCRIPT: publication_guard_test.sh
# DESCRIPTION: The writer jobs' first three steps, taken from the workflow
#              files and run here: a checkout at the workflow's commit, the
#              isolate step (lib_isolate.sh --vendor) and the publication
#              guard from the verified copy (scripts/publication_guard.sh).
#              The hooks and the gh wrapper must outlive the step, the
#              checkout must be gone, and a copy changed after it was
#              verified must install nothing. gh and gitleaks are stand-ins,
#              so nothing is downloaded.
# USAGE: bash tests/publication_guard_test.sh
# ----------------------------------------------------
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"; trap 'chmod -R u+w "$work"; rm -rf "$work"' EXIT
fail=0
sha=2222222222222222222222222222222222222222

# Every guard job has the same three steps; the two shells are one fixed
# runner (wp-release-zip.yml) and one runner input (wp-pot.yml).
python3 - "$root" "$work" <<'PY' || fail=1
import glob, sys, yaml
root, work = sys.argv[1:]
GUARD = '/bin/bash "$run_lib/scripts/publication_guard.sh"'
seen, bad = {}, 0
for path in sorted(glob.glob(f"{root}/.github/workflows/*.yml")):
    doc = yaml.safe_load(open(path, encoding="utf-8"))
    for jid, job in (doc.get("jobs") or {}).items():
        steps = job.get("steps") or []
        at = [n for n, s in enumerate(steps) if GUARD in str(s.get("run") or "")]
        if not at:
            continue
        where = f"{path.rsplit('/', 1)[1]}:{jid}"
        if at != [2]:
            print(f"FAIL {where}: the guard is step {[n + 1 for n in at]}, not step 3"); bad = 1
            continue
        co, iso, guard = steps[:3]
        w = co.get("with") or {}
        if (not str(co.get("uses")).startswith("actions/checkout@") or w.get("path") != ".ci-helpers-security"
                or w.get("ref") != "${{ job.workflow_sha }}" or w.get("repository") != "${{ job.workflow_repository }}"
                or w.get("sparse-checkout", "").split() != ["scripts", "vendor/script-helpers"]
                or w.get("persist-credentials") is not False):
            print(f"FAIL {where}: step 1 is not the guard's checkout at the workflow's commit"); bad = 1
        if any(s.get("if") for s in (co, iso, guard)):
            print(f"FAIL {where}: a guard step is conditional"); bad = 1
        seen[where] = (iso["run"], guard["run"])
if len(set(seen.values())) != 1:
    print(f"FAIL the guard steps differ between jobs: {len(set(seen.values()))} variants in {len(seen)} jobs"); bad = 1
for name in ("wp-release-zip.yml:upload", "wp-pot.yml:pull-request"):
    if name not in seen:
        print(f"FAIL {name} has no guard step"); bad = 1
if not bad:
    iso, guard = next(iter(seen.values()))
    open(f"{work}/iso.sh", "w").write(iso)
    open(f"{work}/guard.sh", "w").write(guard)
    print(f"ok   {len(seen)} jobs open with the checkout, the isolate step and the guard, all alike")
sys.exit(bad)
PY
[[ -f "$work/guard.sh" ]] || { echo "FAIL no guard step to run"; exit 1; }

# Stand-ins on the step's PATH. The installer records where gh is.
mkdir -p "$work/bin"
# gh records its arguments, so a test can tell a command that ran from one the
# wrapper refused.
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s/gh.log"\nexit 0\n' "$work" > "$work/bin/gh"
printf '#!/bin/sh\nexit 0\n' > "$work/bin/gitleaks"
chmod +x "$work/bin/gh" "$work/bin/gitleaks"

mk() {  # a fresh workspace with the checkout, and empty runner files
  chmod -R u+w "$work/tmp" 2>/dev/null || :
  rm -rf "$work/ws" "$work/tmp"; mkdir -p "$work/ws/.ci-helpers-security/.git" "$work/ws/.ci-helpers-security/vendor" "$work/tmp"
  cp -R "$root/scripts" "$work/ws/.ci-helpers-security/scripts"
  cp -R "$root/vendor/script-helpers" "$work/ws/.ci-helpers-security/vendor/script-helpers"
  printf '%s\n' "$sha" > "$work/ws/.ci-helpers-security/.git/HEAD"
  : > "$work/out"; : > "$work/genv"; : > "$work/gpath"
}
step() {  # step <file> [<arg for lib_isolate.sh to drop>] [NAME=value...]: as the runner starts a step
  local file="$1"; shift
  (cd "$work/ws" && /usr/bin/env -i PATH="$work/bin:/usr/bin:/bin" HOME="$work" CI=true GITHUB_ACTIONS=true \
    WF_SHA="$sha" RUNNER_TEMP="$work/tmp" GITHUB_OUTPUT="$work/out" GITHUB_ENV="$work/genv" GITHUB_PATH="$work/gpath" \
    GITLEAKS_BIN="$work/bin/gitleaks" "$@" /bin/sh -e "$file") > "$work/log" 2>&1
}
lib_of() { LIB="$(sed -n 's/^lib=//p' "$work/out")"; LIB_HASH="$(sed -n 's/^hash=//p' "$work/out")"; }

mk
if step "$work/iso.sh" && lib_of && step "$work/guard.sh" LIB="$LIB" LIB_HASH="$LIB_HASH" GIT_CONFIG_COUNT=7; then
  stage="$(sed -n 's/^GIT_CONFIG_VALUE_0=\(.*\)\/hooks$/\1/p' "$work/genv")"
  [[ ! -e "$work/ws/.ci-helpers-security" ]] || { echo "FAIL the checkout is still in the workspace"; fail=1; }
  [[ "$(sed -n '1p;2p' "$work/genv")" == $'GIT_CONFIG_COUNT=1\nGIT_CONFIG_KEY_0=core.hooksPath' ]] \
    || { echo "FAIL GITHUB_ENV does not set the hooks as git's one config entry:"; cat "$work/genv"; fail=1; }
  grep -q -x -F "GITLEAKS_BIN=$work/bin/gitleaks" "$work/genv" || { echo "FAIL GITHUB_ENV names no gitleaks"; fail=1; }
  [[ -n "$stage" && "$stage" == "$work/tmp"/publication-hooks-* && "$(cat "$work/gpath")" == "$stage/bin" ]] \
    || { echo "FAIL the stage '$stage' is not under RUNNER_TEMP, or GITHUB_PATH does not name its bin"; fail=1; }
  for hook in pre-push pre-commit commit-msg; do
    [[ -x "$stage/hooks/$hook" ]] || { echo "FAIL no $hook hook in the stage"; fail=1; }
  done
  # The wrapper names the step's gh, not a link under the removed run_lib.
  grep -q -F " $work/bin/gh " "$stage/bin/gh" || { echo "FAIL the gh wrapper does not run the step's gh:"; cat "$stage/bin/gh"; fail=1; }
  if grep -q -F "ci-helpers-lib." "$stage/bin/gh" "$stage"/hooks/*; then echo "FAIL the stage points into the library copy"; fail=1; fi
  [[ -z "$(find "$work/tmp" -maxdepth 1 -name 'ci-helpers-lib.*.run.*')" ]] || { echo "FAIL the step left its run_lib behind"; fail=1; }
  [[ -z "$(find "$stage" -type d ! -perm -u+w)" ]] || { echo "FAIL the stage holds a read-only directory; a runner cannot clear its _temp"; fail=1; }
  [[ -z "$(find "$LIB" -type f -perm -u+w)" ]] || { echo "FAIL the guard left the verified copy writable"; fail=1; }
  [[ "$fail" != 0 ]] || echo "ok   the guard installs from the verified copy and its hooks outlive the step"

  # The installed wrapper, as a later step of the job runs it. A report in text
  # gh would send is refused before gh starts, and so is a subcommand the
  # wrapper does not list. script-helpers 0.68.1 ran every one of these but
  # `issue comment`.
  marker='SCRIPT_HELPERS_PRIVATE_'"SECURITY_REPORT_V1"
  mkdir -p "$work/job"; echo notes > "$work/job/body.md"; echo asset > "$work/job/asset.txt"
  wrapped() { : > "$work/gh.log"; (cd "$work/job" && PATH="$stage/bin:/usr/bin:/bin" gh "$@") > "$work/log" 2>&1 < /dev/null; }
  gh_fail=0
  refused() { if wrapped "$@" || [[ -s "$work/gh.log" ]]; then echo "FAIL the gh wrapper ran: gh $*"; gh_fail=1; fi; }
  runs() {
    if ! wrapped "$@" || [[ "$(wc -l < "$work/gh.log" | tr -d ' ')" != 1 ]]; then
      echo "FAIL the gh wrapper refused: gh $*"; sed 's/^/     /' "$work/log"; gh_fail=1
    fi
  }
  refused pr merge 5 --squash --body "$marker"
  refused workflow run release.yml --ref 1.0 -f "note=$marker"
  refused label create scan --description "$marker"
  refused pr close 5 --comment "$marker"
  refused issue comment 5 --repo o/r --body "$marker"
  refused frobnicate now
  # The forms the writer jobs and scripts/github_release.sh use still reach gh.
  runs --version
  runs auth status
  runs pr list --repo o/r --head pot --state open --json url,baseRefName --jq '.[] | [.baseRefName, .url] | @tsv'
  runs pr create --repo o/r --head pot --base main --title 'chore: update pot' --body-file body.md
  runs pr merge --auto --squash --match-head-commit abc https://github.com/o/r/pull/5
  runs api repos/o/r/pulls/5 --jq .head.sha
  runs api --method POST repos/o/r/pulls/5/reviews -f commit_id=abc -f event=APPROVE --silent
  runs api repos/o/r/releases/generate-notes --raw-field tag_name=1.0 --jq .body
  runs api -X PATCH repos/o/r/releases/5 -f make_latest=legacy
  runs api --paginate 'repos/o/r/releases?per_page=100' --jq '.[].tag_name'
  runs workflow run release.yml --ref 1.0 -f release_tag=1.0
  runs issue list --repo o/r --label security-weekly --state open --json number --jq '.[0].number // ""'
  runs issue comment 5 --repo o/r --body 'the weekly scan failed'
  runs issue create --repo o/r --title 'Weekly Security Check Failed' --body 'the weekly scan failed' --label security-weekly
  runs label create security-weekly --repo o/r --color d93f0b --description 'Weekly security scan failure tracking'
  runs release view 1.0 --repo o/r --json assets --jq '.assets[].name'
  runs release create 1.0 --repo o/r --title 'Release 1.0' --latest=false --notes 'Installer bundles for 1.0.'
  runs release download 1.0 -R o/r -p asset.txt -D published
  runs release upload 1.0 -R o/r --clobber asset.txt
  runs attestation verify asset.txt --repo o/r --signer-workflow o/r/.github/workflows/release.yml
  # An uploaded file keeps its name: gh names the asset after it.
  wrapped release upload 1.0 -R o/r asset.txt || gh_fail=1
  grep -q -E '^release upload 1\.0 -R o/r (.*/)?asset\.txt$' "$work/gh.log" \
    || { echo "FAIL the gh wrapper renamed an uploaded file:"; cat "$work/gh.log"; gh_fail=1; }
  [[ "$gh_fail" == 0 ]] && echo "ok   the gh wrapper refuses six forms and runs the 21 forms the jobs use" || fail=1
else
  echo "FAIL the isolate step or the guard failed on a good checkout:"; sed 's/^/     /' "$work/log"; fail=1
fi

# A copy changed after the isolate step installs nothing.
mk
step "$work/iso.sh" && lib_of || { echo "FAIL isolate:"; cat "$work/log"; fail=1; }
f="$LIB/vendor/script-helpers/scripts/install-publication-hooks.sh"
chmod u+w "$f"; echo ': changed' >> "$f"; chmod a-w "$f"
if step "$work/guard.sh" LIB="$LIB" LIB_HASH="$LIB_HASH"; then
  echo "FAIL the guard ran from a copy changed after it was verified"; fail=1
elif [[ -s "$work/genv" || -s "$work/gpath" ]] || ! grep -q "changed since it was verified" "$work/log"; then
  echo "FAIL a changed copy was not refused by the hash check, or wrote to GITHUB_ENV:"; sed 's/^/     /' "$work/log"; fail=1
else
  echo "ok   a copy changed after it was verified installs nothing"
fi

# A copy made without --vendor has no installer: the guard fails closed.
mk
sed 's/ --vendor$//' "$work/iso.sh" > "$work/iso-plain.sh"
cmp -s "$work/iso.sh" "$work/iso-plain.sh" && { echo "FAIL premise: the isolate step has no --vendor to drop"; fail=1; }
step "$work/iso-plain.sh" && lib_of || { echo "FAIL isolate without --vendor:"; cat "$work/log"; fail=1; }
if step "$work/guard.sh" LIB="$LIB" LIB_HASH="$LIB_HASH"; then
  echo "FAIL the guard passed with no installer in the copy"; fail=1
elif [[ -s "$work/genv" ]] || ! grep -q "isolate it with --vendor" "$work/log"; then
  echo "FAIL no installer in the copy was not reported:"; sed 's/^/     /' "$work/log"; fail=1
else
  echo "ok   a copy without vendor/script-helpers installs nothing"
fi

# Not a CI runner: refused before the installer starts.
mk
step "$work/iso.sh" && lib_of || { echo "FAIL isolate:"; cat "$work/log"; fail=1; }
if step "$work/guard.sh" LIB="$LIB" LIB_HASH="$LIB_HASH" CI=; then
  echo "FAIL the guard passed with CI empty"; fail=1
elif [[ -s "$work/genv" || -s "$work/gpath" ]] || ! grep -q "publication_guard.sh: CI, RUNNER_TEMP" "$work/log"; then
  echo "FAIL an empty CI was not refused by publication_guard.sh:"; sed 's/^/     /' "$work/log"; fail=1
else
  echo "ok   an empty CI installs nothing"
fi

[[ "$fail" == 0 ]] && echo "ok: the publication guard runs from the verified copy"
exit "$fail"
