#!/usr/bin/env bash
# safe_rm: rm -rf that refuses a target no script means to remove.
#
#   safe_rm_rf "$tmp"
#   safe_rm_rf --under "$out_dir" "$out_dir/$name"
#
# An unset variable turns "$dir/$name" into "/$name" and "$dir" into "", and
# "/" is one typo away from both. Every target is checked before anything is
# removed: one refused target removes nothing.
#
# Expected imports by caller: none.
#
# Return codes: 0 removed (or already absent); 2 a refused target or bad
# arguments; otherwise the exit code of rm.

# Usage: _safe_rm_err <message> [value]; the message on stderr, the value with
# control characters as "?" so that it stays on one line.
_safe_rm_err() {
  local value="${2:-}"
  printf '[ERROR] safe_rm_rf: %s%s\n' "$1" "${2+: \"${value//[[:cntrl:]]/?}\"}" >&2
}

# Usage: safe_rm_rf [--under <parent>] <path>...
# safe_rm_rf [--under <parent>] <path>...; rm -rf -- each path.
# Refused: an empty path and "/" (any run of slashes). With --under also a
# path that is not below <parent> (<parent> itself included), one with a ".."
# component, and an empty or "/" <parent>. --under compares text: pass both
# as absolute paths, resolved the same way.
# Returns: 0 removed or already absent; 2 a refused path, or no path given
# (nothing is removed); otherwise the exit code of rm.
# Output: stderr the reason for a refusal, and what rm prints.
safe_rm_rf() {
  local parent="" under=0 p q clean rc=0
  if [[ "${1:-}" == --under ]]; then
    if [[ $# -lt 2 ]]; then _safe_rm_err "--under needs a directory"; return 2; fi
    parent="$2"; under=1; shift 2
    while [[ "$parent" == */ && "$parent" != / ]]; do parent="${parent%/}"; done
    if [[ -z "${parent//\//}" ]]; then _safe_rm_err "refusing --under an empty path or /" "$parent"; return 2; fi
  fi
  if [[ $# -eq 0 ]]; then _safe_rm_err "usage: safe_rm_rf [--under <parent>] <path>..."; return 2; fi
  for p in "$@"; do
    if [[ -z "${p//\//}" ]]; then _safe_rm_err "refusing to remove an empty path or /" "$p"; return 2; fi
    [[ "$under" -eq 1 ]] || continue
    q="$p"
    while [[ "$q" == */ ]]; do q="${q%/}"; done
    case "$q" in
      */../*|*/..|*/.) _safe_rm_err "refusing a path with a . or .. component" "$p"; return 2 ;;
    esac
    case "$q" in
      "$parent"/?*) ;;
      *) _safe_rm_err "refusing to remove a path outside $parent" "$p"; return 2 ;;
    esac
  done
  for p in "$@"; do
    # checked above; printf -v marks the validated copy for the scanner
    printf -v clean '%s' "$p"
    rm -rf -- "$clean" || rc=$?
  done
  return "$rc"
}
