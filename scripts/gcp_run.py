#!/usr/bin/env python3
"""Point a Cloud Run service at a container image with a GitHub OIDC token, and check the settings first.

    /usr/bin/python3 -I gcp_run.py check NAME=value ...
    env ACTIONS_ID_TOKEN_REQUEST_URL=... ACTIONS_ID_TOKEN_REQUEST_TOKEN=... \
        /usr/bin/python3 -I gcp_run.py deploy NAME=value ...

    NAME is provider, account, project, region, service, image, container,
    audience, create and wait; each is given once.

check    The settings: the workload identity provider, the service account,
         the project, the region, the service, the image, the container,
         the audience, create and wait. Nothing is read and nothing is
         contacted. Prints target=<the service's resource name>.
deploy   The checks, then:

    GET   ACTIONS_ID_TOKEN_REQUEST_URL&audience=<audience>
                                      the job's OIDC token
    POST  sts.googleapis.com/v1/token
                                      a federated token for it
    POST  iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/<account>:generateAccessToken
                                      an access token of the service account
    GET   run.googleapis.com/v2/projects/<project>/locations/<region>/services/<service>
    PATCH the same address            the service as it was read, with the
                                      image of one container replaced
    POST  .../locations/<region>/services?serviceId=<service>
                                      with create=true, when there is no
                                      such service: a service of one
                                      container
    GET   run.googleapis.com/v2/projects/<project>/locations/<region>/operations/<id>
                                      until the operation is done
    GET   the service again           its image, its revision and its URL

No gcloud and no client library: the Python standard library. This process
reads no file of the runner: no credential file, no gcloud configuration,
no GOOGLE_* or CLOUDSDK_* variable, no proxy setting. It starts no other
program.

The image is named by digest: <location>-docker.pkg.dev/<project>/
<repository>/<image>@sha256:<64 hex digits>. A tag is refused: it can be
moved to another image after the one that was reviewed.

The OIDC request token is read from the environment and removed from it at
once; it goes to ACTIONS_ID_TOKEN_REQUEST_URL only. The OIDC token goes to
sts.googleapis.com only, the federated token to
iamcredentials.googleapis.com only, and the access token to
run.googleapis.com only. All of them stay in this process. No host is taken
from an argument, a variable or an answer: a redirect is an error, never
followed. The one thing taken from an answer is the ID of the operation,
which is checked and put in a path of run.googleapis.com. Plain http is
taken for 127.0.0.1 only, where the tests run a stand-in. Nothing secret is
printed: a message of a service is cut to printable ASCII and every token
is blanked in it.

The service is written with the etag it was read with: a change by someone
else between the read and the write fails the write. Nothing but the image
of one container, and the name of the revision when the service fixes one,
differs from what was read.

Prints sent=true once Cloud Run took the change (sent=maybe when the write
got no answer, a 5xx, a redirect or an answer that is not the one of a
change: it is not sent again), then url=<the service's
URL>, revision=<the ready revision> and state=done on stdout; progress goes
to stderr. Exit 0 done, 1 refused or failed, 2 usage.
Runs on the macOS system Python (3.9).
"""
import copy
import http.client
import json
import os
import re
import ssl
import sys
import time
import urllib.parse

# The addresses. No argument, variable or answer changes them.
STS_ORIGIN = "https://sts.googleapis.com"
IAM_ORIGIN = "https://iamcredentials.googleapis.com"
RUN_ORIGIN = "https://run.googleapis.com"

AGENT = "ci-helpers-gcp-deploy"
SCOPE = "https://www.googleapis.com/auth/cloud-platform"
SLACK = 300             # seconds the access token lives beyond wait
TIMEOUT = 60            # one read or write on a connection
TRIES = 4               # one request, when it gets no answer, a 429 or a 5xx
LIMIT = 4 << 20         # of an answer that is read
POLL_FIRST = 1          # seconds before the operation is first read
POLL_MAX = 10           # seconds between two reads of it
MIN_WAIT, MAX_WAIT = 30, 3000
NAMES = ("provider", "account", "project", "region", "service", "image", "container", "audience", "create", "wait")

PROJECT = r"[a-z][a-z0-9-]{4,28}[a-z0-9]"
# An ASCII host name or IPv4 address and an optional port. http.client would
# IDNA-encode a look-alike such as U+FF45 into another, real host name.
NETLOC_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9.-]{0,252}(:[0-9]{1,5})?")
PROVIDER_RE = re.compile(r"projects/[0-9]{1,20}/locations/global/workloadIdentityPools/[a-z0-9-]{4,32}"
                         r"/providers/[a-z0-9-]{4,32}")
