#!/usr/bin/env bash
# SCRIPT: ci_wp_verify_dist.sh
# DESCRIPTION: Verify a built WordPress plugin payload (directory or zip) before it ships.
# USAGE: scripts/ci_wp_verify_dist.sh (--dir <path> | --zip <file>) [options]
# PARAMETERS:
#   --dir <path>              Built plugin directory (the one that holds <slug>.php).
#   --zip <file>              Release zip. Unpacked to a temporary directory and
#                             checked instead of --dir. With both, the zip is checked
#                             and dist.manifest also requires the same file list in both.
#   --slug <slug>             Plugin slug (default: the directory name, or the zip's
#                             single top-level directory).
#   --main-file <file>        Main plugin file (default: <slug>.php, else the first
#                             root *.php with a "Plugin Name:" header).
#   --required <path>         Extra file the payload must contain. Repeatable. The main
#                             file and readme.txt are always required.
#   --extra-forbidden <name>  Extra top-level name or glob to refuse. Repeatable.
#   --allow-entry <name>      Remove a name from the default forbidden list, e.g.
#                             vendor for a plugin that ships its dependencies. Repeatable.
#   --allow-trunk             Accept "Stable tag: trunk".
#   --max-size-kb <N>         Hard size limit (default: 10240, the WordPress.org upload
#                             limit). Above it the run fails at any level.
#   --allow-oversize          Allow --max-size-kb above 25600.
#   --warn-size-kb <N>        Early size warning (default: 5120).
#   --min-pot-strings <N>     Require languages/<slug>.pot with at least N strings
#                             (default: 0, no check).
#   --manifest <path>         Write the sorted file list here (default: next to --zip
#                             as <zip without .zip>.manifest.txt; none for --dir only).
#   --repo-root <dir>         Repository root: with --dir alone a failure names a
#                             file by its path from there (default:
#                             GITHUB_WORKSPACE, when --dir is inside it). With
#                             --zip: the path in the zip.
#   --level <error|warn|off>  Level for every rule not set by id.
#   --rule-level <id=level>   Level for one rule. Repeatable.
#   --config <file>           Rule levels file (default: .wp-guards.yml in the current
#                             directory). One inside the payload is never read.
#   -h, --help                Show this help message. Read only as the first
#                             argument; anywhere else it is exit 2.
# EXIT_CODES:
#   0  Every error-level rule passed (also -h/--help).
#   1  An error-level rule failed, or the payload is above --max-size-kb.
#   2  Bad arguments: unknown option, an option without its value or with one
#      that starts with '-', neither --dir nor --zip, a missing directory or zip,
#      a bad number or level, --max-size-kb above 25600 without --allow-oversize,
#      --warn-size-kb above --max-size-kb, unzip missing, or a zip that could not
#      be unpacked. Also a --repo-root that is no directory or, with --dir alone,
#      does not hold --dir.
# EXAMPLE:
#   scripts/ci_wp_verify_dist.sh --zip build/my-plugin-1.2.3.zip --allow-entry vendor
# ----------------------------------------------------
#
# Rules, each with a level (error, warn, off; default error):
#   dist.forbidden  VCS/CI files, node_modules, vendor, tests, bin, scripts, docs,
#                   dist, IDE dirs, manifests, lockfiles, linter configs, .env at
#                   the top level, in any case. A block plugin's build/ is allowed.
#                   Any path with a control character (newline, tab) anywhere.
#   dist.dotfiles   no dotfile or dot-directory anywhere.
#   dist.symlinks   no symlinks.
#   dist.strays     no *.log *.bak *~ *.orig *.rej *.test.js .DS_Store Thumbs.db.
#   dist.required   main file, readme.txt (any case) and every --required path.
#   dist.version    main file Version: equals readme Stable tag:.
#   dist.size       above --warn-size-kb: a warning. Above --max-size-kb: a hard
#                   stop no level lowers.
#   dist.pot        languages/<slug>.pot has at least --min-pot-strings strings.
#   dist.secrets    gitleaks (dir, default rules, archives 3 deep) on the payload
#                   and on the printable strings of every file, plus
#                   check_sensitive.sh --binary per file (machine identifiers, home
#                   paths, personal terms; author emails do not block). When
#                   gitleaks cannot run or a file cannot be read, the rule fails:
#                   credentials NOT checked.
#                   Only file and rule are printed, never the value; in CI one line
#                   with neither (see scripts/security_notice.sh).
#   dist.manifest   the manifest is written; with --dir and --zip, both list the
#                   same files.
#
# The payload must not configure its own checks, so a .wp-guards.yml inside it
# is ignored (it is a dotfile and fails dist.dotfiles anyway).
#
# The payload is untrusted, and its file names and header values are printed.
# None may run as a GitHub workflow command: unzip's output goes through
# guards_log_untrusted, every other value through guards_clean or guards_fail.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_HELPERS_DIR="${SCRIPT_HELPERS_DIR:-$(cd "$SCRIPT_DIR/.." && pwd)}"

