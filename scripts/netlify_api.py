#!/usr/bin/env python3
"""Deploy a directory of files to a Netlify site through the Netlify API.

    env NETLIFY_AUTH_TOKEN=... /usr/bin/python3 -I netlify_api.py \
        deploy ORIGIN SITE_ID production|draft PAYLOAD_DIR

The deploy by file digest of the Netlify API, and nothing more:

    POST /api/v1/sites/{site}/deploys       the sha1 of every file
    GET  /api/v1/sites/{site}/deploys/{id}  until Netlify lists the digests
                                            it does not hold yet
    PUT  /api/v1/deploys/{id}/files/{path}  each of those files
    GET  /api/v1/sites/{site}/deploys/{id}  until the deploy is ready

No Netlify CLI and no npm package: the Python standard library only. This
process reads the files under PAYLOAD_DIR and nothing else of the runner:
no netlify.toml, no configuration file, no proxy setting. It starts no
other program.

The token is read from NETLIFY_AUTH_TOKEN and removed from the environment
at once. It is sent as the Authorization header to ORIGIN only: a redirect
is an error, never followed. ORIGIN is https://<host>; plain http is taken
for 127.0.0.1 only, where the tests run a stand-in. The token is never
printed: a message of the API is cut to printable ASCII and the token is
blanked in it.

A deploy that fails after it was created is cancelled, as far as the API
allows.

A read and a file upload are tried again when they get no answer or a 5xx:
the upload of a file to its path is the same request each time. The create
and the cancel are not: after no answer, a 5xx or a redirect Netlify may
have taken them, and a second create is a second deploy.

Prints created=maybe before the create is sent, then created=false when
Netlify refused it or created=true when it answered a deploy; the last one
says whether a deploy exists. Then deploy_id=<id>, url=<url>, uploaded=<n>
and state=ready on stdout; progress goes to stderr. Exit 0 deployed, 1
refused or failed, 2 usage.
Runs on the macOS system Python (3.9).
"""
import collections
import hashlib
import http.client
import json
import os
import re
import ssl
import stat
import sys
import time
import urllib.parse

AGENT = "ci-helpers-netlify-deploy"
# An ASCII host name or IPv4 address and an optional port. http.client would
# IDNA-encode a look-alike such as U+FF45 into another, real host name.
NETLOC_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9.-]{0,252}(:[0-9]{1,5})?")
SITE_RE = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")
ID_RE = re.compile(r"[A-Za-z0-9]{1,64}")
SHA_RE = re.compile(r"[0-9a-f]{40}")
# The digest the Netlify API names a file by. It is the API's choice and
# identifies content; nothing here relies on it for security.
FILE_DIGEST = "sha1"
TIMEOUT = 60            # one request
TRIES = 4               # a GET or a file upload
PREPARE_TIMEOUT = 600   # Netlify working out what it needs
READY_TIMEOUT = 900     # Netlify processing the uploaded files
POLL_MAX = 5
RATE = 400              # requests in any minute; the API allows 500
RATE_WAITS = 6          # times one request waits out a 429
LIMIT = 4 << 20         # of an answer that is read

token = ""


class Failed(Exception):
    pass


class Unsure(Failed):
    """A write got no clear answer: Netlify may have taken it."""


def note(msg):
    print(msg, file=sys.stderr, flush=True)


