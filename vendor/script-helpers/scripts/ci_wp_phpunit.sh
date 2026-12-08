#!/usr/bin/env bash
# SCRIPT: ci_wp_phpunit.sh
# DESCRIPTION: Run a WordPress plugin's PHPUnit tests against the WordPress test suite, in CI or locally.
# USAGE: scripts/ci_wp_phpunit.sh [options]
# PARAMETERS:
#   --wp-version <version>        Full X.Y.Z, a minor like 7.1, or "latest" (default: latest).
#                                 A minor or "latest" picks the newest matching tag in the
#                                 pins file, so a release not yet pinned is not picked up.
#   --wp-commit <sha>             The commit the wordpress-develop tag must point at. Overrides
#                                 the pins file for this run (default: from --wp-pins).
#   --wp-pins <path>              Tag-to-commit file, `tag<TAB>commit` per line (default:
#                                 config/wordpress_develop_pins.tsv in script-helpers).
#   --allow-unpinned-wp <true|false> Clone a tag the pins file does not list, unchecked
#                                 (default: false, which exits 2 for such a tag).
#   --wp-tests-dir <path>         Absolute path for the test library (default: /tmp/wordpress-tests-lib).
#   --wp-core-dir <path>          Absolute path for WordPress core (default: /tmp/wordpress).
#   --multisite <0|1>             Run the suite as multisite (default: 0).
#   --db-host <host>              Database host (default: 127.0.0.1).
#   --db-port <port>              Database port (default: 3306).
#   --db-name <name>              Database name (default: wordpress_test).
#   --db-user <user>              Database user (default: wordpress).
#   --db-password <password>      Database password (default: wordpress).
#                                 A password may start with '-'.
#   --db-image <image>            Start this database in Docker and stop it afterwards. Empty means
#                                 the database already exists (default: empty).
#   --db-wait-seconds <seconds>   Max seconds to wait for a started database (default: 60).
#   --workdir <path>              Plugin directory to run the tests from (default: .).
#   --php-image <image>           Run the tests in this PHP image instead of on the host. Empty
#                                 uses the host's PHP (default: empty).
#   --docker-user <user>          User for --php-image, as uid:gid or a name. Empty runs as the
#                                 image's default, usually root (default: the invoking user).
#   --test-command <command>      Command that runs the tests (default: ./vendor/bin/phpunit).
#   --skip-provision <true|false> Reuse an existing test library rather than downloading (default: false).
#   -h, --help                    Show this help message. Read only as the first
#                                 argument; anywhere else it is exit 2.
# EXIT_CODES:
#   0  The tests passed (also -h/--help).
#   1  The database did not start, the WordPress test library could not be
#      provisioned, the cloned tag does not point at the pinned commit, or a
#      step failed.
#   2  Bad arguments: unknown option, an option without its value or with one
#      that starts with '-', a relative or unsafe --wp-tests-dir or
#      --wp-core-dir, missing --workdir, a database host a container cannot
#      reach, a --wp-commit that is not 40 hex digits, an unreadable --wp-pins, a
#      --wp-version that is not X.Y.Z, X.Y or latest, or a WordPress tag or minor
#      the pins file does not list (without --allow-unpinned-wp true).
#   N  The PHPUnit command exits with its own code.
# EXAMPLE:
#   scripts/ci_wp_phpunit.sh --db-image mysql:8.0 --wp-version 6.5
# ----------------------------------------------------
#
# A plugin's tests/bootstrap.php is written against the WordPress test library,
# which expects WP_TESTS_DIR to hold includes/functions.php and a
# wp-tests-config.php naming a real database. Plugins normally carry a
# bin/install-wp-tests.sh to provide that; this replaces it, so the same
# provisioning runs in CI and on a laptop.
#
# The library and core come from one wordpress-develop checkout, so they cannot
# disagree about the version under test. Fetching core from wordpress.org
# separately is how those two drift apart.
#
# The checkout is a shallow clone of the release tag, and its commit must be
# the one config/wordpress_develop_pins.tsv records for that tag. A tag can be
# moved and an archive re-generated; a commit id cannot be forged. A tag the
# file does not list is refused unless --allow-unpinned-wp true says the caller
# accepts whatever the tag points at today.
#
# With --db-image the database runs in Docker and is removed on exit, which is
# what makes this usable locally. In CI the database usually already exists, so
# the default starts nothing.
#
# The plugin is untrusted input, and so is a checkout no pin vouches for. What
# the test command, git and cp print goes through guards_run_untrusted
# (lib/guards.sh), live and on stderr, and a tag name from upstream through
# guards_clean_e, so none of it runs as a GitHub workflow command.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_HELPERS_DIR="${SCRIPT_HELPERS_DIR:-$(cd "$SCRIPT_DIR/.." && pwd)}"

