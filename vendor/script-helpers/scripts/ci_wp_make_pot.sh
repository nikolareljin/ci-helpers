#!/usr/bin/env bash
# SCRIPT: ci_wp_make_pot.sh
# DESCRIPTION: Generate a WordPress plugin POT with stable headers, so an unchanged tree gives an unchanged file.
# USAGE: scripts/ci_wp_make_pot.sh --slug <slug> --name <name> --bugs-url <url> [options]
# PARAMETERS:
#   --slug <slug>             Plugin slug and text domain.
#   --name <name>             Product name, used for Project-Id-Version.
#   --bugs-url <url>          http(s) URL for Report-Msgid-Bugs-To.
#   --dir <path>              Plugin source directory (default: the current directory).
#   --pot <path>              POT to write (default: <dir>/languages/<slug>.pot). Must
#                             end in .pot, have no .. parts and resolve inside --dir.
#   --exclude <list>          Comma-separated paths for wp i18n make-pot --exclude,
#                             added to wp-cli's own defaults. Repeatable.
#   --min-strings <N>         Fewest strings the new POT needs before it replaces the
#                             old one (default: 10; 0 turns the check off).
#   --runner <auto|wp|docker> Where wp-cli runs (default: auto: wp on PATH, else docker).
#   --image <image>           wp-cli image for --runner docker (default:
#                             CI_DEFAULT_WP_CLI_IMAGE from lib/ci_defaults.sh).
#   --repo-root <dir>         Repository root: a failure names a file by its path
#                             from there (default: GITHUB_WORKSPACE, else the
#                             current directory, when --dir is inside).
#   --level <error|warn|off>  Level for every rule not set by id.
#   --rule-level <id=level>   Level for one rule. Repeatable.
#   --config <file>           Rule levels file (default: .wp-guards.yml in the current
#                             directory).
#   -h, --help                Show this help message. Read only as the first
#                             argument; anywhere else it is exit 2.
# EXIT_CODES:
#   0  The POT is up to date or was replaced; no error-level rule failed (also -h/--help).
#   1  An error-level rule failed; the POT was not replaced.
#   2  Bad arguments: unknown option, an option without its value or with one
#      that starts with '-', a missing --slug, --name or --bugs-url, a bad slug,
#      name, URL, number or level, a missing --dir, a bad --pot or one outside
#      --dir, or a --dir docker cannot mount. Also a --repo-root that is no
#      directory or does not hold --dir.
#   3  The POT could not be generated: neither wp nor docker is available, or
#      wp i18n make-pot failed or wrote no POT, or the POT could not be
#      written. No level lowers this.
# EXAMPLE:
#   scripts/ci_wp_make_pot.sh --slug my-plugin --name "My Plugin" --bugs-url https://github.com/me/my-plugin/issues
# ----------------------------------------------------
#
# wp i18n make-pot runs with --no-location (no file:line references), then the
# header is rewritten so nothing in it changes between runs:
#   - the "# Copyright" line loses its years and any <e-mail> after the author;
#   - Project-Id-Version is the --name, with no version;
#   - Report-Msgid-Bugs-To is the --bugs-url;
#   - Last-Translator and Language-Team are placeholders with no e-mail shape;
#   - POT-Creation-Date and PO-Revision-Date are removed;
#   - X-Generator is "WP-CLI", with no version.
# The file is written only when its bytes change. In GitHub Actions the step
# outputs changed=true|false and strings=<N> are set.
#
# Rules, each with a level (error, warn, off; default error):
#   pot.min-strings  the new POT has at least --min-strings strings. At error a
#                    short POT does not replace the old one; at warn it does.
#   pot.headers      the header block has no e-mail address and no date.
# A generation failure is not a rule: it always exits 3.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_HELPERS_DIR="${SCRIPT_HELPERS_DIR:-$(cd "$SCRIPT_DIR/.." && pwd)}"

# shellcheck source=/dev/null
source "${SCRIPT_HELPERS_DIR}/helpers.sh"
shlib_import logging help guards safe_rm
# shellcheck source=/dev/null
source "${SCRIPT_HELPERS_DIR}/lib/ci_defaults.sh"

usage() { show_help "${BASH_SOURCE[0]}"; }
die2() { echo "ci_wp_make_pot: $(guards_clean "$*" 0)" >&2; exit 2; }
die3() { echo "ci_wp_make_pot: $(guards_clean "$*" 0): POT NOT generated" >&2; exit 3; }
# Paths as they are printed: a '::' or '##[' in one is no workflow command.
shown() { guards_clean "$1" 0; }

for r in pot.min-strings pot.headers; do guards_rule_register "$r" error || exit 2; done

# Help is read only as the first argument: `--dir --help` is no request
# for help, and must not end a check with exit 0.
case "${1:-}" in -h|--help) usage; exit 0 ;; esac

