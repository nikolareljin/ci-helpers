#!/usr/bin/env python3
"""A stand-in for the Netlify API on 127.0.0.1, for tests/netlify_deploy_verdicts.sh.

    python3 tests/netlify_api_stub.py PORT_FILE LOG_FILE CONF_FILE

Listens on a free port, writes it to PORT_FILE, and appends one JSON line
per request to LOG_FILE: the method, the path, the headers, and the body
(JSON as text, anything else as its length and sha1). It answers the calls
of a deploy by file digest:

    POST /api/v1/sites/{site}/deploys       the new deploy, state preparing
    GET  /api/v1/sites/{site}/deploys/{id}  its state and, once prepared,
    GET  /api/v1/deploys/{id}               the digests it needs
    PUT  /api/v1/deploys/{id}/files/{path}  one file
    POST /api/v1/deploys/{id}/cancel        the deploy, cancelled

A deploy is prepared after `preparing_polls` reads, needs every digest not
in `known`, and is ready after `processing_polls` reads once each needed
digest was sent with the right content. CONF_FILE is JSON, read again for
each request:

    known             digests the site already holds
    preparing_polls   reads that still answer preparing (default 0)
    processing_polls  reads that answer processing after the uploads (default 0)
    final_state       the state after that (default ready)
    fail              {"create"|"poll"|"upload": [status, times]}: answer
                      that status for the first `times` such requests
                      since CONF_FILE last changed
    drop              {"create"|"upload"|"cancel": times}: take the first
                      `times` such requests as usual, then close the
                      connection with no answer
    redirect          {"create"|"poll"|"upload": url}: answer 307 there
    deep              ["create"|"poll"|...]: answer 200 with JSON nested
                      100000 deep
    retry_after       the Retry-After header of a 429 (default 0)
    token             the token to accept; any other is answered 401
    ssl_url           the site URL to report (default the fixture's)
    extra_required    digests to ask for beside the ones the deploy lists

Runs until it is killed.
"""
import hashlib
import http.server
import json
import re
import sys
import threading
import urllib.parse

