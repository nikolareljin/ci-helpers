#!/usr/bin/env bash
# The fixture's own assertions, run by wp-smoke against the stack while the
# plugin is active. They hold only when this script really ran in that stack:
# the option the activation hook stored, the REST route, and a WordPress whose
# version is the one in the image tag of the matrix leg (SMOKE_LEG and
# SMOKE_WP_IMAGE come from the workflow step).
set -euo pipefail

fail=0
installed="$("$WP_SMOKE_WP" option get smoke_fixture_installed)"
if [[ "$installed" != 1 ]]; then
  echo "option smoke_fixture_installed is '$installed', expected 1"; fail=1
fi

body="$("$WP_SMOKE_CURL" -s "$WP_SMOKE_URL/wp-json/smoke-fixture/v1/status")"
if [[ "$body" != '{"ok":true}' ]]; then
  echo "smoke-fixture/v1/status answered '$body'"; fail=1
fi

# wordpress:6.5.5-php8.3-apache@sha256:... runs WordPress 6.5.5.
version="$("$WP_SMOKE_WP" core version)"
case "${SMOKE_WP_IMAGE:-}" in
  wordpress:"$version"-*) echo "WordPress $version, as the $SMOKE_LEG image names it" ;;
  *) echo "WordPress is $version, and the $SMOKE_LEG image is ${SMOKE_WP_IMAGE:-not set}"; fail=1 ;;
esac
exit "$fail"
