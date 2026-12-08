#!/usr/bin/env bash
# SCRIPT: ci_wp_plugin_meta_check.sh
# DESCRIPTION: Check a WordPress plugin's header, readme.txt and tree against the plugin directory requirements Plugin Check does not cover.
# USAGE: scripts/ci_wp_plugin_meta_check.sh [--dir <path>] [options]
# PARAMETERS:
#   --dir <path>              Plugin directory (default: the current directory).
#   --slug <slug>             Plugin slug (default: the directory name).
#   --main-file <file>        Main plugin file in --dir (default: <slug>.php, else the
#                             first root *.php with a "Plugin Name:" header).
#   --exclude <dir>           Directory, relative to --dir, that the source rules and
#                             meta.dev-leftovers skip, e.g. tests. Repeatable. .git,
#                             node_modules and vendor are always skipped.
#   --json <file>             Also write the result as JSON: for every rule its
#                             level, status and message.
#   --repo-root <dir>         Repository root: a failure names a file by its path
#                             from there (default: GITHUB_WORKSPACE, else the
#                             current directory, when --dir is inside).
#   --level <error|warn|off>  Level for every rule not set by id.
#   --rule-level <id=level>   Level for one rule; off skips it. Repeatable.
#   --config <file>           Rule levels file (default: .wp-guards.yml in the current
#                             directory).
#   -h, --help                Show this help message. Read only as the first
#                             argument; anywhere else it is exit 2.
# EXIT_CODES:
#   0  Every error-level rule passed (also -h/--help).
#   1  An error-level rule failed.
#   2  Bad input: unknown option, an option without its value or with one that
#      starts with '-', a bad level, slug, --exclude or --main-file, a missing
#      --dir, no main plugin file, a control character in a file name, a tree
#      that could not be listed, or a --json file that cannot be written or lies
#      behind a symlink. Also a --repo-root that is no directory or does not hold
#      --dir.
# EXAMPLE:
#   scripts/ci_wp_plugin_meta_check.sh --dir . --json build/meta-check.json --rule-level meta.uninstall=off
# ----------------------------------------------------
#
# Rules, each with a level (error, warn, off). Default error, except
# meta.license-file and meta.uninstall (warn):
#   meta.text-domain        Text Domain: equals the slug. Domain Path:, when set, is
#                           /languages; it is required when languages/ exists.
#   meta.requires           Requires at least: and Requires PHP: are in the plugin
#                           header and the readme, are version numbers, and equal.
#   meta.tested-up-to       the readme has Tested up to: with a version number.
#   meta.stable-tag         readme Stable tag: equals header Version:, or is trunk.
#   meta.license            header License: is GPL-compatible; so is the readme's,
#                           when it has one.
#   meta.license-file       a LICENSE or COPYING file in the root holds the license
#                           the header names (an MIT text under a GPL header fails).
#   meta.readme-sections    the readme has Description, Installation and Changelog.
#   meta.external-services  PHP that calls wp_remote_*, wp_safe_remote_* or
#                           curl_init needs an "External services" heading in the
#                           readme.
#   meta.uninstall          uninstall.php, or a register_uninstall_hook() call.
#   meta.pot                languages/<slug>.pot with at least one string, when the
#                           source has translatable strings.
#   meta.dev-leftovers      no *.log *.bak *~ *.orig *.rej *.swp *.swo *.tmp
#                           .DS_Store Thumbs.db error_log __MACOSX anywhere.
#
# The plugin is untrusted input (a pull request): no PHP runs. The header (the
# first 8 KB of the main file) and the readme are parsed as text, and the
# source rules match text, comment lines left out. No symlink is read or
# followed, values taken from files are never evaluated, and before one is
# printed its control and non-ASCII bytes become '?'.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_HELPERS_DIR="${SCRIPT_HELPERS_DIR:-$(cd "$SCRIPT_DIR/.." && pwd)}"

# shellcheck source=/dev/null
source "${SCRIPT_HELPERS_DIR}/helpers.sh"
shlib_import logging help guards safe_rm

