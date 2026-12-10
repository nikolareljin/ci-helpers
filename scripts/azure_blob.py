#!/usr/bin/env python3
"""Send a directory of files to an Azure Storage static website with a GitHub OIDC token, and check one first.

    /usr/bin/python3 -I azure_blob.py payload PAYLOAD_DIR
    /usr/bin/python3 -I azure_blob.py check NAME=value ...
    env ACTIONS_ID_TOKEN_REQUEST_URL=... ACTIONS_ID_TOKEN_REQUEST_TOKEN=... \
        /usr/bin/python3 -I azure_blob.py deploy NAME=value ...

    NAME is payload, account, prefix, tenant, client, delete, whole and
    max; each is given once.

payload  The files only. Refused: anything but regular files and
         directories, an empty tree, a name that is not UTF-8 or holds a
         control character or a backslash, a name that starts with a dot
         other than .well-known, a name that ends with a dot, __MACOSX, a
         file over 5000 MiB, a name of a file or directory over 254
         characters and a blob name over 1024. Prints files=<n> and
         bytes=<n>.
check    The same, and the settings: the storage account, the prefix, the
         tenant ID, the client ID. Nothing is read but the payload and
         nothing is contacted.
deploy   The checks, then:

    GET  ACTIONS_ID_TOKEN_REQUEST_URL&audience=api://AzureADTokenExchange
                                           the job's OIDC token
    POST login.microsoftonline.com/<tenant>/oauth2/v2.0/token
                                           an access token for Azure
                                           Storage, with the OIDC token as
                                           the client assertion
    PUT  <account>.blob.core.windows.net/$web/<name>
                                           each file, other files before
                                           .html files
    GET  <account>.blob.core.windows.net/$web?restype=container&comp=list
    DELETE .../$web/<name>                 with delete=true: each blob
                                           under the prefix that is not a
                                           file of the payload

No Azure CLI, no AzCopy and no SDK: the Python standard library. This
process reads the files under the payload and nothing else of the runner:
no ~/.azure, no AZURE_* variable, no proxy setting. It starts no other
program.

The OIDC request token is read from the environment and removed from it at
once; it goes to ACTIONS_ID_TOKEN_REQUEST_URL only. The OIDC token goes to
login.microsoftonline.com only, and the access token to
<account>.blob.core.windows.net only. All of them stay in this process.
There is no client secret. No host is taken from a variable or an answer,
and the one part of a host an argument gives is the storage account, 3 to
24 lowercase letters and digits: a redirect is an error, never followed.
Plain http is taken for 127.0.0.1 only, where the tests run a stand-in.
Nothing secret is printed: a message of a service is cut to printable
ASCII and every token is blanked in it.

A request that gets no answer, a 429 or a 5xx is tried again, an upload
and a delete too: each names its blob, so the second try leaves what the
first would. A delete that finds the blob gone after a try with no clear
answer is a delete. When the last try of an upload or a delete gets no
clear answer either (no answer, a 5xx, a redirect, an answer that is too
long or a 2xx that is not the one of that request), Azure may have taken
it: the message says so and unsure=<upload|delete> is printed.

Nothing is deleted before every file is uploaded, nothing when the listing
cannot be read whole or lacks a file this run uploaded, and nothing when
more blobs than max would go. With delete=true an empty prefix is refused
unless whole=true: the deletes would reach every blob of the container. An
empty payload is refused before any request, so it cannot empty the
container.

Prints uploaded=<n> and deleted=<n>, the writes Azure answered, also when
the deploy fails; then state=done on stdout; progress goes to stderr. Exit 0
done, 1 refused or failed, 2 usage.
Runs on the macOS system Python (3.9).
"""
import http.client
import json
import os
import re
import ssl
import stat
import sys
import time
import urllib.parse
import xml.etree.ElementTree

# The addresses. No variable or answer changes them; the storage account is
# the one part an argument gives.
LOGIN_ORIGIN = "https://login.microsoftonline.com"
BLOB_ORIGIN = "https://{account}.blob.core.windows.net"

