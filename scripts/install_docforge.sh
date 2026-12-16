#!/usr/bin/env bash
# SCRIPT: install_docforge.sh
# DESCRIPTION: Fetch docforge at one commit and build a Python environment
#              for it. The commit is DOCFORGE_COMMIT from toolchain-pins.env,
#              or DOCFORGE_REF when the caller names another; either is 40
#              lower-case hex digits, never a tag or a branch. The commit
#              must be in the history of a tag or of the default branch of
#              the repository; git then fetches that commit alone and the
#              checkout must be exactly it. The
#              packages come from scripts/docforge/requirements.txt, each
#              checked against its sha256, wheels only: no setup script
#              runs. No secret is read.
# USAGE: TOOLCHAIN_PINS=<toolchain-pins.env> bash scripts/install_docforge.sh
# ENVIRONMENT:
#   TOOLCHAIN_PINS         The pins file (required).
#   DOCFORGE_REF           A commit to use in place of the pinned one.
#   DOCFORGE_REQUIREMENTS  The hash-pinned requirements file (default:
#                          docforge/requirements.txt beside this script).
#   DOCFORGE_SOURCE_URL    Where to fetch from (default:
#                          https://github.com/<DOCFORGE_REPOSITORY>.git).
#   DOCFORGE_PYTHON        The Python that builds the environment (default:
#                          python3 on PATH). 3.10 or later.
#   RUNNER_TEMP            Parent of the install directory (default: mktemp -d).
#   GITHUB_OUTPUT          Receives docforge=<dir>, python=<path>,
#                          commit=<40 hex> and version=<X.Y.Z or custom>.
# OUTPUT: the same four lines on stdout.
# EXIT CODES:
#   0  Fetched, verified and installed.
#   1  A missing tool, a commit that no tag and not the default branch
#      holds, or the fetch, the commit check or the install failed; nothing
#      is left behind.
#   2  Usage error, a ref that is not a commit id, or a missing pin.
# ----------------------------------------------------
# Functions the caller exported, before the first command: one named git,
# mktemp or set would run in place of it. The assignment turns posix mode
# on, where `unset` is the builtin whatever functions exist. The loop runs
# with it off again: bash 3.2 in posix mode does not unset a name with a
# hyphen. Posix mode turns inherit_errexit on and leaves it on (bash 4.4
# and later; 3.2 has no such option), so it is turned off again.
POSIXLY_CORRECT=1
unset -f unset set compgen
unset -v POSIXLY_CORRECT fn
set -f; for fn in $(compgen -A function); do unset -f -- "$fn"; done
set +f; unset -v fn
shopt -u inherit_errexit 2>/dev/null || :
set -euo pipefail

# This script's own variables first: one the caller exported under the same
# name would stay exported and hand its value to every child.
unset -v here repo version pinned commit label reqs url python tool dest installed src got venv genv hist found name
unset -v LC_ALL
export LC_ALL=C

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fail() { echo "::error::install_docforge: $*" >&2; exit 1; }
refuse() { echo "::error::install_docforge: $*" >&2; exit 2; }

[[ -n "${TOOLCHAIN_PINS:-}" && -f "$TOOLCHAIN_PINS" ]] || refuse "TOOLCHAIN_PINS is not a file."
pin() { sed -n "s/^$1=//p" "$TOOLCHAIN_PINS" | tail -n 1; }

repo="$(pin DOCFORGE_REPOSITORY)"
version="$(pin DOCFORGE_VERSION)"
pinned="$(pin DOCFORGE_COMMIT)"
[[ "$repo" =~ ^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$ ]] || refuse "DOCFORGE_REPOSITORY in the pins file is '$repo', not owner/repo."
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || refuse "DOCFORGE_VERSION in the pins file is '$version', not X.Y.Z."
[[ "$pinned" =~ ^[0-9a-f]{40}$ ]] || refuse "DOCFORGE_COMMIT in the pins file is not a 40-digit commit id."

# A tag or a branch names whatever its owner points it at next; a commit id
# names one tree. An abbreviated id is refused too: git would resolve it.
commit="${DOCFORGE_REF:-}"
if [[ -z "$commit" ]]; then
  commit="$pinned"
elif [[ ! "$commit" =~ ^[0-9a-f]{40}$ ]]; then
  refuse "docforge_ref must be a full commit id (40 lower-case hex digits); a tag or a branch name is refused. Leave it empty for docforge $version."
fi
if [[ "$commit" == "$pinned" ]]; then label="$version"; else label="custom"; fi

