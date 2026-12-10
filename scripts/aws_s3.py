#!/usr/bin/env python3
"""Send a directory of files to an S3 bucket with a GitHub OIDC role, and check one first.

    /usr/bin/python3 -I aws_s3.py payload PAYLOAD_DIR
    /usr/bin/python3 -I aws_s3.py check NAME=value ...
    env ACTIONS_ID_TOKEN_REQUEST_URL=... ACTIONS_ID_TOKEN_REQUEST_TOKEN=... \
        /usr/bin/python3 -I aws_s3.py deploy NAME=value ...

    NAME is payload, bucket, prefix, region, role, distribution, paths,
    delete, whole and max; each is given once.

payload  The files only. Refused: anything but regular files and
         directories, an empty tree, a name that is not UTF-8 or holds a
         control character or a backslash, a name that starts with a dot
         other than .well-known, __MACOSX, a file over 5 GiB and a key over
         1024 bytes. Prints files=<n> and bytes=<n>.
check    The same, and the settings: the bucket name, the key prefix, the
         region, the role ARN, the distribution ID, the invalidation paths.
         Nothing is read but the payload and nothing is contacted.
deploy   The checks, then:

    GET  ACTIONS_ID_TOKEN_REQUEST_URL&audience=sts.amazonaws.com
                                           the job's OIDC token
    POST sts.<region>.amazonaws.com        AssumeRoleWithWebIdentity
    PUT  s3.<region>.amazonaws.com/<bucket>/<key>
                                           each file, other files before
                                           .html files
    GET  s3.<region>.amazonaws.com/<bucket>?list-type=2
    DELETE .../<bucket>/<key>              with delete=true: each key under
                                           the prefix that is not a file of
                                           the payload
    POST cloudfront.amazonaws.com/2020-05-31/distribution/<id>/invalidation
                                           with a distribution

No AWS CLI and no SDK: the Python standard library and Signature Version 4.
This process reads the files under the payload and nothing else of the
runner: no ~/.aws, no AWS_* variable, no proxy setting. It starts no other
program.

The OIDC request token is read from the environment and removed from it at
once; it goes to ACTIONS_ID_TOKEN_REQUEST_URL only. The OIDC token goes to
STS only. The credentials STS answers live for an hour, stay in this
process, and sign requests to the three AWS hosts above only. No host is
taken from an argument, a variable or an answer: a redirect is an error,
never followed. Plain http is taken for 127.0.0.1 only, where the tests run
a stand-in. Nothing secret is printed: a message of a service is cut to
printable ASCII and every token and key is blanked in it.

Nothing is deleted before every file is uploaded, nothing when the listing
cannot be read whole, and nothing when more keys than max would go. With
delete=true an empty prefix is refused unless whole=true: the deletes
would reach every key of the bucket. An empty payload is refused before any
request, so it cannot empty the bucket.

A request that gets no answer or a 5xx is tried again, a write too: a PUT
and a DELETE name their key, so the second try leaves what the first would,
and every try of the invalidation carries the one CallerReference, for
which CloudFront answers the invalidation it already made. When the last
try of a write gets no clear answer either, AWS may have taken it: the
message says so and unsure=<upload|delete|invalidation> is printed.

Prints uploaded=<n> and deleted=<n>, the writes AWS answered, also when the
deploy fails; then invalidation_id=<id> and state=done on stdout; progress
goes to stderr. Exit 0 done, 1 refused or failed, 2 usage.
Runs on the macOS system Python (3.9).
"""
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

# The addresses. No argument, variable or answer changes them.
STS_ORIGIN = "https://sts.{region}.amazonaws.com"
S3_ORIGIN = "https://s3.{region}.amazonaws.com"
CLOUDFRONT_ORIGIN = "https://cloudfront.amazonaws.com"

AGENT = "ci-helpers-aws-deploy"
AUDIENCE = "sts.amazonaws.com"
SESSION = "ci-helpers-aws-deploy"
DURATION = 3600         # seconds the role's credentials live; the least a role allows as its maximum
LIFETIME = DURATION - 60  # seconds they are used for
STS_AGAIN = ("IDPCommunicationError", "Throttling")  # 400s STS documents as worth another try
TIMEOUT = 60            # one read or write on a connection
TRIES = 4               # one request, when it gets no answer or a 5xx
LIMIT = 4 << 20         # of an answer that is read
MAX_FILE = 5 << 30      # one PutObject
MAX_KEY = 1024          # bytes of a key
MAX_PAGES = 10000       # of a listing, 1000 keys each
MAX_PATHS = 100
EMPTY_SHA256 = hashlib.sha256(b"").hexdigest()
NAMES = ("payload", "bucket", "prefix", "region", "role", "distribution", "paths", "delete", "whole", "max")
MAX_DELETES = 1000000   # the most max_deletes takes

