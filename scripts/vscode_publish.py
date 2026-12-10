#!/usr/bin/env python3
"""The .vsix and the registries, for scripts/vscode_publish.sh.

    python3 -I scripts/vscode_publish.py info <extension.vsix>
    python3 -I scripts/vscode_publish.py exists marketplace|openvsx <publisher> <name> <version>

info    Prints `publisher<TAB>name<TAB>version` from extension/package.json
        in the .vsix. Exit 1 with the reason on stderr for a .vsix
        vscode-publish.yml refuses: not a zip, a member twice, an absolute
        path, a `..` or `\\` in a name, a link, no extension/package.json or
        extension.vsixmanifest, a manifest Identity that is not the
        package.json's, a publisher or name the registries refuse, or a
        version that is not X.Y.Z (the Marketplace takes no semver
        prerelease or build metadata). Nothing is extracted.
exists  Asks a registry whether publisher.name has that version, with no
        credential. Exit 0 it has, 1 it has not, 3 no clear answer.
        MARKETPLACE_URL (default
        https://marketplace.visualstudio.com/_apis/public/gallery) and
        OPENVSX_URL (default https://open-vsx.org) name another path on
        those two hosts, over https, or http://127.0.0.1:<port> for a test.
        No other host is contacted and no redirect is followed.
"""
import http.client
import json
import os
import re
import ssl
import stat
import sys
import zipfile

ID_PART = re.compile(r"[a-z0-9][a-z0-9-]{0,127}", re.I)
VERSION = re.compile(r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)")


def refuse(msg: str, code: int = 1) -> None:
    print(msg, file=sys.stderr)
    sys.exit(code)


def vsix_info(path: str) -> None:
    try:
        zf = zipfile.ZipFile(path)
        members = zf.infolist()
    except Exception as e:  # noqa: BLE001 - any read failure is a refusal
        refuse(f"the .vsix cannot be read as a zip: {e}")
    seen = set()
    for m in members:
        n = m.filename
        if n in seen:
            refuse(f"the .vsix holds '{n}' twice")
        seen.add(n)
        if n.startswith("/") or "\\" in n or ".." in n.split("/") or re.match(r"[A-Za-z]:", n):
            refuse(f"the .vsix holds '{n}', a path outside the package")
        # Unix mode bits, when the writer set them. A mode with no file
        # type (permissions only) is a plain file, as unzip reads it.
        kind = stat.S_IFMT(m.external_attr >> 16)
        if kind and kind not in (stat.S_IFREG, stat.S_IFDIR):
            refuse(f"the .vsix holds '{n}', which is not a file or a directory")
    for need in ("extension/package.json", "extension.vsixmanifest"):
        if need not in seen:
            refuse(f"the .vsix has no {need}")
    try:
        pkg = json.loads(zf.read("extension/package.json"))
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
    manifest = zf.read("extension.vsixmanifest").decode("utf-8", "replace")
    ident = re.search(r"<Identity\b[^>]*>", manifest)
    if not ident:
        refuse("extension.vsixmanifest has no Identity")
    attrs = dict(re.findall(r'(\w+)="([^"]*)"', ident.group(0)))
    if (attrs.get("Publisher"), attrs.get("Id"), attrs.get("Version")) != (publisher, name, version):
        refuse(f"extension.vsixmanifest names {attrs.get('Publisher')}.{attrs.get('Id')}@{attrs.get('Version')}; "
               f"package.json names {publisher}.{name}@{version}")
    print(f"{publisher}\t{name}\t{version}")


# The only hosts asked, over https. MARKETPLACE_URL and OPENVSX_URL may
# name another path on them, or http://127.0.0.1:<port> for a test.
HOSTS = {"MARKETPLACE_URL": "marketplace.visualstudio.com", "OPENVSX_URL": "open-vsx.org"}