guards_load_config || exit 2
guards_parse_args "$@" || exit 2
set -- "${GUARDS_REST[@]+"${GUARDS_REST[@]}"}"

slug=""; name=""; bugs_url=""; dir="."; pot=""; runner=auto
image="$CI_DEFAULT_WP_CLI_IMAGE"; min_strings=10
excludes=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --slug) guards_require_value "$@" || exit 2; slug="$2"; shift 2 ;;
    --name) guards_require_value "$@" || exit 2; name="$2"; shift 2 ;;
    --bugs-url) guards_require_value "$@" || exit 2; bugs_url="$2"; shift 2 ;;
    --dir) guards_require_value "$@" || exit 2; dir="$2"; shift 2 ;;
    --pot) guards_require_value "$@" || exit 2; pot="$2"; shift 2 ;;
    --exclude) guards_require_value "$@" || exit 2; excludes+=("$2"); shift 2 ;;
    --min-strings) guards_require_value "$@" || exit 2; min_strings="$2"; shift 2 ;;
    --runner) guards_require_value "$@" || exit 2; runner="$2"; shift 2 ;;
    --image) guards_require_value "$@" || exit 2; image="$2"; shift 2 ;;
    --repo-root) guards_require_value "$@" || exit 2; guards_set_repo_root "$2" || exit 2; shift 2 ;;
    -h|--help) die2 "$1 is read only as the first argument" ;;
    *) usage >&2; die2 "unknown option: $1" ;;
  esac
done