AGENT = "ci-helpers-azure-deploy"
AUDIENCE = "api://AzureADTokenExchange"
SCOPE = "https://storage.azure.com/.default"
ASSERTION = "urn:ietf:params:oauth:client-assertion-type:jwt-bearer"
CONTAINER = "$web"      # the container a static website is served from
API_VERSION = "2021-08-06"
SLACK = 60              # seconds before its end the access token is no longer used
MIN_LIFE, MAX_LIFE = 120, 86400  # seconds of an access token that is taken
TIMEOUT = 60            # one read or write on a connection
TRIES = 4               # one request, when it may be tried again
LIMIT = 16 << 20        # of an answer that is read; a page of a listing is about 1 MiB
MAX_FILE = 5000 << 20   # one Put Blob
MAX_NAME = 1024         # characters of a blob name
MAX_PART = 254          # characters of one part of it, and parts of it
PAGE = 1000             # blobs in one page of a listing; Azure gives up to 5000, about 1 KiB each
MAX_PAGES = 10000       # of a listing
NAMES = ("payload", "account", "prefix", "tenant", "client", "delete", "whole", "max")
MAX_DELETES = 1000000   # the most max_deletes takes

# An ASCII host name or IPv4 address and an optional port. http.client would
# IDNA-encode a look-alike such as U+FF45 into another, real host name.
NETLOC_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9.-]{0,252}(:[0-9]{1,5})?")
BAD_CHARS = re.compile("[\\x00-\\x1f\\x7f-\\x9f\\\\\ufffe\uffff]")
ACCOUNT_RE = re.compile(r"[a-z0-9]{3,24}")
PREFIX_RE = re.compile(r"[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*/?")
GUID_RE = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")
JWT_RE = re.compile(r"[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+")
TOKEN_RE = re.compile(r"[A-Za-z0-9._~+/=-]{1,16384}")

# Content-Type by the last extension of a name, lower case. A table of its
# own: the mimetypes module reads files of the runner. No charset is added;
# a page states its own.
TYPES = {
    "html": "text/html", "htm": "text/html", "css": "text/css", "js": "text/javascript",
    "mjs": "text/javascript", "json": "application/json", "map": "application/json",
    "webmanifest": "application/manifest+json", "xml": "application/xml", "rss": "application/rss+xml",
    "atom": "application/atom+xml", "txt": "text/plain", "md": "text/markdown", "csv": "text/csv",
    "ics": "text/calendar", "vtt": "text/vtt", "svg": "image/svg+xml", "png": "image/png",
    "jpg": "image/jpeg", "jpeg": "image/jpeg", "gif": "image/gif", "webp": "image/webp",
    "avif": "image/avif", "ico": "image/x-icon", "bmp": "image/bmp", "woff": "font/woff",
    "woff2": "font/woff2", "ttf": "font/ttf", "otf": "font/otf", "eot": "application/vnd.ms-fontobject",
    "pdf": "application/pdf", "zip": "application/zip", "gz": "application/gzip", "wasm": "application/wasm",
    "mp4": "video/mp4", "webm": "video/webm", "mp3": "audio/mpeg", "ogg": "audio/ogg",
    "wav": "audio/wav", "m4a": "audio/mp4",
}
# Names with no extension that a browser or an app store reads as JSON.
JSON_NAMES = ("apple-app-site-association", "assetlinks")
DEFAULT_TYPE = "application/octet-stream"

hidden = []


class Failed(Exception):
    pass


class Unsure(Failed):
    """The last try of an upload or a delete got no clear answer: Azure may have taken it."""


class Unsent(Exception):
    """No connection was made: nothing of the request was sent."""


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
def check_account(name):
    if not name:
        raise Failed("storage_account is empty; it is the name of the storage account")
    if not ACCOUNT_RE.fullmatch(name):
        raise Failed("storage_account is not a storage account name: 3 to 24 lowercase letters and digits. A URL, a "
                     "host name, a resource ID or a connection string is not taken.")
    return name


