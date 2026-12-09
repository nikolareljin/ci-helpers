#!/usr/bin/env python3
"""A stand-in npm registry on 127.0.0.1 for tests/npm_publish_verdicts.sh.

    python3 -I tests/npm_registry_stub.py <port-file> <log-file> [token [private]]

Serves the two calls npm-publish makes: GET /<name> (the packument `npm
view` reads, 404 for an unknown package) and PUT /<name> (`npm publish`).
With a token, a PUT without `Authorization: Bearer <token>` gets 401. A
version already published gets 403, as on registry.npmjs.org. `private`
makes a GET without the token 401 too, as on a private registry. Each request
is one line in the log: method, path, and whether it carried the token.
The port it listens on is written to the port file.
"""
import base64
import hashlib
import json
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import unquote

port_file, log_file = sys.argv[1], sys.argv[2]
token = sys.argv[3] if len(sys.argv) > 3 else ""
private = len(sys.argv) > 4 and sys.argv[4] == "private"
packages: dict = {}


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def _send(self, code, body):
        data = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def _log(self):
        auth = self.headers.get("Authorization", "")
        mark = "token" if token and auth == f"Bearer {token}" else ("other-auth" if auth else "no-auth")
        with open(log_file, "a") as f:
            f.write(f"{self.command} {self.path} {mark}\n")
        return mark

    def _name(self):
        return unquote(self.path.split("?", 1)[0].lstrip("/"))

    def do_GET(self):
        if self._log() != "token" and private:
            self._send(401, {"error": "unauthorized"})
            return
        doc = packages.get(self._name())
        if doc is None:
            self._send(404, {"error": "Not found"})
        else:
            self._send(200, doc)

    def do_PUT(self):
        mark = self._log()
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", "0"))))
        if token and mark != "token":
            self._send(401, {"error": "unauthorized"})
            return
        name = self._name()
        doc = packages.setdefault(name, {"name": name, "dist-tags": {}, "versions": {}})
        for version, manifest in body.get("versions", {}).items():
            if version in doc["versions"]:
                self._send(403, {"error": "You cannot publish over the previously published versions: " + version})
                return
            att = next(iter(body.get("_attachments", {}).values()))
            data = base64.b64decode(att["data"])
            manifest["dist"] = {
                "tarball": f"http://127.0.0.1:{self.server.server_port}/{name}/-/{version}.tgz",
                "shasum": hashlib.sha1(data).hexdigest(),
                "integrity": "sha512-" + base64.b64encode(hashlib.sha512(data).digest()).decode(),
            }
            doc["versions"][version] = manifest
        doc["dist-tags"].update(body.get("dist-tags", {}))
        self._send(201, {"ok": True})


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
with open(port_file, "w") as f:
    f.write(str(server.server_port))
server.serve_forever()
