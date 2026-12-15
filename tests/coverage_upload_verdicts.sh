#!/usr/bin/env bash
# SCRIPT: coverage_upload_verdicts.sh
# DESCRIPTION: coverage-upload.yml, scripts/install_codecov.sh and
#              scripts/codecov_upload.sh.
#              The wiring: a gate with no permissions and an upload job with
#              `contents: read`, one optional secret read by one step that
#              dry_run skips, no expression in a run script, no action but
#              checkout and download-artifact, the CLI pinned by version
#              and sha256.
#              The gate step, as written: no token passes with a notice and
#              run=false; a dry run needs no token.
#              install: the binary is the pinned release's, checked against
#              the pinned sha256 before it is executable; a mismatch leaves
#              nothing; an OS, an architecture or a pin it does not know is
#              refused before any download.
#              plan: the paths, flags and settings an upload refuses, with
#              the CLI started for `--version` only and never with the
#              token.
#              upload with a stand-in CLI: a missing token is refused before
#              the CLI starts; the CLI gets the token in its environment and
#              not in its arguments, each path and flag as one argument, a
#              private HOME that is gone afterwards and an empty directory;
#              a failed upload passes with a warning unless fail_on_error.
#              The workflow's plan and upload steps, as written, through
#              the isolate step's copy of the library and the clean
#              environment.
#              Codecov is never contacted and nothing is downloaded.
# USAGE: bash tests/coverage_upload_verdicts.sh
# NEEDS: python3 with PyYAML.
# ----------------------------------------------------
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
script="$root/scripts/codecov_upload.sh"
installer="$root/scripts/install_codecov.sh"
workflow="$root/.github/workflows/coverage-upload.yml"
pins="$root/toolchain-pins.env"
work="$(mktemp -d)"
work="$(cd "$work" && pwd -P)"
trap 'chmod -R u+w "$work" 2>/dev/null || true; rm -rf "$work"' EXIT
fail=0
bad() { echo "FAIL $*"; fail=1; }
show() { sed 's/^/     | /' "$work/$1.log"; }
out() { sed -n "s/^$2=//p" "$work/$1.out" | tail -n 1; }
sha() { if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi; }

command -v python3 >/dev/null 2>&1 || { echo "FAIL premise: python3 is not installed" >&2; exit 1; }
for f in "$script" "$installer" "$workflow"; do
  [[ -f "$f" ]] || { echo "FAIL premise: ${f#"$root"/} does not exist" >&2; exit 1; }
done

# What tests/deploy_script_env.py requires of a script: it unsets every
# function it inherited, then its own names, before anything else.
python3 "$root/tests/deploy_script_env.py" "$script" > /dev/null || exit 1
python3 "$root/tests/deploy_script_env.py" "$installer" > /dev/null || exit 1
fn_env=()  # fn_setup fills it
# shellcheck source=/dev/null
. "$root/tests/deploy_env_cases.sh"

# ---------------------------------------------------------------- the wiring
if python3 - "$root" "$work/gate.sh" "$work" <<'PY'
import re
import sys

import yaml

root, gate_out, work = sys.argv[1:4]
text = open(f"{root}/.github/workflows/coverage-upload.yml").read()
doc = yaml.safe_load(text)
call = (doc.get(True) or doc.get("on"))["workflow_call"]
jobs = doc["jobs"]
errs = []

def step(job, name):
    return next(s for s in job["steps"] if s.get("name") == name)

inputs = call["inputs"]
if set(inputs) != {"artifact_name", "files", "flags", "name", "fail_on_error", "dry_run", "runner", "timeout_minutes"}:
    errs.append(f"unexpected inputs: {sorted(inputs)}")
if inputs["artifact_name"].get("required") is not True:
    errs.append("artifact_name is required")
for name in ("fail_on_error", "dry_run"):
    if inputs[name].get("default") is not False or inputs[name].get("type") != "boolean":
        errs.append(f"{name} is a boolean that defaults to false")
for name in ("files", "flags", "name"):
    if inputs[name].get("default") != "" or inputs[name].get("type") != "string":
        errs.append(f"{name} is a string that defaults to empty")
if call["secrets"] != {"codecov_token": call["secrets"]["codecov_token"]} or call["secrets"]["codecov_token"].get("required") is not False:
    errs.append("one secret, codecov_token, not required: a fork has none")
if any(k.lower().endswith(("token", "secret", "password")) for k in inputs):
    errs.append("the token is a secret, never an input")

if set(jobs) != {"gate", "upload"}:
    errs.append(f"unexpected jobs: {sorted(jobs)}")
gate, upload = jobs["gate"], jobs["upload"]
if gate.get("permissions") != {}:
    errs.append("the gate job has no permissions")
if upload.get("permissions") != {"contents": "read"}:
    errs.append("the upload job has contents: read and nothing else")
if "permissions" in doc:
    errs.append("permissions are per job")
if upload.get("needs") != "gate" or upload.get("if") != "${{ needs.gate.outputs.run == 'true' }}":
    errs.append("the upload job runs only when the gate says so")
if "environment" in upload or "environment" in gate:
    errs.append("no job names an environment")

# The secret: `!= ''` in the gate, and the value in one step's env.
uses = re.findall(r"\$\{\{[^}]*secrets\.[^}]*\}\}", text)
if sorted(uses) != ["${{ secrets.codecov_token != '' }}", "${{ secrets.codecov_token }}"]:
    errs.append(f"the secret is read twice, once as a boolean: {uses}")
