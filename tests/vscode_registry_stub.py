#!/usr/bin/env python3
"""A stand-in Marketplace and Open VSX on 127.0.0.1 for tests/vscode_publish_verdicts.sh.

    python3 -I tests/vscode_registry_stub.py <port-file> <log-file> [registry:publisher.name@version ...]

Serves the calls scripts/vscode_publish.py makes, with the shapes the real
services answer with:

  POST /gallery/extensionquery    the Marketplace query (filterType 7,
                                  flags 1): every version of the extension
  GET  /openvsx/api/<ns>/<name>/<version>
                                  200 with the version, or 404

and one for the stand-in vsce and ovsx the test runs:

  POST /add/<registry>/<publisher.name>/<version>   list that version

An extension named `broken` gets HTTP 500 from both. Each request is one
line in the log. The port it listens on is written to the port file.
"""
import json
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

port_out = open(sys.argv[1], "w")
log_out = open(sys.argv[2], "a", buffering=1)
listed: dict = {"marketplace": {}, "openvsx": {}}
for arg in sys.argv[3:]:
    reg, rest = arg.split(":", 1)
    ext, ver = rest.split("@", 1)
    listed[reg].setdefault(ext.lower(), set()).add(ver)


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

    def do_GET(self):
        log_out.write(f"GET {self.path}\n")
        parts = self.path.split("/")
        if len(parts) == 6 and parts[1:3] == ["openvsx", "api"]:
            ns, name, ver = parts[3:6]
            if name == "broken":
                return self._send(500, {"error": "stand-in failure"})
            if ver in listed["openvsx"].get(f"{ns}.{name}".lower(), set()):
                return self._send(200, {"namespace": ns, "name": name, "version": ver})
            return self._send(404, {"error": f"Extension not found: {ns}.{name} {ver}"})
        self._send(404, {})

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        log_out.write(f"POST {self.path}\n")
        parts = self.path.split("/")
        if self.path == "/gallery/extensionquery":
            ext = json.loads(body)["filters"][0]["criteria"][0]["value"]
            if ext.endswith(".broken"):
                return self._send(500, {"message": "stand-in failure"})
            pub, name = ext.split(".", 1)
            versions = listed["marketplace"].get(ext.lower())
            exts = [] if versions is None else [{
                "publisher": {"publisherName": pub}, "extensionName": name,
                "versions": [{"version": v} for v in sorted(versions)]}]
            return self._send(200, {"results": [{"extensions": exts}]})
        if len(parts) == 5 and parts[1] == "add":
            listed[parts[2]].setdefault(parts[3].lower(), set()).add(parts[4])
            return self._send(200, {})
        self._send(404, {})


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
port_out.write(str(server.server_address[1]))
port_out.close()
server.serve_forever()
