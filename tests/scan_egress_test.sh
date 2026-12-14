#!/usr/bin/env bash
# SCRIPT: scan_egress_test.sh
# DESCRIPTION: scripts/check_scan_egress.py passes on this tree, flags each
#              way a scan workflow could send code, a token or findings out
#              (third-party action, tag-only docker run, checkout keeping its
#              token, secrets: inherit, write permissions, security-events
#              without an upload, a call to notify.yml), stays quiet on what is allowed, holds every
#              other workflow and action to ALLOWED_ACTIONS (file-scoped
#              entries in their file and job only) and nothing else, and
#              leaves the scan-only rules off them.
# USAGE: bash tests/scan_egress_test.sh
# ----------------------------------------------------
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
check="$root/scripts/check_scan_egress.py"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail=0
# The fork owner comes from the environment; each case sets it or not.
unset GITHUB_REPOSITORY_OWNER

if ! python3 "$check" --root "$root" > "$work/out" 2>&1; then
  echo "FAIL this tree has findings:"; cat "$work/out"; fail=1
fi

# expect <name> <rc> <pattern-or-empty> [file] ; file body on stdin
expect() {
  local name="$1" want="$2" pattern="$3" file="${4:-.github/workflows/x-scan.yml}" rc=0
  rm -rf "${work:?}/t"; mkdir -p "$work/t/$(dirname "$file")"
  cat > "$work/t/$file"
  python3 "$check" --root "$work/t" > "$work/out" 2>&1 || rc=$?
  if [ "$rc" != "$want" ]; then
    echo "FAIL $name: exit $rc, expected $want"; cat "$work/out"; fail=1; return 0
  fi
  if [ -n "$pattern" ] && ! grep -qF -- "$pattern" "$work/out"; then
    echo "FAIL $name: no '$pattern' in output"; cat "$work/out"; fail=1
  fi
}

expect "third-party scanner action" 1 "uses: 'aquasecurity/trivy-action@38b337fff0a2f984d5be173c99e3f633438167ec' is not" <<'YAML'
on: push
jobs:
  scan:
    permissions:
      contents: read
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1
        with:
          persist-credentials: false
      - uses: aquasecurity/trivy-action@38b337fff0a2f984d5be173c99e3f633438167ec
YAML

expect "third-party action without a commit pin" 1 "uses: 'game-ci/unity-test-runner@v4' is not canonical" <<'YAML'
on: push
jobs:
  scan:
    permissions:
      contents: read
    runs-on: ubuntu-latest
    steps:
      - uses: game-ci/unity-test-runner@v4
YAML

expect "docker run by tag" 1 "docker: container run or create without an @sha256: image" <<'YAML'
on: push
jobs:
  scan:
    permissions:
      contents: read
    runs-on: ubuntu-latest
    steps:
      - run: |
          if ! docker run --rm \
            -e TOKEN \
            snyk/snyk:docker test; then exit 1; fi
YAML

expect "checkout keeps its token" 1 "checkout: actions/checkout without persist-credentials: false" <<'YAML'
on: push
jobs:
  scan:
    permissions:
      contents: read
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1
        with:
          fetch-depth: 0
YAML

expect "mixed-case checkout is refused" 1 "uses: 'Actions/Checkout@3d3c42e5aac5ba805825da76410c181273ba90b1' is not canonical" <<'YAML'
on: push
jobs:
  scan:
    permissions:
      contents: read
    runs-on: ubuntu-latest
    steps:
      - uses: Actions/Checkout@3d3c42e5aac5ba805825da76410c181273ba90b1
YAML

expect "mixed-case SARIF uploader is refused" 1 "is not canonical" <<'YAML'
on: push
jobs:
  scan:
    permissions:
      contents: read
      security-events: write
    runs-on: ubuntu-latest
    steps:
      - uses: Github/CodeQL-Action/upload-sarif@33d7b85da1a04171e211befe2c739303b9a4c066
YAML

expect "indented docker run in if" 1 "docker: container run or create without an @sha256: image" <<'YAML'
on: push
jobs:
  scan:
    permissions:
      contents: read
    runs-on: ubuntu-latest
    steps:
      - run: |
          if true; then
            docker run --rm alpine:3 true
          fi
YAML

expect "indented docker run in for" 1 "docker: container run or create without an @sha256: image" <<'YAML'
on: push
jobs:
  scan:
    permissions:
      contents: read
    runs-on: ubuntu-latest
    steps:
      - run: |
          for i in 1 2; do
            docker run --rm alpine:3 true
          done