usage() { show_help "${BASH_SOURCE[0]}"; }
die2() { echo "ci_wp_plugin_meta_check: $(guards_clean "$*" 0)" >&2; exit 2; }

RULES="meta.text-domain meta.requires meta.tested-up-to meta.stable-tag meta.license meta.license-file meta.readme-sections meta.external-services meta.uninstall meta.pot meta.dev-leftovers"
for r in $RULES; do
  case "$r" in
    meta.license-file|meta.uninstall) guards_rule_register "$r" warn || exit 2 ;;
    *) guards_rule_register "$r" error || exit 2 ;;
  esac
done

# Help is read only as the first argument: `--main-file --help` is no request
# for help, and must not end a check with exit 0.
case "${1:-}" in -h|--help) usage; exit 0 ;; esac

guards_load_config || exit 2
guards_parse_args "$@" || exit 2
set -- "${GUARDS_REST[@]+"${GUARDS_REST[@]}"}"

dir="."; slug=""; main_file=""; json=""
excludes=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dir) guards_require_value "$@" || exit 2; dir="$2"; shift 2 ;;
    --slug) guards_require_value "$@" || exit 2; slug="$2"; shift 2 ;;
    --main-file) guards_require_value "$@" || exit 2; main_file="$2"; shift 2 ;;
    --exclude) guards_require_value "$@" || exit 2; excludes+=("$2"); shift 2 ;;
    --json) guards_require_value "$@" || exit 2; json="$2"; shift 2 ;;
    --repo-root) guards_require_value "$@" || exit 2; guards_set_repo_root "$2" || exit 2; shift 2 ;;
    -h|--help) die2 "$1 is read only as the first argument" ;;
    *) usage >&2; die2 "unknown option: $1" ;;
  esac
done

# clean <text>: the text as it may be printed (guards_clean in lib/guards.sh):
# control and non-ASCII bytes become '?', '::' becomes ':?' and '##[' becomes
# '##?', at most 80 characters. Every value read from the plugin goes through
# here, so none can be or start a workflow command.
clean() { guards_clean "$1"; }

for v in "$dir" "$slug" "$main_file" "$json" "${excludes[@]+"${excludes[@]}"}"; do
  case "$v" in *[[:cntrl:]]*) die2 "control character in an argument: $(clean "$v")" ;; esac
