#!/usr/bin/env bash
# SCRIPT: ci_wp_block_asset_deps.sh
# DESCRIPTION: Check, in a running WordPress, that every script and style handle of a plugin's blocks is registered, with every dependency.
# USAGE: scripts/ci_wp_block_asset_deps.sh --plugin <slug> [--path <dir>] [--wp <command> | --container <name>] [options]
# PARAMETERS:
#   --plugin <slug>           Plugin to check: its directory name in
#                             wp-content/plugins. It must be active.
#   --path <dir>              WordPress root, absolute (default: the current
#                             directory; /var/www/html with --container).
#   --wp <command>            wp-cli command (default: wp). Any command that takes
#                             wp-cli arguments and PHP on stdin, such as a wrapper
#                             around docker compose run. With --container: the
#                             command inside the container.
#   --container <name>        Run wp with docker exec in this running container.
#   --container-user <user>   User for docker exec (name or uid, optional :group).
#   --url <url>               Site to load, for multisite (wp --url).
#   --allow-no-blocks         Pass when the plugin registers no block type.
#   --level <error|warn|off>  Level for every rule not set by id.
#   --rule-level <id=level>   Level for one rule; off skips it. Repeatable.
#   --config <file>           Rule levels file (default: .wp-guards.yml in the current
#                             directory).
#   -h, --help                Show this help message. Read only as the first
#                             argument; anywhere else it is exit 2.
# EXIT_CODES:
#   0  No error-level rule failed (also -h/--help, and when the rule is off).
#   1  An error-level rule failed.
#   2  Bad input: unknown option, an option without its value or with one that
#      starts with '-', a missing or bad --plugin, a bad --path, --wp,
#      --container, --container-user, --url or level, or --container-user without
#      --container.
#   3  The check could not run: wp or docker is missing, wp failed, the plugin
#      is not active, WordPress could not be loaded without it, or the output
#      was not the expected report, or held a bad block name or version. No
#      level lowers this.
# EXAMPLE:
#   scripts/ci_wp_block_asset_deps.sh --plugin my-plugin --container my-wpcli
# ----------------------------------------------------
#
# Rule, with a level (error, warn, off; default error):
#   block.asset-deps  for every block type of the plugin, every editorScript,
#                     script, viewScript, editorStyle, style and viewStyle
#                     handle is registered, and so is every dependency of it,
#                     followed through other handles. A plugin with no block
#                     type fails too, unless --allow-no-blocks.
#
# WordPress drops a script whose dependency is not registered, without a
# message: the block is then missing in the editor. A build with a current
# @wordpress/scripts depends on react-jsx-runtime, which core registers from
# WordPress 6.6, so this is run on every WordPress version the plugin supports.
#
# wp eval-file runs scripts/wp_block_asset_deps.php twice: with
# --skip-plugins=<slug>, then with the plugin loaded. A block type present
# only in the second run is the plugin's; core's and other plugins' blocks are
# not checked. The script reads the registries as they are after init in a
# wp-cli request, where is_admin() is false, and changes nothing: a handle
# registered later, or only in the admin, is reported. Script modules
# (viewScriptModule) are in another registry and are not checked.
#
# The WordPress install is the caller's: this script starts no container and
# installs nothing. The plugin runs inside that WordPress, so its output is
# untrusted. wp runs from an empty directory with an empty WP_CLI_CONFIG_PATH
# (docker exec: -w / and /dev/null), so no wp-cli.yml of a checkout is read.
# wp's output is printed with a prefix, CR as LF, between ::stop-commands::
# and a random token in GitHub Actions. Report values are matched as text,
# never evaluated or used in arithmetic, and printed as ASCII without control
# characters, '::' or '##['. A block name or version of another shape than
# WordPress gives them is exit 3 and is not printed.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_HELPERS_DIR="${SCRIPT_HELPERS_DIR:-$(cd "$SCRIPT_DIR/.." && pwd)}"

# shellcheck source=/dev/null
source "${SCRIPT_HELPERS_DIR}/helpers.sh"
shlib_import logging help guards safe_rm

usage() { show_help "${BASH_SOURCE[0]}"; }
die2() { echo "ci_wp_block_asset_deps: $(guards_clean "$*" 0)" >&2; exit 2; }
die3() { echo "ci_wp_block_asset_deps: $(guards_clean "$*" 0): block assets NOT checked" >&2; exit 3; }

RULE=block.asset-deps
guards_rule_register "$RULE" error || exit 2

