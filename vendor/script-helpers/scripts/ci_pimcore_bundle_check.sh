#!/usr/bin/env bash
# SCRIPT: ci_pimcore_bundle_check.sh
# DESCRIPTION: Run Pimcore bundle standalone and Docker-based checks from GitHub Actions or similar CI workflows.
# USAGE: scripts/ci_pimcore_bundle_check.sh [options]
# PARAMETERS:
#   --compose-file <path>                 Path to the Docker Compose file to use (default: test/docker-compose.yml).
#   --bundle-src <path>                   Path to the Pimcore bundle source directory (default: .).
#   --bundle-src-env <name>               Environment variable name used for the bundle source path (default: BUNDLE_SRC).
#   --php-service <name>                  Docker Compose service name for the PHP container (default: php).
#   --db-service <name>                   Docker Compose service name for the database container (default: db).
#   --db-user <user>                      Database user for the readiness check (default: empty; mysqladmin uses its default user).
#   --db-password <password>              Database password for the readiness check (default: empty).
#   --db-wait-seconds <seconds>           Seconds to wait for the database service to become ready (default: 20).
#   --out-dir <path>                      Directory for temporary or output artifacts (default: test/tmp).
#   --composer-command <command>          Composer command to run for dependency installation (default: composer install --no-interaction --prefer-dist).
#   --php-lint-command <command>          Standalone PHP lint command to run before Docker-based checks.
#   --phpcs-standalone-command <command>  Standalone PHPCS command to run before Docker-based checks.
#   --phpunit-standalone-command <command> Standalone PHPUnit command to run before Docker-based checks.
#   --phpunit-working-directory <path>    Working directory for standalone PHPUnit execution (default: .).
#   --phpcs-command <command>             PHPCS command to run inside the PHP container (default: vendor/bin/phpcs --standard=PSR12 --extensions=php src/).
#   --phpstan-command <command>           PHPStan command to run inside the PHP container.
#   --phpunit-command <command>           PHPUnit command to run inside the PHP container (default: vendor/bin/phpunit --testdox).
#   --phpunit-coverage-command <command>  PHPUnit coverage command to run inside the PHP container.
#   --fail-on-findings <true|false>       Whether findings should fail the script (default: true).
#   --cleanup <true|false>                Whether Docker resources should be cleaned up after execution (default: true).
#   -h, --help                            Show this help message.
# EXIT_CODES:
#   0  All checks passed, or findings reported only with --fail-on-findings false
#      (also -h/--help).
#   1  PHPCS, PHPStan or PHPUnit findings (with --fail-on-findings true), the
#      database did not become ready, or docker compose not found.
#   2  Unknown argument, an option without its value, a bad true/false or --db-wait-seconds value, compose
#      file or bundle source not found, or a bad --bundle-src-env name.
#   N  A failing composer, lint or standalone command exits with its own code.
# EXAMPLE:
#   scripts/ci_pimcore_bundle_check.sh --compose-file test/docker-compose.yml --phpstan-command "vendor/bin/phpstan analyse"
# ----------------------------------------------------
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_HELPERS_DIR="${SCRIPT_HELPERS_DIR:-$(cd "$SCRIPT_DIR/.." && pwd)}"

# shellcheck source=/dev/null
source "${SCRIPT_HELPERS_DIR}/helpers.sh"
shlib_import logging help docker guards

usage() { show_help "${BASH_SOURCE[0]}"; }

