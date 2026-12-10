#!/usr/bin/env python3
"""A stand-in for GitHub's OIDC provider, Google's Security Token Service, the
IAM Credentials API and the Cloud Run Admin API on 127.0.0.1, for
tests/gcp_deploy_verdicts.sh.

    python3 tests/gcp_api_stub.py PORT_FILE LOG_FILE CONF_FILE CREDS_FILE

Listens on five free ports, one per service and one for the test, and
writes them to PORT_FILE as `oidc sts iam run dump`. A GET on the last
answers the services as JSON: {name: service}. A request that reaches the
port of another service is answered 404 and logged as kind `stray`. One
JSON line per request goes to LOG_FILE: the service, the kind, the method,
the path, the headers and the body.

    oidc  GET   /token?...&audience=<aud>     {"value": <JWT>} for the right
                                              bearer token
    sts   POST  /v1/token                     a federated token for that JWT,
                                              the provider in `provider` and
                                              its default audience
    iam   POST  /v1/projects/-/serviceAccounts/<account>:generateAccessToken
                                              an access token, for the
                                              federated token and the
                                              account in `account`
    run   GET   /v2/projects/<p>/locations/<r>/services/<s>
          PATCH the same                      replaces the service, starts
                                              an operation
          POST  /v2/projects/<p>/locations/<r>/services?serviceId=<s>
          GET   /v2/projects/<p>/locations/<r>/operations/<id>

Each service takes the one token that belongs there and no other. A PATCH
must carry the etag the service has, no field Cloud Run sets and no
revision name; it makes a revision only when the template changed. The
tokens are made per run and written to CREDS_FILE for the test to search
its output for.

CONF_FILE is JSON, read again for each request; the services are reset when
it changes:

    request_token  the bearer token the OIDC endpoint accepts
    provider       the workload identity pool provider there is
    account        the service account that can be acted as
    project        the one project there is
    region         the one region there is
    services       {name: service}: the services at the start. A service
                   gets a name, an etag, a uri and a ready revision.
    pending        reads of an operation that answer "not done" (default 0)
    op_error       the message an operation ends with, in place of a rollout
    not_ready      true: a change makes a revision that never gets ready
    race           true: the service gets another etag after it is read
    gone           true: the service is deleted after it is read
    no_etag        true: a read of the service answers without its etag
    fail           {kind: [status, times]}: answer that status for the first
                   `times` requests of that kind since CONF_FILE last changed
    drop           {kind: times}: take the first `times` requests of that
                   kind as usual, then close the connection with no answer
    redirect       {kind: url}: answer 307 there
    audience       the `aud` to put in the JWT in place of the one asked for
    allowed_audience
                   the `aud` the provider takes, in place of its default
    echo           true: the message of a `fail` answer holds the token the
                   request carried
    operation      the name a change answers for its operation, as it is
    deep           {kind: status}: answer that status with JSON nested 100000
                   deep

Kinds: oidc, sts, iam, get, patch, create, operation. Runs until it is killed.
"""
import base64
import copy
import http.server
import json
import os
import re
import sys
import threading
import time
import urllib.parse

LOCK = threading.Lock()
STATE = {"log": "", "conf": "", "creds_file": "", "last": None, "failed": {}, "services": {}, "ops": {}, "jwt": None,
         "creds": {}, "count": 0}
SET_BY_RUN = ("uid", "generation", "createTime", "updateTime", "deleteTime", "expireTime", "creator", "lastModifier",
              "urls", "observedGeneration", "terminalCondition", "conditions", "latestReadyRevision",
              "latestCreatedRevision", "trafficStatuses", "uri", "satisfiesPzs", "threatDetectionEnabled", "reconciling")
SCOPE = "https://www.googleapis.com/auth/cloud-platform"


