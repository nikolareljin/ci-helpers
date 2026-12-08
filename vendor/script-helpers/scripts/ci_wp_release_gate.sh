#!/usr/bin/env bash
# SCRIPT: ci_wp_release_gate.sh
# DESCRIPTION: Check that every version source of a WordPress plugin matches the release branch or tag.
# USAGE: scripts/ci_wp_release_gate.sh (--version <X.Y.Z> | --ref <ref>) [options]
# PARAMETERS:
#   --version <X.Y.Z>         Release version. A leading v is dropped (v1.2.3 is 1.2.3).
#   --ref <ref>               Branch or tag to take it from: release/1.2.3, v1.2.3,
#                             refs/tags/1.2.3, refs/heads/release/v1.2.3.
#   --workdir <dir>           Plugin directory (default: .).
#   --main-file <file>        Main plugin file (see wp_version_bump.sh).
#   --readme <file>           Readme (default: readme.txt, any case).
#   --no-readme               The plugin has no readme: skip Stable tag: and the
#                             readme changelog and upgrade notice rules.
#   --version-constant <NAME> PHP constant that must hold the version too.
#   --constant-file <file>    File that defines it (default: the main file).
#   --changelog <file>        Changelog, relative to --workdir (default: CHANGELOG.md).
#   --allow-trunk             Accept "Stable tag: trunk".
#   --repo-root <dir>         Repository root: a failure names a file by its path
#                             from there (default: GITHUB_WORKSPACE, when
#                             --workdir is inside it).
#   --level <error|warn|off>  Level for every rule not set by id.
#   --rule-level <id=level>   Level for one rule. Repeatable.
#   --config <file>           Rule levels file (default: .wp-guards.yml in the current directory).
#   -h, --help                Show this help message. Read only as the first
#                             argument; anywhere else it is exit 2.
# EXIT_CODES:
#   0  Every error-level rule passed (also -h/--help).
#   1  An error-level rule failed, or the version sources could not be read.
#   2  Bad arguments: unknown option, an option without its value or with one
#      that starts with '-', neither or both of --version and --ref, a version
#      that is not X.Y.Z[-pre], a bad level, a missing --workdir, or awk missing.
#      Also a --repo-root that is no directory or does not hold --workdir.
# EXAMPLE:
#   scripts/ci_wp_release_gate.sh --ref "$GITHUB_HEAD_REF" --version-constant MY_PLUGIN_VERSION
# ----------------------------------------------------
#
# Rules, each with a level (error, warn, off; default error):
#   release.version          main file Version:, readme Stable tag:, the
#                            --version-constant, package.json and composer.json
#                            "version" (when present) all equal the release
#                            version. A missing or duplicated source fails.
#   release.changelog        CHANGELOG.md has a "## [X.Y.Z]" (or "## X.Y.Z") heading.
#   release.readme-changelog readme "== Changelog ==" has a "= X.Y.Z =" entry.
#   release.upgrade-notice   readme "== Upgrade Notice ==" has a "= X.Y.Z =" entry.
# The sources are read by wp_version_bump.sh --show, so the gate and the bump
# script never disagree about where a version lives.
#
# The plugin is untrusted, and its file names and version values are printed.
# None may run as a GitHub workflow command: wp_version_bump.sh's errors go
# through guards_log_untrusted, every other value through guards_clean or
# guards_fail.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_HELPERS_DIR="${SCRIPT_HELPERS_DIR:-$(cd "$SCRIPT_DIR/.." && pwd)}"

# shellcheck source=/dev/null
source "${SCRIPT_HELPERS_DIR}/helpers.sh"
shlib_import logging help guards safe_rm

usage() { show_help "${BASH_SOURCE[0]}"; }
die2() { echo "ci_wp_release_gate: $(guards_clean "$*" 0)" >&2; exit 2; }

RULES="release.version release.changelog release.readme-changelog release.upgrade-notice"
for r in $RULES; do guards_rule_register "$r" error || exit 2; done

# Help is read only as the first argument: `--main-file --help` is no request
# for help, and must not end a check with exit 0.
case "${1:-}" in -h|--help) usage; exit 0 ;; esac

