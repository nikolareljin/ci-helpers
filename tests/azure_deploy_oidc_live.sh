#!/usr/bin/env bash
# SCRIPT: azure_deploy_oidc_live.sh
# DESCRIPTION: The one part of azure-deploy's sign-in a run without an
#              Azure tenant reaches for real: scripts/azure_blob.py asks
#              GitHub's OIDC provider for this job's token, with the
#              address and the request token the runner gives a `run` step
#              of a job that holds `id-token: write`. The token is checked
#              for the audience a federated credential names and is sent
#              nowhere. Only the names of its claims are printed.
# USAGE: in a job with `id-token: write`:  bash tests/azure_deploy_oidc_live.sh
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
  echo "FAIL the runner gave this run step no ACTIONS_ID_TOKEN_REQUEST_URL or ACTIONS_ID_TOKEN_REQUEST_TOKEN; azure_deploy.sh reads both" >&2
  exit 1
fi
/usr/bin/python3 -I -B - "$root/scripts" <<'PY'
import base64, json, os, sys
sys.path.insert(0, sys.argv[1])
import azure_blob
try:
    token = azure_blob.web_identity_token(os.environ["ACTIONS_ID_TOKEN_REQUEST_URL"],
                                      os.environ["ACTIONS_ID_TOKEN_REQUEST_TOKEN"])
except azure_blob.Failed as exc:
    sys.exit(f"FAIL {azure_blob.clean(exc, 900)}")
claims = json.loads(base64.urlsafe_b64decode(token.split(".")[1] + "=="))
if claims.get("aud") != "api://AzureADTokenExchange":
    sys.exit("FAIL the token's audience is not api://AzureADTokenExchange")
if claims.get("iss") != "https://token.actions.githubusercontent.com" or not str(claims.get("sub", "")).startswith("repo:"):
    sys.exit("FAIL the token's issuer or subject is not what a federated credential for GitHub names")
print(f"ok   GitHub's OIDC provider answered azure_blob.py a token for api://AzureADTokenExchange with the claims: {' '.join(sorted(claims))}")
PY