[[ -n "$slug" ]] || die2 "--slug is required"
[[ -n "$name" ]] || die2 "--name is required"
[[ -n "$bugs_url" ]] || die2 "--bugs-url is required"
[[ "$slug" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || die2 "bad --slug: $slug (lower-case letters, digits, - and _)"
# The name and URL are written into PO strings: no quote, backslash or control
# character, which would need escaping or end the string.
case "$name" in *[\"\\]*|*[[:cntrl:]]*) die2 "bad --name: no quotes, backslashes or control characters" ;; esac
[[ "$bugs_url" =~ ^https?://[^[:space:]\"\\]+$ ]] || die2 "bad --bugs-url: $bugs_url (an http or https URL)"
[[ "$min_strings" =~ ^[0-9]+$ ]] || die2 "not a whole number: '$min_strings'"
# Leading zeros dropped, so 010 is ten and not octal.
min_strings="${min_strings#"${min_strings%%[!0]*}"}"; min_strings="${min_strings:-0}"
case "$runner" in auto|wp|docker) ;; *) die2 "bad --runner: $runner (auto, wp or docker)" ;; esac
# Never an option to docker run: --image --privileged must not get through.
[[ "$image" =~ ^[A-Za-z0-9][A-Za-z0-9._/:@-]*$ ]] || die2 "bad --image: $image"
for e in "${excludes[@]+"${excludes[@]}"}"; do
  case "$e" in *[[:cntrl:]]*) die2 "bad --exclude: control character" ;; esac
done
[[ -d "$dir" ]] || die2 "--dir not found: $dir"
dir="$(cd "$dir" && pwd)"
# Annotations attach only to a path from the repository root: --repo-root,
# else the workspace, else the current directory (lib/guards.sh). Checked
# here, so a --repo-root without the plugin is refused before wp runs.
rel="$(guards_file_prefix "$dir" "$PWD")" || exit 2
[[ -n "$pot" ]] || pot="$dir/languages/$slug.pot"
case "$pot" in /*) ;; *) pot="$PWD/$pot" ;; esac
case "$pot" in
  *.pot) ;;
  *) die2 "bad --pot: $pot (must end in .pot)" ;;
esac
case "/$pot/" in */../*|*/./*|*[[:cntrl:]]*) die2 "bad --pot: $pot (no . or .. parts, no control characters)" ;; esac
# The plugin is untrusted: a languages/ symlink or a POT symlink would send
# the write somewhere else.
pot_dir="$(dirname -- "$pot")"
root_phys="$(cd -P -- "$dir" && pwd -P)" || die2 "cannot resolve --dir: $dir"
# pot_inside: the POT is no symlink, and the deepest existing directory on its
# path resolves (symlinks followed, bash 3.2: no realpath -m) inside the
# physical --dir. A symlink anywhere above, such as languages -> ~/.ssh with
# --pot languages/x/y.pot, resolves outside and is refused.
pot_inside() {
  local up="$pot_dir" phys
  [[ ! -L "$pot" && ! -L "$pot_dir" ]] || return 1
  while [[ ! -d "$up" ]]; do up="$(dirname -- "$up")"; done
  phys="$(cd -P -- "$up" && pwd -P)" || return 1
  case "$phys/" in "$root_phys"/*) return 0 ;; esac
  return 1
}
pot_inside || die2 "refusing --pot outside the plugin directory, or through a symlink: $pot"

# Every rule level is checked now, before minutes of extraction.
guards_level pot.min-strings >/dev/null || exit 2
guards_level pot.headers >/dev/null || exit 2

tmp="$(mktemp -d)"
# Guarded: a subshell inherits this trap. See tests/run_bounded_test.sh.
trap 'if [[ ${BASHPID-$$} == "$$" ]]; then safe_rm_rf "$tmp"; fi' EXIT
mkdir "$tmp/out"
# wp-cli reads wp-cli.yml (and runs its require: PHP files) from the current
# directory and its parents, and a global config from WP_CLI_CONFIG_PATH. The
# plugin is untrusted input, so wp runs from an empty directory with an empty
# config: a wp-cli.yml in the plugin or the caller's checkout is never read.
: > "$tmp/wp-cli.yml"

# ------------------------------------------------------------------ runner
if [[ "$runner" == auto ]]; then
  if command -v wp >/dev/null 2>&1; then runner=wp
  elif command -v docker >/dev/null 2>&1; then runner=docker
  else die3 "neither wp nor docker is installed (install wp-cli, or docker for the $image image)"
  fi
fi

exclude_arg=()
if [[ ${#excludes[@]} -gt 0 ]]; then
  joined=""
  for e in "${excludes[@]}"; do joined="${joined:+$joined,}$e"; done
  exclude_arg=("--exclude=$joined")
fi
make_pot_args=(i18n make-pot --slug="$slug" --domain="$slug" --package-name="$name"
  "--headers={\"Report-Msgid-Bugs-To\":\"$bugs_url\"}" --no-location
  "${exclude_arg[@]+"${exclude_arg[@]}"}")

rc=0
if [[ "$runner" == wp ]]; then
  command -v wp >/dev/null 2>&1 || die3 "wp is not installed (--runner wp)"
  root_arg=()
  [[ "$(id -u)" != 0 ]] || root_arg=(--allow-root)
  echo "Running wp i18n make-pot on $(shown "$dir")"
  ( cd "$tmp/out" && WP_CLI_CONFIG_PATH="$tmp/wp-cli.yml" \
      wp "${make_pot_args[@]}" "${root_arg[@]+"${root_arg[@]}"}" "$dir" "$tmp/out/new.pot" ) \
    >"$tmp/make-pot.log" 2>&1 || rc=$?
else
  command -v docker >/dev/null 2>&1 || die3 "docker is not installed (--runner docker)"
  # --mount, not -v: a ':' in the path splits a -v spec. Its fields are CSV,
  # so a path with a comma is quoted; one with a double quote is refused.
  case "$dir$tmp" in *\"*|*[[:cntrl:]]*) die2 "docker cannot mount a path with a double quote or control character: $dir" ;; esac
  echo "Running wp i18n make-pot on $(shown "$dir") in $image"
  # The host user, so the POT is not owned by root; the source read-only.
  # The work dir is the empty /out, not the plugin (see above). The network
  # stays on: make-pot fetches block-i18n.json from develop.svn.wordpress.org
  # for every block.json and fails without it.
  docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp \
    -e WP_CLI_CONFIG_PATH=/tmp/wp-cli.yml \
    --mount "type=bind,\"source=$dir\",target=/src,readonly" \
    --mount "type=bind,\"source=$tmp/out\",target=/out" \
    -w /out "$image" wp "${make_pot_args[@]}" /src /out/new.pot \
    >"$tmp/make-pot.log" 2>&1 || rc=$?
fi
# wp-cli's own output (audit warnings, errors) on every run. The plugin
# controls file names and strings in it, so no line may be a GitHub workflow
# command: see guards_log_untrusted in lib/guards.sh.
guards_log_untrusted make-pot "$tmp/make-pot.log"
[[ $rc -eq 0 ]] || die3 "wp i18n make-pot failed (exit $rc)"
[[ -s "$tmp/out/new.pot" ]] || die3 "wp i18n make-pot wrote no POT"

# --------------------------------------------------------------- normalize
# Only the header (up to the first blank line) is rewritten. Values come in
# through the environment: awk -v would expand backslash escapes.
POT_NAME="$name" POT_BUGS="$bugs_url" awk '
  BEGIN { hdr = 1; name = ENVIRON["POT_NAME"]; bugs = ENVIRON["POT_BUGS"] }
  { sub(/\r$/, "") }
  hdr && $0 == "" { hdr = 0 }
  !hdr { print; next }
  /^#.*[Cc]opyright/ {
    gsub(/ *(19|20)[0-9][0-9]( *[-,] *(19|20)[0-9][0-9])*,?/, "")
    gsub(/ *<[^>]*@[^>]*>/, "")
    gsub(/  +/, " "); sub(/ +$/, ""); print; next }
  /^"Project-Id-Version:/   { print "\"Project-Id-Version: " name "\\n\""; next }
  /^"Report-Msgid-Bugs-To:/ { print "\"Report-Msgid-Bugs-To: " bugs "\\n\""; seen_bugs = 1; next }
  /^"Last-Translator:/      { print "\"Last-Translator: FULL NAME\\n\""; next }
  /^"Language-Team:/        { print "\"Language-Team: LANGUAGE\\n\""; next }
  /^"(POT-Creation-Date|PO-Revision-Date):/ { next }
  /^"X-Generator:/          { print "\"X-Generator: WP-CLI\\n\""; next }
  { print }
' "$tmp/out/new.pot" > "$tmp/new.pot" || die3 "could not rewrite the POT header"
grep '^msgid ""$' "$tmp/new.pot" >/dev/null 2>&1 || die3 "wp i18n make-pot wrote no POT header"

# The path a failure names: the POT's path from the repository root, or in
# the plugin when the plugin is outside it. A --pot given through another
# name of --dir (a symlink) is named from the current directory, as typed.
case "$pot" in
  "$dir"/*) pot_rel="$(guards_repo_file "$rel" "${pot#"$dir"/}")" ;;
  *) pot_rel="${pot#"$PWD"/}" ;;
esac

# -------------------------------------------------------------- min-strings
# Every msgid except the header's empty one (msgid_plural is not a string).
count="$(awk '/^msgid "/ { n++ } END { print (n > 0 ? n - 1 : 0) }' "$tmp/new.pot")"
withhold=false
if [[ $min_strings -gt 0 ]]; then
  if [[ $count -lt $min_strings ]]; then
    guards_fail pot.min-strings "the new POT has $count strings, fewer than --min-strings $min_strings: a broken extraction would empty the committed POT" "$pot_rel"
    [[ "$(guards_level pot.min-strings)" != error ]] || withhold=true
  fi
  guards_pass pot.min-strings
fi

# ------------------------------------------------------------------ headers
# The header block only: a translatable string may well hold an address.
awk '$0 == "" { exit } { print }' "$tmp/new.pot" > "$tmp/header"
hdr_bad=""
if awk '/[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*\.[A-Za-z][A-Za-z]+/ { f = 1 } END { exit !f }' "$tmp/header"; then
  hdr_bad="an e-mail address"
fi
if awk '/(19|20)[0-9][0-9]-[01][0-9]-[0-3][0-9]/ || /^#.*[Cc]opyright.*(19|20)[0-9][0-9]/ { f = 1 } END { exit !f }' "$tmp/header"; then
  hdr_bad="${hdr_bad:+$hdr_bad and }a date"
fi
if [[ -n "$hdr_bad" ]]; then
  guards_fail pot.headers "the POT header still holds $hdr_bad after normalizing (check --name, --bugs-url and the plugin header)" "$pot_rel"
  [[ "$(guards_level pot.headers)" != error ]] || withhold=true
fi
guards_pass pot.headers

# -------------------------------------------------------------------- write
same=false
# CR is dropped before comparing: a POT checked out with CRLF (autocrlf on
# Windows) holds the same strings and must not be rewritten on every run.
if [[ -f "$pot" ]]; then
  tr -d '\r' < "$pot" > "$tmp/old.pot" || die3 "could not read $pot"
  if [[ "$(wc -c < "$tmp/old.pot")" == "$(wc -c < "$tmp/new.pot")" ]] \
     && [[ "$(< "$tmp/old.pot")" == "$(< "$tmp/new.pot")" ]]; then
    same=true
  fi
fi
changed=false
if [[ "$same" == true ]]; then
  echo "POT unchanged: $(shown "$pot") ($count strings)"
elif [[ "$withhold" == true ]]; then
  echo "POT NOT replaced: $(shown "$pot") (an error-level rule failed)"
else
  mkdir -p -- "$pot_dir" || { echo "ci_wp_make_pot: could not create the directory of $(shown "$pot")" >&2; exit 3; }
  # Checked again now that mkdir has made the missing directories. Written in
  # place: the checked-out tree does not change during the run, and git holds
  # the previous copy.
  pot_inside || die2 "refusing --pot outside the plugin directory, or through a symlink: $pot"
  cat "$tmp/new.pot" > "$pot" || { echo "ci_wp_make_pot: could not write $(shown "$pot")" >&2; exit 3; }
  changed=true
  echo "POT updated: $(shown "$pot") ($count strings)"
fi
if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  printf 'changed=%s\nstrings=%s\n' "$changed" "$count" >> "$GITHUB_OUTPUT"
fi

guards_summary