ACCOUNT_RE = re.compile(rf"[a-z][a-z0-9-]{{4,28}}[a-z0-9]@{PROJECT}\.iam\.gserviceaccount\.com")
PROJECT_RE = re.compile(PROJECT)
REGION_RE = re.compile(r"[a-z]{2,20}-[a-z]{4,20}[0-9]{1,2}")
SERVICE_RE = re.compile(r"[a-z]([a-z0-9-]{0,47}[a-z0-9])?")
CONTAINER_RE = re.compile(r"[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?")
AUDIENCE_RE = re.compile(r"[\x21-\x7e]{1,512}")
PART = r"[a-z0-9]+(?:(?:\.|_|__|-+)[a-z0-9]+)*"
IMAGE_RE = re.compile(rf"[a-z]{{2,20}}(?:-[a-z]{{4,20}}[0-9]{{1,2}})?-docker\.pkg\.dev/{PROJECT}/{PART}(?:/{PART})+"
                      r"@sha256:[0-9a-f]{64}")
JWT_RE = re.compile(r"[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+")
TOKEN_RE = re.compile(r"[A-Za-z0-9._~+/=-]{1,8192}")
OPERATION_RE = r"projects/[a-z0-9-]{1,30}/locations/{region}/operations/[A-Za-z0-9_-]{1,128}"
REVISION_RE = re.compile(r"(?:projects/[a-z0-9-]{1,30}/locations/[a-z0-9-]{1,40}/services/[a-z0-9-]{1,49}/revisions/)?"
                         r"([a-z][a-z0-9-]{0,62})")
URL_RE = re.compile(r"https://[a-z0-9-]{1,63}(?:\.[a-z0-9-]{1,63}){0,6}\.run\.app")
LATEST = "TRAFFIC_TARGET_ALLOCATION_TYPE_LATEST"
# The fields of a Service that Cloud Run sets. They are not sent back.
OUTPUT_ONLY = ("uid", "generation", "createTime", "updateTime", "deleteTime", "expireTime", "creator", "lastModifier",
               "urls", "observedGeneration", "terminalCondition", "conditions", "latestReadyRevision",
               "latestCreatedRevision", "trafficStatuses", "uri", "satisfiesPzs", "threatDetectionEnabled",
               "reconciling")

hidden = []


class Failed(Exception):
    pass


class Unsure(Failed):
    """A write got no answer or a 5xx: Cloud Run may have taken it."""


def note(msg):
    print(msg, file=sys.stderr, flush=True)


def blank(text, values):
    """text with every value blanked, longest first, in each form a server
    may echo it: each character other than A-Z, a-z, 0-9 raw, percent-encoded
    in either hex case, JSON-escaped, or "+" for a space. A 401 to a form can
    hold key=S3cr%2Bt%2f, which a plain replace misses.
    """
    alts = []
    for value in sorted({v for v in values if v}, key=len, reverse=True):
        parts = []
        for c in value:
            if c.isascii() and c.isalnum():
                parts.append(c)
                continue
            forms = [re.escape(c), "".join(f"%(?i:{b:02x})" for b in c.encode())]
            if ord(c) < 0x10000:
                forms.append(f"\\\\u(?i:{ord(c):04x})")
            if c in '/"\\':
                forms.append("\\\\" + re.escape(c))
            if c == " ":
                forms.append("\\+")
            parts.append("(?:" + "|".join(forms) + ")")
        alts.append("".join(parts))
    return re.sub("|".join(alts), "***", text) if alts else text


def clean(text, limit=200):
    """Text for a message: no token, printable ASCII, cut short."""
    text = str(text)
    text = blank(text, hidden)
    return re.sub(r"[^\x20-\x7e]", "?", text)[:limit]


def secret(value):
    hidden.append(value)
    return value


# ------------------------------------------------------------- the settings
def check_provider(name):
    if not name:
        raise Failed("workload_identity_provider is empty; it is the name of the workload identity pool provider")
    if not PROVIDER_RE.fullmatch(name):
        raise Failed("workload_identity_provider is not the name of a provider: projects/<project number>/locations/"
                     "global/workloadIdentityPools/<pool>/providers/<provider>, with the project's number, not its "
                     "ID, and no //iam.googleapis.com/ in front")
    return name