# shellcheck source=/dev/null
source "${SCRIPT_HELPERS_DIR}/helpers.sh"
shlib_import logging help guards safe_rm

usage() { show_help "${BASH_SOURCE[0]}"; }
die2() { echo "ci_wp_verify_dist: $(guards_clean "$*" 0)" >&2; exit 2; }

RULES="dist.forbidden dist.dotfiles dist.symlinks dist.strays dist.required dist.version dist.size dist.pot dist.secrets dist.manifest"
for r in $RULES; do guards_rule_register "$r" error || exit 2; done

# Help is read only as the first argument: `--main-file --help` is no request
# for help, and must not end a check with exit 0.
case "${1:-}" in -h|--help) usage; exit 0 ;; esac

guards_load_config || exit 2
guards_parse_args "$@" || exit 2
set -- "${GUARDS_REST[@]+"${GUARDS_REST[@]}"}"

dir=""; zip=""; slug=""; main_file=""; manifest=""
required=(); extra_forbidden=(); allowed=()
allow_trunk=false; allow_oversize=false
max_kb=10240; warn_kb=5120; min_pot=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dir) guards_require_value "$@" || exit 2; dir="$2"; shift 2 ;;
    --zip) guards_require_value "$@" || exit 2; zip="$2"; shift 2 ;;
    --slug) guards_require_value "$@" || exit 2; slug="$2"; shift 2 ;;
    --main-file) guards_require_value "$@" || exit 2; main_file="$2"; shift 2 ;;
    --required) guards_require_value "$@" || exit 2; required+=("$2"); shift 2 ;;
    --extra-forbidden) guards_require_value "$@" || exit 2; extra_forbidden+=("$2"); shift 2 ;;
    --allow-entry) guards_require_value "$@" || exit 2; allowed+=("$2"); shift 2 ;;
    --allow-trunk) allow_trunk=true; shift ;;
    --allow-oversize) allow_oversize=true; shift ;;
    --max-size-kb) guards_require_value "$@" || exit 2; max_kb="$2"; shift 2 ;;
    --warn-size-kb) guards_require_value "$@" || exit 2; warn_kb="$2"; shift 2 ;;
    --min-pot-strings) guards_require_value "$@" || exit 2; min_pot="$2"; shift 2 ;;
    --manifest) guards_require_value "$@" || exit 2; manifest="$2"; shift 2 ;;
    --repo-root) guards_require_value "$@" || exit 2; guards_set_repo_root "$2" || exit 2; shift 2 ;;
    -h|--help) die2 "$1 is read only as the first argument" ;;
    *) usage >&2; die2 "unknown option: $1" ;;
  esac
done

for n in "$max_kb" "$warn_kb" "$min_pot"; do
  [[ "$n" =~ ^[0-9]+$ ]] || die2 "not a whole number: '$n'"
done
# Leading zeros dropped, so 010 is ten and not octal.
dec() { local v="${1#"${1%%[!0]*}"}"; printf '%s' "${v:-0}"; }
max_kb="$(dec "$max_kb")"; warn_kb="$(dec "$warn_kb")"; min_pot="$(dec "$min_pot")"
[[ $max_kb -gt 0 ]] || die2 "--max-size-kb must be above 0"
if [[ $max_kb -gt 25600 && "$allow_oversize" != true ]]; then
  die2 "--max-size-kb $max_kb is above 25600: pass --allow-oversize to allow it"