done
[[ -d "$dir" ]] || die2 "--dir not found: $dir"
root="$(cd "$dir" && pwd)" || die2 "cannot enter --dir: $dir"
root_phys="$(cd -P -- "$dir" && pwd -P)" || die2 "cannot resolve --dir: $dir"
[[ -n "$slug" ]] || slug="$(basename -- "$root")"
[[ "$slug" =~ ^[A-Za-z0-9._-]+$ ]] || die2 "bad slug: $(clean "$slug") (pass --slug)"
case "$main_file" in */*) die2 "bad --main-file: $main_file (a file name in --dir, no directory)" ;; esac

# The skipped directories as find tests. An --exclude is matched literally.
prune=( -name .git -o -name node_modules -o -name vendor )
for e in "${excludes[@]+"${excludes[@]}"}"; do
  e="${e#./}"; e="${e%/}"
  case "/$e/" in
    //|/./|*/../*|*[\*\?\[\\]*) die2 "bad --exclude: $e (a directory relative to --dir; no .., no * ? [ or backslash)" ;;
  esac
  case "$e" in /*) die2 "bad --exclude: $e (relative to --dir)" ;; esac
  prune+=( -o -path "./$e" )
done

json_abs=""
# json_ok: the --json target is no symlink and no directory, and when its
# directory is inside the plugin it also resolves inside: the plugin cannot
# send the write elsewhere with out -> /somewhere.
json_ok() {
  local d phys
  d="$(dirname -- "$json_abs")"
  [[ -d "$d" && ! -L "$json_abs" && ! -d "$json_abs" ]] || return 1
  phys="$(cd -P -- "$d" && pwd -P)" || return 1
  case "$d/" in
    "$root"/*|"$root_phys"/*) case "$phys/" in "$root_phys"/*) ;; *) return 1 ;; esac ;;
  esac
  return 0
}
if [[ -n "$json" ]]; then
  case "$json" in /*) json_abs="$json" ;; *) json_abs="$PWD/$json" ;; esac
  json_ok || die2 "bad --json: $json (its directory must exist; no symlink, no directory, not through a symlink in the plugin)"
fi

# Every level setting is checked now, before any rule runs.
for r in $RULES; do guards_level "$r" >/dev/null || exit 2; done

tmp="$(mktemp -d)"
# Guarded: a subshell inherits this trap. See tests/run_bounded_test.sh.
trap 'if [[ ${BASHPID-$$} == "$$" ]]; then safe_rm_rf "$tmp"; fi' EXIT

# -------------------------------------------------------------------- tree
# list <file> <find tests...>: matching paths (./ first, NUL separated,
# sorted) into <file>. find does not follow symlinks, and its messages (they
# hold file names) are dropped. Returns 1 when the tree could not be listed.
list() {
  local out="$1"; shift
  ( cd "$root" && LC_ALL=C find . \( "${prune[@]}" \) -prune -o "$@" -print0 2>/dev/null ) > "$tmp/list.raw" || return 1
  LC_ALL=C sort -z < "$tmp/list.raw" > "$out" || return 1
}

list "$tmp/all.list" || die2 "could not list every file under $root"
# A control character in a name (newline, tab, escape): no plugin needs one,
# and it would split the reports. Counted as bytes, never evaluated.
ctl="$(LC_ALL=C tr -d '\0' < "$tmp/all.list" | LC_ALL=C tr -cd '\001-\037\177' | wc -c | tr -d ' ')"
if [[ "$ctl" != 0 ]]; then
  while IFS= read -r -d '' p; do
    case "$p" in *[[:cntrl:]]*) die2 "control character in a file name: $(clean "$p")" ;; esac
  done < "$tmp/all.list"
  die2 "control character in a file name"
fi

# is_file <path>: a regular file that is not a symlink.
is_file() { [[ -f "$1" && ! -L "$1" ]]; }

# field <php|readme> <file> <name>: the value of the first "Name: value" line.
# php: within the first 8 KB, after comment characters, as WordPress reads a
# plugin header. readme: before the first "== Section ==".
field() {
  LC_ALL=C awk -v mode="$1" -v name="$3" '
    BEGIN { name = tolower(name); lead = (mode == "php") ? "^[ \t/*#@]*" : "^[ \t]*" }
    { line = $0; sub(/\r$/, "", line) }
    mode == "readme" && line ~ /^[ \t]*==[^=].*==[ \t]*$/ { exit }
    { if (match(tolower(line), lead name ":")) {
        v = substr(line, RLENGTH + 1)
        sub(/[ \t]*(\*\/|\?>).*$/, "", v); sub(/^[ \t]+/, "", v); sub(/[ \t]+$/, "", v)
        print v; exit }
      bytes += length($0) + 1
      if (mode == "php" && bytes > 8192) exit }' "$2" 2>/dev/null || true
}

if [[ -z "$main_file" ]]; then
  if is_file "$root/$slug.php"; then
    main_file="$slug.php"
  else
    for f in "$root"/*.php; do
      is_file "$f" || continue
      if [[ -n "$(field php "$f" 'Plugin Name')" ]]; then main_file="${f##*/}"; break; fi
    done
  fi
fi
[[ -n "$main_file" ]] || die2 "no main plugin file in $root ($slug.php, or a root *.php with a Plugin Name: header)"
is_file "$root/$main_file" || die2 "main plugin file not found, or a symlink: $main_file"
main="$root/$main_file"

readme=""
for f in "$root"/*; do
  is_file "$f" || continue
  if [[ "$(printf '%s' "${f##*/}" | tr '[:upper:]' '[:lower:]')" == "readme.txt" ]]; then readme="${f##*/}"; break; fi
done

