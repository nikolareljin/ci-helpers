#!/usr/bin/env bash
# An assertion that does not hold, so smoke.assert has a script to fail on.
set -euo pipefail

echo "smoke-notice fixture: this assertion fails on purpose"
exit 7