# An ASCII host name or IPv4 address and an optional port. http.client would
# IDNA-encode a look-alike such as U+FF45 into another, real host name.
NETLOC_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9.-]{0,252}(:[0-9]{1,5})?")
BAD_CHARS = re.compile(r"[\x00-\x1f\x7f\\]")
BUCKET_RE = re.compile(r"[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]")
PREFIX_RE = re.compile(r"[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*/?")
REGION_RE = re.compile(r"[a-z]{2}-[a-z]+-[0-9]{1,2}")
ROLE_RE = re.compile(r"arn:aws:iam::[0-9]{12}:role/[A-Za-z0-9+=,.@_/-]{1,576}")
DISTRIBUTION_RE = re.compile(r"[A-Z0-9]{8,32}")
PATH_RE = re.compile(r"/[\x21-\x7e]{0,4000}")
JWT_RE = re.compile(r"[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+")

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
    """The last try of a write got no clear answer: AWS may have taken it."""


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
    """Text for a message: no token and no key, printable ASCII, cut short."""
    text = str(text)
    text = blank(text, hidden)
    return re.sub(r"[^\x20-\x7e]", "?", text)[:limit]


def secret(value):
    hidden.append(value)
    return value


# ------------------------------------------------------------- the settings
def check_bucket(name):
    if not name:
        raise Failed("bucket is empty; it is the name of the S3 bucket")
    if not BUCKET_RE.fullmatch(name) or ".." in name or ".-" in name or "-." in name:
        raise Failed("bucket is not an S3 bucket name: 3 to 63 lowercase letters, digits, hyphens and dots, "
                     "with a letter or a digit at each end. An ARN or an s3:// address is not taken.")
    if re.fullmatch(r"[0-9]+(\.[0-9]+){3}", name) or name.startswith(("xn--", "sthree-")) \
            or name.endswith(("-s3alias", "--ol-s3", "--x-s3", "--table-s3", ".mrap")):
        raise Failed("bucket is an IP address, or a name S3 keeps for an access point, a directory bucket "
                     "or a table bucket; this deploy writes to a general purpose bucket by its name")
    return name


def check_prefix(prefix):
    """The key prefix with no slash at its end; empty is the top of the bucket."""
    if not prefix:
        return ""
    if len(prefix) > 512 or not PREFIX_RE.fullmatch(prefix) \
            or any(part in (".", "..") for part in prefix.split("/")):
        raise Failed("prefix is not a key prefix: letters, digits, '.', '_' and '-' in parts divided by one '/', "
                     "with no '/' at the start and no '.' or '..' part")
    return prefix.rstrip("/")


def check_region(region):
    if not REGION_RE.fullmatch(region) or region.startswith("cn-"):
        raise Failed("aws_region is not a region of the aws partition, such as us-east-1. "
                     "The China and GovCloud regions are not taken.")
    return region


def check_role(role):
    if not role:
        raise Failed("role_arn is empty; it is the ARN of the IAM role this job assumes with its OIDC token")
    if not ROLE_RE.fullmatch(role):
        raise Failed("role_arn is not the ARN of an IAM role in the aws partition "
                     "(arn:aws:iam::<12 digits>:role/<name>)")
    return role


def check_distribution(dist):
    if dist and not DISTRIBUTION_RE.fullmatch(dist):
        raise Failed("cloudfront_distribution_id is not a distribution ID (capital letters and digits, "
                     "such as E1A2B3C4D5E6F7). A domain name or an ARN is not taken.")
    return dist


def check_paths(text):
    """The invalidation paths: a list divided by commas or white space."""
    paths = [p for p in re.split(r"[,\s]+", text) if p]
    if not paths:
        raise Failed("invalidation_paths is empty; the default is /*")
    if len(paths) > MAX_PATHS:
        raise Failed(f"invalidation_paths holds more than {MAX_PATHS} paths")
    for path in paths:
        if not PATH_RE.fullmatch(path) or "*" in path[:-1]:
            raise Failed("invalidation_paths holds a path that does not start with '/', is not printable ASCII "
                         "or has a '*' that is not its last character")
    return paths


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
    cfg = settings_of(args)
    if cfg["delete"] and not cfg["prefix"] and not cfg["whole"]:
        raise Failed("sync_delete with an empty prefix would delete every key of the bucket that is not a file of "
                     "this deploy. Set a prefix, or set sync_delete_whole_bucket to true when the bucket holds "
                     "this site and nothing else.")
    return cfg