SITE_URL = "https://ci-helpers-fixture.netlify.app"
# The digest the Netlify API names a file by.
FILE_DIGEST = "sha1"
LOCK = threading.Lock()


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    log_path = ""
    conf_path = ""
    deploys = {}
    failed = {}
    counter = [0]
    last_conf = [None]
    dropping = False

    def log_message(self, *args):
        pass

    def conf(self):
        try:
            with open(self.conf_path, encoding="utf-8") as handle:
                text = handle.read()
        except OSError:
            text = "{}"
        if text != self.last_conf[0]:
            self.last_conf[0] = text
            self.failed.clear()
        try:
            return json.loads(text)
        except ValueError:
            return {}

    def send(self, status, out, headers=()):
        if self.dropping:  # the request was taken; the connection ends with no answer
            self.close_connection = True
            return
        data = json.dumps(out).encode()
        self.send_response(status)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(data)))
        for key, value in headers:
            self.send_header(key, value)
        self.end_headers()
        self.wfile.write(data)

    def raw(self, status, data):
        self.send_response(status)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def view(self, deploy, conf):
        """The deploy as the API reports it now."""
        out = {"id": deploy["id"], "site_id": deploy["site"], "state": deploy["state"], "name": "ci-helpers-fixture",
               "url": SITE_URL.replace("https:", "http:"), "ssl_url": conf.get("ssl_url", SITE_URL),
               "deploy_url": f"http://{deploy['id']}--ci-helpers-fixture.netlify.app",
               "deploy_ssl_url": f"https://{deploy['id']}--ci-helpers-fixture.netlify.app",
               "draft": deploy["draft"], "error_message": None}
        if deploy["state"] != "preparing":
            out["required"] = deploy["required"] + list(conf.get("extra_required") or [])
            out["required_functions"] = []
        if deploy["state"] == "error":
            out["error_message"] = "the stand-in was told to fail this deploy"
        return out

    def advance(self, deploy, conf):
        """One read of the deploy moves it on."""
        if deploy["state"] == "preparing":
            if deploy["polls"] >= int(conf.get("preparing_polls", 0)):
                deploy["state"] = "prepared" if deploy["required"] else "processing"
                deploy["polls"] = 0
            else:
                deploy["polls"] += 1
        if deploy["state"] in ("prepared", "uploading") and not (set(deploy["required"]) - deploy["sent"]):
            deploy["state"] = "processing"
            deploy["polls"] = 0
        if deploy["state"] == "processing":
            if deploy["polls"] >= int(conf.get("processing_polls", 0)):
                deploy["state"] = conf.get("final_state", "ready")
            else:
                deploy["polls"] += 1

    def answer(self):
        length = int(self.headers.get("content-length") or 0)
        body = self.rfile.read(length) if length else b""
        with LOCK:
            conf = self.conf()
        ctype = self.headers.get("content-type") or ""
        entry = {"method": self.command, "path": self.path, "host": self.headers.get("host"),
                 "authorization": self.headers.get("authorization"), "content_type": ctype,
                 "user_agent": self.headers.get("user-agent"), "length": len(body),
                 "sha1": hashlib.new(FILE_DIGEST, body).hexdigest(),
                 "headers": sorted(k.lower() for k in self.headers.keys())}
        if "json" in ctype:
            entry["body"] = body.decode("utf-8", "replace")
        path = urllib.parse.urlsplit(self.path).path
        kind = "other"
        if self.command == "POST" and re.fullmatch(r"/api/v1/sites/[^/]+/deploys", path):
            kind = "create"
        elif self.command == "GET" and re.fullmatch(r"/api/v1/(sites/[^/]+/)?deploys/[^/]+", path):
            kind = "poll"
        elif self.command == "PUT" and re.fullmatch(r"/api/v1/deploys/[^/]+/files/.+", path):
            kind = "upload"
        elif self.command == "PUT" and re.fullmatch(r"/api/v1/sites/[^/]+/deploys/[^/]+", path):
            kind = "update"
        elif self.command == "GET" and re.fullmatch(r"/api/v1/sites/[^/]+", path):
            kind = "site"
        elif self.command == "POST" and re.fullmatch(r"/api/v1/deploys/[^/]+/cancel", path):
            kind = "cancel"
        entry["kind"] = kind
        self.dropping = False
        with LOCK:
            with open(self.log_path, "a", encoding="utf-8") as log:
                log.write(json.dumps(entry) + "\n")
            want = conf.get("token")
            if want and self.headers.get("authorization") != f"Bearer {want}":
                return self.send(401, {"code": 401, "message": "Access Denied"})
            if kind in (conf.get("redirect") or {}):
                return self.send(307, {}, [("location", conf["redirect"][kind])])
            if kind in (conf.get("deep") or []):
                return self.raw(200, b"[" * 100000 + b"]" * 100000)
            status, times = (conf.get("fail") or {}).get(kind, [0, 0])
            if status and self.failed.get(kind, 0) < times:
                self.failed[kind] = self.failed.get(kind, 0) + 1
                return self.send(status, {"code": status, "message": f"the stand-in answers {status}"},
                                 [("retry-after", conf.get("retry_after", "0"))] if status == 429 else ())
            if self.failed.get(f"drop {kind}", 0) < int((conf.get("drop") or {}).get(kind, 0)):
                self.failed[f"drop {kind}"] = self.failed.get(f"drop {kind}", 0) + 1
                self.dropping = True
            parts = path.split("/")
            if kind == "site":
                return self.send(200, {"id": parts[4], "site_id": parts[4], "name": "ci-helpers-fixture",
                                       "ssl_url": SITE_URL, "url": SITE_URL, "account_slug": "fixture",
                                       "published_deploy": None, "build_settings": {}})
            if kind in ("create", "update"):
                try:
                    asked = json.loads(body or b"{}")
                except ValueError:
                    return self.send(422, {"code": 422, "message": "the body is not JSON"})
                if kind == "create":
                    self.counter[0] += 1
                    deploy = {"id": f"dep{self.counter[0]:021d}", "site": parts[4], "state": "preparing", "polls": 0,
                              "files": {}, "required": [], "sent": set(), "draft": bool(asked.get("draft"))}
                    self.deploys[deploy["id"]] = deploy
                else:
                    deploy = self.deploys.get(parts[6])
                    if deploy is None:
                        return self.send(404, {"code": 404, "message": "Not Found"})
                    deploy["state"] = "preparing"
                    deploy["polls"] = 0
                # The digest map names a file with or without a leading slash.
                files = {"/" + k.lstrip("/"): v for k, v in (asked.get("files") or {}).items()}
                if files:
                    deploy["files"] = files
                    known = set(conf.get("known") or [])
                    deploy["required"] = sorted(set(files.values()) - known)
                if "draft" in asked:
                    deploy["draft"] = bool(asked["draft"])
                if not asked.get("async"):
                    deploy["state"] = "prepared" if deploy["required"] else "processing"
                return self.send(200, self.view(deploy, conf))
            if kind == "poll":
                deploy = self.deploys.get(parts[-1])
                if deploy is None:
                    return self.send(404, {"code": 404, "message": "Not Found"})
                self.advance(deploy, conf)
                return self.send(200, self.view(deploy, conf))
            if kind == "cancel":
                deploy = self.deploys.get(parts[4])
                if deploy is None:
                    return self.send(404, {"code": 404, "message": "Not Found"})
                deploy["state"] = "cancelled"
                return self.send(200, self.view(deploy, conf))
            if kind == "upload":
                deploy = self.deploys.get(parts[4])
                name = "/" + urllib.parse.unquote("/".join(parts[6:]))
                if deploy is None or name not in deploy["files"]:
                    return self.send(404, {"code": 404, "message": "Not Found"})
                if entry["sha1"] != deploy["files"][name]:
                    return self.send(422, {"code": 422, "message": "the content is not the digest listed"})
                deploy["sent"].add(entry["sha1"])
                deploy["state"] = "uploading"
                return self.send(200, {"id": name, "path": name, "sha": entry["sha1"], "size": len(body)})
            return self.send(404, {"code": 404, "message": "Not Found"})

    do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = answer


def main(argv):
    if len(argv) != 4:
        print("usage: netlify_api_stub.py PORT_FILE LOG_FILE CONF_FILE", file=sys.stderr)
        return 2
    Handler.log_path, Handler.conf_path = argv[2], argv[3]
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    with open(argv[1], "w", encoding="utf-8") as handle:
        handle.write(str(server.server_address[1]))
    server.serve_forever()
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
