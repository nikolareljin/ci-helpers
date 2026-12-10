#!/usr/bin/env python3
"""The .vsix and the two registries, for scripts/vscode_publish.sh.

    python3 -I vscode_publish.py info <extension.vsix>
    python3 -I vscode_publish.py exists marketplace|openvsx <publisher> <name> <version>
    env VSCE_PAT=... python3 -I vscode_publish.py publish marketplace <vsix> <publisher> <name> <version>
    env OVSX_PAT=... python3 -I vscode_publish.py publish openvsx <vsix> <publisher> <name> <version>

info     Prints `publisher<TAB>name<TAB>version` from extension/package.json
         in the .vsix. Refused (exit 1, the reason on stderr): not a zip, a
         file over 256 MiB, an entry name that is absolute, has a drive
         letter, a backslash or a `..` segment (the rules of
         scripts/extract_zip.py), an entry twice (also when only the case
         differs), a link, no extension/package.json or
         extension.vsixmanifest or either over 1 MiB, a manifest Identity
         that is not the package.json's, a publisher or name the registries
         refuse, and a version that is not X.Y.Z (the Marketplace takes no
         prerelease or build suffix). Nothing is extracted.
exists   Asks a registry, with no credential, whether publisher.name has
         that version. Exit 0 it has, 1 it has not, 3 no clear answer.
publish  Uploads the .vsix:

  Marketplace, Basic auth with the user `OAuth` and the token, as vsce does:
    POST {base}/_apis/public/gallery/extensionquery    every version (flags 1)
    POST {base}/_apis/gallery/publishers/{publisher}/extensions?api-version=7.2-preview.2
         a new extension
    PUT  {base}/_apis/gallery/publishers/{publisher}/extensions/{name}?api-version=7.2-preview.2
         a new version of one the Marketplace has
    The routes and api-version are Microsoft's own client's
    (azure-devops-extension-api, GalleryClient createExtensionWithPublisher
    and updateExtension;
    https://learn.microsoft.com/javascript/api/azure-devops-extension-api/galleryrestclient).
  Open VSX, `Authorization: Bearer <token>`:
    POST {base}/api/-/publish        the .vsix as application/octet-stream;
                                     201 is published
    https://open-vsx.org/v3/api-docs (operation publish_1; the `token`
    query parameter is deprecated there and never sent).

The bodies are the .vsix bytes, as they are. Hosts: marketplace.visualstudio.com
and open-vsx.org over https, TLS verified; MARKETPLACE_URL and OPENVSX_URL
may name http://127.0.0.1:<port> for a test, and nothing else. A redirect
is never followed. An answer over 4 MiB is refused.

The token is read from VSCE_PAT or OVSX_PAT and removed from the
environment at once; it is never printed, and a server message is cut to
printable ASCII with the token blanked. Only a 429 is tried again, after its
Retry-After. An upload that gets no answer, a 5xx, a redirect or an answer
that is not JSON is not sent again: the registry may have taken it.
`unsure=upload` is printed then. A publish the registry took prints
published=true. Exit 0 done, 1 refused or failed, 2 usage, 3 no clear
answer (exists).
"""
from __future__ import annotations

import base64
import http.client
import io
import json
import os
import re
import ssl
import stat
import sys
import time
import zipfile

# re.ASCII: with re.I alone, [a-z] also takes U+212A (Kelvin) and U+017F.
ID_PART = re.compile(r"[a-z0-9][a-z0-9-]{0,127}", re.I | re.ASCII)
VERSION = re.compile(r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)")
MAX_VSIX = 256 << 20
MAX_META = 1 << 20
LIMIT = 4 << 20
TIMEOUT = 120
RATE_WAITS = 5
API_VERSION = "7.2-preview.2"
AGENT = "ci-helpers-vscode-publish"
HOSTS = {
    "marketplace": ("MARKETPLACE_URL", "marketplace.visualstudio.com"),
    "openvsx": ("OPENVSX_URL", "open-vsx.org"),
}
SECRET = ""
# base64 of OAuth:<token>, the Basic credential: a server may echo the header.
AUTH_PAIR = ""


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
    """Printable ASCII, the token blanked, at most 300 characters."""
    s = "".join(c if 32 <= ord(c) < 127 else "?" for c in str(text))
    s = blank(s, (SECRET, AUTH_PAIR))
    return s[:300]