gstep = step(gate, "Check the settings and whether a token was passed")
if gstep["env"] != {"ARTIFACT_NAME": "${{ inputs.artifact_name }}", "DRY_RUN": "${{ inputs.dry_run }}",
                    "HAVE_TOKEN": "${{ secrets.codecov_token != '' }}"}:
    errs.append("the gate step reads artifact_name, dry_run and whether a token exists")
open(gate_out, "w").write(gstep["run"])

names = [s.get("name") for s in upload["steps"]]
want = ["Check out ci-helpers scripts", "Isolate ci-helpers scripts", "Download the coverage artifact",
        "Install the Codecov CLI", "Check the coverage files and the settings", "Upload to Codecov",
        "Release ci-helpers library copy"]
if names != want:
    errs.append(f"upload steps are {names}")
else:
    co, iso, dl, install, plan, up, _ = upload["steps"]
    # The run scripts and the env keys of the steps, for the last section.
    for label, s in (("isolate", iso), ("wplan", plan), ("wupload", up)):
        open(f"{work}/{label}.sh", "w").write(s["run"])
        open(f"{work}/{label}.env", "w").write("".join(f"{k}\n" for k in s["env"]))
    if co["with"].get("repository") != "${{ job.workflow_repository }}" or co["with"].get("ref") != "${{ job.workflow_sha }}" \
            or co["with"].get("persist-credentials") is not False:
        errs.append("the one checkout is the library's, at the workflow's commit, without credentials")
    if dl["with"] != {"name": "${{ inputs.artifact_name }}", "path": "${{ runner.temp }}/coverage-upload-in"}:
        errs.append("the artifact is downloaded by name into runner.temp, from this run only")
    for s in upload["steps"]:
        has = "secrets." in str(s)
        if has != (s is up):
            errs.append(f"step {s.get('name')}: only the upload step names the secret")
    if up.get("if") != "${{ !inputs.dry_run }}":
        errs.append("a dry run skips the step with the secret")
    for s in (install, plan):
        if "if" in s:
            errs.append(f"{s['name']} runs in every run, a dry run included")
    if not install["run"].rstrip().endswith('. "$run_lib/scripts/lib_path.sh" secret\nexport TOOLCHAIN_PINS="$run_lib/toolchain-pins.env"\n/bin/bash "$run_lib/scripts/install_codecov.sh"\nCI_HELPERS_RUN\n)"'):
        errs.append("the install step runs install_codecov.sh from the checked copy with the copy's pins file, on the system PATH only")
    if not plan["run"].rstrip().endswith('. "$run_lib/scripts/lib_path.sh" secret\n/bin/bash "$run_lib/scripts/codecov_upload.sh" plan\nCI_HELPERS_RUN\n)"'):
        errs.append("the plan step runs codecov_upload.sh plan from the checked copy, on the system PATH only")
    if not up["run"].rstrip().endswith('. "$run_lib/scripts/lib_path.sh" secret\n/bin/bash "$run_lib/scripts/codecov_upload.sh" upload\nCI_HELPERS_RUN\n)"'):
        errs.append("the upload step runs codecov_upload.sh upload from the checked copy, on the secret PATH")
    env = up["env"]
    for key, value in (("CODECOV_TOKEN", "${{ secrets.codecov_token }}"), ("COVERAGE_FILES", "${{ inputs.files }}"),
                       ("COVERAGE_FLAGS", "${{ inputs.flags }}"), ("COVERAGE_NAME", "${{ inputs.name }}"),
                       ("FAIL_ON_ERROR", "${{ inputs.fail_on_error }}"),
                       ("COVERAGE_DIR", "${{ runner.temp }}/coverage-upload-in"),
                       ("COMMIT_SHA", "${{ github.event.pull_request.head.sha || github.sha }}"),
                       ("REPO_SLUG", "${{ github.repository }}"),
                       ("CODECOV", "${{ steps.codecov.outputs.codecov }}"),
                       ("CODECOV_VERSION", "${{ steps.codecov.outputs.version }}")):
        if env.get(key) != value:
            errs.append(f"the upload step's {key} is {env.get(key)!r}")
    # Every name the script reads reaches it: the two env lines list them.
    for s, extra in ((plan, ()), (up, ("FAIL_ON_ERROR", "CODECOV_TOKEN"))):
        line = next(l for l in s["run"].splitlines() if l.lstrip().startswith("exec /usr/bin/env"))
        for key in [k for k in s["env"] if s["env"][k] != ""]:
            if not re.search(rf"(?<![A-Z_]){key}(?![A-Z_])", line):
                errs.append(f"{s['name']}: {key} is in env but is not passed on to the script")
        if "CODECOV_TOKEN" in line and s is plan:
            errs.append("the plan step passes the token on")
    if "CODECOV_TOKEN" in plan["env"] or "CODECOV_TOKEN" in install["env"]:
        errs.append("a step before the upload holds the token")

for job in jobs.values():
    for s in job["steps"]:
        if "${{" in s.get("run", ""):
            errs.append(f"step {s.get('name')}: an expression in a run script")
        u = s.get("uses", "")
        if u and not re.fullmatch(r"actions/(checkout|download-artifact)@[0-9a-f]{40}", u):
            errs.append(f"step {s.get('name')}: uses {u}")
if re.search(r"codecov/codecov-action|uploader\.codecov\.io|codecov\.io/bash", text):
    errs.append("the workflow names the Codecov action or an install script")

