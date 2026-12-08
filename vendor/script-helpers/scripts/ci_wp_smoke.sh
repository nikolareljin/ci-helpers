#!/usr/bin/env bash
# SCRIPT: ci_wp_smoke.sh
# DESCRIPTION: Smoke-test a WordPress plugin in a throwaway compose stack: activation, pages without PHP errors, REST, uninstall and multisite.
# USAGE: scripts/ci_wp_smoke.sh [--dir <path>] [--slug <slug>] [--wp-image <image>] [options]
# PARAMETERS:
#   --dir <path>              Plugin directory (default: the current directory).
#                             Mounted read-only as wp-content/plugins/<slug>.
#   --slug <slug>             Plugin slug (default: the directory name).
#   --wp-image <image>        WordPress image, an apache variant of the official
#                             image (default: CI_DEFAULT_WP_IMAGE from
#                             lib/ci_defaults.sh).
#   --db-image <image>        MariaDB or MySQL image (default: CI_DEFAULT_WP_DB_IMAGE).
#   --cli-image <image>       wp-cli image (default: CI_DEFAULT_WP_CLI_IMAGE).
#   --rest-namespace <ns>     REST namespace that must answer 200, e.g.
#                             my-plugin/v1. Repeatable.
#   --option-prefix <prefix>  After uninstall no option or transient may start
#                             with this prefix. Repeatable.
#   --assert <file>           The plugin's own assertion script, run on the host
#                             against the same stack while the plugin is active.
#   --wait-seconds <N>        Longest wait for the stack to install WordPress
#                             (default: 180).
#   --level <error|warn|off>  Level for every rule not set by id.
#   --rule-level <id=level>   Level for one rule; off skips it. Repeatable.
#   --config <file>           Rule levels file (default: .wp-guards.yml in the current
#                             directory).
#   -h, --help                Show this help message. Read only as the first
#                             argument; anywhere else it is exit 2.
# EXIT_CODES:
#   0  No error-level rule failed (also -h/--help).
#   1  An error-level rule failed.
#   2  Bad input: unknown option, an option without its value or with one that
#      starts with '-', a bad level, slug, image, namespace, prefix or number, a
#      missing --dir or --assert file, or a --dir docker cannot mount.
#   3  The stack could not run: docker or docker compose is missing, the stack
#      did not start, WordPress did not install, or WordPress without the
#      plugin did not answer. No level lowers this.
# EXAMPLE:
#   scripts/ci_wp_smoke.sh --dir . --rest-namespace my-plugin/v1 --option-prefix my_plugin_
# ----------------------------------------------------
#
# Rules, each with a level (error, warn, off). Default error, except
# smoke.php-deprecated (warn):
#   smoke.activate        wp plugin activate works and the plugin is active.
#   smoke.pages           the front page, wp-admin/ and every admin page the
#                         plugin registers answer HTTP 200.
#   smoke.php-notices     debug.log has no PHP fatal error, warning or notice,
#                         and no database error, from activation to uninstall.
#   smoke.php-deprecated  the same for PHP deprecation messages.
#   smoke.rest            every --rest-namespace answers 200 at /wp-json/<ns>.
#   smoke.assert          the --assert script exits 0.
#   smoke.uninstall       wp plugin uninstall works, and no option or transient
#                         with an --option-prefix is left.
#   smoke.multisite       after wp core multisite-convert: network activation
#                         works, the front page, wp-admin/, wp-admin/network/
#                         and the plugin's admin pages answer 200, and
#                         debug.log has no PHP error.
# Every rule runs, also after another failed; the summary lists them all. A
# rule that is off is skipped: with smoke.multisite=off there is no multisite
# part, with smoke.uninstall=off the plugin is only deactivated.
#
# A debug.log line counts when it is not there without the plugin: the same
# pages are loaded once before activation (and once more after the multisite
# conversion), and a line seen then, time stamp aside, is core's and is not
# reported. Neither is core's "Something may be wrong with WordPress.org"
# warning, which only says api.wordpress.org did not answer.
#
# The stack: db, wordpress and wpcli services from pinned images, in a compose
# project with a unique name. No port is published: pages are loaded with curl
# inside the wordpress container. The only host mount is the plugin directory,
# read-only. Containers and volumes are removed on exit. The containers keep
# their outbound network: WordPress and the plugin may call other hosts.
#
# The plugin is untrusted input (a pull request) and its PHP runs in the
# containers. wp runs from / with an empty WP_CLI_CONFIG_PATH, so no
# wp-cli.yml of the plugin is read. Text from the plugin (wp output,
# debug.log, the output of --assert) is printed with a prefix, CR as LF,
# between ::stop-commands:: and a random token in GitHub Actions; a value in
# a message is ASCII without control characters, '::' or '##['. The --assert
# script runs on the host, as any other script of the checkout would. It gets:
#   WP_SMOKE_WP       wp in the stack: "$WP_SMOKE_WP" option get blogname
#   WP_SMOKE_CURL     curl in the wordpress container
#   WP_SMOKE_URL      the site URL for WP_SMOKE_CURL (http://localhost)
#   WP_SMOKE_COOKIES  cookie file in that container, logged in as the
#                     administrator: "$WP_SMOKE_CURL" -b "$WP_SMOKE_COOKIES" ...
#   WP_SMOKE_SLUG, WP_SMOKE_PROJECT, WP_SMOKE_COMPOSE_FILE
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_HELPERS_DIR="${SCRIPT_HELPERS_DIR:-$(cd "$SCRIPT_DIR/.." && pwd)}"