def open_file(path):
    """A regular file of the payload, opened for reading; never through a symlink."""
    fd = os.open(path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
    if not stat.S_ISREG(os.fstat(fd).st_mode):
        os.close(fd)
        raise OSError("not a regular file")
    return os.fdopen(fd, "rb")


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


def clean(text):
    """Text of the API for a message: no token, printable ASCII, cut short."""
    text = str(text)
    text = blank(text, (token,))
    return re.sub(r"[^\x20-\x7e]", "?", text)[:300]


class Api:
    def __init__(self, origin):
        try:
            parts = urllib.parse.urlsplit(origin)
            port = parts.port
        except ValueError:
            raise Failed("the API origin is not https://<host>")
        plain = parts.scheme == "http" and parts.hostname == "127.0.0.1"
        if (parts.scheme != "https" and not plain) or not parts.hostname or not NETLOC_RE.fullmatch(parts.netloc) \
                or port == 0 or parts.path not in ("", "/") \
                or parts.query or parts.fragment or parts.username or parts.password:
            raise Failed("the API origin is not https://<host>")
        self.plain = plain
        self.host = parts.hostname
        self.port = port
        self.conn = None
        self.sent = collections.deque()

    def pace(self):
        """Stay under the API's requests per minute."""
        now = time.monotonic()
        while self.sent and now - self.sent[0] > 60:
            self.sent.popleft()
        if len(self.sent) >= RATE:
            time.sleep(max(0.0, 60 - (now - self.sent[0])))
        self.sent.append(time.monotonic())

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

    def once(self, method, path, body, ctype, length):
        self.pace()
        if self.conn is None:
            self.conn = self.connect()
        headers = {"Authorization": f"Bearer {token}", "User-Agent": AGENT, "Accept": "application/json"}
        if body is not None:
            headers["Content-Type"] = ctype
            headers["Content-Length"] = str(length)
        self.conn.request(method, path, body=body, headers=headers)
        answer = self.conn.getresponse()
        data = answer.read(LIMIT + 1)
        if len(data) > LIMIT:
            self.close()
            raise Failed(f"the API answered {method} with more than {LIMIT} bytes")
        retry = answer.getheader("Retry-After") or ""
        reset = answer.getheader("X-RateLimit-Reset") or ""
        # [0-9] and a length cap, not isdigit(): int() refuses '\u00b2' and more than 4300 digits.
        if not re.fullmatch(r"[0-9]{1,6}", retry):
            retry = str(max(1, int(reset) - int(time.time()))) if re.fullmatch(r"[0-9]{1,12}", reset) else ""
        return answer.status, retry, data

    def call(self, method, path, body=None, ctype="application/json", source=None, tries=1, write=False):
        """One request. body is bytes; source is a file path to send instead.

        Returns (status, parsed JSON or None). A redirect, a 5xx after the
        last try and a 429 after RATE_WAITS waits raise Failed. A 429 says
        the request was not taken, so waiting it out is not one of the
        tries.

        write is for a request that is not the same when it is sent twice:
        it is tried again on a 429 only. No answer, a 5xx, a redirect and an
        answer that is too long raise Unsure: Netlify may have taken it.
        """
        what = f"{method} {clean(path.split('?')[0])}"
        maybe = " It is not sent again: Netlify may have taken it."
        if write:  # a fresh connection: a kept one the server dropped would make it Unsure unsent
            self.close()
            tries = 1
        attempt = 0
        limited = 0
        while True:
            attempt += 1
            wait = min(2 ** (attempt - 1), 8)
            handle = None
            if source is not None:
                try:
                    handle = open_file(source)
                except OSError:
                    raise Failed(f"{what}: the file is not a regular file that can be read")
            try:
                if handle is not None:
                    status, retry, data = self.once(method, path, handle, ctype, os.fstat(handle.fileno()).st_size)
                else:
                    status, retry, data = self.once(method, path, body, ctype, len(body) if body is not None else 0)
            except (OSError, http.client.HTTPException) as exc:
                self.close()
                if write:
                    raise Unsure(f"{what}: no answer ({clean(type(exc).__name__)}: {clean(exc)}).{maybe}")
                if attempt >= tries:
                    raise Failed(f"{what}: no answer ({clean(type(exc).__name__)}: {clean(exc)})")
                note(f"{what}: no answer, trying again")
                time.sleep(wait)
                continue
            except Failed as exc:  # an answer that is too long
                if write:
                    raise Unsure(f"{exc}.{maybe}")
                raise
            finally:
                if handle is not None:
                    handle.close()
            if 300 <= status < 400:
                self.close()
                text = (f"{what}: the API answered a redirect ({status}). It is not followed: "
                        "the token goes to the Netlify API only.")
                if write:
                    raise Unsure(text + maybe)
                raise Failed(text)
            if status == 429:
                self.close()
                limited += 1
                if limited > RATE_WAITS:
                    raise Failed(f"{what}: the API still answers 429 (rate limited){message(data)}")
                wait = min(int(retry), 60) if retry else 15
                note(f"{what}: the API answered 429 (rate limited), waiting {wait} s")
                time.sleep(wait)
                attempt -= 1
                continue
            if status >= 500:
                self.close()
                if write:
                    raise Unsure(f"{what}: the API answered {status}{message(data)}.{maybe}")
                if attempt >= tries:
                    raise Failed(f"{what}: the API answered {status}{message(data)}")
                note(f"{what}: the API answered {status}, trying again")
                time.sleep(wait)
                continue
            try:
                parsed = json.loads(data.decode("utf-8")) if data.strip() else None
            except (ValueError, UnicodeDecodeError, RecursionError):
                parsed = None
            return status, parsed


def message(data):
    """The message field of an error answer, for a log line."""
    if isinstance(data, (bytes, bytearray)):
        try:
            data = json.loads(data.decode("utf-8"))
        except (ValueError, UnicodeDecodeError, RecursionError):
            return ""
    if isinstance(data, dict):
        for key in ("message", "error_message", "error"):
            if isinstance(data.get(key), str) and data[key]:
                return f": {clean(data[key])}"
    return ""


def refused(status, data, what):
    if status == 401:
        return Failed(f"{what}: Netlify refused netlify_auth_token (401). Use a personal access token "
                      "that has not expired or been revoked.")
    if status == 403:
        return Failed(f"{what}: the token may not do this (403){message(data)}")
    if status == 404:
        return Failed(f"{what}: Netlify knows no such site or deploy for this token (404). "
                      "site_id is the site's ID (Project ID) in its settings.")
    return Failed(f"{what}: the API answered {status}{message(data)}")


def digests(root):
    """{path: sha1} for every file under root, and {sha1: one path of it}.

    A path is relative, with no leading slash.
    """
    files = {}
    by_sha = {}
    for base, dirs, names in os.walk(root, followlinks=False):
        dirs.sort()
        for name in sorted(names):
            full = os.path.join(base, name)
            rel = os.path.relpath(full, root).replace(os.sep, "/")
            try:
                rel.encode("utf-8")
            except UnicodeEncodeError:
                raise Failed(f"'{clean(rel)}' is not a UTF-8 name")
            digest = hashlib.new(FILE_DIGEST)
            try:
                with open_file(full) as handle:
                    for block in iter(lambda: handle.read(1 << 20), b""):
                        digest.update(block)
            except OSError:
                raise Failed(f"'{clean(rel)}' is not a regular file that can be read")
            files[rel] = digest.hexdigest()
            by_sha.setdefault(files[rel], rel)
    if not files:
        raise Failed("there is no file to deploy")
    return files, by_sha


def state_of(deploy):
    state = deploy.get("state") if isinstance(deploy, dict) else None
    return state if isinstance(state, str) and re.fullmatch(r"[a-z_]{1,32}", state) else "unknown"


def wait_for(api, path, done, limit, doing):
    """Read the deploy until done(state). Returns the deploy."""
    start = time.monotonic()
    pause = 0.5
    last = ""
    while True:
        status, deploy = api.call("GET", path, tries=TRIES)
        if status != 200 or not isinstance(deploy, dict):
            raise refused(status, deploy, "reading the deploy")
        state = state_of(deploy)
        if state == "error":
            raise Failed(f"Netlify reports the deploy failed{message(deploy)}")
        if done(state):
            return deploy
        if state != last:
            note(f"{doing}: {state}")
            last = state
        if time.monotonic() - start > limit:
            raise Failed(f"{doing}: the deploy is still '{state}' after {limit} seconds")
        time.sleep(pause)
        pause = min(pause * 2, POLL_MAX)


def deploy(origin, site, target, root):
    global token
    token = os.environ.pop("NETLIFY_AUTH_TOKEN", "")
    if not re.fullmatch(r"[\x21-\x7e]+", token):
        raise Failed("NETLIFY_AUTH_TOKEN is empty or is not one word of printable ASCII")
    if not SITE_RE.fullmatch(site):
        raise Failed("the site ID is not a Netlify site ID")
    if target not in ("production", "draft"):
        raise Failed("the target is production or draft")
    if os.path.islink(root) or not os.path.isdir(root):
        raise Failed("the payload is not a directory")
    files, by_sha = digests(root)
    api = Api(origin)
    site_path = f"/api/v1/sites/{site}/deploys"
    # The digest names a file as the API documentation does: /index.html.
    listed = {f"/{rel}": digest for rel, digest in files.items()}
    body = json.dumps({"files": listed, "draft": target == "draft", "async": True}).encode("utf-8")
    # The last created= line says whether a deploy exists. It is maybe from
    # here until an answer says no or names the deploy.
    print("created=maybe", flush=True)
    try:
        status, made = api.call("POST", site_path, body=body, write=True)
    except Unsure:
        raise
    except Failed:  # a 429 that did not end: not taken
        print("created=false", flush=True)
        raise
    if status >= 400:
        print("created=false", flush=True)
        raise refused(status, made, "creating the deploy")
    deploy_id = made.get("id") if isinstance(made, dict) else None
    if not isinstance(deploy_id, str) or not ID_RE.fullmatch(deploy_id):
        raise Failed(f"creating the deploy: the API answered {status} with no usable deploy id. Netlify may have "
                     "created a deploy, and it cannot be cancelled from here.")
    print("created=true", flush=True)
    note(f"Created deploy {deploy_id} of {len(files)} file(s).")
    try:
        poll = f"{site_path}/{deploy_id}"
        ready = made
        if state_of(made) == "preparing" or not isinstance(made.get("required"), list):
            ready = wait_for(api, poll, lambda s: s not in ("preparing", "new", "unknown"), PREPARE_TIMEOUT,
                             "Netlify is preparing the deploy")
        required = ready.get("required")
        if required is None:
            required = []
        if not isinstance(required, list) or not all(isinstance(s, str) and SHA_RE.fullmatch(s) for s in required):
            raise Failed("the API answered a list of needed files that is not a list of sha1 digests")
        required = sorted(set(required))
        missing = [s for s in required if s not in by_sha]
        if missing:
            raise Failed("the API asks for a file that is not in the payload")
        note(f"Netlify needs {len(required)} of {len(set(files.values()))} distinct file(s).")
        for digest in required:
            rel = by_sha[digest]
            path = f"/api/v1/deploys/{deploy_id}/files/{urllib.parse.quote(rel, safe='/')}"
            status, answer = api.call("PUT", path, ctype="application/octet-stream",
                                      source=os.path.join(root, *rel.split("/")), tries=TRIES)
            if status not in (200, 201, 204):
                raise refused(status, answer, f"uploading '{clean(rel)}'")
        final = wait_for(api, poll, lambda s: s == "ready", READY_TIMEOUT, "Netlify is processing the deploy")
    except BaseException:
        cancel(api, deploy_id)
        raise
    finally:
        api.close()
    url = final.get("deploy_ssl_url" if target == "draft" else "ssl_url")
    if not isinstance(url, str) or not re.fullmatch(r"https://[A-Za-z0-9.-]{1,253}", url):
        url = ""
    print(f"deploy_id={deploy_id}")
    print(f"url={url}")
    print(f"uploaded={len(required)}")
    print("state=ready")
    return 0


def cancel(api, deploy_id):
    """A deploy that did not finish is not left waiting for files."""
    try:
        status, _ = api.call("POST", f"/api/v1/deploys/{deploy_id}/cancel", body=b"{}", write=True)
        note(f"Deploy {deploy_id} did not finish; cancelling it answered {status}.")
    except Unsure:
        note(f"Deploy {deploy_id} did not finish, and the cancel got no clear answer: it may or may not be "
             "cancelled. The site's Deploys page shows it.")
    except (Failed, OSError, http.client.HTTPException):
        note(f"Deploy {deploy_id} did not finish and could not be cancelled; the site's Deploys page shows it.")


def main(argv):
    if len(argv) != 6 or argv[1] != "deploy":
        print("usage: netlify_api.py deploy ORIGIN SITE_ID production|draft PAYLOAD_DIR", file=sys.stderr)
        return 2
    try:
        return deploy(argv[2], argv[3], argv[4], argv[5])
    except Failed as exc:
        print(f"::error::netlify_api: {clean(exc)}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
