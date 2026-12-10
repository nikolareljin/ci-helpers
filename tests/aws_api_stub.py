#!/usr/bin/env python3
"""A stand-in for GitHub's OIDC provider, STS, S3 and CloudFront on 127.0.0.1,
for tests/aws_deploy_verdicts.sh.

    python3 tests/aws_api_stub.py PORT_FILE LOG_FILE CONF_FILE CREDS_FILE

Listens on five free ports, one per service and one for the test, and
writes them to PORT_FILE as `oidc sts s3 cloudfront dump`. A GET on the
last answers the bucket as JSON: {key: {sha256, type, size}}, and a GET of
/invalidations there the IDs of the invalidations made. A request that reaches the port of another
service is answered 404 and logged as kind `stray`. One JSON line per
request goes to LOG_FILE: the service, the kind, the method, the path, the
headers and the body (text for a form, JSON or XML body, its length and
sha256 for anything else).

    oidc        GET  /token?...&audience=<aud>   {"value": <JWT>} for the
                                                 right bearer token
    sts         POST /                           AssumeRoleWithWebIdentity:
                                                 credentials for that JWT
                                                 and the role in `role`
    s3          PUT    /<bucket>/<key>           stores the object
                GET    /<bucket>?list-type=2     the keys under a prefix
                DELETE /<bucket>/<key>           removes the object
    cloudfront  POST /2020-05-31/distribution/<id>/invalidation
                                                 a batch with a
                                                 CallerReference it has
                                                 seen is answered the
                                                 invalidation made then,
                                                 or 400 when the batch
                                                 differs

S3 and CloudFront check each request the way AWS does: Signature Version 4
recomputed from the request as it arrived, with the secret key STS handed
out, the session token, the region and service of the credential scope, a
time within 15 minutes, and for S3 the sha256 of the body against
x-amz-content-sha256. The credentials STS hands out are made per run and
written to CREDS_FILE for the test to search its output for.

CONF_FILE is JSON, read again for each request; the objects are reset when
it changes:

    request_token  the bearer token the OIDC endpoint accepts
    role           the role ARN STS hands credentials for
    bucket         the one bucket there is
    region         the region S3 is signed for (default us-east-1)
    distribution   the one distribution there is
    objects        keys the bucket holds at the start
    page_size      keys in one page of a listing (default 1000)
    fail           {kind: [status, times]}: answer that status for the first
                   `times` requests of that kind since CONF_FILE last changed.
                   [status, times, skip] takes `skip` requests first
    drop           {kind: times}: take the first `times` requests of that
                   kind as usual, then close the connection with no answer
    redirect       {kind: url}: answer 307 there
    deep           [kind, ...]: answer 200 with a body nested 100000 deep:
                   JSON for oidc, XML for the others
    list_extra     a key added to each page of a listing as it is
    list_cut       true: a page says it is truncated and names no next page
    audience       the `aud` to put in the JWT in place of the one asked for
    fail_code      the error code of a `fail` answer (default StandIn)
    echo           true: the message of a `fail` answer holds the session
                   token the request carried

Kinds: oidc, sts, put, list, delete, invalidate. Runs until it is killed.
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

LOCK = threading.Lock()
STATE = {"log": "", "conf": "", "creds_file": "", "last": None, "failed": {}, "objects": {}, "jwt": None, "creds": None, "count": 0,
         "invalidations": {}}
AUTH = re.compile(r"AWS4-HMAC-SHA256 Credential=([^/ ]+)/(\d{8})/([a-z0-9-]+)/([a-z0-9]+)/aws4_request, "
                  r"SignedHeaders=([a-z0-9;-]+), Signature=([0-9a-f]{64})")


def b64(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def xml_error(code, text):
    return f'<?xml version="1.0" encoding="UTF-8"?><Error><Code>{code}</Code><Message>{text}</Message></Error>'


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
        STATE["invalidations"] = {}
        STATE["objects"] = {key: {"sha256": "", "type": "", "size": 0} for key in conf.get("objects") or []}
    return conf


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    service = ""
    dropping = False

    def log_message(self, *args):
        pass

    def conf(self):
        return load_conf()

    def send(self, status, text="", ctype="application/xml", headers=()):
        if self.dropping:  # the request was taken; the connection ends with no answer
            self.close_connection = True
            return
        data = text.encode()
        self.send_response(status)
        self.send_header("content-type", ctype)
        self.send_header("content-length", str(len(data)))
        for key, value in headers:
            self.send_header(key, value)
        self.end_headers()
        self.wfile.write(data)

    def signed(self, body, conf, service):
        """None when the request is signed as AWS wants it, else the error to answer."""
        creds = STATE["creds"]
        got = AUTH.fullmatch(self.headers.get("authorization") or "")
        if not creds or not got:
            return "MissingAuthenticationToken"
        key_id, day, region, svc, names, signature = got.groups()
        want_region = "us-east-1" if service == "cloudfront" else conf.get("region", "us-east-1")
        if key_id != creds["id"]:
            return "InvalidAccessKeyId"
        if (region, svc) != (want_region, service):
            return "AuthorizationHeaderMalformed"
        if self.headers.get("x-amz-security-token") != creds["token"]:
            return "InvalidToken"
        names = names.split(";")
        for need in ("host", "x-amz-date", "x-amz-security-token") + (("x-amz-content-sha256",) if service == "s3" else ()):
            if need not in names:
                return "AccessDenied"
        amz_date = self.headers.get("x-amz-date") or ""
        try:
            sent = calendar.timegm(time.strptime(amz_date, "%Y%m%dT%H%M%SZ"))
        except ValueError:
            return "AccessDenied"
        if amz_date[:8] != day or abs(time.time() - sent) > 900:
            return "RequestTimeTooSkewed"
        payload = self.headers.get("x-amz-content-sha256") or hashlib.sha256(body).hexdigest()
        if payload != hashlib.sha256(body).hexdigest():
            return "XAmzContentSHA256Mismatch"
        path, _, raw = self.path.partition("?")
        pairs = sorted(tuple((item + "=").split("=")[:2]) for item in raw.split("&") if item)
        canonical = "\n".join([
            self.command, path, "&".join(f"{k}={v}" for k, v in pairs),
            "".join(f"{n}:{' '.join((self.headers.get(n) or '').split())}\n" for n in names),
            ";".join(names), payload])
        scope = f"{day}/{region}/{svc}/aws4_request"
        to_sign = "\n".join(["AWS4-HMAC-SHA256", amz_date, scope, hashlib.sha256(canonical.encode()).hexdigest()])
        step = ("AWS4" + creds["key"]).encode()
        for part in (day, region, svc, "aws4_request"):
            step = hmac.new(step, part.encode(), hashlib.sha256).digest()
        if not hmac.compare_digest(hmac.new(step, to_sign.encode(), hashlib.sha256).hexdigest(), signature):
            return "SignatureDoesNotMatch"
        return None

    def kind(self, path, query):
        if self.service == "oidc" and self.command == "GET" and path == "/token":
            return "oidc"
        if self.service == "sts" and self.command == "POST" and path == "/":
            return "sts"
        if self.service == "s3":
            if self.command == "PUT" and path.count("/") >= 2:
                return "put"
            if self.command == "GET" and path.count("/") == 1 and query.get("list-type") == ["2"]:
                return "list"
            if self.command == "DELETE" and path.count("/") >= 2:
                return "delete"
        if self.service == "cloudfront" and self.command == "POST" \
                and re.fullmatch(r"/2020-05-31/distribution/[^/]+/invalidation", path):
            return "invalidate"
        return "stray"

    def answer(self):
        length = int(self.headers.get("content-length") or 0)
        body = self.rfile.read(length) if length else b""
        raw_path, _, raw_query = self.path.partition("?")
        path = urllib.parse.unquote(raw_path)
        query = urllib.parse.parse_qs(raw_query, keep_blank_values=True)
        kind = self.kind(path, query)
        ctype = self.headers.get("content-type") or ""
        entry = {"service": self.service, "kind": kind, "method": self.command, "path": self.path,
                 "headers": {k.lower(): v for k, v in self.headers.items()}, "length": len(body),
                 "sha256": hashlib.sha256(body).hexdigest()}
        if kind in ("sts", "invalidate", "stray"):
            entry["body"] = body.decode("utf-8", "replace")
        self.dropping = False
        with LOCK:
            conf = self.conf()
            with open(STATE["log"], "a", encoding="utf-8") as log:
                log.write(json.dumps(entry) + "\n")
            if kind == "stray":
                return self.send(404, xml_error("NotFound", "the stand-in has no such call on this port"))
            if kind in (conf.get("redirect") or {}):
                return self.send(307, xml_error("TemporaryRedirect", "elsewhere"), headers=[("location", conf["redirect"][kind])])
            if kind in (conf.get("deep") or []):
                if kind == "oidc":
                    return self.send(200, "[" * 100000 + "]" * 100000, "application/json")
                return self.send(200, "<a>" * 100000 + "</a>" * 100000)
            status, times, skip = ((conf.get("fail") or {}).get(kind, [0, 0]) + [0])[:3]
            seen = STATE["failed"].get(f"seen {kind}", 0)
            STATE["failed"][f"seen {kind}"] = seen + 1
            if status and seen >= skip and STATE["failed"].get(kind, 0) < times:
                STATE["failed"][kind] = STATE["failed"].get(kind, 0) + 1
                text = f"the stand-in answers {status}"
                if conf.get("echo"):
                    text = f"{self.headers.get('x-amz-security-token')} is the session token of this request"
                return self.send(status, xml_error(conf.get("fail_code", "StandIn"), text))
            if STATE["failed"].get(f"drop {kind}", 0) < int((conf.get("drop") or {}).get(kind, 0)):
                STATE["failed"][f"drop {kind}"] = STATE["failed"].get(f"drop {kind}", 0) + 1
                self.dropping = True
            return getattr(self, f"on_{kind}")(conf, path, query, body, ctype)

    def on_oidc(self, conf, path, query, body, ctype):
        if (self.headers.get("authorization") or "").lower() != f"bearer {conf.get('request_token')}".lower():
            return self.send(401, json.dumps({"message": "Unauthorized"}), "application/json")
        claims = {"iss": "https://token.actions.githubusercontent.com", "sub": "repo:fixture/site:ref:refs/heads/main",
                  "aud": conf.get("audience") or (query.get("audience") or [""])[0], "exp": int(time.time()) + 300}
        STATE["jwt"] = ".".join([b64(b'{"alg":"RS256","typ":"JWT"}'), b64(json.dumps(claims).encode()),
                                 b64(os.urandom(48))])
        return self.send(200, json.dumps({"count": 1, "value": STATE["jwt"]}), "application/json")

    def on_sts(self, conf, path, query, body, ctype):
        form = urllib.parse.parse_qs(body.decode("utf-8", "replace"))

        def one(name):
            return (form.get(name) or [""])[0]

        if one("Action") != "AssumeRoleWithWebIdentity" or one("Version") != "2011-06-15":
            return self.send(400, xml_error("InvalidAction", "not AssumeRoleWithWebIdentity"))
        jwt = one("WebIdentityToken")
        if not STATE["jwt"] or jwt != STATE["jwt"]:
            return self.send(400, xml_error("InvalidIdentityToken", "the token is not one this provider issued"))
        claims = json.loads(base64.urlsafe_b64decode(jwt.split(".")[1] + "=="))
        if claims.get("aud") != "sts.amazonaws.com":
            return self.send(400, xml_error("InvalidIdentityToken", "Incorrect token audience"))
        if one("RoleArn") != conf.get("role"):
            return self.send(403, xml_error("AccessDenied", "Not authorized to perform sts:AssumeRoleWithWebIdentity"))
        if not re.fullmatch(r"[\w+=,.@-]{2,64}", one("RoleSessionName")) or not 900 <= int(one("DurationSeconds") or 0) <= 43200:
            return self.send(400, xml_error("ValidationError", "the session name or the duration"))
        STATE["count"] += 1
        STATE["creds"] = {"id": f"ASIASTANDIN{STATE['count']:09d}", "key": b64(os.urandom(30)),
                          "token": b64(os.urandom(120))}
        with open(STATE["creds_file"], "w", encoding="utf-8") as handle:
            json.dump(dict(STATE["creds"], jwt=jwt), handle)
        c = STATE["creds"]
        return self.send(200, (
            '<AssumeRoleWithWebIdentityResponse xmlns="https://sts.amazonaws.com/doc/2011-06-15/">'
            "<AssumeRoleWithWebIdentityResult><SubjectFromWebIdentityToken>repo:fixture/site:ref:refs/heads/main"
            "</SubjectFromWebIdentityToken><Audience>sts.amazonaws.com</Audience><Credentials>"
            f"<AccessKeyId>{c['id']}</AccessKeyId><SecretAccessKey>{c['key']}</SecretAccessKey>"
            f"<SessionToken>{c['token']}</SessionToken><Expiration>2099-01-01T00:00:00Z</Expiration>"
            "</Credentials></AssumeRoleWithWebIdentityResult></AssumeRoleWithWebIdentityResponse>"))

    def s3_gate(self, conf, path, body):
        """(bucket, key) when the request may go on, else None after an answer."""
        wrong = self.signed(body, conf, "s3")
        if wrong:
            self.send(403, xml_error(wrong, "the request is not signed as S3 wants it"))
            return None
        bucket, _, key = path[1:].partition("/")
        if bucket != conf.get("bucket"):
            self.send(404, xml_error("NoSuchBucket", "The specified bucket does not exist"))
            return None
        return bucket, key

    def on_put(self, conf, path, query, body, ctype):
        got = self.s3_gate(conf, path, body)
        if got is None:
            return None
        STATE["objects"][got[1]] = {"sha256": hashlib.sha256(body).hexdigest(), "type": ctype, "size": len(body)}
        return self.send(200, "", headers=[("etag", '"stand-in"')])

    def on_delete(self, conf, path, query, body, ctype):
        got = self.s3_gate(conf, path, body)
        if got is None:
            return None
        STATE["objects"].pop(got[1], None)
        return self.send(204)

    def on_list(self, conf, path, query, body, ctype):
        got = self.s3_gate(conf, path, body)
        if got is None:
            return None
        prefix = (query.get("prefix") or [""])[0]
        start = (query.get("continuation-token") or [""])[0]
        size = int(conf.get("page_size", 1000))
        keys = sorted(k for k in STATE["objects"] if k.startswith(prefix) and k > start)
        page, more = keys[:size], len(keys) > size
        if conf.get("list_extra"):
            page = page + [conf["list_extra"]]
        if query.get("encoding-type") == ["url"]:
            shown = [urllib.parse.quote_plus(k, safe="/") for k in page]
        else:
            shown = page
        out = ['<?xml version="1.0" encoding="UTF-8"?><ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">',
               f"<Name>{got[0]}</Name><Prefix>{prefix}</Prefix><KeyCount>{len(page)}</KeyCount><MaxKeys>{size}</MaxKeys>",
               f"<IsTruncated>{'true' if more or conf.get('list_cut') else 'false'}</IsTruncated>"]
        if more and not conf.get("list_cut"):
            out.append(f"<NextContinuationToken>{page[size - 1]}</NextContinuationToken>")
        out += [f"<Contents><Key>{k}</Key><Size>1</Size><StorageClass>STANDARD</StorageClass></Contents>" for k in shown]
        out.append("</ListBucketResult>")
        return self.send(200, "".join(out))

    def on_invalidate(self, conf, path, query, body, ctype):
        wrong = self.signed(body, conf, "cloudfront")
        if wrong:
            return self.send(403, xml_error(wrong, "the request is not signed as CloudFront wants it"))
        if path.split("/")[3] != conf.get("distribution"):
            return self.send(404, xml_error("NoSuchDistribution", "The specified distribution does not exist."))
        text = body.decode("utf-8", "replace")
        paths = re.findall(r"<Path>([^<]*)</Path>", text)
        quantity = re.search(r"<Quantity>(\d+)</Quantity>", text)
        if not paths or not quantity or int(quantity.group(1)) != len(paths) or "<CallerReference>" not in text:
            return self.send(400, xml_error("MalformedXML", "the batch is not an InvalidationBatch"))
        # As CloudFront: one invalidation for one CallerReference.
        reference = re.search(r"<CallerReference>([^<]+)</CallerReference>", text)
        if not reference:
            return self.send(400, xml_error("MalformedXML", "the batch is not an InvalidationBatch"))
        made = STATE["invalidations"].get(reference.group(1))
        if made is not None and made["batch"] != text:
            return self.send(400, xml_error("InvalidationBatchAlreadyExists", "another batch has this CallerReference"))
        if made is None:
            STATE["count"] += 1
            made = STATE["invalidations"][reference.group(1)] = {"batch": text, "id": f"ISTANDIN{STATE['count']:06d}"}
        return self.send(201, (
            '<?xml version="1.0"?><Invalidation xmlns="http://cloudfront.amazonaws.com/doc/2020-05-31/">'
            f"<Id>{made['id']}</Id><Status>InProgress</Status></Invalidation>"))

    do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = do_HEAD = answer


def objects():
    """For the test: the bucket as it is now."""
    with LOCK:
        load_conf()
        return dict(STATE["objects"])


def invalidations():
    """For the test: the IDs of the invalidations made."""
    with LOCK:
        load_conf()
        return sorted(made["id"] for made in STATE["invalidations"].values())


class Dump(http.server.BaseHTTPRequestHandler):
    """GET /: the bucket as JSON; GET /invalidations: their IDs. The test's own door, not a service."""

    def log_message(self, *args):
        pass

    def do_GET(self):
        data = json.dumps(invalidations() if self.path == "/invalidations" else objects(), sort_keys=True).encode()
        self.send_response(200)
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


def main(argv):
    if len(argv) != 5:
        print("usage: aws_api_stub.py PORT_FILE LOG_FILE CONF_FILE CREDS_FILE", file=sys.stderr)
        return 2
    STATE["log"], STATE["conf"], STATE["creds_file"] = argv[2], argv[3], argv[4]
    ports = []
    for name in ("oidc", "sts", "s3", "cloudfront", "dump"):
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