fi
[[ $warn_kb -le $max_kb ]] || die2 "--warn-size-kb $warn_kb is above --max-size-kb $max_kb"
[[ -n "$dir" || -n "$zip" ]] || { usage >&2; die2 "--dir or --zip is required"; }
if [[ -n "$dir" ]]; then [[ -d "$dir" ]] || die2 "--dir not found: $dir"; dir="$(cd "$dir" && pwd)"; fi
if [[ -n "$zip" ]]; then
  [[ -f "$zip" ]] || die2 "--zip not found: $zip"
  zip="$(cd "$(dirname "$zip")" && pwd)/$(basename "$zip")"
  command -v unzip >/dev/null 2>&1 || die2 "unzip is not installed"
fi
if [[ -n "$slug" && ! "$slug" =~ ^[A-Za-z0-9._-]+$ ]]; then die2 "bad --slug: $slug"; fi

tmp="$(mktemp -d)"
# Guarded: a subshell inherits this trap. See tests/run_bounded_test.sh.
trap 'if [[ ${BASHPID-$$} == "$$" ]]; then safe_rm_rf "$tmp"; fi' EXIT

# ------------------------------------------------------------------ payload
root="$dir"
if [[ -n "$zip" ]]; then
  mkdir "$tmp/unz"
  unzip -q "$zip" -d "$tmp/unz" >"$tmp/unzip.log" 2>&1 || { guards_log_untrusted unzip "$tmp/unzip.log"; die2 "could not unpack $zip"; }
  # A WordPress zip holds one top-level <slug>/ directory. Anything else is
  # checked as it is (the main file must then be at the zip root).
  top=()
  while IFS= read -r -d '' e; do top+=("$e"); done < <(find "$tmp/unz" -mindepth 1 -maxdepth 1 -print0)
  if [[ ${#top[@]} -eq 1 && -d "${top[0]}" && ! -L "${top[0]}" ]]; then
    root="${top[0]}"
  else
    root="$tmp/unz"
    [[ -n "$slug" ]] || slug="$(basename "$zip" .zip)"
  fi
fi
# fail_at <rule> <message> <path in the payload>: guards_fail, with the path
# from the repository root when --dir is a subdirectory of it (lib/guards.sh).
# A zip is no part of the repository: its files keep their path in the zip.
# The x keeps a newline at the end of a file name through $( ).
rel=""
if [[ -z "$zip" ]]; then rel="$(guards_file_prefix "$root")" || exit 2; fi
fail_at() {
  local f="$3"
  if [[ -n "$rel" ]]; then f="$(guards_repo_file "$rel" "$f"; printf x)"; f="${f%x}"; fi
  guards_fail "$1" "$2" "$f"
}
[[ -n "$slug" ]] || slug="$(basename "$root")"
# With a zip the slug is the name of its top-level directory.
echo "Checking $(guards_clean "$([[ -n "$zip" ]] && echo "$zip" || echo "$root")" 0) (slug: $(guards_clean "$slug"))"

# list_paths <root> <find args...>: relative paths, NUL separated, sorted.
list_paths() {
  local r="$1"; shift
  ( cd "$r" && find . -mindepth 1 "$@" -print0 ) | while IFS= read -r -d '' p; do
    printf '%s\0' "${p#./}"
  done | LC_ALL=C sort -z
}

# -------------------------------------------------------------- forbidden
DEFAULT_FORBIDDEN=(
  .git .github .gitlab .gitlab-ci.yml .circleci .travis.yml .gitignore .gitattributes
  .distignore .editorconfig .env '.env.*' .idea .vscode .wordpress-org .build
  node_modules vendor tests test spec bin scripts docs dist
  composer.json composer.lock package.json package-lock.json yarn.lock pnpm-lock.yaml
  phpunit.xml phpunit.xml.dist '.phpcs.xml*' 'phpcs.xml*' 'phpstan.neon*' 'psalm.xml*'
  '.eslintrc*' '.stylelintrc*' '.prettierrc*' 'Gruntfile.js' 'gulpfile.js'
  'webpack.config.js' 'Makefile' 'Dockerfile' 'docker-compose*.yml'
)
forbidden=()
for f in "${DEFAULT_FORBIDDEN[@]}"; do
  keep=1
  for a in "${allowed[@]+"${allowed[@]}"}"; do [[ "$a" == "$f" ]] && keep=0; done
  [[ $keep -eq 1 ]] && forbidden+=("$f")
done
forbidden+=("${extra_forbidden[@]+"${extra_forbidden[@]}"}")
# Case-insensitive: Tests/ or Vendor/ ship just as well, and a case-insensitive
# file system (macOS) makes the two the same entry.
shopt -s nocasematch
while IFS= read -r -d '' p; do
  for f in "${forbidden[@]}"; do
    # shellcheck disable=SC2053  # $f is a glob on purpose
    if [[ "$p" == $f ]]; then
      fail_at dist.forbidden "forbidden top-level entry ($f)" "$p"; break
    fi
  done
done < <(list_paths "$root" -maxdepth 1)
shopt -u nocasematch
# A control character (newline, tab, escape) in any path: no plugin needs one,
# and a newline splits the entry in the line-based manifest.
while IFS= read -r -d '' p; do
  if [[ "$p" == *[[:cntrl:]]* ]]; then
    fail_at dist.forbidden "control character in a path name" "$(printf '%s' "$p" | LC_ALL=C tr '[:cntrl:]' '?')"
  fi
done < <(list_paths "$root")
guards_pass dist.forbidden

# ---------------------------------------------------------------- dotfiles
# A dot-directory is reported once, not once per file inside it.
while IFS= read -r -d '' p; do
  fail_at dist.dotfiles "dotfile in the payload" "$p"
done < <(list_paths "$root" -name '.*' -prune)
guards_pass dist.dotfiles

# ---------------------------------------------------------------- symlinks
while IFS= read -r -d '' p; do
  fail_at dist.symlinks "symlink in the payload" "$p"
done < <(list_paths "$root" -type l)
guards_pass dist.symlinks

# ------------------------------------------------------------------ strays
while IFS= read -r -d '' p; do
  fail_at dist.strays "stray file" "$p"
done < <(list_paths "$root" \( -name '*.log' -o -name '*.bak' -o -name '*~' -o -name '*.orig' \
  -o -name '*.rej' -o -name '*.test.js' -o -name .DS_Store -o -name Thumbs.db \) )
guards_pass dist.strays

# ---------------------------------------------------------------- required
if [[ -z "$main_file" ]]; then
  if [[ -f "$root/$slug.php" ]]; then
    main_file="$slug.php"
  else
    for f in "$root"/*.php; do
      [[ -f "$f" ]] || continue
      if grep -Eiq '^[[:space:]/*#@]*Plugin Name:' "$f"; then main_file="${f##*/}"; break; fi
    done
  fi
fi
readme=""
for f in "$root"/*; do
  [[ -f "$f" ]] || continue
  if [[ "$(printf '%s' "${f##*/}" | tr '[:upper:]' '[:lower:]')" == "readme.txt" ]]; then readme="${f##*/}"; break; fi