# Help is read only as the first argument: `--plugin --help` is no request
# for help, and must not end a check with exit 0.
case "${1:-}" in -h|--help) usage; exit 0 ;; esac

guards_load_config || exit 2
guards_parse_args "$@" || exit 2
set -- "${GUARDS_REST[@]+"${GUARDS_REST[@]}"}"

plugin=""; path=""; wp=wp; container=""; container_user=""; url=""
allow_no_blocks=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --plugin) guards_require_value "$@" || exit 2; plugin="$2"; shift 2 ;;
    --path) guards_require_value "$@" || exit 2; path="$2"; shift 2 ;;
    --wp) guards_require_value "$@" || exit 2; wp="$2"; shift 2 ;;
    --container) guards_require_value "$@" || exit 2; container="$2"; shift 2 ;;
    --container-user) guards_require_value "$@" || exit 2; container_user="$2"; shift 2 ;;
    --url) guards_require_value "$@" || exit 2; url="$2"; shift 2 ;;
    --allow-no-blocks) allow_no_blocks=true; shift ;;
    -h|--help) die2 "$1 is read only as the first argument" ;;
    *) usage >&2; die2 "unknown option: $1" ;;
  esac
done

# clean <text> [max]: the text as it may be printed (guards_clean in
# lib/guards.sh): control and non-ASCII bytes become '?', '::' becomes ':?'
# and '##[' becomes '##?', at most <max> characters (default 80). Every value
# read from wp goes through here, so none can be or start a workflow command
# ('::name::' or '##[name]').
clean() { guards_clean "$1" "${2:-80}"; }

for v in "$plugin" "$path" "$wp" "$container" "$container_user" "$url"; do
  case "$v" in *[[:cntrl:]]*) die2 "control character in an argument: $(clean "$v")" ;; esac
done
[[ -n "$plugin" ]] || die2 "--plugin is required"
# Every value below reaches wp or docker as, or inside, one argument. None may
# start with '-': --container --privileged must not get through.
[[ "$plugin" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die2 "bad --plugin: $plugin (letters, digits, . _ and -)"
[[ -n "$wp" && "$wp" != -* ]] || die2 "bad --wp: $wp"
if [[ -n "$container" ]]; then
  [[ "$container" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || die2 "bad --container: $container (a container name or id)"
  [[ -n "$path" ]] || path=/var/www/html
fi
if [[ -n "$container_user" ]]; then
  [[ -n "$container" ]] || die2 "--container-user needs --container"
  [[ "$container_user" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*(:[A-Za-z0-9_][A-Za-z0-9_.-]*)?$ ]] \
    || die2 "bad --container-user: $container_user (user or uid, optional :group)"
fi
[[ -n "$path" ]] || path="$PWD"
case "$path" in /*) ;; *) die2 "bad --path: $path (an absolute path)" ;; esac
if [[ -n "$url" ]]; then
  [[ "$url" =~ ^[A-Za-z0-9][A-Za-z0-9._:/~%-]*$ ]] || die2 "bad --url: $url (a host or URL, with an optional path)"
fi

level="$(guards_level "$RULE")" || exit 2
if [[ "$level" == off ]]; then
  echo "$RULE is off: block assets not checked"
  guards_summary
  exit 0
fi

PHP_FILE="$SCRIPT_DIR/wp_block_asset_deps.php"
[[ -f "$PHP_FILE" ]] || die3 "$PHP_FILE is missing"

tmp="$(mktemp -d)"
# Guarded: a subshell inherits this trap. See tests/run_bounded_test.sh.
trap 'if [[ ${BASHPID-$$} == "$$" ]]; then safe_rm_rf "$tmp"; fi' EXIT
# wp-cli reads wp-cli.yml (and runs its require: PHP files) from the current
# directory and its parents, and a global config from WP_CLI_CONFIG_PATH. wp
# runs from an empty directory with an empty config, so the wp-cli.yml of the
# caller's checkout is never read.
mkdir "$tmp/empty"
: > "$tmp/wp-cli.yml"

wp_args=("--path=$path")
[[ -z "$url" ]] || wp_args+=("--url=$url")
exec_args=()
if [[ -n "$container" ]]; then
  command -v docker >/dev/null 2>&1 || die3 "docker is not installed (--container)"
  exec_args=(exec -i -w / -e WP_CLI_CONFIG_PATH=/dev/null)
  [[ -z "$container_user" ]] || exec_args+=(--user "$container_user")
  exec_args+=("$container")
  # wp-cli refuses to run as root without --allow-root.
  uid="$(docker "${exec_args[@]}" id -u 2>/dev/null < /dev/null)" || die3 "docker exec failed in container $container (is it running?)"
  [[ "$uid" != 0 ]] || wp_args+=(--allow-root)
else
  wp_cmd="$(command -v -- "$wp" 2>/dev/null)" || die3 "$wp is not installed (pass --wp or --container)"
  # wp runs from another directory: a relative command is made absolute.
  case "$wp_cmd" in /*) ;; */*) wp_cmd="$PWD/$wp_cmd" ;; esac
  [[ "$(id -u)" != 0 ]] || wp_args+=(--allow-root)
fi

# show_log <err|out|all>: the last wp run's stderr, stdout or both, on stderr.
# The plugin controls text in it, so no line may be a GitHub workflow
# command: see guards_log_untrusted in lib/guards.sh.
show_log() {
  case "$1" in
    all) guards_log_untrusted wp "$tmp/run.out" "$tmp/run.err" ;;
    out) guards_log_untrusted wp "$tmp/run.out" ;;
    *) guards_log_untrusted wp "$tmp/run.err" ;;
  esac
}

