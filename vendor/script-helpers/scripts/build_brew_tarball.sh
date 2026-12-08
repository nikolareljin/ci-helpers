#!/usr/bin/env bash
# SCRIPT: build_brew_tarball.sh
# DESCRIPTION: Build a Homebrew tarball for a repo.
# USAGE: ./build_brew_tarball.sh --name <name> [--repo PATH] [--version-file FILE] [--dist-dir DIR] [--exclude PATTERN]
# PARAMETERS:
#   --name <name>         Package name (required).
#   --repo <path>         Repo path (default: GITHUB_WORKSPACE or cwd).
#   --version-file <file> Version file (default: VERSION in repo).
#   --dist-dir <dir>      Output directory (default: repo/dist).
#   --exclude <pattern>   Exclude path (repeatable).
#   -h, --help            Show help.
# EXIT_CODES:
#   0  Tarball written to <dist-dir>/<name>-<version>.tar.gz (also -h/--help).
#   1  rsync or tar failed.
#   2  Unknown argument, an option without its value, --name missing, or the version file not found.
# EXAMPLE:
#   scripts/build_brew_tarball.sh --name isoforge --repo . --exclude dist
# ----------------------------------------------------
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT_HELPERS_DIR="${SCRIPT_HELPERS_DIR:-${ROOT_DIR}}"
# shellcheck source=/dev/null
source "${SCRIPT_HELPERS_DIR}/helpers.sh"
shlib_import logging help safe_rm

usage() { display_help; }

repo_dir="${GITHUB_WORKSPACE:-$(pwd)}"
name=""
version_file=""
dist_dir=""
excludes=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --name) require_value "$@" || exit 2; name="$2"; shift 2;;
    --repo) require_value "$@" || exit 2; repo_dir="$2"; shift 2;;
    --version-file) require_value "$@" || exit 2; version_file="$2"; shift 2;;
    --dist-dir) require_value "$@" || exit 2; dist_dir="$2"; shift 2;;
    --exclude) require_value "$@" || exit 2; excludes+=("$2"); shift 2;;
    -h|--help) usage; exit 0;;
    *) log_error "Unknown argument: $1"; usage; exit 2;;
  esac
done

if [[ -z "$name" ]]; then
  log_error "--name is required"
  exit 2
fi

if [[ -z "$version_file" ]]; then
  version_file="$repo_dir/VERSION"
fi
if [[ ! -f "$version_file" ]]; then
  log_error "Version file not found: $version_file"
  exit 2
fi

version="$(cat -- "$version_file")"
if [[ -z "$dist_dir" ]]; then
  dist_dir="$repo_dir/dist"
fi
mkdir -p "$dist_dir"

tmp_dir="$(mktemp -d)"
# Removed on any exit, an interrupt included. Guarded: a subshell inherits
# this trap. ${BASHPID-$$}: bash 3.2 has no BASHPID.
trap 'if [[ ${BASHPID-$$} == "$$" ]]; then safe_rm_rf "$tmp_dir"; fi' EXIT
pkg_dir="$tmp_dir/$name-$version"
mkdir -p "$pkg_dir"

rsync_args=( -a )
for ex in "${excludes[@]+"${excludes[@]}"}"; do
  rsync_args+=( --exclude "$ex" )
done
# Never shipped, whatever --exclude says: git metadata, local env files (the
# committed templates .env.example/.sample/.template/.dist are kept), and the
# tarballs this script has already written when the output directory is inside
# the repo, which otherwise nest every previous release in the next one.
# rsync takes the first matching rule, so the caller's excludes above still win.
for keep in .env.example .env.sample .env.template .env.dist \
            '.env.*.example' '.env.*.sample' '.env.*.template' '.env.*.dist'; do
  rsync_args+=( --include "$keep" )
done
rsync_args+=( --exclude .git --exclude .env --exclude '.env.*' )
repo_abs="$(cd "$repo_dir" && pwd -P)"
dist_abs="$(cd "$dist_dir" && pwd -P)"
if [[ "$dist_abs" == "$repo_abs"/* ]]; then
  rsync_args+=( --exclude "/${dist_abs#"$repo_abs"/}/${name}-*.tar.gz" )
fi

rsync "${rsync_args[@]+"${rsync_args[@]}"}" "$repo_dir/" "$pkg_dir/"

tarball="$dist_dir/$name-$version.tar.gz"
tar -czf "$tarball" -C "$tmp_dir" "$name-$version"
safe_rm_rf "$tmp_dir"

log_info "Built Homebrew tarball: $tarball"
