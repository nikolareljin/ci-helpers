#!/usr/bin/env python3
"""A stand-in for the Render API on 127.0.0.1, for tests/render_deploy_verdicts.sh.

    python3 tests/render_api_stub.py PORT_FILE LOG_FILE CONF_FILE

Listens on a free port and writes it to PORT_FILE. One JSON line per
request goes to LOG_FILE: the kind, the method, the path, the headers and
the body.

    service  GET   /v1/services/<id>                  the service
    start    POST  /v1/services/<id>/deploys          201 and a deploy, status created
    read     GET   /v1/services/<id>/deploys/<dep>    the deploy; each read moves it
                                                      one step along `statuses`

Every request must carry `Authorization: Bearer <key>`; another key is
answered 401.

CONF_FILE is JSON, read again for each request; the counters are reset when
it changes:

    key        the API key Render takes
    service    the service there is: {"id": ..., and any other field}
    statuses   the statuses the deploy goes through, one per read
               (default ["build_in_progress", "live"])
    fail       {kind: [status, times]}: answer that status for the first
               `times` requests of that kind
    drop       {kind: times}: take the first `times` requests of that kind,
               then close the connection with no answer
    redirect   {kind: url}: answer 307 there
    deep       [kind, ...]: answer 200 with JSON nested 100000 deep
    start_body the JSON object a start answers, in place of a deploy
    other_sha  true: the deploy names another commit and another image
    echo       true: the message of a `fail` answer holds the key the
               request carried
"""
import http.server
import json
import re
import socketserver
import sys
import threading

lock = threading.Lock()
state = {"conf_text": None, "counts": {}, "reads": 0, "deploys": {}, "conf": "", "log": ""}


def conf():
    with open(state["conf"], encoding="utf-8") as handle:
        text = handle.read()
    if text != state["conf_text"]:
        state.update(conf_text=text, counts={}, reads=0, deploys={})
    return json.loads(text)


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def answer(self, status, value=None, headers=()):
        body = b"" if value is None else json.dumps(value).encode()
        self.send_response(status)
        for k, v in headers:
            self.send_header(k, v)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def handle_any(self):
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length).decode() if length else ""
        with lock:
            c = conf()
            path = self.path
            sid = re.escape(c["service"]["id"])
            if self.command == "GET" and re.fullmatch(rf"/v1/services/{sid}", path):
                kind = "service"
            elif self.command == "POST" and re.fullmatch(rf"/v1/services/{sid}/deploys", path):
                kind = "start"
            elif self.command == "GET" and re.fullmatch(rf"/v1/services/{sid}/deploys/dep-[a-z0-9]+", path):
                kind = "read"
            else:
                kind = "unknown"
            with open(state["log"], "a", encoding="utf-8") as f:
                f.write(json.dumps({"kind": kind, "method": self.command, "path": path,
                                    "headers": dict(self.headers), "body": body}) + "\n")
            n = state["counts"][kind] = state["counts"].get(kind, 0) + 1
            auth = self.headers.get("Authorization", "")
            if kind in c.get("redirect", {}):
                return self.answer(307, {}, [("Location", c["redirect"][kind])])
            if kind in c.get("deep", []):
                data = b"[" * 100000 + b"]" * 100000
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)
                return None
            if n <= c.get("drop", {}).get(kind, 0):
                if kind == "start":
                    state["deploys"]["taken"] = body
                self.close_connection = True
                self.connection.shutdown(2)
                return None
            fail = c.get("fail", {}).get(kind)
            if fail and n <= fail[1]:
                msg = f"failed with {auth}" if c.get("echo") else "failed"
                return self.answer(fail[0], {"id": "x", "message": msg})
            if auth != f"Bearer {c['key']}":
                return self.answer(401, {"message": "Unauthorized"})
            if kind == "unknown":
                return self.answer(404, {"message": "not found"})
            if kind == "service":
                return self.answer(200, c["service"])
            if kind == "start":
                if c.get("queued"):
                    return self.answer(202)
                if "start_body" in c:
                    return self.answer(201, c["start_body"])
                req = json.loads(body)
                deploy = {"id": "dep-stub0000000000000001", "status": "created", "trigger": "api"}
                if "commitId" in req:
                    deploy["commit"] = {"id": "f" * 40 if c.get("other_sha") else req["commitId"], "message": "x"}
                if "imageUrl" in req:
                    sha = req["imageUrl"].split("@", 1)[1]
                    deploy["image"] = {"ref": req["imageUrl"], "sha": "sha256:" + "f" * 64 if c.get("other_sha") else sha}
                state["deploys"][deploy["id"]] = deploy
                return self.answer(201, deploy)
            dep = path.rsplit("/", 1)[1]
            deploy = state["deploys"].get(dep)
            if deploy is None:
                return self.answer(404, {"message": "deploy not found"})
            statuses = c.get("statuses", ["build_in_progress", "live"])
            deploy = dict(deploy, status=statuses[min(state["reads"], len(statuses) - 1)])
            state["reads"] += 1
            return self.answer(200, deploy)

    do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = handle_any


class Server(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True


def main(argv):
    state["log"], state["conf"] = argv[2], argv[3]
    server = Server(("127.0.0.1", 0), Handler)
    with open(argv[1], "w", encoding="utf-8") as handle:
        handle.write(str(server.server_address[1]))
    server.serve_forever()


if __name__ == "__main__":
    main(sys.argv)
