#!/usr/bin/env python3
"""The APK and the Amazon Appstore, for scripts/amazon_appstore.sh.

    python3 -I amazon_appstore.py info <app.apk>
    env AMAZON_CLIENT_ID=... AMAZON_CLIENT_SECRET=... \\
      python3 -I amazon_appstore.py publish <app.apk> <app-id> <version-code> commit|nocommit

info     Prints `package<TAB>versionCode<TAB>versionName` from the binary
         AndroidManifest.xml at the APK's root, read with the standard
         library. versionName is empty when it is not a plain string
         (a resource reference) or not [A-Za-z0-9._+-]{1,64}. Refused
         (exit 1): not a zip, over 300 MiB (the Appstore's limit for one
         replace call), an entry name that is absolute, has a drive
         letter, a backslash or a `..` segment, an entry twice (also by
         case), no AndroidManifest.xml or one over 1 MiB, a manifest that
         is not binary XML, a first element other than <manifest> or one
         with over 1024 attributes, a string over 4096 characters for
         package, versionCode or versionName, no package or one that is
         not a Java package name, and a versionCode that is not an
         integer from 1 to 2100000000.
publish  Replaces the APK of an app that is already in the Appstore and
         submits it, over the App Submission API v1
         (https://developer.amazon.com/docs/app-submission-api/flows.html
         and the OpenAPI reference it links):

    POST api.amazon.com/auth/o2/token   client_credentials, scope
         appstore::apps:readwrite -> access token
    GET  /api/appstore/v1/applications/{app}/edits   an edit already open
         is refused: it may hold someone's work
    POST .../edits                      create the edit; 412 is an app in
         review, refused
    GET  .../edits/{edit}/apks          one APK; a versionCode not above
         its versionCode (the live one: a new edit copies the live
         version) is refused
    GET  .../edits/{edit}/apks/{apk}    its ETag
    PUT  .../edits/{edit}/apks/{apk}/replace   the APK as the body,
         If-Match: that ETag
    GET  .../edits/{edit}               its ETag (commit only)
    POST .../edits/{edit}/commit        If-Match: that ETag; 403 is a
         validation failure, 412 an app in review

         nocommit stops after the replace and leaves the edit open for the
         Developer Console. An edit this run created is deleted again
         (GET for its ETag, DELETE with If-Match) when the run refuses
         after creating it and before the store took anything it cannot
         take back; a request with no clear answer leaves it alone.

Hosts: api.amazon.com and developer.amazon.com over https, TLS verified.
AMAZON_AUTH_URL and AMAZON_API_URL may name http://127.0.0.1:<port> for a
test, and nothing else. A redirect is never followed. An answer over 4 MiB
is refused.

The credentials are read from the environment and removed from it at once;
they are never printed, and a store message is cut to printable ASCII with
each credential and the token blanked. Only a 429 is tried again, after
its Retry-After. A write that gets no answer, a 5xx, a redirect or an
unreadable answer is not sent again: the store may have taken it, and
`unsure=<edit|replace|commit|delete>` is printed, as it is for an
unexpected error after a write. Prints edit_id=, replaced=true, and
published=true after a commit the store took. Exit 0 done, 1 refused or
failed, 2 usage.
"""
from __future__ import annotations

import http.client
import io
import json
import os
import re
import ssl
import stat
import struct
import sys
import time
import urllib.parse
import zipfile

# The zip entry-name rule of scripts/extract_zip.py, as vscode_publish.py
# has it. -I leaves this directory off sys.path; it is added by hand.
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from vscode_publish import bad_name  # noqa: E402

# re.ASCII everywhere: \d, \w and [a-z] with re.I take non-ASCII look-alikes.
PACKAGE = re.compile(r"[A-Za-z][A-Za-z0-9_]{0,99}(\.[A-Za-z][A-Za-z0-9_]{0,99}){1,20}", re.ASCII)
APP_ID = re.compile(r"amzn1\.devportal\.mobileapp\.[0-9a-f]{32}|" + PACKAGE.pattern, re.ASCII)
VERSION_NAME = re.compile(r"[A-Za-z0-9._+-]{1,64}", re.ASCII)
CODE = re.compile(r"[1-9][0-9]{0,9}", re.ASCII)
RES_ID = re.compile(r"[A-Za-z0-9._:-]{1,128}", re.ASCII)
ETAG = re.compile(r"[\x21-\x7e]{1,256}", re.ASCII)
MAX_CODE = 2100000000
MAX_APK = 300 << 20
MAX_META = 1 << 20
MAX_FILES = 65535
LIMIT = 4 << 20
TIMEOUT = 300
RATE_WAITS = 5
AGENT = "ci-helpers-distribute-amazon-appstore"
APK_TYPE = "application/vnd.android.package-archive"
HOSTS = {
    "auth": ("AMAZON_AUTH_URL", "api.amazon.com"),
    "api": ("AMAZON_API_URL", "developer.amazon.com"),
}
CREDS = ("AMAZON_CLIENT_ID", "AMAZON_CLIENT_SECRET")
SECRETS: list = []
# The write in flight, set before it is sent: an unexpected error after it
# is unsure.
WROTE = [""]


