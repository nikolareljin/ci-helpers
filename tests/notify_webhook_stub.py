#!/usr/bin/env python3
"""A stand-in webhook on 127.0.0.1, for tests/notify_webhook_verdicts.sh.

    python3 tests/notify_webhook_stub.py PORT_FILE LOG_FILE CONF_FILE

Listens on a free port and writes it to PORT_FILE. One JSON line per
request goes to LOG_FILE: the method, the path, the headers and the body.

CONF_FILE is JSON, read again for each request: a list of answers, the
n-th request getting the n-th (the last one repeats once the list is used
up). Each answer is {"status": N, "headers": {...}, "body": "..."}; a body
of "@path" is the request path, as a server that echoes the URL would send.
A new CONF_FILE (another "nonce") starts the count again.
"""
import http.server
import json
import os
import pathlib
import socketserver
import sys

# The three files sit in the test's own temporary directory.
port_file, log_file, conf_file = (pathlib.Path(a).resolve() for a in sys.argv[1:4])
state = {"nonce": None, "count": 0}


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length).decode("utf-8", "replace")
        with log_file.open("a", encoding="utf-8") as log:
            log.write(json.dumps({"method": "POST", "path": self.path, "headers": dict(self.headers),
                                  "body": body}) + "\n")
        conf = json.loads(conf_file.read_text(encoding="utf-8"))
        if conf.get("nonce") != state["nonce"]:
            state["nonce"], state["count"] = conf.get("nonce"), 0
        answers = conf["answers"]
        answer = answers[min(state["count"], len(answers) - 1)]
        state["count"] += 1
        text = answer.get("body", "ok")
        if text == "@path":
            text = f"no such hook: {self.path}"
        data = text.encode("utf-8")
        self.send_response(answer.get("status", 200))
        for key, value in answer.get("headers", {}).items():
            self.send_header(key, value)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    do_GET = do_POST


class Server(socketserver.TCPServer):
    allow_reuse_address = True


with Server(("127.0.0.1", 0), Handler) as server:
    staged = port_file.with_name(port_file.name + ".tmp")
    staged.write_text(str(server.server_address[1]), encoding="utf-8")
    os.replace(staged, port_file)
    server.serve_forever()