def check_account(email):
    if not email:
        raise Failed("service_account is empty; it is the email of the service account this job acts as")
    if not ACCOUNT_RE.fullmatch(email):
        raise Failed("service_account is not the email of a service account "
                     "(<name>@<project>.iam.gserviceaccount.com). A key file, a unique ID or a default service "
                     "account of another domain is not taken.")
    return email


def check_project(project):
    if not PROJECT_RE.fullmatch(project):
        raise Failed("project is not a project ID: 6 to 30 lowercase letters, digits and hyphens, starting with a "
                     "letter. A project number or a name is not taken.")
    return project


def check_region(region):
    if not REGION_RE.fullmatch(region):
        raise Failed("region is not a Cloud Run region, such as us-central1 or europe-west4")
    return region


def check_service(service):
    if not service:
        raise Failed("service is empty; it is the name of the Cloud Run service")
    if not SERVICE_RE.fullmatch(service):
        raise Failed("service is not a Cloud Run service name: up to 49 lowercase letters, digits and hyphens, "
                     "starting with a letter and not ending with a hyphen. A URL or a resource name is not taken.")
    return service


def check_image(image):
    if not image:
        raise Failed("image is empty; it is an image in Artifact Registry, named by digest")
    if "@" not in image:
        raise Failed("image is not named by digest. A tag can be moved to another image after the one that was "
                     "reviewed: name it <location>-docker.pkg.dev/<project>/<repository>/<image>@sha256:<digest>, "
                     "with the digest the push printed.")
    front = image.split("@", 1)[0]
    if ":" in front and "://" not in front:
        raise Failed("image holds a tag or a port in front of its digest. Name it by the digest alone: "
                     "<location>-docker.pkg.dev/<project>/<repository>/<image>@sha256:<digest>.")
    if len(image) > 512 or not IMAGE_RE.fullmatch(image):
        raise Failed("image is not an image of Artifact Registry named by digest: "
                     "<location>-docker.pkg.dev/<project>/<repository>/<image>@sha256:<64 hex digits>. "
                     "Another registry, a scheme in front or a digest that is not sha256 is not taken.")
    return image


def check_container(name):
    if name and not CONTAINER_RE.fullmatch(name):
        raise Failed("container is not the name of a container: up to 63 lowercase letters, digits and hyphens, "
                     "with a letter or a digit at each end")
    return name


def check_audience(audience, provider):
    """The audience of the OIDC token. Empty: the one a provider takes by default."""
    if not audience:
        return f"https://iam.googleapis.com/{provider}"
    if not AUDIENCE_RE.fullmatch(audience):
        raise Failed("audience is not one line of up to 512 printable ASCII characters with no space")
    return audience


def check_create(value):
    if value not in ("true", "false"):
        raise Failed("create must be true or false")
    return value == "true"


def check_wait(value):
    if not re.fullmatch(r"[0-9]{1,4}", value) or not MIN_WAIT <= int(value) <= MAX_WAIT:
        raise Failed(f"wait_seconds must be a whole number from {MIN_WAIT} to {MAX_WAIT}")
    return int(value)


def settings(args):
    """The settings, checked. Returns a dict."""
    provider = check_provider(args["provider"])
    cfg = {
        "provider": provider,
        "account": check_account(args["account"]),
        "project": check_project(args["project"]),
        "region": check_region(args["region"]),
        "service": check_service(args["service"]),
        "image": check_image(args["image"]),
        "container": check_container(args["container"]),
        "audience": check_audience(args["audience"], provider),
        "create": check_create(args["create"]),
        "wait": check_wait(args["wait"]),
    }
    cfg["parent"] = f"projects/{cfg['project']}/locations/{cfg['region']}"
    cfg["name"] = f"{cfg['parent']}/services/{cfg['service']}"
    return cfg


