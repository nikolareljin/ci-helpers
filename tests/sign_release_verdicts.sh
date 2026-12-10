#!/usr/bin/env bash
# SCRIPT: sign_release_verdicts.sh
# DESCRIPTION: The steps of .github/workflows/sign-release.yml that decide
#              what is signed, run as written in the workflow: the input
#              check refuses what it must and passes what it must, and the
#              digest step writes one `<sha256>  <name>` line per matching
#              file and refuses a symlink, an unsafe name and an empty match.
#              Then scripts/install_cosign.sh with a stand-in curl: a
#              matching download is installed, a checksum mismatch or a
#              missing pin is refused and leaves nothing behind. Then the
#              permissions: callers of go-release.yml and rust-release.yml
#              get no new one, and only sign-release.yml's attest and cosign
#              jobs hold id-token or attestations.
# USAGE: bash tests/sign_release_verdicts.sh
# ----------------------------------------------------
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
wf="$root/.github/workflows/sign-release.yml"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail=0
bad() { echo "FAIL $*"; fail=1; }

# The run: of one step, by job and step name.
step() {
  python3 - "$wf" "$1" "$2" <<'PY'
import sys, yaml
wf = yaml.safe_load(open(sys.argv[1], encoding="utf-8"))
print(next(s["run"] for s in wf["jobs"][sys.argv[2]]["steps"] if s.get("name") == sys.argv[3]))
PY
}
step check "Check the inputs" > "$work/check.sh"
step attest "Compute the digests" > "$work/digests.sh"

D64="sha256:$(printf '0%.0s' $(seq 64))"

# check_case <name> <want rc> <pattern or ""> VAR=value...
check_case() {
  local name="$1" want="$2" pattern="$3" rc=0
  shift 3
  env -i PATH="$PATH" ARTIFACT_ID= RELEASE_TAG= FILES='*' BUNDLE_NAME=provenance-bundle IMAGE= DIGEST= REGISTRY_USERNAME= \
    "$@" bash "$work/check.sh" > "$work/out" 2>&1 || rc=$?
  if [[ "$rc" != "$want" ]]; then
    bad "check: $name: exit $rc, expected $want"; sed 's/^/     | /' "$work/out"; return 0
  fi
  if [[ -n "$pattern" ]] && ! grep -qF -- "$pattern" "$work/out"; then
    bad "check: $name: no '$pattern' in output"; sed 's/^/     | /' "$work/out"
  fi
}

check_case "an artifact id" 0 "" ARTIFACT_ID=123
check_case "a release tag" 0 "" RELEASE_TAG=v1.2.3
check_case "a refs/tags/ release tag" 0 "" RELEASE_TAG=refs/tags/1.2.3
check_case "an image only" 0 "" IMAGE=ghcr.io/owner/app DIGEST="$D64" REGISTRY_USERNAME=owner
check_case "a registry with a port" 0 "" IMAGE=registry.example.com:5000/team/app DIGEST="$D64" REGISTRY_USERNAME=u ARTIFACT_ID=1
check_case "nothing to sign" 1 "nothing to sign"
check_case "both sources" 1 "not both" ARTIFACT_ID=1 RELEASE_TAG=v1
check_case "a non-numeric artifact id" 1 "is not a number" ARTIFACT_ID=abc
check_case "a tag with .." 1 "is not a tag name" RELEASE_TAG=v1..2
check_case "a tag with a space" 1 "is not a tag name" "RELEASE_TAG=v1 2"
check_case "an absolute glob" 1 "must be one relative glob" ARTIFACT_ID=1 FILES=/etc/passwd
check_case "a glob with .." 1 "must be one relative glob" ARTIFACT_ID=1 FILES=../x
check_case "a glob with a space" 1 "must be one relative glob" ARTIFACT_ID=1 "FILES=a b"
check_case "an empty glob" 1 "must be one relative glob" ARTIFACT_ID=1 FILES=
check_case "a bundle name with a slash" 1 "bundle_artifact_name" ARTIFACT_ID=1 BUNDLE_NAME=a/b
check_case "an image with a tag" 1 "without tag or digest" IMAGE=ghcr.io/owner/app:1.0 DIGEST="$D64" REGISTRY_USERNAME=u
check_case "an image with a digest" 1 "without tag or digest" IMAGE="ghcr.io/owner/app@$D64" DIGEST="$D64" REGISTRY_USERNAME=u
check_case "an image with no registry" 1 "without tag or digest" IMAGE=app DIGEST="$D64" REGISTRY_USERNAME=u
# Docker Hub short form: the login would go to a "registry" named owner.
check_case "an image with no registry host" 1 "without tag or digest" IMAGE=owner/app DIGEST="$D64" REGISTRY_USERNAME=u
check_case "a localhost registry" 0 "" IMAGE=localhost:5000/app DIGEST="$D64" REGISTRY_USERNAME=u
check_case "an upper-case image" 1 "without tag or digest" IMAGE=ghcr.io/Owner/app DIGEST="$D64" REGISTRY_USERNAME=u
check_case "a short digest" 1 "is not sha256" IMAGE=ghcr.io/owner/app DIGEST=sha256:abc REGISTRY_USERNAME=u
check_case "a digest without an image" 1 "without tag or digest" ARTIFACT_ID=1 DIGEST="$D64"
check_case "an image with no user" 1 "needs registry_username" IMAGE=ghcr.io/owner/app DIGEST="$D64"

