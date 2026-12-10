#!/usr/bin/env python3
"""Send a directory of files to an Alibaba Cloud OSS bucket with a GitHub OIDC token, and check one first.

    /usr/bin/python3 -I alicloud_oss.py payload PAYLOAD_DIR
    /usr/bin/python3 -I alicloud_oss.py check NAME=value ...
    env ACTIONS_ID_TOKEN_REQUEST_URL=... ACTIONS_ID_TOKEN_REQUEST_TOKEN=... \
        /usr/bin/python3 -I alicloud_oss.py deploy NAME=value ...

    NAME is payload, bucket, region, prefix, provider, role, delete, whole
    and max; each is given once.

payload  The files only. Refused: anything but regular files and
         directories, an empty tree, a name that is not UTF-8 or holds a
         control character or a backslash, a name that starts with a dot
         other than .well-known, __MACOSX, a file over 5 GiB and an object
         name over 1023 bytes. Prints files=<n> and bytes=<n>.
check    The same, and the settings: the bucket, the region, the prefix,
         the OIDC provider ARN, the role ARN. Nothing is read but the
         payload and nothing is contacted.
deploy   The checks, then:

    GET  ACTIONS_ID_TOKEN_REQUEST_URL&audience=sts.aliyuncs.com
                                           the job's OIDC token
    POST sts.aliyuncs.com/?Action=AssumeRoleWithOIDC
                                           an STS key and security token
                                           for the role, with the OIDC
                                           token in the form body
    PUT  <bucket>.oss-<region>.aliyuncs.com/<name>
                                           each file (PutObject), other
                                           files before .html files
    GET  <bucket>.oss-<region>.aliyuncs.com/?list-type=2
    DELETE .../<name>                      with delete=true: each object
                                           under the prefix that is not a
                                           file of the payload

Every OSS request is signed with OSS4-HMAC-SHA256 (signature V4) and
carries the STS security token in x-oss-security-token.

No aliyun CLI, no ossutil and no SDK: the Python standard library. This
process reads the files under the payload and nothing else of the runner:
no ~/.aliyun, no ALIBABA_CLOUD_* variable, no proxy setting. It starts no
other program.

The OIDC request token is read from the environment and removed from it at
once; it goes to ACTIONS_ID_TOKEN_REQUEST_URL only. The OIDC token goes to
sts.aliyuncs.com only, and the STS key signs requests to
<bucket>.oss-<region>.aliyuncs.com only. All of them stay in this process.
There is no AccessKey secret. No host is taken from a variable or an
answer. The parts of a host an argument gives are the bucket (3 to 63
lowercase letters, digits and hyphens, no dot) and the region (a region ID
such as cn-hangzhou): a redirect is an error, never followed. Plain http
is taken for 127.0.0.1 only, where the tests run a stand-in. Nothing secret
is printed: a message of a service is cut to printable ASCII and every
token is blanked in it.

A request that gets no answer, a 429 or a 5xx is tried again, an upload
and a delete too: each names its object, so the second try leaves what the
first would. When the last try of an upload or a delete gets no clear
answer either (no answer, a 5xx, a redirect, an answer that is too long or
a 2xx that is not the one of that request), OSS may have taken it: the
message says so and unsure=<upload|delete> is printed.

Nothing is deleted before every file is uploaded, nothing when the listing
cannot be read whole or lacks a file this run uploaded, and nothing when
more objects than max would go. With delete=true an empty prefix is
refused unless whole=true: the deletes would reach every object of the
bucket. An empty payload is refused before any request, so it cannot empty
the bucket.

Prints uploaded=<n> and deleted=<n>, the writes OSS answered, also when
the deploy fails; then state=done on stdout; progress goes to stderr. Exit 0
done, 1 refused or failed, 2 usage.
Runs on the macOS system Python (3.9).
"""
import calendar
import hashlib
import hmac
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

# The addresses. No variable or answer changes them; the bucket and the
# region are the parts arguments give, each checked against a pattern.
STS_ORIGIN = "https://sts.aliyuncs.com"
OSS_ORIGIN = "https://{bucket}.oss-{region}.aliyuncs.com"