# The pins, and nothing but the pins.
pins = dict(l.split("=", 1) for l in open(f"{root}/toolchain-pins.env").read().splitlines() if l.startswith("CODECOV_CLI_"))
if not re.fullmatch(r"\d+\.\d+\.\d+", pins.get("CODECOV_CLI_VERSION", "")):
    errs.append("toolchain-pins.env has no CODECOV_CLI_VERSION X.Y.Z")
keys = ("LINUX_X86_64", "MACOS")
for key in keys:
    if not re.fullmatch(r"[0-9a-f]{64}", pins.get(f"CODECOV_CLI_SHA256_{key}", "")):
        errs.append(f"toolchain-pins.env has no sha256 in CODECOV_CLI_SHA256_{key}")
if len({pins.get(f"CODECOV_CLI_SHA256_{k}") for k in keys}) != 2:
    errs.append("the two Codecov CLI digests are not two different values")
# Linux arm64 has no SHA256SUM signed by Codecov: no pin, and no claim of it.
if "CODECOV_CLI_SHA256_LINUX_ARM64" in pins:
    errs.append("toolchain-pins.env pins Linux arm64, which has no signed SHA256SUM")
if re.search(r"arm64", text):
    errs.append("coverage-upload.yml names arm64, which is not supported")
inst = open(f"{root}/scripts/install_codecov.sh").read()
up_sh = open(f"{root}/scripts/codecov_upload.sh").read()
if re.search(r"SHA256SUM|releases/latest|cli\.codecov\.io|[0-9a-f]{64}", inst):
    errs.append("install_codecov.sh fetches a checksums file or a latest release, or holds a digest of its own")
if re.search(r"--token|(?<![A-Za-z])-t[ =]", "\n".join(l for l in up_sh.splitlines() if not l.lstrip().startswith("#"))):
    errs.append("codecov_upload.sh passes the token as an argument")
for flag in ("--disable-search", "--plugin=noop", "--fail-on-error", "--disable-telem"):
    if flag not in up_sh:
        errs.append(f"codecov_upload.sh does not pass {flag}")

for e in errs:
    print(f"FAIL wiring: {e}")
sys.exit(1 if errs else 0)
PY
then echo "ok   wiring: gate without permissions, one optional secret in one step, CLI pinned by sha256"
else fail=1
fi

# ------------------------------------------------------------------ the gate
gate() {  # gate <id> <artifact> <dry_run> <have_token>
  rc=0
  env -i PATH="$PATH" GITHUB_OUTPUT="$work/$1.out" ARTIFACT_NAME="$2" DRY_RUN="$3" HAVE_TOKEN="$4" \
    bash "$work/gate.sh" > "$work/$1.log" 2>&1 || rc=$?
}
if [[ -s "$work/gate.sh" ]]; then
  : > "$work/g1.out"; gate g1 coverage false false
  if [[ "$rc" == 0 && "$(out g1 run)" == false ]] && grep -q '^::notice::no codecov_token' "$work/g1.log"; then
    echo "ok   gate: no token (a fork pull request) passes with a notice and run=false"
  else bad "gate with no token: exit $rc, run '$(out g1 run)'"; show g1; fi
  : > "$work/g2.out"; gate g2 coverage false true
  [[ "$rc" == 0 && "$(out g2 run)" == true ]] && echo "ok   gate: a token gives run=true" || { bad "gate with a token: exit $rc"; show g2; }
  : > "$work/g3.out"; gate g3 coverage true false
  [[ "$rc" == 0 && "$(out g3 run)" == true ]] && echo "ok   gate: a dry run needs no token" || { bad "gate dry run: exit $rc"; show g3; }
  for name in '' '../x' 'a b' '-x' 'a$(id)' "$(printf 'a\nb')"; do
    : > "$work/g4.out"; gate g4 "$name" false true
    [[ "$rc" != 0 && -z "$(out g4 run)" ]] || bad "gate took artifact_name '$name'"
  done
  echo "ok   gate: an artifact_name that is not a plain name is refused"
else
  bad "the gate step's script was not read"
fi

# ---------------------------------------------------------------- the install
# curl and uname stubbed: the download is a stand-in binary, and the pins
# file is a copy that holds its digest.
mkdir -p "$work/bin"
printf '#!/bin/sh\necho "codecovcli, version 9.9.9"\n' > "$work/fake-cli"
fake_sha="$(sha < "$work/fake-cli" | cut -d' ' -f1)"
cat > "$work/bin/curl" <<'SH'
#!/bin/sh
# Records each URL and its own environment; serves the stand-in for -o.
out=""; url=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    --proto|--proto-redir|--retry|--retry-delay) shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
echo "$url" >> "$CALLS"
/usr/bin/env > "$CALLS.env"
cp "$FAKE" "$out"
SH
# shellcheck disable=SC2016 # $1 belongs to the stub
printf '#!/bin/sh\ncase "$1" in -s) echo "$STUB_OS" ;; -m) echo "$STUB_ARCH" ;; esac\n' > "$work/bin/uname"
chmod +x "$work/bin/curl" "$work/bin/uname"
real_path="$work/bin:$PATH"
write_pins() {  # write_pins <sha for every platform>
  printf 'CODECOV_CLI_VERSION=9.9.9\nCODECOV_CLI_SHA256_LINUX_X86_64=%s\nCODECOV_CLI_SHA256_MACOS=%s\n' \
    "$1" "$1" > "$work/pins.env"
}
install() {  # install <id> [NAME=value ...]; STUB_OS and STUB_ARCH from the caller
  local id="$1"; shift
  rm -rf "$work/rt"; mkdir "$work/rt"
  : > "$work/calls"; : > "$work/$id.out"; rm -f "$work/calls.env"
  rc=0
  env -i PATH="$real_path" CALLS="$work/calls" FAKE="$work/fake-cli" STUB_OS="${STUB_OS:-Linux}" STUB_ARCH="${STUB_ARCH:-x86_64}" \
    RUNNER_TEMP="$work/rt" GITHUB_OUTPUT="$work/$id.out" TOOLCHAIN_PINS="$work/pins.env" "$@" \
    /bin/bash "$installer" > "$work/$id.log" 2>&1 || rc=$?
}

