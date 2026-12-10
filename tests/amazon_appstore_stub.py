#!/usr/bin/env python3
"""A stand-in Amazon token service and App Submission API on 127.0.0.1 for
tests/amazon_appstore_verdicts.sh.

    env STUB_CLIENT_ID=<id> STUB_CLIENT_SECRET=<secret> \\
      python3 -I tests/amazon_appstore_stub.py <port-file> <log-file>

Serves the calls scripts/amazon_appstore.py makes, with the shapes of the
OpenAPI reference (https://amzndevresources.com/appsubapi/swagger-en/oas-en.yml):

  POST /auth/o2/token                               client_credentials with
       scope appstore::apps:readwrite; 401 invalid_client otherwise
  GET  /api/appstore/v1/applications/<app>/edits    the open edit, or 404
  POST .../edits                                    a new edit; 412 when one
       is open
  GET  .../edits/<e>                                the edit, with an ETag
  DELETE .../edits/<e>                              If-Match that ETag; 204
  GET  .../edits/<e>/apks                           one APK, versionCode 10
  GET  .../edits/<e>/apks/<a>                       the APK, with an ETag
  PUT  .../edits/<e>/apks/<a>/replace               If-Match that ETag, the
       APK as the body; answers the versionCode read from it
  POST .../edits/<e>/commit                         If-Match the edit's
       ETag; 200 SUBMITTED

Every API call needs `Authorization: Bearer <the token it issued>`, else
403. A wrong If-Match is 412. The app id picks a behaviour: `com.t.review`
answers 412 to a new edit, `com.t.open` has an edit open already,
`com.t.two` holds two APKs, `com.t.invalid` answers 403 to the commit,
`com.t.flaky` answers the replace 429 (Retry-After: 0) once, `com.t.slow`
the same with Retry-After: 3, and `com.t.lost`, `com.t.moved`, `com.t.huge`
and `com.t.deep` answer the replace 500, 302, 5 MiB or JSON nested 100000
deep after taking it; `com.t.lostcommit` answers the commit 500 after
taking it, `com.t.noid` answers a new edit with no id. Each request is one
line in the log: method, path, whether the credential was right and the
If-Match it sent. The port is written to the port file.
"""
import json
import os
import re
import secrets
import sys
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "scripts"))
from amazon_appstore import apk_info  # noqa: E402