AGENT = "ci-helpers-alicloud-deploy"
AUDIENCE = "sts.aliyuncs.com"  # the client ID the RAM OIDC provider lists
STS_VERSION = "2015-04-01"
SESSION = "ci-helpers-alicloud-deploy"  # RoleSessionName
DURATION = 3600         # seconds asked for; the role's maximum session duration caps it
ALGORITHM = "OSS4-HMAC-SHA256"
UNSIGNED = "UNSIGNED-PAYLOAD"
SLACK = 60              # seconds before its end the STS token is no longer used
MIN_LIFE, MAX_LIFE = 120, 43260  # seconds of an STS token that is taken
TIMEOUT = 60            # one read or write on a connection
TRIES = 4               # one request, when it may be tried again
LIMIT = 16 << 20        # of an answer that is read; a page of a listing is about 1 MiB
MAX_FILE = 5 << 30      # one PutObject
MAX_NAME = 1023         # bytes of an object name
PAGE = 1000             # objects in one page of a listing, the most OSS gives
MAX_PAGES = 10000       # of a listing
NAMES = ("payload", "bucket", "region", "prefix", "provider", "role", "delete", "whole", "max")
MAX_DELETES = 1000000   # the most max_deletes takes

# An ASCII host name or IPv4 address and an optional port. http.client would
# IDNA-encode a look-alike such as U+FF45 into another, real host name.
NETLOC_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9.-]{0,252}(:[0-9]{1,5})?")
BAD_CHARS = re.compile("[\\x00-\\x1f\\x7f-\\x9f\\\\\ufffe\uffff]")
BUCKET_RE = re.compile(r"[a-z0-9][a-z0-9-]{1,61}[a-z0-9]")
REGION_RE = re.compile(r"[a-z]{2}-[a-z]{2,20}(-[a-z]{2,20})?(-[0-9]{1,2})?")
PREFIX_RE = re.compile(r"[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*/?")
PROVIDER_RE = re.compile(r"acs:ram::([0-9]{10,20}):oidc-provider/[A-Za-z0-9._-]{1,128}")
ROLE_RE = re.compile(r"acs:ram::([0-9]{10,20}):role/[A-Za-z0-9._@-]{1,64}")
JWT_RE = re.compile(r"[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+")
KEY_ID_RE = re.compile(r"[A-Za-z0-9.]{1,128}")
SECRET_RE = re.compile(r"[A-Za-z0-9._~+/=-]{1,256}")
TOKEN_RE = re.compile(r"[A-Za-z0-9._~+/=-]{1,16384}")
EXPIRES_RE = re.compile(r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z")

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
    """The last try of an upload or a delete got no clear answer: OSS may have taken it."""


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
def check_bucket(name):
    if not name:
        raise Failed("bucket is empty; it is the name of the OSS bucket")
    if not BUCKET_RE.fullmatch(name):
        raise Failed("bucket is not an OSS bucket name: 3 to 63 lowercase letters, digits and hyphens, starting and "
                     "ending with a letter or a digit. A URL, a host name, an endpoint or an oss:// address is not "
                     "taken.")
    return name


def check_region(region):
    if not region:
        raise Failed("region is empty; it is the region ID of the bucket, such as cn-hangzhou")
    # cn-hangzhou-internal would name the VPC endpoint, which a hosted runner cannot reach.
    if len(region) > 40 or not REGION_RE.fullmatch(region) or region.endswith("-internal"):
        raise Failed("region is not a region ID such as cn-hangzhou or ap-southeast-1. An endpoint "
                     "(oss-cn-hangzhou.aliyuncs.com), a URL, a name with 'oss-' in front or '-internal' at the "
                     "end is not taken.")
    return region


def check_prefix(prefix):
    """The name prefix with no slash at its end; empty is the top of the bucket."""
    if not prefix:
        return ""
    if len(prefix) > 512 or not PREFIX_RE.fullmatch(prefix) \
            or any(part in (".", "..") for part in prefix.rstrip("/").split("/")):
        raise Failed("prefix is not a name prefix: letters, digits, '.', '_' and '-' in parts divided by one '/', "
                     "with no '/' at the start and no '.' or '..' part")
    return prefix.rstrip("/")


def check_arns(provider, role):
    """The OIDC provider ARN and the role ARN, of one account."""
    if not provider:
        raise Failed("oidc_provider_arn is empty; it is the ARN of the RAM OIDC provider for GitHub")
    if not role:
        raise Failed("role_arn is empty; it is the ARN of the RAM role the deploy job assumes")
    got_provider = PROVIDER_RE.fullmatch(provider)
    if not got_provider:
        raise Failed("oidc_provider_arn is not acs:ram::<account ID>:oidc-provider/<name>")
    got_role = ROLE_RE.fullmatch(role)
    if not got_role:
        raise Failed("role_arn is not acs:ram::<account ID>:role/<name>")
    if got_provider.group(1) != got_role.group(1):
        raise Failed("oidc_provider_arn and role_arn name two accounts; the role trusts an OIDC provider of its own "
                     "account")
    return provider, role


def check_delete(value):
    if value not in ("true", "false"):
        raise Failed("sync_delete must be true or false")
    return value == "true"


def check_whole(value):
    if value not in ("true", "false"):
        raise Failed("sync_delete_whole_bucket must be true or false")
    return value == "true"


def check_max(value):
    if not re.fullmatch(r"[0-9]{1,7}", value) or int(value) > MAX_DELETES:
        raise Failed(f"max_deletes must be a whole number from 0 to {MAX_DELETES}")
    return int(value)


def settings(args):
    """The settings, checked. Returns a dict."""
    provider, role = check_arns(args["provider"], args["role"])
    cfg = {
        "bucket": check_bucket(args["bucket"]),
        "region": check_region(args["region"]),
        "prefix": check_prefix(args["prefix"]),
        "provider": provider,
        "role": role,
        "delete": check_delete(args["delete"]),
        "whole": check_whole(args["whole"]),
        "max": check_max(args["max"]),
    }
    if cfg["delete"] and not cfg["prefix"] and not cfg["whole"]:
        raise Failed("sync_delete with an empty prefix would delete every object of the bucket that is not a file "
                     "of this deploy. Set a prefix, or set sync_delete_whole_bucket to true when the bucket holds "
                     "this site and nothing else.")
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
    """[(object name, path, size, content type)] for every file under root, in name order."""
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
                raise Failed(f"'{shown(rel)}' is over 5 GiB, the most one PutObject to OSS takes")
            key = lead + rel
            if len(key.encode("utf-8")) > MAX_NAME:
                raise Failed(f"the object name of '{shown(rel)}' is over {MAX_NAME} bytes, the most OSS takes")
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
        request that changes something: it names its object, so a second
        try leaves what the first would. When no try of it is refused and
        the last gets no answer, a 5xx, a redirect or an answer that is too
        long, it raises Unsure. self.unclear then says whether a try
        before the one that was answered got no clear answer.
        """
        maybe = ". OSS may have taken it" if write else ""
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

    STS answers JSON, OSS XML; both name a Code and a Message. The first
    line only.
    """
    value = parsed(data)
    if value is not None:
        code, text = value.get("Code", ""), value.get("Message", "")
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
    """RFC 3986: every byte but A-Z a-z 0-9 - _ . ~ (and safe) is escaped."""
    return urllib.parse.quote(text, safe=safe)


# -------------------------------------------------------------- credentials
def web_identity_token(url, request_token):
    """The job's OIDC token for Alibaba Cloud STS, from the address the runner gives."""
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


def iso_now():
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())


