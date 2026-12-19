#!/usr/bin/env bash
# SCRIPT: docker_scripts_test.sh
# DESCRIPTION: The four scripts behind docker-multiarch.yml build the docker
#              command lines the replaced actions built: setup_qemu.sh runs
#              the binfmt image pinned by digest and refuses an unpinned one;
#              setup_buildx.sh creates a docker-container builder on the
#              pinned BuildKit image and refuses a runner without buildx;
#              docker_login.sh hands the password to docker on stdin, never
#              in argv, and refuses an empty credential or an ECR host;
#              docker_build.sh passes every input as its own argument, keeps a
#              build secret out of argv and out of the printed command, and
#              reads the digest from the metadata file; a build secret is two
#              names, the value never passes through the script. A stub
#              docker records its argv, stdin and environment; nothing is
#              pulled or built.
# USAGE: bash tests/docker_scripts_test.sh
# ----------------------------------------------------
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail=0

# The stub: every call appends its argv to STUB_LOG, stdin to STUB_STDIN and
# each STUB_VAR_* variable it sees, verbatim, to STUB_ENV.<name>.
# STUB_FAIL names a subcommand that exits 1. A `buildx build` writes the
# iid and metadata files it is given (STUB_DIGEST, empty for none).
mkdir -p "$work/stub"
cat > "$work/stub/docker" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$STUB_LOG"
if [[ ! -t 0 ]]; then cat >> "$STUB_STDIN"; fi
for v in ${!STUB_VAR_@}; do printf '%s' "${!v}" > "$STUB_ENV.$v"; done
for v in ACTIONS_RUNTIME_TOKEN ACTIONS_RESULTS_URL ACTIONS_CACHE_URL ACTIONS_CACHE_SERVICE_V2; do
  if [[ -n "${!v+x}" ]]; then printf '%s' "${!v}" > "$STUB_ENV.$v"; fi
done
sub="$1"; [[ "$1" == buildx ]] && sub="buildx $2"
if [[ "$sub" == "${STUB_FAIL:-}" ]]; then echo "stub: $sub failed" >&2; exit 1; fi
case "$sub" in
  "buildx version") echo "github.com/docker/buildx v0.0.0-stub" ;;
  "buildx inspect") printf 'Name: x\nDriver: docker-container\nPlatforms: linux/amd64, linux/arm64\n' ;;
  "buildx build")
    prev=""
    for a in "$@"; do
      case "$prev" in
        --iidfile) echo "sha256:1111111111111111111111111111111111111111111111111111111111111111" > "$a" ;;
        --metadata-file) printf '{"containerimage.digest": "%s", "image.name": "x"}\n' "${STUB_DIGEST-sha256:2222222222222222222222222222222222222222222222222222222222222222}" > "$a" ;;
      esac
      prev="$a"
    done ;;
  run)
    # binfmt with no arguments lists the platforms it supports.
    if [[ "${*: -1}" == *@sha256:* ]]; then echo '{"supported": ["linux/amd64", "linux/arm64"], "emulators": []}'; fi ;;
esac
STUB
chmod +x "$work/stub/docker"

cat > "$work/pins.env" <<'EOF'
# test pins
BINFMT_IMAGE=docker.io/tonistiigi/binfmt:qemu-v1.0.0@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
BUILDKIT_IMAGE=docker.io/moby/buildkit:v1.0.0@sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
EOF
cat > "$work/unpinned.env" <<'EOF'
BINFMT_IMAGE=docker.io/tonistiigi/binfmt:latest
BUILDKIT_IMAGE=docker.io/moby/buildkit:buildx-stable-1
EOF