compose_file="test/docker-compose.yml"
bundle_src="."
bundle_src_env="BUNDLE_SRC"
php_service="php"
db_service="db"
db_user=""
db_password=""  # empty: the database is pinged without one
db_wait_seconds="20"
out_dir="test/tmp"
composer_command="composer install --no-interaction --prefer-dist"
php_lint_command=""
phpcs_standalone_command=""
phpunit_standalone_command=""
phpunit_working_directory="."
phpcs_command="vendor/bin/phpcs --standard=PSR12 --extensions=php src/"
phpstan_command=""
phpunit_command="vendor/bin/phpunit --testdox"
phpunit_coverage_command=""
fail_on_findings="true"
cleanup="true"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --compose-file) require_value "$@" || exit 2; compose_file="$2"; shift 2 ;;
    --bundle-src) require_value "$@" || exit 2; bundle_src="$2"; shift 2 ;;
    --bundle-src-env) require_value "$@" || exit 2; bundle_src_env="$2"; shift 2 ;;
    --php-service) require_value "$@" || exit 2; php_service="$2"; shift 2 ;;
    --db-service) require_value "$@" || exit 2; db_service="$2"; shift 2 ;;
    --db-user) require_value "$@" || exit 2; db_user="$2"; shift 2 ;;
    --db-password) require_value "$@" || exit 2; db_password="$2"; shift 2 ;;
    --db-wait-seconds) require_value "$@" || exit 2; db_wait_seconds="$2"; shift 2 ;;
    --out-dir) require_value "$@" || exit 2; out_dir="$2"; shift 2 ;;
    --composer-command) require_value "$@" || exit 2; composer_command="$2"; shift 2 ;;
    --php-lint-command) require_value "$@" || exit 2; php_lint_command="$2"; shift 2 ;;
    --phpcs-standalone-command) require_value "$@" || exit 2; phpcs_standalone_command="$2"; shift 2 ;;
    --phpunit-standalone-command) require_value "$@" || exit 2; phpunit_standalone_command="$2"; shift 2 ;;
    --phpunit-working-directory) require_value "$@" || exit 2; phpunit_working_directory="$2"; shift 2 ;;
    --phpcs-command) require_value "$@" || exit 2; phpcs_command="$2"; shift 2 ;;
    --phpstan-command) require_value "$@" || exit 2; phpstan_command="$2"; shift 2 ;;
    --phpunit-command) require_value "$@" || exit 2; phpunit_command="$2"; shift 2 ;;
    --phpunit-coverage-command) require_value "$@" || exit 2; phpunit_coverage_command="$2"; shift 2 ;;
    --fail-on-findings) require_value "$@" || exit 2; fail_on_findings="$2"; shift 2 ;;
    --cleanup) require_value "$@" || exit 2; cleanup="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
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

validate_bool_option "--fail-on-findings" "$fail_on_findings"
validate_bool_option "--cleanup" "$cleanup"

# No leading zeros: bash arithmetic reads 09 as bad octal.
if [[ ! "$db_wait_seconds" =~ ^[1-9][0-9]{0,4}$ ]]; then
  log_error "Invalid value for --db-wait-seconds: '$db_wait_seconds'. Expected a positive integer."
  exit 2
fi

if [[ ! -f "$compose_file" ]]; then
  log_error "Compose file not found: ${compose_file}. Provide a caller-repo path with --compose-file."
  exit 2
fi

if ! resolved_bundle_src="$(cd "$bundle_src" 2>/dev/null && pwd -P)"; then
  log_error "Unable to resolve bundle source directory: ${bundle_src}"
  exit 2
fi

run_in_bundle_src() {
  local command="$1"
  (
    cd "$resolved_bundle_src"
    bash -lc "$command"
  )
}

run_in_bundle_src_dir() {
  local working_directory="$1"
  local command="$2"
  (
    cd "$resolved_bundle_src/$working_directory"
    bash -lc "$command"
  )
}

