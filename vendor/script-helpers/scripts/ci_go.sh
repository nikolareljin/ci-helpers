#!/usr/bin/env bash
# SCRIPT: ci_go.sh
# DESCRIPTION: Run Go CI steps (lint, test, build) with configurable commands.
# USAGE: scripts/ci_go.sh [--workdir <path>] [--skip-lint] [--skip-test] [--skip-build]
# PARAMETERS:
#   --workdir <path>  Working directory for go commands (default: current dir).
#   --skip-lint       Skip lint step (default runs gofmt + go vet).
#   --skip-test       Skip test step.
#   --skip-build      Skip build step.
#   --lint-cmd <c>    Override lint command (default: go mod tidy && test -z "$(gofmt -l .)" && go vet ./...).
#   --test-cmd <c>    Override test command (default: go test -v ./...).
#   --build-cmd <c>   Override build command (default: go build -v ./...).
#   --version <tag>   Docker image tag (default: from ci_defaults module).
#   --image <img>     Docker image override (default: golang:<version>).
#   --no-docker       Run on the host instead of Docker.
#   -h, --help        Show this help message.
# EXIT_CODES:
#   0  All requested steps passed (also -h/--help).
#   1  CI=true (local use only), unknown argument, or docker (Docker mode)
#      or go (--no-docker) not found.
#   2  An option without its value.
#   N  The first failing step (lint, test, build) exits with its own code.
# EXAMPLE:
#   scripts/ci_go.sh --skip-build
# ----------------------------------------------------
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_HELPERS_DIR="${SCRIPT_HELPERS_DIR:-$(cd "$SCRIPT_DIR/.." && pwd)}"

# shellcheck source=/dev/null
source "$SCRIPT_HELPERS_DIR/helpers.sh"
shlib_import help logging ci_defaults guards

# step <prefix> <command> <runner...>; logs the command as typed and runs it
# through guards_run_untrusted (lib/guards.sh): what the project's tools print
# goes to stderr with the prefix, and no line of it is a GitHub workflow command.
step() {
  local prefix="$1" cmd="$2"; shift 2
  log_info "$(guards_typed_e "$cmd")"
  guards_run_untrusted "$prefix" "$@" "$cmd"
}

WORKDIR="."
SKIP_LINT=false
SKIP_TEST=false
SKIP_BUILD=false
LINT_CMD="go mod tidy && test -z \"\$(gofmt -l .)\" && go vet ./..."
TEST_CMD='go test -v ./...'
BUILD_CMD='go build -v ./...'
USE_DOCKER=true
IMAGE_TAG="$CI_DEFAULT_GO_VERSION"
IMAGE_OVERRIDE=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --workdir) require_value "$@" || exit 2; WORKDIR="$2"; shift 2;;
    --skip-lint) SKIP_LINT=true; shift;;
    --skip-test) SKIP_TEST=true; shift;;
    --skip-build) SKIP_BUILD=true; shift;;
    --lint-cmd) require_value "$@" || exit 2; LINT_CMD="$2"; shift 2;;
    --test-cmd) require_value "$@" || exit 2; TEST_CMD="$2"; shift 2;;
    --build-cmd) require_value "$@" || exit 2; BUILD_CMD="$2"; shift 2;;
    --version) require_value "$@" || exit 2; IMAGE_TAG="$2"; shift 2;;
    --image) require_value "$@" || exit 2; IMAGE_OVERRIDE="$2"; shift 2;;
    --no-docker) USE_DOCKER=false; shift;;
    -h|--help) show_help "${BASH_SOURCE[0]}"; exit 0;;
    *) echo "Unknown arg: $1" >&2; exit 1;;
  esac
done

# After argument parsing, so -h/--help still works under CI=true.
if [[ "${CI:-}" == "true" ]]; then
  echo "This script is intended for local use only." >&2
  exit 1
fi

if [[ -n "$IMAGE_OVERRIDE" ]]; then
  IMAGE="$IMAGE_OVERRIDE"
else
  IMAGE="${CI_DEFAULT_GO_IMAGE}:${IMAGE_TAG}"
fi

if [[ "$USE_DOCKER" == "true" ]]; then
  if ! command -v docker >/dev/null 2>&1; then
    log_error "docker is required when running in Docker mode (default). Use --no-docker to run on the host instead."
    exit 1
  fi
  ABS_WORKDIR="$(cd "$WORKDIR" && pwd)"
  # GOCACHE as well as GOMODCACHE. The container runs as the host user, who has
  # no home inside it, so HOME is / and Go puts its build cache at /.cache --
  # not writable, and the run dies with
  #   failed to initialize build cache at /.cache/go-build: mkdir /.cache: permission denied
  # GOMODCACHE was already redirected for this reason; GOCACHE was missed, so
  # the failure only moved rather than going away.
  DOCKER_CMD=(docker run --pull=always --rm -t -u "$(id -u):$(id -g)" -e GOMODCACHE=/tmp/go-cache -e GOCACHE=/tmp/go-build -v "$ABS_WORKDIR":/work -w /work)
  if [[ -n "${HOME:-}" ]]; then
    HOST_GOMODCACHE="${HOME}/.cache/go"
    mkdir -p "$HOST_GOMODCACHE"
    DOCKER_CMD+=(-v "$HOST_GOMODCACHE":/tmp/go-cache)
    # The build cache is mounted for the same reason the module cache is, and it
    # is the one that costs time: compiling the dependency graph is most of a Go
    # lint or test run. Measured on a real consumer, the same job takes 21s with
    # a cold build cache and 7s with a warm one. Redirecting GOCACHE without
    # mounting it would keep the helper working and make every run a cold one.
    HOST_GOCACHE="${HOME}/.cache/go-build"
    mkdir -p "$HOST_GOCACHE"
    DOCKER_CMD+=(-v "$HOST_GOCACHE":/tmp/go-build)
  fi
  # bash -c, not -lc. A login shell sources /etc/profile, which replaces PATH
  # with its own default -- and the golang image keeps the toolchain in
  # /usr/local/go/bin, which that default does not contain. Every Docker-mode
  # run therefore failed with `go: command not found` and exit 127:
  #
  #   docker run --rm golang:1.22 bash -c  'go version'  -> go version go1.22.12
  #   docker run --rm golang:1.22 bash -lc 'go version'  -> bash: go: command not found
  #
  # A container's environment comes from the image, so the login shell had
  # nothing to add and one thing to destroy. The host path below keeps -l, where
  # a developer's own profile is what puts go on PATH.
  DOCKER_CMD+=("$IMAGE" bash -c)
  if [[ "$SKIP_LINT" == "false" ]]; then
    step lint "$LINT_CMD" "${DOCKER_CMD[@]}"
  fi
  if [[ "$SKIP_TEST" == "false" ]]; then
    step test "$TEST_CMD" "${DOCKER_CMD[@]}"
  fi
  if [[ "$SKIP_BUILD" == "false" ]]; then
    step build "$BUILD_CMD" "${DOCKER_CMD[@]}"
  fi
else
  if ! command -v go >/dev/null 2>&1; then
    log_error "go is required on PATH."
    exit 1
  fi
  pushd "$WORKDIR" >/dev/null
  if [[ "$SKIP_LINT" == "false" ]]; then
    step lint "$LINT_CMD" bash -lc
  fi
  if [[ "$SKIP_TEST" == "false" ]]; then
    step test "$TEST_CMD" bash -lc
  fi
  if [[ "$SKIP_BUILD" == "false" ]]; then
    step build "$BUILD_CMD" bash -lc
  fi
  popd >/dev/null
fi
