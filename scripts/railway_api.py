#!/usr/bin/env python3
"""Point a Railway service at a container image named by digest, and check the settings first.

    /usr/bin/python3 -I railway_api.py check NAME=value ...
    env RAILWAY_TOKEN=... /usr/bin/python3 -I railway_api.py deploy NAME=value ...

    NAME is project, environment, service, image, token_kind and wait; each
    is given once.

check    The settings. Nothing is read and nothing is contacted. Prints
         target=<project>/<environment>/<service>.
deploy   The checks, then these POSTs to backboard.railway.com/graphql/v2,
         Railway's public GraphQL API:

    query    serviceInstance(serviceId, environmentId)
                                  the service in the environment: its
                                  project and its source
    mutation serviceInstanceUpdate(serviceId, environmentId,
                                   input: {source: {image}})
                                  the image, when the service names
                                  another one
    query    serviceInstance      again: the source names the image now,
                                  and numReplicas and region are unchanged
    mutation serviceInstanceDeployV2(serviceId, environmentId)
                                  a deployment of the service; its ID
    query    deployment(id)       until it is SUCCESS, failed or wait is
                                  over

No Railway CLI: the CLI uploads the repository and builds it on Railway.
Here nothing is built or uploaded; the image is the caller's, already in a
registry. The Python standard library only.

The token is read from RAILWAY_TOKEN and removed from the environment at
once. It goes to backboard.railway.com only, in the header its kind takes:
Project-Access-Token for a project token (token_kind=project), Authorization:
Bearer for an account or workspace token (token_kind=account). No host is
taken from an argument, a variable or an answer: a redirect is an error,
never followed. The one thing taken from an answer and sent back is the ID
of the deployment, checked first. Plain http is taken for 127.0.0.1 only,
where the tests run a stand-in. Nothing secret is printed: a message of the
API is cut to printable ASCII and the token is blanked in it.

A read is tried again on no answer, a 429 or a 5xx. The image update names
its value, so it is tried again the same way; when its last try gets no
clear answer the service is read, and a source that names the image counts
as the update. The deployment is not tried again after no answer, a 5xx, a
GraphQL error or a redirect: Railway may have started it, and the process prints
unsure=deploy. It prints sent=true once Railway answered the deployment's
ID, then deployment=<id>, url=<the service's URL or empty> and state=done
on stdout; progress goes to stderr. Exit 0 done, 1 refused or failed, 2
usage. Runs on the macOS system Python (3.9).
"""
import http.client
import json
import os
import re
import ssl
import sys
import time
import urllib.parse

# The address. No argument, variable or answer changes it.
API_ORIGIN = "https://backboard.railway.com"
API_PATH = "/graphql/v2"

AGENT = "ci-helpers-railway-deploy"
TIMEOUT = 60            # one read or write on a connection
TRIES = 4               # one request, when it gets no answer, a 429 or a 5xx
LIMIT = 1 << 20         # of an answer that is read
POLL_FIRST = 2          # seconds before the deployment is first read
POLL_MAX = 10           # seconds between two reads of it
MIN_WAIT, MAX_WAIT = 30, 3000
NAMES = ("project", "environment", "service", "image", "token_kind", "wait")

# An ASCII host name or IPv4 address and an optional port. http.client would
# IDNA-encode a look-alike such as U+FF45 into another, real host name.
NETLOC_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9.-]{0,252}(:[0-9]{1,5})?")
ID_RE = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")
PART = r"[a-z0-9]+(?:(?:\.|_|__|-+)[a-z0-9]+)*"
HOST = r"(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}(?::[0-9]{1,5})?"
IMAGE_RE = re.compile(rf"(?:{HOST}/)?{PART}(?:/{PART})*@sha256:[0-9a-f]{{64}}")
TOKEN_RE = re.compile(r"[\x21-\x7e]{8,512}")
DEPLOYMENT_RE = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")
DOMAIN_RE = re.compile(r"[a-z0-9-]{1,63}(?:\.[a-z0-9-]{1,63}){1,6}")
DONE = ("SUCCESS", "SLEEPING")
FAILED = ("FAILED", "CRASHED", "REMOVED", "REMOVING", "SKIPPED")

READ = ("query ($s: String!, $e: String!) { serviceInstance(serviceId: $s, environmentId: $e) "
        "{ serviceId environmentId numReplicas region source { image repo } service { projectId } } }")
UPDATE = ("mutation ($s: String!, $e: String!, $i: String!) { serviceInstanceUpdate(serviceId: $s, "
          "environmentId: $e, input: { source: { image: $i } }) }")
DEPLOY = "mutation ($s: String!, $e: String!) { serviceInstanceDeployV2(serviceId: $s, environmentId: $e) }"
STATUS = "query ($d: String!) { deployment(id: $d) { id status staticUrl } }"