guards_load_config || exit 2
guards_parse_args "$@" || exit 2
set -- "${GUARDS_REST[@]+"${GUARDS_REST[@]}"}"

version=""; ref=""; workdir="."; changelog="CHANGELOG.md"; allow_trunk=false
pass=()   # options handed to wp_version_bump.sh --show
readme=""; no_readme=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version) guards_require_value "$@" || exit 2; version="$2"; shift 2 ;;
    --ref) guards_require_value "$@" || exit 2; ref="$2"; shift 2 ;;
    --workdir) guards_require_value "$@" || exit 2; workdir="$2"; shift 2 ;;
    --main-file|--version-constant|--constant-file)
      guards_require_value "$@" || exit 2; pass+=("$1" "$2"); shift 2 ;;
    --readme) guards_require_value "$@" || exit 2; readme="$2"; pass+=("$1" "$2"); shift 2 ;;
    --no-readme) no_readme=true; pass+=("$1"); shift ;;
    --changelog) guards_require_value "$@" || exit 2; changelog="$2"; shift 2 ;;
    --allow-trunk) allow_trunk=true; shift ;;
    --repo-root) guards_require_value "$@" || exit 2; guards_set_repo_root "$2" || exit 2; shift 2 ;;
    -h|--help) die2 "$1 is read only as the first argument" ;;
    *) usage >&2; die2 "unknown option: $1" ;;
  esac
done

if [[ -n "$version" && -n "$ref" ]]; then die2 "--version and --ref are exclusive"; fi
if [[ -z "$version" && -z "$ref" ]]; then usage >&2; die2 "--version or --ref is required"; fi
if [[ -n "$ref" ]]; then
  version="${ref#refs/tags/}"; version="${version#refs/heads/}"; version="${version#release/}"
fi
version="${version#[vV]}"
if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$ ]]; then
  die2 "not a release version (X.Y.Z[-pre]): '${ref:-$version}'"
fi
# Every path (also those handed to wp_version_bump.sh) is checked here, so a
# bad one is a usage error (exit 2), not a failed rule.
for v in "$workdir" "$changelog" "${pass[@]+"${pass[@]}"}"; do
  case "$v" in *[[:cntrl:]]*) die2 "control character in a path: $(printf '%s' "$v" | LC_ALL=C tr '[:cntrl:]' '?')" ;; esac
done
[[ -d "$workdir" ]] || die2 "--workdir not found: $workdir"
workdir="$(cd "$workdir" && pwd)"
command -v awk >/dev/null 2>&1 || die2 "awk is not installed"
# ann <path in the plugin>: the path a failure names, from the repository
# root when the plugin is a subdirectory of it (lib/guards.sh).
rel="$(guards_file_prefix "$workdir")" || exit 2
ann() { guards_repo_file "$rel" "$1"; }

tmp="$(mktemp -d)"
# Guarded: a subshell inherits this trap. See tests/run_bounded_test.sh.
trap 'if [[ ${BASHPID-$$} == "$$" ]]; then safe_rm_rf "$tmp"; fi' EXIT

echo "Release $version in $(guards_clean "$workdir" 0)"

# ---------------------------------------------------------------- version
rc=0
"$SCRIPT_DIR/wp_version_bump.sh" --show --workdir "$workdir" "${pass[@]+"${pass[@]}"}" \
  > "$tmp/sources" 2> "$tmp/sources.err" || rc=$?
if [[ $rc -ne 0 ]]; then
  # Fail closed: sources that cannot be read are not a pass.
  # Its errors quote file names and file content. Leading spaces are no
  # prefix: the runner trims them before it looks for '::'.
  guards_log_untrusted sources "$tmp/sources.err"
  guards_fail release.version "could not read the version sources (wp_version_bump.sh exit $rc)"
