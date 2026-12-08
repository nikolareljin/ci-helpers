#!/usr/bin/env bash
# SCRIPT: ci_wp_plugin_check.sh
# DESCRIPTION: Run WordPress plugin-check and optional standalone PHP checks from GitHub Actions or similar CI workflows.
# USAGE: scripts/ci_wp_plugin_check.sh [options]
# PARAMETERS:
#   --compose-file <path>                    Path to the caller-repo Docker Compose file (default: test/docker-compose.yml).
#   --plugin-slug <slug>                     WordPress plugin slug (required).
#   --plugin-src <path>                      Path to the plugin source directory (default: .).
#   --plugin-src-env <name>                  Env var name for the plugin source path (default: PLUGIN_SRC).
#   --wpcli-service <name>                   Compose service for WP-CLI (default: wpcli).
#   --db-service <name>                      Compose service for the database (default: db).
#   --wordpress-service <name>               Compose service for WordPress (default: wordpress).
#   --db-name <name>                         Database name (default: wordpress).
#   --db-user <user>                         Database user (default: wordpress).
#   --db-password <password>                 Database password (default: wordpress).
#                                            A password may start with '-'.
#   --host-port <port>                       WordPress host port (default: 8080).
#   --out-dir <path>                         Directory for output artifacts (default: test/tmp).
#   --exclude-directories <list>             Comma-separated directories `wp plugin check` skips.
#   --exclude-files <list>                   Comma-separated files `wp plugin check` skips.
#   --db-wait-seconds <seconds>              Max seconds to wait for DB readiness (default: 30).
#   --multisite <true|false>                 Enable multisite install (default: true).
#   --activate-network <true|false>          Activate plugin network-wide (default: true).
#   --admin-user <user>                      WordPress admin username (default: admin).
#   --admin-password <password>              WordPress admin password (default: admin).
#                                            A password may start with '-'.
#   --admin-email <email>                    WordPress admin email (default: admin@example.com).
#   --site-title <title>                     WordPress site title (default: WP Test Site).
#   --meta-check-script <path>               Optional container-visible WP eval-file script for meta checks.
#   --php-lint-command <command>             Standalone PHP lint command.
#   --phpcs-warning-command <command>        Standalone PHPCS warning command.
#   --phpunit-command <command>              Standalone PHPUnit command.
#   --phpunit-working-directory <path>       Working directory for standalone PHPUnit (default: .).
#   --fail-on-findings <true|false>          Fail on plugin-check errors (default: false).
#   --cleanup <true|false>                   Clean up Docker resources on exit (default: true).
#   -h, --help                               Show this help message. Read only as the first
#                                            argument; anywhere else it is exit 2.
# EXIT_CODES:
#   0  No plugin-check errors, or findings reported only with --fail-on-findings
#      false (also -h/--help).
#   1  The database did not become ready within --db-wait-seconds.
#   2  Bad arguments: unknown option, an option without its value or with one
#      that starts with '-', a bad true/false, port or wait value, missing
#      --plugin-slug, compose file or plugin source not found, a bad
#      --plugin-src-env name, or python3 missing with --fail-on-findings true.
#   4  Plugin-check reported errors, or wp plugin check is unavailable, with
#      --fail-on-findings true.
#   5  The plugin-check or meta-check JSON could not be parsed, or wp plugin
#      check exited non-zero and reported no errors, with --fail-on-findings true.
#   N  A failing --php-lint-command or --phpunit-command, or a failing
#      docker compose or wp setup step, exits with its own code.
# EXAMPLE:
#   scripts/ci_wp_plugin_check.sh --plugin-slug my-plugin --compose-file test/docker-compose.yml
# ENVIRONMENT:
#   PLUGIN_CHECK_INSTALL_ATTEMPTS  Tries to install plugin-check, 1-99 (default: 3).
#   PLUGIN_CHECK_RETRY_DELAY       Seconds before retry n is n x this, 0-999 (default: 5).
# ----------------------------------------------------
#
# The plugin is untrusted input: its code runs in the lint, PHPCS and PHPUnit
# commands and inside the WordPress that wp-cli talks to, and its file names
# end up in the report. Everything those tools and docker compose print goes
# through guards_run_untrusted (lib/guards.sh), live and on stderr, so no line
# of it runs as a GitHub workflow command. That includes the verdict line of
# the report, which is printed as 'plugin-check: ...'. The plugin-check and
# meta-check JSON on stdout of wp is written to --out-dir as it is.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_HELPERS_DIR="${SCRIPT_HELPERS_DIR:-$(cd "$SCRIPT_DIR/.." && pwd)}"