def settings_of(args):
    return {
        "bucket": check_bucket(args["bucket"]),
        "prefix": check_prefix(args["prefix"]),
        "region": check_region(args["region"]),
        "role": check_role(args["role"]),
        "distribution": check_distribution(args["distribution"]),
        "paths": check_paths(args["paths"]),
        "delete": check_delete(args["delete"]),
        "whole": check_whole(args["whole"]),
        "max": check_max(args["max"]),
    }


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
    """[(key, path, size, content type)] for every file under root, in key order."""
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
                raise Failed(f"'{shown(rel)}' is over 5 GiB, the most one S3 upload takes")
            key = lead + rel
            if len(key.encode("utf-8")) > MAX_KEY:
                raise Failed(f"the key of '{shown(rel)}' is over {MAX_KEY} bytes, the most S3 takes")
            found.append((key, full, size, content_type(rel)))
    if not found:
        raise Failed("there is no file to deploy: publish_dir is empty, or everything in it is left out")
    return sorted(found)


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
        # The Host header, as it is signed.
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

    def call(self, what, method, target, make_headers, body=None, source=None, write=False):
        """One request, tried again when it gets no answer or a 5xx.

        make_headers() is called for each try, so each is signed with its
        own time. body is bytes; source is a file path to send instead.
        Returns (status, data). A redirect raises Failed. write is for a
        request that changes something: when its last try gets no answer, a
        5xx or an answer that is too long, it raises Unsure.
        """
        gave_up = Unsure if write else Failed
        maybe = ". AWS may have taken it" if write else ""
        attempt = 0
        while True:
            attempt += 1
            wait = min(2 ** (attempt - 1), 8)
            handle = None
            sent = False
            if source is not None:
                try:
                    handle = open_file(source)
                except OSError:
                    raise Failed(f"{what}: the file is not a regular file that can be read")
            try:
                headers = dict(make_headers())
                headers["User-Agent"] = AGENT
                if handle is not None:
                    headers["Content-Length"] = str(os.fstat(handle.fileno()).st_size)
                elif body is not None:
                    headers["Content-Length"] = str(len(body))
                sent = True
                status, data = self.once(method, target, headers, handle if handle is not None else body)
            except (OSError, http.client.HTTPException) as exc:
                self.close()
                if attempt >= TRIES:
                    raise gave_up(f"{what}: no answer ({clean(type(exc).__name__)}: {clean(exc)}){maybe}")
                note(f"{what}: no answer, trying again")
                time.sleep(wait)
                continue
            except Failed as exc:
                # An answer that is too long, or credentials too old for
                # this try after a try that got no clear answer.
                if write and (sent or attempt > 1):
                    raise Unsure(f"{str(exc).rstrip('.')}{maybe}")
                raise
            finally:
                if handle is not None:
                    handle.close()
            if status >= 500:
                self.close()
                if attempt >= TRIES:
                    raise gave_up(f"{what}: answered {status}{message(data)}{maybe}")
                note(f"{what}: answered {status}, trying again")
                time.sleep(wait)
                continue
            if 300 <= status < 400:
                self.close()
                raise Failed(f"{what}: answered a redirect ({status}){message(data)}. It is not followed.")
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


def message(data):
    """The code and the message of an error answer, for a log line."""
    try:
        root = tree(data)
    except Failed:
        return ""
    code, text = first(root, "Code"), first(root, "Message")
    if code or text:
        return f": {clean(code)}{' - ' if code and text else ''}{clean(text)}"
    return ""


def quote(text, safe=""):
    """URI encoding as Signature Version 4 states it."""
    return urllib.parse.quote(text, safe="-_.~" + safe)


def digest_hex(data):
    return hashlib.sha256(data).hexdigest()