# shellcheck source=/dev/null
source "${SCRIPT_HELPERS_DIR}/helpers.sh"
shlib_import logging help docker ci_stack fetch trap_stack guards safe_rm

usage() { show_help "${BASH_SOURCE[0]}"; }

wp_version="latest"
wp_commit=""
wp_pins="${SCRIPT_HELPERS_DIR}/config/wordpress_develop_pins.tsv"
allow_unpinned_wp="false"
wp_tests_dir="/tmp/wordpress-tests-lib"
wp_core_dir="/tmp/wordpress"
multisite="0"
db_host="127.0.0.1"
db_port="3306"
db_name="wordpress_test"
db_user="wordpress"
db_password="wordpress"
db_image=""
db_wait_seconds="60"
workdir="."
php_image=""
docker_user="$(id -u):$(id -g)"
test_command="./vendor/bin/phpunit"
skip_provision="false"

# Help is read only as the first argument: `--workdir --help` is no request
# for help, and must not end a check with exit 0.
case "${1:-}" in -h|--help) usage; exit 0 ;; esac

while [[ $# -gt 0 ]]; do
  case "$1" in
    --wp-version) guards_require_value "$@" || exit 2; wp_version="$2"; shift 2 ;;
    --wp-commit) guards_require_value "$@" || exit 2; wp_commit="$2"; shift 2 ;;
    --wp-pins) guards_require_value "$@" || exit 2; wp_pins="$2"; shift 2 ;;
    --allow-unpinned-wp) guards_require_value "$@" || exit 2; allow_unpinned_wp="$2"; shift 2 ;;
    --wp-tests-dir) guards_require_value "$@" || exit 2; wp_tests_dir="$2"; shift 2 ;;
    --wp-core-dir) guards_require_value "$@" || exit 2; wp_core_dir="$2"; shift 2 ;;
    --multisite) guards_require_value "$@" || exit 2; multisite="$2"; shift 2 ;;
    --db-host) guards_require_value "$@" || exit 2; db_host="$2"; shift 2 ;;
    --db-port) guards_require_value "$@" || exit 2; db_port="$2"; shift 2 ;;
    --db-name) guards_require_value "$@" || exit 2; db_name="$2"; shift 2 ;;
    --db-user) guards_require_value "$@" || exit 2; db_user="$2"; shift 2 ;;
    --db-password) require_value "$@" || exit 2; db_password="$2"; shift 2 ;;
    --db-image) guards_require_value "$@" || exit 2; db_image="$2"; shift 2 ;;
    --db-wait-seconds) guards_require_value "$@" || exit 2; db_wait_seconds="$2"; shift 2 ;;
    --workdir) guards_require_value "$@" || exit 2; workdir="$2"; shift 2 ;;
    --php-image) guards_require_value "$@" || exit 2; php_image="$2"; shift 2 ;;
    --docker-user) guards_require_value "$@" || exit 2; docker_user="$2"; shift 2 ;;
    --test-command) guards_require_value "$@" || exit 2; test_command="$2"; shift 2 ;;
    --skip-provision) guards_require_value "$@" || exit 2; skip_provision="$2"; shift 2 ;;
    -h|--help) log_error "$1 is read only as the first argument"; exit 2 ;;
    *) log_error "Unknown argument: $1"; usage; exit 2 ;;
  esac
done

if [[ ! -d "$workdir" ]]; then
  log_error "--workdir does not exist: ${workdir}"
  exit 2
fi

