#!/usr/bin/env bash
# SCRIPT: extract_zip.sh
# DESCRIPTION: Read a zip archive without depending on unzip, which some
#              runner images (windows-11-arm) no longer ship. Uses unzip
#              when it is on PATH, else Python's zipfile, else a bsdtar
#              (Windows' own tar.exe reads zip). Every entry name is
#              checked first: an absolute path, a drive letter, a
#              backslash or a .. segment refuses the whole archive, and
#              so does a name given twice, or a symlink that resolves out
#              of the destination.
#              Verify the archive's digest before calling this.
# USAGE: bash scripts/extract_zip.sh member <zip> <entry> <out-file>
#        bash scripts/extract_zip.sh tree   <zip> <dest-dir>
#        bash scripts/extract_zip.sh list   <zip>
# PARAMETERS:
#   member  Write the one entry named <entry> (exact, no wildcards) to
#           <out-file>. Nothing else in the archive is written.
#   tree    Extract every entry under <dest-dir>, replacing files there.
#   list    Print each entry name, one per line.
#   EXTRACT_ZIP_TOOL  Use only this reader: unzip, bsdtar or python.
#                     For tests.
# EXIT CODES:
#   0  Done.
#   1  Unsafe entry name, missing entry, or the reader failed.
#   2  Bad usage, or no reader is available.
# ----------------------------------------------------
# Functions the caller exported, before the first command: see
# install_gitleaks.sh for why these lines look the way they do.
POSIXLY_CORRECT=1
unset -f unset set compgen
unset -v POSIXLY_CORRECT fn
set -f; for fn in $(compgen -A function); do unset -f -- "$fn"; done
set +f; unset -v fn
shopt -u inherit_errexit 2>/dev/null || :
set -euo pipefail

unset -v mode zip entry out dest tool py cand names name bsdtar_bin py_prog dest_sh link target root

die() { echo "::error::extract_zip: $*" >&2; exit "${2:-1}"; }