# run <name> <expected rc> <script> [args...]; the caller sets the environment.
# The GITHUB_* run variables are cleared unless SERVER_URL, REPO, RUN_ID and
# RUN_ATTEMPT are given, so the test reads the same on a runner.
fn_env=()  # fn_setup fills it, for the last cases
run() {
  local name="$1" want="$2" script="$3" rc=0; shift 3
  case "$script" in
    setup_qemu.sh) script=setup_qemu.sh ;;
    setup_buildx.sh) script=setup_buildx.sh ;;
    docker_login.sh) script=docker_login.sh ;;
    docker_build.sh) script=docker_build.sh ;;
    *) echo "FAIL $name: no such script '$script'"; fail=1; return 1 ;;
  esac
  # The scripts' only flags; anything else is a mistake in this test.
  local flag=()
  case "${1:-}" in
    "") ;;
    --logout) flag=(--logout) ;;
    --remove) flag=(--remove) ;;
    *) echo "FAIL $name: unexpected argument"; fail=1; return 1 ;;
  esac
  rm -rf "${work:?}/gh"; mkdir -p "$work/gh"
  : > "$work/log"; : > "$work/stdin"; rm -f "$work"/env.*
  env PATH="$work/stub:$PATH" STUB_LOG="$work/log" STUB_STDIN="$work/stdin" STUB_ENV="$work/env" \
    TOOLCHAIN_PINS="${PINS:-$work/pins.env}" RUNNER_TEMP="$work" GITHUB_OUTPUT="$work/gh/out" \
    GITHUB_SERVER_URL="${SERVER_URL:-}" GITHUB_REPOSITORY="${REPO:-}" \
    GITHUB_RUN_ID="${RUN_ID:-}" GITHUB_RUN_ATTEMPT="${RUN_ATTEMPT:-}" ${fn_env[@]+"${fn_env[@]}"} \
    bash "$root/scripts/$script" ${flag[@]+"${flag[@]}"} > "$work/out" 2>&1 || rc=$?
  if [[ "$rc" != "$want" ]]; then
    echo "FAIL $name: exit $rc, expected $want"; cat "$work/out"; fail=1; return 1
  fi
  return 0
}
# called <argv line>: the stub saw exactly this call
called() {
  grep -qxF -- "$1" "$work/log" || { echo "FAIL $name: docker was not called with '$1':"; cat "$work/log"; fail=1; }
}
not_called() {
  if grep -qF -- "$1" "$work/log"; then echo "FAIL $name: docker was called with '$1'"; cat "$work/log"; fail=1; fi
}
says() {
  grep -qF -- "$1" "$work/out" || { echo "FAIL $name: no '$1' in output:"; cat "$work/out"; fail=1; }
}
output_has() {
  grep -qxF -- "$1" "$work/gh/out" || { echo "FAIL $name: GITHUB_OUTPUT lacks '$1':"; cat "$work/gh/out"; fail=1; }
}
# build_args: the one `buildx build` argv line
build_args() { grep '^buildx build ' "$work/log"; }
build_has() {
  build_args | grep -qF -- "$1" || { echo "FAIL $name: build argv lacks '$1':"; build_args; fail=1; }
}
build_lacks() {
  if build_args | grep -qF -- "$1"; then echo "FAIL $name: build argv holds '$1':"; build_args; fail=1; fi
}

binfmt="docker.io/tonistiigi/binfmt:qemu-v1.0.0@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
buildkit="docker.io/moby/buildkit:v1.0.0@sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

# ---- setup_qemu.sh ----
name="qemu installs the pinned image for the given platforms"
if QEMU_PLATFORMS=linux/amd64,linux/arm64 run "$name" 0 setup_qemu.sh; then
  called "run --rm --privileged $binfmt --install linux/amd64,linux/arm64"
  output_has "platforms=linux/amd64,linux/arm64"
fi

name="qemu defaults to all platforms, as the action did"
run "$name" 0 setup_qemu.sh && called "run --rm --privileged $binfmt --install all"

name="qemu refuses a pin without a digest and pulls nothing"
PINS="$work/unpinned.env" run "$name" 2 setup_qemu.sh && says "not docker.io/tonistiigi/binfmt:<tag>@sha256:<digest>"
[[ -s "$work/log" ]] && { echo "FAIL $name: docker was called"; fail=1; }

name="qemu refuses platforms with whitespace"
QEMU_PLATFORMS="linux/amd64 linux/arm64" run "$name" 2 setup_qemu.sh && not_called "run"

name="qemu fails when docker run fails"
STUB_FAIL=run run "$name" 1 setup_qemu.sh && says "--install all failed"

