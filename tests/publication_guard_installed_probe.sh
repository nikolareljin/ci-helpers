#!/usr/bin/env bash
# SCRIPT: publication_guard_installed_probe.sh
# DESCRIPTION: Run in a job after the publication guard, by the self-test
#              jobs that install it on Linux, macOS and Windows: the hooks
#              are git's one config entry, gh is the guard's wrapper and
#              starts gh, and a plain commit passes through the hooks.
# USAGE: bash tests/publication_guard_installed_probe.sh copy|action
#        copy: installed by the library step; its checkout must be gone.
#        action: installed by the publication-guard action.
# ENVIRONMENT:
#   GIT_CONFIG_COUNT, GIT_CONFIG_KEY_0, GIT_CONFIG_VALUE_0, GITLEAKS_BIN
#                What the guard wrote to GITHUB_ENV.
#   RUNNER_TEMP  Where the probe repository goes.
# ----------------------------------------------------
set -euo pipefail

fail() { echo "::error::$*"; exit 1; }

case "${1:-}" in
  copy) [[ ! -e .ci-helpers-security ]] || fail "the guard's checkout is still in the workspace" ;;
  action) ;;
  *) fail "usage: publication_guard_installed_probe.sh copy|action" ;;
esac
[[ "${GIT_CONFIG_COUNT:-}" == 1 && "${GIT_CONFIG_KEY_0:-}" == core.hooksPath ]] \
  || fail "the hooks are not git's one config entry"
for hook in pre-push pre-commit commit-msg; do
  [[ -f "${GIT_CONFIG_VALUE_0:-}/$hook" ]] || fail "no $hook hook"
done
[[ -n "${GITLEAKS_BIN:-}" && -f "$GITLEAKS_BIN" ]] || fail "no gitleaks for the hooks"
case "$(command -v gh)" in
  */publication-hooks-*/bin/gh) ;;
  *) fail "gh is $(command -v gh), not the guard's wrapper" ;;
esac
gh --version > /dev/null || fail "the gh wrapper does not start gh"
[[ -z "$(find "${GIT_CONFIG_VALUE_0%/hooks}" -type d ! -perm -u+w)" ]] \
  || fail "the guard's stage holds a read-only directory"

probe="$(mktemp -d "${RUNNER_TEMP:?}/guard-probe.XXXXXX")"
git init -q "$probe"
echo plain > "$probe/a.txt"
git -C "$probe" add a.txt
git -C "$probe" -c user.name=probe -c user.email=probe@example.com commit -q -m "probe: a plain file" \
  || fail "a plain commit did not pass the guard's hooks"
echo "ok: the publication guard is installed for the rest of the job ($1)"
