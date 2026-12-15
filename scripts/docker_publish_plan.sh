#!/usr/bin/env bash
# SCRIPT: docker_publish_plan.sh
# DESCRIPTION: Decide the tags an image is pushed under and whether this run
#              pushes at all, from the workflow inputs and the ref the run is
#              on. Reads no file and no secret, and starts no network call.
#              The primary tag is TAG, or with TAG empty the version in the
#              ref: `release/X.Y.Z` (a branch, or the head of a pull request)
#              and the tags `X.Y.Z` and `vX.Y.Z` give `X.Y.Z`, and so does
#              `release/vX.Y.Z`. TAG_SUFFIX is appended to it. Every tag
#              must be a valid image tag.
# USAGE: TAG=1.2.3 REF=refs/heads/main bash scripts/docker_publish_plan.sh
# ENVIRONMENT:
#   TAG                  Primary tag. Empty: read from the ref.
#   TAG_SUFFIX           Appended to the primary tag, e.g. `-rc.4`.
#   PUSH_LATEST          true: also `latest`.
#   TAG_SHA              true: also `sha-<first 7 of SHA>`.
#   TAG_BRANCH           true: also the branch name, each character outside
#                        A-Z a-z 0-9 _ . - replaced by `-`.
#   EXTRA_TAGS           More tags, separated by commas or line breaks.
#   DRY_RUN              true: push=false.
#   EVENT_NAME           The event that started the run.
#   PUSH_ON_PULL_REQUEST false: a pull_request or pull_request_target run
#                        gives push=false (default true).
#   PUBLISH_REF_PATTERN  An extended regular expression. Not empty and REF
#                        does not match it as a whole: push=false.
#   REF                  The full ref, e.g. refs/heads/release/1.2.3.
#   REF_NAME             Its short name, e.g. release/1.2.3.
#   REF_TYPE             branch or tag.
#   HEAD_REF             The head branch of a pull request, else empty.
#   SHA                  The commit, 40 hex.
#   GITHUB_OUTPUT        Receives tag, tags, push and reason.
# OUTPUT: tag=<primary>, tags=<comma-separated, primary first, no
#         duplicates>, push=<true|false>, reason=<why push is false, or empty>.
# EXIT CODES:
#   0  Planned.
#   2  No tag and none in the ref, a tag that is not valid, a SHA that is not
#      40 hex with TAG_SHA, a boolean that is not true or false, or a
#      PUBLISH_REF_PATTERN that is not a regular expression.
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
unset -v branch dry_run event extra push_on_pr joined name pattern primary push push_latest rc reason seen t tag_branch tag_re
unset -v tag_sha tags version version_re
unset -v LC_ALL

export LC_ALL=C

die() { echo "::error::$*" >&2; exit 2; }
# 0 a match, 1 none, 2 a pattern that is not a regular expression.
matches() { [[ "$1" =~ $2 ]]; }

tag_re='^[A-Za-z0-9_][A-Za-z0-9._-]{0,127}$'
version_re='^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$'

for name in TAG TAG_SUFFIX REF REF_NAME REF_TYPE HEAD_REF SHA PUBLISH_REF_PATTERN EVENT_NAME; do
  [[ "${!name:-}" != *$'\n'* && "${!name:-}" != *$'\r'* ]] || die "$name holds a line break."
done
# A boolean input arrives as true or false; empty is its default (false, and
# true for PUSH_ON_PULL_REQUEST). Anything else is
# refused, not read as false: `DRY_RUN=yes` would push.
for name in PUSH_LATEST TAG_SHA TAG_BRANCH DRY_RUN PUSH_ON_PULL_REQUEST; do
  case "${!name:-}" in
    true|false|"") ;;
    *) die "$name is '${!name}', not true or false." ;;
  esac
done
push_latest="${PUSH_LATEST:-false}"
tag_sha="${TAG_SHA:-false}"
tag_branch="${TAG_BRANCH:-false}"
dry_run="${DRY_RUN:-false}"
push_on_pr="${PUSH_ON_PULL_REQUEST:-true}"
event="${EVENT_NAME:-}"