# ---- setup_buildx.sh ----
name="buildx creates a docker-container builder on the pinned BuildKit image"
if BUILDX_NAME=b1 run "$name" 0 setup_buildx.sh; then
  called "buildx create --name b1 --driver docker-container --driver-opt image=$buildkit --bootstrap --use"
  output_has "name=b1"
  output_has "driver=docker-container"
  output_has "platforms=linux/amd64,linux/arm64"
fi

name="buildx names the builder when none is given"
if run "$name" 0 setup_buildx.sh; then
  grep -q '^buildx create --name builder-' "$work/log" || { echo "FAIL $name: no generated name:"; cat "$work/log"; fail=1; }
fi

name="buildx passes driver options, a config file and daemon flags"
printf '[registry."127.0.0.1:5000"]\n  http = true\n' > "$work/buildkitd.toml"
if BUILDX_NAME=b2 BUILDX_DRIVER_OPTS=$'network=host\nenv.X=1' BUILDKITD_CONFIG="$work/buildkitd.toml" BUILDKITD_FLAGS="--debug" run "$name" 0 setup_buildx.sh; then
  called "buildx create --name b2 --driver docker-container --driver-opt image=$buildkit --driver-opt network=host --driver-opt env.X=1 --buildkitd-config $work/buildkitd.toml --buildkitd-flags --debug --bootstrap --use"
fi

name="buildx refuses a config file that is not there"
BUILDX_NAME=b3 BUILDKITD_CONFIG="$work/none.toml" run "$name" 2 setup_buildx.sh && not_called "buildx create"

name="buildx refuses a pin without a digest"
PINS="$work/unpinned.env" BUILDX_NAME=b4 run "$name" 2 setup_buildx.sh && not_called "buildx create"

name="buildx refuses a runner without the plugin, with the fix"
STUB_FAIL="buildx version" run "$name" 2 setup_buildx.sh && says "docker-buildx-plugin"

name="buildx fails when create fails"
STUB_FAIL="buildx create" BUILDX_NAME=b5 run "$name" 1 setup_buildx.sh && says "docker buildx create failed"

name="buildx --remove removes the named builder"
BUILDX_NAME=b1 run "$name" 0 setup_buildx.sh --remove && called "buildx rm b1"

name="buildx --remove needs a name"
run "$name" 2 setup_buildx.sh --remove && not_called "buildx rm"

# ---- docker_login.sh ----
name="login hands the password on stdin, not in argv"
if REGISTRY=ghcr.io REGISTRY_USERNAME=octocat REGISTRY_PASSWORD='s3cr3t-token' run "$name" 0 docker_login.sh; then
  called "login --username octocat --password-stdin ghcr.io"
  [[ "$(cat "$work/stdin")" == "s3cr3t-token" ]] || { echo "FAIL $name: stdin was '$(cat "$work/stdin")'"; fail=1; }
  if grep -qF 's3cr3t-token' "$work/log" "$work/out"; then echo "FAIL $name: the password is in argv or the log"; fail=1; fi
fi

name="login passes a password with padding and a carriage return verbatim, on stdin only"
if REGISTRY=ghcr.io REGISTRY_USERNAME=u REGISTRY_PASSWORD=$'  pw with spaces \r' run "$name" 0 docker_login.sh; then
  printf '  pw with spaces \r' > "$work/want"
  cmp -s "$work/want" "$work/stdin" || { echo "FAIL $name: stdin was '$(cat -A "$work/stdin")'"; fail=1; }
  if grep -q 'pw with spaces' "$work/log" "$work/out"; then echo "FAIL $name: the password is in argv or the log"; fail=1; fi
fi

name="login with no registry is Docker Hub"
REGISTRY='' REGISTRY_USERNAME=u REGISTRY_PASSWORD=p run "$name" 0 docker_login.sh && called "login --username u --password-stdin"

name="login refuses an empty password without calling docker"
REGISTRY=ghcr.io REGISTRY_USERNAME=u REGISTRY_PASSWORD='' run "$name" 2 docker_login.sh && says "REGISTRY_PASSWORD is empty"
[[ -s "$work/log" ]] && { echo "FAIL $name: docker was called"; fail=1; }