def check_prefix(prefix):
    """The name prefix with no slash at its end; empty is the top of the container."""
    if not prefix:
        return ""
    if len(prefix) > 512 or not PREFIX_RE.fullmatch(prefix) \
            or any(part in (".", "..") or part.endswith(".") for part in prefix.rstrip("/").split("/")):
        raise Failed("prefix is not a name prefix: letters, digits, '.', '_' and '-' in parts divided by one '/', "
                     "with no '/' at the start, no '.' or '..' part and no part that ends with a dot")
    return prefix.rstrip("/")


def check_guid(value, name, what):
    if not value:
        raise Failed(f"{name} is empty; it is {what}")
    value = value.lower()
    if not GUID_RE.fullmatch(value):
        raise Failed(f"{name} is not an ID of the form xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx (hex digits). A name, a "
                     "domain or a URL is not taken.")
    return value


def check_delete(value):
    if value not in ("true", "false"):
        raise Failed("sync_delete must be true or false")
    return value == "true"


def check_whole(value):
    if value not in ("true", "false"):
        raise Failed("sync_delete_whole_container must be true or false")
    return value == "true"


def check_max(value):
    if not re.fullmatch(r"[0-9]{1,7}", value) or int(value) > MAX_DELETES:
        raise Failed(f"max_deletes must be a whole number from 0 to {MAX_DELETES}")
    return int(value)


def settings(args):
    """The settings, checked. Returns a dict."""
    cfg = {
        "account": check_account(args["account"]),
        "prefix": check_prefix(args["prefix"]),
        "tenant": check_guid(args["tenant"], "tenant_id", "the ID of the Microsoft Entra tenant"),
        "client": check_guid(args["client"], "client_id", "the application (client) ID of the app registration or "
                             "managed identity this job signs in as"),
        "delete": check_delete(args["delete"]),
        "whole": check_whole(args["whole"]),
        "max": check_max(args["max"]),
    }
    if cfg["delete"] and not cfg["prefix"] and not cfg["whole"]:
        raise Failed(f"sync_delete with an empty prefix would delete every blob of the {CONTAINER} container that is "
                     "not a file of this deploy. Set a prefix, or set sync_delete_whole_container to true when the "
                     "container holds this site and nothing else.")
    return cfg


# -------------------------------------------------------------- the payload
def content_type(name):
    base = name.rsplit("/", 1)[-1]
    if "." not in base:
        return "application/json" if base in JSON_NAMES else DEFAULT_TYPE
    return TYPES.get(base.rsplit(".", 1)[-1].lower(), DEFAULT_TYPE)


