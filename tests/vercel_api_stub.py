#!/usr/bin/env python3
"""A stand-in for the Vercel API on 127.0.0.1, for tests/vercel_deploy_real_cli.sh.

    python3 tests/vercel_api_stub.py PORT_FILE LOG_FILE

Listens on a free port, writes it to PORT_FILE, and appends one JSON line
per request to LOG_FILE: the method, the path, the Authorization header and
the body. It answers what `vercel deploy --prebuilt` asks for (the user,
the team, the project, the new deployment and its state) with fixed data,
so the real CLI runs to the end without Vercel. Runs until it is killed.
"""
import http.server
import json
import sys

URL = "ci-helpers-fixture-abc123.vercel.app"
DEPLOYMENT = {
    "id": "dpl_fixture", "url": URL, "name": "ci-helpers-fixture", "readyState": "READY", "status": "READY",
    "alias": [], "aliasAssigned": True, "inspectorUrl": "https://vercel.com/fixture/ci-helpers-fixture/1",
    "target": "production", "ownerId": "team_fixture", "createdAt": 1, "meta": {}, "public": False,
    "regions": [], "version": 2, "type": "LAMBDAS", "creator": {"uid": "user_fixture"},
}


class Handler(http.server.BaseHTTPRequestHandler):
    log_path = ""

    def log_message(self, *args):
        pass

    def answer(self):
        length = int(self.headers.get("content-length") or 0)
        body = self.rfile.read(length) if length else b""
        with open(self.log_path, "a", encoding="utf-8") as log:
            log.write(json.dumps({"method": self.command, "path": self.path,
                                  "authorization": self.headers.get("authorization"),
                                  "body": body.decode("utf-8", "replace")}) + "\n")
        path = self.path.split("?")[0]
        out = {}
        if path.startswith("/v2/user"):
            out = {"user": {"id": "user_fixture", "username": "fixture", "email": "fixture@example.com",
                            "version": "northstar", "defaultTeamId": "team_fixture"}}
        elif path.startswith("/teams/") or path.startswith("/v2/teams/"):
            out = {"id": "team_fixture", "slug": "fixture", "name": "fixture"}
        elif "/projects/" in path:
            out = {"id": "prj_fixture", "name": "ci-helpers-fixture", "accountId": "team_fixture",
                   "rootDirectory": None, "framework": None, "latestDeployments": [{"id": "dpl_earlier"}]}
        elif "/deployments" in path:
            out = DEPLOYMENT
        data = json.dumps(out).encode()
        self.send_response(200)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = answer


def main(argv):
    if len(argv) != 3:
        print("usage: vercel_api_stub.py PORT_FILE LOG_FILE", file=sys.stderr)
        return 2
    Handler.log_path = argv[2]
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    with open(argv[1], "w", encoding="utf-8") as handle:
        handle.write(str(server.server_address[1]))
    server.serve_forever()
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
