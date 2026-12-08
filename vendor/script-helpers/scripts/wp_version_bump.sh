#!/usr/bin/env bash
# SCRIPT: wp_version_bump.sh
# DESCRIPTION: Bump a WordPress plugin version in every place it is kept, or print where it is kept.
# USAGE: scripts/wp_version_bump.sh (--bump <major|minor|patch|X.Y.Z> | --show) [options]
# PARAMETERS:
#   --bump <part|version>     major, minor or patch of the current Version:, or an
#                             explicit X.Y.Z (a pre-release such as 1.2.0-beta.1 too).
#   --show                    Print every version source found, one per line:
#                             kind<TAB>file<TAB>line<TAB>value. line is "-" when a
#                             required source was not found. Writes nothing.
#                             "##[" in a file name or value is printed as "##?".
#   --workdir <dir>           Plugin directory (default: .).
#   --main-file <file>        Main plugin file, relative to --workdir (default:
#                             <dir name>.php, else the only root *.php with a
#                             "Plugin Name:" header).
#   --readme <file>           Readme, relative to --workdir (default: readme.txt, any case).
#   --no-readme               The plugin has no readme; skip Stable tag:.
#   --version-constant <NAME> Also keep the PHP constant NAME, as define('NAME', 'X')
#                             or const NAME = 'X'.
#   --constant-file <file>    File that defines the constant (default: the main file).
#   --dry-run                 Print what would change; write nothing.
#   -h, --help                Show this help message. Read only as the first
#                             argument; anywhere else it is exit 2.
# EXIT_CODES:
#   0  Bumped (or nothing to change), or --show printed the sources (also -h/--help).
#   1  A source is missing, holds more than one version, disagrees with Version:
#      on a major/minor/patch bump, is a symlink, is not plain text (NUL bytes), or
#      a file could not be written. Nothing is written when any check fails.
#   2  Bad arguments: unknown option, an option without its value or with one
#      that starts with '-', neither or both of --bump and --show, a bad version
#      or constant name, a missing --workdir, or awk missing.
# EXAMPLE:
#   scripts/wp_version_bump.sh --bump minor --version-constant MY_PLUGIN_VERSION
# ----------------------------------------------------
#
# Sources, each edited only when present and only on the one line that holds it:
#   header      main file "Version:" header in the first 8 KB (as WordPress reads it)
#   stable-tag  readme "Stable tag:" before the first "== Section ==" (trunk is kept)
#   constant    --version-constant NAME
#   package     package.json top-level "version"
#   composer    composer.json "version" (most plugins have none; then skipped)
# A source with two or more matches is refused, never guessed. Changelogs are
# not written: add the entries by hand; ci_wp_release_gate.sh checks them.
#
# Files are rewritten byte for byte except the version: CRLF, a missing final
# newline, a BOM and any encoding stay as they were. Each file goes to a temp
# file in its own directory, then mv over the original (atomic on one file system).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_HELPERS_DIR="${SCRIPT_HELPERS_DIR:-$(cd "$SCRIPT_DIR/.." && pwd)}"

# shellcheck source=/dev/null
source "${SCRIPT_HELPERS_DIR}/helpers.sh"
shlib_import logging help guards safe_rm

usage() { show_help "${BASH_SOURCE[0]}"; }
# The plugin is untrusted: its file names and version values are printed
# through guards_clean, so none runs as a GitHub workflow command. --show is
# read by a program and changes less: '##[' becomes '##?' (a command anywhere
# in a line); a line starts with the kind, so '::' starts none.
shown() { guards_clean "$1" 0; }
die2() { echo "wp_version_bump: $(shown "$*")" >&2; exit 2; }
problems=0
problem() { echo "wp_version_bump: $(shown "$*")" >&2; problems=$((problems + 1)); }

workdir="."; main_file=""; readme=""; no_readme=false
constant=""; constant_file=""; bump=""; show=false; dry_run=false