# run_report [wp global option]: one wp eval-file run; the report lands in
# $tmp/run.out. wp's stderr is always shown, its stdout when wp failed.
run_report() {
  local rc=0
  if [[ -n "$container" ]]; then
    docker "${exec_args[@]}" "$wp" "${wp_args[@]}" "$@" eval-file - "$plugin" \
      < "$PHP_FILE" > "$tmp/run.out" 2> "$tmp/run.err" || rc=$?
  else
    ( cd "$tmp/empty" && WP_CLI_CONFIG_PATH="$tmp/wp-cli.yml" \
        "$wp_cmd" "${wp_args[@]}" "$@" eval-file - "$plugin" < "$PHP_FILE" ) \
      > "$tmp/run.out" 2> "$tmp/run.err" || rc=$?
  fi
  if [[ $rc -ne 0 ]]; then
    show_log all
    die3 "wp eval-file failed (exit $rc)"
  fi
  show_log err
}

# The report is one JSON document with one element per line (see
# wp_block_asset_deps.php). A line is used only when all of it matches; no
# string in it holds a quote or a backslash.
RE_HEAD='^[{]"tool":"wp_block_asset_deps","wp_version":"([^"\\]*)","plugin":"([^"\\]*)","active":(true|false),"loaded":(true|false),$'
RE_BLOCK='^[{]"block":"([^"\\]*)","script_modules":([0-9]+)[}],?$'
RE_FINDING='^[{]"problem":"(handle|dependency)","block":"([^"\\]*)","field":"([^"\\]*)","handle":"([^"\\]*)","missing":"([^"\\]*)","via":"([^"\\]*)"[}],?$'
RE_FOOT='^"block_count":([0-9]+),"finding_count":([0-9]+)[}]$'
# What WordPress accepts as a block name, and the characters of a version.
RE_NAME='^[a-z0-9-]+/[a-z0-9-]+$'
RE_VERSION='^[0-9A-Za-z.-]+$'

# parse_report <label>: reads $tmp/run.out and sets R_VERSION, R_ACTIVE, R_LOADED, R_BLOCKS and
# R_MODULE_BLOCKS (block names, one per line; the second: blocks with a
# script module) and the F_* arrays, one entry per finding. Exits 3 unless the
# report has one header, one footer, and the element counts the footer states
# (compared as text), and unless the version and every block name have the
# shape WordPress gives them: such a value is not printed.
parse_report() {
  local line heads=0 foots=0 nblocks=0 want_blocks="" want_findings="" bad_names=0 name mods
  R_VERSION=""; R_ACTIVE=""; R_LOADED=""; R_BLOCKS=""; R_MODULE_BLOCKS=""
  F_PROBLEM=(); F_BLOCK=(); F_FIELD=(); F_HANDLE=(); F_MISSING=(); F_VIA=()
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    if [[ "$line" =~ $RE_HEAD ]]; then
      heads=$((heads + 1))
      R_VERSION="${BASH_REMATCH[1]}"; R_ACTIVE="${BASH_REMATCH[3]}"; R_LOADED="${BASH_REMATCH[4]}"
    elif [[ "$line" =~ $RE_BLOCK ]]; then
      nblocks=$((nblocks + 1))
      name="${BASH_REMATCH[1]}"; mods="${BASH_REMATCH[2]}"
      [[ "$name" =~ $RE_NAME ]] || bad_names=$((bad_names + 1))
      R_BLOCKS="${R_BLOCKS}${name}"$'\n'
      [[ "$mods" == 0 ]] || R_MODULE_BLOCKS="${R_MODULE_BLOCKS}${name}"$'\n'
    elif [[ "$line" =~ $RE_FINDING ]]; then
      F_PROBLEM+=("${BASH_REMATCH[1]}"); F_BLOCK+=("${BASH_REMATCH[2]}"); F_FIELD+=("${BASH_REMATCH[3]}")
      F_HANDLE+=("${BASH_REMATCH[4]}"); F_MISSING+=("${BASH_REMATCH[5]}"); F_VIA+=("${BASH_REMATCH[6]}")
    elif [[ "$line" =~ $RE_FOOT ]]; then
      foots=$((foots + 1))
      want_blocks="${BASH_REMATCH[1]}"; want_findings="${BASH_REMATCH[2]}"
    fi
  done < "$tmp/run.out"
  if [[ $heads -ne 1 || $foots -ne 1 || "$want_blocks" != "$nblocks" || "$want_findings" != "${#F_PROBLEM[@]}" ]]; then
    show_log out
    die3 "wp eval-file did not print one complete report ($1)"
  fi
  [[ $bad_names -eq 0 ]] \
    || die3 "the report names $bad_names block type(s) with a name WordPress does not accept ($1)"
  [[ "$R_VERSION" =~ $RE_VERSION ]] \
    || die3 "the report holds no valid WordPress version ($1)"
}