class Failed(Exception):
    pass


class Unsure(Exception):
    pass


class Refused(Exception):
    """A clear refusal after the edit was created: the edit is deleted."""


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
    s = blank(s, SECRETS)
    return s[:300]


def read_file(path: str, cap: int = MAX_APK) -> bytes:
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


# ------------------------------------------------------- binary manifest
# Android binary XML (AXML): a chunk stream. Each chunk starts with
# type u16, header size u16, total size u32, little-endian.
RES_XML = 0x0003
RES_STRING_POOL = 0x0001
RES_RESOURCE_MAP = 0x0180
RES_START_ELEMENT = 0x0102
TYPE_STRING = 0x03
TYPE_INT_DEC = 0x10
TYPE_INT_HEX = 0x11
ATTR_VERSION_CODE = 0x0101021B
ATTR_VERSION_NAME = 0x0101021C
NO_INDEX = 0xFFFFFFFF


MAX_STRING = 4096
MAX_ATTRS = 1024
WANTED = ("package", "versionCode", "versionName")


class StringPool:
    """The strings of a pool, each read when asked for and at most
    MAX_STRING characters: a pool of 200000 offsets that all name one long
    string would otherwise decode it 200000 times."""

    def __init__(self, data: bytes, off: int, size: int):
        count, _styles, flags, start, _ = struct.unpack_from("<IIIII", data, off + 8)
        if count > 200000 or off + 28 + 4 * count > off + size:
            raise ValueError("the string pool's offsets run past it")
        self.data, self.off, self.end = data, off, off + size
        self.count, self.start, self.utf8 = count, start, bool(flags & 0x100)

    def __len__(self) -> int:
        return self.count

    def __getitem__(self, i: int) -> str:
        if not 0 <= i < self.count:
            raise IndexError("a string index outside the pool")
        data = self.data
        (rel,) = struct.unpack_from("<I", data, self.off + 28 + 4 * i)
        p = self.off + self.start + rel
        if self.utf8:
            n = data[p]
            p += 2 if n & 0x80 else 1
            n = data[p]
            if n & 0x80:
                n = ((n & 0x7F) << 8) | data[p + 1]
                p += 1
            p += 1
            width = 1
        else:
            (n,) = struct.unpack_from("<H", data, p)
            p += 2
            if n & 0x8000:
                (lo,) = struct.unpack_from("<H", data, p)
                n = ((n & 0x7FFF) << 16) | lo
                p += 2
            width = 2
        if p + width * n > self.end:
            raise ValueError("a string runs past its pool")
        if n > MAX_STRING:
            raise ValueError(f"a string the manifest uses is over {MAX_STRING} characters")
        raw = data[p:p + width * n]
        return raw.decode("utf-8" if width == 1 else "utf-16-le", "replace")