# shellcheck source=/dev/null
source "${SCRIPT_HELPERS_DIR}/helpers.sh"
shlib_import logging help docker guards

usage() { show_help "${BASH_SOURCE[0]}"; }

compose_file="test/docker-compose.yml"
plugin_slug=""
plugin_src="."
plugin_src_env="PLUGIN_SRC"
wpcli_service="wpcli"
db_service="db"
db_name="wordpress"
db_user="wordpress"
db_password="wordpress"
wordpress_service="wordpress"
host_port="8080"
out_dir="test/tmp"
# Empty by default: a caller scanning a packaged plugin wants everything
# checked. A caller scanning a repository checkout passes what is not part of
# the plugin -- a vendor tree, a test harness, the dotfiles git needs.
exclude_directories=""
exclude_files=""
db_wait_seconds="30"
multisite="true"
activate_network="true"
admin_user="admin"
admin_password="admin"
admin_email="admin@example.com"
site_title="WP Test Site"
meta_check_script=""
php_lint_command=""
phpcs_warning_command=""
phpunit_command=""
phpunit_working_directory="."
fail_on_findings="false"
cleanup="true"

# Help is read only as the first argument: `--plugin-slug --help` is no request
# for help, and must not end a check with exit 0.
case "${1:-}" in -h|--help) usage; exit 0 ;; esac

while [[ $# -gt 0 ]]; do
  case "$1" in
    --compose-file) guards_require_value "$@" || exit 2; compose_file="$2"; shift 2 ;;
    --plugin-slug) guards_require_value "$@" || exit 2; plugin_slug="$2"; shift 2 ;;
    --plugin-src) guards_require_value "$@" || exit 2; plugin_src="$2"; shift 2 ;;
    --plugin-src-env) guards_require_value "$@" || exit 2; plugin_src_env="$2"; shift 2 ;;
    --wpcli-service) guards_require_value "$@" || exit 2; wpcli_service="$2"; shift 2 ;;
    --db-service) guards_require_value "$@" || exit 2; db_service="$2"; shift 2 ;;
    --db-name) guards_require_value "$@" || exit 2; db_name="$2"; shift 2 ;;
    --db-user) guards_require_value "$@" || exit 2; db_user="$2"; shift 2 ;;
    --db-password) require_value "$@" || exit 2; db_password="$2"; shift 2 ;;
    --wordpress-service) guards_require_value "$@" || exit 2; wordpress_service="$2"; shift 2 ;;
    --host-port) guards_require_value "$@" || exit 2; host_port="$2"; shift 2 ;;
    --out-dir) guards_require_value "$@" || exit 2; out_dir="$2"; shift 2 ;;
    --exclude-directories) guards_require_value "$@" || exit 2; exclude_directories="$2"; shift 2 ;;
    --exclude-files) guards_require_value "$@" || exit 2; exclude_files="$2"; shift 2 ;;
    --db-wait-seconds) guards_require_value "$@" || exit 2; db_wait_seconds="$2"; shift 2 ;;
    --multisite) guards_require_value "$@" || exit 2; multisite="$2"; shift 2 ;;
    --activate-network) guards_require_value "$@" || exit 2; activate_network="$2"; shift 2 ;;
    --admin-user) guards_require_value "$@" || exit 2; admin_user="$2"; shift 2 ;;
    --admin-password) require_value "$@" || exit 2; admin_password="$2"; shift 2 ;;
    --admin-email) guards_require_value "$@" || exit 2; admin_email="$2"; shift 2 ;;
    --site-title) guards_require_value "$@" || exit 2; site_title="$2"; shift 2 ;;
    --meta-check-script) guards_require_value "$@" || exit 2; meta_check_script="$2"; shift 2 ;;
    --php-lint-command) guards_require_value "$@" || exit 2; php_lint_command="$2"; shift 2 ;;
    --phpcs-warning-command) guards_require_value "$@" || exit 2; phpcs_warning_command="$2"; shift 2 ;;
    --phpunit-command) guards_require_value "$@" || exit 2; phpunit_command="$2"; shift 2 ;;
    --phpunit-working-directory) guards_require_value "$@" || exit 2; phpunit_working_directory="$2"; shift 2 ;;
    --fail-on-findings) guards_require_value "$@" || exit 2; fail_on_findings="$2"; shift 2 ;;
    --cleanup) guards_require_value "$@" || exit 2; cleanup="$2"; shift 2 ;;
    -h|--help) log_error "$1 is read only as the first argument"; exit 2 ;;
    *) log_error "Unknown argument: $1"; usage; exit 2 ;;
  esac
