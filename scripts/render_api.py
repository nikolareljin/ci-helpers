#!/usr/bin/env python3
"""Deploy a Render service with Render's REST API, and check the settings first.

    /usr/bin/python3 -I render_api.py check NAME=value ...
    env RENDER_API_KEY=... /usr/bin/python3 -I render_api.py deploy NAME=value ...

    NAME is service, image, commit, clear_cache and wait; each is given once.

check    The settings: the service ID, the image or the commit (exactly one
         of them), clear_cache and wait. Nothing is read and nothing is
         contacted. Prints target=<the service ID>.
deploy   The checks, then:

    GET   api.render.com/v1/services/<service>
                                      the service: it exists and the key
                                      reaches it
    POST  api.render.com/v1/services/<service>/deploys
                                      a deploy of the image (imageUrl) or of
                                      the commit (commitId); a 202 with no
                                      body means Render queued it, and the
                                      job fails without watching it
    GET   api.render.com/v1/services/<service>/deploys/<deploy>
                                      until the deploy is live or has failed

No Render CLI, no deploy hook and no client library: the Python standard
library. This process reads no file of the runner and no proxy setting, and
starts no other program.

An image is named by digest: <registry host>/<path>@sha256:<64 hex
digits>. A tag is refused: it can be moved to another image after the one
that was reviewed. A commit is the full 40-digit SHA-1.

The API key is read from the environment and removed from it at once. It
goes to api.render.com only and stays in this process. No host is taken
from an argument, a variable or an answer: a redirect is an error, never
followed. The one thing taken from an answer and put in an address is the
ID of the deploy, which is checked first. Plain http is taken for 127.0.0.1
only, where the tests run a stand-in. Nothing secret is printed: a message
of the service is cut to printable ASCII and the key is blanked in it.

The POST that starts a deploy is not idempotent: it is sent once, and tried
again only on a 429. After no answer, a 5xx, a redirect or an answer that is
not a deploy, Render may have started it: the process prints sent=maybe and
stops. Prints sent=true once Render answered with the deploy, then
deploy=<its ID>, status=<each status it reads>, url=<the service's URL>
and state=done on stdout; progress goes to stderr. Exit 0 live, 1 refused or
failed, 2 usage. Runs on the macOS system Python (3.9).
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
API_ORIGIN = "https://api.render.com"

AGENT = "ci-helpers-render-deploy"
TIMEOUT = 60            # one read or write on a connection
TRIES = 4               # one request, when it gets no answer, a 429 or a 5xx
LIMIT = 4 << 20         # of an answer that is read
POLL_FIRST = 1          # seconds before the deploy is first read
POLL_MAX = 10           # seconds between two reads of it
MIN_WAIT, MAX_WAIT = 30, 3600
NAMES = ("service", "image", "commit", "clear_cache", "wait")

# An ASCII host name or IPv4 address and an optional port. http.client would
# IDNA-encode a look-alike such as U+FF45 into another, real host name.
NETLOC_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9.-]{0,252}(:[0-9]{1,5})?")
SERVICE_RE = re.compile(r"srv-[a-z0-9]{8,40}")
DEPLOY_RE = re.compile(r"dep-[a-z0-9]{8,40}")
COMMIT_RE = re.compile(r"[0-9a-f]{40}")
KEY_RE = re.compile(r"[A-Za-z0-9_-]{8,256}")
HOST = r"(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}"
PART = r"[a-z0-9]+(?:(?:\.|_|__|-+)[a-z0-9]+)*"
IMAGE_RE = re.compile(rf"{HOST}(?:/{PART})+@sha256:[0-9a-f]{{64}}")
URL_RE = re.compile(r"https://[a-z0-9-]{1,63}(?:\.[a-z0-9-]{1,63}){0,6}\.onrender\.com")
LIVE = "live"
FAILED = ("build_failed", "update_failed", "pre_deploy_failed", "canceled", "deactivated")

hidden = []


class Failed(Exception):
    pass


class Unsure(Failed):
    """A write got no clear answer: Render may have taken it."""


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
    """Text for a message: no key, printable ASCII, cut short."""
    text = str(text)
    text = blank(text, hidden)
    return re.sub(r"[^\x20-\x7e]", "?", text)[:limit]


def secret(value):
    hidden.append(value)
    return value


def authorization():
    """The header with the API key, which is the first value hidden."""
    return {"Authorization": f"Bearer {hidden[0]}"}


# ------------------------------------------------------------- the settings
def check_service(service):
    if not service:
        raise Failed("service_id is empty; it is the ID of the Render service, srv-...")
    if not SERVICE_RE.fullmatch(service):
        raise Failed("service_id is not the ID of a Render service: srv- and lowercase letters and digits. "
                     "A name, a URL or a deploy hook is not taken.")
    return service


def check_image(image):
    if not image:
        return ""
    if "@" not in image:
        raise Failed("image is not named by digest. A tag can be moved to another image after the one that was "
                     "reviewed: name it <registry host>/<path>@sha256:<digest>, with the digest the push printed.")
    front = image.split("@", 1)[0]
    if ":" in front:
        raise Failed("image holds a tag, a port or a scheme in front of its digest. Name it by the digest alone: "
                     "<registry host>/<path>@sha256:<digest>.")
    if len(image) > 512 or not IMAGE_RE.fullmatch(image):
        raise Failed("image is not an image named by digest: <registry host>/<path>@sha256:<64 hex digits>, with "
                     "the registry host written out (docker.io/library/nginx, not nginx). A digest that is not "
                     "sha256 is not taken.")
    return image


def check_commit(commit):
    if commit and not COMMIT_RE.fullmatch(commit):
        raise Failed("commit is not a full commit SHA: 40 lowercase hex digits. A branch, a tag or a short SHA "
                     "is not taken.")
    return commit


def check_bool(name, value):
    if value not in ("true", "false"):
        raise Failed(f"{name} must be true or false")
    return value == "true"


def check_wait(value):
    if not re.fullmatch(r"[0-9]{1,4}", value) or not MIN_WAIT <= int(value) <= MAX_WAIT:
        raise Failed(f"wait_seconds must be a whole number from {MIN_WAIT} to {MAX_WAIT}")
    return int(value)


def settings(args):
    """The settings, checked. Returns a dict."""
    cfg = {
        "service": check_service(args["service"]),
        "image": check_image(args["image"]),
        "commit": check_commit(args["commit"]),
        "clear_cache": check_bool("clear_cache", args["clear_cache"]),
        "wait": check_wait(args["wait"]),
    }
    if bool(cfg["image"]) == bool(cfg["commit"]):
        raise Failed("give exactly one of image (for a service that runs an image) and commit (for a service "
                     "built from a repository)")
    if cfg["image"] and cfg["clear_cache"]:
        raise Failed("clear_cache is for a service built from a repository; an image deploy builds nothing")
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
                or parts.fragment or parts.query or parts.path not in ("", "/"):
            raise Failed("an address is not https://<host>")
        self.plain = plain
        self.host = parts.hostname
        self.port = port
        self.name = parts.hostname if port is None else f"{parts.hostname}:{port}"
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
        maybe = " It is not sent again: Render may have taken it"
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
    """The message of an error answer, for a log line."""
    text = (parsed(data) or {}).get("message", "")
    return f": {clean(text, 400).rstrip('. ')}" if isinstance(text, str) and text else ""


def to_json(value):
    return json.dumps(value, separators=(",", ":")).encode("utf-8")


# ------------------------------------------------------------------- deploy
class Api:
    """Requests to the Render API with the API key."""

    def __init__(self, cfg):
        self.origin = Origin(API_ORIGIN)
        self.cfg = cfg

    def call(self, what, method, target, body=None):
        """Returns (status, the JSON object of a 2xx answer). Any other answer raises."""
        write = method != "GET"
        status, data = self.origin.call(what, method, "/v1" + target, authorization,
                                        body=None if body is None else to_json(body), write=write)
        if 200 <= status < 300:
            value = parsed(data)
            if value is None and write and status == 202 and not data.strip():
                return status, {}  # Render's "queued" answer has no body
            if value is None and write:
                raise Unsure(f"{what}: Render answered {status} with no deploy in it. It may have started one")
            if value is None:
                raise Failed(f"{what}: the answer is not a JSON object")
            return status, value
        if status in (401, 403):
            raise Failed(f"{what}: Render answered {status}{message(data)}. render_api_key must be an API key of "
                         f"a user who is a member of the workspace that owns {self.cfg['service']}.")
        if status == 404:
            raise Failed(f"{what}: Render answered 404{message(data)}. There is no service {self.cfg['service']}, "
                         "or the API key does not reach it.")
        raise Failed(f"{what}: Render answered {status}{message(data)}")

    def close(self):
        self.origin.close()


def check_service_kind(service, cfg):
    """The service that was read is the one named, of the kind the settings deploy."""
    if service.get("id") != cfg["service"]:
        raise Failed("reading the service: the answer names another service")
    if service.get("suspended") == "suspended":
        raise Failed(f"{cfg['service']} is suspended; resume it in Render before a deploy")
    # Checked only when Render says so: an image-backed service has an
    # imagePath, one built from a repository a repo.
    if cfg["commit"] and isinstance(service.get("imagePath"), str) and service["imagePath"]:
        raise Failed(f"{cfg['service']} runs an image; deploy it with `image`, not `commit`")
    if cfg["image"] and isinstance(service.get("repo"), str) and service["repo"]:
        raise Failed(f"{cfg['service']} is built from a repository; deploy it with `commit`, not `image`")
    details = service.get("serviceDetails")
    url = details.get("url") if isinstance(details, dict) else None
    return url if isinstance(url, str) and URL_RE.fullmatch(url) else ""


def started(value, cfg):
    """The ID of the deploy an answer names. Raises Unsure when there is none."""
    deploy_id = value.get("id")
    if not isinstance(deploy_id, str) or not DEPLOY_RE.fullmatch(deploy_id):
        raise Unsure("starting the deploy: Render answered with no deploy ID. It may have started one")
    return deploy_id


def matches(value, cfg):
    """Raises when a deploy names another commit or another image than the one asked for."""
    commit = value.get("commit")
    if cfg["commit"] and isinstance(commit, dict) and isinstance(commit.get("id"), str) \
            and commit["id"] != cfg["commit"]:
        raise Failed(f"the deploy names the commit {clean(commit['id'], 40)}, not {cfg['commit']}")
    image = value.get("image")
    digest = cfg["image"].split("@", 1)[1] if cfg["image"] else ""
    if digest and isinstance(image, dict) and isinstance(image.get("sha"), str) and image["sha"] != digest:
        raise Failed(f"the deploy names the image {clean(image['sha'], 80)}, not {digest}")


def wait_for(api, cfg, deploy_id):
    """Reads the deploy until it is live, has failed or wait is over. Returns its status."""
    until = time.monotonic() + cfg["wait"]
    pause = POLL_FIRST
    last = ""
    while True:
        if time.monotonic() + pause > until:
            raise Failed(f"the deploy {deploy_id} was not live in {cfg['wait']} seconds (wait_seconds; last status "
                         f"'{last or 'unknown'}'). Render goes on with it; this job stops watching.")
        time.sleep(pause)
        pause = min(pause * 2, POLL_MAX) if pause else 0
        _, value = api.call("reading the deploy", "GET", f"/services/{cfg['service']}/deploys/{deploy_id}")
        if value.get("id") != deploy_id:
            raise Failed("reading the deploy: the answer names another deploy")
        matches(value, cfg)
        status = value.get("status")
        if not isinstance(status, str) or not re.fullmatch(r"[a-z_]{1,40}", status):
            raise Failed("reading the deploy: the answer holds no status")
        if status != last:
            print(f"status={status}", flush=True)
        if status == LIVE:
            return status
        if status in FAILED:
            hint = " A newer deploy replaced it." if status == "deactivated" else \
                " The service keeps serving the deploy it served before; read the deploy's logs in Render."
            raise Failed(f"the deploy {deploy_id} ended with status {status}.{hint}")
        if status != last:
            note(f"The deploy is {status}.")
        last = status


def deploy(args):
    secret(os.environ.pop("RENDER_API_KEY", ""))
    cfg = settings(args)
    if not KEY_RE.fullmatch(hidden[0]):
        raise Failed("there is no Render API key, or it holds a character an API key does not. Pass "
                     "`render_api_key` to the workflow under `secrets:`.")
    api = Api(cfg)
    try:
        _, service = api.call("reading the service", "GET", f"/services/{cfg['service']}")
        url = check_service_kind(service, cfg)
        if cfg["image"]:
            body = {"imageUrl": cfg["image"]}
        else:
            body = {"commitId": cfg["commit"], "clearCache": "clear" if cfg["clear_cache"] else "do_not_clear"}
        try:
            status, value = api.call("starting the deploy", "POST", f"/services/{cfg['service']}/deploys", body=body)
            if status == 202 and not value:
                print("sent=true", flush=True)
                raise Failed("starting the deploy: Render answered 202, queued behind a deploy in progress, with no "
                             "deploy ID. Render runs it later; this job cannot watch it.")
            deploy_id = started(value, cfg)
        except Unsure:
            print("sent=maybe", flush=True)
            raise
        print("sent=true", flush=True)
        print(f"deploy={deploy_id}", flush=True)
        matches(value, cfg)
        note(f"Render started the deploy {deploy_id}.")
        status = wait_for(api, cfg, deploy_id)
    finally:
        api.close()
    note(f"{cfg['service']} is live with the deploy {deploy_id}.")
    print(f"url={url}")
    print("state=done")
    return 0


def main(argv):
    usage = ("usage: render_api.py check NAME=value ... | deploy NAME=value ...\n"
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
        print(f"::error::render_api: {clean(exc, 900)}", file=sys.stderr)
        return 1
    except Exception as exc:  # no traceback: its text could hold what clean() blanks
        print(f"::error::render_api: stopped on {clean(type(exc).__name__)}: {clean(exc)}", file=sys.stderr)
        return 1
    print(f"target={cfg['service']}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