YAML

expect "command docker run" 1 "docker: container run or create without an @sha256: image" <<'YAML'
on: push
jobs:
  scan:
    permissions:
      contents: read
    runs-on: ubuntu-latest
    steps:
      - run: |
          command docker run --rm alpine:3 true
YAML

expect "env docker run" 1 "docker: container run or create without an @sha256: image" <<'YAML'
on: push
jobs:
  scan:
    permissions:
      contents: read
    runs-on: ubuntu-latest
    steps:
      - run: |
          env X=1 docker run --rm alpine:3 true
YAML

expect "docker run split by a continuation" 1 "docker: container run or create without an @sha256: image" <<'YAML'
on: push
jobs:
  scan:
    permissions:
      contents: read
    runs-on: ubuntu-latest
    steps:
      - run: |
          docker \
            run --rm alpine:3 true
YAML

expect "checkout as actions/checkout/" 1 "is not canonical" <<'YAML'
on: push
jobs:
  scan:
    permissions:
      contents: read
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout/@3d3c42e5aac5ba805825da76410c181273ba90b1
YAML

expect "checkout as actions/checkout/." 1 "is not canonical" <<'YAML'
on: push
jobs:
  scan:
    permissions:
      contents: read
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout/.@3d3c42e5aac5ba805825da76410c181273ba90b1
YAML

expect "uses: checkout via .." 1 "uses: 'actions/checkout/../checkout@3d3c42e5aac5ba805825da76410c181273ba90b1'" <<'YAML'
on: push
jobs:
  scan:
    permissions:
      contents: read
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout/../checkout@3d3c42e5aac5ba805825da76410c181273ba90b1
YAML

expect "uses: tag pin" 1 "uses: 'actions/checkout@v4'" <<'YAML'
on: push
jobs:
  scan:
    permissions:
      contents: read
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
YAML

expect "uses: local path out of the repo" 1 "local path './../other/.github/actions/x' has an empty" <<'YAML'
on: push
jobs:
  scan:
    permissions:
      contents: read
    runs-on: ubuntu-latest
    steps:
      - uses: ./../other/.github/actions/x
YAML

expect "uses: other owner production" 1 "uses: 'evil/ci-helpers/.github/workflows/x.yml@production'" <<'YAML'
on: push
jobs:
  scan:
    permissions:
      contents: read
    runs-on: ubuntu-latest
    steps:
      - uses: evil/ci-helpers/.github/workflows/x.yml@production
YAML

expect "docker behind env -u" 1 "docker: container run or create" <<'YAML'
on: push
jobs:
  scan:
    permissions:
      contents: read
    runs-on: ubuntu-latest
    steps:
      - run: |
          env -u HOME docker run --rm alpine:3 true
YAML

expect "docker behind command -p" 1 "docker: container run or create" <<'YAML'
on: push
jobs:
  scan:
    permissions:
      contents: read
    runs-on: ubuntu-latest
    steps:
      - run: |
          command -p docker run --rm alpine:3 true
YAML

expect "docker behind sudo -E" 1 "docker: container run or create" <<'YAML'
on: push
jobs:
  scan:
    permissions:
      contents: read
    runs-on: ubuntu-latest
    steps:
      - run: |
          sudo -E docker run --rm alpine:3 true
YAML

expect "docker behind podman" 1 "docker: container run or create" <<'YAML'
on: push
jobs:
  scan:
    permissions:
      contents: read
    runs-on: ubuntu-latest
    steps:
      - run: |
          podman run --rm alpine:3 true
YAML

expect "docker behind docker compose run" 1 "docker: container run or create" <<'YAML'
on: push
jobs:
  scan:
    permissions:
      contents: read
    runs-on: ubuntu-latest
    steps:
      - run: |
          docker compose run app
YAML

expect "docker behind docker create" 1 "docker: container run or create" <<'YAML'
on: push
jobs:
  scan:
    permissions:
      contents: read
    runs-on: ubuntu-latest
    steps:
      - run: |
          x=$(docker create alpine:3)
YAML

expect "docker behind docker container run" 1 "docker: container run or create" <<'YAML'
on: push
jobs:
  scan:
    permissions:
      contents: read
    runs-on: ubuntu-latest
    steps:
      - run: |
          docker container run alpine:3
YAML

expect "secrets: inherit" 1 "secrets: inherit hands every secret" <<'YAML'
on: push
jobs:
  scan:
    permissions:
      contents: read
    uses: ./.github/workflows/other.yml
    secrets: inherit