done
if [[ -z "$main_file" || ! -f "$root/$main_file" ]]; then
  guards_fail dist.required "main plugin file missing (${main_file:-$slug.php}, or a root *.php with a Plugin Name: header)"
fi
[[ -n "$readme" ]] || guards_fail dist.required "readme.txt missing"
for f in "${required[@]+"${required[@]}"}"; do
  [[ -e "$root/$f" ]] || fail_at dist.required "required file missing" "$f"
done
guards_pass dist.required

# ----------------------------------------------------------------- version
# header_value <file> <name>: the first "Name: value" line, trimmed.
header_value() {
  # Case-insensitive name; no sed I flag, which BSD sed lacks.
  awk -v name="$2" '
    { line = $0; sub(/\r$/, "", line); low = tolower(line)
      if (match(low, "^[[:space:]/*#@]*" tolower(name) ":")) {
        v = substr(line, RLENGTH + 1); sub(/^[[:space:]]+/, "", v); sub(/[[:space:]].*/, "", v)
        print v; exit } }' "$1" 2>/dev/null
}
version_ok() { [[ "$1" =~ ^[0-9]+(\.[0-9]+){0,3}([-+][0-9A-Za-z.-]+)?$ ]]; }
if [[ -n "$main_file" && -f "$root/$main_file" && -n "$readme" ]]; then
  v="$(header_value "$root/$main_file" Version)"
  t="$(header_value "$root/$readme" 'Stable tag')"
  if [[ -z "$v" ]]; then
    fail_at dist.version "no Version: header" "$main_file"
  elif ! version_ok "$v"; then
    fail_at dist.version "Version: '$v' is not a version number" "$main_file"
  fi
  if [[ -z "$t" ]]; then
    fail_at dist.version "no Stable tag: line" "$readme"
  elif [[ "$t" == trunk ]]; then
    [[ "$allow_trunk" == true ]] || fail_at dist.version "Stable tag: trunk (pass --allow-trunk to accept it)" "$readme"
  elif [[ -n "$v" && "$t" != "$v" ]]; then
    fail_at dist.version "Stable tag: $t does not match Version: $v in $main_file" "$readme"
  fi
  guards_pass dist.version