name="login refuses an empty username"
REGISTRY=ghcr.io REGISTRY_USERNAME='' REGISTRY_PASSWORD=p run "$name" 2 docker_login.sh && says "REGISTRY_USERNAME is empty"

name="login refuses an ECR host and names the fix"
REGISTRY=123456789012.dkr.ecr.us-east-1.amazonaws.com REGISTRY_USERNAME=AKIA REGISTRY_PASSWORD=p run "$name" 2 docker_login.sh && says "aws ecr get-login-password"
[[ -s "$work/log" ]] && { echo "FAIL $name: docker was called"; fail=1; }

name="login refuses a registry with whitespace"
REGISTRY="ghcr.io x" REGISTRY_USERNAME=u REGISTRY_PASSWORD=p run "$name" 2 docker_login.sh && not_called login

name="login fails when docker login fails"
STUB_FAIL=login REGISTRY=ghcr.io REGISTRY_USERNAME=u REGISTRY_PASSWORD=p run "$name" 1 docker_login.sh && says "docker login ghcr.io as u failed"

name="logout logs out of the registry"
REGISTRY=ghcr.io run "$name" 0 docker_login.sh --logout && called "logout ghcr.io"

name="logout with no registry is Docker Hub"
REGISTRY='' run "$name" 0 docker_login.sh --logout && called "logout"

# ---- docker_build.sh ----
name="build passes every input as the action did and pushes"
if CONTEXT=./app DOCKERFILE=docker/Dockerfile PLATFORMS=linux/amd64,linux/arm64 \
   TAGS=$'ghcr.io/o/r:1.2.3,ghcr.io/o/r:latest' LABELS=$'org.opencontainers.image.source=https://example.test/r\nb=2' \
   BUILD_ARGS=$'VERSION=1.2.3\nEMPTY=' PUSH=true CACHE_FROM=type=gha CACHE_TO=type=gha,mode=max TARGET=runtime \
   BUILDER=b1 SERVER_URL=https://github.com REPO=o/r RUN_ID=7 RUN_ATTEMPT=2 \
   run "$name" 0 docker_build.sh; then
  build_has " --builder b1 "
  build_has " --file docker/Dockerfile "
  build_has " --target runtime "
  build_has " --build-arg VERSION=1.2.3 --build-arg EMPTY= "
  build_has " --cache-from type=gha --cache-to type=gha,mode=max "
  build_has " --label org.opencontainers.image.source=https://example.test/r --label b=2 "
  build_has " --tag ghcr.io/o/r:1.2.3 --tag ghcr.io/o/r:latest "
  build_has " --platform linux/amd64,linux/arm64 "
  build_has " --attest type=provenance,mode=max,builder-id=https://github.com/o/r/actions/runs/7/attempts/2 "
  build_has " --push "
  build_lacks " --load"
  build_lacks " --sbom"
  build_args | grep -qE -- ' -- \./app$' || { echo "FAIL $name: context is not the last argument:"; build_args; fail=1; }
  output_has "digest=sha256:2222222222222222222222222222222222222222222222222222222222222222"
  output_has "imageid=sha256:1111111111111111111111111111111111111111111111111111111111111111"
  grep -q '^metadata_file=' "$work/gh/out" || { echo "FAIL $name: no metadata_file output"; fail=1; }
  # The build-arg value is on the command line (as before) but not in the log.
  grep -q -- '--build-arg VERSION=\*\*\*' "$work/out" || { echo "FAIL $name: the printed command does not mask the build-arg:"; cat "$work/out"; fail=1; }
  if grep -q 'VERSION=1.2.3' "$work/out"; then echo "FAIL $name: the build-arg value is in the log"; fail=1; fi
fi