mode="${1:-}"
case "$mode" in
  member) [[ $# -eq 4 ]] || die "usage: member <zip> <entry> <out-file>" 2
          zip="$2"; entry="$3"; out="$4" ;;
  tree)   [[ $# -eq 3 ]] || die "usage: tree <zip> <dest-dir>" 2
          zip="$2"; dest="$3"; dest_sh="$3" ;;
  list)   [[ $# -eq 2 ]] || die "usage: list <zip>" 2
          zip="$2" ;;
  *) die "usage: extract_zip.sh member|tree|list <zip> ..." 2 ;;
esac
[[ -f "$zip" ]] || die "$zip is not a file" 2
if [[ "$mode" == member ]]; then
  # Plain characters only: unzip and bsdtar read a name as a pattern, and
  # one starting with "-" as an option.
  [[ "$entry" =~ ^[A-Za-z0-9._][A-Za-z0-9._-]*(/[A-Za-z0-9._-]+)*$ && "/$entry/" != */../* && "/$entry/" != */./* ]] \
    || die "entry '$entry' is not a plain relative path" 2
fi

# Python 3 under either name: Windows runners often have only `python`.
py=""
for cand in python3 python; do
  if command -v "$cand" >/dev/null 2>&1 && "$cand" -I -c 'import sys, zipfile; sys.exit(sys.version_info[0] < 3)' >/dev/null 2>&1; then
    py="$cand"; break
  fi
done

# Whole output, then match: grep -q under pipefail can fail on SIGPIPE.
is_bsdtar() { [[ "$("$1" --version 2>/dev/null)" == *bsdtar* ]]; }
# Info-ZIP only: BusyBox unzip has no -Z1.
has_unzip() { command -v unzip >/dev/null 2>&1 && [[ "$(unzip -v 2>/dev/null)" == *Info-ZIP* ]]; }
tool="${EXTRACT_ZIP_TOOL:-}"
bsdtar_bin=""
for cand in bsdtar tar /c/Windows/System32/tar.exe; do
  if command -v "$cand" >/dev/null 2>&1 && is_bsdtar "$cand"; then bsdtar_bin="$cand"; break; fi
done
if [[ -z "$tool" ]]; then
  if has_unzip; then tool=unzip
  elif [[ -n "$py" ]]; then tool=python
  elif [[ -n "$bsdtar_bin" ]]; then tool=bsdtar
  else die "no zip reader on PATH: install unzip, a bsdtar, or Python 3" 2
  fi
fi
case "$tool" in
  unzip)  has_unzip || die "EXTRACT_ZIP_TOOL=unzip but no Info-ZIP unzip is on PATH" 2 ;;
  bsdtar) [[ -n "$bsdtar_bin" ]] || die "EXTRACT_ZIP_TOOL=bsdtar but no bsdtar is on PATH" 2 ;;
  python) [[ -n "$py" ]] || die "EXTRACT_ZIP_TOOL=python but no Python 3 is on PATH" 2 ;;
  *) die "EXTRACT_ZIP_TOOL is '$tool', not unzip, bsdtar or python" 2 ;;
esac

# Python does all three jobs itself (extract_zip.py), refusing unsafe names
# as it goes; it also keeps mode bits and symlinks.
py_prog="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/extract_zip.py"

# Python and tar.exe on Windows are native programs: give them Windows
# paths, and stop Git Bash rewriting arguments it takes for paths.
native() {
  if command -v cygpath >/dev/null 2>&1; then MSYS2_ARG_CONV_EXCL='*' "$@"; else "$@"; fi
}
if command -v cygpath >/dev/null 2>&1; then
  zip="$(cygpath -w "$zip")"
  py_prog="$(cygpath -w "$py_prog")"
  [[ -z "${out:-}" ]] || out="$(cygpath -w "$out")"
  [[ -z "${dest:-}" ]] || dest="$(cygpath -w "$dest")"
fi

list_names() {
  case "$tool" in
    unzip)  unzip -Z1 "$zip" ;;
    bsdtar) native "$bsdtar_bin" -tf "$zip" ;;
    python) native "$py" -I "$py_prog" list "$zip" ;;
  esac
}

# The names, checked by this script whatever reader extracts them. A native
# Windows reader may end lines in CR LF.
names="$(list_names | tr -d '\r')" || die "$zip cannot be listed"
while IFS= read -r name; do
  [[ -n "$name" ]] || continue
  case "$name" in
    /*|*\\*|[A-Za-z]:*) die "unsafe entry name in $zip: '$name'" ;;
  esac
  case "/${name%/}/" in
    */../*) die "unsafe entry name in $zip: '$name'" ;;
  esac
done <<< "$names"
# A name twice: unzip -p writes both copies, Python only the last.
[[ -z "$(sort <<< "$names" | uniq -d)" ]] || die "$zip holds an entry name twice"

case "$mode" in
  list) printf '%s\n' "$names" ;;
  member)
    grep -qxF -- "$entry" <<< "$names" || die "$zip holds no entry '$entry'"
    # The redirection and Python both truncate <out-file>; a failure
    # leaves it empty, never a partial binary.
    case "$tool" in
      unzip)  unzip -p "$zip" "$entry" > "$out" ;;
      bsdtar) native "$bsdtar_bin" -xOf "$zip" "$entry" > "$out" ;;
      python) native "$py" -I "$py_prog" member "$zip" "$entry" "$out" ;;
    esac || { : > "$out"; die "$tool could not extract '$entry' from $zip"; }
    ;;
  tree)
    mkdir -p -- "$dest"
    case "$tool" in
      unzip)  unzip -q -o "$zip" -d "$dest" ;;
      bsdtar) native "$bsdtar_bin" -xf "$zip" -C "$dest" ;;
      python) native "$py" -I "$py_prog" tree "$zip" "$dest" ;;
    esac || die "$tool could not extract $zip"
    # unzip and bsdtar make any symlink the archive holds. Each must resolve
    # inside <dest-dir> with every link on the way followed: "l1 -> d/.."
    # with "d -> ." leaves it, though neither does alone. Exit 1: every
    # caller then stops, and none reuses <dest-dir>.
    root="$(cd -P -- "$dest_sh" && pwd)" || die "cannot enter $dest_sh"
    while IFS= read -r link; do
      [[ -n "$link" ]] || continue
      target="$(readlink -f -- "$link")" || target=""
      [[ -n "$target" && ( "$target" == "$root" || "$target" == "$root"/* ) ]] \
        || die "symlink ${link#"$root"/} in $zip points outside the destination"
    done <<< "$(find "$root" -type l)"
    ;;
esac