fi

# -------------------------------------------------------------------- size
# The zip when given (that is what is uploaded), else the bytes of every file.
if [[ -n "$zip" ]]; then
  bytes="$(wc -c < "$zip" | tr -d ' ')"; what="zip"
else
  # Sizes from ls -ln (column 5): an unreadable file still counts, and is
  # reported by dist.secrets instead of aborting the run here.
  bytes="$( (cd "$root" && find . -type f -exec ls -ln {} +) | awk '{ s += $5 } END { printf "%d", s }')" \
    || die2 "could not size the payload"
  what="payload"
fi
kb=$(( (bytes + 1023) / 1024 ))
size_level="$(guards_level dist.size)" || exit 2
hard_stop=false
if [[ $kb -gt $max_kb ]]; then
  hard_stop=true
  msg="$what is $kb KB, above the hard limit of $max_kb KB (--max-size-kb). No level setting lowers this limit: the run fails."
  [[ "$size_level" == off ]] || guards_fail dist.size "$msg"
  [[ "$size_level" == error ]] || echo "ERROR [dist.size] $msg (level $size_level ignored)"
elif [[ $kb -gt $warn_kb ]]; then
  [[ "$size_level" == off ]] || echo "WARN [dist.size] $what is $kb KB, above --warn-size-kb $warn_kb KB (limit $max_kb KB)"
  guards_pass dist.size
else
  guards_pass dist.size
fi

# --------------------------------------------------------------------- pot
if [[ $min_pot -gt 0 ]]; then
  pot="languages/$slug.pot"
  if [[ ! -f "$root/$pot" ]]; then
    fail_at dist.pot "translation template missing (--min-pot-strings $min_pot)" "$pot"
  else
    # Every msgid except the header's empty one.
    count="$(grep -c '^msgid "..*"' "$root/$pot" || true)"
    count=$((count + $(grep -c '^msgid ""$' "$root/$pot" || true) - 1))
    [[ $count -ge 0 ]] || count=0
    if [[ $count -lt $min_pot ]]; then
      fail_at dist.pot "$count strings, fewer than --min-pot-strings $min_pot" "$pot"
    fi
  fi
  guards_pass dist.pot
fi