YAML

expect "a scan workflow calls notify.yml" 1 "notify: a scan workflow calls notify.yml" <<'YAML'
on: push
jobs:
  tell:
    permissions:
      contents: read
    uses: ./.github/workflows/notify.yml
YAML

expect "a scan workflow calls the library's notify.yml" 1 "notify: a scan workflow calls notify.yml" <<'YAML'
on: push
jobs:
  tell:
    permissions:
      contents: read
    uses: nikolareljin/ci-helpers/.github/workflows/notify.yml@production
YAML

expect "another workflow calls notify.yml" 0 "" .github/workflows/build.yml <<'YAML'
on: push
permissions:
  contents: read
jobs:
  tell:
    uses: nikolareljin/ci-helpers/.github/workflows/notify.yml@production
YAML

expect "no permissions block" 1 "permissions: no \`permissions:\` block" <<'YAML'
on: push
jobs:
  scan:
    runs-on: ubuntu-latest
    steps:
      - run: true
YAML

expect "contents: write" 1 "permissions: contents is 'write', not read" <<'YAML'
on: push
jobs:
  scan:
    permissions:
      contents: write
    runs-on: ubuntu-latest
    steps:
      - run: true
YAML

expect "packages: write" 1 "permissions: packages: write is not a scan job's to have" <<'YAML'
on: push
jobs:
  scan:
    permissions:
      contents: read
      packages: write
    runs-on: ubuntu-latest
    steps:
      - run: true
YAML

expect "security-events without an upload" 1 "security-events: write with no SARIF upload step" <<'YAML'
on: push
permissions:
  contents: read
  security-events: write
jobs:
  scan:
    runs-on: ubuntu-latest
    steps:
      - run: true
YAML

expect "a scan action with a tag-only container" 1 "container action image 'docker://ghcr.io/x/scanner:latest' is not pinned" .github/actions/x-scan/action.yml <<'YAML'
name: x
runs:
  using: docker
  image: docker://ghcr.io/x/scanner:latest
YAML

expect "trivy reporting usage" 1 "telemetry: Trivy runs without --disable-telemetry" .github/workflows/build.yml <<'YAML'
on: push
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - run: |
          "$TRIVY_BIN" --cache-dir "$CACHE_DIR" --skip-version-check image \
            --offline-scan "$IMAGE"
YAML

expect "trivy without the version check flag" 1 "telemetry: Trivy runs without --skip-version-check" .github/actions/x-scan/action.yml <<'YAML'
runs:
  using: composite
  steps:
    - shell: bash
      run: |
        if trivy --disable-telemetry fs .; then echo clean; fi
YAML

expect "ci-helpers under another owner" 1 "uses: 'evil/ci-helpers/.github/workflows/x.yml@main' is not" <<'YAML'
on: push
jobs:
  caller:
    permissions:
      contents: read
    uses: evil/ci-helpers/.github/workflows/x.yml@main
YAML

expect "what is allowed stays quiet" 0 "" <<'YAML'
on: push
jobs:
  scan:
    permissions:
      contents: read
      security-events: write
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1
        with:
          persist-credentials: false
      - uses: ./.github/actions/trivy-scan
      - uses: nikolareljin/ci-helpers/.github/actions/gitleaks-scan@0000000000000000000000000000000000000000
      - run: |
          # docker run snyk/snyk:docker was the old form
          docker run --rm ghcr.io/zizmorcore/zizmor@sha256:ecd3ffe6158de1322e05a044ed43749bee12b1dccb7e1a7859bc6ac4b2a1c516 --offline .
          "$TRIVY_BIN" --cache-dir c --disable-telemetry --skip-version-check \
            fs --offline-scan .
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1
        with:
          persist-credentials: "false"
      - uses: nikolareljin/ci-helpers/.github/workflows/x.yml@production
      - uses: github/codeql-action/upload-sarif@33d7b85da1a04171e211befe2c739303b9a4c066
  report:
    needs: scan
    permissions:
      issues: write
    runs-on: ubuntu-latest
    steps:
      - run: true
  caller:
    uses: ./.github/workflows/other.yml
YAML

expect "a workflow that is not a scan is not read" 0 "" .github/workflows/x-scan.yml <<'YAML'
on: push
jobs:
  scan:
    permissions:
      contents: read
    runs-on: ubuntu-latest
    steps:
      - run: true
YAML
cat > "$work/t/.github/workflows/deploy.yml" <<'YAML'
on: push
jobs:
  deploy:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1
      - run: docker run --rm alpine:3 true
