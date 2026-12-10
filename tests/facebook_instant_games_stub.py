#!/usr/bin/env python3
"""A stand-in Graph API, rupload and Instant Games assets API on 127.0.0.1
for tests/facebook_instant_games_verdicts.sh.

    env STUB_SECRET=<secret> python3 -I tests/facebook_instant_games_stub.py <port-file> <log-file>

Serves the calls scripts/facebook_instant_games.py makes, with the shapes
https://developers.facebook.com/documentation/games/launch/upload-bundle
gives:

  POST /<vNN.N>/<app>/uploads?file_name&file_length&file_type   {"id": "upload:<s>"}
  POST /<namespace>/upload:<s>                                  the zip; {"bundle_instance_id": "<id>"}
  GET  /instant-games/assets/<app>/bundles?limit[&after]        {"data": [...], "paging": ...}
  POST /instant-games/assets/<app>/push-to-production           {"success": true}

The upload token is `EAA<secret>` or `GG<secret>` in `Authorization: OAuth`;
the namespace must match its prefix. An access_token in a query string is
refused. The assets API needs `Bearer <app>|app-<secret>` and
`X-API-Version: 1.0.0`. Anything else is 401.

Modes, by app id:
  1002 the upload answers 500 after taking it   1003 the upload answers 429 once
  1004 the bundle is listed on the third ask    1005 the push answers 500
  1006 the push answers success false           1007 the bundle is never listed
  1008 the upload answers 302                   1009 the upload names no bundle id
  1010 the bundle is on the second page of the list
  1011 the session call waits 2 s                  1012 the list is JSON nested 100000 deep
  1013 a 401 that echoes the credential            1014 the list names the same cursor forever
  1015 the list answers 429 once, then lists it    1016 the list answers {"data": "x"}
  1017 the list answers 500 with JSON nested 100000 deep
  1018 a 401 that echoes the credential URL-encoded (quote and quote_plus)
Each request is one line in the log: method, path, and whether its
credential was right. The port is written to the port file.
"""
import json
import os
import time
import re
import sys
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

