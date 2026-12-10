#!/usr/bin/env python3
"""A stand-in for GitHub's OIDC provider, Microsoft Entra and the Blob service
of one storage account on 127.0.0.1, for tests/azure_deploy_verdicts.sh.

    python3 tests/azure_api_stub.py PORT_FILE LOG_FILE CONF_FILE CREDS_FILE

Listens on four free ports, one per service and one for the test, and
writes them to PORT_FILE as `oidc login blob dump`. A GET on the last
answers the container as JSON: {name: {sha256, type, size}}. A request that
reaches the port of another service is answered 404 and logged as kind
`stray`. One JSON line per request goes to LOG_FILE: the service, the kind,
the method, the path, the headers and the body (text for a form body, its
length and sha256 for anything else).

    oidc   GET  /token?...&audience=<aud>     {"value": <JWT>} for the right
                                              bearer token
    login  POST /<tenant>/oauth2/v2.0/token   an access token for that JWT
                                              as the client assertion of
                                              `client`
    blob   PUT    /<container>/<name>         stores the blob
           GET    /<container>?restype=container&comp=list
                                              the names under a prefix
           DELETE /<container>/<name>         removes the blob

The Blob service checks each request the way Azure Storage does: the bearer
token Entra handed out, an x-ms-version that takes a bearer token and a
5000 MiB upload, an x-ms-date within 15 minutes, and for an upload
x-ms-blob-type: BlockBlob. The access token is made per run and written to
CREDS_FILE, with the JWT, for the test to search its output for.

CONF_FILE is JSON, read again for each request; the blobs are reset when it
changes:

    request_token  the bearer token the OIDC endpoint accepts
    tenant         the one tenant there is
    client         the client ID that has a federated credential
    container      the one container there is (default $web)
    objects        names the container holds at the start
    page_size      names in one page of a listing (default: maxresults)
    fail           {kind: [status, times]}: answer that status for the first
                   `times` requests of that kind since CONF_FILE last changed
    drop           {kind: times}: read the first `times` requests of that
                   kind and close the connection with no answer
    drop_stores    true: an upload or a delete that is dropped is done first
    redirect       {kind: url}: answer 307 there
    deep           [kind, ...]: answer 200 with a body nested 100000 deep:
                   JSON for oidc and login, XML for the others
    put_status     what an upload that is stored is answered (default 201)
    delete_status  what a delete that is done is answered (default 202)
    list_extra     a name added to each page of a listing as it is
    list_cut       true: a page holds no NextMarker element
    list_loop      true: a page names its own marker as the next one
    list_skip      a name the listing leaves out
    list_folders   names listed with ResourceType directory
    list_encoded   true: names are percent-encoded, with Encoded="true"
    audience       the `aud` to put in the JWT in place of the one asked for
    expires_in     what the token answer says (default 3599)
    fail_code      the error code of a `fail` answer (default StandIn)
    echo           true: the message of a `fail` answer holds the access
                   token the request carried

Kinds: oidc, login, put, list, delete. Runs until it is killed.
"""
import base64
import calendar
import hashlib
import http.server
import json
import os
import re
import sys
import threading
import time
import urllib.parse
from xml.sax.saxutils import escape

LOCK = threading.Lock()
STATE = {"log": "", "conf": "", "creds_file": "", "last": None, "failed": {}, "dropped": {}, "objects": {},
         "jwt": None, "token": None}
ASSERTION = "urn:ietf:params:oauth:client-assertion-type:jwt-bearer"