# ----------------------------------------------------------------- requests
class Origin:
    """One host, one connection, no redirect."""

    def __init__(self, origin):
        try:
            parts = urllib.parse.urlsplit(origin)
            port = parts.port
        except ValueError:
            raise Failed("an address is not https://<host>")
        plain = parts.scheme == "http" and parts.hostname == "127.0.0.1"
        if (parts.scheme != "https" and not plain) or not parts.hostname or not NETLOC_RE.fullmatch(parts.netloc) \
                or port == 0 or parts.username or parts.password \
                or parts.fragment:
            raise Failed("an address is not https://<host>")
        self.plain = plain
        self.host = parts.hostname
        self.port = port
        self.name = parts.hostname if port is None else f"{parts.hostname}:{port}"
        self.path = parts.path
        self.query = parts.query
        self.conn = None

    def connect(self):
        if self.plain:
            return http.client.HTTPConnection(self.host, self.port, timeout=TIMEOUT)
        return http.client.HTTPSConnection(self.host, self.port, timeout=TIMEOUT, context=ssl.create_default_context())

    def close(self):
        if self.conn is not None:
            try:
                self.conn.close()
            except OSError:
                pass
            self.conn = None

    def once(self, method, target, headers, body):
        if self.conn is None:
            self.conn = self.connect()
        self.conn.request(method, target, body=body, headers=headers)
        answer = self.conn.getresponse()
        data = answer.read(LIMIT + 1)
        if len(data) > LIMIT:
            self.close()
            raise Failed(f"{method}: an answer of more than {LIMIT} bytes")
        return answer.status, data

    def call(self, what, method, target, make_headers, body=None, write=False):
        """One request, tried again when it gets no answer, a 429 or a 5xx.

        make_headers() is called for each try. body is bytes. Returns
        (status, data). A redirect raises Failed. A write is tried again on
        a 429 only: after no answer, a 5xx, a redirect or an answer that is
        too long it may have been taken, so it raises Unsure.
        """
        maybe = " It is not sent again: Cloud Run may have taken it"
        if write:  # a fresh connection: a kept one the server dropped would make it Unsure unsent
            self.close()
        attempt = 0
        while True:
            attempt += 1
            wait = min(2 ** (attempt - 1), 8)
            try:
                headers = dict(make_headers())
                headers["Host"] = self.name
                headers["User-Agent"] = AGENT
                headers["Accept"] = "application/json"
                if body is not None:
                    headers["Content-Type"] = "application/json"
                    headers["Content-Length"] = str(len(body))
                try:
                    status, data = self.once(method, target, headers, body)
                except Failed as exc:  # an answer that is too long
                    if write:
                        raise Unsure(f"{what}: {exc}.{maybe}")
                    raise
            except (OSError, http.client.HTTPException) as exc:
                self.close()
                if write:
                    raise Unsure(f"{what}: no answer ({clean(type(exc).__name__)}: {clean(exc)}).{maybe}")
                if attempt >= TRIES:
                    raise Failed(f"{what}: no answer ({clean(type(exc).__name__)}: {clean(exc)})")
                note(f"{what}: no answer, trying again")
                time.sleep(wait)
                continue
            if status >= 500 or status == 429:
                self.close()
                if write and status != 429:
                    raise Unsure(f"{what}: answered {status}{message(data)}.{maybe}")
                if attempt >= TRIES:
                    raise Failed(f"{what}: answered {status}{message(data)}")
                note(f"{what}: answered {status}, trying again")
                time.sleep(wait)
                continue
            if 300 <= status < 400:
                self.close()
                if write:
                    raise Unsure(f"{what}: answered a redirect ({status}). It is not followed.{maybe}")
                raise Failed(f"{what}: answered a redirect ({status}). It is not followed.")
            return status, data


def parsed(data):
    """A JSON object answer; None when it is not one."""
    try:
        value = json.loads(data.decode("utf-8"))
    except (ValueError, UnicodeDecodeError, RecursionError):
        return None
    return value if isinstance(value, dict) else None


def message(data):
    """The status and the message of an error answer, for a log line."""
    value = parsed(data) or {}
    error = value.get("error")
    if isinstance(error, dict):
        code, text = error.get("status", ""), error.get("message", "")
    else:  # the token endpoint answers as OAuth does
        code, text = error or "", value.get("error_description", "")
    if not isinstance(code, str) or not isinstance(text, str):
        return ""
    if code or text:
        return f": {clean(code)}{' - ' if code and text else ''}{clean(text, 400).rstrip('. ')}"
    return ""


def quote(text):
    return urllib.parse.quote(text, safe="")


def to_json(value):
    return json.dumps(value, separators=(",", ":")).encode("utf-8")