def sts_credentials(cfg, web_token):
    """An STS key for the role, for the OIDC token. Returns {"id", "secret", "token", "until", "life"}.

    AssumeRoleWithOIDC takes no signature: the OIDC token is the proof.
    It goes in the form body, never in the address.
    """
    origin = Origin(STS_ORIGIN)
    body = urllib.parse.urlencode({
        "RoleArn": cfg["role"], "OIDCProviderArn": cfg["provider"], "OIDCToken": web_token,
        "RoleSessionName": SESSION, "DurationSeconds": str(DURATION),
    }).encode("ascii")

    def make_headers():
        return {"Content-Type": "application/x-www-form-urlencoded", "Accept": "application/json"}

    query = urllib.parse.urlencode([("Action", "AssumeRoleWithOIDC"), ("Format", "JSON"), ("Version", STS_VERSION),
                                    ("Timestamp", iso_now())])
    try:
        status, data = origin.call("exchanging the OIDC token", "POST", f"/?{query}", make_headers, body=body)
    finally:
        origin.close()
    if status != 200:
        raise Failed(f"exchanging the OIDC token: STS answered {status}{message(data)}. The RAM role {cfg['role']} "
                     f"needs a trust policy that names the OIDC provider {cfg['provider']}, and that provider the "
                     f"issuer https://token.actions.githubusercontent.com and the client ID {AUDIENCE}; the "
                     "condition on oidc:sub must match this job's token.")
    creds = (parsed(data) or {}).get("Credentials")
    creds = creds if isinstance(creds, dict) else {}
    key_id, key, token, expires = (creds.get(k) for k in ("AccessKeyId", "AccessKeySecret", "SecurityToken",
                                                          "Expiration"))
    if not isinstance(key_id, str) or not KEY_ID_RE.fullmatch(key_id) or not isinstance(key, str) \
            or not SECRET_RE.fullmatch(key) or not isinstance(token, str) or not TOKEN_RE.fullmatch(token):
        raise Failed("exchanging the OIDC token: the answer holds no STS key and security token")
    secret(key_id)
    secret(key)
    secret(token)
    life = None
    if isinstance(expires, str) and EXPIRES_RE.fullmatch(expires):
        try:
            life = calendar.timegm(time.strptime(expires, "%Y-%m-%dT%H:%M:%SZ")) - int(time.time())
        except ValueError:
            life = None
    if life is None or not MIN_LIFE <= life <= MAX_LIFE:
        raise Failed(f"exchanging the OIDC token: the answer does not say the STS key lives {MIN_LIFE} to {MAX_LIFE} "
                     "seconds from now")
    return {"id": key_id, "secret": key, "token": token, "until": time.monotonic() + life - SLACK, "life": life}