# Help is read only as the first argument: `--main-file --help` is no request
# for help, and must not end a check with exit 0.
case "${1:-}" in -h|--help) usage; exit 0 ;; esac

while [[ $# -gt 0 ]]; do
  case "$1" in
    --bump) guards_require_value "$@" || exit 2; bump="$2"; shift 2 ;;
    --show) show=true; shift ;;
    --workdir) guards_require_value "$@" || exit 2; workdir="$2"; shift 2 ;;
    --main-file) guards_require_value "$@" || exit 2; main_file="$2"; shift 2 ;;
    --readme) guards_require_value "$@" || exit 2; readme="$2"; shift 2 ;;
    --no-readme) no_readme=true; shift ;;
    --version-constant) guards_require_value "$@" || exit 2; constant="$2"; shift 2 ;;
    --constant-file) guards_require_value "$@" || exit 2; constant_file="$2"; shift 2 ;;
    --dry-run) dry_run=true; shift ;;
    -h|--help) die2 "$1 is read only as the first argument" ;;
    *) usage >&2; die2 "unknown option: $1" ;;
  esac
done

if [[ "$show" == true && -n "$bump" ]]; then die2 "--bump and --show are exclusive"; fi
if [[ "$show" != true && -z "$bump" ]]; then usage >&2; die2 "--bump or --show is required"; fi
if [[ -n "$constant" && ! "$constant" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then die2 "bad --version-constant: $constant"; fi
if [[ -n "$constant_file" && -z "$constant" ]]; then die2 "--constant-file needs --version-constant"; fi
case "$bump" in
  ''|major|minor|patch) ;;
  *) [[ "$bump" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$ ]] \
       || die2 "--bump must be major, minor, patch or X.Y.Z[-pre]: '$bump'" ;;
esac
# Paths are printed tab-separated by --show and named in messages: no
# control character (tab, newline) may get into one.
for v in "$workdir" "$main_file" "$readme" "$constant_file"; do
  case "$v" in *[[:cntrl:]]*) die2 "control character in a path: $(printf '%s' "$v" | LC_ALL=C tr '[:cntrl:]' '?')" ;; esac
done
[[ -d "$workdir" ]] || die2 "--workdir not found: $workdir"
workdir="$(cd "$workdir" && pwd)"
command -v awk >/dev/null 2>&1 || die2 "awk is not installed"

tmp="$(mktemp -d)"
pending=()
# Guarded: a subshell inherits this trap. See tests/run_bounded_test.sh.
cleanup() {
  [[ ${BASHPID-$$} == "$$" ]] || return 0
  local p
  for p in "${pending[@]+"${pending[@]}"}"; do rm -f -- "$p"; done
  safe_rm_rf "$tmp"
}
trap 'if [[ ${BASHPID-$$} == "$$" ]]; then cleanup; fi' EXIT

