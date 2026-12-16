#!/usr/bin/env bash
# SCRIPT: docs_refresh_real_docforge.sh
# DESCRIPTION: The docforge release pinned in toolchain-pins.env, for real:
#              scripts/install_docforge.sh fetches it from its repository
#              and installs its packages from PyPI by sha256, and
#              scripts/docs_refresh.sh generate runs it on a small
#              repository with two roots. The provider is
#              tests/docforge_llm_stub.py on 127.0.0.1 (docforge's
#              openai_compat provider), so no key is spent.
#              Checked: the arguments docs-refresh.yml passes are ones this
#              docforge accepts, an absolute --output-dir keeps the
#              checkout clean, an absolute --config is the file it reads
#              (the source directory's, not the root's), the key reaches
#              the provider as a Bearer token, the files are the three
#              docforge names, and the check accepts this docforge's own
#              default and example configs.
#              tests/docs_refresh_verdicts.sh covers the rest with a
#              stand-in docforge and no network.
# USAGE: bash tests/docs_refresh_real_docforge.sh
# NEEDS: network (the docforge repository, PyPI), git, tar, python3 3.10 or
#        later with venv.
# ----------------------------------------------------
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="$(mktemp -d)"
work="$(cd "$work" && pwd -P)"
stub_pid=""
cleanup() {
  if [[ -n "$stub_pid" ]]; then kill "$stub_pid" 2>/dev/null || true; fi
  rm -rf "$work"
}
trap cleanup EXIT
fail() { echo "FAIL $*" >&2; exit 1; }

mkdir "$work/rt" "$work/out" "$work/home"
# As the workflow's install step starts it: PATH and nothing else of the
# job's, so a Python from actions/setup-python runs without the
# LD_LIBRARY_PATH that action exports.
env -i PATH="$PATH" HOME="$work/home" TOOLCHAIN_PINS="$root/toolchain-pins.env" RUNNER_TEMP="$work/rt" \
  bash "$root/scripts/install_docforge.sh" > "$work/install.out" \
  || fail "install_docforge.sh failed"
docforge="$(sed -n 's/^docforge=//p' "$work/install.out")"
python="$(sed -n 's/^python=//p' "$work/install.out")"
pinned="$(sed -n 's/^DOCFORGE_COMMIT=//p' "$root/toolchain-pins.env")"
[[ "$(sed -n 's/^commit=//p' "$work/install.out")" == "$pinned" && -f "$docforge/generate.py" && -x "$python" ]] \
  || fail "the install did not leave the pinned docforge and a Python for it"
echo "ok   docforge $(sed -n 's/^version=//p' "$work/install.out") at $pinned installs with hash-checked packages"

python3 "$root/tests/docforge_llm_stub.py" "$work/port" "$work/requests" &
stub_pid=$!
for _ in $(seq 1 50); do [[ -s "$work/port" ]] && break; sleep 0.1; done
[[ -s "$work/port" ]] || fail "the stand-in provider did not start"
port="$(cat "$work/port")"

src="$work/src"
mkdir -p "$src/services/api"
(
  cd "$src"
  export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
  git -c init.defaultBranch=main init -q .
  printf '# Fixture\n\nA fixture.\n' > README.md
  printf '# API\n' > services/api/README.md
  # Two configs under one name: the model shows which one docforge read.
  printf 'project:\n  name: Fixture\nai:\n  provider: openai_compat\n  base_url: http://127.0.0.1:%s/v1\n  model: root-model\n' "$port" > .docforge.yml
  printf 'project:\n  name: Fixture\nai:\n  provider: openai_compat\n  base_url: http://127.0.0.1:%s/v1\n  model: api-model\n' "$port" > services/api/.docforge.yml
  git add -A
  git -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -q -m "feat: a fixture"
)

env -i PATH="$PATH" HOME="$work/home" RUNNER_TEMP="$work/rt" GITHUB_OUTPUT="$work/generate.out" \
  SOURCE_ROOT="$src" DOCFORGE_DIR="$docforge" DOCFORGE_PYTHON="$python" OUT_DIR="$work/out" \
  DOCFORGE_API_KEY=stand-in-key GITHUB_TOKEN=must-not-reach-the-provider ALLOW_CUSTOM_ENDPOINT=true \
  SOURCE_DIRS=$'.\nservices/api' OUTPUT_DIRS=$'docs\nservices/api/docs' DOCFORGE_ONLY=both UPDATE_MODE=pr \
  PR_BRANCH=docs/docforge-refresh PR_TITLE=docs COMMIT_MESSAGE=docs COMMIT_USER_NAME=fixture \
  COMMIT_USER_EMAIL=fixture@example.invalid bash "$root/scripts/docs_refresh.sh" generate > "$work/generate.log" 2>&1 \
  || { sed 's/^/     | /' "$work/generate.log"; fail "docs_refresh.sh generate failed with the real docforge"; }

want="docs/ docs/0/ docs/0/DEVELOPER.md docs/0/NOTEBOOKLM.md docs/0/USER_GUIDE.md docs/1/ docs/1/DEVELOPER.md docs/1/NOTEBOOKLM.md docs/1/USER_GUIDE.md "
got="$(tar -tzf "$work/out/docs.tar.gz" | sort | tr '\n' ' ')"
[[ "$got" == "$want" && "$(sed -n 's/^files=//p' "$work/generate.out")" == 6 ]] || fail "the tarball holds: $got"
[[ -z "$(git -C "$src" status --porcelain)" ]] || fail "docforge wrote into the checkout: $(git -C "$src" status --porcelain)"
python3 - "$work/requests" <<'PY' || fail "the provider did not get four requests with the key as a Bearer token"
import json, sys
calls = [json.loads(l) for l in open(sys.argv[1])]
assert len(calls) == 4, len(calls)
assert all(c["path"] == "/v1/chat/completions" and c["authorization"] == "Bearer stand-in-key" for c in calls), calls
assert [c["model"] for c in calls] == ["root-model", "root-model", "api-model", "api-model"], [c["model"] for c in calls]
PY
echo "ok   the pinned docforge takes --repo-path, --output-dir, an absolute --config and --only, reads the config of each source directory, writes its three files outside the checkout for each root, and sends the key to the provider only"

# The check accepts this docforge's own default config and its example
# config, and the copy of the defaults that tests/docs_refresh_verdicts.sh
# uses is this docforge's.
mkdir "$work/defaults" "$work/example"
"$python" -I - "$docforge" "$work/defaults/.docforge.yml" "$root/tests/fixtures/docs-refresh/default-config.yml" <<'PY' || fail "tests/fixtures/docs-refresh/default-config.yml is not the pinned docforge's _DEFAULT_CONFIG"
import sys
sys.path.insert(0, sys.argv[1])
import yaml
import generate
with open(sys.argv[2], "w", encoding="utf-8") as f:
    yaml.safe_dump(generate._DEFAULT_CONFIG, f)
with open(sys.argv[3], encoding="utf-8") as f:
    assert yaml.safe_load(f) == generate._DEFAULT_CONFIG
assert generate._DEFAULT_CONFIG_NAMES == (".docforge.yml", ".docforge.yaml", "docforge.yml", "docforge.yaml")
PY
cp "$docforge/docforge.example.yml" "$work/example/.docforge.yml"
for d in defaults example; do
  got="$("$python" -I "$root/scripts/docforge/check_source.py" "$work/$d" "$work/$d" "" false)" \
    || fail "the check refuses the pinned docforge's $d config"
  [[ "$got" == "$work/$d/.docforge.yml" ]] || fail "the check prints '$got' for the $d config"
done
echo "ok   the pinned docforge's default config and its example config pass the check"
