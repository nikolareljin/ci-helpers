#!/usr/bin/env python3
"""The Instant Games bundle and Meta's upload and bundle APIs, for
scripts/facebook_instant_games.sh.

    python3 -I facebook_instant_games.py zip <bundle-dir> <out.zip>
    python3 -I facebook_instant_games.py info <bundle.zip>
    env FB_UPLOAD_TOKEN=... \\
      python3 -I facebook_instant_games.py upload <bundle.zip> <app-id> <graph-version>
    env FB_APP_SECRET=... \\
      python3 -I facebook_instant_games.py push <app-id> <bundle-instance-id>

zip     Writes every regular file under the directory into a zip, sorted,
        with fixed times and modes, then checks it as info does. A link, a
        device, a .git and a .ci-helpers-* entry at the top (a checkout,
        not a built game) are refused.
info    Refused (exit 1): not a zip, over 400 MiB, over 35000 entries, an
        entry name that is absolute, has a drive letter, a backslash or a
        `..` segment (scripts/extract_zip.py's rules, the check is
        vscode_publish.bad_name), an entry twice (also by case), a link, no
        index.html or fbapp-config.json at the root, and an fbapp-config.json
        that is not JSON or names no instant_games.navigation_menu_version
        of NAV_BAR or NAV_FLOATING.
upload  https://developers.facebook.com/documentation/games/launch/upload-bundle :
          POST graph.facebook.com/{graph-version}/{app-id}/uploads
               ?file_name=bundle.zip&file_length=N&file_type=application/zip
               returns {"id": "upload:<session>"}
          POST rupload.facebook.com/{namespace}/upload:<session>   the zip as
               the body; returns the bundle instance id
        The token goes in `Authorization: OAuth <token>`, never in the URL.
        Meta documents that header for the rupload call; for the session
        call its guide shows only `?access_token=`. The header is kept there
        too: a token in a URL lands in proxy and server logs, and if Meta
        ever refuses the header the session call fails before any byte of
        the bundle is sent. The namespace follows the token: EAA (a Facebook user or a
        System User token) is fb_game_bundle, GG (a Gaming user token) is
        gg_graph_api; any other token is refused before a request.
        Prints bundle_instance_id=<id> and uploaded=true.
push    With `Authorization: Bearer <app-id>|<app-secret>` on
        api.facebook.com/instant-games/assets/<app-id>/ :
          GET  bundles?limit=100     polled, every page, until the bundle is
               listed (FB_PROCESS_TIMEOUT seconds, default 600). The docs
               give no processing state; a listed bundle is taken as
               processed, and the push itself refuses one that is not.
               At most 50 pages per poll; a cursor named twice is refused.
          POST push-to-production    {"bundle_instance_id": "<id>"}; an
               answer with success false is refused with its message.
        Prints pushed=true.

Hosts: graph.facebook.com, rupload.facebook.com and api.facebook.com over
https, TLS verified. FB_GRAPH_URL, FB_RUPLOAD_URL and FB_ASSETS_URL may name
http://127.0.0.1:<port> for a test, and nothing else. A redirect is never
followed. An answer over 4 MiB is refused. Polls wait POLL_SECONDS (default
5) between asks.

The credentials are read from the environment and removed from it at once;
they are never printed, and a Meta message is cut to printable ASCII with
each credential blanked, raw and URL-encoded. Only a 429 is tried again,
after its Retry-After.
The upload and the push are each sent once: no answer, a 5xx, a redirect or
an answer that names no result prints `unsure=upload` or `unsure=push`, as
does an unexpected error after either is sent. Exit 0 done, 1 refused or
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
import sys
import time
import urllib.parse
import zipfile

# The zip entry-name rule of scripts/extract_zip.py, as vscode_publish.py
# has it. -I leaves this directory off sys.path; it is added by hand.
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from vscode_publish import bad_name  # noqa: E402

# re.ASCII everywhere: [0-9] alone is safe, but \d and \w are not.
APP_ID = re.compile(r"[1-9][0-9]{0,19}", re.ASCII)
GRAPH_VERSION = re.compile(r"v[1-9][0-9]?\.[0-9]", re.ASCII)
BUNDLE_ID = re.compile(r"[1-9][0-9]{0,24}", re.ASCII)
SESSION = re.compile(r"upload:[A-Za-z0-9_=:.?&%+-]{1,1024}", re.ASCII)
CURSOR = re.compile(r"[A-Za-z0-9_=-]{1,512}", re.ASCII)
TOKEN = re.compile(r"[\x21-\x7e]{1,4096}", re.ASCII)
NAMESPACES = (("EAA", "fb_game_bundle"), ("GG", "gg_graph_api"))
NAV = ("NAV_BAR", "NAV_FLOATING")
MAX_ZIP = 400 << 20
MAX_META = 1 << 20
MAX_FILES = 35000
MAX_PAGES = 50
LIMIT = 4 << 20
TIMEOUT = 120
RATE_WAITS = 5
AGENT = "ci-helpers-distribute-facebook-instant-games"
HOSTS = {
    "graph": ("FB_GRAPH_URL", "graph.facebook.com"),
    "rupload": ("FB_RUPLOAD_URL", "rupload.facebook.com"),
    "assets": ("FB_ASSETS_URL", "api.facebook.com"),
}
CREDS = ("FB_UPLOAD_TOKEN", "FB_APP_SECRET")
SECRETS: list = []
# What has been sent: an unexpected error after it is unsure.
WROTE = [""]


class Failed(Exception):
    pass


class Unsure(Exception):
    pass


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


def refuse(msg: str, code: int = 1) -> None:
    print(clean(msg), file=sys.stderr)
    sys.exit(code)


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


def check_zip(data: bytes) -> None:
    if len(data) > MAX_ZIP:
        refuse(f"the zip is over {MAX_ZIP >> 20} MiB")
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
            refuse(f"the zip holds '{n}', a path outside the bundle")
        kind = stat.S_IFMT(m.external_attr >> 16)
        if kind and kind not in (stat.S_IFREG, stat.S_IFDIR):
            refuse(f"the zip holds '{n}', which is not a file or a directory")
    if "index.html" not in by_name:
        refuse("the zip has no index.html at its root; zip the game's files, not the folder that holds them")
    m = by_name.get("fbapp-config.json")
    if m is None:
        refuse("the zip has no fbapp-config.json at its root; Meta rejects a bundle without it")
    if m.file_size > MAX_META:
        refuse("fbapp-config.json is over 1 MiB")
    try:
        with zf.open(m) as f:
            raw = f.read(MAX_META + 1)
        config = json.loads(raw.decode("utf-8-sig"))
    except (ValueError, RecursionError) as e:
        refuse(f"fbapp-config.json is not JSON: {e}")
    except Exception as e:  # noqa: BLE001 - a bad CRC, a bad deflate stream
        refuse(f"fbapp-config.json cannot be read from the zip: {e}")
    games = config.get("instant_games") if isinstance(config, dict) else None
    nav = games.get("navigation_menu_version") if isinstance(games, dict) else None
    if nav not in NAV:
        refuse("fbapp-config.json: instant_games.navigation_menu_version must be NAV_BAR or NAV_FLOATING")


def make_zip(src: str, out: str) -> None:
    # "dist/" is a link too when dist is one: islink sees the trailing slash.
    if os.path.islink(src.rstrip("/") or "/") or not os.path.isdir(src):
        refuse(f"{src} is not a directory")
    files = []
    for top, dirs, names in os.walk(src):
        for n in dirs + names:
            if n == ".git" or (top == src and n.startswith(".ci-helpers-")):
                refuse(f"{os.path.relpath(os.path.join(top, n), src)} is in the bundle directory; "
                       "point bundle_dir at the built game")
        for d in list(dirs):
            if os.path.islink(os.path.join(top, d)):
                refuse(f"{os.path.relpath(os.path.join(top, d), src)} is a link; the zip takes files only")
        for n in names:
            p = os.path.join(top, n)
            if not stat.S_ISREG(os.lstat(p).st_mode):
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
    check_zip(read_file(out))


class Api:
    """One Meta host: TLS verified, no redirect, capped answers."""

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
                raise Failed(f"{method} {self.host}{path.split('?')[0]}: the answer is over {LIMIT} bytes")
            return answer.status, {"Retry-After": answer.getheader("Retry-After") or ""}, data
        finally:
            conn.close()

    def call(self, method: str, path: str, headers: dict, body: bytes | None = None,
             write: str = "") -> tuple[int, object]:
        """One request; (status, parsed JSON or None). Only a 429 is tried
        again. For a write (named by `write`): no answer, a 5xx, a redirect
        and an answer too long raise Unsure."""
        what = f"{method} {self.host}{path.split('?')[0]}"
        maybe = " It is not sent again: Meta may have taken it."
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
                text = f"{what}: Meta answered a redirect ({status}); it is not followed"
                raise Unsure(text + "." + maybe) if write else Failed(text)
            if status == 429:
                limited += 1
                if limited > RATE_WAITS:
                    raise Failed(f"{what}: Meta still answers 429 (rate limited)")
                retry = got["Retry-After"]
                wait = min(int(retry), 60) if re.fullmatch(r"[0-9]{1,6}", retry, re.ASCII) else 15
                print(clean(f"{what}: 429 (rate limited), waiting {wait} s"), file=sys.stderr)
                time.sleep(wait)
                continue
            if status >= 500:
                text = f"{what}: Meta answered {status}{message(data)}"
                raise Unsure(text + "." + maybe) if write else Failed(text)
            try:
                parsed = json.loads(data) if data else None
            except (ValueError, RecursionError):
                parsed = None
            return status, parsed


def message(data) -> str:
    if isinstance(data, (bytes, bytearray)):
        try:
            data = json.loads(data)
        except (ValueError, RecursionError):
            return ""
    if isinstance(data, dict):
        for key in ("message", "error", "error_description", "detail"):
            v = data.get(key)
            if isinstance(v, dict):
                v = v.get("message")
            if isinstance(v, str) and v:
                return f": {clean(v)}"
    return ""


def take(var: str) -> str:
    v = os.environ.pop(var, "")
    for other in CREDS:
        os.environ.pop(other, None)
    if not TOKEN.fullmatch(v):
        refuse(f"{var} is empty, not ASCII or holds whitespace")
    SECRETS.append(v)
    return v


def namespace(token: str) -> str:
    for prefix, ns in NAMESPACES:
        if token.startswith(prefix):
            return ns
    refuse("FB_UPLOAD_TOKEN starts with neither EAA (a Facebook user or System User token) "
           "nor GG (a Gaming user token); Meta names no upload namespace for it")
    return ""


def bundle_id_of(data) -> str:
    v = data.get("bundle_instance_id") if isinstance(data, dict) else None
    if isinstance(v, int) and not isinstance(v, bool):
        v = str(v)
    return v if isinstance(v, str) and BUNDLE_ID.fullmatch(v) else ""


def upload(path: str, app_id: str, graph_version: str) -> None:
    body = read_file(path)
    check_zip(body)
    token = take("FB_UPLOAD_TOKEN")
    ns = namespace(token)
    auth = {"Authorization": f"OAuth {token}", "Accept": "application/json"}
    query = urllib.parse.urlencode({"file_name": "bundle.zip", "file_length": str(len(body)),
                                    "file_type": "application/zip"})
    status, data = Api("graph").call("POST", f"/{graph_version}/{app_id}/uploads?{query}", auth)
    session = data.get("id") if isinstance(data, dict) else None
    if status != 200 or not isinstance(session, str) or not SESSION.fullmatch(session):
        refuse(f"Meta opened no upload session for app {app_id}: HTTP {status}{message(data)}")
    status, data = Api("rupload").call("POST", f"/{ns}/{session}", {
        **auth, "Offset": "0", "X-Entity-Length": str(len(body)), "Content-Length": str(len(body)),
        "Content-Type": "application/octet-stream", "type": "BUNDLE", "name": "bundle.zip"},
        body, write="upload")
    if status != 200:
        refuse(f"Meta refused the bundle: HTTP {status}{message(data)}")
    bundle = bundle_id_of(data)
    if not bundle:
        raise Unsure("Meta answered 200 to the upload and named no bundle_instance_id. It is not sent again.")
    print(f"bundle_instance_id={bundle}")
    print("uploaded=true")


def push(app_id: str, bundle: str) -> None:
    secret = take("FB_APP_SECRET")
    SECRETS.append(f"{app_id}|{secret}")
    auth = {"Authorization": f"Bearer {app_id}|{secret}", "X-API-Version": "1.0.0", "Accept": "application/json"}
    api = Api("assets")
    base = f"/instant-games/assets/{app_id}"

    def listed() -> bool:
        after, seen = "", set()
        for _ in range(MAX_PAGES):
            q = urllib.parse.urlencode({"limit": "100", **({"after": after} if after else {})})
            st, d = api.call("GET", f"{base}/bundles?{q}", auth)
            rows = d.get("data") if isinstance(d, dict) else None
            if st != 200 or not isinstance(rows, list):
                raise Failed(f"Meta answered HTTP {st} for the bundle list of app {app_id}{message(d)}")
            if any(bundle_id_of(r) == bundle for r in rows):
                return True
            paging = d.get("paging")
            cursors = paging.get("cursors") if isinstance(paging, dict) else None
            after = cursors.get("after") if isinstance(cursors, dict) else None
            if not isinstance(paging, dict) or not paging.get("next") or not isinstance(after, str):
                return False
            if not CURSOR.fullmatch(after):
                raise Failed("Meta named a paging cursor this client does not send")
            if after in seen:
                raise Failed(f"the bundle list of app {app_id} names the same page cursor twice")
            seen.add(after)
        raise Failed(f"the bundle list of app {app_id} is over {MAX_PAGES} pages")

    timeout = env_number("FB_PROCESS_TIMEOUT", 600)
    pause = env_number("POLL_SECONDS", 5)
    end = time.monotonic() + timeout
    while not listed():
        if time.monotonic() >= end:
            refuse(f"bundle {bundle} is not in the bundle list of app {app_id} after {timeout} s; "
                   "nothing was pushed. Push it from the App Dashboard once it is processed")
        print(f"waiting for bundle {bundle} to be listed", file=sys.stderr)
        time.sleep(pause)
    status, data = api.call("POST", f"{base}/push-to-production",
                            {**auth, "Content-Type": "application/json"},
                            json.dumps({"bundle_instance_id": bundle}).encode(), write="push")
    if status != 200:
        refuse(f"Meta refused to push bundle {bundle} to production: HTTP {status}{message(data)}")
    if not isinstance(data, dict):
        raise Unsure(f"Meta answered 200 to the push of bundle {bundle} with no JSON. It is not sent again.")
    if data.get("success") is False:
        refuse(f"Meta did not push bundle {bundle} to production{message(data)}")
    print("pushed=true")


def main() -> None:
    a = sys.argv[1:]
    if len(a) == 3 and a[0] == "zip":
        make_zip(a[1], a[2])
    elif len(a) == 2 and a[0] == "info":
        check_zip(read_file(a[1]))
    elif len(a) == 4 and a[0] == "upload":
        if not (APP_ID.fullmatch(a[2]) and GRAPH_VERSION.fullmatch(a[3])):
            refuse("upload takes a numeric app id and a Graph API version such as v24.0", 2)
        upload(a[1], a[2], a[3])
    elif len(a) == 3 and a[0] == "push":
        if not (APP_ID.fullmatch(a[1]) and BUNDLE_ID.fullmatch(a[2])):
            refuse("push takes a numeric app id and a numeric bundle instance id", 2)
        push(a[1], a[2])
    else:
        refuse("usage: facebook_instant_games.py zip|info|upload|push ...", 2)


if __name__ == "__main__":
    try:
        main()
    except Unsure as e:
        print(f"unsure={WROTE[0] or 'upload'}")
        refuse(str(e))
    except Failed as e:
        refuse(str(e))
    except Exception as exc:  # noqa: BLE001 - no traceback: it is not cleaned
        if WROTE[0]:
            print(f"unsure={WROTE[0]}")
        refuse(f"unexpected error: {type(exc).__name__}: {exc}")