# ------------------------------------------------------------ main file
if [[ -z "$main_file" ]]; then
  base="$(basename "$workdir")"
  if [[ -f "$workdir/$base.php" ]]; then
    main_file="$base.php"
  else
    cands=()
    for f in "$workdir"/*.php; do
      [[ -f "$f" ]] || continue
      case "${f##*/}" in *[[:cntrl:]]*) continue ;; esac
      # awk, not grep -q: no early exit under pipefail, and no binary sniffing.
      if LC_ALL=C awk 'BEGIN { r = 1 } tolower($0) ~ /^([[:space:]]*<\?php)?[[:space:]\/*#@]*plugin name:/ { r = 0; exit } END { exit r }' "$f"; then
        cands+=("${f##*/}")
      fi
    done
    if [[ ${#cands[@]} -eq 1 ]]; then
      main_file="${cands[0]}"
    elif [[ ${#cands[@]} -gt 1 ]]; then
      echo "wp_version_bump: more than one root *.php has a Plugin Name: header ($(shown "${cands[*]}")): pass --main-file" >&2
      exit 1
    fi
  fi
fi
if [[ -z "$main_file" || ! -f "$workdir/$main_file" ]]; then
  echo "wp_version_bump: main plugin file not found ($(shown "${main_file:-$(basename "$workdir").php, or a root *.php with a Plugin Name: header}"))" >&2
  exit 1
fi
if [[ "$no_readme" != true && -z "$readme" ]]; then
  readme="readme.txt"
  for f in "$workdir"/*; do
    [[ -f "$f" ]] || continue
    if [[ "$(printf '%s' "${f##*/}" | tr '[:upper:]' '[:lower:]')" == "readme.txt" ]]; then readme="${f##*/}"; break; fi
  done
fi
[[ -n "$constant" && -z "$constant_file" ]] && constant_file="$main_file"

# ------------------------------------------------------------- scanning
# versions <kind> <file> [new]: without new, prints "line<TAB>value" for every
# occurrence; with new, prints the file with every occurrence replaced, every
# other byte unchanged (CR kept, final newline only when the file had one).
versions() {
  local kind="$1" file="$2" new="${3:-}" mode=list nl=1
  [[ $# -ge 3 ]] && mode=replace
  # The last byte: a file without a final newline keeps none.
  if [[ -s "$file" && "$(tail -c 1 < "$file" | od -An -c | tr -d ' ')" != '\n' ]]; then nl=0; fi
  LC_ALL=C awk -v kind="$kind" -v name="$constant" -v mode="$mode" -v new="$new" -v nl="$nl" '
    # find(s): start of the first value in s (0 if none); sets VL to its length.
    function find(s,   low, st, rest, i, pre) {
      low = tolower(s)
      if (kind == "header" || kind == "stable-tag") {
        pre = (kind == "header") ? "^([[:space:]]*<\\?php)?[[:space:]/*#@]*version:[[:space:]]*" \
                                 : "^[[:space:]]*stable tag:[[:space:]]*"
        # WordPress reads headers from the first 8 KB only, and readme
        # headers end at the first "== Section ==".
        if (kind == "header" && START >= 8192) return 0
        if (kind == "stable-tag" && INSEC) return 0
        if (!match(low, pre)) return 0
        st = RSTART + RLENGTH; rest = substr(s, st)
        # Up to a space, or a "*/" or "?>" that closes the comment on this line.
        VL = match(rest, /^[^[:space:]*?]+/) ? RLENGTH : 0
        return st
      }
      for (i = 1; i <= 2; i++) {
        if (kind == "constant")
          pre = (i == 1) ? "define[[:space:]]*\\([[:space:]]*[\"\047]" name "[\"\047][[:space:]]*,[[:space:]]*[\"\047]" \
                         : "const[[:space:]]+" name "[[:space:]]*=[[:space:]]*[\"\047]"
        else if (i == 1)
          pre = "\"version\"[[:space:]]*:[[:space:]]*\""
        else
          return 0
        if (match(s, pre)) {
          st = RSTART + RLENGTH; rest = substr(s, st)
          VL = match(rest, (kind == "constant") ? "^[^\"\047]*" : "^[^\"]*") ? RLENGTH : 0
          return st
        }
      }
      return 0
    }
    { s = $0; cr = sub(/\r$/, "", s); out = ""
      if (s ~ /^[[:space:]]*==[^=].*==[[:space:]]*$/) INSEC = 1
      while ((st = find(s)) > 0) {
        if (mode == "list") { v = substr(s, st, VL); gsub(/[[:cntrl:]]/, "?", v); print NR "\t" v }
        out = out substr(s, 1, st - 1) (mode == "list" ? substr(s, st, VL) : new)
        s = substr(s, st + VL)
        if (kind == "header" || kind == "stable-tag") break
      }
      line = out s (cr ? "\r" : "")
      if (mode == "replace") { if (NR > 1) printf "%s\n", prev; prev = line }
      START += length($0) + 1
    }
    END { if (mode == "replace" && NR > 0) printf "%s%s", prev, (nl ? "\n" : "") }
  ' "$file"
}

# Plain text only: a UTF-16 file (NUL bytes) would be rewritten wrongly.
is_text() {
  [[ "$(LC_ALL=C tr -d '\000' < "$1" | wc -c | tr -d ' ')" == "$(wc -c < "$1" | tr -d ' ')" ]]
}

# Sources as parallel arrays: kind, file (relative), required (yes/no).
S_K=(header); S_F=("$main_file"); S_R=(yes)
if [[ "$no_readme" != true ]]; then S_K+=(stable-tag); S_F+=("$readme"); S_R+=(yes); fi
if [[ -n "$constant" ]]; then S_K+=(constant); S_F+=("$constant_file"); S_R+=(yes); fi
S_K+=(package composer); S_F+=(package.json composer.json); S_R+=(no no)

# Found occurrences, parallel arrays: kind, file, line ("-" when a required
# source is missing), value.
F_K=(); F_F=(); F_L=(); F_V=()
add_found() { F_K+=("$1"); F_F+=("$2"); F_L+=("$3"); F_V+=("$4"); }
for ((si = 0; si < ${#S_K[@]}; si++)); do
  kind="${S_K[$si]}"; file="${S_F[$si]}"; req="${S_R[$si]}"
  path="$workdir/$file"
  if [[ ! -f "$path" ]]; then
    [[ "$req" == yes ]] && add_found "$kind" "$file" - ""
    continue
  fi
  if ! is_text "$path"; then
    problem "$file is not plain text (NUL bytes; UTF-16?): convert it to UTF-8"
    continue
  fi
  akind="$kind"; [[ "$kind" == package || "$kind" == composer ]] && akind=json
  if ! out="$(versions "$akind" "$path")"; then
    problem "could not read $file"; continue
  fi
  if [[ -z "$out" ]]; then
    [[ "$req" == yes ]] && add_found "$kind" "$file" - ""
    continue
  fi
  # awk prints "line<TAB>value"; the value has no control character (made "?").
  while IFS= read -r l; do add_found "$kind" "$file" "${l%%$'\t'*}" "${l#*$'\t'}"; done <<<"$out"
done
[[ $problems -eq 0 ]] || exit 1

if [[ "$show" == true ]]; then
  for ((fi_ = 0; fi_ < ${#F_K[@]}; fi_++)); do
    sf="${F_F[$fi_]}"; sv="${F_V[$fi_]}"
    printf '%s\t%s\t%s\t%s\n' "${F_K[$fi_]}" "${sf//##\[/##?}" "${F_L[$fi_]}" "${sv//##\[/##?}"
  done
  exit 0
fi

# ---------------------------------------------------------------- checks
label() {
  case "$1" in
    header) echo "Version:" ;; stable-tag) echo "Stable tag:" ;;
    constant) echo "$constant" ;; *) echo '"version"' ;;
  esac
}
current=""
for kind in header stable-tag constant package composer; do
  n=0; first=""
  for ((x = 0; x < ${#F_K[@]}; x++)); do
    k="${F_K[$x]}"; f="${F_F[$x]}"; ln="${F_L[$x]}"; val="${F_V[$x]}"
    [[ "$k" == "$kind" ]] || continue
    if [[ "$ln" == - ]]; then
      problem "$f: no $(label "$k") found"; continue
    fi
    n=$((n + 1)); [[ $n -eq 1 ]] && first="$f:$ln"
    if [[ $n -eq 2 ]]; then problem "$f: more than one $(label "$k") ($first and line $ln): fix it by hand"; fi
    [[ "$kind" == header && $n -eq 1 ]] && current="$val"
  done
done
[[ $problems -eq 0 ]] || exit 1
[[ -n "$current" ]] || { echo "wp_version_bump: $(shown "$main_file"): Version: is empty" >&2; exit 1; }

dec() { local v="${1#"${1%%[!0]*}"}"; printf '%s' "${v:-0}"; }
case "$bump" in
  major|minor|patch)
    if [[ ! "$current" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]]; then
      echo "wp_version_bump: $(shown "$main_file: Version: $current") is not X.Y.Z: pass the new version (--bump X.Y.Z)" >&2
      exit 1
    fi
    ma="$(dec "${BASH_REMATCH[1]}")"; mi="$(dec "${BASH_REMATCH[2]}")"; pa="$(dec "${BASH_REMATCH[3]}")"
    case "$bump" in
      major) new="$((ma + 1)).0.0" ;;
      minor) new="$ma.$((mi + 1)).0" ;;
      patch) new="$ma.$mi.$((pa + 1))" ;;
    esac
    # A relative bump needs every source to agree first; an explicit version
    # is how a drifted source is put right.
    for ((x = 0; x < ${#F_K[@]}; x++)); do
      k="${F_K[$x]}"; f="${F_F[$x]}"; ln="${F_L[$x]}"; val="${F_V[$x]}"
      [[ "$k" == stable-tag && "$val" == trunk ]] && continue
      if [[ "$val" != "$current" ]]; then
        problem "$f:$ln: $(label "$k") $val does not match Version: $current in $main_file: pass the new version (--bump X.Y.Z)"
      fi
    done
    [[ $problems -eq 0 ]] || exit 1 ;;
  *) new="$bump" ;;
esac

# ---------------------------------------------------------------- writes
# Every new file is built and checked before any original is touched.
targets=(); staged=(); i=0
for ((x = 0; x < ${#F_K[@]}; x++)); do
  k="${F_K[$x]}"; f="${F_F[$x]}"; ln="${F_L[$x]}"; val="${F_V[$x]}"
  if [[ "$k" == stable-tag && "$val" == trunk ]]; then
    echo "$(shown "$f"):$ln: Stable tag: trunk left as it is"; continue
  fi
  [[ "$val" == "$new" ]] && continue
  echo "$(shown "$f:$ln: $(label "$k") $val") -> $new"
  path="$workdir/$f"
  if [[ -L "$path" ]]; then problem "$f is a symlink: not rewritten"; continue; fi
  # One file can hold two sources (the header and the constant): stage it once,
  # starting from the copy already staged.
  src="$path"; idx=-1
  for ((j = 0; j < ${#targets[@]}; j++)); do
    if [[ "${targets[$j]}" == "$path" ]]; then src="${staged[$j]}"; idx=$j; fi
  done
  i=$((i + 1)); out="$tmp/$i"
  akind="$k"; [[ "$k" == package || "$k" == composer ]] && akind=json
  if ! versions "$akind" "$src" "$new" > "$out"; then problem "could not rewrite $f"; continue; fi
  # The result must hold exactly one occurrence, the new version.
  got="$(versions "$akind" "$out")"
  if [[ "$got" != "$ln	$new" ]]; then problem "$f: the rewrite did not come out as expected: not written"; continue; fi
  if [[ $idx -ge 0 ]]; then staged[idx]="$out"; else targets+=("$path"); staged+=("$out"); fi
done
[[ $problems -eq 0 ]] || exit 1
if [[ ${#targets[@]} -eq 0 ]]; then echo "Nothing to change: every source is $new"; exit 0; fi
if [[ "$dry_run" == true ]]; then echo "Dry run: nothing written"; exit 0; fi

for ((j = 0; j < ${#targets[@]}; j++)); do
  t="$(mktemp "$(dirname -- "${targets[$j]}")/.wp_version_bump.XXXXXX")" || { problem "cannot create a temp file next to ${targets[$j]}"; break; }
  pending+=("$t")
  # cp -p first, so the mode and owner of the original carry over.
  if cp -p -- "${targets[$j]}" "$t" && cat -- "${staged[$j]}" > "$t" && mv -f -- "$t" "${targets[$j]}"; then
    :
  else
    problem "could not write ${targets[$j]}"; break
  fi
done
[[ $problems -eq 0 ]] || exit 1
echo "Version is now $new"