# Secrets: the script sees two names per line and never the value. The stub
# records argv, stdout and stderr (the out file) and the variables docker
# saw, so a value is proven absent from everything the script writes and
# present, verbatim, where BuildKit reads it.
name="build secret goes by variable name: value in docker's environment, in no argv, in no log"
pem=$'-----BEGIN FAKE KEY-----\nMIIBfakekeybody0123\n-----END FAKE KEY-----\n'
if TAGS=t BUILD_SECRET_ENVS=$'npm=STUB_VAR_NPM\npem=STUB_VAR_PEM\ncr=STUB_VAR_CR\nshort=STUB_VAR_SHORT\nsp=STUB_VAR_SP' \
   STUB_VAR_NPM='hunter2-value' STUB_VAR_PEM="$pem" STUB_VAR_CR=$'with-cr-value\r' STUB_VAR_SHORT='ab' STUB_VAR_SP='  padded value  ' \
   run "$name" 0 docker_build.sh; then
  build_has " --secret id=npm,env=STUB_VAR_NPM --secret id=pem,env=STUB_VAR_PEM --secret id=cr,env=STUB_VAR_CR --secret id=short,env=STUB_VAR_SHORT --secret id=sp,env=STUB_VAR_SP "
  build_lacks "--build-arg"
  for v in hunter2-value fakekeybody with-cr-value 'padded value' 'STUB_VAR_SHORT=ab'; do
    if grep -qF -- "$v" "$work/log" "$work/out"; then echo "FAIL $name: '$v' is in argv or the log"; fail=1; fi
  done
  grep -q -- '--secret id=\*\*\*,env=STUB_VAR_NPM' "$work/out" || { echo "FAIL $name: the printed command does not mask the secret id:"; cat "$work/out"; fail=1; }
  if grep -q 'id=npm' "$work/out"; then echo "FAIL $name: the secret id is in the log"; fail=1; fi
  # Verbatim where BuildKit reads it: the stub wrote each variable's value to a file.
  seen() {
    local var
    case "$1" in
      STUB_VAR_NPM) var=STUB_VAR_NPM ;;
      STUB_VAR_PEM) var=STUB_VAR_PEM ;;
      STUB_VAR_CR) var=STUB_VAR_CR ;;
      STUB_VAR_SP) var=STUB_VAR_SP ;;
      STUB_VAR_SHORT) var=STUB_VAR_SHORT ;;
      *) echo "FAIL $name: unknown variable"; fail=1; return ;;
    esac
    printf '%s' "$2" > "$work/want"
    cmp -s "$work/want" "$work/env.$var" || { echo "FAIL $name: docker saw $var as '$(cat -A "$work/env.$var" 2>/dev/null)', not '$(cat -A "$work/want")'"; fail=1; }
  }
  seen STUB_VAR_NPM 'hunter2-value'
  seen STUB_VAR_PEM "$pem"
  seen STUB_VAR_CR $'with-cr-value\r'
  seen STUB_VAR_SHORT 'ab'
  seen STUB_VAR_SP '  padded value  '
fi

name="a secret line that is not id=VARIABLE is refused, naming the line only"
if TAGS=t BUILD_SECRET_ENVS=$'ok=STUB_VAR_NPM\n\nghp_pastedtokenvalue0123456789' STUB_VAR_NPM=x run "$name" 2 docker_build.sh; then
  says "BUILD_SECRET_ENVS line 3 has no '='"
  if grep -q 'pastedtoken' "$work/out" "$work/log"; then echo "FAIL $name: the pasted text is in the output"; fail=1; fi
  not_called "buildx build"
fi
if TAGS=t BUILD_SECRET_ENVS=$'gh=ghp_notavariable-0123' run "$name" 2 docker_build.sh; then
  says "BUILD_SECRET_ENVS line 1: what follows '=' is not a variable name"
  if grep -q 'notavariable' "$work/out"; then echo "FAIL $name: the right side is in the output"; fail=1; fi
fi
if TAGS=t BUILD_SECRET_ENVS=$'a,b=STUB_VAR_NPM' STUB_VAR_NPM=x run "$name" 2 docker_build.sh; then
  says "BUILD_SECRET_ENVS line 1: the id is not [A-Za-z0-9._-]+"
  if grep -q 'a,b' "$work/out"; then echo "FAIL $name: the id is in the output"; fail=1; fi
fi

name="a secret id given twice is refused, naming the line only"
if TAGS=t BUILD_SECRET_ENVS=$'a=STUB_VAR_NPM\na=STUB_VAR_PEM' STUB_VAR_NPM=x STUB_VAR_PEM=y run "$name" 2 docker_build.sh; then
  says "BUILD_SECRET_ENVS line 2 repeats an id given before"
