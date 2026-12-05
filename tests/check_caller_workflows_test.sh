#!/usr/bin/env bash
# scripts/check_caller_workflows.py against fixture callers and planted edge
# cases: a correct caller passes, a duplicate trigger fails, a missing
# concurrency group warns (and fails with --concurrency error).
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CHECK=(python3 "${ROOT_DIR}/scripts/check_caller_workflows.py")
FIX="${ROOT_DIR}/tests/fixtures/workflow-lint"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail=0

# expect <want rc> <grep pattern or -> <args...>
expect() {
  local want="$1" pat="$2" rc=0 out
  shift 2
  out="$("${CHECK[@]}" "$@" 2>&1)" || rc=$?
  if [[ "$rc" -ne "$want" ]]; then
    echo "FAIL: $* exited $rc, want $want"; echo "$out"; fail=1; return
  fi
  if [[ "$pat" != "-" ]] && ! grep -qE -- "$pat" <<<"$out"; then
    echo "FAIL: $* output lacks /$pat/"; echo "$out"; fail=1; return
  fi
  echo "ok: $* -> $rc"
}

expect 0 "0 error\(s\), 0 warning" "$FIX/good"
expect 0 "0 error\(s\), 0 warning" --concurrency error "$FIX/good"
expect 1 "::error file=.*ci.yml::.*push to release/\*" "$FIX/duplicate-trigger"
expect 0 "::warning file=.*ci.yml::.*no concurrency" "$FIX/missing-concurrency"
expect 1 "::error file=.*ci.yml::.*no concurrency" --concurrency error "$FIX/missing-concurrency"

# Planted edge cases, one directory each.
plant() { mkdir -p "$work/$1"; cat > "$work/$1/w.yml"; }
plant list-form <<'YAML'
on: [push, pull_request]
concurrency: x
jobs: {a: {runs-on: ubuntu-latest, steps: [{run: echo}]}}
YAML
expect 1 "push to every branch" "$work/list-form"

plant ignore <<'YAML'
on:
  pull_request:
  push:
    branches-ignore: [gh-pages]
concurrency: x
jobs: {a: {runs-on: ubuntu-latest, steps: [{run: echo}]}}
YAML
expect 1 "branches-ignore" "$work/ignore"

plant master <<'YAML'
on:
  pull_request:
  push:
    branches: [master]
concurrency: x
jobs: {a: {runs-on: ubuntu-latest, steps: [{run: echo}]}}
YAML
expect 1 "push to master" "$work/master"
expect 0 "0 error" --default-branch master "$work/master"

plant negated <<'YAML'
on:
  pull_request:
  push:
    branches: ["**", "!main"]
concurrency: x
jobs: {a: {runs-on: ubuntu-latest, steps: [{run: echo}]}}
YAML
expect 1 "push to \*\*" "$work/negated"

plant one-job-missing <<'YAML'
on: pull_request
jobs:
  a: {runs-on: ubuntu-latest, concurrency: x, steps: [{run: echo}]}
  b: {runs-on: ubuntu-latest, steps: [{run: echo}]}
YAML
expect 1 "no concurrency" --concurrency error "$work/one-job-missing"

plant not-yaml <<'YAML'
on: [pull_request
YAML
expect 2 "does not parse" "$work/not-yaml"
expect 2 "not a directory" "$work/absent"

[[ "$fail" -eq 0 ]] && echo "check_caller_workflows: all cases pass"
exit "$fail"
