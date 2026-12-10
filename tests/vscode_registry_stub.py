#!/usr/bin/env python3
"""A stand-in Marketplace and Open VSX on 127.0.0.1 for tests/vscode_publish_verdicts.sh.

    env STUB_TOKEN=<token> python3 -I tests/vscode_registry_stub.py <port-file> <log-file> \\
        [registry:publisher.name@version ...]

Serves the calls scripts/vscode_publish.py makes, with the shapes the real
services answer with:

  POST /_apis/public/gallery/extensionquery          every version (flags 1)
  POST /_apis/gallery/publishers/<p>/extensions      a new extension
  PUT  /_apis/gallery/publishers/<p>/extensions/<n>  a new version; 409 for
                                                     one it has
  GET  /api/<ns>/<name>/<version>                    200 with the version, or 404
  POST /api/-/publish                                201; 400 for a version it has

A Marketplace write needs `Authorization: Basic base64(OAuth:<token>)`, an
Open VSX one `Authorization: Bearer <token>`; anything else is 401. The
publisher, name and version of an upload are read from the .vsix body.

Names that misbehave: `broken` answers 500 to everything, `flaky` answers a
write 429 (Retry-After: 0) once and then takes it, `slow` the same with
Retry-After: 3, `lost` takes a write and
answers 500, `moved` answers a write 302, `huge` answers a write with 5
MiB, `deep` answers a write with JSON nested 100000 deep;
`hidden` takes a write and never lists it. Each request is one line in the log: method, path, and whether its
credential was right. The port is written to the port file.
"""
import base64
import io
import json
import os
import re
import sys
import zipfile
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

port_out = open(sys.argv[1], "w")
log_out = open(sys.argv[2], "a", buffering=1)
token = os.environ.get("STUB_TOKEN", "")
listed: dict = {"marketplace": {}, "openvsx": {}}
for arg in sys.argv[3:]:
    reg, rest = arg.split(":", 1)
    ext, ver = rest.split("@", 1)
    listed[reg].setdefault(ext.lower(), set()).add(ver)
flaky_seen: set = set()


def vsix_id(body: bytes):
    with zipfile.ZipFile(io.BytesIO(body)) as z:
        pkg = json.loads(z.read("extension/package.json"))
    return pkg["publisher"], pkg["name"], pkg["version"]


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def _send(self, code, body, headers=None):
        data = body if isinstance(body, bytes) else json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(data)

    def _auth(self, registry):
        want = ("Basic " + base64.b64encode(f"OAuth:{token}".encode()).decode()
                if registry == "marketplace" else f"Bearer {token}")
        return bool(token) and self.headers.get("Authorization") == want

    def _body(self):
        return self.rfile.read(int(self.headers.get("Content-Length") or 0))

    def do_GET(self):
        log_out.write(f"GET {self.path}\n")
        m = re.fullmatch(r"/api/([^/]+)/([^/]+)/([^/]+)", self.path)
        if m:
            ns, name, ver = m.groups()
            if name == "broken":
                return self._send(500, {"error": "stand-in failure"})
            if ver in listed["openvsx"].get(f"{ns}.{name}".lower(), set()):
                return self._send(200, {"namespace": ns, "name": name, "version": ver})
            return self._send(404, {"error": f"Extension not found: {ns}.{name} {ver}"})
        self._send(404, {})

    def _write(self, registry, body, ok_code, dup_code, dup_body):
        auth = self._auth(registry)
        log_out.write(f"{self.command} {self.path} auth={'ok' if auth else 'bad'}\n")
        if not auth:
            return self._send(401, {"message": "TF400813: not authorized"})
        pub, name, ver = vsix_id(body)
        key = f"{pub}.{name}".lower()
        if name in ("flaky", "slow") and key not in flaky_seen:
            flaky_seen.add(key)
            wait = "3" if name == "slow" else "0"
            return self._send(429, {"message": "slow down"}, {"Retry-After": wait})
        if name == "moved":
            return self._send(302, {}, {"Location": "https://example.invalid/"})
        if ver in listed[registry].get(key, set()):
            return self._send(dup_code, dup_body)
        if name == "hidden":
            return self._send(ok_code, {"publisher": pub, "name": name, "version": ver})
        listed[registry].setdefault(key, set()).add(ver)
        if name == "lost":
            return self._send(500, {"message": "stand-in failure after the write"})
        if name == "deep":
            return self._send(ok_code, b"[" * 100000 + b"]" * 100000)
        if name == "huge":
            return self._send(ok_code, b"{" + b" " * (5 << 20) + b"}")
        return self._send(ok_code, {"publisher": pub, "name": name, "version": ver})

    def do_PUT(self):
        body = self._body()
        if re.fullmatch(r"/_apis/gallery/publishers/[^/]+/extensions/[^/?]+\?api-version=7\.2-preview\.2", self.path):
            return self._write("marketplace", body, 200, 409, {"message": "version exists"})
        log_out.write(f"PUT {self.path}\n")
        self._send(404, {})

    def do_POST(self):
        body = self._body()
        if self.path == "/_apis/public/gallery/extensionquery":
            log_out.write(f"POST {self.path}\n")
            ext = json.loads(body)["filters"][0]["criteria"][0]["value"]
            if ext.endswith(".broken"):
                return self._send(500, {"message": "stand-in failure"})
            pub, name = ext.split(".", 1)
            versions = listed["marketplace"].get(ext.lower())
            exts = [] if versions is None else [{
                "publisher": {"publisherName": pub}, "extensionName": name,
                "versions": [{"version": v} for v in sorted(versions)]}]
            return self._send(200, {"results": [{"extensions": exts}]})
        if re.fullmatch(r"/_apis/gallery/publishers/[^/]+/extensions\?api-version=7\.2-preview\.2", self.path):
            return self._write("marketplace", body, 201, 409, {"message": "extension exists"})
        if self.path == "/api/-/publish":
            return self._write("openvsx", body, 201, 400, {"error": "version is already published"})
        log_out.write(f"POST {self.path}\n")
        self._send(404, {})


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
port_out.write(str(server.server_address[1]))
port_out.close()
server.serve_forever()