# Annotations attach only to a path from the repository root: --repo-root,
# else the workspace, else the current directory (lib/guards.sh). A plugin
# outside it is named by its path in the plugin.
rel="$(guards_file_prefix "$root" "$PWD")" || exit 2
# ann <path in the plugin>: the path an annotation names.
ann() { guards_repo_file "$rel" "${1#./}"; }
main_ann="$(ann "$main_file")"
readme_ann="$(ann "${readme:-readme.txt}")"

echo "Checking $(guards_clean "$root" 0) (slug: $slug, main file: $(guards_clean "$main_file" 0))"

# fail <id> <message> [file] [line]: guards_fail, and kept for --json.
F_IDS=(); F_MSGS=()
fail() {
  local level where
  level="$(guards_level "$1")" || exit 2
  guards_fail "$@" || exit 2
  [[ "$level" != off ]] || return 0
  where="${3:-}"
  if [[ -n "$where" && -n "${4:-}" ]]; then where="$where:$4"; fi
  F_IDS+=("$1"); F_MSGS+=("${where:+$where: }$2")
}

is_version() { [[ "$1" =~ ^[0-9]+(\.[0-9]+)*$ ]]; }

# ------------------------------------------------------------- text-domain
td="$(field php "$main" 'Text Domain')"
dp="$(field php "$main" 'Domain Path')"
if [[ -z "$td" ]]; then
  fail meta.text-domain "no Text Domain: header (expected $slug)" "$main_ann"
elif [[ "$td" != "$slug" ]]; then
  fail meta.text-domain "Text Domain: '$(clean "$td")' is not the slug '$slug'" "$main_ann"
fi
if [[ -n "$dp" ]]; then
  if [[ "$dp" != /languages && "$dp" != /languages/ ]]; then
    fail meta.text-domain "Domain Path: '$(clean "$dp")' is not /languages" "$main_ann"
  fi
elif [[ -d "$root/languages" ]]; then
  fail meta.text-domain "no Domain Path: header, and languages/ exists (expected /languages)" "$main_ann"
fi
guards_pass meta.text-domain

# ---------------------------------------------------------------- requires
for name in "Requires at least" "Requires PHP"; do
  h="$(field php "$main" "$name")"
  if [[ -z "$h" ]]; then
    fail meta.requires "no $name: header" "$main_ann"
  elif ! is_version "$h"; then
    fail meta.requires "$name: '$(clean "$h")' is not a version number" "$main_ann"
  fi
  [[ -n "$readme" ]] || continue
  r="$(field readme "$root/$readme" "$name")"
  if [[ -z "$r" ]]; then
    fail meta.requires "no $name: line" "$readme_ann"
  elif [[ -n "$h" && "$r" != "$h" ]]; then
    fail meta.requires "$name: '$(clean "$r")' differs from '$(clean "$h")' in $main_file" "$readme_ann"
  fi
done
[[ -n "$readme" ]] || fail meta.requires "readme.txt not found" "$readme_ann"
guards_pass meta.requires

# ------------------------------------------------------------ tested-up-to
if [[ -z "$readme" ]]; then
  fail meta.tested-up-to "readme.txt not found" "$readme_ann"
else
  t="$(field readme "$root/$readme" 'Tested up to')"
  if [[ -z "$t" ]]; then
    fail meta.tested-up-to "no Tested up to: line" "$readme_ann"
  elif ! is_version "$t"; then
    fail meta.tested-up-to "Tested up to: '$(clean "$t")' is not a version number" "$readme_ann"
  fi
fi
guards_pass meta.tested-up-to

# -------------------------------------------------------------- stable-tag
# Compared as strings: 1.2.30 never equals 1.2.3.
v="$(field php "$main" Version)"
if [[ -z "$v" ]]; then
  fail meta.stable-tag "no Version: header" "$main_ann"
elif [[ ! "$v" =~ ^[0-9]+(\.[0-9]+){0,3}([-+][0-9A-Za-z.-]+)?$ ]]; then
  fail meta.stable-tag "Version: '$(clean "$v")' is not a version number" "$main_ann"
fi
if [[ -z "$readme" ]]; then
  fail meta.stable-tag "readme.txt not found" "$readme_ann"