def manifest_attrs(data: bytes) -> dict:
    """name -> (dataType, data, raw string) of package, versionCode and
    versionName on the first element, which must be <manifest>;
    versionCode and versionName are also found by resource id, for a
    manifest whose attribute names were stripped."""
    typ, head, total = struct.unpack_from("<HHI", data, 0)
    if typ != RES_XML or head != 8 or total > len(data):
        raise ValueError("not Android binary XML")
    strings = None
    resmap: tuple = ()
    off = head
    while off + 8 <= total:
        ctyp, chead, csize = struct.unpack_from("<HHI", data, off)
        if csize < 8 or chead < 8 or chead > csize or off + csize > total:
            raise ValueError("a chunk runs past the file")
        if ctyp == RES_STRING_POOL and strings is None:
            strings = StringPool(data, off, csize)
        elif ctyp == RES_RESOURCE_MAP:
            resmap = struct.unpack_from(f"<{(csize - chead) // 4}I", data, off + chead)
        elif ctyp == RES_START_ELEMENT:
            if strings is None:
                raise ValueError("an element before the string pool")
            _ns, name, astart, asize, acount = struct.unpack_from("<IIHHH", data, off + chead)
            if name >= len(strings) or strings[name] != "manifest":
                raise ValueError("the first element is not <manifest>")
            if asize < 20:
                raise ValueError("an attribute is under 20 bytes")
            if acount > MAX_ATTRS:
                raise ValueError(f"<manifest> has over {MAX_ATTRS} attributes")
            found = {}
            for i in range(acount):
                a = off + chead + astart + i * asize
                if a + 20 > off + csize:
                    raise ValueError("an attribute runs past its element")
                _ans, aname, raw, _sz, _res0, dtype, value = struct.unpack_from("<IIIHBBI", data, a)
                rid = resmap[aname] if aname < len(resmap) else 0
                if rid == ATTR_VERSION_CODE:
                    key = "versionCode"
                elif rid == ATTR_VERSION_NAME:
                    key = "versionName"
                else:
                    try:
                        key = strings[aname] if aname < len(strings) else ""
                    except ValueError:  # a long name is none of the three
                        continue
                if key not in WANTED:
                    continue
                if key in found:
                    raise ValueError(f"<manifest> names {key} twice")
                rawstr = strings[raw] if raw != NO_INDEX and raw < len(strings) else None
                found[key] = (dtype, value, rawstr)
            return found
        off += csize
    raise ValueError("no <manifest> element")


def apk_info(data: bytes) -> tuple[str, int, str]:
    # Every central directory entry starts with this signature: counted
    # before zipfile builds an object for each one.
    if data.count(b"PK\x01\x02") > MAX_FILES:
        refuse(f"the APK holds more than {MAX_FILES} entries")
    try:
        zf = zipfile.ZipFile(io.BytesIO(data))
        members = zf.infolist()
    except Exception as e:  # noqa: BLE001 - any read failure is a refusal
        refuse(f"the APK cannot be read as a zip: {e}")
    if len(members) > MAX_FILES:
        refuse(f"the APK holds more than {MAX_FILES} entries")
    seen, by_name = set(), {}
    for m in members:
        n = m.filename
        if n.casefold() in seen:
            refuse(f"the APK holds '{clean(n)}' twice")
        seen.add(n.casefold())
        by_name[n] = m
        if bad_name(n):
            refuse(f"the APK holds '{clean(n)}', a path outside the package")
    m = by_name.get("AndroidManifest.xml")
    if m is None:
        refuse("the APK has no AndroidManifest.xml at its root")
    if m.file_size > MAX_META:
        refuse("AndroidManifest.xml is over 1 MiB")
    try:
        with zf.open(m) as f:
            raw = f.read(MAX_META + 1)
    except Exception as e:  # noqa: BLE001 - a bad CRC, a bad deflate stream
        refuse(f"AndroidManifest.xml cannot be read from the APK: {e}")
    if len(raw) > MAX_META:
        refuse("AndroidManifest.xml is over 1 MiB")
    try:
        attrs = manifest_attrs(raw)
    except (ValueError, struct.error, IndexError) as e:
        refuse(f"AndroidManifest.xml is not a binary manifest this reader takes: {e}")
    pkg = attrs.get("package", (None, None, None))
    package = pkg[2] if pkg[0] == TYPE_STRING else None
    if not isinstance(package, str) or not PACKAGE.fullmatch(package):
        refuse(f"AndroidManifest.xml: package {clean(package)!r} is not a Java package name")
    code = attrs.get("versionCode")
    if code is None or code[0] not in (TYPE_INT_DEC, TYPE_INT_HEX) or not 1 <= code[1] <= MAX_CODE:
        refuse(f"AndroidManifest.xml: versionCode is not an integer from 1 to {MAX_CODE}")
    name = attrs.get("versionName")
    version_name = name[2] if name and name[0] == TYPE_STRING and name[2] else ""
    if not VERSION_NAME.fullmatch(version_name):
        version_name = ""
    return package, code[1], version_name