fi

name="a secret from an unset variable is refused, naming the line"
if TAGS=t BUILD_SECRET_ENVS=$'gh=STUB_VAR_NOPE' run "$name" 2 docker_build.sh; then
  says "BUILD_SECRET_ENVS line 1: the named variable is not set"
  not_called "buildx build"
fi

name="an empty variable is a secret too (set, empty)"
if TAGS=t BUILD_SECRET_ENVS=$'e=STUB_VAR_EMPTY' STUB_VAR_EMPTY='' run "$name" 0 docker_build.sh; then
  build_has " --secret id=e,env=STUB_VAR_EMPTY "
fi

name="private repository gets the action's minimal provenance"
if TAGS=t REPOSITORY_PRIVATE=true run "$name" 0 docker_build.sh; then
  build_has " --attest type=provenance,mode=min,inline-only=true "
fi

name="provenance false, true and attributes"
TAGS=t PROVENANCE=false run "$name" 0 docker_build.sh && build_has " --provenance=false "
TAGS=t PROVENANCE=true SERVER_URL=https://github.com REPO=o/r RUN_ID=7 run "$name" 0 docker_build.sh \
  && build_has " --attest type=provenance,builder-id=https://github.com/o/r/actions/runs/7/attempts/1 "
TAGS=t PROVENANCE=mode=min run "$name" 0 docker_build.sh && build_has " --attest type=provenance,mode=min "

name="sbom true, false and attributes"
TAGS=t SBOM=true run "$name" 0 docker_build.sh && build_has " --sbom=true "
TAGS=t SBOM=false run "$name" 0 docker_build.sh && build_has " --sbom=false "
TAGS=t SBOM=generator=x run "$name" 0 docker_build.sh && build_has " --attest type=sbom,generator=x "

name="an image loaded into the engine gets no default provenance"
if TAGS=t LOAD=true run "$name" 0 docker_build.sh; then
  build_has " --load "
  build_lacks "provenance"
fi
if TAGS=t OUTPUTS='type=docker,dest=/tmp/x.tar' run "$name" 0 docker_build.sh; then
  build_has " --output type=docker,dest=/tmp/x.tar "
  build_lacks "provenance"
fi

name="outputs, pull and no-cache"
if TAGS=t OUTPUTS=$'type=oci,dest=/tmp/img.tar\ntype=cacheonly' PULL=true NO_CACHE=true run "$name" 0 docker_build.sh; then
  build_has " --output type=oci,dest=/tmp/img.tar --output type=cacheonly "
  build_has " --pull --no-cache "
fi

name="a pushed image without a digest fails"
STUB_DIGEST='' TAGS=t PUSH=true run "$name" 1 docker_build.sh && says "no containerimage.digest"

name="a build that is not pushed may have no digest"
if STUB_DIGEST='' TAGS=t run "$name" 0 docker_build.sh; then
  output_has "digest="
fi

name="a true/false input with another value is refused"
TAGS=t PUSH=yes run "$name" 2 docker_build.sh && says "not true or false"
not_called "buildx build"

name="the build failing fails"
STUB_FAIL="buildx build" TAGS=t run "$name" 1 docker_build.sh && says "docker buildx build failed"

name="build refuses a runner without buildx"
STUB_FAIL="buildx version" TAGS=t run "$name" 2 docker_build.sh && says "setup_buildx.sh"

name="a tag or platform list with spaces around separators is trimmed"
if TAGS=$'a:1, a:2\n a:3 ' PLATFORMS=$'linux/amd64\n linux/arm64' run "$name" 0 docker_build.sh; then
  build_has " --tag a:1 --tag a:2 --tag a:3 "
  build_has " --platform linux/amd64,linux/arm64 "
fi