def sign(method, path, query, headers, payload_hash, key_id, key, region, service, amz_date):
    """The Authorization header of Signature Version 4.

    path is the encoded path as it is sent, query a list of (name, value),
    headers the headers that are signed: lower-case names, host and
    x-amz-date among them.
    """
    names = sorted(headers)
    canonical_query = "&".join(f"{k}={v}" for k, v in sorted((quote(k), quote(v)) for k, v in query))
    canonical = "\n".join([
        method, path, canonical_query,
        "".join(f"{name}:{' '.join(headers[name].split())}\n" for name in names),
        ";".join(names), payload_hash,
    ])
    scope = f"{amz_date[:8]}/{region}/{service}/aws4_request"
    to_sign = "\n".join(["AWS4-HMAC-SHA256", amz_date, scope, digest_hex(canonical.encode("utf-8"))])
    step = ("AWS4" + key).encode("utf-8")
    for part in (amz_date[:8], region, service, "aws4_request"):
        step = hmac.new(step, part.encode("utf-8"), hashlib.sha256).digest()
    signature = hmac.new(step, to_sign.encode("utf-8"), hashlib.sha256).hexdigest()
    return f"AWS4-HMAC-SHA256 Credential={key_id}/{scope}, SignedHeaders={';'.join(names)}, Signature={signature}"


class Aws:
    """Signed requests to one service with the role's credentials."""

    def __init__(self, origin, region, service, creds):
        self.origin = Origin(origin)
        self.region = region
        self.service = service
        self.creds = creds

    def call(self, what, method, path, query=(), body=None, source=None, payload_hash=None, ctype=None):
        """path is not encoded yet. Returns (status, data)."""
        encoded = quote(path, safe="/")
        query = list(query)
        if payload_hash is None:
            payload_hash = digest_hex(body) if body is not None else EMPTY_SHA256
        target = encoded + ("?" + "&".join(f"{quote(k)}={quote(v)}" for k, v in query) if query else "")

        def make_headers():
            if time.monotonic() > self.creds["until"]:
                raise Failed(f"{what}: the role's credentials are {LIFETIME // 60} minutes old and are not renewed. "
                             "The deploy takes longer than they live; deploy fewer or smaller files in one run.")
            amz_date = time.strftime("%Y%m%dT%H%M%SZ", time.gmtime())
            signed = {"host": self.origin.name, "x-amz-date": amz_date, "x-amz-content-sha256": payload_hash,
                      "x-amz-security-token": self.creds["token"]}
            if ctype is not None:
                signed["content-type"] = ctype
            out = dict(signed)
            out["Authorization"] = sign(method, encoded, query, signed, payload_hash, self.creds["id"],
                                        self.creds["key"], self.region, self.service, amz_date)
            return out

        try:
            return self.origin.call(what, method, target, make_headers, body=body, source=source,
                                    write=method != "GET")
        except Unsure:
            raise
        except Failed as exc:
            if self.service == "s3" and "answered a redirect" in str(exc):
                raise Failed(f"{exc} The bucket is in another region than aws_region.")
            raise

    def close(self):
        self.origin.close()


# -------------------------------------------------------------- credentials
def web_identity_token(url, request_token):
    """The job's OIDC token for AWS, from the address the runner gives."""
    origin = Origin(url)
    if not origin.path.startswith("/"):
        raise Failed("an address is not https://<host>")
    query = origin.query + ("&" if origin.query else "") + "audience=" + quote(AUDIENCE)

    def make_headers():
        return {"Host": origin.name, "Authorization": f"bearer {request_token}", "Accept": "application/json"}

    try:
        status, data = origin.call("asking GitHub for the OIDC token", "GET", f"{origin.path}?{query}", make_headers)
    finally:
        origin.close()
    if status != 200:
        raise Failed(f"asking GitHub for the OIDC token: answered {status}. The job that calls this workflow "
                     "must grant `id-token: write`.")
    try:
        value = json.loads(data.decode("utf-8")).get("value")
    except (ValueError, UnicodeDecodeError, AttributeError, RecursionError):
        value = None
    if not isinstance(value, str) or not JWT_RE.fullmatch(value):
        raise Failed("asking GitHub for the OIDC token: the answer holds no token")
    return secret(value)