# --------------------------------------------------------------- signature
def canonical_query(query):
    """Sorted by escaped name; a parameter with no value is its name alone."""
    pairs = sorted((quote(k), quote(v)) for k, v in query)
    return "&".join(f"{k}={v}" if v else k for k, v in pairs)


def signed_headers(creds, region, method, uri, query, extra, now):
    """The headers of an OSS request signed with OSS4-HMAC-SHA256.

    uri is /<bucket>/<object name, escaped but for '/'>. Every x-oss-*
    header and Content-Type are signed; the body is not hashed.
    """
    stamp = time.strftime("%Y%m%dT%H%M%SZ", now)
    day = stamp[:8]
    headers = {"x-oss-date": stamp, "x-oss-content-sha256": UNSIGNED, "x-oss-security-token": creds["token"]}
    headers.update(extra)
    signed = sorted((k.lower(), str(v).strip()) for k, v in headers.items()
                    if k.lower().startswith("x-oss-") or k.lower() in ("content-type", "content-md5"))
    request = "\n".join([method, uri, canonical_query(query), "".join(f"{k}:{v}\n" for k, v in signed), "",
                         UNSIGNED])
    scope = f"{day}/{region}/oss/aliyun_v4_request"
    to_sign = "\n".join([ALGORITHM, stamp, scope, hashlib.sha256(request.encode("utf-8")).hexdigest()])
    key = ("aliyun_v4" + creds["secret"]).encode("utf-8")
    for part in (day, region, "oss", "aliyun_v4_request"):
        key = hmac.new(key, part.encode("utf-8"), hashlib.sha256).digest()
    signature = hmac.new(key, to_sign.encode("utf-8"), hashlib.sha256).hexdigest()
    headers["Authorization"] = f"{ALGORITHM} Credential={creds['id']}/{scope},Signature={signature}"
    return headers