# Physical path of an absolute path: symlinks resolved, repeated and trailing
# slashes dropped. The part that does not exist yet is appended as written.
scratch_physical() {
  local p="$1" rest="" slash="/"
  # The slash comes from a variable: bash 3.2 keeps the backslash of an
  # escaped "/" in the replacement.
  while [[ "$p" == *//* ]]; do p="${p//$slash$slash/$slash}"; done
  [[ "$p" == "/" ]] || p="${p%/}"
  while [[ ! -d "$p" ]]; do
    [[ "$p" == /* ]] || return 1
    rest="/${p##*/}${rest}"
    p="${p%/*}"
    [[ -n "$p" ]] || p="/"
  done
  p="$(cd -P -- "$p" 2>/dev/null && pwd -P)" || return 1
  printf '%s%s\n' "${p%/}" "$rest"
}

# Both are handed to `rm -rf` below and both are caller input. Each must be an
# absolute path that is not, and does not contain, the working directory, the
# plugin (--workdir) or $HOME. Compared as physical paths, so `.`, `/`, a
# parent of the plugin, a symlink to it or `plugin//` cannot delete the plugin
# being tested.
keep_dirs=("$(pwd -P)" "$(cd -P -- "$workdir" && pwd -P)")
if [[ -n "${HOME:-}" && -d "${HOME}" ]]; then
  keep_dirs+=("$(cd -P -- "$HOME" && pwd -P)")
fi
for d in "$wp_tests_dir" "$wp_core_dir"; do
  case "$d" in
    /?*) : ;;
    *) log_error "--wp-tests-dir and --wp-core-dir must be absolute paths; got '${d}'"; exit 2 ;;
  esac
  case "/${d}/" in
    */../*|*/./*) log_error "--wp-tests-dir and --wp-core-dir must not contain '.' or '..' components; got '${d}'"; exit 2 ;;
  esac
  d_phys="$(scratch_physical "$d")" || { log_error "Cannot resolve '${d}'."; exit 2; }
  for keep in "${keep_dirs[@]}"; do
    # True when keep is d_phys or lies inside it; an empty d_phys is "/".
    if [[ "${keep%/}/" == "${d_phys}/"* ]]; then
      log_error "Refusing to use '${d}' as a scratch directory: it is, or contains, ${keep}."
      exit 2
    fi
  done
done

# ---------------------------------------------------------------------------
# Resolve the version to a real tag.
#
# wordpress-develop tags are always X.Y.Z. Requesting "7.1" answers 404 with a
# message about a missing ref, which says nothing about versions, so a bare
# minor is resolved here instead.
# ---------------------------------------------------------------------------
resolve_wp_tag() {
  local want="$1" dir rc=0
  if [[ "$want" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    printf '%s' "$want"
    return
  fi
  # The answer goes to a file first (fetch_to_file: https only, retried), and
  # python3 reads the file: a failed download is not parsed.
  dir="$(mktemp -d "${TMPDIR:-/tmp}/ci-wp-tag.XXXXXX")" || return 1
  trap_stack_push "$dir"
  if [[ "$want" == "latest" ]]; then
    fetch_to_file ci_wp_phpunit "https://api.wordpress.org/core/version-check/1.7/" "$dir/answer.json" \
      && python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["offers"][0]["current"])' "$dir/answer.json" || rc=$?
  else
    fetch_to_file ci_wp_phpunit "https://api.github.com/repos/WordPress/wordpress-develop/tags?per_page=100" "$dir/answer.json" \
      && WANT="$want" python3 -c '
import json, os, sys
want = os.environ["WANT"]
tags = [t["name"] for t in json.load(open(sys.argv[1]))]
match = [t for t in tags if t == want or t.startswith(want + ".")]
if not match:
    sys.exit("no wordpress-develop tag matches " + want)
print(sorted(match, key=lambda v: [int(p) for p in v.split(".")])[-1])
' "$dir/answer.json" || rc=$?
  fi
  trap_stack_pop
  return "$rc"
}

# ---------------------------------------------------------------------------
# Optional database, so this is runnable without one already present.
# ---------------------------------------------------------------------------
db_container=""
db_network=""
cleanup() {
  ci_stack_remove ${db_container:+--container "$db_container"} ${db_network:+--network "$db_network"}
}
# Guarded: a subshell inherits an EXIT trap, and bash runs it there when the
# subshell is signalled -- so this could tear down the caller's stack, or
# delete a directory, while the run is still using it. ${BASHPID-$$} rather
# than $BASHPID alone: bash 3.2, which macOS ships, does not define BASHPID,
# and $$ is the top-level shell's pid in every subshell, so the comparison
# degrades to always-true there rather than to always-false.
trap 'if [[ ${BASHPID-$$} == "$$" ]]; then cleanup; fi' EXIT

# The database, started by lib/ci_stack.sh. This used to be a copy of the same
# function in ci_laravel.sh, and the two drifted until only one of them guarded
# its EXIT trap -- which is how a signalled subshell could remove the caller's
# database container mid-run.
#
# --network or --publish, never both: with --php-image the tests reach the
# database by container name on a shared network, and publishing a port nothing
# will use fails the run with "port is already allocated".
if [[ -n "$db_image" ]]; then
  db_container="wp-phpunit-db-$$"
  publish_arg=""
  if [[ -n "$php_image" ]]; then
    db_network="wp-phpunit-net-$$"
  else
    publish_arg="${db_host}:${db_port}"
  fi
  ci_stack_start_database \
    --image "$db_image" --engine mysql --name "$db_container" \
    ${db_network:+--network "$db_network"} \
    ${publish_arg:+--publish "$publish_arg"} \
    --db "$db_name" --user "$db_user" --password "$db_password" \
    --wait-seconds "$db_wait_seconds" || exit 1
fi

# Where the tests will reach the database from. Inside a PHP container on the
# shared network that is the database container's name on 3306; on the host it
# is whatever was published. Writing 127.0.0.1 into the config and then running
# the tests in a container points them at the container itself.
if [[ -n "$php_image" && -n "$db_container" ]]; then
  config_db_host="${db_container}:3306"
else
  # Inside a container, 127.0.0.1 is that container, not the machine. A caller
  # running the tests in an image against their own database has to name a
  # host the container can reach, so refuse the combination rather than write
  # a config that points the tests at themselves and fails as "connection
  # refused" with nothing to say why.
  if [[ -n "$php_image" ]]; then
    case "$db_host" in
      127.0.0.1|localhost|::1)
        log_error "--php-image runs the tests in a container, where '${db_host}' is that container."
        log_error "Pass --db-image to have one started, or --db-host with an address the container can reach."
        exit 2
        ;;
    esac
  fi
  config_db_host="${db_host}:${db_port}"
fi

# ABSPATH as the tests will see it: the mount point inside the container, or
# the real path when they run on the host.
if [[ -n "$php_image" ]]; then
  config_core_dir="/wp-core"
else
  config_core_dir="$wp_core_dir"
fi

# ---------------------------------------------------------------------------
# Provision the test library and core.
# ---------------------------------------------------------------------------
if [[ "$skip_provision" == "true" ]]; then
  if [[ ! -f "${wp_tests_dir}/includes/functions.php" ]]; then
    log_error "--skip-provision was given but ${wp_tests_dir}/includes/functions.php is absent."
    exit 1
  fi
  log_info "Reusing the test library already in ${wp_tests_dir}"
else
  # "latest" and a minor are answered from the pins file, not upstream: the
  # newest tag it lists that matches. Otherwise the default (latest) would
  # point at a release the file does not know the moment WordPress ships one,
  # and every caller of the default would stop. Upstream is asked only when
  # nothing pinned matches and the caller accepts an unchecked checkout.
  pins_readable=true
  [[ -r "$wp_pins" ]] || pins_readable=false
  if [[ "$wp_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    wp_tag="$wp_version"
  elif [[ "$wp_version" == "latest" || "$wp_version" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
    if [[ "$pins_readable" != true ]]; then
      log_error "Cannot read the pins file ${wp_pins} (--wp-pins), which '${wp_version}' is resolved from."
      exit 2
    fi
    wp_tag="$(awk -F'\t' -v want="$wp_version" '
      !/^#/ && $1 ~ /^[0-9]+\.[0-9]+\.[0-9]+$/ && $2 ~ /^[0-9a-f]{40}$/ {
        if (want == "latest" || index($1, want ".") == 1) print $1
      }' "$wp_pins" | sort -t. -k1,1n -k2,2n -k3,3n | tail -n 1)"
    if [[ -n "$wp_tag" ]]; then
      log_info "'${wp_version}' is ${wp_tag}, the newest tag pinned in ${wp_pins}."
    elif [[ "$allow_unpinned_wp" == "true" ]]; then
      wp_tag="$(resolve_wp_tag "$wp_version")"
      # Cleaned: this is the answer of an API, printed before it is checked.
      log_warn "'${wp_version}' matches no pinned tag; $(guards_clean_e "$wp_tag") comes from upstream (--allow-unpinned-wp true)."
    else
      log_error "'${wp_version}' matches no tag in ${wp_pins}, so nothing can be checked out and checked."
      log_error "Add the release there (tag<TAB>commit), name a full X.Y.Z with --wp-commit <sha>, or pass --allow-unpinned-wp true."
      exit 2
    fi
  else
    log_error "--wp-version must be X.Y.Z, X.Y or latest, got '${wp_version}'."
    exit 2
  fi
  # wordpress-develop release tags are X.Y.Z. Anything else, from the version
  # API or the tags API, is not handed to git as a ref name.
  if [[ ! "$wp_tag" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    log_error "'$(guards_clean_e "$wp_tag")' is not a release tag (X.Y.Z); refusing to clone it."
    exit 1
  fi
  log_info "WordPress under test: ${wp_tag} (requested '${wp_version}')"

  # Decided before anything is removed or fetched: a refusal leaves the
  # existing library in place and contacts nothing.
  if [[ -n "$wp_commit" ]]; then
    if [[ ! "$wp_commit" =~ ^[0-9a-f]{40}$ ]]; then
      log_error "--wp-commit must be 40 lowercase hex digits, got '${wp_commit}'."
      exit 2
    fi
    want_commit="$wp_commit"
  else
    if [[ "$pins_readable" != true ]]; then
      log_error "Cannot read the pins file ${wp_pins} (--wp-pins)."
      exit 2
    fi
    want_commit="$(awk -F'\t' -v tag="$wp_tag" '!/^#/ && $1 == tag && $2 ~ /^[0-9a-f]{40}$/ { print $2; exit }' "$wp_pins")"
    if [[ -z "$want_commit" ]]; then
      if [[ "$allow_unpinned_wp" == "true" ]]; then
        log_warn "${wp_tag} is not in ${wp_pins}; cloning it unchecked (--allow-unpinned-wp true)."
      else
        log_error "${wp_tag} is not in ${wp_pins}, so its commit cannot be checked."
        log_error "Add a line '${wp_tag}<TAB><commit>' there, pass --wp-commit <sha>, or --allow-unpinned-wp true."
        exit 2
      fi
    fi
  fi

  safe_rm_rf "$wp_tests_dir" "$wp_core_dir"
  mkdir -p "$wp_tests_dir" "$wp_core_dir"

  tmp="$(mktemp -d)"
  # Guarded: a subshell inherits an EXIT trap, and bash runs it there when the
  # subshell is signalled -- so this could tear down the caller's stack, or
  # delete a directory, while the run is still using it. ${BASHPID-$$} rather
  # than $BASHPID alone: bash 3.2, which macOS ships, does not define BASHPID,
  # and $$ is the top-level shell's pid in every subshell, so the comparison
  # degrades to always-true there rather than to always-false.
  trap 'if [[ ${BASHPID-$$} == "$$" ]]; then safe_rm_rf "$tmp"; cleanup; fi' EXIT
  root="${tmp}/wordpress-develop"
  if ! guards_run_untrusted git git clone -q --depth 1 --branch "$wp_tag" -c advice.detachedHead=false \
      https://github.com/WordPress/wordpress-develop.git "$root"; then
    log_error "Could not clone wordpress-develop at tag ${wp_tag}."
    exit 1
  fi
  got_commit="$(git -C "$root" rev-parse HEAD 2>/dev/null || true)"
  if [[ ! "$got_commit" =~ ^[0-9a-f]{40}$ ]]; then
    log_error "Could not read the commit of the ${wp_tag} checkout."
    exit 1
  fi
  if [[ -n "$want_commit" && "$got_commit" != "$want_commit" ]]; then
    log_error "wordpress-develop tag ${wp_tag} points at ${got_commit}, pinned ${want_commit}; nothing provisioned."
    log_error "If the release was re-tagged on purpose, update the pins file (--wp-pins) or pass --wp-commit."
    exit 1
  fi
  log_info "wordpress-develop ${wp_tag} at ${got_commit}${want_commit:+ (pinned)}"

  if [[ ! -d "${root}/tests/phpunit/includes" ]]; then
    log_error "${wp_tag} has no tests/phpunit/includes; the repository layout changed."
    exit 1
  fi

  guards_run_untrusted cp cp -R -- "${root}/tests/phpunit/." "${wp_tests_dir}/"
  guards_run_untrusted cp cp -R -- "${root}/src/." "${wp_core_dir}/"

  # Written from the sample, so a constant added upstream is carried rather
  # than dropped. Values arrive as environment and are escaped for a PHP
  # single-quoted string: the sample writes them between single quotes, so a
  # password containing one ends the string early and the config stops parsing.
  guards_run_untrusted cp cp -- "${root}/wp-tests-config-sample.php" "${wp_tests_dir}/wp-tests-config.php"
  WP_CORE_DIR="$config_core_dir" \
  WP_DB_NAME="$db_name" \
  WP_DB_USER="$db_user" \
  WP_DB_PASSWORD="$db_password" \
  WP_DB_HOST="$config_db_host" \
  python3 - "${wp_tests_dir}/wp-tests-config.php" <<'PY'
import os, sys

path = sys.argv[1]
text = open(path).read()


def php(value):
    """Escape for a PHP single-quoted string: only \\ and ' are special there."""
    return value.replace("\\", "\\\\").replace("'", "\\'")


subs = {
    "dirname( __FILE__ ) . '/src/'": "'%s/'" % php(os.environ["WP_CORE_DIR"].rstrip("/")),
    "youremptytestdbnamehere": php(os.environ["WP_DB_NAME"]),
    "yourusernamehere": php(os.environ["WP_DB_USER"]),
    "yourpasswordhere": php(os.environ["WP_DB_PASSWORD"]),
    "localhost": php(os.environ["WP_DB_HOST"]),
}
for old, new in subs.items():
    if old not in text:
        sys.exit("wp-tests-config-sample.php no longer contains %r" % old)
    text = text.replace(old, new, 1)
open(path, "w").write(text)
PY
  log_info "Test library in ${wp_tests_dir}, core in ${wp_core_dir}"
fi

# ---------------------------------------------------------------------------
# Run the tests.
# ---------------------------------------------------------------------------
export WP_TESTS_DIR="$wp_tests_dir"
export WP_CORE_DIR="$wp_core_dir"
export WP_TESTS_CONFIG_FILE_PATH="${wp_tests_dir}/wp-tests-config.php"
export WP_MULTISITE="$multisite"

# The tests print what the plugin makes them print. guards_run_untrusted shows
# it live rather than after the run: a suite that hangs shows the last test it
# reached. The exit code is the test command's.
host_tests() { cd "$workdir"; eval "$test_command"; }   # runs in a subshell

log_info "Running: $(guards_typed_e "$test_command")"
if [[ -z "$php_image" ]]; then
  guards_run_untrusted phpunit host_tests
else
  abs_workdir="$(cd "$workdir" && pwd -P)"
  # As the invoking user, not root. PHPUnit writes .phpunit.cache into the
  # working directory; owned by root it cannot be deleted afterwards without
  # Docker, which leaves undeletable files in the caller's repository.
  # HOME with it: a uid the image does not know has no home, and composer and
  # phpunit both want somewhere to write.
  user_args=()
  if [[ -n "$docker_user" ]]; then
    user_args=(-u "$docker_user" -e HOME=/tmp)
  fi

  docker_args=(docker run --rm -t
    ${user_args[@]+"${user_args[@]}"}
    -v "${abs_workdir}":/work
    -v "${wp_tests_dir}":/wp-tests
    -v "${wp_core_dir}":/wp-core
    -w /work
    -e WP_TESTS_DIR=/wp-tests
    -e WP_CORE_DIR=/wp-core
    -e WP_TESTS_CONFIG_FILE_PATH=/wp-tests/wp-tests-config.php
    -e WP_MULTISITE="$multisite")
  [[ -n "$db_network" ]] && docker_args+=(--network "$db_network")
  # bash -c, not -lc: a login shell sources /etc/profile and replaces PATH with
  # a default built for a shell session. See ci_go.sh.
  guards_run_untrusted phpunit "${docker_args[@]}" "$php_image" bash -c "$test_command"
fi