# digest_case <name> <want rc> <pattern or ""> <glob> ; files in $work/rt/sign-release-in
digest_case() {
  local name="$1" want="$2" pattern="$3" glob="$4" rc=0
  : > "$work/rt/out" ; : > "$work/rt/summary"
  env -i PATH="$PATH" RUNNER_TEMP="$work/rt" FILES="$glob" GITHUB_OUTPUT="$work/rt/out" GITHUB_STEP_SUMMARY="$work/rt/summary" \
    bash "$work/digests.sh" > "$work/out" 2>&1 || rc=$?
  if [[ "$rc" != "$want" ]]; then
    bad "digests: $name: exit $rc, expected $want"; sed 's/^/     | /' "$work/out"; return 0
  fi
  if [[ -n "$pattern" ]] && ! grep -qF -- "$pattern" "$work/out"; then
    bad "digests: $name: no '$pattern' in output"; sed 's/^/     | /' "$work/out"
  fi
}
fresh_in() { rm -rf "$work/rt"; mkdir -p "$work/rt/sign-release-in/sub"; }
sha() { python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$1"; }

fresh_in
printf 'a\n' > "$work/rt/sign-release-in/app-linux-amd64"
printf 'b\n' > "$work/rt/sign-release-in/sub/app.exe"
printf 'c\n' > "$work/rt/sign-release-in/notes.md"
digest_case "every file" 0 "" '*'
want="$(printf '%s  %s\n%s  %s\n%s  %s\n' \
  "$(sha "$work/rt/sign-release-in/app-linux-amd64")" app-linux-amd64 \
  "$(sha "$work/rt/sign-release-in/notes.md")" notes.md \
  "$(sha "$work/rt/sign-release-in/sub/app.exe")" sub/app.exe)"
[[ "$(cat "$work/rt/sign-release-subjects.txt")" == "$want" ]] \
  || bad "digests: every file: subjects are '$(cat "$work/rt/sign-release-subjects.txt")', expected '$want'"
grep -qx 'count=3' "$work/rt/out" || bad "digests: every file: no count=3 in GITHUB_OUTPUT"

printf '{}\n' > "$work/rt/sign-release-in/provenance.sigstore.json"
digest_case "a bundle is skipped" 0 "" '*'
grep -q 'sigstore' "$work/rt/sign-release-subjects.txt" && bad "digests: a bundle is skipped: provenance.sigstore.json was attested"
grep -qx 'count=3' "$work/rt/out" || bad "digests: a bundle is skipped: no count=3 in GITHUB_OUTPUT"

digest_case "one glob" 0 "" 'app-*'
grep -qx 'count=1' "$work/rt/out" || bad "digests: one glob: no count=1 in GITHUB_OUTPUT"
grep -q '  app-linux-amd64$' "$work/rt/sign-release-subjects.txt" || bad "digests: one glob: app-linux-amd64 not attested"

digest_case "no match" 1 "no file matches" 'nothing-*'

fresh_in
printf 'a\n' > "$work/rt/sign-release-in/app"
ln -s app "$work/rt/sign-release-in/link"
digest_case "a symlink" 1 "is a symlink" '*'

fresh_in
printf 'a\n' > "$work/rt/sign-release-in/app one"
digest_case "a name with a space" 1 "holds a character outside" '*'

rm -rf "$work/rt"; mkdir -p "$work/rt"
digest_case "nothing downloaded" 1 "nothing was downloaded" '*'

# install_cosign.sh with a stand-in curl that writes a fixed file.
mkdir -p "$work/bin"
cat > "$work/bin/curl" <<'SH'
#!/bin/sh
out=
while [ $# -gt 0 ]; do
  if [ "$1" = "-o" ]; then out="$2"; shift; fi
  shift
done
printf 'fake cosign\n' > "$out"
SH
chmod +x "$work/bin/curl"
fake_sum="$(printf 'fake cosign\n' | python3 -c 'import hashlib,sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())')"
case "$(uname -s)" in Linux) kos=LINUX ;; Darwin) kos=DARWIN ;; *) kos=OTHER ;; esac
case "$(uname -m)" in x86_64|amd64) karch=AMD64 ;; aarch64|arm64) karch=ARM64 ;; *) karch=OTHER ;; esac