YAML
rc=0; python3 "$check" --root "$work/t" > "$work/out" 2>&1 || rc=$?
if [ "$rc" != 0 ]; then echo "FAIL deploy.yml was read as a scan workflow:"; cat "$work/out"; fail=1; fi

# Every other workflow and action: a third-party `uses:` outside
# ALLOWED_ACTIONS is a finding, in a step, in a job that calls a reusable
# workflow, and in a composite action. The replaced actions do not come back.
expect "new third-party action in a build workflow" 1 "uses: 'some/new-action@0000000000000000000000000000000000000000' is not in ALLOWED_ACTIONS" .github/workflows/build.yml <<'YAML'
on: push
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1
      - uses: some/new-action@0000000000000000000000000000000000000000
YAML
# GitHub runs .yaml workflows and action.yaml actions too.
expect "a third-party action in a .yaml workflow" 1 "uses: 'evil/thing@0123456789012345678901234567890123456789' is not" .github/workflows/release.yaml <<'YAML'
on: push
jobs:
  a:
    runs-on: ubuntu-latest
    steps:
      - uses: evil/thing@0123456789012345678901234567890123456789
YAML
expect "a third-party action in an action.yaml" 1 "uses: 'evil/thing@0123456789012345678901234567890123456789' is not" .github/actions/x/action.yaml <<'YAML'
runs:
  using: composite
  steps:
    - uses: evil/thing@0123456789012345678901234567890123456789
YAML
expect "a .yaml scan workflow keeps the scan rules" 1 "secrets: inherit" .github/workflows/x-scan.yaml <<'YAML'
on: push
jobs:
  a:
    uses: ./.github/workflows/other.yml
    secrets: inherit
YAML
expect "the replaced release action in a release workflow" 1 "uses: 'softprops/action-gh-release@8a0cd651e5b2365bd640854a3fa5dfc70e4875f3' is not" .github/workflows/release.yml <<'YAML'
on: push
jobs:
  release:
    runs-on: ubuntu-latest
    steps:
      - uses: softprops/action-gh-release@8a0cd651e5b2365bd640854a3fa5dfc70e4875f3
YAML
expect "the replaced test reporter in a test workflow" 1 "uses: 'dorny/test-reporter@d1b5dff021aa968b288b02285a8bf47471c5928a' is not" .github/workflows/node.yml <<'YAML'
on: push
jobs:
  report:
    runs-on: ubuntu-latest
    steps:
      - uses: dorny/test-reporter@d1b5dff021aa968b288b02285a8bf47471c5928a
YAML
# The pnpm, Rust, Ruby, Godot, Flutter and PHP installers and the cargo cache are
# first-party steps now (corepack, rustup, the tool cache, apt, the official
# release archives at pinned digests, actions/cache), and the Azure signing
# action is used under its new name; the actions they replaced are refused
# in every workflow, scan or not, so none can come back by habit. The
# multi-arch Docker build runs the docker CLI from scripts (binfmt and
# BuildKit images pinned in toolchain-pins.env); the four docker/* actions
# are refused the same way. Unity tests run in the editor image pinned there
# from scripts/unity_test.sh; the action that ran them is refused too.
for gone in pnpm/action-setup@73e46992e05b19abd31f2f3c20e0e7370d762115 \
            game-ci/unity-test-runner@32e57712352b500e17974b245a6dce9e11a73213 \
            dtolnay/rust-toolchain@b725eda525362e7cf34af9a7243cac1e3f01a7ec \
            swatinem/rust-cache@d1527c8f67ef9af357290475d4af4b0fab8f12e0 \
            ruby/setup-ruby@de492cf36cbab201753d720ce4f4e336cd688c94 \
            chickensoft-games/setup-godot@ac93246ea68518a384c1c280a496e5989341f2f6 \
            subosito/flutter-action@1a449444c387b1966244ae4d4f8c696479add0b2 \
            shivammathur/setup-php@eb7c497e18156a6bbabfef1d3a82760b9eda3962 \
            azure/trusted-signing-action@c7ab2a863ab5f9a846ddb8265964877ef296ee82 \
            docker/setup-qemu-action@99012661954931238ded8c8b007157a8430204e1 \
            docker/setup-buildx-action@f87e5991a6d7451dcb8d9637bfbc97413f497069 \
            docker/login-action@8aa5831fb8d48d8f76594c7ddde61ae58019f550 \
            docker/build-push-action@c3c9e263c25d99ce0380d002d59b67737d91b0dc; do
  expect "the replaced $gone in a build workflow" 1 "uses: '$gone' is not" .github/workflows/build.yml <<YAML