done

validate_bool_option() {
  local option="$1"
  local value="$2"

  if [[ "$value" != "true" && "$value" != "false" ]]; then
    log_error "Invalid value for ${option}: '$value'. Expected true or false."
    exit 2
  fi
}

validate_bool_option "--multisite" "$multisite"
validate_bool_option "--activate-network" "$activate_network"
validate_bool_option "--fail-on-findings" "$fail_on_findings"
validate_bool_option "--cleanup" "$cleanup"

# Numbers below refuse leading zeros: bash arithmetic reads 08 as bad octal,
# so it slipped past a (( )) check here and broke arithmetic later in the run.
if [[ ! "$db_wait_seconds" =~ ^[1-9][0-9]{0,4}$ ]]; then
  log_error "Invalid value for --db-wait-seconds: '$db_wait_seconds'. Expected a positive integer."
  exit 2
fi

if [[ ! "$host_port" =~ ^[1-9][0-9]{0,4}$ ]] || (( host_port > 65535 )); then
  log_error "Invalid value for --host-port: '$host_port'. Expected an integer between 1 and 65535."
  exit 2
fi

plugin_check_install_attempts="${PLUGIN_CHECK_INSTALL_ATTEMPTS:-3}"
plugin_check_retry_delay="${PLUGIN_CHECK_RETRY_DELAY:-5}"
if [[ ! "$plugin_check_install_attempts" =~ ^[1-9][0-9]?$ || ! "$plugin_check_retry_delay" =~ ^(0|[1-9][0-9]{0,2})$ ]]; then
  log_error "PLUGIN_CHECK_INSTALL_ATTEMPTS must be 1-99 and PLUGIN_CHECK_RETRY_DELAY 0-999 (no leading zeros)."
  exit 2
fi

if [[ -z "$plugin_slug" ]]; then
  log_error "--plugin-slug is required"
  exit 2
fi

if [[ ! -f "$compose_file" ]]; then
  log_error "Compose file not found: ${compose_file}. Provide a caller-repo path with --compose-file."
  exit 2
fi

if ! resolved_plugin_src="$(cd "$plugin_src" 2>/dev/null && pwd -P)"; then
  log_error "Unable to resolve plugin source directory: ${plugin_src}"
  exit 2
fi

if [[ ! "$plugin_src_env" =~ ^[A-Z_][A-Z0-9_]*$ ]]; then
  log_error "Invalid --plugin-src-env value '$plugin_src_env'. Expected a valid environment variable name matching ^[A-Z_][A-Z0-9_]*$."
  exit 2
fi

run_in_plugin_src() {
  local command="$1"
  (
    cd "$resolved_plugin_src"
    bash -lc "$command"
  )
}

