#!/usr/bin/env bash
# SCRIPT: alicloud_deploy_oidc_live.sh
# DESCRIPTION: The one part of alicloud-deploy's sign-in a run without an
#              Alibaba Cloud account reaches for real:
#              scripts/alicloud_oss.py asks GitHub's OIDC provider for this
#              job's token, with the address and the request token the
#              runner gives a `run` step of a job that holds
#              `id-token: write`. The token is checked for the audience a
#              RAM OIDC provider lists as its client ID and is sent
#              nowhere. Only the names of its claims are printed.
# USAGE: in a job with `id-token: write`:  bash tests/alicloud_deploy_oidc_live.sh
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
  echo "FAIL the runner gave this run step no ACTIONS_ID_TOKEN_REQUEST_URL or ACTIONS_ID_TOKEN_REQUEST_TOKEN; alicloud_deploy.sh reads both" >&2
  exit 1
fi
/usr/bin/python3 -I -B - "$root/scripts" <<'PY'
import base64, json, os, sys
sys.path.insert(0, sys.argv[1])
import alicloud_oss
try:
    token = alicloud_oss.web_identity_token(os.environ["ACTIONS_ID_TOKEN_REQUEST_URL"],
                                          os.environ["ACTIONS_ID_TOKEN_REQUEST_TOKEN"])
except alicloud_oss.Failed as exc:
    sys.exit(f"FAIL {alicloud_oss.clean(exc, 900)}")
claims = json.loads(base64.urlsafe_b64decode(token.split(".")[1] + "=="))
if claims.get("aud") != "sts.aliyuncs.com":
    sys.exit("FAIL the token's audience is not sts.aliyuncs.com")
if claims.get("iss") != "https://token.actions.githubusercontent.com" or not str(claims.get("sub", "")).startswith("repo:"):
    sys.exit("FAIL the token's issuer or subject is not what a RAM role trust policy for GitHub names")
print(f"ok   GitHub's OIDC provider answered alicloud_oss.py a token for sts.aliyuncs.com with the claims: {' '.join(sorted(claims))}")
PY