# A download that is not the pinned binary: refused, and nothing is left.
write_pins "$(printf '%064d' 0)"
install i1
if [[ "$rc" == 1 ]] && grep -q 'checksum mismatch for codecovcli_linux' "$work/i1.log" && [[ -z "$(out i1 codecov)" ]] \
    && [[ -z "$(find "$work/rt" -mindepth 1 -print -quit)" ]]; then
  echo "ok   install: a download with another sha256 is refused, nothing is left and no path is reported"
else bad "install with a bad checksum: exit $rc, left: $(find "$work/rt" -mindepth 1 | tr '\n' ' ')"; show i1; fi
grep -q -x 'https://github.com/codecov/codecov-cli/releases/download/v9.9.9/codecovcli_linux' "$work/calls" \
  || bad "install: unexpected download: $(tr '\n' ' ' < "$work/calls")"
[[ "$(wc -l < "$work/calls")" -eq 1 ]] || bad "install fetched more than the binary: $(tr '\n' ' ' < "$work/calls")"

# The real pins against the stand-in: the pinned digests are what is checked.
cp "$pins" "$work/pins.env"
install i2
[[ "$rc" == 1 ]] && grep -q 'checksum mismatch' "$work/i2.log" \
  && echo "ok   install: the stand-in is refused against the digests in toolchain-pins.env" \
  || { bad "install with the repository's pins took a stand-in binary: exit $rc"; show i2; }

write_pins "$fake_sha"
install i3
cli="$(out i3 codecov)"
if [[ "$rc" == 0 && "$cli" == "$work/rt/"*/bin/codecov && -x "$cli" && ! -L "$cli" && "$(out i3 version)" == 9.9.9 ]] \
    && [[ "$(sha < "$cli" | cut -d' ' -f1)" == "$fake_sha" ]]; then
  echo "ok   install: the pinned binary is installed in a private directory and reported"
else bad "install of the pinned binary: exit $rc, codecov '$cli'"; show i3; fi

for arch in aarch64 arm64; do
  STUB_ARCH="$arch" install i4
  [[ "$rc" == 2 && ! -s "$work/calls" ]] && grep -q 'no signed checksum file' "$work/i4.log" \
    || { bad "install on Linux $arch: exit $rc, downloads: $(tr '\n' ' ' < "$work/calls")"; show i4; }
done
echo "ok   install: Linux arm64 (no signed checksum file) is refused before any download"
STUB_OS=Darwin STUB_ARCH=arm64 install i5
grep -q -x '.*/v9.9.9/codecovcli_macos' "$work/calls" && [[ "$rc" == 0 ]] || { bad "install on macOS arm64: exit $rc, $(tr '\n' ' ' < "$work/calls")"; show i5; }
STUB_OS=Darwin STUB_ARCH=x86_64 install i6
grep -q -x '.*/v9.9.9/codecovcli_macos' "$work/calls" && [[ "$rc" == 0 ]] || { bad "install on macOS x86_64: exit $rc"; show i6; }
echo "ok   install: macOS takes its own asset"

for pair in "MINGW64_NT-10.0 x86_64" "Linux riscv64" "FreeBSD x86_64"; do
  STUB_OS="${pair% *}" STUB_ARCH="${pair#* }" install i7
  [[ "$rc" == 2 && ! -s "$work/calls" ]] || { bad "install on $pair: exit $rc, downloads: $(tr '\n' ' ' < "$work/calls")"; show i7; }
done
echo "ok   install: an OS or architecture without a pin is refused before any download"

printf 'CODECOV_CLI_VERSION=9.9.9\nCODECOV_CLI_SHA256_LINUX_X86_64=abc\n' > "$work/pins.env"
install i8
[[ "$rc" == 2 && ! -s "$work/calls" ]] && grep -q 'no sha256 pinned' "$work/i8.log" || { bad "install with a malformed pin: exit $rc"; show i8; }
printf 'CODECOV_CLI_VERSION=latest\n' > "$work/pins.env"
install i9
[[ "$rc" == 2 && ! -s "$work/calls" ]] || { bad "install with version 'latest': exit $rc"; show i9; }
install i10 TOOLCHAIN_PINS="$work/absent"
[[ "$rc" == 2 && ! -s "$work/calls" ]] || { bad "install without a pins file: exit $rc"; show i10; }
echo "ok   install: a missing or malformed pin, version or pins file is refused before any download"

# ------------------------------------------------------- the plan and upload
# A stand-in CLI. It records how it was started in $work/calls.*.
cat > "$work/cli" <<SH
#!/bin/bash
rec="$work/calls"
if [[ "\${1:-}" == --version ]]; then
  /usr/bin/env > "\$rec.version-env"
  echo "codecovcli, version \$(cat "$work/cli.version")"
  exit 0
