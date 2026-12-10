#!/usr/bin/env bash
# SCRIPT: lint_parity_test.sh
# DESCRIPTION: .githooks/pre-push lints as CI does. The severity, paths and
#              exclude in scripts/lint_shell_and_workflows.sh equal the ones
#              in shell.yml, self-test.yml and workflow-yaml-check.yml; the
#              hook runs it; an info note passes and a warning fails; a
#              missing shellcheck or actionlint fails by name, and so does
#              an actionlint other than the ACTIONLINT_IMAGE tag. With --rev
#              it checks that commit, not the working tree.
# USAGE: bash tests/lint_parity_test.sh
# EXIT CODES:
#   0  Every case passed.
#   1  A case failed.
# ----------------------------------------------------
set -uo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
script="$root/scripts/lint_shell_and_workflows.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail=0
bad() { echo "FAIL $*"; fail=1; }

[[ -x "$script" ]] || { echo "FAIL $script is missing or not executable"; exit 1; }

value() { awk -F'"' -v k="$1=" 'index($0, k) == 1 { print $2; exit }' "$script"; }
# The default of a shell.yml input: the first `default:` after its name.
default_of() {
  awk -v k="      $1:" '$0 == k { f = 1; next } f && /default:/ { sub(/.*default: */, ""); gsub(/"/, ""); print; exit }' \
    "$root/.github/workflows/shell.yml"
}

[[ "$(value severity)" == "$(default_of shellcheck_severity)" ]] || bad "severity differs from shell.yml"
[[ "$(value shell_paths)" == "$(default_of shellcheck_paths)" ]] || bad "paths differ from shell.yml"
[[ "$(value exclude)" == "$(default_of exclude_glob)" ]] || bad "exclude differs from shell.yml"
grep -q "SHELLCHECK_OPTS=\"-S $(value severity)\"" "$root/.github/workflows/workflow-yaml-check.yml" \
  || bad "actionlint severity differs from workflow-yaml-check.yml"
# self-test.yml checks this repository with the shell.yml defaults: no overrides.
awk '/^  shell-checks-this-repository:/ { f = 1; next } f && /^  [a-z]/ { exit } f' "$root/.github/workflows/self-test.yml" \
  | grep -q -E 'shellcheck_(paths|severity)|exclude_glob' && bad "self-test.yml overrides the shell.yml defaults"
grep -q 'scripts/lint_shell_and_workflows.sh" --rev "$sha"' "$root/.githooks/pre-push" || bad "pre-push does not lint the pushed commits"

# A scratch repository with the script, an info-only script and a vendored one.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
repo="$work/repo"
mkdir -p "$repo/scripts/script-helpers"
git init -q "$repo"
cp "$script" "$repo/scripts/"
cp "$root/toolchain-pins.env" "$repo/"
pin="$(awk -F= '$1 == "ACTIONLINT_IMAGE" { print $2; exit }' "$root/toolchain-pins.env")"
pin="${pin%%@*}"; pin="${pin##*:}"
printf '#!/usr/bin/env bash\nx="a b"\necho $x\n' > "$repo/scripts/info.sh"            # SC2086, info
printf '#!/usr/bin/env bash\nfor f in $(ls); do :; done\n' > "$repo/scripts/script-helpers/v.sh"  # SC2045, error

