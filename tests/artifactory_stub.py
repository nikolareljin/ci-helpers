#!/usr/bin/env python3
"""A stand-in Artifactory on 127.0.0.1 for tests/artifactory_publish_verdicts.sh.

    python3 -I tests/artifactory_stub.py <port-file> <log-file> <token> <user:password> [fault [anon]]

Serves the calls artifactory-publish makes, under /artifactory:
GET /api/storage/<repo>/<path> (the file's checksums and size, 404 when it
is not stored) and PUT /<repo>/<path> (a checksum deploy, 404 when the
content is not stored, or the file, refused with 409 when its sha256 or
sha1 is not the one in the headers). A request without the token or the
user and password gets 401; `anon` lets a GET through without them. A PUT
to the repository missing-local gets 404, as for a repository that does not
exist.

fault applies to the first PUT that carries the file: `5xx` answers 500,
`redirect` 302 to another host, `nojson` 201 with text, `deep`
201 with JSON nested past Python's recursion limit, `drop` closes the
connection with no answer (after storing the file), `429` answers 429 once
and then serves, `lie` stores other bytes than were sent. `build-5xx` and
`build-drop` apply to the build-info PUT instead; `build-403` refuses it,
`build-200` and `build-201` take it with that status and no body.
`build-302` answers a redirect, `build-503` 503, `build-text` 200 with
text, `build-list` 200 with a JSON list, `build-slow` waits SLOW seconds
(past the client's timeout in the tests) and closes. `empty201` answers
the first upload 201 with no body (after storing the file). `none`: no
fault.

PUT /api/build takes a build-info: refused with 400 unless it names the
build, its number, its URL and, for each artifact, a sha256 and a sha1 of a
file that is stored at its path; else 204 with no body. Its body is the
next line of the log, after `BODY `.

Each request is one line in the log: method, path, whether it carried the
credential, and `deploy` for a checksum deploy. The port it listens on is
written to the port file.
"""
import base64
import hashlib
import json
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import unquote