fi
printf '%s\n' "\$@" > "\$rec.args"
/usr/bin/env > "\$rec.env"
pwd -P > "\$rec.cwd"
ls -A . > "\$rec.cwd-list"
echo "\$HOME" > "\$rec.home"
ls -A "\$HOME" > "\$rec.home-list"
[[ -t 0 ]] && echo tty > "\$rec.stdin" || echo notty > "\$rec.stdin"
exit "\$(cat "$work/cli.rc")"
SH
chmod 755 "$work/cli"
echo 9.9.9 > "$work/cli.version"; echo 0 > "$work/cli.rc"
token="cov-token-0123456789abcdef"
sha40="0123456789abcdef0123456789abcdef01234567"

fresh_cov() {
  rm -rf "$work/cov"; mkdir -p "$work/cov/sub_dir"
  echo '<coverage/>' > "$work/cov/coverage.xml"
  echo 'TN:' > "$work/cov/sub_dir/lcov.info"
}
run() {  # run <id> <plan|upload> [NAME=value ...]
  local id="$1" mode="$2"; shift 2
  rm -rf "$work/rt"; mkdir "$work/rt"
  rm -f "$work"/calls.*; : > "$work/$id.out"; : > "$work/$id.summary"
  rc=0
  env -i PATH="$real_path" RUNNER_TEMP="$work/rt" GITHUB_OUTPUT="$work/$id.out" GITHUB_STEP_SUMMARY="$work/$id.summary" \
    COVERAGE_DIR="$work/cov" COVERAGE_FILES="" COVERAGE_FLAGS="" COVERAGE_NAME="" \
    COMMIT_SHA="$sha40" REPO_SLUG="octo-org/demo.repo" BRANCH_NAME="feature/x" PR_NUMBER="" BUILD_ID="42" \
    BUILD_URL="https://github.com/octo-org/demo.repo/actions/runs/42" \
    CODECOV="$work/cli" CODECOV_VERSION="9.9.9" "$@" \
    /bin/bash "$script" "$mode" > "$work/$id.log" 2>&1 || rc=$?
}
refused() {  # refused <label> <text in the log> <plan|upload> [NAME=value ...]
  local label="$1" text="$2" mode="$3"; shift 3
  run r "$mode" "$@"
  if [[ "$rc" != 1 ]]; then bad "$label: exit $rc, expected 1"; show r
  elif ! grep -q -F -- "$text" "$work/r.log"; then bad "$label: the refusal does not say '$text'"; show r
  elif [[ -e "$work/calls.args" ]]; then bad "$label: the CLI was started for an upload"
  elif grep -q -F "$token" "$work/r.log" "$work/r.out" "$work/r.summary"; then bad "$label: the token is in the output"
  else echo "ok   refused: $label"; fi
}

# plan: nothing is sent, and the token never reaches the CLI.
fresh_cov
run p1 plan CODECOV_TOKEN="$token"
if [[ "$rc" == 0 && "$(out p1 files)" == 2 && "$(out p1 uploaded)" == false && ! -e "$work/calls.args" ]] \
    && ! grep -q -F "$token" "$work/calls.version-env" "$work/p1.log" "$work/p1.summary" \
    && [[ -z "$(find "$work/rt" -mindepth 1 -print -quit)" ]]; then
  echo "ok   plan: both files of the artifact are counted, nothing is sent, the token does not reach the CLI"
else bad "plan: exit $rc, files '$(out p1 files)'"; show p1; fi

refused "a path that is absolute" "is absolute" plan COVERAGE_FILES="/etc/passwd"
refused "a path with .." "holds '..'" plan COVERAGE_FILES="sub_dir/../../cli"
refused "a path that starts with -" "starts with '-'" plan COVERAGE_FILES="--coverage.xml"
refused "a path that is an option" "letters, digits" plan COVERAGE_FILES="--token=x"
refused "a path that is not in the artifact" "is not a file in the artifact" plan COVERAGE_FILES="coverage.xml,absent.xml"
refused "a glob" "letters, digits, '.', '_', '/' and '-'" plan COVERAGE_FILES="*.xml"
refused "a path that is shell text" "letters, digits, '.', '_', '/' and '-'" plan COVERAGE_FILES='$(touch '"$work"'/pwned)'
[[ ! -e "$work/pwned" ]] || bad "a path in files was run as shell"
refused "a directory" "is not a file in the artifact" plan COVERAGE_FILES="sub_dir"
refused "a path with a backslash" "letters, digits, '.', '_', '/' and '-'" plan COVERAGE_FILES='a\b'
# Workflow commands in a name: the runner reads `::` and `##[` after
# leading spaces. Names from the artifact are refused before any print.
for f in 'a::warning::x.xml' '##[set-output]x' 'a b.xml' "$(printf 'a\nb.xml')" "$(printf 'a\rb.xml')"; do
  fresh_cov; printf x > "$work/cov/$f"
  refused "an artifact file named $(printf '%q' "$f")" "letters, digits, '.', '_', '/' and '-'" plan
  grep -q -e '^ *::warning::' -e '##\[set-output\]' "$work/r.log" && bad "an artifact name was printed: $(printf '%q' "$f")"
done
fresh_cov
refused "a path that holds ::" "letters, digits, '.', '_', '/' and '-'" plan COVERAGE_FILES='a::warning::x.xml'
refused "a path that holds ##[" "letters, digits, '.', '_', '/' and '-'" plan COVERAGE_FILES='##[set-output]x'
for n in 'a::warning::x' '##[set-output]x' "$(printf 'a\nb')" "$(printf 'a\rb')" 'a b'; do
  refused "a name $(printf '%q' "$n")" "name is at most" plan COVERAGE_NAME="$n"