echo "Checking block assets of plugin $plugin${container:+ in container $container} (WordPress at $(guards_clean "$path" 0))"

# ------------------------------------------------------------- without it
run_report "--skip-plugins=$plugin"
parse_report "run without the plugin"
[[ "$R_LOADED" == false ]] \
  || die3 "WordPress still loads $plugin with --skip-plugins=$plugin"
base_blocks=$'\n'"$R_BLOCKS"

# ---------------------------------------------------------------- with it
run_report
parse_report "run with the plugin"
version="$(clean "$R_VERSION")"
[[ "$R_ACTIVE" == true ]] \
  || die3 "plugin $plugin is not active in this WordPress (wp plugin activate $plugin)"
[[ "$R_LOADED" == true ]] \
  || die3 "plugin $plugin is active, and WordPress did not load it"

# The plugin's block types: in this run, not in the one without the plugin.
own=$'\n'; own_count=0; own_names=""; module_names=""
while IFS= read -r b; do
  [[ -n "$b" ]] || continue
  case "$base_blocks" in *$'\n'"$b"$'\n'*) continue ;; esac
  own="${own}${b}"$'\n'; own_count=$((own_count + 1)); own_names="${own_names:+$own_names, }$(clean "$b")"
  case $'\n'"$R_MODULE_BLOCKS" in *$'\n'"$b"$'\n'*) module_names="${module_names:+$module_names, }$(clean "$b")" ;; esac
done <<< "$R_BLOCKS"
echo "WordPress $version: $own_count block type(s) registered by $plugin${own_names:+: $own_names}"
if [[ -n "$module_names" ]]; then
  echo "Not checked: the script modules (viewScriptModule) of $module_names"
fi

if [[ $own_count -eq 0 && "$allow_no_blocks" != true ]]; then
  guards_fail "$RULE" "plugin $plugin registers no block type on WordPress $version (pass --allow-no-blocks when that is expected)"
fi

for ((i = 0; i < ${#F_PROBLEM[@]}; i++)); do
  case "$own" in *$'\n'"${F_BLOCK[$i]}"$'\n'*) ;; *) continue ;; esac
  b="$(clean "${F_BLOCK[$i]}")"; f="$(clean "${F_FIELD[$i]}")"
  h="$(clean "${F_HANDLE[$i]}")"; m="$(clean "${F_MISSING[$i]}")"; via="$(clean "${F_VIA[$i]}" 240)"
  if [[ "${F_PROBLEM[$i]}" == handle ]]; then
    guards_fail "$RULE" "block $b: $f handle '$h' is not registered on WordPress $version"
    continue
  fi
  msg="block $b: $f handle '$h' depends on '$m', which is not registered on WordPress $version"
  [[ "$via" == "$h" || -z "$via" ]] || msg="$msg (through $via)"
  if [[ "$m" == react-jsx-runtime ]]; then
    msg="$msg; core registers it from WordPress 6.6: register a fallback handle, or raise Requires at least"
  fi
  guards_fail "$RULE" "$msg"
done
guards_pass "$RULE"

guards_summary