on: push
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1
      - uses: $gone
YAML
  expect "the replaced $gone in a scan workflow" 1 "uses: '$gone' is not" <<YAML
on: push
jobs:
  scan:
    permissions:
      contents: read
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1
        with:
          persist-credentials: false
      - uses: $gone
YAML
done
# The QEMU setup is a `docker run` of the binfmt image: pinned by digest it
# passes the docker rule even in a scan workflow; the floating tag does not.
expect "the pinned binfmt run in a scan workflow" 0 "" <<'YAML'
on: push
jobs:
  scan:
    permissions:
      contents: read
    runs-on: ubuntu-latest
    steps:
      - run: docker run --rm --privileged docker.io/tonistiigi/binfmt:qemu-v10.2.3@sha256:400a4873b838d1b89194d982c45e5fb3cda4593fbfd7e08a02e76b03b21166f0 --install all
YAML
expect "the binfmt run by tag in a scan workflow" 1 "docker: container run or create without an @sha256: image" <<'YAML'
on: push
jobs:
  scan:
    permissions:
      contents: read
    runs-on: ubuntu-latest
    steps:
      - run: docker run --rm --privileged docker.io/tonistiigi/binfmt:latest --install all
YAML
# A file-scoped ALLOWED_ACTIONS entry: the Azure signing action runs in
# tauri-release.yml's sign-windows job and nowhere else, not in another job
# of that file, another workflow, a reusable-workflow call or a composite
# action.
azure=azure/artifact-signing-action@c7ab2a863ab5f9a846ddb8265964877ef296ee82
expect "the signing action in its signing job" 0 "" .github/workflows/tauri-release.yml <<YAML
on: push
jobs:
  sign-windows:
    runs-on: windows-latest
    steps:
      - uses: actions/download-artifact@0000000000000000000000000000000000000000
      - uses: $azure
YAML
expect "the signing action in a build job of the same file" 1 "jobs.build-windows.steps[1]: uses: '$azure' is allowed only in .github/workflows/tauri-release.yml job sign-windows" .github/workflows/tauri-release.yml <<YAML
on: push
jobs:
  build-windows:
    runs-on: windows-latest
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1
      - uses: $azure
YAML
expect "a reusable workflow from the signing repository, called as the signing job" 1 "jobs.sign-windows: uses: 'azure/artifact-signing-action/.github/workflows/sign.yml@c7ab2a863ab5f9a846ddb8265964877ef296ee82' is allowed only in" .github/workflows/tauri-release.yml <<YAML
on: push
jobs:
  sign-windows:
    uses: azure/artifact-signing-action/.github/workflows/sign.yml@c7ab2a863ab5f9a846ddb8265964877ef296ee82
YAML
expect "the signing action under a subpath of its repository" 1 "is allowed only in" .github/workflows/tauri-release.yml <<YAML
on: push
jobs:
  sign-windows:
    runs-on: windows-latest
    steps:
      - uses: azure/artifact-signing-action/other@c7ab2a863ab5f9a846ddb8265964877ef296ee82
YAML
expect "the signing action in another workflow" 1 "uses: '$azure' is allowed only in" .github/workflows/build.yml <<YAML
on: push
jobs:
  sign-windows:
    runs-on: windows-latest
    steps:
      - uses: $azure
YAML
expect "the signing action in a composite action" 1 "uses: '$azure' is allowed only in" .github/actions/helper/action.yml <<YAML
name: helper
runs:
  using: composite
  steps:
    - uses: $azure
YAML
expect "the signing action in a scan workflow" 1 "uses: '$azure' is allowed only in" <<YAML
on: push
jobs:
  sign-windows:
    permissions:
      contents: read
    runs-on: windows-latest
    steps:
      - uses: $azure
YAML
# The pattern match is on owner/repo: a path under the action is the action.
expect "the signing action by a subpath" 1 "is allowed only in" .github/workflows/build.yml <<YAML
on: push
jobs:
  sign-windows:
    runs-on: windows-latest
    steps:
      - uses: azure/artifact-signing-action/sub@c7ab2a863ab5f9a846ddb8265964877ef296ee82
YAML
expect "another action of the same owner" 1 "uses: 'azure/login@0000000000000000000000000000000000000000' is not in ALLOWED_ACTIONS" .github/workflows/build.yml <<'YAML'
on: push
jobs:
  sign-windows:
    runs-on: windows-latest
    steps:
      - uses: azure/login@0000000000000000000000000000000000000000