done
refused "a flag that holds ::" "a flag is letters" plan COVERAGE_FLAGS='a::warning::x'
refused "a flag that holds ##[" "a flag is letters" plan COVERAGE_FLAGS='##[set-output]x'
fresh_cov
# The listing of names is printed with workflow commands stopped.
run p2 plan
if [[ "$rc" == 0 ]] && grep -q '^::stop-commands::[0-9a-f]\{32\}$' "$work/p2.log" \
    && [[ "$(sed -n 's/^::stop-commands::\(.*\)$/::\1::/p' "$work/p2.log")" == "$(grep -x '::[0-9a-f]\{32\}::' "$work/p2.log")" ]]; then
  echo "ok   plan: the file listing is printed between stop-commands and its resume token"
else bad "plan: the file listing is not wrapped in stop-commands"; show p2; fi
# One report named twice, or as ./ and bare, is one file: Codecov would
# otherwise receive it twice.
run p3 plan COVERAGE_FILES="coverage.xml,./coverage.xml,sub_dir//lcov.info,sub_dir/lcov.info"
if [[ "$rc" == 0 && "$(out p3 files)" == 2 ]]; then
  echo "ok   plan: a report named twice is counted and sent once"
else bad "plan: a report named twice: exit $rc, files '$(out p3 files)'"; show p3; fi
: > "$work/cov/empty.xml"
refused "an empty report" "is empty" plan COVERAGE_FILES="empty.xml"
fresh_cov; ln -s /etc/passwd "$work/cov/link.xml"
refused "an artifact that holds a symlink" "other than files and directories" plan
fresh_cov; ln -s "$work" "$work/cov/out"
refused "a path through a symlinked directory" "other than files and directories" plan COVERAGE_FILES="out/cli"
rm -rf "$work/cov"; mkdir "$work/cov"
refused "an artifact without a file" "holds no file" plan
fresh_cov
refused "COVERAGE_DIR that does not exist" "not a directory" plan COVERAGE_DIR="$work/absent"
refused "a flag with a space" "a flag is letters" plan COVERAGE_FLAGS="unit tests"
refused "a flag that is an option" "a flag is letters" plan COVERAGE_FLAGS="unit,--token=x"
refused "a flag of 46 characters" "a flag is letters" plan COVERAGE_FLAGS="$(printf 'a%.0s' {1..46})"
refused "a flag that is shell text" "a flag is letters" plan COVERAGE_FLAGS='$(id)'
refused "a name that starts with -" "name is at most" plan COVERAGE_NAME="-x"
refused "a name with a quote" "name is at most" plan COVERAGE_NAME='a"b'
refused "a commit that is not 40 hex" "40-character commit id" plan COMMIT_SHA="main"
refused "a slug that is not owner/repo" "not owner/repo" plan REPO_SLUG="a/b/c"
refused "a pull request number that is text" "pull request number" plan PR_NUMBER="12;id"
refused "a build URL that is not https" "not an https URL" plan BUILD_URL="http://example.com/1"
refused "a branch with a line break" "control character" plan BRANCH_NAME="$(printf 'a\nb')"
refused "a CLI path that is relative" "not the Codecov CLI binary" plan CODECOV="cli"
echo 9.9.8 > "$work/cli.version"
refused "a CLI that reports another version" "not the pinned 9.9.9" plan
echo 9.9.9 > "$work/cli.version"

# upload: refused without a token, before the CLI starts.
refused "no token" "codecov_token is not set" upload
refused "a token of spaces" "codecov_token is not set" upload CODECOV_TOKEN="   "
refused "a token of two words" "one word" upload CODECOV_TOKEN="a b"

# upload with the stand-in CLI.
run u1 upload CODECOV_TOKEN="$token"$'\n' COVERAGE_FILES="coverage.xml, sub_dir/lcov.info" COVERAGE_FLAGS="unit, back-end.1" \
  COVERAGE_NAME="unit-tests.1" PR_NUMBER=7 FAIL_ON_ERROR=false
if [[ "$rc" != 0 || "$(out u1 uploaded)" != true || "$(out u1 files)" != 2 ]]; then
  bad "upload with the stand-in CLI: exit $rc, uploaded '$(out u1 uploaded)'"; show u1
else
  args="$(cat "$work/calls.args")"
  want_args="--disable-telem