# ------------------------------------------------------------- the store
class Api:
    """One host: TLS verified, no redirect, capped answers."""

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
            got = {k: answer.getheader(k) or "" for k in ("Retry-After", "ETag")}
            return answer.status, got, data
        finally:
            conn.close()

    def call(self, method: str, path: str, headers: dict, body: bytes | None = None,
             write: str = "", want_json: bool = True) -> tuple[int, object, dict]:
        """One request; (status, parsed JSON or None, headers). Only a 429 is
        tried again. For a write (named by `write`): no answer, a 5xx, a
        redirect, an answer too long, and a 2xx that is not JSON (when JSON
        is expected) raise Unsure."""
        what = f"{method} {self.host}{path}"
        maybe = " It is not sent again: the store may have taken it."
        limited = 0
        while True:
            if write:
                WROTE[0] = write
            try:
                status, got, data = self.once(method, path, headers, body)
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
        for key in ("message", "error_description", "error", "errors", "detail"):
            v = data.get(key)
            if isinstance(v, list) and v:
                v = v[0]
            if isinstance(v, dict):
                v = v.get("message") or v.get("errorMessage")
            if isinstance(v, str) and v:
                return f": {clean(v)}"
    return ""


def take_creds() -> tuple[str, str]:
    values = []
    for var in CREDS:
        v = os.environ.pop(var, "")
        if not v or re.search(r"[\s\x00-\x1f\x7f]", v) or not v.isascii():
            refuse(f"{var} is empty, not ASCII or holds whitespace")
        SECRETS.append(v)
        values.append(v)
    return values[0], values[1]


def token(client_id: str, client_secret: str) -> str:
    form = urllib.parse.urlencode({"grant_type": "client_credentials", "client_id": client_id,
                                   "client_secret": client_secret,
                                   "scope": "appstore::apps:readwrite"}).encode()
    status, data, _ = Api("auth").call("POST", "/auth/o2/token", {
        "Content-Type": "application/x-www-form-urlencoded", "Accept": "application/json"}, form)
    tok = data.get("access_token") if isinstance(data, dict) else None
    if status != 200 or not isinstance(tok, str) or not re.fullmatch(r"[\x21-\x7e]{1,4096}", tok, re.ASCII):
        refuse(f"Amazon gave no access token: HTTP {status}{message(data)}")
    SECRETS.append(tok)
    return tok


def res_id(data, what: str) -> str:
    v = data.get("id") if isinstance(data, dict) else None
    if not isinstance(v, str) or not RES_ID.fullmatch(v):
        raise Failed(f"the store named no {what} id")
    return v


def etag(got: dict, what: str) -> str:
    v = got.get("ETag", "")
    if not ETAG.fullmatch(v):
        raise Failed(f"the store sent no ETag for the {what}")
    return v


def publish(path: str, app_id: str, want_code: str, mode: str) -> None:
    if not APP_ID.fullmatch(app_id) or not CODE.fullmatch(want_code) or mode not in ("commit", "nocommit"):
        refuse("publish takes an APK, an app id (amzn1.devportal.mobileapp.<hex> or a package name), "
               "a versionCode and commit or nocommit", 2)
    body = read_file(path)
    package, code, _ = apk_info(body)
    if code != int(want_code):
        refuse(f"the APK holds versionCode {code}; the command line names {want_code}")
    client_id, client_secret = take_creds()
    auth = {"Authorization": f"Bearer {token(client_id, client_secret)}", "Accept": "application/json"}
    api = Api("api")
    base = f"/api/appstore/v1/applications/{urllib.parse.quote(app_id, safe='')}"

    status, data, _ = api.call("GET", f"{base}/edits", auth)
    if status == 200 and isinstance(data, dict) and data.get("id"):
        refuse(f"app {app_id} has an open edit ({clean(data.get('id'))}); it may hold someone's changes. "
               "Commit or delete it in the Developer Console, then run again")
    if status not in (200, 404):
        refuse(f"the Appstore answered HTTP {status} for the open edit of {app_id}{message(data)}")

    status, data, _ = api.call("POST", f"{base}/edits", auth, b"", write="edit")
    if status == 412:
        refuse(f"the Appstore refused a new edit for {app_id} (412): the app is in review, or an edit "
               "is open. Wait until the App Status screen shows it live, then run again")
    if status != 200:
        refuse(f"the Appstore refused a new edit for {app_id}: HTTP {status}{message(data)}")
    try:
        edit = res_id(data, "edit")
    except Failed as e:
        raise Unsure(f"{e}; an edit may be open. It is not sent again")
    print(f"edit_id={edit}")
    WROTE[0] = ""
    epath = f"{base}/edits/{urllib.parse.quote(edit, safe='')}"
    try:
        replace_and_commit(api, auth, epath, body, package, code, mode)
    except (Refused, Failed) as e:
        print(clean(e), file=sys.stderr)
        drop_edit(api, auth, epath, edit)
        sys.exit(1)