# -------------------------------------------------------------- credentials
def web_identity_token(url, request_token, audience):
    """The job's OIDC token for Google Cloud, from the address the runner gives."""
    origin = Origin(url)
    if not origin.path.startswith("/"):
        raise Failed("an address is not https://<host>")
    query = origin.query + ("&" if origin.query else "") + "audience=" + quote(audience)

    def make_headers():
        return {"Authorization": f"bearer {request_token}"}

    try:
        status, data = origin.call("asking GitHub for the OIDC token", "GET", f"{origin.path}?{query}", make_headers)
    finally:
        origin.close()
    if status != 200:
        raise Failed(f"asking GitHub for the OIDC token: answered {status}. The job that calls this workflow "
                     "must grant `id-token: write`.")
    value = (parsed(data) or {}).get("value")
    if not isinstance(value, str) or not JWT_RE.fullmatch(value):
        raise Failed("asking GitHub for the OIDC token: the answer holds no token")
    return secret(value)


def federated_token(cfg, web_token):
    """A federated token for the OIDC token, from the Security Token Service."""
    origin = Origin(STS_ORIGIN)
    body = to_json({
        "grantType": "urn:ietf:params:oauth:grant-type:token-exchange",
        "audience": f"//iam.googleapis.com/{cfg['provider']}",
        "scope": SCOPE,
        "requestedTokenType": "urn:ietf:params:oauth:token-type:access_token",
        "subjectTokenType": "urn:ietf:params:oauth:token-type:jwt",
        "subjectToken": web_token,
    })
    try:
        status, data = origin.call("exchanging the OIDC token", "POST", "/v1/token", dict, body=body)
    finally:
        origin.close()
    if status != 200:
        raise Failed(f"exchanging the OIDC token: Google answered {status}{message(data)}. The provider must be a "
                     "GitHub OIDC provider (issuer https://token.actions.githubusercontent.com) whose audience and "
                     "attribute condition take this repository's token.")
    value = (parsed(data) or {}).get("access_token")
    if not isinstance(value, str) or not TOKEN_RE.fullmatch(value):
        raise Failed("exchanging the OIDC token: the answer holds no token")
    return secret(value)


def access_token(cfg, federated):
    """An access token of the service account. Returns {"token", "until"}."""
    origin = Origin(IAM_ORIGIN)
    life = cfg["wait"] + SLACK
    body = to_json({"scope": [SCOPE], "lifetime": f"{life}s"})
    target = f"/v1/projects/-/serviceAccounts/{quote(cfg['account'])}:generateAccessToken"

    def make_headers():
        return {"Authorization": f"Bearer {federated}"}

    try:
        asked = time.monotonic()
        status, data = origin.call("acting as the service account", "POST", target, make_headers, body=body)
    finally:
        origin.close()
    if status != 200:
        raise Failed(f"acting as the service account: Google answered {status}{message(data)}. The principal of "
                     "this repository in the workload identity pool needs roles/iam.workloadIdentityUser on "
                     f"{cfg['account']}, and the IAM Service Account Credentials API must be enabled.")
    value = (parsed(data) or {}).get("accessToken")
    if not isinstance(value, str) or not TOKEN_RE.fullmatch(value):
        raise Failed("acting as the service account: the answer holds no token")
    return {"token": secret(value), "until": asked + life - 60, "life": life}


# ------------------------------------------------------------------- deploy
class Run:
    """Requests to the Cloud Run Admin API with the service account's token."""

    def __init__(self, cfg, creds):
        self.origin = Origin(RUN_ORIGIN)
        self.cfg = cfg
        self.creds = creds

    def call(self, what, method, target, body=None):
        """Returns (status, the JSON object of the answer or None)."""
        def make_headers():
            if time.monotonic() > self.creds["until"]:
                raise Failed(f"{what}: the access token is {(self.creds['life'] - 60) // 60} minutes old and is "
                             "not renewed")
            return {"Authorization": f"Bearer {self.creds['token']}"}

        status, data = self.origin.call(what, method, target, make_headers,
                                        body=None if body is None else to_json(body), write=method != "GET")
        write = method != "GET"
        if status == 200:
            value = parsed(data)
            if value is None and write:
                raise Unsure(f"{what}: the answer is not a JSON object. Cloud Run answered 200 and may have taken it")
            if value is None:
                raise Failed(f"{what}: the answer is not a JSON object")
            return status, value
        if status < 300 and write:
            raise Unsure(f"{what}: Cloud Run answered {status}{message(data)}, not 200. It may have taken it")
        if status == 404:
            return status, None
        cfg = self.cfg
        if status in (401, 403):
            raise Failed(f"{what}: Cloud Run answered {status}{message(data)}. {cfg['account']} needs "
                         "roles/run.developer in the project (run.services.get, run.services.update and "
                         "run.operations.get; run.services.create with create), roles/iam.serviceAccountUser on the "
                         "service account the service runs as, and the Cloud Run Admin API must be enabled in the "
                         "project.")
        if status == 409:
            raise Failed(f"{what}: Cloud Run answered 409{message(data)}. The service changed between the read "
                         "and the write, or another change to it is running. Nothing was written by this request; "
                         "run the deploy again.")
        raise Failed(f"{what}: Cloud Run answered {status}{message(data)}")

    def close(self):
        self.origin.close()