def b64(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def error(code, status, text):
    return json.dumps({"error": {"code": code, "message": text, "status": status}})


def revision_name(conf, service):
    STATE["count"] += 1
    return (f"projects/{conf.get('project')}/locations/{conf.get('region')}/services/{service}"
            f"/revisions/{service}-{STATE['count']:05d}-abc")


def filled(conf, service, value):
    """A service of CONF_FILE as Cloud Run would hold it."""
    value = copy.deepcopy(value)
    name = f"projects/{conf.get('project')}/locations/{conf.get('region')}/services/{service}"
    value.setdefault("name", name)
    value.setdefault("uid", "stand-in-uid")
    value.setdefault("generation", "1")
    value.setdefault("etag", '"stand-in-1"')
    value.setdefault("uri", f"https://{service}-abcdefghij-uc.a.run.app")
    value.setdefault("latestReadyRevision", revision_name(conf, service))
    value.setdefault("latestCreatedRevision", value["latestReadyRevision"])
    value.setdefault("reconciling", False)
    return value


def load_conf():
    """CONF_FILE as it is now. The services are reset when it changed."""
    try:
        with open(STATE["conf"], encoding="utf-8") as handle:
            text = handle.read()
    except OSError:
        text = "{}"
    try:
        conf = json.loads(text)
    except ValueError:
        conf = {}
    if text != STATE["last"]:
        STATE["last"] = text
        STATE["failed"].clear()
        STATE["ops"].clear()
        STATE["services"] = {name: filled(conf, name, value) for name, value in (conf.get("services") or {}).items()}
    return conf


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    service = ""
    dropping = False

    def log_message(self, *args):
        pass

    def send(self, status, text="", headers=()):
        if self.dropping:  # the request was taken; the connection ends with no answer
            self.close_connection = True
            return
        data = text.encode()
        self.send_response(status)
        self.send_header("content-type", "application/json; charset=UTF-8")
        self.send_header("content-length", str(len(data)))
        for key, value in headers:
            self.send_header(key, value)
        self.end_headers()
        self.wfile.write(data)

    def bearer(self):
        got = re.fullmatch(r"Bearer (\S+)", self.headers.get("authorization") or "")
        return got.group(1) if got else ""

    def kind(self, path):
        if self.service == "oidc" and self.command == "GET" and path == "/token":
            return "oidc"
        if self.service == "sts" and self.command == "POST" and path == "/v1/token":
            return "sts"
        if self.service == "iam" and self.command == "POST" \
                and re.fullmatch(r"/v1/projects/-/serviceAccounts/[^/]+:generateAccessToken", path):
            return "iam"
        if self.service == "run":
            if re.fullmatch(r"/v2/projects/[^/]+/locations/[^/]+/services/[^/]+", path):
                return {"GET": "get", "PATCH": "patch"}.get(self.command, "stray")
            if self.command == "POST" and re.fullmatch(r"/v2/projects/[^/]+/locations/[^/]+/services", path):
                return "create"
            if self.command == "GET" and re.fullmatch(r"/v2/projects/[^/]+/locations/[^/]+/operations/[^/]+", path):
                return "operation"
        return "stray"

    def answer(self):
        length = int(self.headers.get("content-length") or 0)
        body = self.rfile.read(length) if length else b""
        raw_path, _, raw_query = self.path.partition("?")
        path = urllib.parse.unquote(raw_path)
        query = urllib.parse.parse_qs(raw_query, keep_blank_values=True)
        kind = self.kind(path)
        entry = {"service": self.service, "kind": kind, "method": self.command, "path": self.path,
                 "headers": {k.lower(): v for k, v in self.headers.items()}, "body": body.decode("utf-8", "replace")}
        self.dropping = False
        with LOCK:
            conf = load_conf()
            with open(STATE["log"], "a", encoding="utf-8") as log:
                log.write(json.dumps(entry) + "\n")
            if kind == "stray":
                return self.send(404, error(404, "NOT_FOUND", "the stand-in has no such call on this port"))
            if kind in (conf.get("redirect") or {}):
                return self.send(307, error(307, "REDIRECT", "elsewhere"), headers=[("location", conf["redirect"][kind])])
            if kind in (conf.get("deep") or {}):
                return self.send(conf["deep"][kind], "[" * 100000 + "]" * 100000)
            status, times = (conf.get("fail") or {}).get(kind, [0, 0])
            if status and STATE["failed"].get(kind, 0) < times:
                STATE["failed"][kind] = STATE["failed"].get(kind, 0) + 1
                text = f"the stand-in answers {status}"
                if conf.get("echo"):
                    text = f"{self.bearer()} is the token of this request"
                return self.send(status, error(status, "STAND_IN", text))
            if STATE["failed"].get(f"drop {kind}", 0) < int((conf.get("drop") or {}).get(kind, 0)):
                STATE["failed"][f"drop {kind}"] = STATE["failed"].get(f"drop {kind}", 0) + 1
                self.dropping = True
            try:
                value = json.loads(body.decode("utf-8")) if body else {}
            except ValueError:
                return self.send(400, error(400, "INVALID_ARGUMENT", "the body is not JSON"))
            if body and "application/json" not in (self.headers.get("content-type") or ""):
                return self.send(400, error(400, "INVALID_ARGUMENT", "the body is not sent as application/json"))
            return getattr(self, f"on_{kind}")(conf, path, query, value)

    def save_creds(self):
        with open(STATE["creds_file"], "w", encoding="utf-8") as handle:
            json.dump(dict(STATE["creds"], jwt=STATE["jwt"]), handle)

    def on_oidc(self, conf, path, query, value):
        if (self.headers.get("authorization") or "").lower() != f"bearer {conf.get('request_token')}".lower():
            return self.send(401, json.dumps({"message": "Unauthorized"}))
        claims = {"iss": "https://token.actions.githubusercontent.com", "sub": "repo:fixture/app:ref:refs/heads/main",
                  "aud": conf.get("audience") or (query.get("audience") or [""])[0], "exp": int(time.time()) + 300}
        STATE["jwt"] = ".".join([b64(b'{"alg":"RS256","typ":"JWT"}'), b64(json.dumps(claims).encode()),
                                 b64(os.urandom(48))])
        STATE["creds"] = {}
        self.save_creds()
        return self.send(200, json.dumps({"count": 1, "value": STATE["jwt"]}))

    def on_sts(self, conf, path, query, value):
        def refuse(text):
            return self.send(400, json.dumps({"error": "invalid_grant", "error_description": text}))

        want = {"grantType": "urn:ietf:params:oauth:grant-type:token-exchange", "scope": SCOPE,
                "requestedTokenType": "urn:ietf:params:oauth:token-type:access_token",
                "subjectTokenType": "urn:ietf:params:oauth:token-type:jwt"}
        if sorted(value) != sorted(list(want) + ["audience", "subjectToken"]) \
                or any(value.get(k) != v for k, v in want.items()):
            return self.send(400, json.dumps({"error": "invalid_request", "error_description": "not a token exchange"}))
        if self.headers.get("authorization"):
            return refuse("the token exchange takes no Authorization header")
        if not STATE["jwt"] or value.get("subjectToken") != STATE["jwt"]:
            return refuse("the token is not one this provider issued")
        if value.get("audience") != f"//iam.googleapis.com/{conf.get('provider')}":
            return self.send(400, json.dumps({"error": "invalid_target",
                                              "error_description": "The target service indicated by the \"audience\" "
                                                                   "parameters is invalid."}))
        claims = json.loads(base64.urlsafe_b64decode(STATE["jwt"].split(".")[1] + "=="))
        allowed = conf.get("allowed_audience") or f"https://iam.googleapis.com/{conf.get('provider')}"
        if claims.get("aud") != allowed:
            return refuse("The audience in ID Token does not match the expected audience.")
        STATE["creds"]["federated"] = "ya29.fed-" + b64(os.urandom(60))
        self.save_creds()
        return self.send(200, json.dumps({"access_token": STATE["creds"]["federated"], "token_type": "Bearer",
                                          "issued_token_type": "urn:ietf:params:oauth:token-type:access_token",
                                          "expires_in": 3599}))

    def on_iam(self, conf, path, query, value):
        if not STATE["creds"].get("federated") or self.bearer() != STATE["creds"]["federated"]:
            return self.send(401, error(401, "UNAUTHENTICATED", "Request had invalid authentication credentials."))
        if path != f"/v1/projects/-/serviceAccounts/{conf.get('account')}:generateAccessToken":
            return self.send(403, error(403, "PERMISSION_DENIED", "Permission 'iam.serviceAccounts.getAccessToken' "
                                                                  "denied on resource (or it may not exist)."))
        life = re.fullmatch(r"([0-9]+)s", str(value.get("lifetime")))
        if sorted(value) != ["lifetime", "scope"] or value.get("scope") != [SCOPE] or not life \
                or not 1 <= int(life.group(1)) <= 3600:
            return self.send(400, error(400, "INVALID_ARGUMENT", "the scope or the lifetime"))
        STATE["creds"]["access"] = "ya29.sa-" + b64(os.urandom(90))
        self.save_creds()
        return self.send(200, json.dumps({"accessToken": STATE["creds"]["access"], "expireTime": "2099-01-01T00:00:00Z"}))

    def run_gate(self, conf, path):
        """(project, region, last part) when the request may go on, else None after an answer."""
        if not STATE["creds"].get("access") or self.bearer() != STATE["creds"]["access"]:
            self.send(401, error(401, "UNAUTHENTICATED", "Request had invalid authentication credentials."))
            return None
        parts = path.split("/")
        if parts[3] != conf.get("project") or parts[5] != conf.get("region"):
            self.send(403, error(403, "PERMISSION_DENIED", "Permission denied on resource project or location."))
            return None
        return parts[3], parts[5], parts[-1]

    def start(self, conf, service, new):
        """Stores a change and answers its operation."""
        STATE["count"] += 1
        new["etag"] = f'"stand-in-{STATE["count"]}"'
        new["generation"] = str(int(new.get("generation", "0")) + 1)
        STATE["services"][service] = new
        name = conf.get("operation") or (f"projects/{conf.get('project')}/locations/{conf.get('region')}"
                                         f"/operations/op-{STATE['count']}")
        STATE["ops"][name] = {"left": int(conf.get("pending", 0)), "service": service}
        return self.send(200, json.dumps({"name": name, "metadata": {"@type": "stand-in"}, "done": False}))

    def on_get(self, conf, path, query, value):
        got = self.run_gate(conf, path)
        if got is None:
            return None
        service = STATE["services"].get(got[2])
        if service is None:
            return self.send(404, error(404, "NOT_FOUND", f"Resource '{got[2]}' of kind 'SERVICE' does not exist."))
        text = json.dumps({k: v for k, v in service.items() if k != "etag" or not conf.get("no_etag")})
        if conf.get("race"):
            service["etag"] = '"stand-in-raced"'
        if conf.get("gone"):
            del STATE["services"][got[2]]
        return self.send(200, text)

    def on_patch(self, conf, path, query, value):
        got = self.run_gate(conf, path)
        if got is None:
            return None
        old = STATE["services"].get(got[2])
        if old is None:
            return self.send(404, error(404, "NOT_FOUND", f"Resource '{got[2]}' of kind 'SERVICE' does not exist."))
        if query:
            return self.send(400, error(400, "INVALID_ARGUMENT", "the stand-in takes no query on a PATCH"))
        sent = [k for k in SET_BY_RUN if k in value]
        if sent:
            return self.send(400, error(400, "INVALID_ARGUMENT", f"output only field(s) sent: {', '.join(sent)}"))
        if value.get("name") != path[len("/v2/"):]:
            return self.send(400, error(400, "INVALID_ARGUMENT", "the name is not the service's"))
        if value.get("etag") != old.get("etag"):
            return self.send(409, error(409, "ABORTED", "Conflict for resource: version mismatch"))
        template = value.get("template") or {}
        if "revision" in template:
            return self.send(409, error(409, "ALREADY_EXISTS", "Revision named in the template already exists."))
        new = dict(value)
        for key in SET_BY_RUN:
            if key in old:
                new[key] = old[key]
        old_template = {k: v for k, v in (old.get("template") or {}).items() if k != "revision"}
        if template != old_template:
            new["latestCreatedRevision"] = revision_name(conf, got[2])
            if not conf.get("not_ready") and not conf.get("op_error"):
                new["latestReadyRevision"] = new["latestCreatedRevision"]
        return self.start(conf, got[2], new)

    def on_create(self, conf, path, query, value):
        got = self.run_gate(conf, path + "/-")
        if got is None:
            return None
        service = (query.get("serviceId") or [""])[0]
        if not re.fullmatch(r"[a-z]([a-z0-9-]{0,47}[a-z0-9])?", service) or list(query) != ["serviceId"]:
            return self.send(400, error(400, "INVALID_ARGUMENT", "serviceId"))
        if service in STATE["services"]:
            return self.send(409, error(409, "ALREADY_EXISTS", "Resource already exists."))
        containers = (value.get("template") or {}).get("containers")
        if not isinstance(containers, list) or not containers or not containers[0].get("image"):
            return self.send(400, error(400, "INVALID_ARGUMENT", "template.containers"))
        return self.start(conf, service, filled(conf, service, value))

    def on_operation(self, conf, path, query, value):
        got = self.run_gate(conf, path)
        if got is None:
            return None
        name = path[len("/v2/"):]
        op = STATE["ops"].get(name)
        if op is None:
            return self.send(404, error(404, "NOT_FOUND", "Operation not found."))
        if op["left"] > 0:
            op["left"] -= 1
            return self.send(200, json.dumps({"name": name, "done": False}))
        if conf.get("op_error"):
            return self.send(200, json.dumps({"name": name, "done": True,
                                              "error": {"code": 9, "message": conf["op_error"]}}))
        return self.send(200, json.dumps({"name": name, "done": True, "response": STATE["services"].get(op["service"])}))

    do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = do_HEAD = answer


class Dump(http.server.BaseHTTPRequestHandler):
    """GET /: the services as JSON. The test's own door, not a service."""

    def log_message(self, *args):
        pass

    def do_GET(self):
        with LOCK:
            load_conf()
            data = json.dumps(STATE["services"], sort_keys=True).encode()
        self.send_response(200)
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


def main(argv):
    if len(argv) != 5:
        print("usage: gcp_api_stub.py PORT_FILE LOG_FILE CONF_FILE CREDS_FILE", file=sys.stderr)
        return 2
    STATE["log"], STATE["conf"], STATE["creds_file"] = argv[2], argv[3], argv[4]
    ports = []
    for name in ("oidc", "sts", "iam", "run", "dump"):
        handler = Dump if name == "dump" else type(f"{name.title()}Handler", (Handler,), {"service": name})
        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
        ports.append(str(server.server_address[1]))
        threading.Thread(target=server.serve_forever, daemon=True).start()
    with open(argv[1], "w", encoding="utf-8") as handle:
        handle.write(" ".join(ports) + "\n")
    threading.Event().wait()
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