else
  label() {
    case "$1" in
      header) echo "Version:" ;; stable-tag) echo "Stable tag:" ;;
      constant) echo "version constant" ;; *) echo '"version"' ;;
    esac
  }
  prev_kind=""; prev_ln=""
  while IFS=$'\t' read -r kind file ln val; do
    [[ -n "$kind" ]] || continue
    if [[ "$ln" == - ]]; then
      guards_fail release.version "no $(label "$kind") found (expected $version)" "$(ann "$file")"
      continue
    fi
    if [[ "$kind" == "$prev_kind" ]]; then
      guards_fail release.version "more than one $(label "$kind") (lines $prev_ln and $ln)" "$(ann "$file")" "$ln"
    fi
    prev_kind="$kind"; prev_ln="$ln"
    if [[ "$kind" == stable-tag && "$val" == trunk ]]; then
      [[ "$allow_trunk" == true ]] || guards_fail release.version "Stable tag: trunk, release is $version (pass --allow-trunk to accept trunk)" "$(ann "$file")" "$ln"
      continue
    fi
    if [[ "$val" != "$version" ]]; then
      guards_fail release.version "$(label "$kind") is '$val', release is '$version'" "$(ann "$file")" "$ln"
    fi
  done < "$tmp/sources"
  guards_pass release.version
fi

# ------------------------------------------------------------- changelogs
# has_entry <file> <style> [section]: 0 when the file has an entry for $version.
#   md      a "## [X.Y.Z]" / "## X.Y.Z" / "## vX.Y.Z" heading, anything after it
#   readme  a "= X.Y.Z =" line (or "= X.Y.Z - date =") inside "== section =="
# Compared as strings, never as a regex: the dots in a version match only dots.
has_entry() {
  LC_ALL=C awk -v ver="$version" -v style="$2" -v section="${3:-}" '
    function trim(s) { sub(/^[[:space:]]+/, "", s); sub(/[[:space:]]+$/, "", s); return s }
    function norm(s) { s = trim(s); sub(/[[:space:]].*/, "", s); sub(/^[vV]/, "", s); return s }
    BEGIN { r = 1 }
    { line = $0; sub(/\r$/, "", line) }
    style == "md" {
      if (line ~ /^##[[:space:]]/) {
        h = substr(line, 3); h = trim(h); sub(/^\[/, "", h); sub(/\].*/, "", h)
        if (norm(h) == ver) r = 0
      }
      next
    }
    style == "readme" {
      if (line ~ /^[[:space:]]*==[^=].*==[[:space:]]*$/) {
        h = trim(line); sub(/^==/, "", h); sub(/==$/, "", h)
        insec = (tolower(trim(h)) == tolower(section)); seen = seen || insec; next
      }
      if (insec && line ~ /^[[:space:]]*=[^=].*=[[:space:]]*$/) {
        h = trim(line); sub(/^=/, "", h); sub(/=$/, "", h)
        if (norm(h) == ver) r = 0
      }
    }
    END { if (style == "readme" && !seen) r = 2; exit r }' "$1"
}

if [[ -f "$workdir/$changelog" ]]; then
  has_entry "$workdir/$changelog" md || guards_fail release.changelog "no '## [$version]' heading" "$(ann "$changelog")"
else
  guards_fail release.changelog "changelog not found (--changelog, or switch off release.changelog)" "$(ann "$changelog")"
fi
guards_pass release.changelog

if [[ "$no_readme" != true ]]; then
  if [[ -z "$readme" ]]; then
    readme="readme.txt"
    for f in "$workdir"/*; do
      [[ -f "$f" ]] || continue
      if [[ "$(printf '%s' "${f##*/}" | tr '[:upper:]' '[:lower:]')" == "readme.txt" ]]; then readme="${f##*/}"; break; fi
    done
  fi
  for pair in "release.readme-changelog:Changelog" "release.upgrade-notice:Upgrade Notice"; do
    id="${pair%%:*}"; sec="${pair#*:}"
    if [[ ! -f "$workdir/$readme" ]]; then
      guards_fail "$id" "readme not found" "$(ann "$readme")"
    else
      rc=0; has_entry "$workdir/$readme" readme "$sec" || rc=$?
      case $rc in
        0) ;;
        2) guards_fail "$id" "no '== $sec ==' section" "$(ann "$readme")" ;;
        *) guards_fail "$id" "no '= $version =' entry under '== $sec =='" "$(ann "$readme")" ;;
      esac
    fi
    guards_pass "$id"
  done
fi

status=0
guards_summary || status=$?
exit "$status"