def container_of(service, cfg):
    """The index of the container that gets the image."""
    template = service.get("template")
    containers = template.get("containers") if isinstance(template, dict) else None
    if not isinstance(containers, list) or not containers or not all(isinstance(c, dict) for c in containers):
        raise Failed("reading the service: the answer names no container")
    if cfg["container"]:
        found = [i for i, c in enumerate(containers) if c.get("name") == cfg["container"]]
        if len(found) != 1:
            raise Failed(f"the service has no container named '{cfg['container']}'. It has: "
                         f"{clean(', '.join(str(c.get('name', '')) for c in containers))}")
        return found[0]
    if len(containers) != 1:
        raise Failed(f"the service has {len(containers)} containers "
                     f"({clean(', '.join(str(c.get('name', '')) for c in containers))}); name the one that gets "
                     "the image with `container`")
    return 0


def changed(service, cfg):
    """The service as it was read, with the image of one container replaced."""
    index = container_of(service, cfg)
    if not isinstance(service.get("etag"), str) or not service["etag"]:
        raise Failed("reading the service: the answer holds no etag. Without it a change made by someone else "
                     "between the read and the write would be overwritten; nothing was written.")
    body = {key: copy.deepcopy(value) for key, value in service.items() if key not in OUTPUT_ONLY}
    body["name"] = cfg["name"]
    # A revision name the service fixes is the one that exists: Cloud Run
    # names the new revision.
    body["template"].pop("revision", None)
    body["template"]["containers"][index]["image"] = cfg["image"]
    return body


def operation_of(value, cfg, what):
    """The name of the operation an answer starts; None when it is done."""
    name = value.get("name")
    if not isinstance(name, str) or not re.fullmatch(OPERATION_RE.replace("{region}", re.escape(cfg["region"])), name):
        raise Failed(f"{what}: the answer names no operation of {cfg['region']}")
    failed(value, what)
    return None if value.get("done") is True else name


def failed(value, what):
    """Raises when an operation ended with an error."""
    error = value.get("error")
    if error:
        text = message(to_json({"error": error})) if isinstance(error, dict) else ""
        raise Failed(f"{what}: Cloud Run did not roll the revision out{text or ': the operation ended with an error'}. "
                     "The service keeps serving the revision it served before, unless its traffic says otherwise.")


def wait_for(run, cfg, name, what):
    """Reads the operation until it is done or wait is over."""
    until = time.monotonic() + cfg["wait"]
    pause = POLL_FIRST
    while True:
        if time.monotonic() + pause > until:
            raise Failed(f"{what}: Cloud Run did not finish in {cfg['wait']} seconds (wait_seconds). The change "
                         "was sent and Cloud Run goes on with it; this job stops watching.")
        time.sleep(pause)
        pause = min(pause * 2, POLL_MAX) if pause else 0
        status, value = run.call("reading the operation", "GET", f"/v2/{name}")
        if status == 404:
            raise Failed("reading the operation: Cloud Run answered 404 for the operation it started")
        failed(value, what)
        if value.get("done") is True:
            return
        note("Cloud Run is rolling the revision out.")


