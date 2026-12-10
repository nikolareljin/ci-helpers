#!/usr/bin/env python3
"""A stand-in for GitHub's OIDC provider, Alibaba Cloud STS and one OSS
bucket on 127.0.0.1, for tests/alicloud_deploy_verdicts.sh.

    python3 tests/alicloud_api_stub.py PORT_FILE LOG_FILE CONF_FILE CREDS_FILE

Listens on four free ports, one per service and one for the test, and
writes them to PORT_FILE as `oidc sts oss dump`. A GET on the last answers
the bucket as JSON: {name: {sha256, type, size}}. A request that reaches
the port of another service is answered 404 and logged as kind `stray`.
One JSON line per request goes to LOG_FILE: the service, the kind, the
method, the path, the headers and the body (text for a form body, its
length and sha256 for anything else).

    oidc  GET  /token?...&audience=<aud>        {"value": <JWT>} for the
                                                right bearer token
    sts   POST /?Action=AssumeRoleWithOIDC&...  an STS key for that JWT, the
                                                role and the provider
    oss   PUT    /<name>                        PutObject
          GET    /?list-type=2&...              ListObjectsV2
          DELETE /<name>                        DeleteObject

The OSS stand-in checks each request the way OSS does: an OSS4-HMAC-SHA256
signature it computes itself from the request as it arrived (the method,
/<bucket>/<name>, the query, every x-oss-* header and Content-Type, the
unsigned payload) with the STS secret it handed out, the credential scope
<day>/<region>/oss/aliyun_v4_request, the STS key ID, the security token
in x-oss-security-token and an x-oss-date within 15 minutes. The STS key
is made per run and written to CREDS_FILE, with the JWT, for the test to
search its output for.

CONF_FILE is JSON, read again for each request; the objects are reset when
it changes:

    request_token  the bearer token the OIDC endpoint accepts
    provider       the OIDC provider ARN STS knows
    role           the role ARN that trusts it
    bucket         the bucket name the signature is checked against
    region         the region the signature is checked against
    objects        names the bucket holds at the start
    page_size      names in one page of a listing (default: max-keys)
    fail           {kind: [status, times]}: answer that status for the first
                   `times` requests of that kind since CONF_FILE last changed
    drop           {kind: times}: read the first `times` requests of that
                   kind and close the connection with no answer
    drop_stores    true: an upload or a delete that is dropped is done first
    redirect       {kind: url}: answer 307 there
    put_status     what an upload that is stored is answered (default 200)
    delete_status  what a delete is answered (default 204)
    list_extra     a name added to each page of a listing as it is
    list_cut       true: a page holds no IsTruncated element
    list_loop      true: a page names its own token as the next one
    list_skip      a name the listing leaves out
    list_plain     true: names are not encoded, whatever was asked
    audience       the `aud` to put in the JWT in place of the one asked for
    expires_in     seconds from now the STS key ends (default 3600)
    expiration     the Expiration string to answer, as it is
    fail_code      the error code of a `fail` answer (default StandIn)
    deep           {kind: status}: answer that status with a body nested
                   100000 deep: JSON for oidc and sts, XML for the rest
    echo           true: the message of a `fail` answer holds the security
                   token the request carried

Kinds: oidc, sts, put, list, delete. Runs until it is killed.
"""
import base64
import calendar
import hashlib
import hmac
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
         "jwt": None, "creds": None}
UNRESERVED = re.compile(rb"[A-Za-z0-9_.~-]")