else
  t="$(field readme "$root/$readme" 'Stable tag')"
  if [[ -z "$t" ]]; then
    fail meta.stable-tag "no Stable tag: line" "$readme_ann"
  elif [[ "$t" != trunk && -n "$v" && "$t" != "$v" ]]; then
    fail meta.stable-tag "Stable tag: '$(clean "$t")' does not match Version: '$(clean "$v")' in $main_file" "$readme_ann"
  fi
fi
guards_pass meta.stable-tag

# ----------------------------------------------------------------- license
# license_id <License: value>: a token for a GPL-compatible license (gpl2,
# gpl3, gpl, lgpl2, agpl3, mit, bsd, apache2, mpl2, ...), nothing for any
# other text. Spelling varies ("GPLv2 or later", "GPL-2.0-or-later", "GNU
# General Public License v2"), so the value is reduced to lower-case words.
license_id() {
  local s rest fam
  s="$(printf '%s' "$1" | LC_ALL=C tr '[:upper:]' '[:lower:]' | LC_ALL=C tr -c 'a-z0-9.+' ' ' | tr -s ' ')"
  s=" $s "
  case "$s" in
    *"commons clause"*|*proprietary*|*"all rights reserved"*|*noncommercial*|*"non commercial"*|*" nc "*) return 0 ;;
  esac
  fam=""
  case "$s" in
    *" lgpl"*) fam=lgpl; rest="${s#* lgpl}" ;;
    *"lesser general public licen"*) fam=lgpl; rest="${s#*lesser general public licen}" ;;
    *"library general public licen"*) fam=lgpl; rest="${s#*library general public licen}" ;;
    *" agpl"*) fam=agpl; rest="${s#* agpl}" ;;
    *"affero general public licen"*) fam=agpl; rest="${s#*affero general public licen}" ;;
    *" gpl"*) fam=gpl; rest="${s#* gpl}" ;;
    *"general public licen"*) fam=gpl; rest="${s#*general public licen}" ;;
  esac
  if [[ -n "$fam" ]]; then
    # The first number after the name is the major version, when there is one.
    if [[ "$rest" =~ ([0-9]+) ]]; then fam="$fam${BASH_REMATCH[1]}"; fi
    printf '%s' "$fam"; return 0
  fi
  case "$s" in
    *" mit "*|*" expat "*|*" x11 "*) printf mit ;;
    *"bsd 4"*|*"original bsd"*|*"4 clause"*) ;;
    *" bsd "*|*" 0bsd "*) printf bsd ;;
    *" apache 2"*|*" apache license 2"*|*" apache license version 2"*|*" apache software license 2"*|*" apache2"*) printf apache2 ;;
    *" mpl 2"*|*" mpl2"*|*"mozilla public license 2"*|*"mozilla public license version 2"*|*"mozilla public license v2"*) printf mpl2 ;;
    *" isc "*) printf isc ;;
    *" unlicense "*) printf unlicense ;;
    *" cc0 "*|*"creative commons zero"*) printf cc0 ;;
    *"public domain"*) printf public-domain ;;
    *" zlib "*) printf zlib ;;
    *" wtfpl "*) printf wtfpl ;;
    *" artistic 2"*|*" artistic license 2"*) printf artistic2 ;;
    *" boost "*|*" bsl 1"*) printf boost1 ;;
  esac
  return 0
}

lic="$(field php "$main" License)"
lic_id=""
if [[ -z "$lic" ]]; then
  fail meta.license "no License: header" "$main_ann"
else
  lic_id="$(license_id "$lic")"
  [[ -n "$lic_id" ]] || fail meta.license "License: '$(clean "$lic")' is not a known GPL-compatible license" "$main_ann"
fi
if [[ -n "$readme" ]]; then
  rl="$(field readme "$root/$readme" License)"
  if [[ -n "$rl" && -z "$(license_id "$rl")" ]]; then
    fail meta.license "License: '$(clean "$rl")' is not a known GPL-compatible license" "$readme_ann"
  fi
fi
guards_pass meta.license

