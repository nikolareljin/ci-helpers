#!/usr/bin/env python3
"""The extension zip and the three stores, for scripts/browser_extension_publish.sh.

    python3 -I browser_extension_publish.py zip <extension-dir> <out.zip>
    python3 -I browser_extension_publish.py info <extension.zip>
    python3 -I browser_extension_publish.py exists firefox <gecko-id> <version>
    env CHROME_CLIENT_ID=... CHROME_CLIENT_SECRET=... CHROME_REFRESH_TOKEN=... \\
      python3 -I browser_extension_publish.py publish chrome <zip> <version> <publisher-id> <item-id>
    env AMO_API_KEY=... AMO_API_SECRET=... \\
      python3 -I browser_extension_publish.py publish firefox <zip> <version> <gecko-id> listed|unlisted
    env EDGE_CLIENT_ID=... EDGE_API_KEY=... \\
      python3 -I browser_extension_publish.py publish edge <zip> <version> <product-id>

zip      Writes every regular file under the directory into a zip, sorted,
         with fixed times and modes, and prints what info prints. A link,
         a device, a file over the caps, a .git and a .ci-helpers-* entry
         at the top (a checkout, not a built extension) are refused.
info     Prints `version<TAB>gecko-id` (empty when the manifest names none)
         from manifest.json at the zip's root. Refused (exit 1): not a zip,
         over 256 MiB, an entry name that is absolute, has a drive letter, a
         backslash or a `..` segment (scripts/extract_zip.py's rules, the
         check is vscode_publish.bad_name), an entry twice (also by case), a
         link, no manifest.json or one over 1 MiB, a manifest_version other
         than 2 or 3, a version Chrome refuses (1 to 4 dot-separated
         integers, 0 to 65535, no leading zero) and a malformed gecko id.
exists   Asks AMO, with no credential, whether the add-on has the version
         listed. Exit 0 it has, 1 it has not (or AMO shows it to authors
         only), 3 no clear answer. Chrome and Edge have no such read
         without a credential; Edge has none at all (see below).
publish  Uploads the zip and submits it:

  Chrome Web Store API v2,
  https://developer.chrome.com/docs/webstore/using-api and
  https://developer.chrome.com/docs/webstore/api/reference/rest :
    POST oauth2.googleapis.com/token        refresh token -> access token
    GET  /v2/publishers/{p}/items/{i}:fetchStatus
         the published and submitted crxVersion; one equal to the version
         is refused before the upload
    POST /upload/v2/publishers/{p}/items/{i}:upload     the zip as the body;
         uploadState IN_PROGRESS is polled through fetchStatus
         (lastAsyncUploadState)
    POST /v2/publishers/{p}/items/{i}:publish     state REJECTED or
         CANCELLED is refused
  Firefox AMO API v5,
  https://mozilla.github.io/addons-server/topics/api/addons.html and
  https://mozilla.github.io/addons-server/topics/api/auth.html :
    `Authorization: JWT <HS256 token>` signed with the API secret, a fresh
    one per request (iss = API key, a random jti, exp 60 s after iat).
    GET  /api/v5/addons/addon/{guid}/versions/{version}/   a version AMO
         has, unlisted ones included with the key, is refused
    POST /api/v5/addons/upload/            multipart `upload` and `channel`
    GET  /api/v5/addons/upload/{uuid}/     polled until `processed`;
         `valid` false is refused
    PUT  /api/v5/addons/addon/{guid}/      {"version": {"upload": uuid}}
         creates the add-on or adds the version
    GET  /api/v5/addons/addon/{guid}/versions/{version}/  polled until
         file.status is public (signed); one it cannot read is asked
         again. Signing is asynchronous: when
         AMO_SIGN_TIMEOUT seconds (default 600) pass first, `pending=signing`
         is printed; the version is submitted and AMO signs it later.
  Edge Add-ons API v1.1,
  https://learn.microsoft.com/microsoft-edge/extensions/update/api/addons-api-reference :
    `Authorization: ApiKey <key>` and `X-ClientID: <client id>`.
    POST /v1/products/{id}/submissions/draft/package    202, Location is
         the operation; GET .../draft/package/operations/{op} polled
    POST /v1/products/{id}/submissions                  202, Location;
         GET .../submissions/operations/{op} polled; a status other than
         Succeeded or Failed is unsure
    The API has no call that reads the published version, so a version
    Edge already has is not refused here; Edge fails the publish with
    NoModulesUpdated.

Hosts: oauth2.googleapis.com, chromewebstore.googleapis.com,
addons.mozilla.org and api.addons.microsoftedge.microsoft.com over https,
TLS verified. GOOGLE_OAUTH_URL, CHROME_API_URL, AMO_URL and EDGE_API_URL
may name http://127.0.0.1:<port> for a test, and nothing else. A redirect
is never followed. An answer over 4 MiB is refused. Polls wait
POLL_SECONDS (default 5) between asks.

The credentials are read from the environment and removed from it at once;
they are never printed, and a store message is cut to printable ASCII with
each credential blanked. Only a 429 is tried again, after its Retry-After.
A write that gets no answer, a 5xx, a redirect or an unreadable answer is
not sent again: the store may have taken it, and `unsure=upload` is
printed, as it is for an unexpected error after a write. A submission
the store took prints published=true. Exit 0 done,
1 refused or failed, 2 usage, 3 no clear answer (exists).
"""
from __future__ import annotations

