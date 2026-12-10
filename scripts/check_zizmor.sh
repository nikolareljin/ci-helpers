#!/usr/bin/env bash
# SCRIPT: check_zizmor.sh
# DESCRIPTION: Fail on every zizmor finding, with one exception: a
#              template-injection whose expression is exactly
#              inputs.<name>_command, an input that is shell code by design.
#              A finding that is deliberate carries a
#              `# zizmor: ignore[<audit>]` comment with its reason, which
#              zizmor honours. An audit whose fix another gate rejects is
#              switched off in .github/zizmor.yml, with its reason.
# USAGE: ./scripts/check_zizmor.sh [path ...]
# PARAMETERS:
#   path ...    Files or directories to audit (default: .github).
#   -h, --help  Show this help message.
# EXIT CODES:
#   0  No finding outside the exception.
#   1  One or more found; each is listed.
#   2  zizmor could not run.
# ----------------------------------------------------
# Functions the caller exported, before the first command: one named as a
# command this script starts, or as `set`, would run in place of it. The
# assignment turns posix mode on, where `unset` is the builtin whatever
# functions exist. The loop runs with it off again: bash 3.2 in posix mode
# does not unset a name with a hyphen. Posix mode turns inherit_errexit on
# and leaves it on (bash 4.4 and later; 3.2 has no such option), so it is
# turned off again.
POSIXLY_CORRECT=1
unset -f unset set compgen
unset -v POSIXLY_CORRECT fn
set -f; for fn in $(compgen -A function); do unset -f -- "$fn"; done
set +f; unset -v fn
shopt -u inherit_errexit 2>/dev/null || :
set -euo pipefail

# This script's own variables first: one the caller exported under the same
# name would stay exported and hand its value to every child.
unset -v errlog f l paths report
unset -v ZIZMOR_IMAGE

# zizmor 1.33.1, by digest: a tag can be repointed, a digest cannot.
# https://github.com/zizmorcore/zizmor/releases/tag/v1.33.1 (2026-11-22)
# The index digest of ghcr.io/zizmorcore/zizmor:1.33.1; the image's
# revision label is the tag's commit.
ZIZMOR_IMAGE="ghcr.io/zizmorcore/zizmor@sha256:ecd3ffe6158de1322e05a044ed43749bee12b1dccb7e1a7859bc6ac4b2a1c516"

paths=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) grep '^#[^!]' "$0" | sed 's/^# \?//'; exit 0 ;;
    -*) echo "Unknown argument: $1" >&2; exit 2 ;;
    *) paths+=("$1"); shift ;;
  esac
done
[[ ${#paths[@]} -gt 0 ]] || paths=(.github)

# zizmor exits non-zero whenever it finds anything, so its status alone says
# nothing; an empty or unparsable report is what means it did not run.
errlog="$(mktemp)"
trap 'rm -f "$errlog"' EXIT
report="$(docker run --rm -v "$PWD":/repo:ro -w /repo "$ZIZMOR_IMAGE" \
  --offline --format json "${paths[@]}" 2>"$errlog" || true)"

# shellcheck disable=SC2016 # the Python matches a literal ${{ }}
if ! hits="$(printf '%s' "$report" | python3 -c '
import json, re, sys
findings = json.load(sys.stdin)
for f in findings:
    # Every finding has a Primary location; the first one stands in if not.
    loc = next((l for l in f["locations"] if l["symbolic"].get("kind") == "Primary"),
               f["locations"][0])
    path = loc["symbolic"]["key"]["Local"]["verbatim_path"]
    span = loc["concrete"]["location"]["offset_span"]
    with open(path, "rb") as fh:
        text = fh.read()[span["start"]:span["end"]].decode()
    # The span is the expression body, with or without its ${{ }}.
    expr = re.sub(r"^\$\{\{|\}\}$", "", text.strip()).strip()
    if f["ident"] == "template-injection" and re.fullmatch(r"inputs\.\w+_command", expr):
        continue
    row = loc["concrete"]["location"]["start_point"]["row"] + 1
    note = loc["symbolic"].get("annotation", "")
    print("%s:%d: %s: %s: %s" % (path, row, f["ident"], note, (text.splitlines() or [""])[0][:80]))
')"; then
  echo "zizmor did not produce a report:" >&2
  tail -n 20 "$errlog" >&2
  exit 2
fi

if [[ -n "$hits" ]]; then
  echo "zizmor findings:" >&2
  printf '%s\n' "$hits" >&2
  exit 1
fi
echo "No zizmor finding outside inputs.<name>_command."
