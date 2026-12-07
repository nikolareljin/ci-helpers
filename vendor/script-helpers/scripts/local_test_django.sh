#!/usr/bin/env bash
# SCRIPT: local_test_django.sh
# DESCRIPTION: Run a Django project's CI checks (migrations, makemigrations --check, manage.py test) through ci_django.sh, on the host or in a python image.
# USAGE: bash scripts/local_test_django.sh [--dir <path>] [--quick] [--docker]
#
# PARAMETERS:
#   --dir       Directory holding manage.py, relative to the repository root (default: .).
#   --quick     On the host, skip the dependency install. In a python image the
#               install always runs: the container starts empty.
#   --docker    Always run in the python image from lib/ci_defaults.sh.
#   -h, --help  Show this help and exit.
#
#   The host runs the checks when the project or the repository root has a
#   venv/ or .venv/, or when `python` on PATH accepts pip installs. Otherwise
#   (no `python`, or a PEP 668 "externally managed" interpreter) they run in
#   the python image.
# EXIT_CODES:
#   0  Every check passed.
#   1  A check failed, or bad arguments.
#   N  ci_django.sh's own code (2: an argument it refuses).
#   3  Nothing could be checked: the image is needed and docker is not installed. preflight reports it as SKIP.
# EXAMPLE:
#   bash scripts/local_test_django.sh --dir backend
# ----------------------------------------------------
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_HELPERS_DIR="${SCRIPT_HELPERS_DIR:-$(cd "$SCRIPT_DIR/.." && pwd)}"
# shellcheck source=/dev/null
source "$SCRIPT_HELPERS_DIR/lib/ci_defaults.sh"

# skip_exit <reason>; exit 3, which preflight reports as SKIP with this reason.
skip_exit() {
  echo "[local-test-django] $1" >&2
  if [[ -n "${PREFLIGHT_SKIP_FILE:-}" ]]; then printf '%s\n' "$1" > "$PREFLIGHT_SKIP_FILE"; fi
  exit 3
}

QUICK=false
USE_DOCKER=false
TEST_DIR="."

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) sed -n '2,/^# ----/p' "${BASH_SOURCE[0]}" | sed -e '/^# ---/d' -e 's/^# \{0,1\}//'; exit 0 ;;
    --quick) QUICK=true ;;
    --docker) USE_DOCKER=true ;;
    --dir)
      if [[ $# -lt 2 ]]; then
        echo "[local-test-django] --dir requires a path." >&2
        exit 1
      fi
      TEST_DIR="$2"
      shift
      ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
  shift
done

repo_root="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
# Absolute as given, relative against the repository root (tests/runner_dir_test.sh).
if [[ "$TEST_DIR" == /* ]]; then
  target="$TEST_DIR"
else
  target="$repo_root/$TEST_DIR"
fi
if [[ ! -d "$target" ]]; then
  echo "[local-test-django] Directory not found: $target" >&2
  exit 1
fi
if [[ ! -f "$target/manage.py" ]]; then
  echo "[local-test-django] No manage.py in $target." >&2
  exit 1
fi

# A project venv (in the Django directory, else at the repository root, as
# local_test_python.sh looks) provides `python` and accepts installs; ci_django.sh runs
# `python manage.py ...`, so it goes first on PATH.
venv=""
for v in "$target/venv" "$target/.venv" "$repo_root/venv" "$repo_root/.venv"; do
  if [[ -x "$v/bin/python" ]]; then venv="$v"; break; fi
done

# PEP 668: pip refuses to install into an externally managed interpreter. Inside
# an active venv the marker file is still found in the base stdlib, so a venv
# (prefix != base_prefix) counts as installable.
host_python_installable() {
  command -v python >/dev/null 2>&1 || return 1
  python -c 'import os,sys,sysconfig
if sys.prefix != getattr(sys, "base_prefix", sys.prefix): sys.exit(0)
sys.exit(1 if os.path.exists(os.path.join(sysconfig.get_path("stdlib"), "EXTERNALLY-MANAGED")) else 0)' 2>/dev/null
}

args=(--workdir "$target")
in_image=false
if [[ "$USE_DOCKER" == "false" && -n "$venv" ]]; then
  PATH="$venv/bin:$PATH"; export PATH
  echo "[local-test-django] Using the project venv at $venv"
elif [[ "$USE_DOCKER" == "false" ]] && host_python_installable; then
  echo "[local-test-django] Using the host python"
else
  image="${CI_DEFAULT_PYTHON_IMAGE}:${CI_DEFAULT_PYTHON_VERSION}"
  if ! command -v docker >/dev/null 2>&1; then
    if [[ "$USE_DOCKER" == "true" ]]; then
      skip_exit "--docker needs docker, which is not installed"
    fi
    skip_exit "no venv and no host python that accepts pip installs (PEP 668 or no 'python'), and docker is not installed to run $image"
  fi
  echo "[local-test-django] Using $image"
  args+=(--python-image "$image")
  in_image=true
fi
if [[ "$QUICK" == "true" && "$in_image" == "false" ]]; then
  args+=(--install-command "")
fi

# ci_django.sh exits with a failing step's own code. Its 3 (makemigrations
# --check --noinput on a rename) becomes 1, so 3 from here always means skip_exit.
rc=0
bash "$SCRIPT_HELPERS_DIR/scripts/ci_django.sh" "${args[@]}" || rc=$?
if [[ $rc -eq 3 ]]; then exit 1; fi
exit "$rc"