# install_case <name> <want rc> <pattern> <pins file content>
install_case() {
  local name="$1" want="$2" pattern="$3" rc=0
  printf '%s\n' "$4" > "$work/pins.env"
  rm -rf "$work/irt"; mkdir -p "$work/irt"
  env -i PATH="$work/bin:/usr/bin:/bin" TOOLCHAIN_PINS="$work/pins.env" RUNNER_TEMP="$work/irt" \
    bash "$root/scripts/install_cosign.sh" > "$work/out" 2>&1 || rc=$?
  if [[ "$rc" != "$want" ]]; then
    bad "install: $name: exit $rc, expected $want"; sed 's/^/     | /' "$work/out"; return 0
  fi
  if ! grep -qF -- "$pattern" "$work/out"; then
    bad "install: $name: no '$pattern' in output"; sed 's/^/     | /' "$work/out"
  fi
  if [[ "$want" != 0 && -n "$(ls -A "$work/irt")" ]]; then
    bad "install: $name: left $(ls -A "$work/irt") behind"
  fi
}
if [[ "$kos" != OTHER && "$karch" != OTHER ]]; then
  install_case "a matching download" 0 "version=9.8.7" "COSIGN_VERSION=9.8.7
COSIGN_SHA256_${kos}_${karch}=${fake_sum}"
  installed="$(sed -n 's/^cosign=//p' "$work/out")"
  [[ -x "$installed" ]] || bad "install: a matching download: '$installed' is not executable"
  install_case "a checksum mismatch" 1 "checksum mismatch" "COSIGN_VERSION=9.8.7
COSIGN_SHA256_${kos}_${karch}=$(printf '1%.0s' $(seq 64))"
  install_case "no pin for the platform" 2 "no sha256 pinned" "COSIGN_VERSION=9.8.7"
  install_case "a bad version" 2 "not X.Y.Z" "COSIGN_VERSION=latest
COSIGN_SHA256_${kos}_${karch}=${fake_sum}"
else
  echo "SKIP install cases: no cosign pin for $(uname -s) $(uname -m)"
fi

# Permissions. A caller of go-release.yml or rust-release.yml that grants
# contents: write must still be enough; only sign-release.yml asks for
# id-token or attestations, and only in the jobs that use them.
python3 - "$root" > "$work/perm" 2>&1 <<'PY' || bad "permissions: $(cat "$work/perm")"
import sys, yaml, pathlib
root = pathlib.Path(sys.argv[1])
errs = []
def jobs(name):
    return yaml.safe_load((root / ".github/workflows" / name).read_text())["jobs"]
for name in ("go-release.yml", "rust-release.yml"):
    for jid, job in jobs(name).items():
        for scope, level in (job.get("permissions") or {}).items():
            if scope != "contents" and level != "none":
                errs.append(f"{name} job {jid} asks for {scope}: {level}")
want = {
    "check": {},
    "attest": {"contents": "read", "id-token": "write", "attestations": "write"},
    "cosign": {"contents": "read", "id-token": "write"},
}
got = {jid: job.get("permissions") for jid, job in jobs("sign-release.yml").items()}
if got != want:
    errs.append(f"sign-release.yml permissions are {got}, expected {want}")
if errs:
    sys.exit("\n".join(errs))
PY

if [[ "$fail" != 0 ]]; then
  exit 1
fi
echo "ok: sign-release.yml check and digest steps, install_cosign.sh and the permissions"