def assume_role(region, role, web_token):
    """Temporary credentials of the role, from STS. Not a signed request."""
    origin = Origin(STS_ORIGIN.format(region=region))
    body = urllib.parse.urlencode({
        "Action": "AssumeRoleWithWebIdentity", "Version": "2011-06-15", "RoleArn": role,
        "RoleSessionName": SESSION, "DurationSeconds": str(DURATION), "WebIdentityToken": web_token,
    }).encode("ascii")

    def make_headers():
        return {"Host": origin.name, "Content-Type": "application/x-www-form-urlencoded; charset=utf-8",
                "Accept": "application/xml"}

    try:
        for attempt in range(TRIES):
            asked = time.monotonic()
            status, data = origin.call("assuming the role", "POST", "/", make_headers, body=body)
            if status != 400 or first(tree(data), "Code") not in STS_AGAIN or attempt == TRIES - 1:
                break
            note(f"assuming the role: STS answered 400{message(data)}, trying again")
            time.sleep(min(2 ** attempt, 8))
    finally:
        origin.close()
    if status != 200:
        raise Failed(f"assuming the role: STS answered {status}{message(data)}. The role's trust policy must "
                     "name GitHub's OIDC provider (token.actions.githubusercontent.com), the audience "
                     "sts.amazonaws.com and this repository in the `sub` condition.")
    root = tree(data)
    creds = {"id": first(root, "AccessKeyId"), "key": first(root, "SecretAccessKey"),
             "token": first(root, "SessionToken")}
    if not all(re.fullmatch(r"[\x21-\x7e]{1,4096}", value) for value in creds.values()):
        raise Failed("assuming the role: the answer of STS holds no credentials")
    for value in creds.values():
        secret(value)
    creds["until"] = asked + LIFETIME
    return creds


# ------------------------------------------------------------------- deploy
def refused(status, data, what, cfg):
    if status == 403:
        return Failed(f"{what}: AWS answered 403{message(data)}. The role's policy must allow s3:PutObject on "
                      f"the bucket's objects, s3:ListBucket on the bucket and s3:DeleteObject with sync_delete, "
                      "and cloudfront:CreateInvalidation with a distribution.")
    if status == 404:
        return Failed(f"{what}: AWS answered 404{message(data)}. The bucket '{cfg['bucket']}' or the "
                      "distribution is not one this account has.")
    return Failed(f"{what}: AWS answered {status}{message(data)}")


def upload(s3, cfg, files, done):
    """done[0] counts the files S3 answered 200 for, also when one fails."""
    # Pages last: a page that is live names files that are there already.
    order = [f for f in files if f[3] != "text/html"] + [f for f in files if f[3] == "text/html"]
    for key, path, _, ctype in order:
        digest = hashlib.sha256()
        try:
            with open_file(path) as handle:
                for block in iter(lambda: handle.read(1 << 20), b""):
                    digest.update(block)
        except OSError:
            raise Failed(f"'{clean(key)}' is not a regular file that can be read")
        what = f"uploading '{clean(key)}'"
        status, data = s3.call(what, "PUT", f"/{cfg['bucket']}/{key}", source=path,
                               payload_hash=digest.hexdigest(), ctype=ctype)
        if status != 200:
            raise refused(status, data, what, cfg)
        done[0] += 1
    note(f"Uploaded {len(order)} file(s) to s3://{cfg['bucket']}/{cfg['prefix']}")


def listed(s3, cfg):
    """Every key under the prefix. Fails when the listing cannot be read whole."""
    lead = f"{cfg['prefix']}/" if cfg["prefix"] else ""
    keys = []
    token = None
    for _ in range(MAX_PAGES):
        query = [("list-type", "2"), ("encoding-type", "url"), ("max-keys", "1000"), ("prefix", lead)]
        if token is not None:
            query.append(("continuation-token", token))
        status, data = s3.call("listing the bucket", "GET", f"/{cfg['bucket']}", query=query)
        if status != 200:
            raise refused(status, data, "listing the bucket", cfg)
        root = tree(data)
        if root is None or local(root) != "ListBucketResult":
            raise Failed("listing the bucket: the answer is not a listing")
        for element in root.iter():
            if local(element) == "Key":
                key = urllib.parse.unquote_plus(element.text or "", errors="strict")
                if not key or not key.startswith(lead):
                    raise Failed("listing the bucket: the answer holds a key outside the prefix")
                keys.append(key)
        if first(root, "IsTruncated") != "true":
            return keys
        token = first(root, "NextContinuationToken")
        if not token:
            raise Failed("listing the bucket: the answer is cut short and names no next page")
    raise Failed(f"listing the bucket: more than {MAX_PAGES} pages")