def replace_and_commit(api: Api, auth: dict, epath: str, body: bytes, package: str, code: int, mode: str) -> None:
    status, data, _ = api.call("GET", f"{epath}/apks", auth)
    if status != 200 or not isinstance(data, list):
        raise Failed(f"the Appstore answered HTTP {status} for the APKs of the edit{message(data)}")
    if len(data) != 1 or not isinstance(data[0], dict):
        raise Refused(f"the edit holds {len(data)} APKs; this workflow replaces an app's one APK. "
                      "Use the Developer Console for an app with several")
    live = data[0].get("versionCode")
    if type(live) is not int:
        raise Failed("the Appstore named no versionCode for the live APK")
    if code <= live:
        raise Refused(f"versionCode {code} is not above the live versionCode {live}; "
                      "bump versionCode in the app's build file")
    apk = res_id(data[0], "APK")
    apath = f"{epath}/apks/{urllib.parse.quote(apk, safe='')}"
    status, data, got = api.call("GET", apath, auth)
    if status != 200:
        raise Failed(f"the Appstore answered HTTP {status} for APK {apk}{message(data)}")
    tag = etag(got, "APK")
    status, data, _ = api.call("PUT", f"{apath}/replace", {
        **auth, "Content-Type": APK_TYPE, "Content-Length": str(len(body)), "If-Match": tag,
        "fileName": "app.apk"}, body, write="replace")
    if status == 412:
        raise Refused("the Appstore refused the replace (412): the app went into review, or the APK "
                      "changed since it was read")
    if status != 200:
        raise Refused(f"the Appstore refused the APK: HTTP {status}{message(data)}")
    taken = data.get("versionCode")
    if taken is not None and (type(taken) is not int or taken != code):
        raise Refused(f"the Appstore read versionCode {clean(taken)} from the APK; it holds {code}")
    WROTE[0] = ""
    print("replaced=true")
    print(f"Replaced the APK of {package} with versionCode {code} (was {live}).", file=sys.stderr)
    if mode == "nocommit":
        print("The edit is left open; submit it in the Developer Console.", file=sys.stderr)
        return
    status, data, got = api.call("GET", epath, auth)
    if status != 200:
        raise Failed(f"the Appstore answered HTTP {status} for the edit{message(data)}")
    tag = etag(got, "edit")
    status, data, _ = api.call("POST", f"{epath}/commit", {**auth, "If-Match": tag}, b"", write="commit")
    if status == 403:
        raise Refused(f"the Appstore refused the commit: the edit fails validation{message(data)}")
    if status == 412:
        raise Refused("the Appstore refused the commit (412): the app went into review, or the edit "
                      "changed since it was read")
    if status != 200:
        raise Refused(f"the Appstore refused the commit: HTTP {status}{message(data)}")
    WROTE[0] = ""
    print("published=true")


def drop_edit(api: Api, auth: dict, epath: str, edit: str) -> None:
    """Deletes the edit this run created, so the next run can create one."""
    try:
        status, data, got = api.call("GET", epath, auth)
        if status != 200:
            raise Failed(f"HTTP {status}{message(data)}")
        status, data, _ = api.call("DELETE", epath, {**auth, "If-Match": etag(got, "edit")},
                                   write="delete", want_json=False)
        if status not in (200, 204):
            raise Failed(f"HTTP {status}{message(data)}")
        WROTE[0] = ""
        print(clean(f"Deleted edit {edit}; nothing was submitted."), file=sys.stderr)
    except (Failed, Unsure) as e:
        WROTE[0] = ""
        print(clean(f"edit {edit} could not be deleted ({e}); delete it in the Developer Console "
                    "before the next run"), file=sys.stderr)


def main() -> None:
    a = sys.argv[1:]
    if len(a) == 2 and a[0] == "info":
        print("\t".join(str(x) for x in apk_info(read_file(a[1]))))
    elif len(a) == 5 and a[0] == "publish":
        try:
            publish(*a[1:])
        except Unsure as e:
            print(f"unsure={WROTE[0] or 'edit'}")
            refuse(str(e))
        except Failed as e:
            refuse(str(e))
    else:
        refuse("usage: amazon_appstore.py info|publish ...", 2)


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:  # noqa: BLE001 - no traceback: it is not cleaned
        if WROTE[0]:
            print(f"unsure={WROTE[0]}")
        refuse(f"unexpected error: {type(exc).__name__}: {exc}")