# shellcheck source=/dev/null
source "${SCRIPT_HELPERS_DIR}/helpers.sh"
shlib_import logging help guards safe_rm
# shellcheck source=/dev/null
source "${SCRIPT_HELPERS_DIR}/lib/ci_defaults.sh"

usage() { show_help "${BASH_SOURCE[0]}"; }
die2() { echo "ci_wp_smoke: $(guards_clean "$*" 0)" >&2; exit 2; }
die3() { echo "ci_wp_smoke: $(guards_clean "$*" 0): smoke test NOT run to the end" >&2; exit 3; }

RULES="smoke.activate smoke.pages smoke.php-notices smoke.php-deprecated smoke.rest smoke.assert smoke.uninstall smoke.multisite"
for r in $RULES; do
  case "$r" in
    smoke.php-deprecated) guards_rule_register "$r" warn || exit 2 ;;
    *) guards_rule_register "$r" error || exit 2 ;;
  esac
done

# Help is read only as the first argument: `--dir --help` is no request
# for help, and must not end a check with exit 0.
case "${1:-}" in -h|--help) usage; exit 0 ;; esac

guards_load_config || exit 2
guards_parse_args "$@" || exit 2
set -- "${GUARDS_REST[@]+"${GUARDS_REST[@]}"}"

dir="."; slug=""; assert=""; wait_seconds=180
wp_image="$CI_DEFAULT_WP_IMAGE"; db_image="$CI_DEFAULT_WP_DB_IMAGE"; cli_image="$CI_DEFAULT_WP_CLI_IMAGE"
namespaces=(); prefixes=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dir) guards_require_value "$@" || exit 2; dir="$2"; shift 2 ;;
    --slug) guards_require_value "$@" || exit 2; slug="$2"; shift 2 ;;
    --wp-image) guards_require_value "$@" || exit 2; wp_image="$2"; shift 2 ;;
    --db-image) guards_require_value "$@" || exit 2; db_image="$2"; shift 2 ;;
    --cli-image) guards_require_value "$@" || exit 2; cli_image="$2"; shift 2 ;;
    --rest-namespace) guards_require_value "$@" || exit 2; namespaces+=("$2"); shift 2 ;;
    --option-prefix) guards_require_value "$@" || exit 2; prefixes+=("$2"); shift 2 ;;
    --assert) guards_require_value "$@" || exit 2; assert="$2"; shift 2 ;;
    --wait-seconds) guards_require_value "$@" || exit 2; wait_seconds="$2"; shift 2 ;;
    -h|--help) die2 "$1 is read only as the first argument" ;;
    *) usage >&2; die2 "unknown option: $1" ;;
  esac
done

# clean <text> [max]: the text as it may be printed (guards_clean in
# lib/guards.sh): no control or non-ASCII byte, no '::', no '##[', at most
# <max> characters (default 80). Every value read from the stack goes through
# here, so none can be or start a workflow command.
clean() { guards_clean "$1" "${2:-80}"; }