import base64
import hashlib
import hmac
import http.client
import io
import json
import os
import re
import secrets
import ssl
import stat
import sys
import time
import urllib.parse
import zipfile

# The zip entry-name rule of scripts/extract_zip.py, as vscode_publish.py
# has it. -I leaves this directory off sys.path; it is added by hand.
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from vscode_publish import bad_name  # noqa: E402

# re.ASCII everywhere: \d, \w and [a-z] with re.I take non-ASCII look-alikes.
VERSION = re.compile(r"(0|[1-9][0-9]{0,4})(\.(0|[1-9][0-9]{0,4})){0,3}", re.ASCII)
GECKO_ID = re.compile(r"\{[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\}"
                      r"|[A-Za-z0-9._+-]{1,80}@[A-Za-z0-9.-]{1,80}", re.ASCII)
CHROME_ITEM = re.compile(r"[a-p]{32}", re.ASCII)
CHROME_PUBLISHER = re.compile(r"[A-Za-z0-9_-]{1,128}", re.ASCII)
EDGE_PRODUCT = re.compile(r"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}", re.ASCII)
OPERATION = re.compile(r"[A-Za-z0-9-]{1,64}", re.ASCII)
UPLOAD_UUID = re.compile(r"[0-9a-f]{32}|[0-9a-f-]{36}", re.ASCII)
MAX_ZIP = 256 << 20
MAX_META = 1 << 20
MAX_FILES = 20000
LIMIT = 4 << 20
TIMEOUT = 120
RATE_WAITS = 5
AGENT = "ci-helpers-browser-extension-publish"
HOSTS = {
    "oauth": ("GOOGLE_OAUTH_URL", "oauth2.googleapis.com"),
    "chrome": ("CHROME_API_URL", "chromewebstore.googleapis.com"),
    "firefox": ("AMO_URL", "addons.mozilla.org"),
    "edge": ("EDGE_API_URL", "api.addons.microsoftedge.microsoft.com"),
}
CREDS = {
    "chrome": ("CHROME_CLIENT_ID", "CHROME_CLIENT_SECRET", "CHROME_REFRESH_TOKEN"),
    "firefox": ("AMO_API_KEY", "AMO_API_SECRET"),
    "edge": ("EDGE_CLIENT_ID", "EDGE_API_KEY"),
}
SECRETS: list = []
JWTS: list = []
# Set before the first write is sent: an unexpected error after it is unsure.
WROTE = [False]


class Failed(Exception):
    pass


class Unsure(Exception):
    pass


def refuse(msg: str, code: int = 1) -> None:
    print(clean(msg), file=sys.stderr)
    sys.exit(code)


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


def clean(text) -> str:
    """Printable ASCII, every credential blanked, at most 300 characters."""
    s = "".join(c if 32 <= ord(c) < 127 else "?" for c in str(text))
    s = blank(s, SECRETS + JWTS)
    return s[:300]


