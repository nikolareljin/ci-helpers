#!/usr/bin/env bash
# SCRIPT: local_test_node.sh
# DESCRIPTION: Install dependencies, then run the lint, test and build scripts for Node/npm projects (each when package.json declares it). npm test runs with CI=true unless CI is set, so react-scripts test and vitest run once instead of watching.
# USAGE: bash scripts/local_test_node.sh [--quick] [--workspace <name>]
#
# PARAMETERS:
#   --dir     Project directory, relative to the repository root (default: .).
#   --quick       Skip install and build; run lint and tests against existing node_modules.
#   --workspace   Run tests only for a specific npm workspace (no lint or build).
#   -h, --help  Show this help and exit.
# EXIT_CODES:
#   0  Every check that ran passed.
#   1  A check failed, or bad arguments.
#   3  package.json declares no test script (lint and build still run first when
#      declared, and a failure there is exit 1), or --quick found dependencies declared and no node_modules.
#      preflight reports it as SKIP.
#   N  The failing tool's own exit code, passed through (set -e).
# EXAMPLE:
#   bash scripts/local_test_node.sh --quick
# ----------------------------------------------------
set -euo pipefail

# skip_exit <reason>; nothing could be checked. Exit 3, which preflight reports as
# SKIP with this reason (written to $PREFLIGHT_SKIP_FILE when preflight sets it).
# tests_failed <code>; the lint, test or build command failed. Its exit 3 becomes 1, so 3 from
# this runner always means skip_exit.
tests_failed() {
  [[ "$1" -eq 3 ]] && exit 1
  exit "$1"
}

skip_exit() {
  echo "[local-test-node] $1" >&2
  if [[ -n "${PREFLIGHT_SKIP_FILE:-}" ]]; then printf '%s\n' "$1" > "$PREFLIGHT_SKIP_FILE"; fi
  exit 3
}

QUICK=false
TEST_DIR="."
WORKSPACE=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) sed -n '2,/^# ----/p' "${BASH_SOURCE[0]}" | sed -e '/^# ---/d' -e 's/^# \{0,1\}//'; exit 0 ;;
    --quick) QUICK=true ;;
    --dir)
      if [[ $# -lt 2 ]]; then
        echo "[local-test-node] --dir requires a path." >&2
        exit 1
      fi
      TEST_DIR="$2"
      shift
      ;;
    --workspace)
      if [[ $# -lt 2 ]]; then
        echo "[local-test-node] --workspace requires a workspace name." >&2
        exit 1
      fi
      WORKSPACE="$2"
      shift
      ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
  shift
done

repo_root="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
# --dir is documented as relative to the repository root. preflight, which may
# be pointed at a subdirectory of a repository with --dir, resolves it to an
# absolute path first; an absolute value is honoured as given. Without this,
# `preflight --dir sub` in a git repository looked for sub/<stack> under the
# git root instead of under sub/, and reported the stack's directory missing.
if [[ "$TEST_DIR" == /* ]]; then
  target="$TEST_DIR"
else
  target="$repo_root/$TEST_DIR"
fi
if [[ ! -d "$target" ]]; then
  echo "[local-test-node] Directory not found: $target" >&2
  exit 1
fi
cd "$target"

if [[ ! -f package.json ]]; then
  echo "[local-test-node] No package.json found at repo root." >&2; exit 1
fi

if ! command -v npm &>/dev/null; then
  echo "[local-test-node] npm not found in PATH. Install Node.js/npm before running this script." >&2
  exit 1
fi

# No test script, or npm's placeholder that only fails, means there are no tests
# to run. Lint and build still run when declared: CI (ci_node.sh) runs them
# whether or not there are tests, and a broken build must not pass as "nothing
# to test". With none of the three there is nothing at all to check: say so
# (exit 3, a SKIP in preflight) before installing anything.
# Only when package.json was read: a malformed one falls through to npm, which
# reports it, instead of passing as "no test script".
has_test=true has_lint=false has_build=false
if [[ -z "$WORKSPACE" ]]; then
  if scripts_line="$(node -p "var s=(require('./package.json').scripts)||{}; [s.test||'', s.lint?1:0, s.build?1:0].join('\\n')" 2>/dev/null)"; then
    test_script="$(printf '%s\n' "$scripts_line" | sed -n 1p)"
    [[ "$(printf '%s\n' "$scripts_line" | sed -n 2p)" == "1" ]] && has_lint=true
    [[ "$(printf '%s\n' "$scripts_line" | sed -n 3p)" == "1" ]] && has_build=true
    if [[ -z "$test_script" || "$test_script" == *"no test specified"* ]]; then
      has_test=false
    fi
  fi
  [[ "$QUICK" == "true" ]] && has_build=false
  if [[ "$has_test" == "false" && "$has_lint" == "false" && "$has_build" == "false" ]]; then
    skip_exit "package.json declares no test script; nothing to test"
  fi
fi

# --quick (what pre-push runs) installs nothing. With dependencies declared and
# no node_modules, lint and tests would fail on a missing tool and refuse a push
# that checked nothing. A package.json with no dependencies needs no
# node_modules; one that does not parse goes on to npm, which reports it.
quick_deps_missing() {
  [[ "$QUICK" == "true" && ! -d node_modules ]] || return 1
  [[ "$(node -p "var p=require('./package.json'); Object.keys(Object.assign({},p.dependencies,p.devDependencies)).length>0" 2>/dev/null)" == true ]]
}
if quick_deps_missing; then
  skip_exit "--quick runs against installed dependencies and there is no node_modules; run npm ci, or preflight without --quick"
fi

if [[ "$QUICK" == "false" ]]; then
  echo "[local-test-node] Installing dependencies..."
  if [[ -f package-lock.json ]] || [[ -f npm-shrinkwrap.json ]]; then
    npm ci
  else
    echo "[local-test-node] No lockfile found; using npm install (consider committing package-lock.json)."
    npm install
  fi
fi

if [[ "$has_lint" == "true" ]]; then
  echo "[local-test-node] Running lint..."
  npm run lint || tests_failed $?
fi

# CI=true unless the caller set CI: react-scripts test and vitest (without run)
# watch without it, and a pre-push hook never returns. An explicit --watch
# still watches. Like CI, Jest then writes
# no new snapshots, so a test whose snapshot is missing fails.
if [[ -n "$WORKSPACE" ]]; then
  echo "[local-test-node] Testing workspace: $WORKSPACE"
  CI="${CI:-true}" npm test --workspace "$WORKSPACE" || tests_failed $?
elif [[ "$has_test" == "true" ]]; then
  echo "[local-test-node] Running tests..."
  CI="${CI:-true}" npm test || tests_failed $?
fi

if [[ "$has_build" == "true" ]]; then
  echo "[local-test-node] Running build..."
  npm run build || tests_failed $?
fi

if [[ "$has_test" == "false" ]]; then
  ran="lint"
  [[ "$has_build" == "true" ]] && ran="${ran} and build"
  [[ "$has_lint" == "true" ]] || ran="build"
  skip_exit "package.json declares no test script; ${ran} passed"
fi
echo "[local-test-node] Done."