# ------------------------------------------------------------ license-file
# license_text_id <file>: the token of the license text in the file's first
# 8 KB, nothing when it is not recognized. The earliest known phrase decides:
# the GPL text names the Lesser GPL further down.
license_text_id() {
  LC_ALL=C awk '
    function pick(sig, id,   i) { i = index(t, sig); if (i > 0 && (best == 0 || i < best)) { best = i; fam = id } }
    { bytes += length($0) + 1; if (bytes > 8192) exit
      l = tolower($0); gsub(/[^a-z0-9.,\/]+/, " ", l); t = t " " l }
    END {
      gsub(/ +/, " ", t); best = 0; fam = ""
      pick("gnu lesser general public license", "lgpl"); pick("gnu library general public license", "lgpl")
      pick("gnu affero general public license", "agpl"); pick("gnu general public license", "gpl")
      pick("apache license", "apache"); pick("mozilla public license", "mpl")
      pick("mit license", "mit"); pick("permission is hereby granted, free of charge", "mit")
      pick("redistribution and use in source and binary forms", "bsd")
      pick("permission to use, copy, modify, and/or distribute this software", "isc")
      pick("this is free and unencumbered software released into the public domain", "unlicense")
      pick("cc0 1.0 universal", "cc0")
      if (fam ~ /gpl$/ || fam == "apache" || fam == "mpl") {
        rest = substr(t, best)
        if (match(rest, /version [0-9]+/)) fam = fam substr(rest, RSTART + 8, RLENGTH - 8)
      }
      print fam }' "$1" 2>/dev/null || true
}
# same_license <header token> <file token>: same family, and the same major
# version when both name one.
same_license() {
  local hf="${1%%[0-9]*}" ff="${2%%[0-9]*}" hv fv
  hv="${1#"$hf"}"; fv="${2#"$ff"}"
  [[ "$hf" == "$ff" ]] || return 1
  [[ -z "$hv" || -z "$fv" || "$hv" == "$fv" ]]
}
for f in "$root"/*; do
  is_file "$f" || continue
  case "$(printf '%s' "${f##*/}" | tr '[:upper:]' '[:lower:]')" in
    license|license.txt|license.md|licence|licence.txt|licence.md|copying|copying.txt) ;;
    *) continue ;;
  esac
  file_id="$(license_text_id "$f")"
  # An unknown text, or a header meta.license already reported: nothing to compare.
  # "Public domain" names no one text.
  [[ -n "$file_id" && -n "$lic_id" && "$lic_id" != public-domain ]] || continue
  if ! same_license "$lic_id" "$file_id"; then
    fail meta.license-file "the license text reads as '$file_id', and License: '$(clean "$lic")' in $main_file reads as '$lic_id'" "$(ann "${f##*/}")"
  fi
done
guards_pass meta.license-file

# ---------------------------------------------------------- readme-sections
# Headings of the readme as "<level><TAB><lower-case title>": level 2 is
# "== Title ==" or "## Title", level 3 "= Title =" or "### Title".
: > "$tmp/headings"
if [[ -n "$readme" ]]; then
  LC_ALL=C awk '
    { line = $0; sub(/\r$/, "", line); sub(/^[ \t]+/, "", line); sub(/[ \t]+$/, "", line) }
    line ~ /^===/ { next }
    line ~ /^==[^=]/ && line ~ /[^=]==$/ { lvl = 2; t = substr(line, 3, length(line) - 4) }
    line ~ /^=[^=]/ && line ~ /[^=]=$/   { lvl = 3; t = substr(line, 2, length(line) - 2) }
    line ~ /^##[ \t]/                    { lvl = 2; t = substr(line, 3); sub(/[ \t#]+$/, "", t) }
    line ~ /^###[ \t]/                   { lvl = 3; t = substr(line, 4); sub(/[ \t#]+$/, "", t) }
    lvl { sub(/^[ \t]+/, "", t); sub(/[ \t]+$/, "", t); print lvl "\t" tolower(t); lvl = 0 }
  ' "$root/$readme" > "$tmp/headings" 2>/dev/null || true
fi
# has_heading <level|any> <exact|prefix> <title...>: 0 when a heading matches
# one of the titles.
has_heading() {
  local level="$1" how="$2"; shift 2
  local IFS='|'
  LC_ALL=C awk -F '\t' -v level="$level" -v how="$how" -v titles="$*" '
    BEGIN { n = split(titles, want, "|"); r = 1 }
    level != "any" && $1 != level { next }
    { for (i = 1; i <= n; i++)
        if ((how == "exact" && $2 == want[i]) || (how == "prefix" && index($2, want[i]) == 1)) r = 0 }
    END { exit r }' "$tmp/headings"
}
if [[ -z "$readme" ]]; then
  fail meta.readme-sections "readme.txt not found" "$readme_ann"
else
  for sec in Description Installation Changelog; do
    has_heading 2 exact "$(printf '%s' "$sec" | tr '[:upper:]' '[:lower:]')" \
      || fail meta.readme-sections "no '== $sec ==' section" "$readme_ann"
  done
fi
guards_pass meta.readme-sections

# ------------------------------------------------------------ source scans
# One pass over the PHP files: the first call of each kind, as
# "<kind><TAB><line><TAB><path>". A line that starts as a comment is left out.
list "$tmp/php.list" -type f -name '*.php' || die2 "could not list every file under $root"
list "$tmp/js.list" -type f \( -name '*.js' -o -name '*.jsx' -o -name '*.mjs' -o -name '*.ts' -o -name '*.tsx' \) \
  || die2 "could not list every file under $root"
: > "$tmp/hits"
scan_failed=false
if [[ -s "$tmp/php.list" ]]; then
  ( cd "$root" && xargs -0 env LC_ALL=C awk '
      /^[ \t]*(\/\/|#|\*|\/\*)/ { next }
      !seen["http"] && /(^|[^A-Za-z0-9_>$:])(wp_(safe_)?remote_(get|post|head|request|fopen)|curl_(multi_)?init)[ \t]*\(/ {
        seen["http"] = 1; print "http\t" FNR "\t" FILENAME }
      !seen["hook"] && /(^|[^A-Za-z0-9_>$:])register_uninstall_hook[ \t]*\(/ {
        seen["hook"] = 1; print "hook\t" FNR "\t" FILENAME }
      !seen["i18n"] && /(^|[^A-Za-z0-9_>$:])(__|_e|_x|_n|_ex|_nx|_n_noop|_nx_noop|esc_html__|esc_html_e|esc_html_x|esc_attr__|esc_attr_e|esc_attr_x)[ \t]*\(/ {
        seen["i18n"] = 1; print "i18n\t" FNR "\t" FILENAME }
    ' < "$tmp/php.list" ) >> "$tmp/hits" 2>/dev/null || scan_failed=true
fi
# Script files: one that names the WordPress i18n package has strings.
if [[ -s "$tmp/js.list" ]]; then
  ( cd "$root" && xargs -0 env LC_ALL=C awk '
      !seen && (/@wordpress\/i18n/ || /wp\.i18n/) { seen = 1; print "i18n\t" FNR "\t" FILENAME }
    ' < "$tmp/js.list" ) >> "$tmp/hits" 2>/dev/null || scan_failed=true
fi
if [[ "$scan_failed" == true ]]; then
  echo "ci_wp_plugin_meta_check: some source files could not be read; the source rules saw only the rest" >&2
fi
# hit <kind>: sets hit_file and hit_line to the first hit, or returns 1.
hit() {
  local kind ln file
  hit_file=""; hit_line=""
  while IFS=$'\t' read -r kind ln file; do
    if [[ "$kind" == "$1" && "$ln" =~ ^[0-9]+$ && -n "$file" ]]; then
      hit_file="${file#./}"; hit_line="$ln"; return 0
    fi
  done < "$tmp/hits"
  return 1
}

# ------------------------------------------------------- external-services
if hit http; then
  if [[ -z "$readme" ]]; then
    fail meta.external-services "calls a remote service here, and readme.txt was not found" "$(ann "$hit_file")" "$hit_line"
  elif ! has_heading any prefix "external service" "third party service" "third-party service"; then
    fail meta.external-services "calls a remote service here, and $readme has no 'External services' section" "$(ann "$hit_file")" "$hit_line"
  fi
fi
guards_pass meta.external-services

# --------------------------------------------------------------- uninstall
if ! is_file "$root/uninstall.php" && ! hit hook; then
  fail meta.uninstall "no uninstall.php and no register_uninstall_hook() call: options and tables stay after the plugin is deleted" "$main_ann"
fi
guards_pass meta.uninstall

# --------------------------------------------------------------------- pot
if hit i18n; then
  pot="languages/$slug.pot"
  if [[ -L "$root/languages" ]] || ! is_file "$root/$pot"; then
    fail meta.pot "translatable strings (first: $hit_file:$hit_line), and no $pot" "$(ann "$pot")"
  elif ! awk '/^msgid "/ { n++ } END { exit !(n > 1) }' "$root/$pot" 2>/dev/null; then
    # Every msgid except the header's empty one.
    fail meta.pot "translatable strings (first: $hit_file:$hit_line), and $pot has none" "$(ann "$pot")"
  fi
fi
guards_pass meta.pot

# ----------------------------------------------------------- dev-leftovers
# The strays of ci_wp_verify_dist.sh that are wrong in a source checkout too
# (not *.test.js, which is source), plus editor swap files, PHP's error_log
# and a macOS archive directory. A matching directory is reported once.
list "$tmp/left.list" \( -iname '*.log' -o -iname '*.bak' -o -name '*~' -o -iname '*.orig' -o -iname '*.rej' \
  -o -iname '*.swp' -o -iname '*.swo' -o -iname '*.tmp' -o -iname .DS_Store -o -iname Thumbs.db \
  -o -name error_log -o -name __MACOSX \) -prune || die2 "could not list every file under $root"
while IFS= read -r -d '' p; do
  fail meta.dev-leftovers "development leftover" "$(ann "$p")"
done < "$tmp/left.list"
guards_pass meta.dev-leftovers

# ----------------------------------------------------------------- summary
status=0
guards_summary || status=$?
[[ $status -le 1 ]] || exit "$status"

# json_str <text>: a JSON string. Other bytes than printable ASCII become '?'
# (file names are not cleaned before), so only the backslash and the quote
# need escaping.
json_str() {
  printf '"%s"' "$(printf '%s' "$1" | LC_ALL=C tr -c ' -~' '?' | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g')"
}
if [[ -n "$json_abs" ]]; then
  {
    printf '{\n  "tool": "ci_wp_plugin_meta_check",\n  "slug": %s,\n' "$(json_str "$slug")"
    if [[ $status -eq 0 ]]; then printf '  "ok": true,\n'; else printf '  "ok": false,\n'; fi
    printf '  "checks": {'
    sep=""
    for r in $RULES; do
      level="$(guards_level "$r")" || exit 2
      msg=""; st=pass; ok=true
      for ((i = 0; i < ${#F_IDS[@]}; i++)); do
        if [[ "${F_IDS[$i]}" == "$r" ]]; then msg="${msg:+$msg; }${F_MSGS[$i]}"; st=fail; fi
      done
      if [[ "$level" == off ]]; then st=off; fi
      if [[ "$st" == fail && "$level" == error ]]; then ok=false; fi
      printf '%s\n    "%s": {"ok": %s, "level": "%s", "status": "%s", "message": %s}' \
        "$sep" "$r" "$ok" "$level" "$st" "$(json_str "$msg")"
      sep=","
    done
    printf '\n  }\n}\n'
  } > "$tmp/report.json"
  # Checked again: the run may have taken a while.
  json_ok || die2 "bad --json: $json (no symlink, no directory, not through a symlink in the plugin)"
  cat "$tmp/report.json" > "$json_abs" || die2 "could not write --json: $json"
  echo "JSON: $(guards_clean "$json" 0)"
fi
exit "$status"