# ----------------------------------------------------------------- secrets
in_ci() { [[ -n "${CI:-}${GITHUB_ACTIONS:-}" ]]; }
secrets_found=false
# secret_hit <file> <what>: locally file and rule. In CI one line for the
# whole run: no file, rule or count reaches a CI log.
secret_hit() {
  if in_ci; then
    [[ "$secrets_found" == true ]] || guards_fail dist.secrets "credentials or sensitive data found in the payload (details are not printed in CI)"
  else
    fail_at dist.secrets "$2" "$1"
  fi
  secrets_found=true
}
secrets_level="$(guards_level dist.secrets)" || exit 2
if [[ "$secrets_level" != off ]]; then
  # gitleaks: GITLEAKS_BIN when set, else the pinned one lib/gitleaks.sh resolves.
  gl=""
  if [[ -n "${GITLEAKS_BIN:-}" ]]; then
    [[ -x "$GITLEAKS_BIN" ]] && gl="$GITLEAKS_BIN"
  else
    gl="$( ( set +eu; shlib_import foxguard gitleaks && gitleaks_resolve ) 2>"$tmp/gl.resolve" )" || gl=""
  fi
  if [[ -z "$gl" ]]; then
    sed 's/^/gitleaks: /' "$tmp/gl.resolve" 2>/dev/null >&2 || true
    guards_fail dist.secrets "gitleaks is not available: credentials NOT checked. Install it: scripts/ci_security.sh --install-gitleaks"
  else
    # Our own config, so a .gitleaks.toml in the payload cannot allow itself.
    printf 'title = "script-helpers default"\n[extend]\nuseDefault = true\n' > "$tmp/gitleaks.toml"
    mkdir "$tmp/glsrc" "$tmp/bstr"
    : > "$tmp/bstr.map"; : > "$tmp/gl.all"
    # The default rules skip many files by path (*.png, *.svg, *.min.js,
    # lockfiles) and gitleaks skips binary files. So the printable runs (8+
    # characters) of EVERY file are scanned again from a mirror: <n>.txt, with
    # bstr.map mapping n back to the payload path (short names: no NAME_MAX
    # trouble). A file whose strings cannot be read fails closed. Nested
    # archives (zip, phar, tar.gz) are opened by gitleaks itself, 3 deep.
    n=0
    # The ZIP itself goes through the mirror too: its comment and other bytes
    # outside the members are not in the unpacked payload.
    while IFS= read -r -d '' p; do
      src_file="$root/$p"
      if [[ -n "$zip" && "$p" == "$zip" ]]; then src_file="$zip"; p="$(basename -- "$zip") (archive)"; fi
      [[ -s "$src_file" ]] || continue
      n=$((n + 1))
      # A fixed first line: gitleaks sniffs the start of a file, and a mirror
      # that began with "%PDF-1.7" or another magic would be skipped as binary.
      if { echo "printable strings of a payload file"
           LC_ALL=C tr -c '[:print:]\t' '\n' < "$src_file" 2>/dev/null | awk 'length >= 8'
         } > "$tmp/bstr/$n.txt"; then
        printf '%s\t%s\n' "$n" "$p" >> "$tmp/bstr.map"
      else
        rm -f -- "$tmp/bstr/$n.txt"
        fail_at dist.secrets "could not extract strings: credentials NOT checked" "$p"
      fi
    done < <(list_paths "$root" -type f; if [[ -n "$zip" ]]; then printf '%s\0' "$zip"; fi)
    if [[ "$("$gl" dir --help 2>&1)" != *--max-archive-depth* ]]; then
      guards_fail dist.secrets "$gl has no 'dir --max-archive-depth' (gitleaks 8.19 or newer): credentials NOT checked"
    else
      # scan_dir <dir> <map>: one gitleaks run; "path<TAB>rule" lines appended
      # to gl.all. With a map, the mirror's <n>.txt is turned back into the path.
      scan_dir() {
        local src="$1" map="${2:-/dev/null}" rc=0
        rm -f -- "$tmp/gl.json"
        ( cd "$tmp/glsrc" && "$gl" dir "$src" --max-archive-depth 3 --config "$tmp/gitleaks.toml" \
            --ignore-gitleaks-allow --no-banner --redact --exit-code 1 --report-format json \
            --report-path "$tmp/gl.json" ) >"$tmp/gl.out" 2>&1 || rc=$?
        if [[ $rc -eq 1 && -s "$tmp/gl.json" ]]; then
          # Pairs of RuleID and File from the JSON report; the value is never read.
          if ! awk -v root="$src/" -v usemap="$([[ -n "${2:-}" ]] && echo 1)" '
            FILENAME != ARGV[ARGC - 1] { split($0, kv, "\t"); m[kv[1] ".txt"] = substr($0, length(kv[1]) + 2); next }
            /"RuleID":/ { r = $0; sub(/.*"RuleID": *"/, "", r); sub(/".*/, "", r) }
            /"File":/   { f = $0; sub(/.*"File": *"/, "", f); sub(/",? *$/, "", f)
                          if (index(f, root) == 1) f = substr(f, length(root) + 1)
                          if (usemap) f = m[f]
                          if (f == "") { bad = 1; next }
                          print f "\t" r; got = 1 }
            END { exit (bad || !got) }' "$map" "$tmp/gl.json" >> "$tmp/gl.all"; then
            guards_fail dist.secrets "gitleaks reported findings that could not be read: credentials NOT checked"
          fi
        elif [[ $rc -ne 0 ]]; then
          guards_fail dist.secrets "gitleaks failed (exit $rc): credentials NOT checked"
        fi
      }
      scan_dir "$root"
      [[ $n -eq 0 ]] || scan_dir "$tmp/bstr" "$tmp/bstr.map"
      while IFS=$'\t' read -r f r; do
        secret_hit "$f" "credential (gitleaks rule $r)"
      done < <(LC_ALL=C sort -u "$tmp/gl.all")
    fi
  fi
  # Machine identifiers, home paths and personal terms, file by file.
  files=()
  while IFS= read -r -d '' p; do files+=(--file "$p"); done < <(list_paths "$root" -type f)
  if [[ ${#files[@]} -gt 0 ]]; then
    rc=0
    ( cd "$root" && bash "$SCRIPT_HELPERS_DIR/scripts/check_sensitive.sh" --no-gitleaks --binary \
        --no-inline-allow "${files[@]}" ) >"$tmp/sens.out" 2>&1 || rc=$?
    if [[ $rc -eq 1 ]]; then
      sed -n -E 's/^\[sensitive\] BLOCK (.*):[0-9]+: .*/\1/p' "$tmp/sens.out" | LC_ALL=C sort -u > "$tmp/sens.hits"
      if [[ -s "$tmp/sens.hits" ]]; then
        while IFS= read -r f; do secret_hit "$f" "sensitive data (run check_sensitive.sh --binary --file on it)"; done < "$tmp/sens.hits"
      else
        secret_hit "" "sensitive data (run check_sensitive.sh --binary on the payload)"
      fi
    elif [[ $rc -ne 0 ]]; then
      guards_fail dist.secrets "check_sensitive.sh could not run (exit $rc): sensitive data NOT checked"
    fi
  fi
  if [[ "$secrets_found" == true ]] && in_ci; then
    # shellcheck source=/dev/null
    source "$SCRIPT_HELPERS_DIR/scripts/security_notice.sh"
    security_notice Gitleaks
  fi
  guards_pass dist.secrets
fi

# ---------------------------------------------------------------- manifest
[[ -n "$manifest" || -z "$zip" ]] || manifest="${zip%.zip}.manifest.txt"
list_paths "$root" -type f | tr '\0' '\n' > "$tmp/manifest"
if [[ -n "$manifest" ]]; then
  case "$(cd "$(dirname "$manifest")" 2>/dev/null && pwd)/" in
    "$root"/*|"${dir:-/nonexistent-dir}"/*) guards_fail dist.manifest "manifest path is inside the payload" "$manifest" ;;
    *) if cat "$tmp/manifest" 2>/dev/null > "$manifest"; then
         echo "Manifest: $(guards_clean "$manifest" 0) ($(wc -l < "$tmp/manifest" | tr -d ' ') files)"
       else
         guards_fail dist.manifest "could not write the manifest" "$manifest"
       fi ;;
  esac
fi
if [[ -n "$zip" && -n "$dir" ]]; then
  list_paths "$dir" -type f | tr '\0' '\n' > "$tmp/dir.manifest"
  # awk, not cmp or diff: both are missing on some minimal images, and a
  # missing tool must not read as "no difference".
  awk 'FILENAME == ARGV[1] { z[$0] = 1; next } { d[$0] = 1 }
       END { for (k in z) if (!(k in d)) print "z\t" k
             for (k in d) if (!(k in z)) print "d\t" k }' \
    "$tmp/manifest" "$tmp/dir.manifest" > "$tmp/manifest.diff" \
    || { echo "ci_wp_verify_dist: awk failed comparing the file lists" >&2; exit 2; }
  while IFS=$'\t' read -r side l; do
    if [[ "$side" == z ]]; then
      fail_at dist.manifest "in the zip, not in --dir" "$l"
    else
      fail_at dist.manifest "in --dir, not in the zip" "$l"
    fi
  done < <(LC_ALL=C sort "$tmp/manifest.diff")
fi
guards_pass dist.manifest

# ----------------------------------------------------------------- summary
status=0
guards_summary || status=$?
if [[ "$hard_stop" == true ]]; then
  echo "FAIL: dist.size hard limit ($max_kb KB) exceeded; levels do not lower it."
  [[ $status -eq 0 ]] && status=1
fi
exit "$status"