def base_url(var: str, default: str) -> tuple[str, str, int, str]:
    """(scheme, host, port, path prefix) of the registry, or a refusal."""
    url = os.environ.get(var) or default
    m = re.fullmatch(r"https://([a-z0-9.-]+)(/[A-Za-z0-9._/-]*)?", url)
    if m and m.group(1) == HOSTS[var]:
        return "https", m.group(1), 443, (m.group(2) or "").rstrip("/")
    m = re.fullmatch(r"http://127\.0\.0\.1:([0-9]{1,5})(/[A-Za-z0-9._/-]*)?", url)
    if m:
        return "http", "127.0.0.1", int(m.group(1)), (m.group(2) or "").rstrip("/")
    refuse(f"{var} must be https://{HOSTS[var]}/... (or http://127.0.0.1:<port> for a test); got {url!r}", 2)
    raise AssertionError  # refuse exits


def fetch(var: str, default: str, method: str, path: str, body: bytes | None = None,
          headers: dict | None = None) -> tuple[int, bytes]:
    scheme, host, port, prefix = base_url(var, default)
    if scheme == "https":
        conn = http.client.HTTPSConnection(host, port, timeout=30, context=ssl.create_default_context())
    else:
        conn = http.client.HTTPConnection(host, port, timeout=30)
    try:
        conn.request(method, prefix + path, body=body, headers=headers or {})
        r = conn.getresponse()
        return r.status, r.read(4 << 20)
    except (OSError, http.client.HTTPException) as e:
        refuse(f"no answer from {host}: {e}", 3)
    finally:
        conn.close()
    return 0, b""


def exists(registry: str, publisher: str, name: str, version: str) -> None:
    if not (ID_PART.fullmatch(publisher) and ID_PART.fullmatch(name) and VERSION.fullmatch(version)):
        refuse("exists takes a publisher, a name and an X.Y.Z version", 2)
    ext = f"{publisher}.{name}"
    if registry == "marketplace":
        # filterType 7 is the extension name (publisher.name); flags 1 asks
        # for every version.
        body = json.dumps({"filters": [{"criteria": [{"filterType": 7, "value": ext}],
                                        "pageNumber": 1, "pageSize": 1}], "flags": 1}).encode()
        code, data = fetch("MARKETPLACE_URL", "https://marketplace.visualstudio.com/_apis/public/gallery",
                           "POST", "/extensionquery", body, {
                               "Content-Type": "application/json",
                               "Accept": "application/json;api-version=3.0-preview.1"})
        if code != 200:
            refuse(f"the Marketplace answered HTTP {code} for {ext}", 3)
        try:
            exts = json.loads(data)["results"][0]["extensions"]
            found = [e for e in exts if f"{e['publisher']['publisherName']}.{e['extensionName']}".lower() == ext.lower()]
            versions = {v["version"] for e in found for v in e.get("versions", [])}
        except Exception as e:  # noqa: BLE001
            refuse(f"the Marketplace answer for {ext} is not one this script reads: {e}", 3)
        sys.exit(0 if version in versions else 1)
    if registry == "openvsx":
        code, data = fetch("OPENVSX_URL", "https://open-vsx.org", "GET",
                           f"/api/{publisher}/{name}/{version}", None, {"Accept": "application/json"})
        if code == 404:
            sys.exit(1)
        if code != 200:
            refuse(f"Open VSX answered HTTP {code} for {ext}@{version}", 3)
        try:
            got = json.loads(data).get("version")
        except Exception as e:  # noqa: BLE001
            refuse(f"the Open VSX answer for {ext}@{version} is not JSON: {e}", 3)
        sys.exit(0 if got == version else 1)
    refuse(f"unknown registry {registry!r}", 2)


def main() -> None:
    a = sys.argv[1:]
    if len(a) == 2 and a[0] == "info":
        vsix_info(a[1])
    elif len(a) == 5 and a[0] == "exists":
        exists(*a[1:])
    else:
        refuse(__doc__.strip().splitlines()[2], 2)


if __name__ == "__main__":
    main()