hidden = []


class Failed(Exception):
    pass


class Unsure(Failed):
    """A write got no clear answer: Railway may have taken it."""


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
def check_id(name, value):
    if not value:
        raise Failed(f"{name} is empty; it is the ID of the Railway {name}, a UUID (Settings, or Cmd+K "
                     "and 'Copy ... ID' in the dashboard)")
    if not ID_RE.fullmatch(value):
        raise Failed(f"{name} is not a Railway ID: a lowercase UUID such as "
                     "01234567-89ab-cdef-0123-456789abcdef. A name or a URL is not taken.")
    return value


def check_image(image):
    if not image:
        raise Failed("image is empty; it is a container image named by digest")
    if "@" not in image:
        raise Failed("image is not named by digest. A tag can be moved to another image after the one that was "
                     "reviewed: name it <registry>/<repository>@sha256:<digest>, with the digest the push printed.")
    front = image.split("@", 1)[0]
    last = front.rsplit("/", 1)[-1]
    if ":" in last:
        raise Failed("image holds a tag in front of its digest. Name it by the digest alone: "
                     "<registry>/<repository>@sha256:<digest>.")
    if len(image) > 512 or not IMAGE_RE.fullmatch(image):
        raise Failed("image is not a container image named by digest: [<registry>/]<repository>@sha256:<64 hex "
                     "digits>, in lowercase. A scheme in front or a digest that is not sha256 is not taken.")
    return image


def check_kind(value):
    if value not in ("project", "account"):
        raise Failed("token_kind must be project (a project token, sent as Project-Access-Token) or account (an "
                     "account or workspace token, sent as Authorization: Bearer)")
    return value


def check_wait(value):
    if not re.fullmatch(r"[0-9]{1,4}", value) or not MIN_WAIT <= int(value) <= MAX_WAIT:
        raise Failed(f"wait_seconds must be a whole number from {MIN_WAIT} to {MAX_WAIT}")
    return int(value)


def settings(args):
    """The settings, checked. Returns a dict."""
    cfg = {
        "project": check_id("project", args["project"]),
        "environment": check_id("environment", args["environment"]),
        "service": check_id("service", args["service"]),
        "image": check_image(args["image"]),
        "kind": check_kind(args["token_kind"]),
        "wait": check_wait(args["wait"]),
    }
    cfg["target"] = f"{cfg['project']}/{cfg['environment']}/{cfg['service']}"
    return cfg