def remove(s3, cfg, files, done):
    """done[0] counts the keys S3 answered a delete for, also when one fails."""
    keep = {key for key, _, _, _ in files}
    try:
        gone = sorted(set(listed(s3, cfg)) - keep)
    except UnicodeDecodeError:
        raise Failed("listing the bucket: the answer holds a key that is not UTF-8")
    if len(gone) > cfg["max"]:
        raise Failed(f"sync_delete would delete {len(gone)} key(s), more than max_deletes ({cfg['max']}); nothing "
                     f"was deleted. The first is '{clean(gone[0])}'. If publish_dir is the right directory, raise "
                     "max_deletes for this run.")
    for key in gone:
        what = f"deleting '{clean(key)}'"
        status, data = s3.call(what, "DELETE", f"/{cfg['bucket']}/{key}")
        if status not in (200, 204):
            raise refused(status, data, what, cfg)
        done[0] += 1
        note(f"Deleted {clean(key)}")


def invalidate(creds, cfg):
    reference = f"{SESSION}-{int(time.time())}-{os.urandom(8).hex()}"
    escape = {"&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&apos;"}
    items = "".join("<Path>" + "".join(escape.get(c, c) for c in path) + "</Path>" for path in cfg["paths"])
    body = ('<?xml version="1.0" encoding="UTF-8"?>'
            '<InvalidationBatch xmlns="http://cloudfront.amazonaws.com/doc/2020-05-31/">'
            f"<CallerReference>{reference}</CallerReference>"
            f"<Paths><Quantity>{len(cfg['paths'])}</Quantity><Items>{items}</Items></Paths>"
            "</InvalidationBatch>").encode("utf-8")
    # CloudFront is one service for every region, signed for us-east-1.
    cloudfront = Aws(CLOUDFRONT_ORIGIN, "us-east-1", "cloudfront", creds)
    try:
        status, data = cloudfront.call("invalidating the distribution", "POST",
                                       f"/2020-05-31/distribution/{cfg['distribution']}/invalidation",
                                       body=body, ctype="text/xml")
    finally:
        cloudfront.close()
    if status >= 400:
        raise refused(status, data, "invalidating the distribution", cfg)
    found = first(tree(data), "Id")
    if not re.fullmatch(r"[A-Z0-9]{1,64}", found):
        raise Unsure(f"invalidating the distribution: AWS answered {status} and the answer names no invalidation. "
                     "CloudFront may have made one")
    note(f"Created invalidation {found} of {len(cfg['paths'])} path(s).")
    return found


def deploy(args):
    request_token = secret(os.environ.pop("ACTIONS_ID_TOKEN_REQUEST_TOKEN", ""))
    request_url = os.environ.pop("ACTIONS_ID_TOKEN_REQUEST_URL", "")
    cfg = settings(args)
    files = files_of(args["payload"], cfg["prefix"])
    if not re.fullmatch(r"[\x21-\x7e]+", request_token) or not request_url:
        raise Failed("the job has no OIDC request token. The job that calls this workflow must grant "
                     "`id-token: write`.")
    creds = assume_role(cfg["region"], cfg["role"], web_identity_token(request_url, request_token))
    note(f"Assumed {cfg['role']} for {DURATION} seconds.")
    s3 = Aws(S3_ORIGIN.format(region=cfg["region"]), cfg["region"], "s3", creds)
    uploaded, deleted = [0], [0]
    found = ""
    step = "upload"
    try:
        try:
            upload(s3, cfg, files, uploaded)
            if cfg["delete"]:
                step = "delete"
                remove(s3, cfg, files, deleted)
        finally:
            s3.close()
            # The writes S3 answered, when the deploy fails too.
            print(f"uploaded={uploaded[0]}", flush=True)
            print(f"deleted={deleted[0]}", flush=True)
        if cfg["distribution"]:
            step = "invalidation"
            found = invalidate(creds, cfg)
    except Unsure:
        print(f"unsure={step}", flush=True)
        raise
    print(f"invalidation_id={found}")
    print("state=done")
    return 0


def main(argv):
    usage = ("usage: aws_s3.py payload PAYLOAD_DIR | check NAME=value ... | deploy NAME=value ...\n"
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
        print(f"::error::aws_s3: {clean(exc, 900)}", file=sys.stderr)
        return 1
    except Exception as exc:  # no traceback: its text could hold what clean() blanks
        print(f"::error::aws_s3: stopped on {clean(type(exc).__name__)}: {clean(exc)}", file=sys.stderr)
        return 1
    print(f"files={len(files)}")
    print(f"bytes={sum(size for _, _, size, _ in files)}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
