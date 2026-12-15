#!/usr/bin/env python3
"""A stand-in chat-completions endpoint on 127.0.0.1, for
tests/docs_refresh_real_docforge.sh.

    python3 tests/docforge_llm_stub.py PORT_FILE LOG_FILE

Listens on a free port and writes it to PORT_FILE. One JSON line per
request goes to LOG_FILE: the path, the Authorization header, the model
and the size of each message. The answer is a chat completion whose text
is a fixed Markdown page, so two runs generate the same files.
"""
import http.server
import json
import os
import pathlib
import socketserver
import sys

# Both files sit in the test's own temporary directory.
port_file, log_file = (pathlib.Path(a).resolve() for a in sys.argv[1:3])


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        length = int(self.headers.get("Content-Length") or 0)
        request = json.loads(self.rfile.read(length).decode("utf-8", "replace") or "{}")
        messages = request.get("messages") or []
        with log_file.open("a", encoding="utf-8") as log:
            log.write(json.dumps({
                "path": self.path,
                "authorization": self.headers.get("Authorization", ""),
                "model": request.get("model", ""),
                "sizes": [len(m.get("content", "")) for m in messages],
            }) + "\n")
        text = "# Generated page\n\nWritten by the stand-in model for " + str(request.get("model", "")) + ".\n"
        data = json.dumps({
            "model": request.get("model", ""),
            "choices": [{"message": {"role": "assistant", "content": text}}],
            "usage": {"prompt_tokens": 1, "completion_tokens": 1},
        }).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


class Server(socketserver.TCPServer):
    allow_reuse_address = True


with Server(("127.0.0.1", 0), Handler) as server:
    staged = port_file.with_name(port_file.name + ".tmp")
    staged.write_text(str(server.server_address[1]), encoding="utf-8")
    os.replace(staged, port_file)
    server.serve_forever()