port_out = open(sys.argv[1], "w")
log_out = open(sys.argv[2], "a", buffering=1)
client_id = os.environ.get("STUB_CLIENT_ID", "")
client_secret = os.environ.get("STUB_CLIENT_SECRET", "")
tokens: set = set()
edits: dict = {}  # app -> {"id", "etag", "apk_etag", "code"}
seen: set = set()
LIVE = 10
BASE = r"/api/appstore/v1/applications/([A-Za-z0-9._]+)/edits"


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def _send(self, code, body=None, headers=None):
        data = b"" if body is None else body if isinstance(body, bytes) else json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(data)

    def _body(self):
        return self.rfile.read(int(self.headers.get("Content-Length") or 0))

    def _auth(self):
        h = self.headers.get("Authorization", "")
        return h.startswith("Bearer ") and h[7:] in tokens

    def _log(self, auth):
        log_out.write(f"{self.command} {self.path} auth={'ok' if auth else 'bad'} "
                      f"if-match={self.headers.get('If-Match', '-')}\n")

    def _route(self, body):
        if self.command == "POST" and self.path == "/auth/o2/token":
            form = urllib.parse.parse_qs(body.decode())
            good = (form.get("grant_type") == ["client_credentials"] and form.get("client_id") == [client_id]
                    and form.get("client_secret") == [client_secret]
                    and form.get("scope") == ["appstore::apps:readwrite"] and client_id)
            log_out.write(f"POST /auth/o2/token auth={'ok' if good else 'bad'}\n")
            if not good:
                return self._send(401, {"error": "invalid_client",
                                        "error_description": "Client authentication failed"})
            tok = "Atc|" + secrets.token_hex(16)
            tokens.add(tok)
            return self._send(200, {"access_token": tok, "scope": "appstore::apps:readwrite",
                                    "token_type": "bearer", "expires_in": 3600})
        auth = self._auth()
        self._log(auth)
        if not auth:
            return self._send(403, {"message": "Request is not authorized."})
        m = re.fullmatch(BASE + r"(?:/([^/]+)(/apks(?:/([^/]+)(/replace)?)?|/commit)?)?", self.path)
        if not m:
            return self._send(404, {"message": "no such resource"})
        app, eid, sub, apk, replace = m.groups()
        mode = app.rsplit(".", 1)[-1]
        edit = edits.get(app)
        if mode == "open" and edit is None:
            edit = edits[app] = {"id": "someone-else", "etag": "e-0", "apk_etag": "a-0", "code": LIVE}
        if eid is None:
            if self.command == "GET":
                return self._send(200, {"id": edit["id"], "status": "IN_PROGRESS"}) if edit \
                    else self._send(404, {"message": "no open edit"})
            if self.command == "POST":
                if mode == "review" or edit:
                    return self._send(412, {"message": "Failed to satisfy required pre-conditions"})
                edit = edits[app] = {"id": "edit-" + secrets.token_hex(4), "etag": "\"e-" + secrets.token_hex(4) + "\"",
                                     "apk_etag": "\"a-" + secrets.token_hex(4) + "\"", "code": LIVE}
                if mode == "noid":
                    return self._send(200, {"status": "IN_PROGRESS"})
                return self._send(200, {"id": edit["id"], "status": "IN_PROGRESS"})
        if not edit or eid != edit["id"]:
            return self._send(404, {"message": "no such edit"})
        if sub is None:
            if self.command == "GET":
                return self._send(200, {"id": edit["id"], "status": "IN_PROGRESS"}, {"ETag": edit["etag"]})
            if self.command == "DELETE":
                if self.headers.get("If-Match") != edit["etag"]:
                    return self._send(412, {"message": "ETag mismatch"})
                del edits[app]
                return self._send(204)
        if sub == "/commit" and self.command == "POST":
            if self.headers.get("If-Match") != edit["etag"]:
                return self._send(412, {"message": "ETag mismatch"})
            if mode == "invalid":
                return self._send(403, {"errors": [{"errorMessage": "the listing has no small icon"}]})
            del edits[app]
            if mode == "lostcommit":
                return self._send(500, {"message": "stand-in failure after the write"})
            return self._send(200, {"id": eid, "status": "SUBMITTED"})
        if sub == "/apks" and self.command == "GET":
            apks = [{"id": "apk-1", "versionCode": edit["code"], "name": "app.apk"}]
            if mode == "two":
                apks.append({"id": "apk-2", "versionCode": edit["code"], "name": "tv.apk"})
            return self._send(200, apks)
        if apk == "apk-1" and not replace and self.command == "GET":
            return self._send(200, {"id": "apk-1", "versionCode": edit["code"]}, {"ETag": edit["apk_etag"]})
        if apk == "apk-1" and replace and self.command == "PUT":
            if self.headers.get("If-Match") != edit["apk_etag"]:
                return self._send(412, {"message": "ETag mismatch"})
            if self.headers.get("Content-Type") != "application/vnd.android.package-archive":
                return self._send(415, {"message": "not an APK"})
            if mode in ("flaky", "slow") and app not in seen:
                seen.add(app)
                return self._send(429, {"message": "slow down"}, {"Retry-After": "3" if mode == "slow" else "0"})
            if mode == "moved":
                return self._send(302, {}, {"Location": "https://example.invalid/"})
            _, code, _ = apk_info(body)
            edit["code"] = code
            edit["etag"] = "\"e-" + secrets.token_hex(4) + "\""
            if mode == "lost":
                return self._send(500, {"message": "stand-in failure after the write"})
            if mode == "deep":
                return self._send(200, b"[" * 100000 + b"]" * 100000)
            if mode == "huge":
                return self._send(200, b"{" + b" " * (5 << 20) + b"}")
            return self._send(200, {"id": "apk-1", "versionCode": code, "name": "app.apk"})
        return self._send(404, {"message": "no such resource"})

    def do_GET(self):
        self._route(b"")

    def do_POST(self):
        self._route(self._body())

    def do_PUT(self):
        self._route(self._body())

    def do_DELETE(self):
        self._route(b"")


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
port_out.write(str(server.server_address[1]))
port_out.close()
server.serve_forever()