port_out = open(sys.argv[1], "w")
log_out = open(sys.argv[2], "a", buffering=1)
token = sys.argv[3]
basic = "Basic " + base64.b64encode(sys.argv[4].encode()).decode()
fault = sys.argv[5] if len(sys.argv) > 5 else "none"
anon = len(sys.argv) > 6 and sys.argv[6] == "anon"
PREFIX = "/artifactory"
files: dict = {}      # repo/path -> bytes
by_sha: dict = {}     # sha256 -> bytes
state = {"faulted": False}
SLOW = 5
# The digests Artifactory reports next to the sha256.
SHA1, MD5 = "sha1", "md5"


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def send(self, code, body, ctype="application/json", extra=None):
        data = body if isinstance(body, bytes) else json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(data)

    def authed(self):
        return self.headers.get("Authorization") in (f"Bearer {token}", basic)

    def path_in(self):
        if not self.path.startswith(PREFIX + "/"):
            return None
        return unquote(self.path[len(PREFIX) + 1:])

    def do_GET(self):
        path = self.path_in()
        ok = self.authed()
        log_out.write(f"GET {self.path} {'auth' if ok else 'anon'}\n")
        if path is None or not path.startswith("api/storage/"):
            return self.send(404, {"errors": [{"status": 404, "message": "Not Found"}]})
        if not ok and not anon:
            return self.send(401, {"errors": [{"status": 401, "message": "Bad credentials"}]})
        key = path[len("api/storage/"):]
        if key not in files:
            return self.send(404, {"errors": [{"status": 404, "message": "Unable to find item"}]})
        data = files[key]
        return self.send(200, {"repo": key.split("/")[0], "path": "/" + key.split("/", 1)[1], "size": str(len(data)),
                               "checksums": {"sha1": hashlib.new(SHA1, data).hexdigest(),
                                             "sha256": hashlib.sha256(data).hexdigest(),
                                             "md5": hashlib.new(MD5, data).hexdigest()}})

    def do_PUT(self):
        key = self.path_in()
        ok = self.authed()
        deploy = self.headers.get("X-Checksum-Deploy") == "true"
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length) if length else b""
        if key != "api/build":
            log_out.write(f"PUT {self.path} {'auth' if ok else 'anon'}{' deploy' if deploy else ''}\n")
        if key == "api/build":
            log_out.write(f"PUT {self.path} {'auth' if ok else 'anon'} build\n")
            return self.build(ok, body)
        if key is None or "/" not in key:
            return self.send(400, {"errors": [{"status": 400, "message": "bad path"}]})
        if not ok:
            return self.send(401, {"errors": [{"status": 401, "message": "Bad credentials"}]})
        if key.startswith("missing-local/"):
            return self.send(404, {"errors": [{"status": 404, "message": "Repo 'missing-local' not found"}]})
        sha256 = self.headers.get("X-Checksum-Sha256", "")
        sha1 = self.headers.get("X-Checksum-Sha1", "")
        if deploy:
            if sha256 not in by_sha:
                return self.send(404, {"errors": [{"status": 404, "message": "Checksum deploy failed"}]})
            files[key] = by_sha[sha256]
            return self.send(201, {"repo": key.split("/")[0], "checksums": {"sha256": sha256}})
        if hashlib.sha256(body).hexdigest() != sha256 or hashlib.new(SHA1, body).hexdigest() != sha1:
            return self.send(409, {"errors": [{"status": 409, "message": "Checksum mismatch"}]})
        if fault != "none" and not state["faulted"]:
            state["faulted"] = True
            if fault == "5xx":
                return self.send(500, {"errors": [{"status": 500, "message": "boom"}]})
            if fault == "empty201":
                files[key] = body
                self.send_response(201)
                self.send_header("Content-Length", "0")
                self.end_headers()
                return None
            if fault == "redirect":
                return self.send(302, b"", "text/plain", {"Location": "https://elsewhere.invalid/x"})
            if fault == "nojson":
                files[key] = body
                return self.send(201, b"<html>ok</html>", "text/html")
            if fault == "deep":
                files[key] = body
                return self.send(201, b"[" * 200000)
            if fault == "drop":
                files[key] = body
                self.close_connection = True
                self.connection.shutdown(2)
                return None
            if fault == "429":
                return self.send(429, {"errors": [{"status": 429, "message": "slow down"}]}, extra={"Retry-After": "0"})
            if fault == "lie":
                files[key] = body + b"x"
                return self.send(201, {"repo": key.split("/")[0]})
        files[key] = body
        by_sha[sha256] = body
        return self.send(201, {"repo": key.split("/")[0], "checksums": {"sha256": sha256}})


    def build(self, ok, body):
        if not ok:
            return self.send(401, {"errors": [{"status": 401, "message": "Bad credentials"}]})
        if fault == "build-5xx":
            return self.send(500, {"errors": [{"status": 500, "message": "boom"}]})
        if fault == "build-403":
            return self.send(403, {"errors": [{"status": 403, "message": "no build deploy"}]})
        if fault == "build-302":
            return self.send(302, b"", "text/plain", {"Location": "https://elsewhere.invalid/build"})
        if fault == "build-503":
            return self.send(503, {"errors": [{"status": 503, "message": "unavailable"}]})
        if fault == "build-text":
            return self.send(200, b"<html>ok</html>", "text/html")
        if fault == "build-list":
            return self.send(200, [])
        if fault == "build-slow":
            time.sleep(SLOW)
            self.close_connection = True
            try:
                self.connection.shutdown(2)
            except OSError:
                pass
            return None
        if fault == "build-drop":
            self.close_connection = True
            self.connection.shutdown(2)
            return None
        log_out.write(f"BODY {body.decode('ascii', 'replace')}\n")
        try:
            doc = json.loads(body)
            good = all(isinstance(doc.get(k), str) and doc[k] for k in ("name", "number", "url", "started"))
            arts = doc["modules"][0]["artifacts"]
            for a in arts:
                data = files.get(a["originalDeploymentRepo"] + "/" + a["path"])
                good = good and data is not None and a["sha256"] == hashlib.sha256(data).hexdigest() \
                    and a["sha1"] == hashlib.new(SHA1, data).hexdigest()
            good = good and bool(arts)
        except (ValueError, KeyError, IndexError, TypeError):
            good = False
        if not good:
            return self.send(400, {"errors": [{"status": 400, "message": "bad build-info"}]})
        self.send_response({"build-200": 200, "build-201": 201}.get(fault, 204))
        self.send_header("Content-Length", "0")
        self.end_headers()
        return None


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
port_out.write(str(server.server_address[1]))
port_out.close()
server.serve_forever()