def result(service, cfg, index):
    """(url, revision) of the service after the change, checked."""
    containers = service.get("template", {}).get("containers") if isinstance(service.get("template"), dict) else None
    if not isinstance(containers, list) or len(containers) <= index or not isinstance(containers[index], dict) \
            or containers[index].get("image") != cfg["image"]:
        raise Failed("the service does not name the image after the change: something else wrote it since")
    ready, created = service.get("latestReadyRevision"), service.get("latestCreatedRevision")
    found = REVISION_RE.fullmatch(ready) if isinstance(ready, str) else None
    if not found or ready != created:
        raise Failed("Cloud Run finished and the newest revision is not ready. The service keeps serving the "
                     "revision it served before; read the revision's logs.")
    uri = service.get("uri")
    url = uri if isinstance(uri, str) and URL_RE.fullmatch(uri) else ""
    traffic = service.get("traffic")
    if isinstance(traffic, list) and traffic and not any(
            isinstance(t, dict) and t.get("type") == LATEST and t.get("percent") for t in traffic):
        note(f"::warning::The revision {found.group(1)} is ready and gets no traffic: the service's traffic names "
             "revisions, not the latest one. Move the traffic to it in Cloud Run.")
    return url, found.group(1)


def deploy(args):
    request_token = secret(os.environ.pop("ACTIONS_ID_TOKEN_REQUEST_TOKEN", ""))
    request_url = os.environ.pop("ACTIONS_ID_TOKEN_REQUEST_URL", "")
    cfg = settings(args)
    if not re.fullmatch(r"[\x21-\x7e]+", request_token) or not request_url:
        raise Failed("the job has no OIDC request token. The job that calls this workflow must grant "
                     "`id-token: write`.")
    web_token = web_identity_token(request_url, request_token, cfg["audience"])
    creds = access_token(cfg, federated_token(cfg, web_token))
    note(f"Acting as {cfg['account']} for {creds['life']} seconds.")
    run = Run(cfg, creds)
    target = f"/v2/{cfg['name']}"
    try:
        status, service = run.call("reading the service", "GET", target)
        if status == 404:
            if not cfg["create"]:
                raise Failed(f"there is no service '{cfg['service']}' in {cfg['parent']}, or "
                             f"{cfg['account']} may not read it. Create the service first, or set `create` to "
                             "true for a service of one container with Cloud Run's defaults.")
            index, what = 0, "creating the service"
            container = {"image": cfg["image"]}
            if cfg["container"]:
                container["name"] = cfg["container"]
            method, address, body = "POST", f"/v2/{cfg['parent']}/services?serviceId={quote(cfg['service'])}", \
                {"template": {"containers": [container]}}
        else:
            index, what = container_of(service, cfg), "changing the service"
            method, address, body = "PATCH", target, changed(service, cfg)
        try:
            status, started = run.call(what, method, address, body=body)
        except Unsure:
            print("sent=maybe", flush=True)
            raise
        if status == 404 and service is not None:
            raise Failed(f"{what}: Cloud Run answered 404. The service was there a moment ago: something "
                         "deleted it. Nothing was written.")
        if status == 404:
            raise Failed(f"{what}: Cloud Run answered 404. The project '{cfg['project']}' or the region "
                         f"'{cfg['region']}' is not one {cfg['account']} reaches.")
        print("sent=true", flush=True)
        name = operation_of(started, cfg, what)
        if name is not None:
            wait_for(run, cfg, name, what)
        status, service = run.call("reading the service", "GET", target)
        if status == 404:
            raise Failed("reading the service: Cloud Run answered 404 after the change")
        url, revision = result(service, cfg, index)
    finally:
        run.close()
    note(f"{cfg['name']} runs {cfg['image']} as revision {revision}.")
    print(f"url={url}")
    print(f"revision={revision}")
    print("state=done")
    return 0


def main(argv):
    usage = ("usage: gcp_run.py check NAME=value ... | deploy NAME=value ...\n"
             f"       NAME: {', '.join(NAMES)}, each once")
    try:
        if len(argv) != 2 + len(NAMES) or argv[1] not in ("check", "deploy"):
            print(usage, file=sys.stderr)
            return 2
        args = dict(item.split("=", 1) for item in argv[2:] if "=" in item)
        if sorted(args) != sorted(NAMES):
            print(usage, file=sys.stderr)
            return 2
        if argv[1] == "deploy":
            return deploy(args)
        cfg = settings(args)
    except Failed as exc:
        print(f"::error::gcp_run: {clean(exc, 900)}", file=sys.stderr)
        return 1
    except Exception as exc:  # no traceback: its text could hold what clean() blanks
        print(f"::error::gcp_run: stopped on {clean(type(exc).__name__)}: {clean(exc)}", file=sys.stderr)
        return 1
    print(f"target={cfg['name']}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
