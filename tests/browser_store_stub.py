#!/usr/bin/env python3
"""A stand-in Google OAuth, Chrome Web Store, AMO and Edge Add-ons on
127.0.0.1 for tests/browser_extension_publish_verdicts.sh.

    env STUB_SECRET=<secret> python3 -I tests/browser_store_stub.py <port-file> <log-file> \\
        [chrome:<item>@<version> | firefox:<guid>@<version> | edge:<product>@<version> ...]

Serves the calls scripts/browser_extension_publish.py makes, with the
shapes the real services answer with (the docs cited there):

  POST /token                                           client_id, client_secret,
       refresh_token must all be the secret; returns an access token
  GET  /v2/publishers/<p>/items/<i>:fetchStatus         Bearer <access token>
  POST /upload/v2/publishers/<p>/items/<i>:upload       uploadState
  POST /v2/publishers/<p>/items/<i>:publish             state PENDING_REVIEW
  GET  /api/v5/addons/addon/<guid>/versions/<v>/        200 or 404, JWT optional
  POST /api/v5/addons/upload/                           multipart; JWT
  GET  /api/v5/addons/upload/<uuid>/                    processed, valid, version
  PUT  /api/v5/addons/addon/<guid>/                     {"version": {"upload": uuid}}
  POST /v1/products/<id>/submissions/draft/package      202, Location
  GET  /v1/products/<id>/submissions/draft/package/operations/<op>
  POST /v1/products/<id>/submissions                    202, Location
  GET  /v1/products/<id>/submissions/operations/<op>

A JWT must be HS256 over the secret with iss `key-<secret>`; Edge needs
`ApiKey <secret>` and `X-ClientID: client-<secret>`. Anything else is 401.

Modes, by the Chrome item id's first letter, the gecko id's local part or
the Edge product id's first character:
  chrome  b: upload answers 500 after taking it; c: upload IN_PROGRESS,
          then SUCCEEDED on the next fetchStatus; d: upload 429 once;
          e: publish answers state REJECTED
  firefox hidden@: versions are shown with a JWT only (unlisted);
          lost@: the PUT answers 500; pending@: never signed;
          invalid@: the validator refuses; moved@: the upload answers 302;
          garbled@: file.status is not readable
  edge    b: the publish operation fails NoModulesUpdated; c: the publish
          operation answers a status that is not one of Edge's
Each request is one line in the log: method, path, and whether its
credential was right. The port is written to the port file.
"""
import base64
import hashlib
import hmac
import io
import json
import os
import re
import sys
import urllib.parse
import uuid as uuidlib
import zipfile
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

port_out = open(sys.argv[1], "w")
log_out = open(sys.argv[2], "a", buffering=1)
secret = os.environ.get("STUB_SECRET", "")
access = "at-" + hashlib.sha256(secret.encode()).hexdigest()[:20]
have = {"chrome": {}, "firefox": {}, "edge": {}}
for arg in sys.argv[3:]:
    store, rest = arg.split(":", 1)
    key, ver = rest.rsplit("@", 1)
    have[store].setdefault(key, set()).add(ver)
uploads, ops, seen, async_state, signing = {}, {}, set(), {}, {}


def zip_manifest(body: bytes) -> dict:
    with zipfile.ZipFile(io.BytesIO(body)) as z:
        return json.loads(z.read("manifest.json"))


def zip_version(body: bytes) -> str:
    return zip_manifest(body)["version"]