# Stub tools that record their arguments and environment.
stubs="$work/stubs"
mkdir -p "$stubs"
printf '#!/usr/bin/env bash\necho "$*" > "%s/shellcheck.args"\n' "$work" > "$stubs/shellcheck"
# actionlint -version prints the version first, as the real one does.
printf '#!/usr/bin/env bash\nif [[ "$1" == -version ]]; then echo "${STUB_VERSION:-%s}"; exit 0; fi\necho "$SHELLCHECK_OPTS|$*" > "%s/actionlint.args"\n' "$pin" "$work" > "$stubs/actionlint"
chmod +x "$stubs"/*

# A PATH with only the commands the script needs, and neither tool.
bare="$work/bare"
mkdir -p "$bare"
for c in bash git find sort sed env awk mktemp tar rm mkdir; do ln -s "$(command -v "$c")" "$bare/$c"; done

(cd "$repo" && PATH="$stubs:$bare" bash scripts/lint_shell_and_workflows.sh) >/dev/null 2>&1 || bad "stub run failed"
[[ "$(cat "$work/shellcheck.args" 2>/dev/null)" == "-S warning scripts/info.sh scripts/lint_shell_and_workflows.sh" ]] \
  || bad "shellcheck args: $(cat "$work/shellcheck.args" 2>/dev/null)"
[[ "$(cat "$work/actionlint.args" 2>/dev/null)" == "-S warning|-color=false" ]] \
  || bad "actionlint args: $(cat "$work/actionlint.args" 2>/dev/null)"

# The v prefix of a go-built actionlint matches; another version does not.
(cd "$repo" && STUB_VERSION="v$pin" PATH="$stubs:$bare" bash scripts/lint_shell_and_workflows.sh) >/dev/null 2>&1 \
  || bad "actionlint v$pin was refused"
out="$(cd "$repo" && STUB_VERSION=0.0.1 PATH="$stubs:$bare" bash scripts/lint_shell_and_workflows.sh 2>&1)"; rc=$?
[[ "$rc" -eq 2 ]] || bad "actionlint 0.0.1: exit $rc, want 2"
[[ "$out" == *"0.0.1"*"$pin"* && "$out" == *"go install github.com/rhysd/actionlint/cmd/actionlint@v$pin"* ]] \
  || bad "actionlint 0.0.1: message lacks both versions or the install command"

for tool in shellcheck actionlint; do
  only="$work/only-$tool"
  mkdir -p "$only"
  other=actionlint; [[ "$tool" == actionlint ]] && other=shellcheck
  ln -s "$stubs/$other" "$only/$other"
  out="$(cd "$repo" && PATH="$only:$bare" bash scripts/lint_shell_and_workflows.sh 2>&1)"; rc=$?
  [[ "$rc" -eq 2 ]] || bad "missing $tool: exit $rc, want 2"
  [[ "$out" == *"$tool is not on PATH"* ]] || bad "missing $tool: no message naming it"
done

# The real shellcheck, when present: an info note passes, a warning fails.
if command -v shellcheck >/dev/null 2>&1; then
  real="$work/real"
  mkdir -p "$real"
  ln -s "$(command -v shellcheck)" "$real/shellcheck"
  ln -s "$stubs/actionlint" "$real/actionlint"
  (cd "$repo" && PATH="$real:$bare" bash scripts/lint_shell_and_workflows.sh) >/dev/null 2>&1 \
    || bad "an info note failed the lint"
  printf '#!/usr/bin/env bash\nunused=1\n' > "$repo/scripts/warn.sh"                 # SC2034, warning
  (cd "$repo" && PATH="$real:$bare" bash scripts/lint_shell_and_workflows.sh) >/dev/null 2>&1 \
    && bad "a warning passed the lint"

  # --rev checks the commit: the untracked warn.sh does not fail it, and a
  # warning committed and then fixed only in the working tree is not missed.
  git -C "$repo" add scripts/info.sh scripts/lint_shell_and_workflows.sh toolchain-pins.env
  git -C "$repo" -c user.name=t -c user.email=t@example.invalid commit -q -m clean
  (cd "$repo" && PATH="$real:$bare" bash scripts/lint_shell_and_workflows.sh --rev HEAD) >/dev/null 2>&1 \
    || bad "--rev: an untracked file failed the commit"
  git -C "$repo" add scripts/warn.sh
  git -C "$repo" -c user.name=t -c user.email=t@example.invalid commit -q -m warn
  rm "$repo/scripts/warn.sh"
  (cd "$repo" && PATH="$real:$bare" bash scripts/lint_shell_and_workflows.sh --rev HEAD) >/dev/null 2>&1 \
    && bad "--rev: a warning in the commit passed"
  (cd "$repo" && PATH="$real:$bare" bash scripts/lint_shell_and_workflows.sh --rev nosuchrev) >/dev/null 2>&1; rc=$?
  [[ "$rc" -eq 2 ]] || bad "--rev nosuchrev: exit $rc, want 2"
else
  echo "skip: no shellcheck on PATH for the real-tool cases"
fi

[[ "$fail" -eq 0 ]] && echo "lint parity: ok"
exit "$fail"