# ------------------------------------------------------------------- deploy
class Bucket:
    """Signed requests to one OSS bucket with the STS key."""

    def __init__(self, cfg, creds):
        self.origin = Origin(OSS_ORIGIN.format(bucket=cfg["bucket"], region=cfg["region"]))
        self.cfg = cfg
        self.creds = creds

    def call(self, what, method, name="", query=(), source=None, extra=()):
        """name is the object name, not escaped yet; empty is the bucket. Returns (status, data)."""
        path = "/" + quote(name, safe="/")
        target = path + ("?" + "&".join(f"{quote(k)}={quote(v)}" for k, v in query) if query else "")
        uri = f"/{self.cfg['bucket']}{path}"

        def make_headers():
            if time.monotonic() > self.creds["until"]:
                raise Failed(f"{what}: the STS key is {(self.creds['life'] - SLACK) // 60} minutes old and is not "
                             "renewed. The deploy takes longer than the key lives; deploy fewer or smaller files in "
                             "one run.")
            headers = signed_headers(self.creds, self.cfg["region"], method, uri, query, dict(extra), time.gmtime())
            headers["Accept"] = "application/xml"
            return headers

        try:
            return self.origin.call(what, method, target, make_headers, source=source, write=method != "GET")
        except Unsure:
            raise
        except Failed as exc:
            if "no connection to" in str(exc):
                raise Failed(f"{exc}. A bucket that does not exist, or a region that is not the bucket's, has no "
                             "such host: check bucket and region.")
            raise

    def close(self):
        self.origin.close()


def refused(status, data, what, cfg):
    said = f"{what}: OSS answered {status}{message(data)}."
    if status in (401, 403):
        return Failed(f"{said} The RAM role {cfg['role']} needs oss:PutObject, oss:ListObjects and oss:DeleteObject "
                      f"on acs:oss:*:*:{cfg['bucket']} and its objects under the prefix, the bucket must be in "
                      f"{cfg['region']}, and a bucket policy or an IP rule must let the runner in.")
    if status == 404:
        return Failed(f"{said} The bucket '{cfg['bucket']}' is not in {cfg['region']}, or does not exist.")
    return Failed(said)


def upload(bucket, cfg, files, counts):
    # Pages last: a page that is live names files that are there already.
    order = [f for f in files if f[3] != "text/html"] + [f for f in files if f[3] == "text/html"]
    for key, path, _, ctype in order:
        what = f"uploading '{clean(key)}'"
        status, data = bucket.call(what, "PUT", key, source=path, extra={"Content-Type": ctype})
        if status >= 300:
            raise refused(status, data, what, cfg)
        if status != 200:
            raise Unsure(f"{what}: OSS answered {status}, not 200. OSS may have taken it")
        counts["uploaded"] += 1
    note(f"Uploaded {len(order)} file(s) to oss://{cfg['bucket']}/{cfg['prefix']}")


def children(element, name):
    return [child for child in element if local(child) == name]


