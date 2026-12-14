#!/usr/bin/env python3
"""Post one run status to a Slack incoming webhook or a generic JSON webhook.

    env WEBHOOK_URL=... NOTIFY_STATUS=... /usr/bin/python3 -I notify_webhook.py send
    env NOTIFY_STATUS=... /usr/bin/python3 -I notify_webhook.py body

send  Checks the settings, then POSTs the body to WEBHOOK_URL once.
body  Checks the settings and prints the body; WEBHOOK_URL is not read and
      nothing is contacted.

Read from the environment:

    WEBHOOK_URL      the webhook; removed from the environment at once
    NOTIFY_STATUS    success, failure or cancelled
    NOTIFY_FORMAT    slack (default) or generic
    NOTIFY_CHANNEL   optional: #name or @name, sent as `channel`
    NOTIFY_MESSAGE   optional text, at most 2000 characters
    NOTIFY_REPO, NOTIFY_REF, NOTIFY_SHA, NOTIFY_WORKFLOW, NOTIFY_RUN_URL
                     the run, from the workflow's github context

slack    the host is hooks.slack.com, https, no port, path /services/...
generic  any https host with public addresses only: an ASCII host name
         or IPv4 address, an optional port, no user part, no fragment

Plain http is taken for 127.0.0.1 only, where the tests run a stand-in.
Otherwise the host is resolved once, every address it gives must be public
(no loopback, private, link-local such as 169.254.169.254, shared, reserved
or multicast range), and the request goes to that checked address, so a
second lookup cannot point it elsewhere.

The body is built with json.dumps, so no value can change its shape. For
Slack, `&`, `<` and `>` in each value are escaped, so a branch name or a
message cannot add a link or a mention. Control characters other than a
newline or a tab, C1 controls, bidi overrides and zero-width characters
included, become `?`.

TLS is verified, a redirect is an error and never followed, the body and
the answer are capped. Only a 429 is tried again, after its Retry-After. The
webhook URL, its path and each long path or query part are blanked in every
message, so the URL never reaches a log.

Prints sent=true once the webhook answers 2xx. Exit 0 sent, 1 refused or
failed, 2 usage. Python standard library only; runs on the macOS system
Python (3.9).
"""
import http.client
import ipaddress
import json
import os
import re
import socket
import ssl
import sys
import time
import unicodedata
import urllib.parse

AGENT = "ci-helpers-notify"
SLACK_HOST = "hooks.slack.com"
STATUSES = ("success", "failure", "cancelled")
FORMATS = ("slack", "generic")
EMOJI = {"success": ":white_check_mark:", "failure": ":x:", "cancelled": ":warning:"}
TIMEOUT = 30            # one request
RATE_WAITS = 3          # times a 429 is waited out
LIMIT = 64 * 1024       # of an answer that is read
MAX_BODY = 32 * 1024    # of the body that is sent: 2000 characters of 12 bytes each fit
MAX_MESSAGE = 2000
NETLOC_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9.-]{0,252}(:[0-9]{1,5})?", re.ASCII)
PATH_RE = re.compile(r"(/[A-Za-z0-9._~%+=-]*)*", re.ASCII)
QUERY_RE = re.compile(r"[A-Za-z0-9._~%+=&-]*", re.ASCII)
SLACK_PATH_RE = re.compile(r"/services(/[A-Za-z0-9_-]{1,100}){2,4}", re.ASCII)
CHANNEL_RE = re.compile(r"[#@][a-z0-9._-]{1,80}", re.ASCII)
REPO_RE = re.compile(r"[A-Za-z0-9-]{1,39}/[A-Za-z0-9._-]{1,100}", re.ASCII)
SHA_RE = re.compile(r"[0-9a-f]{40}|[0-9a-f]{64}", re.ASCII)
RUN_URL_RE = re.compile(r"https://[A-Za-z0-9][A-Za-z0-9.-]{0,252}/[A-Za-z0-9-]{1,39}/[A-Za-z0-9._-]{1,100}"
                        r"/actions/runs/[0-9]{1,20}(/attempts/[0-9]{1,5})?", re.ASCII)

secrets = []


class Failed(Exception):
    pass


def note(msg):
    print(msg, file=sys.stderr, flush=True)


def blank(text, values):
    """text with every value blanked, longest first, in each form a server
    may echo it: each character other than A-Z, a-z, 0-9 raw, percent-encoded
    in either hex case, JSON-escaped, or "+" for a space. A 401 to a form can
    hold key=S3cr%2Bt%2f, which a plain replace misses.
    """
    alts = []
    for value in sorted({v for v in values if v}, key=len, reverse=True):
        parts = []
        for c in value:
            if c.isascii() and c.isalnum():
                parts.append(c)
                continue
            forms = [re.escape(c), "".join(f"%(?i:{b:02x})" for b in c.encode())]
            if ord(c) < 0x10000:
                forms.append(f"\\\\u(?i:{ord(c):04x})")
            if c in '/"\\':
                forms.append("\\\\" + re.escape(c))
            if c == " ":
                forms.append("\\+")
            parts.append("(?:" + "|".join(forms) + ")")
        alts.append("".join(parts))
    return re.sub("|".join(alts), "***", text) if alts else text