reqs="${DOCFORGE_REQUIREMENTS:-$here/docforge/requirements.txt}"
[[ -f "$reqs" && ! -L "$reqs" ]] || refuse "the requirements file $reqs is missing."
url="${DOCFORGE_SOURCE_URL:-https://github.com/${repo}.git}"
python="${DOCFORGE_PYTHON:-python3}"

for tool in git "$python"; do
  command -v "$tool" >/dev/null 2>&1 || fail "$tool is not on PATH; the runner needs git and Python 3.10 or later."
done
"$python" -I -c 'import sys; sys.exit(0 if sys.version_info >= (3, 10) else 1)' \
  || fail "$python is older than 3.10; the pinned packages need 3.10 or later."

# A private directory per run: a fixed path is shared by every job on a
# self-hosted runner, so one job could swap another's copy.
if [[ -n "${RUNNER_TEMP:-}" ]]; then
  dest="$(mktemp -d "${RUNNER_TEMP}/docforge.XXXXXX")"
else
  dest="$(mktemp -d)"
fi
chmod 700 "$dest"
installed=0
cleanup() { if [[ "$installed" != 1 ]]; then rm -rf -- "$dest"; fi; }
trap cleanup EXIT

# git with no configuration but its own, no prompt and no hook. Objects are
# checked as they arrive, so the commit id stands for the content.
src="$dest/src"
genv=(env GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0 GIT_NO_LAZY_FETCH=1
  git -c core.hooksPath=/dev/null -c core.fsmonitor= -c transfer.fsckObjects=true
  -c fetch.fsckObjects=true -c advice.detachedHead=false)
# The commit must be in the history of a tag or of the default branch of
# the repository. A host that serves any commit of a fork network by id
# would otherwise hand over one that exists only in a fork. The tags and
# the default branch are fetched without file contents, and the commit is
# looked for in the history that arrived.
hist="$dest/history.git"
"${genv[@]}" init -q --bare "$hist" || fail "cannot create a repository in $dest."
"${genv[@]}" -C "$hist" fetch -q --filter=blob:none --no-tags --no-recurse-submodules "$url" \
  '+HEAD:refs/docforge/default' '+refs/tags/*:refs/docforge/tags/*' \
  || fail "cannot fetch the tags and the default branch of $repo."
found=""
while IFS= read -r name; do
  if "${genv[@]}" -C "$hist" merge-base --is-ancestor "$commit" "$name" 2>/dev/null; then
    found="$name"
    break
  fi
done < <("${genv[@]}" -C "$hist" for-each-ref --format='%(refname)' refs/docforge/)
rm -rf -- "$hist"
[[ -n "$found" ]] \
  || fail "commit $commit is not in the history of a tag or of the default branch of $repo; a commit of a fork or of another branch is refused."

"${genv[@]}" init -q "$src" || fail "cannot create a repository in $dest."
"${genv[@]}" -C "$src" fetch -q --depth 1 --no-tags --no-recurse-submodules "$url" "$commit" \
  || fail "cannot fetch commit $commit of $repo."
got="$("${genv[@]}" -C "$src" rev-parse --verify -q 'FETCH_HEAD^{commit}' || true)"
[[ "$got" == "$commit" ]] || fail "the fetch returned '$got', not commit $commit."
"${genv[@]}" -C "$src" checkout -q --detach "$commit" || fail "cannot check out commit $commit."
got="$("${genv[@]}" -C "$src" rev-parse --verify -q HEAD || true)"
[[ "$got" == "$commit" ]] || fail "the checkout is at '$got', not commit $commit."
[[ -f "$src/generate.py" && ! -L "$src/generate.py" ]] || fail "commit $commit holds no generate.py; it is not docforge."
rm -rf -- "$src/.git"
echo "Fetched docforge $label at $commit"

# Wheels only and every one by sha256: pip refuses a package the file does
# not list, and no setup.py or build backend of a package runs.
venv="$dest/venv"
"$python" -I -m venv "$venv" || fail "cannot create a Python environment with $python -m venv."
"$venv/bin/python" -I -m pip install --quiet --disable-pip-version-check --no-input --no-cache-dir \
  --require-hashes --only-binary :all: --no-deps -r "$reqs" \
  || fail "cannot install the pinned packages from $reqs."
"$venv/bin/python" -I -c 'import httpx, yaml' || fail "the Python environment cannot import httpx and yaml."
installed=1

printf 'docforge=%s\npython=%s\ncommit=%s\nversion=%s\n' "$src" "$venv/bin/python" "$commit" "$label"
if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  printf 'docforge=%s\npython=%s\ncommit=%s\nversion=%s\n' "$src" "$venv/bin/python" "$commit" "$label" >> "$GITHUB_OUTPUT"
fi