def b64(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def xml_error(code, text):
    return (f'<?xml version="1.0" encoding="utf-8"?><Error><Code>{code}</Code><Message>{escape(text)}\n'
            "RequestId:00000000-0000-0000-0000-000000000000\nTime:2026-01-01T00:00:00.0000000Z</Message></Error>")


def load_conf():
    """CONF_FILE as it is now. The blobs are reset when it changed."""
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
        STATE["dropped"].clear()
        STATE["objects"] = {key: {"sha256": "", "type": "", "size": 0} for key in conf.get("objects") or []}
    return conf


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    service = ""

    def log_message(self, *args):
        pass

    def send(self, status, text="", ctype="application/xml", headers=()):
        data = text.encode()
        if ctype == "application/xml" and data:  # Azure Storage starts an XML answer with a byte order mark
            data = b"\xef\xbb\xbf" + data
        self.send_response(status)
        self.send_header("content-type", ctype)
        self.send_header("content-length", str(len(data)))
        for key, value in headers:
            self.send_header(key, value)
        self.end_headers()
        self.wfile.write(data)

    def oauth_error(self, status, code, text):
        return self.send(status, json.dumps({
            "error": code, "error_description": f"{text}\r\nTrace ID: 0000\r\nCorrelation ID: 0000",
            "error_codes": [70021], "timestamp": "2026-01-01 00:00:00Z"}), "application/json")

    def kind(self, path, query):
        if self.service == "oidc" and self.command == "GET" and path == "/token":
            return "oidc"
        if self.service == "login" and self.command == "POST" and re.fullmatch(r"/[^/]+/oauth2/v2\.0/token", path):
            return "login"
        if self.service == "blob":
            if self.command == "PUT" and path.count("/") >= 2:
                return "put"
            if self.command == "GET" and path.count("/") == 1 and query.get("comp") == ["list"] \
                    and query.get("restype") == ["container"]:
                return "list"
            if self.command == "DELETE" and path.count("/") >= 2:
                return "delete"
        return "stray"

    def answer(self):
        length = int(self.headers.get("content-length") or 0)
        body = self.rfile.read(length) if length else b""
        raw_path, _, raw_query = self.path.partition("?")
        path = urllib.parse.unquote(raw_path)
        query = urllib.parse.parse_qs(raw_query, keep_blank_values=True)
        kind = self.kind(path, query)
        entry = {"service": self.service, "kind": kind, "method": self.command, "path": self.path,
                 "headers": {k.lower(): v for k, v in self.headers.items()}, "length": len(body),
                 "sha256": hashlib.sha256(body).hexdigest()}
        if kind in ("login", "stray"):
            entry["body"] = body.decode("utf-8", "replace")
        with LOCK:
            conf = load_conf()
            with open(STATE["log"], "a", encoding="utf-8") as log:
                log.write(json.dumps(entry) + "\n")
            if kind == "stray":
                return self.send(404, xml_error("NotFound", "the stand-in has no such call on this port"))
            if STATE["dropped"].get(kind, 0) < (conf.get("drop") or {}).get(kind, 0):
                STATE["dropped"][kind] = STATE["dropped"].get(kind, 0) + 1
                if conf.get("drop_stores") and kind in ("put", "delete"):
                    self.store(kind, path, body)
                self.close_connection = True
                return None
            if kind in (conf.get("redirect") or {}):
                return self.send(307, xml_error("TemporaryRedirect", "elsewhere"),
                                 headers=[("location", conf["redirect"][kind])])
            if kind in (conf.get("deep") or []):
                if kind in ("oidc", "login"):
                    return self.send(200, "[" * 100000 + "]" * 100000, "application/json")
                return self.send(200, "<a>" * 100000 + "</a>" * 100000)
            status, times = (conf.get("fail") or {}).get(kind, [0, 0])
            if status and STATE["failed"].get(kind, 0) < times:
                STATE["failed"][kind] = STATE["failed"].get(kind, 0) + 1
                text = f"the stand-in answers {status}"
                if conf.get("echo"):
                    text = f"{(self.headers.get('authorization') or '')[7:]} is the access token of this request"
                if kind == "login":
                    return self.oauth_error(status, conf.get("fail_code", "stand_in"), text)
                return self.send(status, xml_error(conf.get("fail_code", "StandIn"), text))
            return getattr(self, f"on_{kind}")(conf, path, query, body)

    def store(self, kind, path, body):
        name = path[1:].partition("/")[2]
        if kind == "put":
            STATE["objects"][name] = {"sha256": hashlib.sha256(body).hexdigest(),
                                      "type": self.headers.get("x-ms-blob-content-type") or "", "size": len(body)}
        else:
            STATE["objects"].pop(name, None)

    def on_oidc(self, conf, path, query, body):
        if (self.headers.get("authorization") or "").lower() != f"bearer {conf.get('request_token')}".lower():
            return self.send(401, json.dumps({"message": "Unauthorized"}), "application/json")
        claims = {"iss": "https://token.actions.githubusercontent.com", "sub": "repo:fixture/site:ref:refs/heads/main",
                  "aud": conf.get("audience") or (query.get("audience") or [""])[0], "exp": int(time.time()) + 300}
        STATE["jwt"] = ".".join([b64(b'{"alg":"RS256","typ":"JWT"}'), b64(json.dumps(claims).encode()),
                                 b64(os.urandom(48))])
        return self.send(200, json.dumps({"count": 1, "value": STATE["jwt"]}), "application/json")

    def on_login(self, conf, path, query, body):
        form = urllib.parse.parse_qs(body.decode("utf-8", "replace"))

        def one(name):
            return (form.get(name) or [""])[0]

        if (self.headers.get("content-type") or "").split(";")[0] != "application/x-www-form-urlencoded":
            return self.oauth_error(400, "invalid_request", "AADSTS900144: The request body is not a form")
        if path.split("/")[1] != conf.get("tenant"):
            return self.oauth_error(400, "invalid_request", "AADSTS90002: Tenant not found")
        if one("grant_type") != "client_credentials" or one("client_assertion_type") != ASSERTION:
            return self.oauth_error(400, "unsupported_grant_type", "AADSTS70003: not a client assertion grant")
        if one("scope") != "https://storage.azure.com/.default":
            return self.oauth_error(400, "invalid_scope", "AADSTS70011: The provided scope is not valid")
        if "client_secret" in form:
            return self.oauth_error(400, "invalid_request", "AADSTS50012: a secret and an assertion")
        jwt = one("client_assertion")
        if not STATE["jwt"] or jwt != STATE["jwt"]:
            return self.oauth_error(401, "invalid_client", "AADSTS700024: Client assertion is not one this "
                                    "provider issued")
        claims = json.loads(base64.urlsafe_b64decode(jwt.split(".")[1] + "=="))
        if claims.get("aud") != "api://AzureADTokenExchange":
            return self.oauth_error(401, "invalid_client", "AADSTS700212: No matching federated identity record "
                                    "found for presented assertion audience")
        if one("client_id") != conf.get("client"):
            return self.oauth_error(400, "unauthorized_client", "AADSTS700016: Application was not found in the "
                                    "directory")
        STATE["token"] = ".".join([b64(b'{"alg":"RS256","typ":"JWT"}'), b64(os.urandom(120)), b64(os.urandom(96))])
        with open(STATE["creds_file"], "w", encoding="utf-8") as handle:
            json.dump({"token": STATE["token"], "jwt": jwt}, handle)
        return self.send(200, json.dumps({"token_type": "Bearer", "expires_in": conf.get("expires_in", 3599),
                                          "ext_expires_in": 3599, "access_token": STATE["token"]}),
                         "application/json")

    def gate(self, conf, path):
        """(container, name) when the request may go on, else None after an answer."""
        if not STATE["token"] or self.headers.get("authorization") != f"Bearer {STATE['token']}":
            self.send(401, xml_error("InvalidAuthenticationInfo", "Server failed to authenticate the request. "
                                     "Please refer to the information in the www-authenticate header."))
            return None
        if not re.fullmatch(r"\d{4}-\d\d-\d\d", self.headers.get("x-ms-version") or "") \
                or self.headers["x-ms-version"] < "2019-12-12":
            self.send(400, xml_error("InvalidHeaderValue", "x-ms-version does not take a bearer token and a "
                                     "5000 MiB upload"))
            return None
        try:
            sent = calendar.timegm(time.strptime(self.headers.get("x-ms-date") or "", "%a, %d %b %Y %H:%M:%S GMT"))
        except ValueError:
            sent = 0
        if abs(time.time() - sent) > 900:
            self.send(403, xml_error("AuthenticationFailed", "the request date is missing or too far from now"))
            return None
        if not self.path.startswith("/$") and (conf.get("container") or "$web").startswith("$"):
            self.send(400, xml_error("InvalidUri", "the stand-in takes the container name as it is written"))
            return None
        container, _, name = path[1:].partition("/")
        if container != (conf.get("container") or "$web"):
            self.send(404, xml_error("ContainerNotFound", "The specified container does not exist."))
            return None
        return container, name

    def on_put(self, conf, path, query, body):
        if self.gate(conf, path) is None:
            return None
        if self.headers.get("x-ms-blob-type") != "BlockBlob":
            return self.send(400, xml_error("MissingRequiredHeader", "x-ms-blob-type"))
        self.store("put", path, body)
        return self.send(conf.get("put_status", 201), "", headers=[("etag", '"stand-in"')])

    def on_delete(self, conf, path, query, body):
        got = self.gate(conf, path)
        if got is None:
            return None
        if got[1] not in STATE["objects"]:
            return self.send(404, xml_error("BlobNotFound", "The specified blob does not exist."))
        self.store("delete", path, body)
        return self.send(conf.get("delete_status", 202))

    def on_list(self, conf, path, query, body):
        got = self.gate(conf, path)
        if got is None:
            return None
        prefix = (query.get("prefix") or [""])[0]
        start = (query.get("marker") or [""])[0]
        asked = int((query.get("maxresults") or ["5000"])[0])
        if not 1 <= asked <= 5000:
            return self.send(400, xml_error("OutOfRangeQueryParameterValue", "maxresults"))
        size = int(conf.get("page_size", asked))
        keys = sorted(k for k in STATE["objects"] if k.startswith(prefix) and k > start and k != conf.get("list_skip"))
        page, more = keys[:size], len(keys) > size
        if conf.get("list_extra"):
            page = page + [conf["list_extra"]]
        folders = conf.get("list_folders") or []
        out = ['<?xml version="1.0" encoding="utf-8"?><EnumerationResults ServiceEndpoint="http://127.0.0.1/" '
               f'ContainerName="{escape(got[0])}">', f"<Prefix>{escape(prefix)}</Prefix><MaxResults>{asked}</MaxResults>",
               "<Blobs>"]
        for key in page:
            if conf.get("list_encoded"):
                shown = f'<Name Encoded="true">{urllib.parse.quote(key, safe="/")}</Name>'
            else:
                shown = f"<Name>{escape(key)}</Name>"
            kind = "directory" if key in folders else "file"
            # The properties Azure lists for a blob: about 1 KiB an entry.
            out.append(f"<Blob>{shown}<Properties><Creation-Time>Thu, 01 Jan 2026 00:00:00 GMT</Creation-Time>"
                       "<Last-Modified>Thu, 01 Jan 2026 00:00:00 GMT</Last-Modified><Etag>0x8DE0000000000000</Etag>"
                       f"<ResourceType>{kind}</ResourceType><Content-Length>1</Content-Length>"
                       "<Content-Type>application/octet-stream</Content-Type><Content-Encoding /><Content-Language />"
                       "<Content-CRC64 /><Content-MD5>AAAAAAAAAAAAAAAAAAAAAA==</Content-MD5><Cache-Control />"
                       "<Content-Disposition /><BlobType>BlockBlob</BlobType><AccessTier>Hot</AccessTier>"
                       "<AccessTierInferred>true</AccessTierInferred><LeaseStatus>unlocked</LeaseStatus>"
                       "<LeaseState>available</LeaseState><ServerEncrypted>true</ServerEncrypted></Properties>"
                       "<OrMetadata /></Blob>")
        out.append("</Blobs>")
        if conf.get("list_loop"):
            out.append(f"<NextMarker>{escape(start or 'again')}</NextMarker>")
        elif not conf.get("list_cut"):
            out.append(f"<NextMarker>{escape(page[size - 1])}</NextMarker>" if more else "<NextMarker />")
        out.append("</EnumerationResults>")
        return self.send(200, "".join(out))

    do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = do_HEAD = answer


def objects():
    """For the test: the container as it is now."""
    with LOCK:
        load_conf()
        return dict(STATE["objects"])


class Dump(http.server.BaseHTTPRequestHandler):
    """GET /: the container as JSON. The test's own door, not a service."""

    def log_message(self, *args):
        pass

    def do_GET(self):
        data = json.dumps(objects(), sort_keys=True).encode()
        self.send_response(200)
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


class Server(http.server.ThreadingHTTPServer):
    def handle_error(self, request, client_address):
        """A client that hangs up in the middle of a request is a test, not a fault: no traceback."""


def main(argv):
    if len(argv) != 5:
        print("usage: azure_api_stub.py PORT_FILE LOG_FILE CONF_FILE CREDS_FILE", file=sys.stderr)
        return 2
    STATE["log"], STATE["conf"], STATE["creds_file"] = argv[2], argv[3], argv[4]
    ports = []
    for name in ("oidc", "login", "blob", "dump"):
        handler = Dump if name == "dump" else type(f"{name.title()}Handler", (Handler,), {"service": name})
        server = Server(("127.0.0.1", 0), handler)
        ports.append(str(server.server_address[1]))
        threading.Thread(target=server.serve_forever, daemon=True).start()
    with open(argv[1], "w", encoding="utf-8") as handle:
        handle.write(" ".join(ports) + "\n")
    threading.Event().wait()
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