# ----------------------------------------------------------------- requests
class Api:
    """One host, one connection, no redirect, one token."""

    def __init__(self, kind):
        try:
            parts = urllib.parse.urlsplit(API_ORIGIN)
            port = parts.port
        except ValueError:
            raise Failed("the address is not https://<host>")
        plain = parts.scheme == "http" and parts.hostname == "127.0.0.1"
        if (parts.scheme != "https" and not plain) or not parts.hostname or not NETLOC_RE.fullmatch(parts.netloc) \
                or port == 0 or parts.username or parts.password \
                or parts.path or parts.query or parts.fragment:
            raise Failed("the address is not https://<host>")
        self.plain = plain
        self.host = parts.hostname
        self.port = port
        self.name = parts.hostname if port is None else f"{parts.hostname}:{port}"
        self.token = ""
        self.kind = kind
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

    def headers(self, body):
        headers = {"Host": self.name, "User-Agent": AGENT, "Accept": "application/json",
                   "Content-Type": "application/json", "Content-Length": str(len(body))}
        if self.kind == "project":
            headers["Project-Access-Token"] = self.token
        else:
            headers["Authorization"] = f"Bearer {self.token}"
        return headers

    def once(self, body):
        if self.conn is None:
            self.conn = self.connect()
        self.conn.request("POST", API_PATH, body=body, headers=self.headers(body))
        answer = self.conn.getresponse()
        data = answer.read(LIMIT + 1)
        if len(data) > LIMIT:
            self.close()
            raise OverflowError(f"an answer of more than {LIMIT} bytes")
        return answer.status, data

    def call(self, what, query, variables, write=False, retry=True):
        """One GraphQL request. Returns the `data` object of the answer.

        A read, and a write with retry, is tried again on no answer, a 429 or
        a 5xx. A write without retry is tried again on a 429 only. A write
        whose last try got no clear answer (no answer, a 5xx, a redirect, an
        answer that is too long or not JSON) raises Unsure. A GraphQL error
        raises Failed, or Unsure for a write without retry.
        """
        body = json.dumps({"query": query, "variables": variables}, separators=(",", ":")).encode("utf-8")
        maybe = " Railway may have taken it"
        if write:  # a fresh connection: a kept one the server dropped would make it Unsure unsent
            self.close()
        attempt = 0
        while True:
            attempt += 1
            wait = min(2 ** (attempt - 1), 8)
            again = retry and attempt < TRIES
            try:
                status, data = self.once(body)
            except (OSError, http.client.HTTPException, OverflowError) as exc:
                self.close()
                text = f"no answer ({clean(type(exc).__name__)}: {clean(exc)})"
                if isinstance(exc, ConnectionRefusedError) and attempt < TRIES:
                    again = True  # nothing was sent
                if not again:
                    if write and not isinstance(exc, ConnectionRefusedError):
                        raise Unsure(f"{what}: {text}.{maybe}")
                    raise Failed(f"{what}: {text}")
                note(f"{what}: no answer, trying again")
                time.sleep(wait)
                continue
            if status >= 500 or status == 429:
                self.close()
                if status == 429 and attempt < TRIES:
                    again = True
                if not again:
                    if write and status != 429:
                        raise Unsure(f"{what}: answered {status}.{maybe}")
                    raise Failed(f"{what}: answered {status}")
                note(f"{what}: answered {status}, trying again")
                time.sleep(wait)
                continue
            if 300 <= status < 400:
                self.close()
                if write:
                    raise Unsure(f"{what}: answered a redirect ({status}). It is not followed.{maybe}")
                raise Failed(f"{what}: answered a redirect ({status}). It is not followed.")
            break
        value = parsed(data)
        if status in (401, 403):
            raise Failed(f"{what}: Railway answered {status}{errors(value)}. The token is not valid, or it is a "
                         f"{'project' if self.kind == 'project' else 'account or workspace'} token where "
                         "token_kind says otherwise, or it may not reach this service.")
        if value is None:
            if write and not 400 <= status < 500:
                raise Unsure(f"{what}: Railway answered {status} and no JSON object.{maybe}")
            raise Failed(f"{what}: Railway answered {status} and no JSON object")
        if value.get("errors"):
            # Railway answers an internal error as a GraphQL error too. A write
            # that is not sent again cannot tell it from a refusal.
            if write and not retry:
                raise Unsure(f"{what}: Railway answered an error{errors(value)}.{maybe}")
            raise Failed(f"{what}: Railway refused it{errors(value)}")
        if status != 200 or not isinstance(value.get("data"), dict):
            if write:
                raise Unsure(f"{what}: Railway answered {status} with no data.{maybe}")
            raise Failed(f"{what}: Railway answered {status} with no data")
        return value["data"]


def parsed(data):
    """A JSON object answer; None when it is not one."""
    try:
        value = json.loads(data.decode("utf-8"))
    except (ValueError, UnicodeDecodeError, RecursionError):
        return None
    return value if isinstance(value, dict) else None


def errors(value):
    """The messages of a GraphQL error answer, for a log line."""
    found = (value or {}).get("errors")
    if not isinstance(found, list):
        return ""
    texts = [clean(e.get("message", ""), 300) for e in found[:3] if isinstance(e, dict) and isinstance(e.get("message"), str)]
    return f": {'; '.join(texts)}" if texts else ""


# ------------------------------------------------------------------- deploy
def read_instance(api, cfg):
    """The service in the environment, checked. Returns its source image and its replica settings."""
    data = api.call("reading the service", READ, {"s": cfg["service"], "e": cfg["environment"]})
    inst = data.get("serviceInstance")
    if not isinstance(inst, dict):
        raise Failed(f"there is no service {cfg['service']} in the environment {cfg['environment']}, or the token "
                     "may not read it")
    if inst.get("serviceId") != cfg["service"] or inst.get("environmentId") != cfg["environment"]:
        raise Failed("reading the service: the answer names another service or environment")
    service = inst.get("service")
    if not isinstance(service, dict) or service.get("projectId") != cfg["project"]:
        raise Failed(f"the service {cfg['service']} is not in the project {cfg['project']}. Nothing was written.")
    source = inst.get("source")
    if source is not None and not isinstance(source, dict):
        raise Failed("reading the service: its source is not an object")
    source = source or {}
    if source.get("repo"):
        raise Failed("the service builds from a GitHub repository. Pointing it at an image would replace that "
                     "source; change it to an image service in Railway first, or deploy it another way. Nothing "
                     "was written.")
    image = source.get("image")
    return (image if isinstance(image, str) else ""), scale(inst)