upload-process
--fail-on-error
--disable-search
--plugin=noop
--git-service=github
--sha=$sha40
--slug=octo-org/demo.repo
--network-root-folder=$(cat "$work/calls.cwd")
--branch=feature/x
--pr=7
--build=42
--build-url=https://github.com/octo-org/demo.repo/actions/runs/42
--name=unit-tests.1
--flag=unit
--flag=back-end.1
--file=$work/cov/coverage.xml
--file=$work/cov/sub_dir/lcov.info"
  if [[ "$args" == "$want_args" ]]; then echo "ok   upload: each path, flag and setting is one argument"
  else bad "upload: the CLI's arguments are not the expected ones"; diff <(echo "$want_args") <(echo "$args") | sed 's/^/     | /'; fi
  if grep -q -F "$token" "$work/calls.args"; then bad "upload: the token is an argument"
  elif ! grep -q -x -F "CODECOV_TOKEN=$token" "$work/calls.env"; then bad "upload: the CLI did not get CODECOV_TOKEN in its environment (one line, without the line break)"
  elif grep -q -F "$token" "$work/calls.version-env"; then bad "upload: the version check got the token"
  elif grep -q -F "$token" "$work/u1.log" "$work/u1.out" "$work/u1.summary"; then bad "upload: the token is in the output"
  else echo "ok   upload: the token is in the CLI's environment only, never an argument, never printed"; fi
  reached="$(own_reached < "$work/calls.version-env" || echo '(no record) ')$(own_reached < "$work/calls.env" || echo '(no record) ')"
  [[ -z "$reached" ]] && echo "ok   upload: none of the script's own variables reaches the CLI" \
    || bad "upload: the script's own variables reach the CLI: $reached"
  home="$(cat "$work/calls.home")"; cwd="$(cat "$work/calls.cwd")"
  if [[ "$home" == "$work/rt/"* && "$cwd" == "$work/rt/"* && "$home" != "$cwd" && ! -s "$work/calls.cwd-list" && ! -s "$work/calls.home-list" \
      && ! -e "$home" && ! -e "$cwd" && "$(cat "$work/calls.stdin")" == notty ]] \
      && [[ -z "$(find "$work/rt" -mindepth 1 -print -quit)" ]]; then
    echo "ok   upload: the CLI runs in an empty directory with a private HOME, both gone afterwards"
  else bad "upload: HOME '$home', cwd '$cwd', left: $(find "$work/rt" -mindepth 1 | tr '\n' ' ')"; fi
fi

# No branch, no pull request, no flag, no name: none of them is sent.
run u2 upload CODECOV_TOKEN="$token" BRANCH_NAME="" BUILD_ID="" BUILD_URL=""
if [[ "$rc" == 0 ]] && ! grep -q -E -- '^--(branch|pr|build|build-url|name|flag)=' "$work/calls.args" \
    && [[ "$(grep -c -- '^--file=' "$work/calls.args")" == 2 ]]; then
  echo "ok   upload: an empty setting is not sent, and empty files uploads every file in the artifact"
else bad "upload with empty settings: exit $rc"; show u2; fi

# A failed upload: a warning unless fail_on_error.
echo 3 > "$work/cli.rc"
run u3 upload CODECOV_TOKEN="$token" FAIL_ON_ERROR=false
if [[ "$rc" == 0 && "$(out u3 uploaded)" == false ]] && grep -q '^::warning::the Codecov CLI exited 3' "$work/u3.log"; then
  echo "ok   upload: a failed upload passes with a warning and uploaded=false"
else bad "a failed upload without fail_on_error: exit $rc, uploaded '$(out u3 uploaded)'"; show u3; fi
run u4 upload CODECOV_TOKEN="$token" FAIL_ON_ERROR=true
if [[ "$rc" == 1 && "$(out u4 uploaded)" == false ]] && grep -q '^::error::codecov_upload: the Codecov CLI exited 3' "$work/u4.log"; then
  echo "ok   upload: with fail_on_error a failed upload fails the step"
else bad "a failed upload with fail_on_error: exit $rc"; show u4; fi
echo 0 > "$work/cli.rc"

run u5 bogus
[[ "$rc" == 2 ]] || bad "an unknown mode: exit $rc, expected 2"

# ------------------------------------------- what the caller exported
fn_setup "$script" "$installer"
fn_premise "$script" plan COVERAGE_DIR="$work/cov" COMMIT_SHA="$sha40" REPO_SLUG="octo-org/demo.repo" \
  CODECOV="$work/cli" CODECOV_VERSION=9.9.9 RUNNER_TEMP="$work/rt"
run f1 plan "${fn_env[@]}"; fn_case f1 "plan" "$work/calls.version-env"
run f2 upload CODECOV_TOKEN="$token" "${fn_env[@]}"; fn_case f2 "upload" "$work/calls.version-env" "$work/calls.env"
write_pins "$fake_sha"
fn_premise "$installer" "" TOOLCHAIN_PINS="$work/pins.env" CALLS="$work/calls" FAKE="$work/fake-cli" STUB_OS=Linux STUB_ARCH=x86_64 RUNNER_TEMP="$work/rt"
install f3 "${fn_env[@]}"; fn_case f3 "install" "$work/calls.env"

# ---------------------------------------------- the workflow's steps, as written
if [[ ! -s "$work/isolate.sh" || ! -s "$work/wplan.sh" || ! -s "$work/wupload.sh" ]]; then
  bad "the workflow's steps were not read"
