#!/usr/bin/env bash
# SCRIPT: ci_flutter.sh
# DESCRIPTION: Run Flutter CI steps (analyze, test, build) with configurable commands.
# USAGE: scripts/ci_flutter.sh [--workdir <path>] [--skip-analyze] [--skip-test] [--skip-build]
# PARAMETERS:
#   --workdir <path>   Working directory for flutter commands (default: current dir).
#   --skip-analyze     Skip flutter analyze.
#   --skip-test        Skip flutter test.
#   --skip-build       Skip flutter build step.
#   --build-cmd <c>    Override build command (default: flutter build appbundle --release).
#   --version <tag>    Docker image tag (default: from ci_defaults module).
#   --image <img>      Docker image override (default: ghcr.io/cirruslabs/flutter:<version>).
#   --digest <sha256>  Pin image to specific digest for supply-chain security (e.g., sha256:d18e04...).
#   --no-docker        Run on the host instead of Docker.
#   -h, --help         Show this help message.
# EXIT_CODES:
#   0  All requested steps passed (also -h/--help).
#   1  CI=true (local use only), unknown argument, bad --digest, or docker
#      (Docker mode) or flutter (--no-docker) not found.
#   2  An option without its value.
#   N  The first failing step exits with its own code.
# EXAMPLE:
#   scripts/ci_flutter.sh --workdir app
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
SKIP_ANALYZE=false
SKIP_TEST=false
SKIP_BUILD=false
BUILD_CMD="flutter build appbundle --release"
USE_DOCKER=true
IMAGE_TAG="$CI_DEFAULT_FLUTTER_VERSION"
IMAGE_OVERRIDE=""
DIGEST=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --workdir) require_value "$@" || exit 2; WORKDIR="$2"; shift 2;;
    --skip-analyze) SKIP_ANALYZE=true; shift;;
    --skip-test) SKIP_TEST=true; shift;;
    --skip-build) SKIP_BUILD=true; shift;;
    --build-cmd) require_value "$@" || exit 2; BUILD_CMD="$2"; shift 2;;
    --version) require_value "$@" || exit 2; IMAGE_TAG="$2"; shift 2;;
    --image) require_value "$@" || exit 2; IMAGE_OVERRIDE="$2"; shift 2;;
    --digest) require_value "$@" || exit 2; DIGEST="$2"; shift 2;;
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
  IMAGE="${CI_DEFAULT_FLUTTER_IMAGE}:${IMAGE_TAG}"
fi

# Apply digest to image if provided
if [[ -n "$DIGEST" ]]; then
  # Validate digest format
  if [[ ! "$DIGEST" =~ ^sha256:[a-f0-9]{64}$ ]]; then
    log_error "Invalid digest format. Expected sha256:<64-hex-chars>, got: $DIGEST"
    exit 1
  fi
  # Check if IMAGE already contains a digest
  if [[ "$IMAGE" =~ @sha256: ]]; then
    log_error "Image already contains a digest. Use --image without digest or omit --digest parameter."
    exit 1
  fi
  IMAGE="${IMAGE}@${DIGEST}"
fi

if [[ "$USE_DOCKER" == "true" ]]; then
  if ! command -v docker >/dev/null 2>&1; then
    log_error "docker is required when running in Docker mode (default). Use --no-docker to run on the host instead."
    exit 1
  fi
  ABS_WORKDIR="$(cd "$WORKDIR" && pwd)"
  DOCKER_CMD=(docker run --pull=always --rm -t -u "$(id -u):$(id -g)" -e PUB_CACHE=/tmp/.pub-cache -v "$ABS_WORKDIR":/work -w /work)
  if [[ -n "${HOME:-}" ]]; then
    mkdir -p "$HOME/.pub-cache"
    DOCKER_CMD+=(-v "$HOME/.pub-cache":/tmp/.pub-cache)
  fi
  # bash -c, not -lc. A login shell sources /etc/profile, which replaces PATH
  # with a default built for a shell session. A container already has the
  # environment its image set; a login shell there has nothing to add and can
  # only take away. This cost every Docker-mode run in ci_go.sh: the golang
  # image keeps its toolchain in /usr/local/go/bin, which the profile default
  # does not carry, so every run exited 127.
  #
  # Measured 2026-09-22 against ghcr.io/cirruslabs/flutter:3.38.8: the toolchain resolves under -c.
  DOCKER_CMD+=("$IMAGE" bash -c)
  if [[ "$SKIP_ANALYZE" == "false" ]]; then
    step analyze "flutter analyze" "${DOCKER_CMD[@]}"
  fi
  if [[ "$SKIP_TEST" == "false" ]]; then
    step test "flutter test" "${DOCKER_CMD[@]}"
  fi
  if [[ "$SKIP_BUILD" == "false" ]]; then
    step build "$BUILD_CMD" "${DOCKER_CMD[@]}"
  fi
else
  if ! command -v flutter >/dev/null 2>&1; then
    log_error "flutter is required on PATH."
    exit 1
  fi
  pushd "$WORKDIR" >/dev/null
  if [[ "$SKIP_ANALYZE" == "false" ]]; then
    step analyze "flutter analyze" bash -c
  fi
  if [[ "$SKIP_TEST" == "false" ]]; then
    step test "flutter test" bash -c
  fi
  if [[ "$SKIP_BUILD" == "false" ]]; then
    step build "$BUILD_CMD" bash -lc
  fi
  popd >/dev/null
fi
