#!/usr/bin/env bash
# SCRIPT: gcp_deploy_oidc_live.sh
# DESCRIPTION: The one part of gcp-deploy's sign-in a run without a Google
#              Cloud project reaches for real: scripts/gcp_run.py asks
#              GitHub's OIDC provider for this job's token, with the address
#              and the request token the runner gives a `run` step of a job
#              that holds `id-token: write`. The token is checked for the
#              audience a workload identity pool provider takes by default
#              and is sent nowhere. Only the names of its claims are
#              printed.
# USAGE: in a job with `id-token: write`:  bash tests/gcp_deploy_oidc_live.sh
#        FROM_FORK=true: a pull request from a fork gets no OIDC token, so
#        the check reports that and passes.
# ----------------------------------------------------
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ -z "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" || -z "${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}" ]]; then
  if [[ "${FROM_FORK:-}" == true ]]; then
    echo "::notice::a pull request from a fork gets no OIDC token; the request to GitHub's OIDC provider was not made"
    exit 0
  fi
  echo "FAIL the runner gave this run step no ACTIONS_ID_TOKEN_REQUEST_URL or ACTIONS_ID_TOKEN_REQUEST_TOKEN; gcp_deploy.sh reads both" >&2
  exit 1
fi
/usr/bin/python3 -I -B - "$root/scripts" <<'PY'
import base64, json, os, sys
sys.path.insert(0, sys.argv[1])
import gcp_run
provider = "projects/123456789012/locations/global/workloadIdentityPools/github/providers/ci-helpers"
try:
    audience = gcp_run.check_audience("", gcp_run.check_provider(provider))
    token = gcp_run.web_identity_token(os.environ["ACTIONS_ID_TOKEN_REQUEST_URL"],
                                       os.environ["ACTIONS_ID_TOKEN_REQUEST_TOKEN"], audience)
except gcp_run.Failed as exc:
    sys.exit(f"FAIL {gcp_run.clean(exc, 900)}")
claims = json.loads(base64.urlsafe_b64decode(token.split(".")[1] + "=="))
if audience != f"https://iam.googleapis.com/{provider}" or claims.get("aud") != audience:
    sys.exit("FAIL the token's audience is not https://iam.googleapis.com/<workload_identity_provider>")
if claims.get("iss") != "https://token.actions.githubusercontent.com" or not str(claims.get("sub", "")).startswith("repo:"):
    sys.exit("FAIL the token's issuer or subject is not what a workload identity pool provider for GitHub names")
for name in ("repository", "repository_id", "repository_owner_id", "ref"):
    if name not in claims:
        sys.exit(f"FAIL the token has no {name} claim for an attribute mapping or condition to read")
print(f"ok   GitHub's OIDC provider answered gcp_run.py a token for the provider's default audience with the claims: {' '.join(sorted(claims))}")
PY