# The branch this run is about: a pull request's head, else the ref itself.
branch=""
if [[ -n "${HEAD_REF:-}" ]]; then
  branch="$HEAD_REF"
elif [[ "${REF_TYPE:-}" == branch ]]; then
  branch="${REF_NAME:-}"
fi

primary="${TAG:-}"
if [[ -z "$primary" ]]; then
  version=""
  if [[ -n "$branch" ]]; then
    if [[ "$branch" == release/* ]]; then version="${branch#release/}"; fi
  elif [[ "${REF_TYPE:-}" == tag ]]; then
    version="${REF_NAME:-}"
  fi
  # release/v1.2.3 and the tag v1.2.3 both name 1.2.3.
  if [[ "$version" =~ ^v[0-9] ]]; then version="${version#v}"; fi
  [[ "$version" =~ $version_re ]] \
    || die "tag is empty and the ref '${HEAD_REF:-${REF_NAME:-}}' is not a release/X.Y.Z branch or an X.Y.Z or vX.Y.Z tag; pass tag."
  primary="$version"
fi
primary="${primary}${TAG_SUFFIX:-}"

tags=("$primary")
if [[ "$push_latest" == true ]]; then tags+=(latest); fi
if [[ "$tag_sha" == true ]]; then
  [[ "${SHA:-}" =~ ^[0-9a-f]{40}$ ]] || die "tag_sha is on and SHA '${SHA:-}' is not 40 hex."
  tags+=("sha-${SHA:0:7}")
fi
if [[ "$tag_branch" == true ]]; then
  [[ -n "$branch" ]] || die "tag_branch is on and the run is on no branch (ref '${REF:-}')."
  t="$(printf '%s' "$branch" | tr -c 'A-Za-z0-9_.-' '-')"
  while [[ "$t" == [.-]* ]]; do t="${t#?}"; done
  t="${t:0:128}"
  [[ -n "$t" ]] || die "the branch '$branch' leaves no tag."
  tags+=("$t")
fi
# Commas and line breaks both separate; blanks around a tag are dropped.
extra="$(printf '%s' "${EXTRA_TAGS:-}" | tr ',\r' '\n')"
while IFS= read -r t || [[ -n "$t" ]]; do
  t="${t#"${t%%[![:space:]]*}"}"; t="${t%"${t##*[![:space:]]}"}"
  if [[ -n "$t" ]]; then tags+=("$t"); fi
done <<< "$extra"

joined=""
seen=","
for t in "${tags[@]}"; do
  [[ "$t" =~ $tag_re ]] || die "tag '$t' is not a valid image tag."
  if [[ "$seen" == *",$t,"* ]]; then continue; fi
  seen="$seen$t,"
  joined="${joined:+$joined,}$t"
done

push=true
reason=""
if [[ "$dry_run" == true ]]; then
  push=false; reason="dry_run is on"
elif [[ "$push_on_pr" == false && ( "$event" == pull_request || "$event" == pull_request_target ) ]]; then
  push=false; reason="the run is a $event event and push_on_pull_request is off"
elif [[ -n "${PUBLISH_REF_PATTERN:-}" ]]; then
  # Anchored at both ends: `refs/heads/main` does not match refs/heads/main-old.
  pattern="^(${PUBLISH_REF_PATTERN})\$"
  rc=0
  matches "${REF:-}" "$pattern" || rc=$?
  (( rc < 2 )) || die "publish_ref_pattern '${PUBLISH_REF_PATTERN}' is not an extended regular expression."
  if (( rc == 1 )); then push=false; reason="the ref '${REF:-}' does not match publish_ref_pattern"; fi
fi

if [[ "$push" == true ]]; then
  echo "Tags: $joined"
else
  echo "Nothing is pushed: $reason. Tags a push would use: $joined"
fi
printf 'tag=%s\ntags=%s\npush=%s\nreason=%s\n' "$primary" "$joined" "$push" "$reason"
if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  printf 'tag=%s\ntags=%s\npush=%s\nreason=%s\n' "$primary" "$joined" "$push" "$reason" >> "$GITHUB_OUTPUT"
fi