port_out = open(sys.argv[1], "w")
log_out = open(sys.argv[2], "a", buffering=1)
secret = os.environ.get("STUB_SECRET", "")
sessions, bundles, asks, once = {}, {}, {}, set()
counter = [900000000000000]


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def reply(self, code, body=None, headers=None):
        data = json.dumps(body).encode() if body is not None else b""
        self.send_response(code)
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def body(self):
        return self.rfile.read(int(self.headers.get("Content-Length") or 0))

    def note(self, ok):
        path, _, query = self.path.partition("?")
        leak = " LEAK" if secret and secret in urllib.parse.unquote(query) else ""
        log_out.write(f"{self.command} {path} {'ok' if ok else 'bad'}{leak}\n")

    def do_POST(self):
        path, _, query = self.path.partition("?")
        q = urllib.parse.parse_qs(query)
        auth = self.headers.get("Authorization", "")
        m = re.fullmatch(r"/v[0-9]+\.[0-9]/([0-9]+)/uploads", path)
        if m:
            ok = auth in (f"OAuth EAA{secret}", f"OAuth GG{secret}") and "access_token" not in q
            self.note(ok)
            body = self.body()
            if m.group(1) == "1011":
                time.sleep(2)
            if m.group(1) == "1018":
                t = auth[6:]
                return self.reply(401, {"error": {"message": f"bad {urllib.parse.quote(t, safe='')} {urllib.parse.quote_plus(t)}"}})
            if m.group(1) == "1013":
                return self.reply(401, {"error": {"message": f"bad token {auth[6:]}"}})
            if not ok:
                return self.reply(401, {"error": {"message": "Invalid OAuth access token"}})
            if q.get("file_type") != ["application/zip"] or q.get("file_name") != ["bundle.zip"]:
                return self.reply(400, {"error": {"message": "bad session parameters"}})
            s = f"upload:MTpzZXNz{len(sessions)}?sig=ARb{len(sessions)}"
            sessions[s] = (m.group(1), int(q["file_length"][0]))
            del body
            return self.reply(200, {"id": s})
        m = re.fullmatch(r"/(fb_game_bundle|gg_graph_api)/(upload:.+)", self.path)
        if m:
            ns, s = m.groups()
            want = "fb_game_bundle" if auth.startswith("OAuth EAA") else "gg_graph_api"
            ok = auth in (f"OAuth EAA{secret}", f"OAuth GG{secret}") and ns == want and s in sessions
            self.note(ok)
            body = self.body()
            if not ok:
                return self.reply(401, {"error": {"message": "authorization failed"}})
            app, length = sessions[s]
            if len(body) != length or self.headers.get("type") != "BUNDLE" or self.headers.get("Offset") != "0":
                return self.reply(400, {"error": {"message": "bad upload"}})
            counter[0] += 1
            bid = str(counter[0])
            bundles.setdefault(app, []).append(bid)
            if app == "1003" and app not in once:
                once.add(app)
                bundles[app].pop()
                return self.reply(429, {"error": {"message": "slow down"}}, {"Retry-After": "0"})
            if app == "1002":
                return self.reply(500, {"error": {"message": "internal"}})
            if app == "1008":
                return self.reply(302, None, {"Location": "https://example.invalid/"})
            if app == "1009":
                return self.reply(200, {"success": True})
            return self.reply(200, {"bundle_instance_id": bid, "playable_link": "https://fb.gg/play/x"})
        m = re.fullmatch(r"/instant-games/assets/([0-9]+)/push-to-production", path)
        if m:
            app = m.group(1)
            ok = self.assets_ok(app)
            self.note(ok)
            try:
                bid = json.loads(self.body()).get("bundle_instance_id")
            except ValueError:
                bid = None
            if not ok:
                return self.reply(401, {"error": {"message": "bad app credentials"}})
            if bid not in bundles.get(app, []):
                return self.reply(400, {"error": {"message": "invalid bundle id"}})
            if app == "1005":
                return self.reply(500, {"error": {"message": "internal"}})
            if app == "1006":
                return self.reply(200, {"success": False, "message": "publishing checks failed"})
            return self.reply(200, {"success": True})
        self.note(False)
        self.reply(404, {"error": {"message": "no such call"}})

    def assets_ok(self, app):
        return (self.headers.get("Authorization") == f"Bearer {app}|app-{secret}"
                and self.headers.get("X-API-Version") == "1.0.0")

    def do_GET(self):
        path, _, query = self.path.partition("?")
        q = urllib.parse.parse_qs(query)
        m = re.fullmatch(r"/instant-games/assets/([0-9]+)/bundles", path)
        if not m:
            self.note(False)
            return self.reply(404, {"error": {"message": "no such call"}})
        app = m.group(1)
        ok = self.assets_ok(app)
        self.note(ok)
        if app == "1018":
            a = self.headers.get("Authorization", "")[7:]
            return self.reply(401, {"error": {"message": f"bad {urllib.parse.quote(a, safe='')} {urllib.parse.quote_plus(a)}"}})
        if app == "1013":
            return self.reply(401, {"error": {"message": f"bad {self.headers.get('Authorization')}"}})
        if not ok:
            return self.reply(401, {"error": {"message": "bad app credentials"}})
        if app in ("1012", "1017"):
            data = b"[" * 100000 + b"]" * 100000
            self.send_response(200 if app == "1012" else 500); self.send_header("Content-Length", str(len(data))); self.end_headers()
            return self.wfile.write(data)
        if app == "1014":
            return self.reply(200, {"data": [], "paging": {"cursors": {"after": "same"}, "next": "https://x/next"}})
        if app == "1016":
            return self.reply(200, {"data": "x"})
        if app == "1015" and app not in once:
            once.add(app)
            return self.reply(429, {"error": {"message": "slow down"}}, {"Retry-After": "0"})
        asks[app] = asks.get(app, 0) + 1
        rows = [{"bundle_instance_id": b, "version_number": i + 1} for i, b in enumerate(bundles.get(app, []))]
        if app == "1007" or (app == "1004" and asks[app] < 3):
            rows = []
        if app == "1010":
            if q.get("after") != ["cur2"]:
                return self.reply(200, {"data": [{"bundle_instance_id": "1", "version_number": 1}],
                                        "paging": {"cursors": {"after": "cur2"}, "next": "https://x/next"}})
        return self.reply(200, {"data": rows})


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
port_out.write(str(server.server_address[1]))
port_out.close()
server.serve_forever()