def scale(inst):
    """The replica settings a read shows, as text: numReplicas and region."""
    replicas, region = inst.get("numReplicas"), inst.get("region")
    if replicas is not None and (isinstance(replicas, bool) or not isinstance(replicas, int)):
        raise Failed("reading the service: numReplicas is not a number")
    if region is not None and (not isinstance(region, str) or not re.fullmatch(r"[a-z0-9-]{1,64}", region)):
        raise Failed("reading the service: region is not a region name")
    return f"numReplicas={'none' if replicas is None else replicas} region={region or 'none'}"


def set_image(api, cfg, before):
    """Writes the image to the service's source; checks it was taken and left the replicas as they were.

    One report says an update that names only the source set the replicas
    back to 1. A deployment would then run with fewer replicas, so none is
    started.
    """
    try:
        data = api.call("setting the image", UPDATE, {"s": cfg["service"], "e": cfg["environment"], "i": cfg["image"]},
                        write=True)
        if data.get("serviceInstanceUpdate") is not True:
            raise Unsure("setting the image: Railway did not answer true. It may have taken it")
    except Unsure as exc:
        note(f"{clean(exc, 400)}. Reading the service to see.")
        try:
            image, after = read_instance(api, cfg)
        except Failed:
            image, after = "", before
        if image != cfg["image"]:
            print("unsure=update", flush=True)
            raise
    else:
        image, after = read_instance(api, cfg)
        if image != cfg["image"]:
            raise Failed("Railway took the image and the service names another one: something else wrote it since")
    if after != before:
        raise Failed(f"writing the image changed the replicas: {before} before, {after} now. No deployment was "
                     "started; restore them in Railway, then run the deploy again.")


def wait_for(api, cfg, deployment):
    """Reads the deployment until it is done, failed or wait is over. Returns its static URL."""
    until = time.monotonic() + cfg["wait"]
    pause = POLL_FIRST
    last = ""
    while True:
        if time.monotonic() + pause > until:
            raise Failed(f"the deployment {deployment} was not done in {cfg['wait']} seconds (wait_seconds); it was "
                         f"{last or 'not read yet'}. Railway goes on with it; this job stops watching.")
        time.sleep(pause)
        pause = min(pause * 2, POLL_MAX)
        data = api.call("reading the deployment", STATUS, {"d": deployment})
        dep = data.get("deployment")
        if not isinstance(dep, dict) or dep.get("id") != deployment:
            raise Failed(f"reading the deployment: Railway answered no deployment {deployment}")
        status = dep.get("status")
        if not isinstance(status, str) or not re.fullmatch(r"[A-Z_]{1,32}", status):
            raise Failed("reading the deployment: the answer holds no status")
        if status in DONE:
            domain = dep.get("staticUrl")
            return f"https://{domain}" if isinstance(domain, str) and DOMAIN_RE.fullmatch(domain) else ""
        if status in FAILED:
            raise Failed(f"the deployment {deployment} is {status}. Read its logs in Railway; the service keeps "
                         "serving what it served before, unless the old deployment was removed.")
        if status != last:
            note(f"The deployment is {status}.")
        last = status


def deploy(args):
    token = secret(os.environ.pop("RAILWAY_TOKEN", ""))
    cfg = settings(args)
    if not TOKEN_RE.fullmatch(token):
        raise Failed("there is no Railway token, or it holds white space or a character that is not ASCII. Pass "
                     "it as the railway_token secret.")
    api = Api(cfg["kind"])
    api.token = token
    try:
        current, before = read_instance(api, cfg)
        if current == cfg["image"]:
            note("The service names the image already; it is deployed again.")
        else:
            set_image(api, cfg, before)
        try:
            data = api.call("starting the deployment", DEPLOY, {"s": cfg["service"], "e": cfg["environment"]},
                            write=True, retry=False)
        except Unsure:
            print("unsure=deploy", flush=True)
            raise
        deployment = data.get("serviceInstanceDeployV2")
        if not isinstance(deployment, str) or not DEPLOYMENT_RE.fullmatch(deployment):
            print("unsure=deploy", flush=True)
            raise Unsure("starting the deployment: Railway answered no deployment ID. It may have started one")
        print("sent=true", flush=True)
        print(f"deployment={deployment}", flush=True)
        url = wait_for(api, cfg, deployment)
    finally:
        api.close()
    note(f"{cfg['target']} runs {cfg['image']} as deployment {deployment}.")
    print(f"url={url}")
    print("state=done")
    return 0


def main(argv):
    usage = ("usage: railway_api.py check NAME=value ... | deploy NAME=value ...\n"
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
        print(f"::error::railway_api: {clean(exc, 900)}", file=sys.stderr)
        return 1
    except Exception as exc:  # no traceback: its text could hold what clean() blanks
        print(f"::error::railway_api: stopped on {clean(type(exc).__name__)}: {clean(exc)}", file=sys.stderr)
        return 1
    print(f"target={cfg['target']}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