def bad_name(name: str) -> bool:
    return (name.startswith("/") or "\\" in name or (len(name) > 1 and name[1] == ":")
            or ".." in name.rstrip("/").split("/"))


def read_vsix(path: str) -> bytes:
    """The .vsix bytes: a regular file, never through a symlink, at most MAX_VSIX."""
    try:
        fd = os.open(path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
    except OSError as e:
        refuse(f"the .vsix cannot be opened: {e}")
    with os.fdopen(fd, "rb") as f:
        if not stat.S_ISREG(os.fstat(f.fileno()).st_mode):
            refuse("the .vsix is not a regular file")
        data = f.read(MAX_VSIX + 1)
    if len(data) > MAX_VSIX:
        refuse(f"the .vsix is over {MAX_VSIX >> 20} MiB")
    return data


def vsix_info(data: bytes) -> tuple[str, str, str]:
    try:
        zf = zipfile.ZipFile(io.BytesIO(data))
        members = zf.infolist()
    except Exception as e:  # noqa: BLE001 - any read failure is a refusal
        refuse(f"the .vsix cannot be read as a zip: {e}")
    seen = set()
    by_name = {}
    for m in members:
        n = m.filename
        if n.casefold() in seen:
            refuse(f"the .vsix holds '{n}' twice")
        seen.add(n.casefold())
        by_name[n] = m
        if bad_name(n):
            refuse(f"the .vsix holds '{n}', a path outside the package")
        # Unix mode bits, when the writer set them. A mode with no file
        # type (permissions only) is a plain file, as unzip reads it.
        kind = stat.S_IFMT(m.external_attr >> 16)
        if kind and kind not in (stat.S_IFREG, stat.S_IFDIR):
            refuse(f"the .vsix holds '{n}', which is not a file or a directory")
    meta = {}
    for need in ("extension/package.json", "extension.vsixmanifest"):
        if need not in by_name:
            refuse(f"the .vsix has no {need}")
        if by_name[need].file_size > MAX_META:
            refuse(f"{need} in the .vsix is over 1 MiB")
        with zf.open(by_name[need]) as f:
            data = f.read(MAX_META + 1)
        if len(data) > MAX_META:
            refuse(f"{need} in the .vsix is over 1 MiB")
        meta[need] = data
    try:
        pkg = json.loads(meta["extension/package.json"])
    except Exception as e:  # noqa: BLE001
        refuse(f"extension/package.json is not JSON: {e}")
    if not isinstance(pkg, dict):
        refuse("extension/package.json is not an object")
    publisher, name, version = pkg.get("publisher"), pkg.get("name"), pkg.get("version")
    for label, value in (("publisher", publisher), ("name", name)):
        if not isinstance(value, str) or not ID_PART.fullmatch(value):
            refuse(f"{label} {value!r} is not one the registries take (letters, digits and '-')")
    if not isinstance(version, str) or not VERSION.fullmatch(version):
        refuse(f"version {version!r} is not X.Y.Z; the Marketplace takes no prerelease or build suffix")
    manifest = meta["extension.vsixmanifest"].decode("utf-8", "replace")
    ident = re.search(r"<Identity\b[^>]*>", manifest)
    if not ident:
        refuse("extension.vsixmanifest has no Identity")
    attrs = dict(re.findall(r'(\w+)="([^"]*)"', ident.group(0)))
    if (attrs.get("Publisher"), attrs.get("Id"), attrs.get("Version")) != (publisher, name, version):
        refuse(f"extension.vsixmanifest names {attrs.get('Publisher')}.{attrs.get('Id')}@{attrs.get('Version')}; "
               f"package.json names {publisher}.{name}@{version}")
    return publisher, name, version


class Api:
    """One registry, over one host: TLS verified, no redirect, capped answers."""

    def __init__(self, registry: str, auth: str = ""):
        var, host = HOSTS[registry]
        url = os.environ.get(var) or f"https://{host}"
        m = re.fullmatch(r"https://([a-z0-9.-]+)/?", url)
        if m and m.group(1) == host:
            self.plain, self.host, self.port = False, host, 443
        else:
            m = re.fullmatch(r"http://127\.0\.0\.1:([0-9]{1,5})/?", url)
            if not m or not 0 < int(m.group(1)) < 65536:
                refuse(f"{var} must be https://{host} (or http://127.0.0.1:<port> for a test); got {url!r}", 2)
            self.plain, self.host, self.port = True, "127.0.0.1", int(m.group(1))
        self.auth = auth

    def once(self, method: str, path: str, headers: dict, body) -> tuple[int, str, bytes]:
        if self.plain:
            conn = http.client.HTTPConnection(self.host, self.port, timeout=TIMEOUT)
        else:
            conn = http.client.HTTPSConnection(self.host, self.port, timeout=TIMEOUT,
                                               context=ssl.create_default_context())
        try:
            sent = {"User-Agent": AGENT}
            if self.auth:
                sent["Authorization"] = self.auth
            sent.update(headers)
            conn.request(method, path, body=body, headers=sent)
            answer = conn.getresponse()
            data = answer.read(LIMIT + 1)
            if len(data) > LIMIT:
                raise Failed(f"{method} {self.host}{path}: the answer is over {LIMIT} bytes")
            return answer.status, answer.getheader("Retry-After") or "", data
        finally:
            conn.close()

    def call(self, method: str, path: str, headers: dict | None = None, body: bytes | None = None,
             write: bool = False) -> tuple[int, object]:
        """One request; returns (status, parsed JSON or None). Only a 429 is
        tried again. For a write, no answer, a 5xx, a redirect, an answer too
        long and a 2xx that is not JSON raise Unsure."""
        what = f"{method} {self.host}{path.split('?')[0]}"
        maybe = " It is not sent again: the registry may have taken it."
        limited = 0
        while True:
            try:
                status, retry, data = self.once(method, path, headers or {}, body)
            except (OSError, http.client.HTTPException) as exc:
                text = f"{what}: no answer ({type(exc).__name__}: {exc})"
                raise Unsure(text + "." + maybe) if write else Failed(text)
            except Failed as exc:
                raise Unsure(f"{exc}.{maybe}") if write else exc
            if 300 <= status < 400:
                text = f"{what}: the registry answered a redirect ({status}); it is not followed"
                raise Unsure(text + "." + maybe) if write else Failed(text)
            if status == 429:
                limited += 1
                if limited > RATE_WAITS:
                    raise Failed(f"{what}: the registry still answers 429 (rate limited)")
                wait = min(int(retry), 60) if re.fullmatch(r"[0-9]{1,6}", retry) else 15
                print(clean(f"{what}: 429 (rate limited), waiting {wait} s"), file=sys.stderr)
                time.sleep(wait)
                continue
            if status >= 500:
                text = f"{what}: the registry answered {status}{message(data)}"
                raise Unsure(text + "." + maybe) if write else Failed(text)
            try:
                parsed = json.loads(data) if data else None
            except (ValueError, RecursionError):
                parsed = None
            if write and 200 <= status < 300 and not isinstance(parsed, dict):
                raise Unsure(f"{what}: the registry answered {status} with no JSON.{maybe}")
            return status, parsed


def message(data) -> str:
    if isinstance(data, (bytes, bytearray)):
        try:
            data = json.loads(data)
        except (ValueError, RecursionError):
            return ""
    if isinstance(data, dict):
        for key in ("message", "error"):
            if isinstance(data.get(key), str) and data[key]:
                return f": {clean(data[key])}"
    return ""


def marketplace_versions(api: Api, publisher: str, name: str) -> set | None:
    """Every version the Marketplace lists, or None when it has no such extension."""
    ext = f"{publisher}.{name}"
    body = json.dumps({"filters": [{"criteria": [{"filterType": 7, "value": ext}],
                                    "pageNumber": 1, "pageSize": 1}], "flags": 1}).encode()
    status, data = api.call("POST", "/_apis/public/gallery/extensionquery", {
        "Content-Type": "application/json", "Accept": "application/json;api-version=3.0-preview.1"}, body)
    if status != 200:
        raise Failed(f"the Marketplace answered HTTP {status} for {ext}{message(data)}")
    try:
        exts = data["results"][0]["extensions"]
        found = [e for e in exts if f"{e['publisher']['publisherName']}.{e['extensionName']}".lower() == ext.lower()]
        if not found:
            return None
        return {v["version"] for e in found for v in e.get("versions", [])}
    except (KeyError, IndexError, TypeError) as e:
        raise Failed(f"the Marketplace answer for {ext} is not one this script reads: {e}")


def openvsx_has(api: Api, publisher: str, name: str, version: str) -> bool:
    status, data = api.call("GET", f"/api/{publisher}/{name}/{version}", {"Accept": "application/json"})
    if status == 404:
        return False
    if status != 200 or not isinstance(data, dict):
        raise Failed(f"Open VSX answered HTTP {status} for {publisher}.{name}@{version}{message(data)}")
    return data.get("version") == version


def exists(registry: str, publisher: str, name: str, version: str) -> None:
    try:
        if registry == "marketplace":
            have = version in (marketplace_versions(Api(registry), publisher, name) or set())
        else:
            have = openvsx_has(Api(registry), publisher, name, version)
    except Failed as e:
        refuse(str(e), 3)
    sys.exit(0 if have else 1)


def publish(registry: str, path: str, publisher: str, name: str, version: str) -> None:
    global SECRET, AUTH_PAIR
    var = "VSCE_PAT" if registry == "marketplace" else "OVSX_PAT"
    SECRET = os.environ.pop(var, "")
    if not SECRET or re.search(r"[\s\x00-\x1f\x7f]", SECRET):
        refuse(f"{var} is empty or holds whitespace")
    body = read_vsix(path)
    if vsix_info(body) != (publisher, name, version):
        refuse("the .vsix is not the extension named on the command line")
    headers = {"Content-Type": "application/octet-stream", "Content-Length": str(len(body))}
    try:
        if registry == "marketplace":
            AUTH_PAIR = base64.b64encode(f"OAuth:{SECRET}".encode()).decode()
            auth = "Basic " + AUTH_PAIR
            api = Api(registry, auth)
            versions = marketplace_versions(api, publisher, name)
            if versions is not None and version in versions:
                refuse(f"{publisher}.{name}@{version} is already on the Visual Studio Marketplace")
            headers["Accept"] = f"application/json;api-version={API_VERSION}"
            if versions is None:
                status, data = api.call("POST", f"/_apis/gallery/publishers/{publisher}/extensions"
                                        f"?api-version={API_VERSION}", headers, body, write=True)
            else:
                status, data = api.call("PUT", f"/_apis/gallery/publishers/{publisher}/extensions/{name}"
                                        f"?api-version={API_VERSION}", headers, body, write=True)
            ok = status in (200, 201)
        else:
            api = Api(registry, f"Bearer {SECRET}")
            headers["Accept"] = "application/json"
            status, data = api.call("POST", "/api/-/publish", headers, body, write=True)
            ok = status == 201
    except Unsure as e:
        print("unsure=upload")
        refuse(str(e))
    except Failed as e:
        refuse(str(e))
    if not ok:
        refuse(f"the registry refused {publisher}.{name}@{version}: HTTP {status}{message(data)}")
    print("published=true")


def main() -> None:
    a = sys.argv[1:]
    if len(a) == 2 and a[0] == "info":
        print("\t".join(vsix_info(read_vsix(a[1]))))
    elif len(a) == 5 and a[0] == "exists" and a[1] in HOSTS:
        if not (ID_PART.fullmatch(a[2]) and ID_PART.fullmatch(a[3]) and VERSION.fullmatch(a[4])):
            refuse("exists takes a publisher, a name and an X.Y.Z version", 2)
        exists(*a[1:])
    elif len(a) == 6 and a[0] == "publish" and a[1] in HOSTS:
        publish(*a[1:])
    else:
        refuse("usage: vscode_publish.py info|exists|publish ...", 2)


if __name__ == "__main__":
    main()