else
  # The library checkout as actions/checkout leaves it: the scripts, the pins
  # and a HEAD detached at the workflow's commit. The working tree's files,
  # so an uncommitted script is the one that runs.
  ws="$work/ws"; wrt="$work/wrt"; wf_sha=0123456789abcdef0123456789abcdef01234567
  mkdir -p "$ws/.ci-helpers-scripts/.git" "$wrt" "$work/hostile" "$work/home"
  cp -R "$root/scripts" "$ws/.ci-helpers-scripts/scripts"
  cp "$root/toolchain-pins.env" "$root/scanner-pins.env" "$ws/.ci-helpers-scripts/"
  echo "$wf_sha" > "$ws/.ci-helpers-scripts/.git/HEAD"
  : > "$work/iso.out"
  ( cd "$ws" && env -i PATH=/usr/bin:/bin HOME="$work/home" WF_SHA="$wf_sha" RUNNER_TEMP="$wrt" \
      GITHUB_OUTPUT="$work/iso.out" /bin/sh -e "$work/isolate.sh" ) > "$work/iso.log" 2>&1 \
    || { bad "the isolate step failed"; show iso; }
  lib="$(out iso lib)"; lib_hash="$(out iso hash)"
  # A codecov first on the step's PATH: the steps must run the one the
  # install step put in place, by its path, and nothing from the caller's
  # PATH.
  for tool in codecov codecovcli find mktemp; do
    printf '#!/bin/sh\necho "%s" >> "%s"\nexit 97\n' "$tool" "$work/hostile.calls" > "$work/hostile/$tool"
    chmod +x "$work/hostile/$tool"
  done
  : > "$work/hostile.calls"
  # What download-artifact leaves in runner.temp.
  fresh_cov; cp -R "$work/cov" "$wrt/coverage-upload-in"

  # wstep <case> <script> [NAME=value ...]: a step's run script under
  # /bin/sh -e with the step's env keys and nothing of this shell's.
  wstep() {
    local c="$1" which="$2" key; shift 2
    local -a envs=()
    while IFS= read -r key; do envs+=("$key="); done < "$work/$which.env"
    : > "$work/$c.out"; : > "$work/$c.summary"
    rm -f "$work"/calls.*
    rc=0
    ( cd "$ws" && env -i PATH="$work/hostile:/usr/bin:/bin" HOME="$work/home" CI=true GITHUB_ACTIONS=true \
        GITHUB_WORKSPACE="$ws" RUNNER_OS=Linux RUNNER_ARCH=X64 RUNNER_TOOL_CACHE="$work/tc" "${envs[@]}" \
        LIB="$lib" LIB_HASH="$lib_hash" RUNNER_TEMP="$wrt" DECOY_SECRET=decoy-value \
        COVERAGE_DIR="$wrt/coverage-upload-in" COVERAGE_FILES="coverage.xml" COVERAGE_FLAGS="unit" \
        COMMIT_SHA="$sha40" REPO_SLUG="octo-org/demo.repo" BRANCH_NAME="main" BUILD_ID=42 \
        BUILD_URL="https://github.com/octo-org/demo.repo/actions/runs/42" CODECOV="$work/cli" CODECOV_VERSION=9.9.9 \
        GITHUB_OUTPUT="$work/$c.out" GITHUB_STEP_SUMMARY="$work/$c.summary" "$@" \
        /bin/sh -e "$work/$which.sh" ) < /dev/null > "$work/$c.log" 2>&1 || rc=$?
  }
  wstep w1 wplan CODECOV_TOKEN="$token"
  if [[ "$rc" != 0 || "$(out w1 files)" != 1 || "$(out w1 uploaded)" != false || -e "$work/calls.args" ]]; then
    bad "the workflow's plan step: exit $rc, files '$(out w1 files)'"; show w1
  elif grep -q -F -e "$token" -e decoy-value "$work/calls.version-env"; then
    bad "the workflow's plan step hands the CLI a token or a variable of the job's"
  else
    echo "ok   the workflow's plan step checks one file, sends nothing and hands the CLI no token"
  fi
  wstep w2 wupload CODECOV_TOKEN="$token" FAIL_ON_ERROR=false
  if [[ "$rc" != 0 || "$(out w2 uploaded)" != true || "$(out w2 files)" != 1 ]]; then
    bad "the workflow's upload step: exit $rc, uploaded '$(out w2 uploaded)'"; show w2
  elif ! grep -q -x -F "CODECOV_TOKEN=$token" "$work/calls.env" || grep -q -F "$token" "$work/calls.args" "$work/w2.log"; then
    bad "the workflow's upload step: the token is not in the CLI's environment only"
  elif grep -q -F decoy-value "$work/calls.env" "$work/calls.version-env"; then
    bad "the workflow's upload step hands the CLI a variable of the job's that it does not name"
  elif ! grep -q -x -F -- "--file=$wrt/coverage-upload-in/coverage.xml" "$work/calls.args" || ! grep -q -x -F -- "--flag=unit" "$work/calls.args"; then
    bad "the workflow's upload step: arguments $(tr '\n' ' ' < "$work/calls.args")"
  else
    echo "ok   the workflow's upload step uploads the file with the token in the CLI's environment only"
  fi
  wstep w3 wupload CODECOV_TOKEN="" FAIL_ON_ERROR=false
  if [[ "$rc" == 0 || -e "$work/calls.args" ]] || ! grep -q "codecov_token is not set" "$work/w3.log"; then
    bad "the workflow's upload step without a token: exit $rc"; show w3
  else
    echo "ok   the workflow's upload step refuses an empty token before the CLI starts"
  fi
  echo 3 > "$work/cli.rc"
  wstep w4 wupload CODECOV_TOKEN="$token" FAIL_ON_ERROR=true
  [[ "$rc" != 0 && "$(out w4 uploaded)" == false ]] && echo "ok   the workflow's upload step fails on a failed upload with fail_on_error" \
    || { bad "the workflow's upload step with fail_on_error on a failed upload: exit $rc"; show w4; }
  echo 0 > "$work/cli.rc"
  if [[ -s "$work/hostile.calls" ]]; then
    bad "a step ran a tool from the caller's PATH: $(sort -u "$work/hostile.calls" | tr '\n' ' ')"
  else
    echo "ok   no step runs codecov, find or mktemp from the caller's PATH"
  fi
  chmod -R u+w "$wrt" 2>/dev/null || true
fi

if [[ "$fail" == 0 ]]; then
  echo "ok: coverage-upload verdicts: the wiring, the gate, the pinned install, the refusals and an upload with a stand-in CLI"
fi
exit "$fail"