def clean(text):
    """Text for a message: no part of the URL, printable ASCII, cut short."""
    text = blank(str(text), secrets)
    return re.sub(r"[^\x20-\x7e]", "?", text)[:300]


def target(url, fmt):
    """(plain, host, port, path) of a checked webhook URL."""
    try:
        parts = urllib.parse.urlsplit(url)
        port = parts.port
    except ValueError:
        raise Failed("the webhook URL is not a URL")
    plain = parts.scheme == "http" and parts.hostname == "127.0.0.1"
    if (parts.scheme != "https" and not plain) or not parts.hostname or parts.fragment \
            or parts.username or parts.password or "@" in parts.netloc \
            or not NETLOC_RE.fullmatch(parts.netloc) or port == 0 \
            or not PATH_RE.fullmatch(parts.path) or not QUERY_RE.fullmatch(parts.query) \
            or any(seg in (".", "..") for seg in parts.path.split("/")):
        raise Failed("the webhook URL is not https://<host>[:<port>]/<path> (an ASCII host name or IPv4 address; "
                     "no user, fragment or '..')")
    if fmt == "slack" and not plain:
        if parts.netloc != SLACK_HOST or parts.query or not SLACK_PATH_RE.fullmatch(parts.path):
            raise Failed(f"format slack takes https://{SLACK_HOST}/services/... only; use format generic for "
                         "another host")
    path = (parts.path or "/") + (f"?{parts.query}" if parts.query else "")
    return plain, parts.hostname, port, path


def text_of(value, limit):
    """value with control characters other than newline and tab as '?', cut to
    limit. Every format character (Cf: bidi overrides, zero-width, tag
    characters) and line separator counts too: U+202E can make a message read
    backwards in Slack."""
    return "".join(c if c in "\n\t" or unicodedata.category(c) not in ("Cc", "Cf", "Zl", "Zp") else "?"
                   for c in value)[:limit]


def mrkdwn(value):
    """value for Slack mrkdwn: &, < and > escaped, so it cannot link or mention."""
    return value.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")


def settings(env):
    status = env.get("NOTIFY_STATUS", "")
    if status not in STATUSES:
        raise Failed("status must be success, failure or cancelled")
    fmt = env.get("NOTIFY_FORMAT", "") or "slack"
    if fmt not in FORMATS:
        raise Failed("format must be slack or generic")
    channel = env.get("NOTIFY_CHANNEL", "")
    if channel and not CHANNEL_RE.fullmatch(channel):
        raise Failed("channel is not #name or @name (lower-case letters, digits and '._-', at most 80)")
    message = env.get("NOTIFY_MESSAGE", "")
    if len(message) > MAX_MESSAGE:
        raise Failed(f"message is over {MAX_MESSAGE} characters")
    repo = env.get("NOTIFY_REPO", "")
    if not REPO_RE.fullmatch(repo):
        raise Failed("the repository is not <owner>/<name>")
    sha = env.get("NOTIFY_SHA", "")
    if not SHA_RE.fullmatch(sha):
        raise Failed("the commit is not a full SHA")
    run_url = env.get("NOTIFY_RUN_URL", "")
    if not RUN_URL_RE.fullmatch(run_url):
        raise Failed("the run URL is not https://<host>/<owner>/<repo>/actions/runs/<id>")
    return {"status": status, "format": fmt, "channel": channel, "message": text_of(message, MAX_MESSAGE),
            "repo": repo, "ref": text_of(env.get("NOTIFY_REF", ""), 255), "sha": sha,
            "workflow": text_of(env.get("NOTIFY_WORKFLOW", ""), 255), "run_url": run_url}


def body(conf):
    """The JSON body, as bytes."""
    if conf["format"] == "generic":
        doc = {"status": conf["status"], "repository": conf["repo"], "ref": conf["ref"], "sha": conf["sha"],
               "workflow": conf["workflow"], "run_url": conf["run_url"], "message": conf["message"]}
    else:
        line = (f"{EMOJI[conf['status']]} *{conf['status']}*: {mrkdwn(conf['workflow'])} in "
                f"{mrkdwn(conf['repo'])} on `{mrkdwn(conf['ref'])}` at `{conf['sha'][:12]}` "
                f"(<{conf['run_url']}|run>)")
        if conf["message"]:
            line += "\n" + mrkdwn(conf["message"])
        doc = {"text": line}
    if conf["channel"]:
        doc["channel"] = conf["channel"]
    data = json.dumps(doc, ensure_ascii=True, sort_keys=True).encode("ascii")
    if len(data) > MAX_BODY:
        raise Failed(f"the body is over {MAX_BODY} bytes")
    return data