run_in_plugin_src_dir() {
  local working_directory="$1"
  local command="$2"
  (
    cd "$resolved_plugin_src/$working_directory"
    bash -lc "$command"
  )
}

cleanup_stack() {
  # $1: the status the EXIT trap saw; its [[ ]] guard has reset $? by now.
  local exit_status=$?
  [[ $# -eq 0 ]] || exit_status=$1

  if [[ "$cleanup" == "true" ]]; then
    set +e
    guards_run_untrusted compose docker_compose -f "$compose_file" down -v --remove-orphans
  fi

  return "$exit_status"
}
# Guarded: a subshell inherits an EXIT trap, and bash runs it there when the
# subshell is signalled -- so this could tear down the caller's stack, or
# delete a directory, while the run is still using it. ${BASHPID-$$} rather
# than $BASHPID alone: bash 3.2, which macOS ships, does not define BASHPID,
# and $$ is the top-level shell's pid in every subshell, so the comparison
# degrades to always-true there rather than to always-false.
# shellcheck disable=SC2154  # _cleanup_rc is assigned inside the trap string
trap '_cleanup_rc=$?; if [[ ${BASHPID-$$} == "$$" ]]; then cleanup_stack "$_cleanup_rc"; fi' EXIT

if [[ -n "$php_lint_command" || -n "$phpcs_warning_command" || -n "$phpunit_command" ]]; then
  if [[ -n "$php_lint_command" ]]; then
    guards_run_untrusted php-lint run_in_plugin_src "$php_lint_command"
  fi
  if [[ -n "$phpcs_warning_command" ]]; then
    guards_run_untrusted phpcs run_in_plugin_src "$phpcs_warning_command" || true
  fi
  if [[ -n "$phpunit_command" ]]; then
    guards_run_untrusted phpunit run_in_plugin_src_dir "$phpunit_working_directory" "$phpunit_command"
  fi
fi

mkdir -p "$out_dir"
# Reports from a previous run, not this one. out_dir persists between runs, and
# when `wp plugin check` produces nothing its output is discarded rather than
# installed -- so without this the last run's findings are read as this run's.
rm -f -- "${out_dir}/plugin-check.json" "${out_dir}/meta-check.json"
wp_site_url="http://localhost:${host_port}"
cat > "${out_dir}/wp-cli.yml" <<WPCLI
path: /var/www/html
url: ${wp_site_url}
color: false
disable_wp_cron: true
apache_modules:
  - mod_rewrite
WPCLI

wp_cli_config_contents="$(cat -- "${out_dir}/wp-cli.yml")"
container_wp_config_file="/var/www/html/wp-cli.yml"

# sh -c, not -lc: a login shell sources /etc/profile, which can replace the
# image PATH. wordpress:cli keeps wp in /usr/local/bin either way.
run_wp_shell() {
  DEBUG=false docker_compose -f "$compose_file" run --rm \
    -e WP_CLI_CONFIG_CONTENTS="$wp_cli_config_contents" \
    -e WP_CLI_CONFIG_PATH="$container_wp_config_file" \
    "$wpcli_service" \
    sh -c 'printf "%s\n" "$WP_CLI_CONFIG_CONTENTS" > "$WP_CLI_CONFIG_PATH"; wp "$@"' -- "$@"
}

# Everything wp and docker compose print, stdout and stderr, as inert text.
run_wp() {
  guards_run_untrusted wp run_wp_shell "$@"
}

export "${plugin_src_env}=${resolved_plugin_src}"
guards_run_untrusted compose docker_compose -f "$compose_file" up -d "$db_service" "$wordpress_service"

db_ready="false"
mysqladmin_ping_args=(ping -h 127.0.0.1 --silent)
[[ -n "$db_user" ]] && mysqladmin_ping_args+=("-u$db_user")
db_exec_env_args=()
[[ -n "$db_password" ]] && db_exec_env_args+=(-e MYSQL_PWD)

for ((i=0; i<db_wait_seconds; i++)); do
  if MYSQL_PWD="$db_password" DEBUG=false docker_compose -f "$compose_file" exec ${db_exec_env_args[@]+"${db_exec_env_args[@]}"} -T "$db_service" \
    mysqladmin "${mysqladmin_ping_args[@]}" >/dev/null 2>&1; then
    db_ready="true"
    break
  fi
  sleep 1
done

if [[ "$db_ready" != "true" ]]; then
  log_error "Timed out waiting for database service '$db_service' to become ready after ${db_wait_seconds}s."
  exit 1
fi

WP_DB_PASSWORD="$db_password" DEBUG=false guards_run_untrusted wp docker_compose -f "$compose_file" run --rm \
  -e WP_DB_HOST="${db_service}:3306" \
  -e WP_DB_NAME="$db_name" \
  -e WP_DB_USER="$db_user" \
  -e WP_DB_PASSWORD \
  -e WP_CLI_CONFIG_CONTENTS="$wp_cli_config_contents" \
  -e WP_CLI_CONFIG_PATH="$container_wp_config_file" \
  "$wpcli_service" \
  sh -c 'printf "%s\n" "$WP_CLI_CONFIG_CONTENTS" > "$WP_CLI_CONFIG_PATH"; test -f /var/www/html/wp-config.php || wp config create --dbname="$WP_DB_NAME" --dbuser="$WP_DB_USER" --dbpass="$WP_DB_PASSWORD" --dbhost="$WP_DB_HOST" --skip-check'

if [[ "$multisite" == "true" ]]; then
  run_wp config set WP_ALLOW_MULTISITE true --raw || true
  if ! run_wp core is-installed; then
    run_wp core multisite-install --url="$wp_site_url" --title="$site_title" --admin_user="$admin_user" --admin_password="$admin_password" --admin_email="$admin_email" --skip-email
  fi
else
  if ! run_wp core is-installed; then
    run_wp core install --url="$wp_site_url" --title="$site_title" --admin_user="$admin_user" --admin_password="$admin_password" --admin_email="$admin_email" --skip-email
  fi
fi

if [[ "$activate_network" == "true" ]]; then
  run_wp plugin activate "$plugin_slug" --network || run_wp plugin activate "$plugin_slug"
else
  run_wp plugin activate "$plugin_slug"
fi

# The download runs inside the wp-cli container, and WordPress reports a DNS
# miss there as 'Download failed. "A valid URL was not provided."'. One
# attempt turned a single blip into a failed check, so retry with a pause.
install_plugin_check() {
  local attempt=1
  while :; do
    if run_wp plugin install plugin-check --activate; then
      return 0
    fi
    if [[ "$attempt" -ge "$plugin_check_install_attempts" ]]; then
      log_warn "plugin-check could not be installed after ${attempt} attempt(s)."
      return 1
    fi
    log_warn "plugin-check install attempt ${attempt}/${plugin_check_install_attempts} failed; retrying in $((plugin_check_retry_delay * attempt))s."
    sleep "$((plugin_check_retry_delay * attempt))"
    attempt=$((attempt + 1))
  done
}

# Whether it is usable is decided below by `wp help plugin check`.
install_plugin_check || true

plugin_check_available="false"
if guards_run_untrusted wp docker_compose -f "$compose_file" run --rm \
  -e WP_CLI_CONFIG_CONTENTS="$wp_cli_config_contents" \
  -e WP_CLI_CONFIG_PATH="$container_wp_config_file" \
  "$wpcli_service" \
  sh -c 'printf "%s\n" "$WP_CLI_CONFIG_CONTENTS" > "$WP_CLI_CONFIG_PATH"; wp help plugin check >/dev/null 2>&1'; then
  plugin_check_available="true"
  plugin_check_tmp="${out_dir}/plugin-check.json.tmp"
  rm -f -- "$plugin_check_tmp"
  plugin_check_exit=0
  # Built as an array so an empty value passes no flag at all. Passing
  # `--exclude-files=` with nothing after it makes plugin-check treat the empty
  # string as a filename and skip nothing, which reads as working.
  check_args=(plugin check "$plugin_slug" --format=json)
  [[ -n "$exclude_directories" ]] && check_args+=("--exclude-directories=$exclude_directories")
  [[ -n "$exclude_files" ]] && check_args+=("--exclude-files=$exclude_files")
  # stdout is the report and goes to the file; stderr goes to the log.
  guards_run_untrusted --keep-stdout wp run_wp_shell "${check_args[@]}" > "$plugin_check_tmp" || plugin_check_exit=$?
  if [[ -s "$plugin_check_tmp" ]]; then
    mv -- "$plugin_check_tmp" "${out_dir}/plugin-check.json"
  else
    rm -f -- "$plugin_check_tmp"
  fi
  if [[ "$plugin_check_exit" -ne 0 ]]; then
    log_info "wp plugin check exited with status ${plugin_check_exit}; evaluating captured JSON output when available."
  fi
elif [[ "$fail_on_findings" == "true" ]]; then
  log_error "wp plugin check is unavailable in strict mode; cannot evaluate plugin findings."
  exit 4
fi

if [[ -n "$meta_check_script" ]]; then
  guards_run_untrusted --keep-stdout wp docker_compose -f "$compose_file" run --rm \
    -e WP_META_CHECK_SCRIPT="$meta_check_script" \
    -e WP_CLI_CONFIG_CONTENTS="$wp_cli_config_contents" \
    -e WP_CLI_CONFIG_PATH="$container_wp_config_file" \
    "$wpcli_service" \
    sh -c 'printf "%s\n" "$WP_CLI_CONFIG_CONTENTS" > "$WP_CLI_CONFIG_PATH"; wp eval-file "$WP_META_CHECK_SCRIPT"' > "${out_dir}/meta-check.json"
fi

if [[ "$fail_on_findings" == "true" ]]; then
  if ! command -v python3 >/dev/null 2>&1; then
    log_error "python3 is required to evaluate WordPress plugin-check findings."
    exit 2
  fi

  # A parse error names a file of the plugin, so the report's output is
  # printed like a tool's. The exit code is the report's: 4 or 5.
  guards_run_untrusted plugin-check env OUT_DIR="$out_dir" PLUGIN_CHECK_AVAILABLE="$plugin_check_available" \
    PLUGIN_CHECK_EXIT="${plugin_check_exit:-}" python3 - <<'PY'
import json
import os
import re
import sys
from pathlib import Path

out_dir = Path(os.environ["OUT_DIR"])
plugin_check = out_dir / "plugin-check.json"
meta_check = out_dir / "meta-check.json"
plugin_check_available = os.environ["PLUGIN_CHECK_AVAILABLE"] == "true"

error_count = 0
parse_errors = []

def load_json(path: Path, label: str):
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except json.JSONDecodeError as exc:
        parse_errors.append(f"{label} is not valid JSON: {exc}")
    except OSError as exc:
        parse_errors.append(f"{label} could not be read: {exc}")
    return None

ERROR_LEVELS = {"error", "critical", "fatal"}
warning_count = 0
file_count = 0


def entry_level(item):
    if not isinstance(item, dict):
        return "error"
    for key in ("severity", "level", "type"):
        value = item.get(key)
        if value:
            return str(value).lower()
    return "error"


def count_entries(items):
    """Return (errors, warnings) for one list of plugin-check entries."""
    errors = warnings = 0
    for item in items:
        if entry_level(item) in ERROR_LEVELS:
            errors += 1
        else:
            warnings += 1
    return errors, warnings


def parse_file_sections(text):
    """`wp plugin check --format=json` writes one section per file:

        FILE: includes/foo.php
        [{"line": 33, "type": "WARNING", ...}]
        FILE: includes/bar.php
        [...]

    It is not one JSON document, and reading it as one threw away every
    result and reported a parse failure instead.
    """
    # Split on the headers rather than matching whole sections: one regex for
    # both needs re.S, and then "." swallows the newlines that separate them.
    parts = re.split(r"^FILE:[ \t]*(.+?)[ \t]*$", text, flags=re.M)
    sections = []
    for index in range(1, len(parts) - 1, 2):
        path = parts[index]
        body = parts[index + 1].strip()
        if not body:
            continue
        entries = json.loads(body)
        if not isinstance(entries, list):
            # Counting a dict here iterates its keys, so an object with three
            # keys reported three errors.
            raise ValueError(f"the section for {path} is not a list of entries")
        sections.append((path, entries))
    return sections


if plugin_check.exists():
    try:
        raw = plugin_check.read_text(encoding="utf-8")
    except OSError as exc:
        raw = None
        parse_errors.append(f"plugin-check.json could not be read: {exc}")

    if raw is not None and not raw.strip():
        # Reading it as "no findings" turns a checker that produced nothing
        # into a pass. It exited 5 here before this block could parse sections.
        parse_errors.append("plugin-check.json is empty; the check produced no output")
    elif raw is not None:
        sections = None
        try:
            sections = parse_file_sections(raw)
        except (json.JSONDecodeError, ValueError) as exc:
            parse_errors.append(f"plugin-check.json has a FILE section that is not valid JSON: {exc}")

        if sections is None:
            # The sections were there and did not parse. Falling through to the
            # whole-document branch only adds a second, misleading message
            # about the first line not being JSON.
            pass
        elif sections:
            file_count = len(sections)
            for _path, items in sections:
                errors, warnings = count_entries(items)
                error_count += errors
                warning_count += warnings
        elif re.fullmatch(r"Success:[^\n]*\n?", raw):
            # No FILE sections and a bare wp-cli success line: the scan ran
            # and found nothing. Only the prefix is matched: the message after
            # it is translated. The exit code is checked after this block.
            pass
        else:
            # Older wp-cli, or a build that emits a single document.
            data = load_json(plugin_check, "plugin-check.json")
            if isinstance(data, dict):
                if isinstance(data.get("errors"), int):
                    error_count += data["errors"]
                if isinstance(data.get("warnings"), int):
                    warning_count += data["warnings"]
                for key in ("results", "issues", "messages"):
                    items = data.get(key)
                    if isinstance(items, list):
                        errors, warnings = count_entries(items)
                        error_count += errors
                        warning_count += warnings
            elif isinstance(data, list):
                # Counting the whole list as errors made every warning fail the
                # build: 58 errors reported where 8 were errors and 50 warnings.
                errors, warnings = count_entries(data)
                error_count += errors
                warning_count += warnings
elif plugin_check_available:
    parse_errors.append("plugin-check.json was not created even though wp plugin check is available")

if meta_check.exists():
    data = load_json(meta_check, "meta-check.json")
    checks = data.get("checks") if isinstance(data, dict) else None
    if isinstance(checks, dict):
        for value in checks.values():
            if isinstance(value, dict) and value.get("ok") is False:
                error_count += 1

# Plugin Check exits 0 with findings as well as without, so anything else means
# the run broke, and a report without errors from it proves nothing.
if plugin_check_available and error_count == 0 and os.environ.get("PLUGIN_CHECK_EXIT") != "0":
    parse_errors.append(
        f"wp plugin check exited with status {os.environ.get('PLUGIN_CHECK_EXIT') or 'unknown'}; "
        "the report cannot be trusted"
    )

if parse_errors:
    for message in parse_errors:
        print(message, file=sys.stderr)
    sys.exit(5)

summary = f"{error_count} error(s), {warning_count} warning(s)"
if file_count:
    summary += f" across {file_count} file(s)"

if error_count > 0:
    print(f"Plugin checks reported {summary}")
    sys.exit(4)

print(f"No plugin-check errors detected ({summary}).")
PY
fi