cleanup_stack() {
  # $1: the status the EXIT trap saw; its [[ ]] guard has reset $? by now.
  local exit_code=$?
  [[ $# -eq 0 ]] || exit_code=$1

  if [[ "$cleanup" == "true" ]]; then
    if ! guards_run_untrusted compose docker_compose -f "$compose_file" down -v --remove-orphans; then
      log_error "Failed to tear down test stack."
    else
      log_info "Test stack torn down."
    fi
  fi

  return "$exit_code"
}
# Guarded: a subshell inherits an EXIT trap, and bash runs it there when the
# subshell is signalled -- so this could tear down the caller's stack, or
# delete a directory, while the run is still using it. ${BASHPID-$$} rather
# than $BASHPID alone: bash 3.2, which macOS ships, does not define BASHPID,
# and $$ is the top-level shell's pid in every subshell, so the comparison
# degrades to always-true there rather than to always-false.
# shellcheck disable=SC2154  # _cleanup_rc is assigned inside the trap string
trap '_cleanup_rc=$?; if [[ ${BASHPID-$$} == "$$" ]]; then cleanup_stack "$_cleanup_rc"; fi' EXIT

if [[ -n "$php_lint_command" || -n "$phpcs_standalone_command" || -n "$phpunit_standalone_command" ]]; then
  if [[ -n "$composer_command" ]]; then
    guards_run_untrusted composer run_in_bundle_src "$composer_command"
  fi
  if [[ -n "$php_lint_command" ]]; then
    guards_run_untrusted php-lint run_in_bundle_src "$php_lint_command"
  fi
  if [[ -n "$phpcs_standalone_command" ]]; then
    guards_run_untrusted phpcs run_in_bundle_src "$phpcs_standalone_command"
  fi
  if [[ -n "$phpunit_standalone_command" ]]; then
    guards_run_untrusted phpunit run_in_bundle_src_dir "$phpunit_working_directory" "$phpunit_standalone_command"
  fi
fi

mkdir -p "$out_dir"
if [[ ! "$bundle_src_env" =~ ^[A-Z_][A-Z0-9_]*$ ]]; then
  log_error "Invalid bundle source environment variable name: '$bundle_src_env'. Expected pattern: ^[A-Z_][A-Z0-9_]*$"
  exit 2
fi
export "${bundle_src_env}=${resolved_bundle_src}"
guards_run_untrusted compose docker_compose -f "$compose_file" up -d "$db_service" "$php_service"

db_ping_args=(-h 127.0.0.1 --silent)
[[ -n "$db_user" ]] && db_ping_args+=("-u$db_user")
db_exec_env_args=()
[[ -n "$db_password" ]] && db_exec_env_args+=(-e MYSQL_PWD)

elapsed=0
until MYSQL_PWD="$db_password" DEBUG=false docker_compose -f "$compose_file" exec ${db_exec_env_args[@]+"${db_exec_env_args[@]}"} -T "$db_service" mysqladmin ping "${db_ping_args[@]}" >/dev/null 2>&1; do
  sleep 2
  elapsed=$((elapsed + 2))
  if [[ "$elapsed" -ge "$db_wait_seconds" ]]; then
    log_error "Database did not become healthy within ${db_wait_seconds}s."
    guards_run_untrusted db docker_compose -f "$compose_file" logs "$db_service"
    exit 1
  fi
done

# sh -c, not -lc: a login shell sources /etc/profile, which can replace the
# image PATH. See tests/ci_docker_shell_test.sh.
guards_run_untrusted composer docker_compose -f "$compose_file" exec -T "$php_service" sh -c "$composer_command"

if [[ -n "$phpcs_command" ]]; then
  if guards_run_untrusted phpcs docker_compose -f "$compose_file" exec -T "$php_service" sh -c "${phpcs_command} --report=checkstyle --report-file=/tmp/phpcs.xml"; then
    log_info "PHPCS: no violations."
  else
    docker_compose -f "$compose_file" cp "${php_service}:/tmp/phpcs.xml" "${out_dir}/phpcs.xml" 2>/dev/null || true
    log_error "PHPCS: violations found. Report saved to ${out_dir}/phpcs.xml"
    # if/fi, not `&& exit 1`: as the last command run, a false test made
    # the whole script exit 1 in report-only mode.
    if [[ "$fail_on_findings" == "true" ]]; then exit 1; fi
  fi
fi

if [[ -n "$phpstan_command" ]]; then
  if guards_run_untrusted phpstan docker_compose -f "$compose_file" exec -T "$php_service" sh -c "${phpstan_command} --error-format=checkstyle > /tmp/phpstan.xml 2>&1"; then
    log_info "PHPStan: no issues."
  else
    docker_compose -f "$compose_file" cp "${php_service}:/tmp/phpstan.xml" "${out_dir}/phpstan.xml" 2>/dev/null || true
    log_error "PHPStan: issues found. Report saved to ${out_dir}/phpstan.xml"
    if [[ "$fail_on_findings" == "true" ]]; then exit 1; fi
  fi
fi

if [[ -n "$phpunit_command" ]]; then
  if guards_run_untrusted phpunit docker_compose -f "$compose_file" exec -T "$php_service" sh -c "${phpunit_command} --log-junit /tmp/phpunit.xml"; then
    log_info "PHPUnit: all tests passed."
  else
    docker_compose -f "$compose_file" cp "${php_service}:/tmp/phpunit.xml" "${out_dir}/phpunit.xml" 2>/dev/null || true
    log_error "PHPUnit: test failures. Report saved to ${out_dir}/phpunit.xml"
    if [[ "$fail_on_findings" == "true" ]]; then exit 1; fi
  fi
fi

if [[ -n "$phpunit_coverage_command" ]]; then
  guards_run_untrusted phpunit docker_compose -f "$compose_file" exec -T "$php_service" sh -c "mkdir -p /tmp/coverage && ${phpunit_coverage_command} --coverage-clover /tmp/coverage/clover.xml"
  docker_compose -f "$compose_file" cp "${php_service}:/tmp/coverage/clover.xml" "${out_dir}/coverage-clover.xml" 2>/dev/null || true
  log_info "Coverage report saved to ${out_dir}/coverage-clover.xml"
fi