def public_address(host, port):
    """The one address the request goes to: host resolved once, refused
    unless every address is public. A host name, a decimal IPv4 address or
    a name like localhost all resolve here, so each form meets one check."""
    try:
        found = socket.getaddrinfo(host, port, type=socket.SOCK_STREAM)
    except (OSError, UnicodeError):
        raise Failed("the webhook host does not resolve")
    addrs = []
    for *_, sockaddr in found:
        ip = ipaddress.ip_address(sockaddr[0].split("%")[0])
        if not ip.is_global or ip.is_multicast or ip.is_reserved or ip.is_link_local:
            raise Failed("the webhook host resolves to a loopback, private, link-local or reserved "
                         "address; only a public address is taken")
        addrs.append(sockaddr[0])
    if not addrs:
        raise Failed("the webhook host does not resolve")
    return addrs[0]


class PinnedHTTPS(http.client.HTTPSConnection):
    """HTTPS to a checked address, with the host name kept for SNI and the
    certificate check."""

    def __init__(self, host, port, addr, **kw):
        super().__init__(host, port, **kw)
        self.addr = addr

    def connect(self):
        sock = socket.create_connection((self.addr, self.port), self.timeout)
        self.sock = self._context.wrap_socket(sock, server_hostname=self.host)


def connect(plain, host, port, addr):
    if plain:
        return http.client.HTTPConnection(host, port, timeout=TIMEOUT)
    return PinnedHTTPS(host, port, addr, timeout=TIMEOUT, context=ssl.create_default_context())


def number(text):
    return int(text) if re.fullmatch(r"[0-9]{1,18}", text) else None


def post(where, data):
    """POST data once, and again only after a 429."""
    plain, host, port, path = where
    port = port or (80 if plain else 443)
    addr = None if plain else public_address(host, port)
    limited = 0
    while True:
        conn = connect(plain, host, port, addr)
        try:
            conn.request("POST", path, body=data, headers={
                "User-Agent": AGENT, "Content-Type": "application/json", "Content-Length": str(len(data))})
            answer = conn.getresponse()
            reply = answer.read(LIMIT + 1)
            status, retry = answer.status, answer.getheader("Retry-After") or ""
        except (OSError, http.client.HTTPException) as exc:
            raise Failed(f"the webhook gave no answer ({clean(type(exc).__name__)}: {clean(exc)})")
        finally:
            conn.close()
        if len(reply) > LIMIT:
            raise Failed(f"the webhook answered with more than {LIMIT} bytes")
        if 300 <= status < 400:
            raise Failed(f"the webhook answered a redirect ({status}); it is not followed")
        if status == 429:
            limited += 1
            if limited > RATE_WAITS:
                raise Failed("the webhook still answers 429 (rate limited)")
            wait = number(retry)
            wait = 5 if wait is None else min(wait, 30)
            note(f"the webhook answered 429 (rate limited), waiting {wait} s")
            time.sleep(wait)
            continue
        if not 200 <= status < 300:
            said = clean(reply.decode("utf-8", "replace")).strip()
            raise Failed(f"the webhook answered {status}" + (f": {said}" if said else ""))
        return status


def scrub_parts(url):
    """The URL and the parts of it a server may echo on their own."""
    try:
        parts = urllib.parse.urlsplit(url)
    except ValueError:
        return [url]
    found = [url, parts.path, parts.query, parts.path + ("?" + parts.query if parts.query else "")]
    for piece in re.split(r"[/?&=]", parts.path + "&" + parts.query):
        if len(piece) >= 6:
            found.append(piece)
    return found


def main(argv):
    if len(argv) != 2 or argv[1] not in ("send", "body"):
        print("usage: notify_webhook.py send|body (settings in the environment)", file=sys.stderr)
        return 2
    url = os.environ.pop("WEBHOOK_URL", "")
    try:
        if url:
            secrets.extend(scrub_parts(url))
        conf = settings(os.environ)
        data = body(conf)
        if argv[1] == "body":
            print(data.decode("ascii"))
            return 0
        if not url:
            raise Failed("there is no webhook URL")
        where = target(url, conf["format"])
        status = post(where, data)
        note(f"the webhook took the {conf['status']} notification ({status}).")
        print("sent=true", flush=True)
        return 0
    except Failed as exc:
        print(f"::error::notify_webhook: {clean(exc)}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