def jwt_ok(header: str) -> bool:
    if not header.startswith("JWT "):
        return False
    try:
        head, claims, sig = header[4:].split(".")
        want = hmac.new(secret.encode(), f"{head}.{claims}".encode(), hashlib.sha256).digest()
        got = base64.urlsafe_b64decode(sig + "=" * (-len(sig) % 4))
        c = json.loads(base64.urlsafe_b64decode(claims + "=" * (-len(claims) % 4)))
        h = json.loads(base64.urlsafe_b64decode(head + "=" * (-len(head) % 4)))
    except Exception:  # noqa: BLE001
        return False
    return (hmac.compare_digest(want, got) and h.get("alg") == "HS256" and c.get("iss") == f"key-{secret}"
            and c["exp"] - c["iat"] <= 300 and len(c.get("jti", "")) >= 16)


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def _send(self, code, body=None, headers=None):
        data = body if isinstance(body, bytes) else (b"" if body is None else json.dumps(body).encode())
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(data)

    def _body(self):
        return self.rfile.read(int(self.headers.get("Content-Length") or 0))

    def _log(self, ok):
        log_out.write(f"{self.command} {self.path} auth={'ok' if ok else 'bad'}\n")

    # ---------------------------------------------------------- dispatch
    def do_GET(self):
        self.route(b"")

    def do_POST(self):
        self.route(self._body())

    def do_PUT(self):
        self.route(self._body())

    def route(self, body):
        p = self.path
        if p == "/token":
            return self.token(body)
        m = re.fullmatch(r"(/upload)?/v2/publishers/([^/]+)/items/([a-p]{32}):(fetchStatus|upload|publish)", p)
        if m:
            return self.chrome(m.group(3), m.group(4), body)
        if p.startswith("/api/v5/"):
            return self.amo(p, body)
        m = re.fullmatch(r"/v1/products/([0-9a-f-]{36})/submissions(/draft/package)?(/operations/([\w-]+))?", p)
        if m:
            return self.edge(m.group(1), bool(m.group(2)), m.group(4), body)
        self._log(False)
        self._send(404, {"message": "no such route"})

    # ------------------------------------------------------------ google
    def token(self, body):
        f = urllib.parse.parse_qs(body.decode())
        ok = bool(secret) and all(f.get(k) == [secret] for k in ("client_id", "client_secret", "refresh_token")) \
            and f.get("grant_type") == ["refresh_token"]
        self._log(ok)
        if not ok:
            return self._send(400, {"error": "invalid_grant", "error_description": "Bad Request"})
        self._send(200, {"access_token": access, "expires_in": 3599, "token_type": "Bearer"})

    def chrome(self, item, verb, body):
        ok = self.headers.get("Authorization") == f"Bearer {access}"
        self._log(ok)
        if not ok:
            return self._send(401, {"error": {"code": 401, "message": "Request had invalid authentication credentials."}})
        mode = item[0]
        if verb == "fetchStatus":
            chans = [{"deployPercentage": 100, "crxVersion": v} for v in sorted(have["chrome"].get(item, set()))]
            state = async_state.pop(item, "SUCCEEDED")
            return self._send(200, {"name": f"publishers/p/items/{item}", "itemId": item,
                                    "publishedItemRevisionStatus": {"state": "PUBLISHED", "distributionChannels": chans},
                                    "lastAsyncUploadState": state})
        if verb == "upload":
            ver = zip_version(body)
            if mode == "d" and item not in seen:
                seen.add(item)
                return self._send(429, {"error": {"message": "slow down"}}, {"Retry-After": "0"})
            if mode == "b":
                return self._send(500, {"error": {"message": "stand-in failure after the write"}})
            if mode == "c":
                async_state[item] = "IN_PROGRESS"
                return self._send(200, {"itemId": item, "crxVersion": ver, "uploadState": "IN_PROGRESS"})
            return self._send(200, {"itemId": item, "crxVersion": ver, "uploadState": "SUCCEEDED"})
        state = "REJECTED" if mode == "e" else "PENDING_REVIEW"
        return self._send(200, {"name": f"publishers/p/items/{item}", "itemId": item, "state": state})

    # --------------------------------------------------------------- amo
    def amo(self, p, body):
        ok = jwt_ok(self.headers.get("Authorization", ""))
        m = re.fullmatch(r"/api/v5/addons/addon/([^/]+)/versions/v?([0-9.]+)/", p)
        if m and self.command == "GET":
            self._log(ok)
            guid, ver = urllib.parse.unquote(m.group(1)), m.group(2)
            if guid.startswith("broken@"):
                return self._send(500, {"detail": "stand-in failure"})
            if guid.startswith("hidden@") and not ok:
                return self._send(404, {"detail": "Not found."})
            if ver in have["firefox"].get(guid, set()):
                status = signing.get((guid, ver), "public")
                if guid.startswith("garbled@"):
                    status = {"not": "a status"}
                return self._send(200, {"version": ver, "file": {"status": status}})
            return self._send(404, {"detail": "Not found."})
        self._log(ok)
        if not ok:
            return self._send(401, {"detail": "Incorrect authentication credentials."})
        if p == "/api/v5/addons/upload/" and self.command == "POST":
            boundary = re.search(r"boundary=(\S+)", self.headers.get("Content-Type", "")).group(1).encode()
            parts = body.split(b"--" + boundary)
            fields = {}
            for part in parts:
                head, _, data = part.partition(b"\r\n\r\n")
                n = re.search(rb'name="([^"]+)"', head)
                if n:
                    fields[n.group(1).decode()] = data[:-2]
            if fields.get("channel") not in (b"listed", b"unlisted"):
                return self._send(400, {"channel": ["bad channel"]})
            u = uuidlib.uuid4().hex
            man = zip_manifest(fields["upload"])
            guid = man.get("browser_specific_settings", {}).get("gecko", {}).get("id", "")
            uploads[u] = man["version"]
            if guid.startswith("invalid@"):
                uploads[u + "-invalid"] = True
            if guid.startswith("moved@"):
                return self._send(302, b"", {"Location": "https://example.invalid/"})
            return self._send(201, {"uuid": u, "processed": False, "valid": False, "version": uploads[u]})
        m = re.fullmatch(r"/api/v5/addons/upload/([0-9a-f]{32})/", p)
        if m:
            bad = (m.group(1) + "-invalid") in uploads
            return self._send(200, {"uuid": m.group(1), "processed": True, "valid": not bad,
                                    "version": uploads[m.group(1)], "validation": {"errors": int(bad)}})
        m = re.fullmatch(r"/api/v5/addons/addon/([^/]+)/", p)
        if m and self.command == "PUT":
            guid = urllib.parse.unquote(m.group(1))
            u = json.loads(body)["version"]["upload"]
            ver = uploads[u]
            have["firefox"].setdefault(guid, set()).add(ver)
            signing[(guid, ver)] = "unreviewed" if guid.startswith("pending@") else "public"
            if guid.startswith("lost@"):
                return self._send(500, {"detail": "stand-in failure after the write"})
            return self._send(201, {"guid": guid, "version": {"version": ver}})
        self._send(404, {"detail": "Not found."})

    # -------------------------------------------------------------- edge
    def edge(self, product, draft, op, body):
        ok = (self.headers.get("Authorization") == f"ApiKey {secret}"
              and self.headers.get("X-ClientID") == f"client-{secret}")
        self._log(ok)
        if not ok:
            return self._send(401, {"message": "Unauthorized"})
        if op:
            return self._send(200, ops[op])
        new = uuidlib.uuid4().hex
        if draft:
            ver = zip_version(body)
            uploads[product] = ver
            ops[new] = {"id": new, "status": "Succeeded", "message": "Successfully updated package", "errorCode": ""}
        elif product.startswith("c"):
            ops[new] = {"id": new, "status": ["garbled"]}
        elif product.startswith("b"):
            ops[new] = {"id": new, "status": "Failed", "errorCode": "NoModulesUpdated",
                        "message": "Can't publish extension since there are no updates"}
        else:
            ops[new] = {"id": new, "status": "Succeeded", "message": "Successfully created submission", "errorCode": ""}
        self._send(202, b"", {"Location": new})


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
port_out.write(str(server.server_address[1]))
port_out.close()
server.serve_forever()
