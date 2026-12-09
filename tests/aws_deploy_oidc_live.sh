#!/usr/bin/env bash
# SCRIPT: aws_deploy_oidc_live.sh
# DESCRIPTION: The one part of aws-deploy's sign-in a run without an AWS
#              account reaches for real: scripts/aws_s3.py asks GitHub's
#              OIDC provider for this job's token, with the address and
#              the request token the runner gives a `run` step of a job
#              that holds `id-token: write`. The token is checked for the
#              audience AWS wants and is sent nowhere. Only the names of
#              its claims are printed.
# USAGE: in a job with `id-token: write`:  bash tests/aws_deploy_oidc_live.sh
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
  echo "FAIL the runner gave this run step no ACTIONS_ID_TOKEN_REQUEST_URL or ACTIONS_ID_TOKEN_REQUEST_TOKEN; aws_deploy.sh reads both" >&2
  exit 1
fi
/usr/bin/python3 -I -B - "$root/scripts" <<'PY'
import base64, json, os, sys
sys.path.insert(0, sys.argv[1])
import aws_s3
try:
    token = aws_s3.web_identity_token(os.environ["ACTIONS_ID_TOKEN_REQUEST_URL"],
                                      os.environ["ACTIONS_ID_TOKEN_REQUEST_TOKEN"])
except aws_s3.Failed as exc:
    sys.exit(f"FAIL {aws_s3.clean(exc, 900)}")
claims = json.loads(base64.urlsafe_b64decode(token.split(".")[1] + "=="))
if claims.get("aud") != "sts.amazonaws.com":
    sys.exit("FAIL the token's audience is not sts.amazonaws.com")
if claims.get("iss") != "https://token.actions.githubusercontent.com" or not str(claims.get("sub", "")).startswith("repo:"):
    sys.exit("FAIL the token's issuer or subject is not what an IAM trust policy for GitHub names")
print(f"ok   GitHub's OIDC provider answered aws_s3.py a token for sts.amazonaws.com with the claims: {' '.join(sorted(claims))}")
PY