def listed(bucket, cfg):
    """The name of every object under the prefix. Fails when the listing cannot be read whole."""
    what = "listing the bucket"
    lead = f"{cfg['prefix']}/" if cfg["prefix"] else ""
    names = []
    marker = ""
    for _ in range(MAX_PAGES):
        query = [("list-type", "2"), ("max-keys", str(PAGE)), ("encoding-type", "url")]
        if lead:
            query.append(("prefix", lead))
        if marker:
            query.append(("continuation-token", marker))
        status, data = bucket.call(what, "GET", query=query)
        if status != 200:
            raise refused(status, data, what, cfg)
        root = tree(data)
        if root is None or local(root) != "ListBucketResult":
            raise Failed(f"{what}: the answer is not a listing")
        truncated, encodings = children(root, "IsTruncated"), children(root, "EncodingType")
        if len(truncated) != 1 or (truncated[0].text or "") not in ("true", "false"):
            raise Failed(f"{what}: the answer is cut short: it does not say whether there is a next page")
        encoded = len(encodings) == 1 and (encodings[0].text or "") == "url"
        if len(encodings) > 1 or (encodings and not encoded):
            raise Failed(f"{what}: the answer names an encoding of its names this client does not read")

        def plain(text):
            return urllib.parse.unquote(text, errors="strict") if encoded else text

        for entry in children(root, "Contents"):
            found = children(entry, "Key")
            if len(found) != 1:
                raise Failed(f"{what}: the answer holds an entry that is not one object with one name")
            name = plain(found[0].text or "")
            if not name or not name.startswith(lead):
                raise Failed(f"{what}: the answer holds a name outside the prefix")
            names.append(name)
        if truncated[0].text == "false":
            return names
        nexts = children(root, "NextContinuationToken")
        following = plain(nexts[0].text or "") if len(nexts) == 1 else ""
        if not following:
            raise Failed(f"{what}: the answer says there is a next page and names none")
        if following == marker:
            raise Failed(f"{what}: the answer names the page it is as the next page")
        marker = following
    raise Failed(f"{what}: more than {MAX_PAGES} pages")


def remove(bucket, cfg, files, counts):
    keep = {key for key, _, _, _ in files}
    try:
        names = listed(bucket, cfg)
    except UnicodeDecodeError:
        raise Failed("listing the bucket: the answer holds a name that is not UTF-8")
    lost = sorted(keep - set(names))
    if lost:
        raise Failed(f"listing the bucket: the answer does not hold '{clean(lost[0])}', which this run uploaded. "
                     "Its names cannot be compared with the files of the payload; nothing was deleted.")
    # A folder object (a name that ends with '/', as the console makes one)
    # and an object named as a directory of the payload are left.
    parents = {key[:i] for key in keep for i, c in enumerate(key) if c == "/"}
    gone = sorted(n for n in set(names) - keep - parents if not n.endswith("/"))
    kept = sorted(n for n in set(names) - keep if n in parents or n.endswith("/"))
    if kept:
        note(f"Left {len(kept)} folder object(s) of the listing as they are; the first is '{clean(kept[0])}'.")
    if len(gone) > cfg["max"]:
        raise Failed(f"sync_delete would delete {len(gone)} object(s), more than max_deletes ({cfg['max']}); "
                     f"nothing was deleted. The first is '{clean(gone[0])}'. If publish_dir is the right directory, "
                     "raise max_deletes for this run.")
    for key in gone:
        what = f"deleting '{clean(key)}'"
        status, data = bucket.call(what, "DELETE", key)
        if status >= 300:
            raise refused(status, data, what, cfg)
        if status != 204:
            raise Unsure(f"{what}: OSS answered {status}, not 204. OSS may have taken it")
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
    creds = sts_credentials(cfg, web_identity_token(request_url, request_token))
    note(f"Assumed {cfg['role']} for {creds['life']} seconds.")
    bucket = Bucket(cfg, creds)
    counts = {"uploaded": 0, "deleted": 0}
    step = "upload"
    try:
        try:
            upload(bucket, cfg, files, counts)
            if cfg["delete"]:
                step = "delete"
                remove(bucket, cfg, files, counts)
        finally:
            bucket.close()
            # The writes OSS answered, when the deploy fails too.
            print(f"uploaded={counts['uploaded']}", flush=True)
            print(f"deleted={counts['deleted']}", flush=True)
    except Unsure:
        print(f"unsure={step}", flush=True)
        raise
    print("state=done")
    return 0


def main(argv):
    usage = ("usage: alicloud_oss.py payload PAYLOAD_DIR | check NAME=value ... | deploy NAME=value ...\n"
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
        print(f"::error::alicloud_oss: {clean(exc, 900)}", file=sys.stderr)
        return 1
    except Exception as exc:  # no traceback: its text could hold what clean() blanks
        print(f"::error::alicloud_oss: stopped on {clean(type(exc).__name__)}: {clean(exc)}", file=sys.stderr)
        return 1
    print(f"files={len(files)}")
    print(f"bytes={sum(size for _, _, size, _ in files)}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