def open_file(path):
    """A regular file of the payload, opened for reading; never through a symlink."""
    fd = os.open(path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
    if not stat.S_ISREG(os.fstat(fd).st_mode):
        os.close(fd)
        raise OSError("not a regular file")
    return os.fdopen(fd, "rb")


def shown(name):
    return re.sub(r"[^\x20-\x7e]", "?", name)[:200]


def files_of(root, prefix=""):
    """[(blob name, path, size, content type)] for every file under root, in name order."""
    if os.path.islink(root) or not os.path.isdir(root):
        raise Failed("the payload is not a directory")
    lead = f"{prefix}/" if prefix else ""
    found = []
    for base, dirs, names in os.walk(root, followlinks=False):
        rel_base = os.path.relpath(base, root)
        for name in sorted(dirs) + sorted(names):
            full = os.path.join(base, name)
            rel = name if rel_base == "." else f"{rel_base}/{name}".replace(os.sep, "/")
            try:
                rel.encode("utf-8")
            except UnicodeEncodeError:
                raise Failed(f"the name '{shown(os.fsencode(rel).decode('ascii', 'replace'))}' is not UTF-8")
            if BAD_CHARS.search(name):
                raise Failed(f"the name '{shown(rel)}' holds a control character or a backslash")
            if name.startswith(".") and name != ".well-known":
                raise Failed(f"'{shown(rel)}' starts with a dot. Only .well-known is deployed; "
                             "the pack step leaves the rest out.")
            if name.startswith("__MACOSX"):
                raise Failed(f"'{shown(rel)}' is a __MACOSX entry; the pack step leaves those out")
            if name.endswith("."):
                raise Failed(f"'{shown(rel)}' ends with a dot. Azure Storage does not keep such a name as it is; "
                             "rename it or leave it out with payload_excludes.")
            if len(name) > MAX_PART:
                raise Failed(f"the name '{shown(rel)}' is over {MAX_PART} characters, the most Azure Storage takes "
                             "for one part of a blob name")
            mode = os.lstat(full).st_mode
            if stat.S_ISLNK(mode):
                raise Failed(f"'{shown(rel)}' is a symlink. The pack step copies what a link points at; "
                             "a link is not deployed.")
            if name in dirs:
                if not stat.S_ISDIR(mode):
                    raise Failed(f"'{shown(rel)}' is not a directory")
                continue
            if not stat.S_ISREG(mode):
                raise Failed(f"'{shown(rel)}' is not a regular file")
            size = os.lstat(full).st_size
            if size > MAX_FILE:
                raise Failed(f"'{shown(rel)}' is over 5000 MiB, the most one upload to Azure Storage takes")
            key = lead + rel
            if len(key) > MAX_NAME or key.count("/") >= MAX_PART:
                raise Failed(f"the blob name of '{shown(rel)}' is over {MAX_NAME} characters or {MAX_PART} parts, "
                             "the most Azure Storage takes")
            found.append((key, full, size, content_type(rel)))
    if not found:
        raise Failed("there is no file to deploy: publish_dir is empty, or everything in it is left out")
    return sorted(found)


# ----------------------------------------------------------------- requests
class Source:
    """A file of the payload as the body of a request. It notes a read that failed."""

    def __init__(self, handle):
        self.handle = handle
        self.failed = False

    def read(self, size=-1):
        try:
            return self.handle.read(size)
        except OSError:
            self.failed = True
            raise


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
        self.unclear = False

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
            conn = self.connect()
            try:
                conn.connect()  # the name, the connection and TLS: nothing of the request is sent yet
            except (OSError, http.client.HTTPException) as exc:
                raise Unsent(f"{clean(type(exc).__name__)}: {clean(exc)}")
            self.conn = conn
        self.conn.request(method, target, body=body, headers=headers)
        answer = self.conn.getresponse()
        data = answer.read(LIMIT + 1)
        if len(data) > LIMIT:
            self.close()
            raise Failed(f"{method}: an answer of more than {LIMIT} bytes")
        return answer.status, data

    def call(self, what, method, target, make_headers, body=None, source=None, write=False):
        """One request, tried again when it gets no answer, a 429 or a 5xx.

        make_headers() is called for each try. body is bytes; source is a
        file path to send instead. Returns (status, data). write is for a
        request that changes something: it names its blob, so a second try
        leaves what the first would. When no try of it is refused and the
        last gets no answer, a 5xx, a redirect or an answer that is too
        long, it raises Unsure. self.unclear then says whether a try
        before the one that was answered got no clear answer.
        """
        maybe = ". Azure may have taken it" if write else ""
        self.unclear = False
        attempt = 0
        while True:
            attempt += 1
            wait = min(2 ** (attempt - 1), 8)
            # After a try that got no clear answer, a write that fails is unsure.
            gave_up = Unsure if write and self.unclear else Failed
            handle = sent = None
            if source is not None:
                try:
                    handle = open_file(source)
                except OSError:
                    raise gave_up(f"{what}: the file is not a regular file that can be read"
                                  f"{maybe if self.unclear else ''}")
            started = False
            try:
                headers = dict(make_headers())
                headers["User-Agent"] = AGENT
                if handle is not None:
                    headers["Content-Length"] = str(os.fstat(handle.fileno()).st_size)
                    sent = Source(handle)
                elif body is not None:
                    headers["Content-Length"] = str(len(body))
                elif write:
                    headers["Content-Length"] = "0"
                started = True
                status, data = self.once(method, target, headers, sent if sent is not None else body)
            except Unsent as exc:
                self.close()
                if attempt >= TRIES:
                    raise gave_up(f"{what}: no connection to {self.host} ({exc}). The last try sent nothing"
                                  f"{maybe if self.unclear else ''}")
                note(f"{what}: no connection, trying again")
                time.sleep(wait)
                continue
            except (OSError, http.client.HTTPException) as exc:
                self.close()
                if sent is not None and sent.failed:
                    raise gave_up(f"{what}: the file could not be read to its end ({clean(type(exc).__name__)}). "
                                  f"This upload was cut off{maybe if self.unclear else ''}")
                self.unclear = True
                if attempt >= TRIES:
                    raise (Unsure if write else Failed)(
                        f"{what}: no answer ({clean(type(exc).__name__)}: {clean(exc)}){maybe}")
                note(f"{what}: no answer, trying again")
                time.sleep(wait)
                continue
            except Failed as exc:
                # An answer that is too long, or a token too old for this try.
                if write and (started or self.unclear):
                    raise Unsure(f"{str(exc).rstrip('.')}{maybe}")
                raise
            finally:
                if handle is not None:
                    handle.close()
            if status >= 500 or status == 429:
                self.close()
                if status != 429:
                    self.unclear = True
                if attempt >= TRIES:
                    raise (Unsure if write and self.unclear else Failed)(
                        f"{what}: answered {status}{message(data)}{maybe if self.unclear else ''}")
                note(f"{what}: answered {status}, trying again")
                time.sleep(wait)
                continue
            if 300 <= status < 400:
                self.close()
                if write:
                    raise Unsure(f"{what}: answered a redirect ({status}). It is not followed{maybe}")
                raise Failed(f"{what}: answered a redirect ({status}). It is not followed.")
            return status, data


def tree(data):
    """An XML answer, parsed; None when it is not XML. No DTD is read."""
    if b"<!DOCTYPE" in data or b"<!ENTITY" in data:
        raise Failed("an answer holds a document type declaration; it is not read")
    try:
        return xml.etree.ElementTree.fromstring(data)
    except (xml.etree.ElementTree.ParseError, ValueError):
        return None


def local(element):
    return element.tag.rsplit("}", 1)[-1]


def first(root, name):
    """The text of the first element of that name, or ''."""
    if root is None:
        return ""
    for element in root.iter():
        if local(element) == name:
            return element.text or ""
    return ""


def parsed(data):
    """A JSON object answer; None when it is not one."""
    try:
        value = json.loads(data.decode("utf-8-sig"))
    except (ValueError, UnicodeDecodeError, RecursionError):
        return None
    return value if isinstance(value, dict) else None


def message(data):
    """The code and the message of an error answer, for a log line.

    Azure Storage answers XML, Microsoft Entra JSON as OAuth states it. The
    first line only: the rest is a request ID and a time.
    """
    value = parsed(data)
    if value is not None:
        code, text = value.get("error", ""), value.get("error_description", "")
        if not isinstance(code, str) or not isinstance(text, str):
            return ""
    else:
        try:
            root = tree(data)
        except Failed:
            return ""
        code, text = first(root, "Code"), first(root, "Message")
    text = text.strip().splitlines()[0].strip() if text.strip() else ""
    if code or text:
        return f": {clean(code)}{' - ' if code and text else ''}{clean(text, 400).rstrip('. ')}"
    return ""


def quote(text, safe=""):
    return urllib.parse.quote(text, safe=safe)


# -------------------------------------------------------------- credentials
def web_identity_token(url, request_token):
    """The job's OIDC token for Microsoft Entra, from the address the runner gives."""
    origin = Origin(url)
    if not origin.path.startswith("/"):
        raise Failed("an address is not https://<host>")
    query = origin.query + ("&" if origin.query else "") + "audience=" + quote(AUDIENCE)

    def make_headers():
        return {"Authorization": f"bearer {request_token}", "Accept": "application/json"}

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


def access_token(cfg, web_token):
    """An access token for Azure Storage, for the OIDC token. Returns {"token", "until", "life"}.

    The OIDC token is the client assertion: there is no client secret.
    """
    origin = Origin(LOGIN_ORIGIN)
    body = urllib.parse.urlencode({
        "grant_type": "client_credentials", "client_id": cfg["client"], "scope": SCOPE,
        "client_assertion_type": ASSERTION, "client_assertion": web_token,
    }).encode("ascii")

    def make_headers():
        return {"Content-Type": "application/x-www-form-urlencoded", "Accept": "application/json"}

    try:
        asked = time.monotonic()
        status, data = origin.call("exchanging the OIDC token", "POST", f"/{cfg['tenant']}/oauth2/v2.0/token",
                                   make_headers, body=body)
    finally:
        origin.close()
    if status != 200:
        raise Failed(f"exchanging the OIDC token: Microsoft Entra answered {status}{message(data)}. The app "
                     f"registration or managed identity {cfg['client']} needs a federated credential with the issuer "
                     f"https://token.actions.githubusercontent.com, the audience {AUDIENCE} and the `sub` of this "
                     "job's token as its subject, in the tenant tenant_id names.")
    value = parsed(data) or {}
    token, life, kind = value.get("access_token"), value.get("expires_in"), value.get("token_type")
    if isinstance(life, str) and re.fullmatch(r"[0-9]{1,6}", life):
        life = int(life)
    if not isinstance(token, str) or not TOKEN_RE.fullmatch(token) or not isinstance(kind, str) \
            or kind.lower() != "bearer":
        raise Failed("exchanging the OIDC token: the answer holds no bearer token")
    secret(token)
    if isinstance(life, bool) or not isinstance(life, int) or not MIN_LIFE <= life <= MAX_LIFE:
        raise Failed(f"exchanging the OIDC token: the answer does not say the token lives {MIN_LIFE} to {MAX_LIFE} "
                     "seconds")
    return {"token": token, "until": asked + life - SLACK, "life": life}


# ------------------------------------------------------------------- deploy
class Blob:
    """Requests to the Blob service of one storage account with the access token."""

    def __init__(self, cfg, creds):
        self.origin = Origin(BLOB_ORIGIN.format(account=cfg["account"]))
        self.creds = creds

    def call(self, what, method, name="", query=(), source=None, extra=()):
        """name is the blob name, not encoded yet; empty is the container. Returns (status, data)."""
        target = f"/{CONTAINER}" + (f"/{quote(name, safe='/')}" if name else "")
        if query:
            target += "?" + "&".join(f"{quote(k)}={quote(v)}" for k, v in query)

        def make_headers():
            if time.monotonic() > self.creds["until"]:
                raise Failed(f"{what}: the access token is {(self.creds['life'] - SLACK) // 60} minutes old and is "
                             "not renewed. The deploy takes longer than the token lives; deploy fewer or smaller "
                             "files in one run.")
            headers = {"Authorization": f"Bearer {self.creds['token']}", "x-ms-version": API_VERSION,
                       "x-ms-date": time.strftime("%a, %d %b %Y %H:%M:%S GMT", time.gmtime()),
                       "Accept": "application/xml"}
            headers.update(extra)
            return headers

        try:
            return self.origin.call(what, method, target, make_headers, source=source, write=method != "GET")
        except Unsure:
            raise
        except Failed as exc:
            if "no connection to" in str(exc):
                raise Failed(f"{exc}. A storage account that does not exist has no such host: check storage_account.")
            raise

    def close(self):
        self.origin.close()


def refused(status, data, what, cfg):
    said = f"{what}: Azure Storage answered {status}{message(data)}."
    if status in (401, 403):
        return Failed(f"{said} {cfg['client']} needs the role Storage Blob Data Contributor on the storage account "
                      f"'{cfg['account']}' or on its {CONTAINER} container (a new role assignment takes a few minutes "
                      "to apply), and the account's firewall must let the runner in.")
    if status == 404:
        return Failed(f"{said} The storage account '{cfg['account']}' has no {CONTAINER} container: enable the "
                      "static website on the account first.")
    if status in (409, 412):
        return Failed(f"{said} The blob has snapshots or a lease; this deploy does not delete snapshots and breaks "
                      "no lease.")
    return Failed(said)


def upload(blob, cfg, files, counts):
    # Pages last: a page that is live names files that are there already.
    order = [f for f in files if f[3] != "text/html"] + [f for f in files if f[3] == "text/html"]
    for key, path, _, ctype in order:
        what = f"uploading '{clean(key)}'"
        status, data = blob.call(what, "PUT", key, source=path,
                                 extra={"x-ms-blob-type": "BlockBlob", "x-ms-blob-content-type": ctype,
                                        "Content-Type": ctype})
        if status >= 300:
            raise refused(status, data, what, cfg)
        if status != 201:
            raise Unsure(f"{what}: Azure Storage answered {status}, not 201. Azure may have taken it")
        counts["uploaded"] += 1
    note(f"Uploaded {len(order)} file(s) to {cfg['account']}/{CONTAINER}/{cfg['prefix']}")


def children(element, name):
    return [child for child in element if local(child) == name]


def listed(blob, cfg):
    """(the name of every blob under the prefix, the directories among them).

    Fails when the listing cannot be read whole.
    """
    what = "listing the container"
    lead = f"{cfg['prefix']}/" if cfg["prefix"] else ""
    names, folders = [], []
    marker = ""
    for _ in range(MAX_PAGES):
        query = [("restype", "container"), ("comp", "list"), ("maxresults", str(PAGE))]
        if lead:
            query.append(("prefix", lead))
        if marker:
            query.append(("marker", marker))
        status, data = blob.call(what, "GET", query=query)
        if status != 200:
            raise refused(status, data, what, cfg)
        root = tree(data)
        if root is None or local(root) != "EnumerationResults":
            raise Failed(f"{what}: the answer is not a listing")
        blobs, nexts = children(root, "Blobs"), children(root, "NextMarker")
        if len(blobs) != 1 or len(nexts) != 1:
            raise Failed(f"{what}: the answer is cut short: it does not say whether there is a next page")
        for entry in blobs[0]:
            found = children(entry, "Name")
            if local(entry) != "Blob" or len(found) != 1:
                raise Failed(f"{what}: the answer holds an entry that is not one blob with one name")
            name = found[0].text or ""
            if found[0].get("Encoded") == "true":
                name = urllib.parse.unquote(name, errors="strict")
            if not name or not name.startswith(lead):
                raise Failed(f"{what}: the answer holds a name outside the prefix")
            kinds = [first(properties, "ResourceType") for properties in children(entry, "Properties")]
            (folders if "directory" in kinds else names).append(name)
        following = nexts[0].text or ""
        if not following:
            return names, folders
        if following == marker:
            raise Failed(f"{what}: the answer names the page it is as the next page")
        marker = following
    raise Failed(f"{what}: more than {MAX_PAGES} pages")


def remove(blob, cfg, files, counts):
    keep = {key for key, _, _, _ in files}
    try:
        names, folders = listed(blob, cfg)
    except UnicodeDecodeError:
        raise Failed("listing the container: the answer holds a name that is not UTF-8")
    lost = sorted(keep - set(names))
    if lost:
        raise Failed(f"listing the container: the answer does not hold '{clean(lost[0])}', which this run uploaded. "
                     "Its names cannot be compared with the files of the payload; nothing was deleted.")
    # A blob named as a directory of the payload is one: an account with a
    # hierarchical namespace lists its directories.
    parents = {key[:i] for key in keep for i, c in enumerate(key) if c == "/"}
    gone = sorted(set(names) - keep - parents)
    kept = sorted((set(names) & parents) | set(folders))
    if kept:
        note(f"Left {len(kept)} directory entry(ies) of the listing as they are; the first is '{clean(kept[0])}'.")
    if len(gone) > cfg["max"]:
        raise Failed(f"sync_delete would delete {len(gone)} blob(s), more than max_deletes ({cfg['max']}); nothing "
                     f"was deleted. The first is '{clean(gone[0])}'. If publish_dir is the right directory, raise "
                     "max_deletes for this run.")
    for key in gone:
        what = f"deleting '{clean(key)}'"
        status, data = blob.call(what, "DELETE", key)
        if status == 404 and blob.origin.unclear and "BlobNotFound" in message(data):
            # The try before this one got no clear answer and Azure took it.
            note(f"{what}: the blob is gone after a try that got no clear answer")
        elif status >= 300:
            raise refused(status, data, what, cfg)
        elif status != 202:
            raise Unsure(f"{what}: Azure Storage answered {status}, not 202. Azure may have taken it")
        counts["deleted"] += 1
        note(f"Deleted {clean(key)}")


def deploy(args):
    request_token = secret(os.environ.pop("ACTIONS_ID_TOKEN_REQUEST_TOKEN", ""))
    request_url = os.environ.pop("ACTIONS_ID_TOKEN_REQUEST_URL", "")
    cfg = settings(args)
    files = files_of(args["payload"], cfg["prefix"])
    if not re.fullmatch(r"[\x21-\x7e]+", request_token) or not request_url:
        raise Failed("the job has no OIDC request token. The job that calls this workflow must grant "
                     "`id-token: write`.")
    creds = access_token(cfg, web_identity_token(request_url, request_token))
    note(f"Signed in as {cfg['client']} for {creds['life']} seconds.")
    blob = Blob(cfg, creds)
    counts = {"uploaded": 0, "deleted": 0}
    step = "upload"
    try:
        try:
            upload(blob, cfg, files, counts)
            if cfg["delete"]:
                step = "delete"
                remove(blob, cfg, files, counts)
        finally:
            blob.close()
            # The writes Azure answered, when the deploy fails too.
            print(f"uploaded={counts['uploaded']}", flush=True)
            print(f"deleted={counts['deleted']}", flush=True)
    except Unsure:
        print(f"unsure={step}", flush=True)
        raise
    print("state=done")
    return 0


def main(argv):
    usage = ("usage: azure_blob.py payload PAYLOAD_DIR | check NAME=value ... | deploy NAME=value ...\n"
             f"       NAME: {', '.join(NAMES)}, each once")
    try:
        if len(argv) == 3 and argv[1] == "payload":
            files = files_of(argv[2])
        elif len(argv) == 2 + len(NAMES) and argv[1] in ("check", "deploy"):
            args = dict(item.split("=", 1) for item in argv[2:] if "=" in item)
            if sorted(args) != sorted(NAMES):
                print(usage, file=sys.stderr)
                return 2
            if argv[1] == "deploy":
                return deploy(args)
            files = files_of(args["payload"], settings(args)["prefix"])
        else:
            print(usage, file=sys.stderr)
            return 2
    except Failed as exc:
        print(f"::error::azure_blob: {clean(exc, 900)}", file=sys.stderr)
        return 1
    except Exception as exc:  # no traceback: its text could hold what clean() blanks
        print(f"::error::azure_blob: stopped on {clean(type(exc).__name__)}: {clean(exc)}", file=sys.stderr)
        return 1
    print(f"files={len(files)}")
    print(f"bytes={sum(size for _, _, size, _ in files)}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
