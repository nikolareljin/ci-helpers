#!/usr/bin/env python3
"""A stand-in for Railway's public GraphQL API, for tests/railway_deploy_verdicts.sh.

    python3 tests/railway_api_stub.py <port file> <log file> <conf file>

Listens on 127.0.0.1 and writes its port to <port file>. Each request is
one JSON line in <log file>: op, method, path, headers (lower-case names)
and body. <conf file> is read for each request:

    token, kind     the token and how it must come: project
                    (Project-Access-Token) or account (Authorization:
                    Bearer). Anything else is answered 401.
    instance        {serviceId, environmentId, projectId, image, repo}, or
                    null for no such service
    faults          {op: [action, ...]}: the next request of op takes the
                    next action. An action is a status (answered with no
                    body), "drop" (the connection is closed before the
                    request is applied), "late" (applied, then closed),
                    "error" (a GraphQL error), "false" (an update answers
                    false), "redirect" (a 307 to <redirect>), "deep" (200
                    and JSON nested 100000 deep, not applied) or "ok".
    statuses        what deployment(id) answers, one per read; the last
                    one repeats
    static_url      the staticUrl of the deployment
    nonce           a new value starts the faults over

op is read, update, deploy or status. GET /state answers the instance as
held and the number of deployments started.
"""
import json
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

DEPLOYMENT = "0f0f0f0f-1111-2222-3333-444444444444"
lock = threading.Lock()
held = {"nonce": None, "instance": None, "deploys": 0, "taken": {}, "reads": 0}


def conf():
    with open(sys.argv[3]) as f:
        return json.load(f)


def op_of(query):
    if "serviceInstanceUpdate" in query:
        return "update"
    if "serviceInstanceDeployV2" in query:
        return "deploy"
    if "deployment(" in query:
        return "status"
    if "serviceInstance(" in query:
        return "read"
    return "other"


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def answer(self, status, value=None, headers=()):
        data = b"" if value is None else json.dumps(value).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        for k, v in headers:
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        with lock:
            self.answer(200, {"instance": held["instance"], "deploys": held["deploys"]})

    def do_POST(self):
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length).decode("utf-8", "replace")
        try:
            req = json.loads(body)
            query, var = req.get("query", ""), req.get("variables") or {}
        except ValueError:
            query, var = "", {}
        op = op_of(query)
        cfg = conf()
        with open(sys.argv[2], "a") as log:
            log.write(json.dumps({"op": op, "method": "POST", "path": self.path, "body": body,
                                  "headers": {k.lower(): v for k, v in self.headers.items()}}) + "\n")
        with lock:
            if held["nonce"] != cfg.get("nonce"):
                held.update(nonce=cfg.get("nonce"), instance=cfg.get("instance"), deploys=0, taken={}, reads=0)
            n = held["taken"].get(op, 0)
            held["taken"][op] = n + 1
            faults = (cfg.get("faults") or {}).get(op) or []
            action = faults[n] if n < len(faults) else "ok"
        if self.path != "/graphql/v2":
            return self.answer(404)
        token, kind = cfg.get("token"), cfg.get("kind", "project")
        pat, auth = self.headers.get("Project-Access-Token"), self.headers.get("Authorization")
        if (kind == "project" and (pat != token or auth)) or (kind == "account" and (auth != f"Bearer {token}" or pat)):
            return self.answer(401, {"errors": [{"message": "Not Authorized"}]})
        if isinstance(action, int):
            return self.answer(action)
        if action == "redirect":
            return self.answer(307, None, [("Location", cfg.get("redirect", "http://127.0.0.1:1/"))])
        if action == "deep":
            data = b"[" * 100000 + b"]" * 100000
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
            return
        if action == "drop":
            self.close_connection = True
            self.connection.shutdown(2)
            return
        if action == "error":
            return self.answer(200, {"errors": [{"message": "Problem processing request"}], "data": None})
        with lock:
            inst = held["instance"]
            if op == "read":
                if not inst or var.get("s") != inst["serviceId"] or var.get("e") != inst["environmentId"]:
                    value = {"data": {"serviceInstance": None}}
                else:
                    value = {"data": {"serviceInstance": {
                        "serviceId": inst["serviceId"], "environmentId": inst["environmentId"],
                        "source": {"image": inst.get("image"), "repo": inst.get("repo")},
                        "numReplicas": inst.get("numReplicas"), "region": inst.get("region"),
                        "service": {"projectId": inst["projectId"]}}}}
            elif op == "update":
                if not inst or var.get("s") != inst["serviceId"]:
                    value = {"errors": [{"message": "Service not found"}], "data": None}
                else:
                    inst["image"] = var.get("i")
                    # What one report says an update with only a source does.
                    inst.update(cfg.get("update_sets") or {})
                    value = {"data": {"serviceInstanceUpdate": action != "false"}}
            elif op == "deploy":
                held["deploys"] += 1
                value = {"data": {"serviceInstanceDeployV2": DEPLOYMENT}}
            elif op == "status":
                statuses = cfg.get("statuses") or ["SUCCESS"]
                i = min(held["reads"], len(statuses) - 1)
                held["reads"] += 1
                value = {"data": {"deployment": {"id": var.get("d"), "status": statuses[i],
                                                 "staticUrl": cfg.get("static_url")}}}
            else:
                value = {"errors": [{"message": "unknown"}]}
        if action == "late":
            self.close_connection = True
            self.connection.shutdown(2)
            return
        self.answer(200, value)


def main(argv):
    if len(argv) != 4:
        print("usage: railway_api_stub.py PORT_FILE LOG_FILE CONF_FILE", file=sys.stderr)
        return 2
    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    with open(argv[1], "w", encoding="utf-8") as handle:
        handle.write(f"{server.server_address[1]}\n")
    server.serve_forever()
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
