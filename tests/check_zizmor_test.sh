#!/usr/bin/env bash
# scripts/check_zizmor.sh against planted workflows: a checkout that keeps
# its token, a job with no permissions and a text input spliced into a run
# script must be reported; inputs.<name>_command and the fixed forms must
# pass.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CHECK="${ROOT_DIR}/scripts/check_zizmor.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/.github/workflows"

cat > "$work/.github/workflows/bad.yml" <<'YAML'
on: push
jobs:
  a:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
      - run: make test
YAML
cat > "$work/.github/workflows/splice.yml" <<'YAML'
on:
  workflow_call:
    inputs:
      title:
        type: string
permissions: {}
jobs:
  a:
    runs-on: ubuntu-latest
    permissions: {}
    steps:
      - run: echo "${{ inputs.title }}"
YAML
cat > "$work/.github/workflows/ok.yml" <<'YAML'
on:
  workflow_call:
    inputs:
      test_command:
        type: string
      title:
        type: string
permissions: {}
jobs:
  a:
    runs-on: ubuntu-latest
    permissions:
      contents: read
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          persist-credentials: false
      - run: ${{ inputs.test_command }}
      - env:
          TITLE: ${{ inputs.title }}
        run: echo "$TITLE"
YAML

fail=0
rc=0
out="$(cd "$work" && bash "$CHECK" 2>&1)" || rc=$?
if (( rc != 1 )); then echo "FAIL: exit $rc, expected 1"; fail=1; fi
grep -q 'bad.yml:[0-9]*: artipacked' <<<"$out" || { echo "FAIL: artipacked not reported"; fail=1; }
grep -q 'bad.yml:[0-9]*: excessive-permissions' <<<"$out" || { echo "FAIL: excessive-permissions not reported"; fail=1; }
grep -q 'splice.yml:[0-9]*: template-injection:.*inputs.title' <<<"$out" || { echo "FAIL: spliced text input not reported"; fail=1; }
if grep -q 'ok.yml' <<<"$out"; then echo "FAIL: ok.yml reported (inputs.test_command is allowed)"; fail=1; fi

rm "$work/.github/workflows/bad.yml" "$work/.github/workflows/splice.yml"
if ! (cd "$work" && bash "$CHECK" >/dev/null 2>&1); then echo "FAIL: fixed forms did not pass"; fail=1; fi

# No report at all (image pull failed, docker missing) is exit 2, not a pass.
mkdir -p "$work/stub"
printf '#!/bin/sh\necho "pull access denied" >&2\nexit 125\n' > "$work/stub/docker"
chmod +x "$work/stub/docker"
rc=0
out="$(cd "$work" && PATH="$work/stub:$PATH" bash "$CHECK" 2>&1)" || rc=$?
if (( rc != 2 )); then echo "FAIL: no report gave exit $rc, expected 2"; fail=1; fi
grep -q 'pull access denied' <<<"$out" || { echo "FAIL: docker error not shown"; fail=1; }

# A `./` action is reported where no config switches self-repository off, so
# the audit runs and the repository's .github/zizmor.yml is what silences it.
cat > "$work/.github/workflows/local.yml" <<'YAML'
on: push
permissions: {}
jobs:
  a:
    runs-on: ubuntu-latest
    permissions: {}
    steps:
      - uses: ./.github/actions/x
YAML
rc=0
out="$(cd "$work" && bash "$CHECK" 2>&1)" || rc=$?
if (( rc != 1 )) || ! grep -q 'local.yml:[0-9]*: self-repository' <<<"$out"; then
  echo "FAIL: a ./ action without the config gave exit $rc, expected 1 and self-repository"; fail=1
fi
cp "${ROOT_DIR}/.github/zizmor.yml" "$work/.github/zizmor.yml"
if ! (cd "$work" && bash "$CHECK" >/dev/null 2>&1); then echo "FAIL: .github/zizmor.yml did not switch self-repository off"; fail=1; fi
# The config switches off that one audit and nothing else: the three planted
# findings are still reported with it in place.
cat > "$work/.github/workflows/bad.yml" <<'YAML'
on: push
jobs:
  a:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
      - run: echo "${{ github.event.pull_request.title }}"
YAML
rc=0
out="$(cd "$work" && bash "$CHECK" 2>&1)" || rc=$?
for audit in artipacked excessive-permissions template-injection; do
  grep -q "bad.yml:[0-9]*: $audit" <<<"$out" || { echo "FAIL: with the config, $audit is not reported"; fail=1; }
done
if grep -q 'self-repository' <<<"$out"; then echo "FAIL: with the config, self-repository is still reported"; fail=1; fi
disabled="$(python3 -c '
import sys, yaml
rules = yaml.safe_load(open(sys.argv[1])).get("rules", {})
print(" ".join(sorted(k for k, v in rules.items() if v.get("disable") or v.get("ignore"))))
' "${ROOT_DIR}/.github/zizmor.yml")"
[[ "$disabled" == "self-repository" ]] || { echo "FAIL: .github/zizmor.yml silences '$disabled', expected self-repository only"; fail=1; }
rm "$work/.github/workflows/bad.yml" "$work/.github/workflows/local.yml" "$work/.github/zizmor.yml"

(( fail == 0 )) && echo "check_zizmor: all three findings reported, *_command and fixed forms pass, the config silences self-repository only, no report fails"
exit "$fail"