# The workflow passes every cache variable, empty when the runner has none;
# buildx reads a set-but-empty ACTIONS_CACHE_URL as the cache URL.
name="an empty Actions cache variable is unset before buildx runs"
if ACTIONS_RUNTIME_TOKEN=tok ACTIONS_RESULTS_URL=https://results.example ACTIONS_CACHE_URL='' ACTIONS_CACHE_SERVICE_V2='' \
    TAGS=t run "$name" 0 docker_build.sh; then
  [[ -f "$work/env.ACTIONS_CACHE_URL" || -f "$work/env.ACTIONS_CACHE_SERVICE_V2" ]] && { echo "FAIL $name: an empty variable reached docker"; fail=1; }
  [[ "$(cat "$work/env.ACTIONS_RESULTS_URL" 2>/dev/null)" == https://results.example ]] || { echo "FAIL $name: the results URL did not reach docker"; fail=1; }
fi

# ---- docker-multiarch.yml: the runtime token reaches the build step only ----
# The cache token is a job credential. Exported to GITHUB_ENV it would reach
# every later step (the scan, the logout, the cleanup); passed by `env:` it
# reaches the one step that hands it to buildx. The publication guard is the
# one step that writes GITHUB_ENV: it is first in its job, its text is fixed
# (GUARD_STEP in scripts/check_lib_isolation.py) and it names no token.
name="the Actions runtime token reaches only the build step"
if ! python3 - "$root/.github/workflows/docker-multiarch.yml" <<'PY'
import sys, yaml
wf = yaml.safe_load(open(sys.argv[1]))
GUARD = '/bin/bash "$run_lib/scripts/publication_guard.sh"'
bad = []
for job in wf["jobs"].values():
    for step in job.get("steps", []):
        text = yaml.safe_dump(step)
        guard = GUARD in str(step.get("run", "")).splitlines()
        if "exportVariable" in text or ("GITHUB_ENV" in text and not guard):
            bad.append("%s writes the job environment" % step.get("name"))
        if "ACTIONS_RUNTIME_TOKEN" in yaml.safe_dump(step.get("env", {})) and step.get("id") != "build":
            bad.append("%s gets the runtime token" % step.get("name"))
        if "ACTIONS_RUNTIME_TOKEN" in text and step.get("id") not in ("build", "gha"):
            bad.append("%s names the runtime token" % step.get("name"))
for b in bad: print(b)
sys.exit(1 if bad else 0)
PY
then echo "FAIL $name"; fail=1; fi

# ---- what the caller exported ----
# Each script unsets every function and each of its own variable names first
# (tests/deploy_script_env.py), and with a function exported for every
# command the four call and for the builtins, a run of each passes, docker
# is called, and none of them runs in the script or in docker.
# shellcheck disable=SC2034 # read by tests/deploy_env_cases.sh
real_path="$work/stub:$PATH"
bad() { echo "FAIL $*"; fail=1; }
show() { cat "$work/out"; }
for s in setup_qemu.sh setup_buildx.sh docker_login.sh docker_build.sh; do
  python3 "$root/tests/deploy_script_env.py" "$root/scripts/$s" > /dev/null || fail=1
done
# shellcheck source=/dev/null
. "$root/tests/deploy_env_cases.sh"
fn_setup "$root/scripts/setup_qemu.sh" "$root/scripts/setup_buildx.sh" "$root/scripts/docker_login.sh" "$root/scripts/docker_build.sh"
for s in setup_qemu.sh setup_buildx.sh docker_login.sh docker_build.sh; do
  fn_premise "$root/scripts/$s" "" TOOLCHAIN_PINS="$work/pins.env" REGISTRY=ghcr.io REGISTRY_USERNAME=u REGISTRY_PASSWORD=p \
    TAGS=t STUB_LOG="$work/log" STUB_STDIN="$work/stdin" STUB_ENV="$work/env"
  name="$s with the caller's functions exported"
  rc=0; REGISTRY=ghcr.io REGISTRY_USERNAME=u REGISTRY_PASSWORD=p TAGS=t run "$name" 0 "$s" || rc=1
  [[ "$rc" != 0 || -s "$work/log" ]] || bad "$name: docker was never called"
  fn_case out "$s"
done
fn_env=()

[[ "$fail" = 0 ]] && echo "ok: the docker scripts build the command lines the actions built, keep the credential and the secrets out of argv, and refuse an unpinned image"
exit "$fail"
