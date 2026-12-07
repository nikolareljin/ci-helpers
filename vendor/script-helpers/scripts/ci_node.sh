#!/usr/bin/env bash
# SCRIPT: ci_node.sh
# DESCRIPTION: Run Node.js CI steps (install, lint, test, build) with configurable commands.
# USAGE: scripts/ci_node.sh [--workdir <path>] [--no-install] [--skip-lint] [--skip-test] [--skip-build]
# PARAMETERS:
#   --workdir <path>   Working directory for npm commands (default: current dir).
#   --no-install       Skip npm install step.
#   --skip-lint        Skip lint command.
#   --skip-test        Skip test command.
#   --skip-build       Skip build command.
#   --install-cmd <c>  Override install command (default: npm ci).
#   --lint-cmd <c>     Override lint command (default: npm run lint).
#   --test-cmd <c>     Override test command (default: npm run test).
#   --build-cmd <c>    Override build command (default: npm run build).
#   --version <tag>    Docker image tag (default: from ci_defaults module).
#   --image <img>      Docker image override (default: node:<version>).
#   --no-docker        Run on the host instead of Docker.
#   -h, --help         Show this help message.
# EXIT_CODES:
#   0  All requested steps passed (also -h/--help).
#   1  CI=true (local use only), unknown argument, or docker (Docker mode)
#      or npm (--no-docker) not found.
#   2  An option without its value.
#   N  The first failing step exits with its own code.
# EXAMPLE:
#   scripts/ci_node.sh --workdir web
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
NO_INSTALL=false
SKIP_LINT=false
SKIP_TEST=false
SKIP_BUILD=false
INSTALL_CMD="npm ci"
LINT_CMD="npm run lint"
TEST_CMD="npm run test"
BUILD_CMD="npm run build"
USE_DOCKER=true
IMAGE_TAG="$CI_DEFAULT_NODE_VERSION"
IMAGE_OVERRIDE=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --workdir) require_value "$@" || exit 2; WORKDIR="$2"; shift 2;;
    --no-install) NO_INSTALL=true; shift;;
    --skip-lint) SKIP_LINT=true; shift;;
    --skip-test) SKIP_TEST=true; shift;;
    --skip-build) SKIP_BUILD=true; shift;;
    --install-cmd) require_value "$@" || exit 2; INSTALL_CMD="$2"; shift 2;;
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
  IMAGE="${CI_DEFAULT_NODE_IMAGE}:${IMAGE_TAG}"
fi

if [[ "$USE_DOCKER" == "true" ]]; then
  if ! command -v docker >/dev/null 2>&1; then
    log_error "docker is required when running in Docker mode (default). Use --no-docker to run on the host instead."
    exit 1
  fi
  ABS_WORKDIR="$(cd "$WORKDIR" && pwd)"
  # CI=true unless set (this script refuses CI=true on the host, so it is
  # never inherited): with -t a watch-mode test runner otherwise waits for input.
  DOCKER_CMD=(docker run --pull=always --rm -t -u "$(id -u):$(id -g)" -e "CI=${CI:-true}" -e NPM_CONFIG_CACHE=/tmp/.npm -v "$ABS_WORKDIR":/work -w /work)
  if [[ -n "${HOME:-}" ]]; then
    mkdir -p "$HOME/.npm"
    DOCKER_CMD+=(-v "$HOME/.npm":/tmp/.npm)
  fi
  # bash -c, not -lc. A login shell sources /etc/profile, which replaces PATH
  # with a default built for a shell session. A container already has the
  # environment its image set; a login shell there has nothing to add and can
  # only take away. This cost every Docker-mode run in ci_go.sh: the golang
  # image keeps its toolchain in /usr/local/go/bin, which the profile default
  # does not carry, so every run exited 127.
  #
  # Measured 2026-09-22 against node:24-bookworm: the toolchain resolves under -c.
  DOCKER_CMD+=("$IMAGE" bash -c)
  if [[ "$NO_INSTALL" == "false" ]]; then
    step install "$INSTALL_CMD" "${DOCKER_CMD[@]}"
  fi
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
  if ! command -v npm >/dev/null 2>&1; then
    log_error "npm is required on PATH."
    exit 1
  fi
  pushd "$WORKDIR" >/dev/null
  if [[ "$NO_INSTALL" == "false" ]]; then
    step install "$INSTALL_CMD" bash -lc
  fi
  if [[ "$SKIP_LINT" == "false" ]]; then
    step lint "$LINT_CMD" bash -lc
  fi
  if [[ "$SKIP_TEST" == "false" ]]; then
    step test "$TEST_CMD" env "CI=${CI:-true}" bash -lc
  fi
  if [[ "$SKIP_BUILD" == "false" ]]; then
    step build "$BUILD_CMD" bash -lc
  fi
  popd >/dev/null
fi