YAML

expect "third-party reusable workflow as a job" 1 "jobs.call: uses: 'some/repo/.github/workflows/x.yml@0000000000000000000000000000000000000000' is not" .github/workflows/build.yml <<'YAML'
on: push
jobs:
  call:
    uses: some/repo/.github/workflows/x.yml@0000000000000000000000000000000000000000
YAML
expect "third-party action inside a composite action" 1 "uses: 'some/new-action@0000000000000000000000000000000000000000' is not" .github/actions/helper/action.yml <<'YAML'
name: helper
runs:
  using: composite
  steps:
    - uses: some/new-action@0000000000000000000000000000000000000000
YAML
expect "unpinned replaced action in a build workflow" 1 "uses: 'shivammathur/setup-php@v2' is not canonical" .github/workflows/build.yml <<'YAML'
on: push
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - uses: shivammathur/setup-php@v2
YAML
for gone in game-ci/unity-test-runner shivammathur/setup-php; do
expect "replaced action $gone in a build workflow" 1 "uses: '$gone@0000000000000000000000000000000000000000' is not in ALLOWED_ACTIONS" .github/workflows/build.yml <<YAML
on: push
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - uses: $gone@0000000000000000000000000000000000000000
YAML
done
expect "allowed actions in a build workflow stay quiet" 0 "" .github/workflows/build.yml <<'YAML'
on: push
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1
      - uses: ./.github/actions/local
      - uses: nikolareljin/ci-helpers/.github/actions/gitleaks-scan@0000000000000000000000000000000000000000
      - run: docker run --rm alpine:3 true
YAML
# No third-party action runs outside ALLOWED_ACTIONS, and the temporary
# kept list is gone. Every ALLOWED_ACTIONS entry carries a reason, and a
# file-scoped one names files and jobs that exist.
python3 - "$root" <<'PY' || fail=1
import glob, re, sys
sys.path.insert(0, sys.argv[1] + "/scripts")
import check_scan_egress as egress
import yaml
used = set()
for path in glob.glob(sys.argv[1] + "/.github/**/*.yml", recursive=True):
    for ref in re.findall(r"^\s*(?:-\s*)?uses:\s*([A-Za-z0-9._/-]+)@", open(path).read(), re.M):
        parts = ref.split("/")
        if len(parts) >= 2 and not egress.allowed_entry("/".join(parts[:2])):
            used.add("/".join(parts[:2]))
used -= {o + "/ci-helpers" for o in egress.LIBRARY_OWNERS}
stale = ["KEPT_THIRD_PARTY"] if hasattr(egress, "KEPT_THIRD_PARTY") else []
missing = sorted(used - egress.TOOLCHAIN_EXCEPTIONS)
bad = []
for pattern, reason, scope in egress.ALLOWED_ACTIONS:
    if not reason.strip():
        bad.append(f"{pattern} has no reason")
    for rel, job in (scope or ()):
        try:
            doc = yaml.safe_load(open(f"{sys.argv[1]}/{rel}"))
        except OSError:
            bad.append(f"{pattern}: {rel} does not exist"); continue
        if job not in (doc.get("jobs") or {}):
            bad.append(f"{pattern}: {rel} has no job {job}")
if stale:
    print("FAIL the temporary kept list is still defined:", ", ".join(stale))
if missing:
    print("FAIL third-party actions in use but not in ALLOWED_ACTIONS:", ", ".join(missing))
for b in bad:
    print("FAIL ALLOWED_ACTIONS:", b)
sys.exit(1 if stale or missing or bad else 0)
PY

# In a fork, the library at the fork's owner is this library.
mkdir -p "$work/f/.github/workflows"
cat > "$work/f/.github/workflows/x-scan.yml" <<'YAML'
on: push
jobs:
  caller:
    permissions:
      contents: read
    uses: someowner/ci-helpers/.github/workflows/x.yml@0000000000000000000000000000000000000000
YAML
rc=0; GITHUB_REPOSITORY_OWNER=SomeOwner python3 "$check" --root "$work/f" > "$work/out" 2>&1 || rc=$?
if [ "$rc" != 0 ]; then echo "FAIL the fork's own ci-helpers was refused:"; cat "$work/out"; fail=1; fi

[ "$fail" = 0 ] && echo "ok: scan-egress check flags each class, holds every workflow to ALLOWED_ACTIONS, passes what is allowed and this tree"
exit "$fail"