def env_number(name: str, default: int) -> int:
    v = os.environ.get(name, "")
    # A regex, not str.isdigit(): isdigit takes superscripts int() refuses.
    if not v:
        return default
    if not re.fullmatch(r"[0-9]{1,6}", v, re.ASCII):
        refuse(f"{name} must be a whole number of seconds", 2)
    return int(v)


def read_file(path: str, cap: int = MAX_ZIP) -> bytes:
    """A regular file, never through a symlink, at most cap bytes."""
    try:
        fd = os.open(path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
    except OSError as e:
        refuse(f"{path} cannot be opened: {e}")
    with os.fdopen(fd, "rb") as f:
        if not stat.S_ISREG(os.fstat(f.fileno()).st_mode):
            refuse(f"{path} is not a regular file")
        data = f.read(cap + 1)
    if len(data) > cap:
        refuse(f"{path} is over {cap >> 20} MiB")
    return data


def check_version(version) -> bool:
    if not isinstance(version, str) or not VERSION.fullmatch(version):
        return False
    return all(int(p) <= 65535 for p in version.split("."))


def zip_info(data: bytes) -> tuple[str, str]:
    try:
        zf = zipfile.ZipFile(io.BytesIO(data))
        members = zf.infolist()
    except Exception as e:  # noqa: BLE001 - any read failure is a refusal
        refuse(f"the zip cannot be read: {e}")
    if len(members) > MAX_FILES:
        refuse(f"the zip holds more than {MAX_FILES} entries")
    seen, by_name = set(), {}
    for m in members:
        n = m.filename
        if n.casefold() in seen:
            refuse(f"the zip holds '{n}' twice")
        seen.add(n.casefold())
        by_name[n] = m
        if bad_name(n):
            refuse(f"the zip holds '{n}', a path outside the extension")
        kind = stat.S_IFMT(m.external_attr >> 16)
        if kind and kind not in (stat.S_IFREG, stat.S_IFDIR):
            refuse(f"the zip holds '{n}', which is not a file or a directory")
    m = by_name.get("manifest.json")
    if m is None:
        refuse("the zip has no manifest.json at its root")
    if m.file_size > MAX_META:
        refuse("manifest.json is over 1 MiB")
    try:
        with zf.open(m) as f:
            raw = f.read(MAX_META + 1)
    except Exception as e:  # noqa: BLE001 - a bad CRC, a bad deflate stream
        refuse(f"manifest.json cannot be read from the zip: {e}")
    if len(raw) > MAX_META:
        refuse("manifest.json is over 1 MiB")
    try:
        manifest = json.loads(raw.decode("utf-8-sig"))
    except (ValueError, RecursionError) as e:
        refuse(f"manifest.json is not JSON: {e}")
    if not isinstance(manifest, dict):
        refuse("manifest.json is not an object")
    if type(manifest.get("manifest_version")) is not int or manifest["manifest_version"] not in (2, 3):
        refuse("manifest.json: manifest_version is not 2 or 3")
    if not isinstance(manifest.get("name"), str) or not manifest["name"]:
        refuse("manifest.json has no name")
    version = manifest.get("version")
    if not check_version(version):
        refuse(f"manifest.json: version {version!r} is not 1 to 4 dot-separated integers 0-65535")
    gecko: object = ""
    for key in ("browser_specific_settings", "applications"):
        block = manifest.get(key)
        if isinstance(block, dict) and isinstance(block.get("gecko"), dict) and "id" in block["gecko"]:
            gecko = block["gecko"]["id"]
            break
    if gecko != "" and (not isinstance(gecko, str) or not GECKO_ID.fullmatch(gecko)):
        refuse(f"manifest.json: gecko id {gecko!r} is not an email-like id or a {{uuid}}")
    return version, gecko


def make_zip(src: str, out: str) -> None:
    # "dist/" is a link too when dist is one: islink sees the trailing slash.
    if os.path.islink(src.rstrip("/") or "/") or not os.path.isdir(src):
        refuse(f"{src} is not a directory")
    files = []
    for top, dirs, names in os.walk(src):
        # A checkout, or the library's own copies at the workspace root, is
        # not an extension: extension_dir names the wrong directory.
        for n in dirs + names:
            if n == ".git" or (top == src and n.startswith(".ci-helpers-")):
                refuse(f"{os.path.relpath(os.path.join(top, n), src)} is in the extension directory; "
                       "point extension_dir at the built extension")
        for d in list(dirs):
            if os.path.islink(os.path.join(top, d)):
                refuse(f"{os.path.relpath(os.path.join(top, d), src)} is a link; the zip takes files only")
        for n in names:
            p = os.path.join(top, n)
            st = os.lstat(p)
            if not stat.S_ISREG(st.st_mode):
                refuse(f"{os.path.relpath(p, src)} is not a regular file")
            rel = os.path.relpath(p, src).replace(os.sep, "/")
            try:
                rel.encode("utf-8")
            except UnicodeEncodeError:
                refuse(f"{clean(rel)} is not a UTF-8 file name")
            files.append(rel)
    if len(files) > MAX_FILES:
        refuse(f"{src} holds more than {MAX_FILES} files")
    total = 0
    with zipfile.ZipFile(out, "x", zipfile.ZIP_DEFLATED) as z:
        for name in sorted(files):
            data = read_file(os.path.join(src, name))
            total += len(data)
            if total > MAX_ZIP:
                refuse(f"{src} holds over {MAX_ZIP >> 20} MiB")
            zi = zipfile.ZipInfo(name, (1980, 1, 1, 0, 0, 0))
            zi.external_attr = (stat.S_IFREG | 0o644) << 16
            zi.compress_type = zipfile.ZIP_DEFLATED
            z.writestr(zi, data)
    print("\t".join(zip_info(read_file(out))))


class Api:
    """One store host: TLS verified, no redirect, capped answers."""

    def __init__(self, key: str):
        var, host = HOSTS[key]
        url = os.environ.get(var) or f"https://{host}"
        if not url.isascii():
            refuse(f"{var} must be https://{host}; got a name that is not ASCII", 2)
        m = re.fullmatch(r"https://([a-z0-9.-]+)/?", url, re.ASCII)
        if m and m.group(1) == host:
            self.plain, self.host, self.port = False, host, 443
        else:
            m = re.fullmatch(r"http://127\.0\.0\.1:([0-9]{1,5})/?", url, re.ASCII)
            if not m or not 0 < int(m.group(1)) < 65536:
                refuse(f"{var} must be https://{host} (or http://127.0.0.1:<port> for a test); got {url!r}", 2)
            self.plain, self.host, self.port = True, "127.0.0.1", int(m.group(1))

    def once(self, method: str, path: str, headers: dict, body) -> tuple[int, dict, bytes]:
        if self.plain:
            conn = http.client.HTTPConnection(self.host, self.port, timeout=TIMEOUT)
        else:
            conn = http.client.HTTPSConnection(self.host, self.port, timeout=TIMEOUT,
                                               context=ssl.create_default_context())
        try:
            sent = {"User-Agent": AGENT}
            sent.update(headers)
            conn.request(method, path, body=body, headers=sent)
            answer = conn.getresponse()
            data = answer.read(LIMIT + 1)
            if len(data) > LIMIT:
                raise Failed(f"{method} {self.host}{path}: the answer is over {LIMIT} bytes")
            got = {k: answer.getheader(k) or "" for k in ("Retry-After", "Location")}
            return answer.status, got, data
        finally:
            conn.close()

    def call(self, method: str, path, headers=None, body: bytes | None = None, write: bool = False,
             want_json: bool = True) -> tuple[int, object, dict]:
        """One request; (status, parsed JSON or None, headers). Only a 429 is
        tried again. For a write: no answer, a 5xx, a redirect, an answer too
        long, and a 2xx that is not JSON (when JSON is expected) raise Unsure.
        `headers` may be a function, called for each try (a fresh JWT)."""
        what = f"{method} {self.host}{path.split('?')[0]}"
        maybe = " It is not sent again: the store may have taken it."
        limited = 0
        while True:
            hdrs = headers() if callable(headers) else (headers or {})
            if write:
                WROTE[0] = True
            try:
                status, got, data = self.once(method, path, hdrs, body)
            except (OSError, http.client.HTTPException) as exc:
                text = f"{what}: no answer ({type(exc).__name__}: {exc})"
                raise Unsure(text + "." + maybe) if write else Failed(text)
            except Failed as exc:
                raise Unsure(f"{exc}.{maybe}") if write else exc
            if 300 <= status < 400:
                text = f"{what}: the store answered a redirect ({status}); it is not followed"
                raise Unsure(text + "." + maybe) if write else Failed(text)
            if status == 429:
                limited += 1
                if limited > RATE_WAITS:
                    raise Failed(f"{what}: the store still answers 429 (rate limited)")
                retry = got["Retry-After"]
                wait = min(int(retry), 60) if re.fullmatch(r"[0-9]{1,6}", retry, re.ASCII) else 15
                print(clean(f"{what}: 429 (rate limited), waiting {wait} s"), file=sys.stderr)
                time.sleep(wait)
                continue
            if status >= 500:
                text = f"{what}: the store answered {status}{message(data)}"
                raise Unsure(text + "." + maybe) if write else Failed(text)
            try:
                parsed = json.loads(data) if data else None
            except (ValueError, RecursionError):
                parsed = None
            if write and want_json and 200 <= status < 300 and not isinstance(parsed, dict):
                raise Unsure(f"{what}: the store answered {status} with no JSON.{maybe}")
            return status, parsed, got


def message(data) -> str:
    if isinstance(data, (bytes, bytearray)):
        try:
            data = json.loads(data)
        except (ValueError, RecursionError):
            return ""
    if isinstance(data, dict):
        for key in ("message", "error_description", "error", "detail", "errorCode"):
            v = data.get(key)
            if isinstance(v, dict):
                v = v.get("message")
            if isinstance(v, str) and v:
                return f": {clean(v)}"
    return ""


def take_creds(store: str) -> list:
    values = []
    for var in CREDS[store]:
        v = os.environ.pop(var, "")
        if not v or re.search(r"[\s\x00-\x1f\x7f]", v) or not v.isascii():
            refuse(f"{var} is empty, not ASCII or holds whitespace")
        SECRETS.append(v)
        values.append(v)
    for var in [k for s in CREDS.values() for k in s]:
        os.environ.pop(var, None)
    return values


def wait_for(what: str, ask, timeout: int):
    """Calls ask() until it returns something other than None, POLL_SECONDS
    apart; None after timeout seconds."""
    pause = env_number("POLL_SECONDS", 5)
    end = time.monotonic() + timeout
    while True:
        got = ask()
        if got is not None:
            return got
        if time.monotonic() >= end:
            return None
        print(clean(f"waiting for {what}"), file=sys.stderr)
        time.sleep(pause)


# ------------------------------------------------------------------ chrome
def chrome_versions(status: dict) -> set:
    found = set()
    for key in ("publishedItemRevisionStatus", "submittedItemRevisionStatus"):
        rev = status.get(key)
        if isinstance(rev, dict):
            for ch in rev.get("distributionChannels") or []:
                if isinstance(ch, dict) and isinstance(ch.get("crxVersion"), str):
                    found.add(ch["crxVersion"])
    return found


def publish_chrome(body: bytes, version: str, publisher: str, item: str) -> None:
    client_id, client_secret, refresh = take_creds("chrome")
    form = urllib.parse.urlencode({"client_id": client_id, "client_secret": client_secret,
                                   "refresh_token": refresh, "grant_type": "refresh_token"}).encode()
    status, data, _ = Api("oauth").call("POST", "/token", {
        "Content-Type": "application/x-www-form-urlencoded", "Accept": "application/json"}, form)
    token = data.get("access_token") if isinstance(data, dict) else None
    if status != 200 or not isinstance(token, str) or not re.fullmatch(r"[\x21-\x7e]{1,4096}", token):
        refuse(f"Google gave no access token: HTTP {status}{message(data)}")
    SECRETS.append(token)
    auth = {"Authorization": f"Bearer {token}", "Accept": "application/json"}
    api = Api("chrome")
    name = f"/v2/publishers/{publisher}/items/{item}"

    def fetch() -> dict:
        st, d, _ = api.call("GET", f"{name}:fetchStatus", auth)
        if st != 200 or not isinstance(d, dict):
            raise Failed(f"the Chrome Web Store answered HTTP {st} for item {item}{message(d)}")
        return d

    if version in chrome_versions(fetch()):
        refuse(f"version {version} of item {item} is already on the Chrome Web Store (published or in review)")
    status, data, _ = api.call("POST", f"/upload{name}:upload",
                               {**auth, "Content-Type": "application/zip",
                                "Content-Length": str(len(body))}, body, write=True)
    state = data.get("uploadState") if isinstance(data, dict) else None
    if status != 200:
        refuse(f"the Chrome Web Store refused the upload: HTTP {status}{message(data)}")
    if state in ("IN_PROGRESS", "UPLOAD_IN_PROGRESS"):
        def ask():
            s = fetch().get("lastAsyncUploadState")
            return None if s in ("IN_PROGRESS", "UPLOAD_IN_PROGRESS") else s
        try:
            state = wait_for("the Chrome Web Store to process the upload", ask,
                             env_number("CHROME_UPLOAD_TIMEOUT", 300))
        except Failed as e:
            raise Unsure(f"{e}. The upload was taken; its state is not known.")
        if state is None:
            refuse("the Chrome Web Store is still processing the upload; nothing was published. "
                   "Publish the draft from the dashboard once it is processed, or run again")
    if state != "SUCCEEDED":
        refuse(f"the Chrome Web Store did not take the upload: uploadState {clean(state)}{message(data)}")
    status, data, _ = api.call("POST", f"{name}:publish", {**auth, "Content-Type": "application/json"},
                               b"{}", write=True)
    if status != 200:
        refuse(f"the Chrome Web Store refused to publish {version}: HTTP {status}{message(data)}")
    if data.get("state") in ("REJECTED", "CANCELLED"):
        refuse(f"the Chrome Web Store took {version} and answered state {data['state']}")
    print(f"state={clean(data.get('state') or 'unknown')}")
    print("published=true")


# ----------------------------------------------------------------- firefox
def jwt(key: str, secret: str) -> str:
    def b64(raw: bytes) -> str:
        return base64.urlsafe_b64encode(raw).rstrip(b"=").decode()
    now = int(time.time())
    head = b64(json.dumps({"alg": "HS256", "typ": "JWT"}, separators=(",", ":")).encode())
    claims = b64(json.dumps({"iss": key, "jti": secrets.token_hex(16), "iat": now, "exp": now + 60},
                            separators=(",", ":")).encode())
    sig = hmac.new(secret.encode(), f"{head}.{claims}".encode(), hashlib.sha256).digest()
    signed = f"{head}.{claims}.{b64(sig)}"
    # A bearer for 60 s: blanked like the key if an answer echoes the header.
    # Only the last few: one is signed per request, and a long poll signs
    # hundreds that each clean() would match.
    JWTS[:] = (JWTS + [signed])[-4:]
    return signed


def amo_version_path(gecko: str, version: str) -> str:
    # A version with no dot would read as a numeric id; the `v` prefix
    # makes AMO read it as a version number.
    v = version if "." in version else f"v{version}"
    return f"/api/v5/addons/addon/{urllib.parse.quote(gecko, safe='@')}/versions/{v}/"


def amo_status(file: object) -> str:
    """file.status: the docs give an int and a string table; both are read."""
    s = file.get("status") if isinstance(file, dict) else None
    if isinstance(s, bool) or not isinstance(s, (int, str)):
        return ""
    return {4: "public", 1: "unreviewed", 5: "disabled"}.get(s, s) if isinstance(s, int) else s


def publish_firefox(body: bytes, version: str, gecko: str, channel: str) -> None:
    key, secret = take_creds("firefox")
    api = Api("firefox")

    def auth(extra=None):
        return lambda: {"Authorization": f"JWT {jwt(key, secret)}", "Accept": "application/json", **(extra or {})}

    vpath = amo_version_path(gecko, version)
    status, data, _ = api.call("GET", vpath, auth())
    if status == 200:
        refuse(f"{gecko} {version} is already on AMO")
    if status not in (401, 403, 404):
        refuse(f"AMO gave no clear answer for {gecko} {version}: HTTP {status}{message(data)}")
    boundary = "ci-helpers-" + secrets.token_hex(16)
    form = (f"--{boundary}\r\nContent-Disposition: form-data; name=\"channel\"\r\n\r\n{channel}\r\n"
            f"--{boundary}\r\nContent-Disposition: form-data; name=\"upload\"; filename=\"extension.zip\"\r\n"
            f"Content-Type: application/zip\r\n\r\n").encode() + body + f"\r\n--{boundary}--\r\n".encode()
    status, data, _ = api.call("POST", "/api/v5/addons/upload/", auth({
        "Content-Type": f"multipart/form-data; boundary={boundary}", "Content-Length": str(len(form))}),
        form, write=True)
    uuid = data.get("uuid") if isinstance(data, dict) else None
    if status not in (200, 201, 202):
        refuse(f"AMO refused the upload: HTTP {status}{message(data)}")
    if not isinstance(uuid, str) or not UPLOAD_UUID.fullmatch(uuid):
        print("unsure=upload")
        refuse("AMO took the upload and named no upload uuid; it is not sent again")
    timeout = env_number("AMO_SIGN_TIMEOUT", 600)

    def processed():
        st, d, _ = api.call("GET", f"/api/v5/addons/upload/{uuid}/", auth())
        if st != 200 or not isinstance(d, dict):
            raise Failed(f"AMO answered HTTP {st} for upload {uuid}{message(d)}")
        return d if d.get("processed") is True else None

    up = wait_for("AMO to validate the upload", processed, timeout)
    if up is None:
        refuse(f"AMO did not validate upload {uuid} within {timeout} s; nothing was submitted")
    if up.get("valid") is not True:
        v = up.get("validation") if isinstance(up.get("validation"), dict) else {}
        refuse(f"AMO's validator refused the upload: {clean(v.get('errors', '?'))} error(s)")
    if up.get("version") != version:
        refuse(f"AMO read version {clean(up.get('version'))} from the upload; the zip names {version}")
    status, data, _ = api.call("PUT", f"/api/v5/addons/addon/{urllib.parse.quote(gecko, safe='@')}/",
                               auth({"Content-Type": "application/json"}),
                               json.dumps({"version": {"upload": uuid}}).encode(), write=True)
    if status not in (200, 201, 202):
        refuse(f"AMO refused {gecko} {version}: HTTP {status}{message(data)}")
    print("published=true")

    def signed():
        st, d, _ = api.call("GET", vpath, auth())
        if st != 200 or not isinstance(d, dict):
            raise Failed(f"AMO answered HTTP {st} for {gecko} {version}{message(d)}")
        s = amo_status(d.get("file"))
        # An unreadable status is asked again; it ends as pending=signing.
        return None if s in ("unreviewed", "") else s

    try:
        state = wait_for("AMO to sign the version", signed, timeout)
    except Failed as e:
        print("pending=signing")
        print(clean(f"AMO took {gecko} {version}; its signing state is not known: {e}"), file=sys.stderr)
        return
    if state is None:
        print("pending=signing")
        print(clean(f"AMO took {gecko} {version} and has not signed it within AMO_SIGN_TIMEOUT; it is in review"),
              file=sys.stderr)
    elif state != "public":
        refuse(f"AMO took {gecko} {version} and its file status is {clean(state)}, not public")


def firefox_exists(gecko: str, version: str) -> None:
    try:
        status, data, _ = Api("firefox").call("GET", amo_version_path(gecko, version), {"Accept": "application/json"})
    except Failed as e:
        refuse(str(e), 3)
    if status == 200 and isinstance(data, dict):
        sys.exit(0)
    if status in (401, 403, 404):
        sys.exit(1)
    refuse(f"AMO answered HTTP {status} for {gecko} {version}{message(data)}", 3)


# -------------------------------------------------------------------- edge
def publish_edge(body: bytes, version: str, product: str) -> None:
    client_id, key = take_creds("edge")
    api = Api("edge")
    auth = {"Authorization": f"ApiKey {key}", "X-ClientID": client_id, "Accept": "application/json"}
    timeout = env_number("EDGE_TIMEOUT", 600)
    base = f"/v1/products/{product}/submissions"

    def operation(got: dict, what: str) -> str:
        op = got["Location"].rstrip("/").rsplit("/", 1)[-1]
        if not OPERATION.fullmatch(op):
            raise Unsure(f"Edge accepted the {what} and named no operation id. It is not sent again.")
        return op

    def poll(path: str, what: str):
        def ask():
            st, d, _ = api.call("GET", path, auth)
            if st != 200 or not isinstance(d, dict):
                raise Failed(f"Edge answered HTTP {st} for the {what}{message(d)}")
            return None if d.get("status") == "InProgress" else d
        return wait_for(f"Edge to finish the {what}", ask, timeout)

    status, data, got = api.call("POST", f"{base}/draft/package",
                                 {**auth, "Content-Type": "application/zip", "Content-Length": str(len(body))},
                                 body, write=True, want_json=False)
    if status != 202:
        refuse(f"Edge refused the upload: HTTP {status}{message(data)}")
    done = poll(f"{base}/draft/package/operations/{operation(got, 'upload')}", "upload")
    if done is None:
        refuse(f"Edge is still processing the upload after {timeout} s; nothing was published")
    if done.get("status") != "Succeeded":
        refuse(f"Edge did not take the upload: {clean(done.get('errorCode'))}{message(done)}")
    notes = f"Version {version}, published by ci-helpers browser-extension-publish.".encode()
    status, data, got = api.call("POST", base, {**auth, "Content-Type": "text/plain", "Content-Length": str(len(notes))},
                                 notes, write=True, want_json=False)
    if status != 202:
        refuse(f"Edge refused to publish: HTTP {status}{message(data)}")
    try:
        done = poll(f"{base}/operations/{operation(got, 'publish')}", "publish")
    except Failed as e:
        raise Unsure(f"{e}. Edge took the publish request; its state is not known.")
    if done is None:
        raise Unsure(f"Edge took the publish request and has not finished it after {timeout} s.")
    if done.get("status") not in ("Succeeded", "Failed"):
        raise Unsure(f"Edge took the publish request and answered status {clean(done.get('status'))}.")
    if done.get("status") != "Succeeded":
        refuse(f"Edge did not publish {version}: {clean(done.get('errorCode'))}{message(done)}")
    print("published=true")


def publish(store: str, path: str, version: str, *rest: str) -> None:
    body = read_file(path)
    got_version, gecko = zip_info(body)
    if got_version != version:
        refuse(f"the zip holds version {got_version}; the command line names {version}")
    try:
        if store == "chrome":
            if not (CHROME_PUBLISHER.fullmatch(rest[0]) and CHROME_ITEM.fullmatch(rest[1])):
                refuse("chrome takes a publisher id and a 32-letter (a-p) item id", 2)
            publish_chrome(body, version, rest[0], rest[1])
        elif store == "firefox":
            if rest[0] != gecko or not GECKO_ID.fullmatch(rest[0]) or rest[1] not in ("listed", "unlisted"):
                refuse("firefox takes the manifest's gecko id and listed or unlisted", 2)
            publish_firefox(body, version, rest[0], rest[1])
        else:
            if not EDGE_PRODUCT.fullmatch(rest[0]):
                refuse("edge takes a product id (a GUID)", 2)
            publish_edge(body, version, rest[0])
    except Unsure as e:
        print("unsure=upload")
        refuse(str(e))
    except Failed as e:
        refuse(str(e))


def main() -> None:
    a = sys.argv[1:]
    arity = {"chrome": 6, "firefox": 6, "edge": 5}
    if len(a) == 3 and a[0] == "zip":
        make_zip(a[1], a[2])
    elif len(a) == 2 and a[0] == "info":
        print("\t".join(zip_info(read_file(a[1]))))
    elif len(a) == 4 and a[0] == "exists" and a[1] == "firefox":
        if not (GECKO_ID.fullmatch(a[2]) and check_version(a[3])):
            refuse("exists firefox takes a gecko id and a version", 2)
        firefox_exists(a[2], a[3])
    elif len(a) >= 2 and a[0] == "publish" and a[1] in arity and len(a) == arity[a[1]]:
        publish(*a[1:])
    else:
        refuse("usage: browser_extension_publish.py zip|info|exists|publish ...", 2)


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:  # noqa: BLE001 - no traceback: it is not cleaned
        if WROTE[0]:
            print("unsure=upload")
        refuse(f"unexpected error: {type(exc).__name__}: {exc}")