for v in "$dir" "$slug" "$wp_image" "$db_image" "$cli_image" "$assert" "$wait_seconds" \
         "${namespaces[@]+"${namespaces[@]}"}" "${prefixes[@]+"${prefixes[@]}"}"; do
  case "$v" in *[[:cntrl:]]*) die2 "control character in an argument: $(clean "$v")" ;; esac
done
[[ -d "$dir" ]] || die2 "--dir not found: $dir"
root="$(cd "$dir" && pwd)" || die2 "cannot enter --dir: $dir"
# The path is written into the compose file as a quoted string.
case "$root" in *\"*|*[[:cntrl:]]*) die2 "docker cannot mount a path with a double quote or control character: $(clean "$root")" ;; esac
[[ -n "$slug" ]] || slug="$(basename -- "$root")"
# Every value below reaches docker, compose, wp or curl as, or inside, one
# argument. None may start with '-': --wp-image --privileged must not get
# through, and none holds a character the compose file would read as YAML.
[[ "$slug" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die2 "bad slug: $(clean "$slug") (letters, digits, . _ and -; pass --slug)"
for v in "$wp_image" "$db_image" "$cli_image"; do
  [[ "$v" =~ ^[A-Za-z0-9][A-Za-z0-9._/:@-]*$ ]] || die2 "bad image: $(clean "$v")"
done
for v in "${namespaces[@]+"${namespaces[@]}"}"; do
  [[ "$v" =~ ^[A-Za-z0-9][A-Za-z0-9_-]*(/[A-Za-z0-9][A-Za-z0-9._-]*)*$ ]] \
    || die2 "bad --rest-namespace: $(clean "$v") (such as my-plugin/v1)"
done
for v in "${prefixes[@]+"${prefixes[@]}"}"; do
  [[ "$v" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]] || die2 "bad --option-prefix: $(clean "$v") (letters, digits, _ . and -)"
done
[[ "$wait_seconds" =~ ^[0-9]+$ ]] || die2 "not a whole number: '$wait_seconds'"
# Leading zeros dropped, so 090 is ninety and not octal.
wait_seconds="${wait_seconds#"${wait_seconds%%[!0]*}"}"; wait_seconds="${wait_seconds:-0}"
[[ ${#wait_seconds} -le 5 ]] || die2 "--wait-seconds is too large: $wait_seconds"
assert_abs=""
if [[ -n "$assert" ]]; then
  case "$assert" in /*) assert_abs="$assert" ;; *) assert_abs="$PWD/$assert" ;; esac
  [[ -f "$assert_abs" ]] || die2 "--assert not found: $assert"
fi

# Every level setting is checked now, before the stack starts.
for r in $RULES; do guards_level "$r" >/dev/null || exit 2; done
# is_off <rule>: 0 when the rule is off.
is_off() { [[ "$(guards_level "$1")" == off ]]; }
# fail <id> <message>: guards_fail; a bad level setting ends the run.
fail() { guards_fail "$@" || exit 2; }

# The caller's compose settings must not reach this stack.
unset COMPOSE_FILE COMPOSE_PROJECT_NAME COMPOSE_PROFILES COMPOSE_ENV_FILES COMPOSE_PATH_SEPARATOR

PHP_FILE="$SCRIPT_DIR/wp_smoke.php"
[[ -f "$PHP_FILE" ]] || die3 "$PHP_FILE is missing"
command -v docker >/dev/null 2>&1 || die3 "docker is not installed"
docker compose version >/dev/null 2>&1 || die3 "docker compose is not available"

# random_hex: 32 hex characters from the kernel. Returns 1 without them: a
# password is never made from the pid.
random_hex() {
  local h
  h="$(od -An -N16 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')"
  [[ ${#h} -eq 32 ]] || return 1
  printf '%s' "$h"
}
db_pw="$(random_hex)" || die3 "no random bytes from /dev/urandom"
admin_pw="$(random_hex)" || die3 "no random bytes from /dev/urandom"
suffix="$(random_hex)" || die3 "no random bytes from /dev/urandom"
# Unique per run: two runs on one host, or two matrix legs, never share
# containers, networks or volumes.
project="wpsmoke-$$-${suffix:0:12}"

tmp="$(mktemp -d)"
stack_started=false
compose_file="$tmp/stack/compose.yml"
dc() { docker compose -p "$project" --project-directory "$tmp/stack" -f "$compose_file" "$@"; }
cleanup() {
  if [[ "$stack_started" == true ]]; then
    dc down -v --remove-orphans --timeout 5 >/dev/null 2>&1 \
      || echo "ci_wp_smoke: docker compose down failed: remove project $project by hand" >&2
  fi
  safe_rm_rf "$tmp"
}
# Guarded: a subshell inherits this trap. See tests/run_bounded_test.sh.
trap 'if [[ ${BASHPID-$$} == "$$" ]]; then cleanup; fi' EXIT
# No trap on TERM or INT: bash runs the EXIT trap at once when a signal ends
# it, so a cancelled job removes the stack without waiting for the wp or curl
# call in progress. A signal trap would run only after that call returns.

mkdir "$tmp/stack" "$tmp/bin"
: > "$tmp/baseline"

# ------------------------------------------------------------ compose file
# Strings are double-quoted YAML. In the path a backslash is escaped, and a
# '$' doubled so compose does not read it as a variable.
mount_src="${root//\\/\\\\}"
mount_src="${mount_src//\$/\$\$}"
{
  printf 'services:\n'
  printf '  db:\n'
  printf '    image: "%s"\n' "$db_image"
  printf '    environment:\n'
  printf '      MYSQL_RANDOM_ROOT_PASSWORD: "1"\n'
  printf '      MYSQL_DATABASE: "wordpress"\n'
  printf '      MYSQL_USER: "wordpress"\n'
  printf '      MYSQL_PASSWORD: "%s"\n' "$db_pw"
  printf '    volumes:\n'
  printf '      - db:/var/lib/mysql\n'
  for svc in wordpress wpcli; do
    printf '  %s:\n' "$svc"
    if [[ "$svc" == wordpress ]]; then
      printf '    image: "%s"\n' "$wp_image"
      printf '    depends_on: [db]\n'
    else
      printf '    image: "%s"\n' "$cli_image"
      printf '    depends_on: [db, wordpress]\n'
      # The uid of www-data in the wordpress image, which owns the files.
      printf '    user: "33:33"\n'
      printf '    command: ["tail", "-f", "/dev/null"]\n'
    fi
    printf '    environment:\n'
    printf '      HOME: "/tmp"\n'
    printf '      WORDPRESS_DB_HOST: "db"\n'
    printf '      WORDPRESS_DB_NAME: "wordpress"\n'
    printf '      WORDPRESS_DB_USER: "wordpress"\n'
    printf '      WORDPRESS_DB_PASSWORD: "%s"\n' "$db_pw"
    printf '      WORDPRESS_DEBUG: "1"\n'
    printf '      WORDPRESS_CONFIG_EXTRA: |\n'
    printf "        define( 'WP_DEBUG_LOG', true );\n"
    printf "        define( 'WP_DEBUG_DISPLAY', false );\n"
    # No wp-cron request behind a page load: core's scheduled tasks would
    # write to debug.log at a moment the baseline cannot predict.
    printf "        define( 'DISABLE_WP_CRON', true );\n"
    printf '    volumes:\n'
    printf '      - wp:/var/www/html\n'
    printf '      - type: bind\n'
    printf '        source: "%s"\n' "$mount_src"
    printf '        target: "/var/www/html/wp-content/plugins/%s"\n' "$slug"
    printf '        read_only: true\n'
    printf '        bind:\n'
    printf '          create_host_path: false\n'
  done
  printf 'volumes:\n  db: {}\n  wp: {}\n'
} > "$compose_file"

# ---------------------------------------------------------------- helpers
WP_ROOT=/var/www/html
BASE_URL=http://localhost
COOKIES=/tmp/wp-smoke-cookies
EXEC_WP=(exec -T -w / -e WP_CLI_CONFIG_PATH=/dev/null wpcli wp "--path=$WP_ROOT")

# show_log <prefix> <file>...: the files, which hold text the plugin controls,
# so that no line is a GitHub workflow command: see guards_log_untrusted in
# lib/guards.sh. On stdout, where the rule annotations go: on two streams an
# annotation could land inside a ::stop-commands:: block and be lost.
show_log() { guards_log_untrusted "$@" 2>&1; }

# show_wp <err|all>: the last wp run's stderr, or its stdout and stderr.
show_wp() {
  if [[ "$1" == all ]]; then
    show_log wp "$tmp/run.out" "$tmp/run.err"
  else
    show_log wp "$tmp/run.err"
  fi
}

# wp_cli <wp arguments>: wp in the wpcli container, from / with an empty
# config. Its output lands in $tmp/run.out and $tmp/run.err.
wp_cli() {
  dc "${EXEC_WP[@]}" "$@" < /dev/null > "$tmp/run.out" 2> "$tmp/run.err"
}
# report <name> [curl arguments]: one report of wp_smoke.php, asked as the
# administrator, in $tmp/run.out. Returns 1 when curl got no answer.
report() {
  local name="$1"; shift
  : > "$tmp/run.err"
  dc exec -T wordpress curl -s --max-time 120 -b "$COOKIES" --get --data "wp_smoke=$name" "$@" \
    "$BASE_URL/wp-admin/index.php" < /dev/null > "$tmp/run.out" 2>/dev/null
}

# read_report <name> <element>: the values of the report in $tmp/run.out, in
# REPORT. Returns 1 unless it has one begin line, one end line and as many
# elements as the end line states (compared as text).
REPORT=()
read_report() {
  local mode="$1" el="$2" line begins=0 ends=0 n=0 want=""
  local re_end="^wp_smoke $1 end ([0-9]+)\$"
  REPORT=()
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    if [[ "$line" == "wp_smoke $mode begin" ]]; then
      begins=$((begins + 1))
    elif [[ "$line" =~ $re_end ]]; then
      ends=$((ends + 1)); want="${BASH_REMATCH[1]}"
    elif [[ "$line" == "$el"$'\t'* ]]; then
      REPORT+=("${line#*$'\t'}"); n=$((n + 1))
    fi
  done < "$tmp/run.out"
  [[ $begins -eq 1 && $ends -eq 1 && "$want" == "$n" ]]
}

# show_answer: the start of the last report answer, when it was no report.
show_answer() {
  head -c 2000 "$tmp/run.out" > "$tmp/answer" 2>/dev/null || true
  show_log answer "$tmp/answer"
}

# http_code <curl arguments>: the HTTP status of one request made inside the
# wordpress container; 000 when curl got no answer. The body is dropped.
http_code() {
  local code
  code="$(dc exec -T wordpress curl -s -o /dev/null -w '%{http_code}' --max-time 120 "$@" < /dev/null 2>/dev/null)" || true
  [[ "$code" =~ ^[0-9][0-9][0-9]$ ]] || code=000
  printf '%s' "$code"
}

# login: a fresh administrator session in the cookie file. Returns 1 unless
# wp-login.php redirects, as it does after a good password.
login() {
  local code
  code="$(http_code -c "$COOKIES" -b 'wordpress_test_cookie=WP%20Cookie%20check' \
    --data-urlencode log=admin --data-urlencode "pwd=$admin_pw" --data testcookie=1 \
    "$BASE_URL/wp-login.php")"
  [[ "$code" == 302 ]]
}

# load <rule> <label> <url> [curl arguments]: one page; anything but 200 fails
# the rule.
load() {
  local rule="$1" label="$2" url="$3" code; shift 3
  code="$(http_code "$@" "$url")"
  if [[ "$code" == 200 ]]; then
    echo "  200 $label"
  else
    fail "$rule" "$label answered HTTP $code, not 200"
  fi
}
# must_load <label> <url> [curl arguments]: a page of WordPress without the
# plugin. Not a rule: when it fails the stack is broken.
must_load() {
  local label="$1" url="$2" code; shift 2
  code="$(http_code "$@" "$url")"
  [[ "$code" == 200 ]] || die3 "$label answered HTTP $code without the plugin"
}

# The admin pages a plugin registers, as paths below wp-admin/. A path of any
# other shape is not handed to curl.
RE_PAGE='^[A-Za-z0-9_-]+\.php(\?[A-Za-z0-9_.~%=&-]*)?$'
base_pages=$'\n'
PAGES=()
# list_pages: the pages registered now, in REPORT. Returns 1 without one
# complete report. Needs a logged-in administrator: call login first.
list_pages() {
  report pages || return 1
  read_report pages page
}
# own_pages <rule>: sets PAGES to the listed pages that were not there before
# activation. A page with a path that cannot be loaded fails the rule.
own_pages() {
  local p
  PAGES=()
  for p in "${REPORT[@]+"${REPORT[@]}"}"; do
    case "$base_pages" in *$'\n'"$p"$'\n'*) continue ;; esac
    if [[ "$p" =~ $RE_PAGE ]]; then
      PAGES+=("$p")
    else
      fail "$1" "admin page with a path that cannot be loaded: '$(clean "$p")'"
    fi
  done
}

# fetch_log: debug.log of the stack as $tmp/debug.log (empty when WordPress
# has not written one).
fetch_log() {
  dc exec -T wordpress sh -c "cat $WP_ROOT/wp-content/debug.log 2>/dev/null || true" \
    < /dev/null > "$tmp/debug.log" 2>/dev/null || die3 "debug.log could not be read"
}
# php_lines <from>: the PHP error lines of $tmp/debug.log after line <from>,
# time stamp removed, each once, as "<N|D><TAB><line>" (D: a deprecation).
# Left out: a line in $tmp/baseline, and core's WordPress.org warning.
php_lines() {
  LC_ALL=C awk -v from="$1" -v basefile="$tmp/baseline" '
    BEGIN { while ((getline l < basefile) > 0) base[l] = 1 }
    NR <= from { next }
    { line = $0; sub(/\r$/, "", line); sub(/^\[[^]]*\] /, "", line) }
    line !~ /^(PHP (Fatal error|Parse error|Recoverable fatal error|Catchable fatal error|Warning|Notice|Strict Standards|Deprecated):|WordPress database error)/ { next }
    line in base { next }
    line ~ /Something may be wrong with WordPress\.org/ && line ~ /\/wp-(includes|admin)\// { next }
    seen[line]++ { next }
    { print (line ~ /^PHP Deprecated:/ ? "D" : "N") "\t" line }
  ' "$tmp/debug.log"
}
# log_mark: sets LOG_FROM to the number of lines debug.log has now.
LOG_FROM=0
log_mark() {
  fetch_log
  LOG_FROM="$(wc -l < "$tmp/debug.log" | tr -d ' ')"
}
# log_baseline: the PHP error lines since LOG_FROM are core's: they came
# while the plugin was not active. Sets LOG_FROM as log_mark does.
log_baseline() {
  fetch_log
  php_lines "$LOG_FROM" | cut -f2- > "$tmp/baseline.new"
  cat "$tmp/baseline.new" >> "$tmp/baseline"
  log_mark
}
# check_log <rule> <where>: fails <rule> for each new PHP error line since
# LOG_FROM and smoke.php-deprecated for each deprecation, with the line; at
# most 20 lines per rule. Then prints that part of debug.log.
check_log() {
  local rule="$1" where="$2" kind line n=0 d=0 shown=false
  fetch_log
  php_lines "$LOG_FROM" > "$tmp/new.lines"
  while IFS=$'\t' read -r kind line; do
    if [[ "$kind" == D ]]; then
      d=$((d + 1))
      [[ $d -gt 20 ]] || fail smoke.php-deprecated "debug.log$where: $(clean "$line" 300)"
      is_off smoke.php-deprecated || shown=true
    else
      n=$((n + 1))
      [[ $n -gt 20 ]] || fail "$rule" "debug.log$where: $(clean "$line" 300)"
      is_off "$rule" || shown=true
    fi
  done < "$tmp/new.lines"
  [[ $n -le 20 ]] || fail "$rule" "debug.log$where: $((n - 20)) more PHP error lines"
  [[ $d -le 20 ]] || fail smoke.php-deprecated "debug.log$where: $((d - 20)) more deprecation lines"
  if [[ "$shown" == true ]]; then
    tail -n "+$((LOG_FROM + 1))" "$tmp/debug.log" | tail -n 200 > "$tmp/debug.part"
    show_log debug.log "$tmp/debug.part"
  fi
  log_mark
}

# ------------------------------------------------------------------ stack
echo "Smoke test of plugin $slug ($root)"
echo "Images: $wp_image, $db_image, $cli_image; compose project $project"
stack_started=true
if ! dc up -d > "$tmp/up.log" 2>&1; then
  show_log compose "$tmp/up.log"
  die3 "docker compose up failed"
fi

# WordPress installs once the database answers and the image has copied its
# files into the volume; until then wp fails and is tried again.
deadline=$((SECONDS + wait_seconds))
until wp_cli core install --url="$BASE_URL" --title=Smoke --admin_user=admin \
        "--admin_password=$admin_pw" --admin_email=admin@example.com --skip-email; do
  if [[ $SECONDS -ge $deadline ]]; then
    show_wp all
    die3 "WordPress did not install within ${wait_seconds}s"
  fi
  sleep 2
done
wp_cli rewrite structure '/%postname%/' || { show_wp all; die3 "pretty permalinks could not be set"; }
until [[ "$(http_code "$BASE_URL/")" == 200 ]]; do
  [[ $SECONDS -lt $deadline ]] || die3 "the front page did not answer 200 within ${wait_seconds}s"
  sleep 2
done
version=""
if wp_cli core version; then version="$(clean "$(head -n 1 "$tmp/run.out")" 40)"; fi
echo "WordPress ${version:-(unknown version)} installed, pretty permalinks on"

# wp_smoke.php answers the report requests from wp-content/mu-plugins. Written
# through docker exec: the plugin directory stays the only host mount.
dc exec -T wordpress sh -c "mkdir -p $WP_ROOT/wp-content/mu-plugins && cat > $WP_ROOT/wp-content/mu-plugins/wp-smoke.php" \
  < "$PHP_FILE" > /dev/null 2>&1 || die3 "wp_smoke.php could not be copied into the stack"

# ----------------------------------------------- without the plugin: baseline
login || die3 "the administrator could not log in"
must_load "the front page" "$BASE_URL/"
must_load "wp-admin/" "$BASE_URL/wp-admin/" -b "$COOKIES"
must_load "the REST index /wp-json/" "$BASE_URL/wp-json/"
if ! list_pages; then
  show_answer
  die3 "the admin pages could not be listed without the plugin"
fi
for p in "${REPORT[@]+"${REPORT[@]}"}"; do base_pages="${base_pages}${p}"$'\n'; done
log_baseline

# ---------------------------------------------------------------- activate
echo "Activating $slug"
if wp_cli plugin activate "$slug"; then
  show_wp err
  wp_cli plugin is-active "$slug" \
    || fail smoke.activate "wp plugin activate $slug reported success, and the plugin is not active"
else
  show_wp all
  fail smoke.activate "wp plugin activate $slug failed"
fi
guards_pass smoke.activate

# ------------------------------------------------------------------- pages
echo "Loading the front page and the admin pages"
PAGES=()
login || fail smoke.pages "the administrator could not log in with the plugin active"
if list_pages; then
  own_pages smoke.pages
else
  show_answer
  fail smoke.pages "the admin pages of $slug could not be listed"
fi
load smoke.pages "the front page" "$BASE_URL/"
load smoke.pages "wp-admin/" "$BASE_URL/wp-admin/" -b "$COOKIES"
for p in "${PAGES[@]+"${PAGES[@]}"}"; do
  load smoke.pages "wp-admin/$p" "$BASE_URL/wp-admin/$p" -b "$COOKIES"
done
echo "Admin pages registered by $slug: ${#PAGES[@]}"
guards_pass smoke.pages

# -------------------------------------------------------------------- rest
if [[ ${#namespaces[@]} -gt 0 ]] && ! is_off smoke.rest; then
  for ns in "${namespaces[@]}"; do
    load smoke.rest "REST namespace /wp-json/$ns" "$BASE_URL/wp-json/$ns"
  done
  guards_pass smoke.rest
fi

# ------------------------------------------------------------------ assert
if [[ -n "$assert_abs" ]] && ! is_off smoke.assert; then
  echo "Running $assert"
  {
    printf '#!/usr/bin/env bash\nexec docker compose -p %q --project-directory %q -f %q' \
      "$project" "$tmp/stack" "$compose_file"
    printf ' exec -T -w / -e WP_CLI_CONFIG_PATH=/dev/null wpcli wp %q "$@"\n' "--path=$WP_ROOT"
  } > "$tmp/bin/wp"
  {
    printf '#!/usr/bin/env bash\nexec docker compose -p %q --project-directory %q -f %q' \
      "$project" "$tmp/stack" "$compose_file"
    printf ' exec -T wordpress curl "$@"\n'
  } > "$tmp/bin/curl"
  chmod +x "$tmp/bin/wp" "$tmp/bin/curl"
  assert_cmd=("$assert_abs")
  [[ -x "$assert_abs" ]] || assert_cmd=(bash "$assert_abs")
  # Printed while it runs (guards_run_untrusted in lib/guards.sh), so a script
  # that hangs shows where. On stdout, as show_log.
  rc=0
  guards_run_untrusted assert env WP_SMOKE_WP="$tmp/bin/wp" WP_SMOKE_CURL="$tmp/bin/curl" \
    WP_SMOKE_URL="$BASE_URL" WP_SMOKE_COOKIES="$COOKIES" WP_SMOKE_SLUG="$slug" \
    WP_SMOKE_PROJECT="$project" WP_SMOKE_COMPOSE_FILE="$compose_file" \
    "${assert_cmd[@]}" < /dev/null 2>&1 || rc=$?
  [[ $rc -eq 0 ]] || fail smoke.assert "$assert exited $rc"
  guards_pass smoke.assert
fi

# --------------------------------------------------------------- uninstall
echo "Deactivating $slug"
deactivated=true
if ! wp_cli plugin deactivate "$slug"; then
  deactivated=false
  show_wp all
  fail smoke.uninstall "wp plugin deactivate $slug failed"
fi
if ! is_off smoke.uninstall; then
  # --skip-delete: the plugin directory is a read-only mount, and the
  # multisite part needs the files.
  if [[ "$deactivated" == true ]]; then
    if wp_cli plugin uninstall "$slug" --skip-delete; then
      show_wp err
    else
      show_wp all
      fail smoke.uninstall "wp plugin uninstall $slug failed"
    fi
  fi
  if [[ ${#prefixes[@]} -gt 0 ]]; then
    joined=""
    for v in "${prefixes[@]}"; do joined="${joined:+$joined,}$v"; done
    if login && report leftovers --data-urlencode "prefixes=$joined" && read_report leftovers leftover; then
      for name in "${REPORT[@]+"${REPORT[@]}"}"; do
        fail smoke.uninstall "left after uninstall: option '$(clean "$name" 120)'"
      done
    else
      show_answer
      fail smoke.uninstall "the options table could not be read after uninstall"
    fi
  fi
  guards_pass smoke.uninstall
fi

# The single-site log, uninstall included.
check_log smoke.php-notices ""
guards_pass smoke.php-notices

# --------------------------------------------------------------- multisite
if ! is_off smoke.multisite; then
  echo "Converting to multisite"
  if ! wp_cli core multisite-convert; then
    show_wp all
    die3 "wp core multisite-convert failed"
  fi
  # wp wrote wp-config.php, and PHP in the wordpress container serves its
  # cached copy for a few seconds more. Until then wp-admin/network/ is an
  # error page, and a login made by the single site is not valid on the
  # network (another cookie name), so both are tried again.
  deadline=$((SECONDS + 60))
  until login && [[ "$(http_code -b "$COOKIES" "$BASE_URL/wp-admin/network/")" == 200 ]]; do
    [[ $SECONDS -lt $deadline ]] || die3 "wp-admin/network/ did not answer 200 without the plugin within 60s"
    sleep 1
  done
  must_load "the front page (multisite)" "$BASE_URL/"
  must_load "wp-admin/ (multisite)" "$BASE_URL/wp-admin/" -b "$COOKIES"
  log_baseline

  echo "Activating $slug on the network"
  if wp_cli plugin activate "$slug" --network; then
    show_wp err
    wp_cli plugin is-active "$slug" --network \
      || fail smoke.multisite "wp plugin activate $slug --network reported success, and the plugin is not network active"
  else
    show_wp all
    fail smoke.multisite "wp plugin activate $slug --network failed"
  fi
  PAGES=()
  login || fail smoke.multisite "the administrator could not log in with the plugin network active"
  if list_pages; then
    own_pages smoke.multisite
  else
    show_answer
    fail smoke.multisite "the admin pages of $slug could not be listed on multisite"
  fi
  load smoke.multisite "the front page (multisite)" "$BASE_URL/"
  load smoke.multisite "wp-admin/ (multisite)" "$BASE_URL/wp-admin/" -b "$COOKIES"
  load smoke.multisite "wp-admin/network/" "$BASE_URL/wp-admin/network/" -b "$COOKIES"
  for p in "${PAGES[@]+"${PAGES[@]}"}"; do
    load smoke.multisite "wp-admin/$p (multisite)" "$BASE_URL/wp-admin/$p" -b "$COOKIES"
  done
  check_log smoke.multisite " (multisite)"
  guards_pass smoke.multisite
fi
guards_pass smoke.php-deprecated

guards_summary