def b64(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def rfc3986(text, keep=""):
    """Every byte but the unreserved ones (and keep) as %XX, upper case. Written out, not urllib's."""
    out = []
    for byte in text.encode("utf-8"):
        char = bytes([byte])
        out.append(char.decode() if UNRESERVED.fullmatch(char) or char.decode("latin-1") in keep else f"%{byte:02X}")
    return "".join(out)


def xml_error(code, text):
    return ('<?xml version="1.0" encoding="UTF-8"?>\n<Error>\n  <Code>' + code + "</Code>\n  <Message>"
            + escape(text) + "</Message>\n  <RequestId>5C3D9175B6FC201293AD****</RequestId>\n"
            "  <HostId>bucket.oss-region.aliyuncs.com</HostId>\n  <EC>0002-00000000</EC>\n</Error>\n")


def load_conf():
    """CONF_FILE as it is now. The objects are reset when it changed."""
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
        self.send_response(status)
        if data:
            self.send_header("content-type", ctype)
        self.send_header("content-length", str(len(data)))
        self.send_header("x-oss-request-id", "5C3D9175B6FC201293AD0000")
        for key, value in headers:
            self.send_header(key, value)
        self.end_headers()
        self.wfile.write(data)

    def sts_error(self, status, code, text):
        return self.send(status, json.dumps({"RequestId": "00000000-0000-0000-0000-000000000000",
                                             "HostId": "sts.aliyuncs.com", "Code": code, "Message": text,
                                             "Recommend": "https://api.aliyun.com/troubleshoot"}),
                         "application/json;charset=utf-8")

    def kind(self, path, query):
        if self.service == "oidc" and self.command == "GET" and path == "/token":
            return "oidc"
        if self.service == "sts" and self.command == "POST" and path == "/":
            return "sts"
        if self.service == "oss":
            if self.command == "PUT" and len(path) > 1:
                return "put"
            if self.command == "GET" and path == "/" and query.get("list-type") == ["2"]:
                return "list"
            if self.command == "DELETE" and len(path) > 1:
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
        if kind in ("sts", "stray"):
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
            if kind in (conf.get("deep") or {}):
                if kind in ("oidc", "sts"):
                    return self.send(conf["deep"][kind], "[" * 100000 + "]" * 100000, "application/json")
                return self.send(conf["deep"][kind], "<a>" * 100000 + "</a>" * 100000)
            status, times = (conf.get("fail") or {}).get(kind, [0, 0])
            if status and STATE["failed"].get(kind, 0) < times:
                STATE["failed"][kind] = STATE["failed"].get(kind, 0) + 1
                text = f"the stand-in answers {status}"
                if conf.get("echo"):
                    text = f"{self.headers.get('x-oss-security-token') or ''} is the security token of this request"
                if kind == "sts":
                    return self.sts_error(status, conf.get("fail_code", "StandIn"), text)
                return self.send(status, xml_error(conf.get("fail_code", "StandIn"), text))
            return getattr(self, f"on_{kind}")(conf, path, query, raw_query, body)

    def store(self, kind, path, body):
        name = path[1:]
        if kind == "put":
            STATE["objects"][name] = {"sha256": hashlib.sha256(body).hexdigest(),
                                      "type": self.headers.get("content-type") or "", "size": len(body)}
        else:
            STATE["objects"].pop(name, None)

    def on_oidc(self, conf, path, query, raw_query, body):
        if (self.headers.get("authorization") or "").lower() != f"bearer {conf.get('request_token')}".lower():
            return self.send(401, json.dumps({"message": "Unauthorized"}), "application/json")
        claims = {"iss": "https://token.actions.githubusercontent.com", "sub": "repo:fixture/site:ref:refs/heads/main",
                  "aud": conf.get("audience") or (query.get("audience") or [""])[0], "exp": int(time.time()) + 300}
        STATE["jwt"] = ".".join([b64(b'{"alg":"RS256","typ":"JWT"}'), b64(json.dumps(claims).encode()),
                                 b64(os.urandom(48))])
        return self.send(200, json.dumps({"count": 1, "value": STATE["jwt"]}), "application/json")

    def on_sts(self, conf, path, query, raw_query, body):
        form = urllib.parse.parse_qs(body.decode("utf-8", "replace"))

        def one(name, where=form):
            return (where.get(name) or [""])[0]

        if (self.headers.get("content-type") or "").split(";")[0] != "application/x-www-form-urlencoded":
            return self.sts_error(400, "MissingParameter", "the request body is not a form")
        if one("Action", query) != "AssumeRoleWithOIDC" or one("Version", query) != "2015-04-01" \
                or one("Format", query) != "JSON" \
                or not re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ", one("Timestamp", query)):
            return self.sts_error(400, "InvalidAction.NotFound", "Specified api is not found")
        if set(query) & {"OIDCToken", "RoleArn", "OIDCProviderArn", "AccessKeyId", "Signature"}:
            return self.sts_error(400, "InvalidParameter", "a parameter is in the address that belongs in the body")
        if not re.fullmatch(r"[A-Za-z0-9._@-]{2,64}", one("RoleSessionName")):
            return self.sts_error(400, "InvalidParameter.RoleSessionName", "The parameter RoleSessionName is wrong")
        if not 900 <= int(one("DurationSeconds") or "3600") <= 43200:
            return self.sts_error(400, "InvalidParameter.DurationSeconds", "DurationSeconds is out of range")
        if one("OIDCProviderArn") != conf.get("provider"):
            return self.sts_error(404, "EntityNotExist.OIDCProvider", "The specified OIDC provider does not exist")
        if one("RoleArn") != conf.get("role"):
            return self.sts_error(404, "EntityNotExist.Role", "The specified Role not exists")
        jwt = one("OIDCToken")
        if not STATE["jwt"] or jwt != STATE["jwt"]:
            return self.sts_error(400, "AuthenticationFail.OIDCToken.Invalid", "The OIDC token is not one this "
                                  "provider issued")
        claims = json.loads(base64.urlsafe_b64decode(jwt.split(".")[1] + "=="))
        if claims.get("aud") != "sts.aliyuncs.com":
            return self.sts_error(400, "AuthenticationFail.OIDCToken.Invalid", "The audience of the OIDC token is "
                                  "not a client ID of the provider")
        STATE["creds"] = {"id": "STS." + b64(os.urandom(18)).replace("-", "a").replace("_", "b"),
                          "secret": b64(os.urandom(30)).replace("-", "c").replace("_", "d"),
                          "token": "CAIS" + base64.b64encode(os.urandom(600)).decode(), "jwt": jwt}
        with open(STATE["creds_file"], "w", encoding="utf-8") as handle:
            json.dump(STATE["creds"], handle)
        expiration = conf.get("expiration")
        if expiration is None:
            expiration = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() + conf.get("expires_in", 3600)))
        return self.send(200, json.dumps({
            "RequestId": "00000000-0000-0000-0000-000000000000",
            "OIDCTokenInfo": {"Subject": claims.get("sub"), "Issuer": claims.get("iss"), "ClientIds": claims.get("aud")},
            "AssumedRoleUser": {"Arn": conf.get("role") + "/" + one("RoleSessionName"), "AssumedRoleId": "3"},
            "Credentials": {"SecurityToken": STATE["creds"]["token"], "Expiration": expiration,
                            "AccessKeySecret": STATE["creds"]["secret"], "AccessKeyId": STATE["creds"]["id"]}}),
            "application/json;charset=utf-8")

    def gate(self, conf, raw_path, raw_query):
        """True when the signature, the key and the token are right, else False after an answer."""
        creds = STATE["creds"]
        got = re.fullmatch(r"OSS4-HMAC-SHA256 Credential=([^/,]+)/(\d{8})/([a-z0-9-]+)/oss/aliyun_v4_request"
                           r"(?:,AdditionalHeaders=([a-z0-9;-]+))?,Signature=([0-9a-f]{64})",
                           self.headers.get("authorization") or "")
        if not creds or not got or got.group(1) != creds["id"]:
            self.send(403, xml_error("InvalidAccessKeyId", "The OSS Access Key Id you provided does not exist in "
                                     "our records."))
            return False
        if self.headers.get("x-oss-security-token") != creds["token"]:
            self.send(403, xml_error("InvalidSecurityToken", "The security token you provided is invalid."))
            return False
        stamp = self.headers.get("x-oss-date") or ""
        try:
            sent = calendar.timegm(time.strptime(stamp, "%Y%m%dT%H%M%SZ"))
        except ValueError:
            sent = 0
        if abs(time.time() - sent) > 900 or got.group(2) != stamp[:8]:
            self.send(403, xml_error("RequestTimeTooSkewed", "The difference between the request time and the "
                                     "current time is too large."))
            return False
        if got.group(3) != conf.get("region") or self.headers.get("x-oss-content-sha256") != "UNSIGNED-PAYLOAD":
            self.send(400, xml_error("InvalidArgument", "the credential scope or x-oss-content-sha256"))
            return False
        extra = [h for h in (got.group(4) or "").split(";") if h]
        pairs = []
        for item in raw_query.split("&") if raw_query else []:
            key, _, value = item.partition("=")
            pairs.append((rfc3986(urllib.parse.unquote(key)), rfc3986(urllib.parse.unquote(value))))
        query = "&".join(f"{k}={v}" if v else k for k, v in sorted(pairs))
        names = sorted({k.lower() for k in self.headers if k.lower().startswith("x-oss-")
                        or k.lower() in ("content-type", "content-md5")} | set(extra))
        heads = "".join(f"{n}:{self.headers.get(n, '').strip()}\n" for n in names)
        uri = "/" + conf.get("bucket", "") + rfc3986(urllib.parse.unquote(raw_path), keep="/")
        request = f"{self.command}\n{uri}\n{query}\n{heads}\n{';'.join(extra)}\nUNSIGNED-PAYLOAD"
        scope = f"{stamp[:8]}/{conf.get('region')}/oss/aliyun_v4_request"
        to_sign = f"OSS4-HMAC-SHA256\n{stamp}\n{scope}\n{hashlib.sha256(request.encode()).hexdigest()}"
        key = ("aliyun_v4" + creds["secret"]).encode()
        for part in (stamp[:8], conf.get("region"), "oss", "aliyun_v4_request"):
            key = hmac.new(key, part.encode(), hashlib.sha256).digest()
        if not hmac.compare_digest(hmac.new(key, to_sign.encode(), hashlib.sha256).hexdigest(), got.group(5)):
            self.send(403, xml_error("SignatureDoesNotMatch", "The request signature we calculated does not match "
                                     "the signature you provided."))
            return False
        return True

    def on_put(self, conf, path, query, raw_query, body):
        if not self.gate(conf, self.path.partition("?")[0], raw_query):
            return None
        self.store("put", path, body)
        return self.send(conf.get("put_status", 200), "", headers=[("etag", '"stand-in"')])

    def on_delete(self, conf, path, query, raw_query, body):
        if not self.gate(conf, self.path.partition("?")[0], raw_query):
            return None
        self.store("delete", path, body)
        return self.send(conf.get("delete_status", 204))

    def on_list(self, conf, path, query, raw_query, body):
        if not self.gate(conf, "/", raw_query):
            return None
        prefix = (query.get("prefix") or [""])[0]
        token = (query.get("continuation-token") or [""])[0]
        try:
            start = base64.urlsafe_b64decode(token.encode("ascii")).decode() if token else ""
        except (ValueError, UnicodeError):
            return self.send(400, xml_error("InvalidArgument", "The continuation-token is not valid."))
        asked = int((query.get("max-keys") or ["100"])[0])
        if not 1 <= asked <= 1000:
            return self.send(400, xml_error("InvalidArgument", "max-keys"))
        encode = (query.get("encoding-type") or [""])[0] == "url" and not conf.get("list_plain")
        size = int(conf.get("page_size", asked))
        keys = sorted(k for k in STATE["objects"] if k.startswith(prefix) and k > start and k != conf.get("list_skip"))
        page, more = keys[:size], len(keys) > size
        if conf.get("list_extra"):
            page = page + [conf["list_extra"]]

        def shown(text):
            return urllib.parse.quote(text, safe="/") if encode else escape(text)

        out = ['<?xml version="1.0" encoding="UTF-8"?>\n<ListBucketResult>',
               f"<Name>{escape(conf.get('bucket', ''))}</Name><Prefix>{shown(prefix)}</Prefix>",
               f"<MaxKeys>{asked}</MaxKeys>"]
        if encode:
            out.append("<EncodingType>url</EncodingType>")
        if conf.get("list_loop"):
            out.append("<IsTruncated>true</IsTruncated>")
            out.append(f"<NextContinuationToken>{shown(token or base64.urlsafe_b64encode(b'again').decode())}</NextContinuationToken>")
        elif not conf.get("list_cut"):
            out.append(f"<IsTruncated>{'true' if more else 'false'}</IsTruncated>")
            if more:
                nxt = base64.urlsafe_b64encode(page[size - 1].encode()).decode()
                out.append(f"<NextContinuationToken>{shown(nxt)}</NextContinuationToken>")
        out.append(f"<KeyCount>{len(page)}</KeyCount>")
        for key in page:
            # The fields OSS lists for an object.
            out.append(f"<Contents><Key>{shown(key)}</Key><LastModified>2026-01-01T00:00:00.000Z</LastModified>"
                       '<ETag>"5B3C1A2E053D763E1B002CC607C5A0FE1****"</ETag><Type>Normal</Type><Size>1</Size>'
                       "<StorageClass>Standard</StorageClass><RestoreInfo>ongoing-request=\"false\"</RestoreInfo>"
                       "</Contents>")
        out.append("</ListBucketResult>")
        return self.send(200, "".join(out))

    do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = do_HEAD = answer


def objects():
    """For the test: the bucket as it is now."""
    with LOCK:
        load_conf()
        return dict(STATE["objects"])


class Dump(http.server.BaseHTTPRequestHandler):
    """GET /: the bucket as JSON. The test's own door, not a service."""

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
        print("usage: alicloud_api_stub.py PORT_FILE LOG_FILE CONF_FILE CREDS_FILE", file=sys.stderr)
        return 2
    STATE["log"], STATE["conf"], STATE["creds_file"] = argv[2], argv[3], argv[4]
    ports = []
    for name in ("oidc", "sts", "oss", "dump"):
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
