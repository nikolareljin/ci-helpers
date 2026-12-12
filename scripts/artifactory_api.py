#!/usr/bin/env python3
"""Upload a directory of files to an Artifactory repository, and check one first.

    /usr/bin/python3 -I artifactory_api.py manifest PAYLOAD_DIR MAX_BYTES
    /usr/bin/python3 -I artifactory_api.py check NAME=value ...
    /usr/bin/python3 -I artifactory_api.py exists NAME=value ...
    env ARTIFACTORY_TOKEN=... /usr/bin/python3 -I artifactory_api.py publish NAME=value ...

    NAME is base, repo, target, payload, manifest, max, overwrite, build,
    build_name, build_number and build_url; each is given once. build is
    true or false; the build_* values are read only when it is true.

manifest  The files of PAYLOAD_DIR, one `<sha256>  <name>` line each,
          sorted, on stdout. Refused: anything but regular files directly
          in PAYLOAD_DIR, no file, a name Artifactory would read as a path
          or a matrix parameter, and a file over MAX_BYTES.
check     The settings (the base URL, the repository, the target path) and
          the payload against the manifest: the same names, the same
          sha256 for each. Nothing is contacted.
exists    The checks, then GET <base>/api/storage/<repo>/<target>/<name>
          for each file, with no credential. Prints existing=<n>, or
          credential=needed when Artifactory answers 401 or 403.
publish   The checks, then with the credential:

    GET <base>/api/storage/<repo>/<path>   each file: refused when one
                                           exists, unless overwrite=true
    PUT <base>/<repo>/<path>               X-Checksum-Deploy: true and the
                                           sha256 and sha1, no body; on 404
                                           (the content is not stored yet)
                                           the file, with the same headers,
                                           which Artifactory checks
    GET <base>/api/storage/<repo>/<path>   the read-back: the sha256, sha1
                                           and size must be the file's
    PUT <base>/api/build                   with build=true, after every file
                                           is uploaded and read back: the
                                           build-info JSON (build_name,
                                           build_number, build_url, and each
                                           file with its sha256 and sha1)

No JFrog CLI: the Python standard library only. This process reads the
files under the payload and the manifest and nothing else of the runner: no
~/.jfrog, no JFROG_* variable, no proxy setting. It starts no other program.

The credential is ARTIFACTORY_TOKEN (sent as a bearer token), or
ARTIFACTORY_USER and ARTIFACTORY_PASSWORD (basic auth), read from the
environment and removed from it at once. It goes to the host of `base`
only (an ASCII host name or IPv4 address: a look-alike Unicode host is
refused): TLS is verified, and a redirect is an error, never followed. Plain
http is taken for 127.0.0.1 only, where the tests run a stand-in. Nothing
secret is printed: a message of the server is cut to printable ASCII and
the credential is blanked in it.

Only a 429 is tried again, after its Retry-After. A write (any PUT) that
gets no answer, a 5xx, a redirect or an answer that is not JSON (or, for
the build-info, not an empty 200, 201 or 204) is not sent again: Artifactory may have
taken it. The message says so and unsure=upload or unsure=build-info is
printed.

Prints uploaded=<n>, the files Artifactory answered for, also when the
publish fails; state=uploaded once every file is read back; build_info=true
once the build-info is taken; then state=done on stdout; progress goes to
stderr. Exit 0 done, 1 refused or failed, 2 usage.
Runs on the macOS system Python (3.9).
"""
import base64
import hashlib
import http.client
import json
import os
import re
import ssl
import stat
import sys
import time
import urllib.parse

AGENT = "ci-helpers-artifactory-publish"
NAME_RE = re.compile(r"[A-Za-z0-9_][A-Za-z0-9._+~-]{0,199}")
REPO_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,63}")
SHA256_RE = re.compile(r"[0-9a-f]{64}")
SHA1_RE = re.compile(r"[0-9a-f]{40}")
TIMEOUT = 120           # one request
RATE_WAITS = 6          # times one request waits out a 429
LIMIT = 1 << 20         # of an answer that is read
MAX_FILES = 1000
# The digest Artifactory takes in X-Checksum-Sha1 next to the sha256. It is
# the API's choice; the sha256 is what is checked.
SECOND_DIGEST = "sha1"
KEYS = ("base", "repo", "target", "payload", "manifest", "max", "overwrite", "build", "build_name", "build_number",
        "build_url")
NETLOC_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9.-]{0,252}(:[0-9]{1,5})?", re.ASCII)
# The run URL in the build-info: https, an ASCII host, a plain path.
BUILD_URL_RE = re.compile(r"https://[A-Za-z0-9][A-Za-z0-9.-]{0,252}(:[0-9]{1,5})?(/[A-Za-z0-9._~-]+)*/?", re.ASCII)
BUILD_INFO_VERSION = "1.0.1"
# A build name or number: it goes in the JSON body, never a path, so it may
# start with '.' (a repository named .github), but is not '.' or '..'.
BUILD_NAME_RE = re.compile(r"[A-Za-z0-9._][A-Za-z0-9._+~-]{0,199}", re.ASCII)

secrets = []


class Failed(Exception):
    pass


class Unsure(Failed):
    """A write got no clear answer: Artifactory may have taken it."""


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
    """Text of the server for a message: no credential, printable ASCII, cut short."""
    text = str(text)
    text = blank(text, secrets)
    return re.sub(r"[^\x20-\x7e]", "?", text)[:300]


def open_file(path):
    """A regular file of the payload, opened for reading; never through a symlink."""
    fd = os.open(path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
    if not stat.S_ISREG(os.fstat(fd).st_mode):
        os.close(fd)
        raise OSError("not a regular file")
    return os.fdopen(fd, "rb")


def digests(path, limit):
    """(sha256, sha1, size) of one file; a file over limit is refused before it is read."""
    sha256 = hashlib.sha256()
    sha1 = hashlib.new(SECOND_DIGEST)
    size = 0
    with open_file(path) as handle:
        whole = os.fstat(handle.fileno()).st_size
        if whole > limit:
            raise Failed(f"'{os.path.basename(path)}' is {whole} bytes, over max_file_bytes ({limit})")
        for block in iter(lambda: handle.read(1 << 20), b""):
            sha256.update(block)
            sha1.update(block)
            size += len(block)
    return sha256.hexdigest(), sha1.hexdigest(), size


def scan(payload, limit):
    """{name: (sha256, sha1, size)} for the files directly in payload."""
    if os.path.islink(payload) or not os.path.isdir(payload):
        raise Failed("the payload is not a directory")
    files = {}
    top = next(os.walk(payload, followlinks=False), (payload, [], []))
    if top[1]:
        raise Failed(f"'{clean(sorted(top[1])[0])}' is a folder; the payload holds files only")
    for name in sorted(top[2]):
        if not NAME_RE.fullmatch(name) or name in (".", ".."):
            raise Failed(f"'{clean(name)}' is not a file name this workflow uploads: letters, digits and "
                         "'._+~-', starting with a letter, a digit or '_'")
        try:
            files[name] = digests(os.path.join(payload, name), limit)
        except OSError:
            raise Failed(f"'{clean(name)}' is not a regular file that can be read")
        if files[name][2] > limit:
            raise Failed(f"'{name}' is {files[name][2]} bytes, over max_file_bytes ({limit})")
    if not files:
        raise Failed("there is no file to upload")
    if len(files) > MAX_FILES:
        raise Failed(f"{len(files)} files; this workflow uploads {MAX_FILES} at most")
    return files


def number(text):
    """A whole number written in 0-9 only, else 0."""
    return int(text) if re.fullmatch(r"[0-9]{1,18}", text) else 0


def parse_json(data):
    """The JSON of an answer, or None; a nesting too deep for the parser is not JSON."""
    try:
        return json.loads(data.decode("utf-8")) if data.strip() else None
    except (ValueError, UnicodeDecodeError, RecursionError):
        return None


def read_manifest(path):
    try:
        with open_file(path) as handle:
            data = handle.read(LIMIT + 1)
    except OSError:
        raise Failed("the manifest is not a regular file that can be read")
    if len(data) > LIMIT:
        raise Failed("the manifest is too long")
    listed = {}
    for line in data.decode("ascii", "replace").splitlines():
        m = re.fullmatch(r"([0-9a-f]{64})  (\S+)", line)
        if not m or m.group(2) in listed:
            raise Failed("the manifest is not one '<sha256>  <name>' line per file")
        listed[m.group(2)] = m.group(1)
    return listed


def settings(args):
    """The checked settings: base (scheme, host, port, path), repo, target, limit, overwrite."""
    base = args["base"]
    try:
        parts = urllib.parse.urlsplit(base)
        port = parts.port
    except ValueError:
        raise Failed("artifactory_url is not https://<host>[/<path>]")
    plain = parts.scheme == "http" and parts.hostname == "127.0.0.1"
    if (parts.scheme != "https" and not plain) or not parts.hostname or parts.query or parts.fragment \
            or parts.username or parts.password or "@" in parts.netloc \
            or not NETLOC_RE.fullmatch(parts.netloc) \
            or not re.fullmatch(r"(/[A-Za-z0-9._~-]+)*/?", parts.path) \
            or any(seg in (".", "..") for seg in parts.path.split("/")):
        raise Failed("artifactory_url is not https://<host>[/<path>] (an ASCII host name or IPv4 address; no "
                     "user, query, fragment or '..')")
    repo = args["repo"]
    if not REPO_RE.fullmatch(repo):
        raise Failed("repository is not an Artifactory repository key (letters, digits, '._-')")
    target = args["target"].strip("/")
    segments = target.split("/") if target else []
    if any(not NAME_RE.fullmatch(seg) for seg in segments):
        raise Failed("target_path holds a segment that is empty, '.', '..', or has a character other than "
                     "letters, digits and '._+~-'")
    limit = number(args["max"])
    if limit < 1:
        raise Failed("max_file_bytes is not a positive number")
    if args["overwrite"] not in ("true", "false"):
        raise Failed("allow_overwrite must be true or false")
    if args["build"] not in ("true", "false"):
        raise Failed("build_info must be true or false")
    build = None
    if args["build"] == "true":
        if not BUILD_NAME_RE.fullmatch(args["build_name"]) or args["build_name"] in (".", ".."):
            raise Failed("build_name is empty, '.' or '..', over 200 characters, or has a character other than letters, digits and '._+~-'")
        if not BUILD_NAME_RE.fullmatch(args["build_number"]) or args["build_number"] in (".", ".."):
            raise Failed("build_number is empty, '.' or '..', over 200 characters, or has a character other than letters, digits and '._+~-'")
        if len(args["build_url"]) > 500 or not BUILD_URL_RE.fullmatch(args["build_url"]):
            raise Failed("the build URL is not https://<host>/<path> (an ASCII host name, a plain path)")
        build = {"name": args["build_name"], "number": args["build_number"], "url": args["build_url"]}
    return {"build": build, "plain": plain, "host": parts.hostname, "port": port, "netloc": parts.netloc,
            "path": parts.path.rstrip("/"), "repo": repo, "target": target, "limit": limit,
            "overwrite": args["overwrite"] == "true"}


def checked(args):
    """The settings, and the payload as the manifest lists it."""
    conf = settings(args)
    files = scan(args["payload"], conf["limit"])
    listed = read_manifest(args["manifest"])
    if sorted(listed) != sorted(files):
        raise Failed("the payload does not hold the files the manifest lists")
    for name, (sha256, _, _) in files.items():
        if listed[name] != sha256:
            raise Failed(f"'{name}' is not the file the build job packed: its sha256 differs")
    return conf, files


class Api:
    def __init__(self, conf, auth):
        self.conf = conf
        self.auth = auth
        self.conn = None

    def connect(self):
        c = self.conf
        if c["plain"]:
            # The tests' stand-in on 127.0.0.1 only: CI_HELPERS_TEST_TIMEOUT
            # shortens the wait for an answer that never comes.
            wait = os.environ.get("CI_HELPERS_TEST_TIMEOUT", "")
            wait = int(wait) if re.fullmatch(r"[1-9][0-9]{0,2}", wait) else TIMEOUT
            return http.client.HTTPConnection(c["host"], c["port"], timeout=wait)
        return http.client.HTTPSConnection(c["host"], c["port"], timeout=TIMEOUT,
                                           context=ssl.create_default_context())

    def close(self):
        if self.conn is not None:
            try:
                self.conn.close()
            except OSError:
                pass
            self.conn = None

    def url(self, *parts):
        return self.conf["path"] + "/" + "/".join(urllib.parse.quote(p, safe="/") for p in parts if p)

    def once(self, method, path, headers, body, length):
        if self.conn is None:
            self.conn = self.connect()
        sent = {"User-Agent": AGENT, "Accept": "application/json"}
        if self.auth:
            sent["Authorization"] = self.auth
        sent.update(headers)
        if method == "PUT":
            sent["Content-Length"] = str(length)
        self.conn.request(method, path, body=body, headers=sent)
        answer = self.conn.getresponse()
        data = answer.read(LIMIT + 1)
        if len(data) > LIMIT:
            self.close()
            raise Failed(f"the server answered {method} with more than {LIMIT} bytes")
        return answer.status, answer.getheader("Retry-After") or "", data

    def call(self, method, path, headers=None, source=None, write=False, body=None):
        """One request; returns (status, parsed JSON or None).

        source is a file to send, body bytes to send. Only a 429 is tried
        again. For a write, no answer, a 5xx, a redirect, an answer that is
        too long and a 2xx that is not JSON raise Unsure; a 200, 201 or 204
        with no body is taken for a write of body.
        """
        what = f"{method} {clean(self.conf['netloc'] + path)}"
        maybe = " It is not sent again: Artifactory may have taken it, and the " + \
            ("file may be there." if body is None else "build-info may be recorded.")
        self.close()  # a fresh connection: a kept one the server dropped would make a write Unsure unsent
        limited = 0
        while True:
            handle = None
            if source is not None:
                try:
                    handle = open_file(source)
                except OSError:
                    raise Failed(f"{what}: the file is not a regular file that can be read")
            try:
                if handle is not None:
                    status, retry, data = self.once(method, path, headers or {}, handle,
                                                    os.fstat(handle.fileno()).st_size)
                else:
                    status, retry, data = self.once(method, path, headers or {}, body, len(body or b""))
            except (OSError, http.client.HTTPException) as exc:
                self.close()
                text = f"{what}: no answer ({clean(type(exc).__name__)}: {clean(exc)})"
                raise Unsure(text + "." + maybe) if write else Failed(text)
            except Failed as exc:
                raise Unsure(f"{exc}.{maybe}") if write else exc
            finally:
                if handle is not None:
                    handle.close()
            if 300 <= status < 400:
                self.close()
                text = (f"{what}: the server answered a redirect ({status}). It is not followed: the "
                        "credential goes to artifactory_url only.")
                raise Unsure(text + maybe) if write else Failed(text)
            if status == 429:
                self.close()
                limited += 1
                if limited > RATE_WAITS:
                    raise Failed(f"{what}: the server still answers 429 (rate limited){message(data)}")
                wait = min(number(retry), 60) if re.fullmatch(r"[0-9]{1,18}", retry) else 15
                note(f"{what}: the server answered 429 (rate limited), waiting {wait} s")
                time.sleep(wait)
                continue
            if status >= 500:
                self.close()
                text = f"{what}: the server answered {status}{message(data)}"
                raise Unsure(text + "." + maybe) if write else Failed(text)
            parsed = parse_json(data)
            if write and body is not None and status in (200, 201, 204) and not data.strip():
                return status, None
            if write and 200 <= status < 300 and not isinstance(parsed, dict):
                raise Unsure(f"{what}: the server answered {status} with no JSON.{maybe}")
            return status, parsed


def message(data):
    """The message of an error answer, for a log line."""
    if isinstance(data, (bytes, bytearray)):
        data = parse_json(bytes(data))
    if isinstance(data, dict):
        errors = data.get("errors")
        if isinstance(errors, list) and errors and isinstance(errors[0], dict):
            text = errors[0].get("message")
            if isinstance(text, str) and text:
                return f": {clean(text)}"
        for key in ("message", "error"):
            if isinstance(data.get(key), str) and data[key]:
                return f": {clean(data[key])}"
    return ""


def refused(status, data, what):
    if status == 401:
        return Failed(f"{what}: Artifactory refused the credential (401). Use a token or password that has "
                      "not expired or been revoked.")
    if status == 403:
        return Failed(f"{what}: the credential may not do this (403){message(data)}. Deploy permission on the "
                      "repository is needed, and delete permission to overwrite.")
    if status == 404:
        return Failed(f"{what}: Artifactory knows no such repository or path (404){message(data)}. Check "
                      "artifactory_url (it ends in /artifactory on most servers) and repository.")
    return Failed(f"{what}: the server answered {status}{message(data)}")


def stored(api, conf, name, what):
    """None when the file is not in the repository, else its storage info."""
    path = api.url("api/storage", conf["repo"], conf["target"], name)
    status, info = api.call("GET", path)
    if status == 404:
        return None
    if status == 200 and isinstance(info, dict):
        if "children" in info and "checksums" not in info:
            raise Failed(f"{what}: '{name}' is a folder in the repository")
        return info
    raise refused(status, info, what)


def publish(conf, files):
    user = os.environ.pop("ARTIFACTORY_USER", "")
    password = os.environ.pop("ARTIFACTORY_PASSWORD", "")
    token = os.environ.pop("ARTIFACTORY_TOKEN", "")
    secrets.extend([token, password])
    if token and (user or password):
        raise Failed("both a token and a user/password are set; pass one")
    if token:
        if not re.fullmatch(r"[\x21-\x7e]+", token):
            raise Failed("ARTIFACTORY_TOKEN is not one word of printable ASCII")
        auth = f"Bearer {token}"
    elif user and password:
        if not re.fullmatch(r"[\x21-\x7e]+", user) or ":" in user or not re.fullmatch(r"[\x20-\x7e]+", password):
            raise Failed("ARTIFACTORY_USER or ARTIFACTORY_PASSWORD is not printable ASCII (or the user holds ':')")
        pair = base64.b64encode(f"{user}:{password}".encode("ascii")).decode("ascii")
        secrets.append(pair)
        auth = f"Basic {pair}"
    else:
        raise Failed("no credential: pass artifactory_token, or artifactory_user and artifactory_password")
    api = Api(conf, auth)
    uploaded = 0
    try:
        present = [name for name in files if stored(api, conf, name, "checking the repository") is not None]
        if present and not conf["overwrite"]:
            raise Failed(f"{len(present)} file(s) already exist at the target ({', '.join(present[:5])}). An "
                         "artifact is published once; change target_path or the file names, or set "
                         "allow_overwrite: true")
        for name in present:
            note(f"'{name}' exists and is overwritten (allow_overwrite).")
        for name, (sha256, sha1, size) in files.items():
            what = f"uploading '{name}'"
            path = api.url(conf["repo"], conf["target"], name)
            sums = {"X-Checksum-Sha256": sha256, "X-Checksum-Sha1": sha1}
            try:
                status, answer = api.call("PUT", path, dict(sums, **{"X-Checksum-Deploy": "true"}), write=True)
                if status == 404:
                    status, answer = api.call("PUT", path, dict(sums, **{"Content-Type": "application/octet-stream"}),
                                              source=os.path.join(conf["payload"], name), write=True)
                    how = "uploaded"
                else:
                    how = "deployed by checksum"
            except Unsure:
                print("unsure=upload", flush=True)
                raise
            if status not in (200, 201):
                raise refused(status, answer, what)
            uploaded += 1
            print(f"uploaded={uploaded}", flush=True)
            info = stored(api, conf, name, f"reading back '{name}'")
            sums_back = info.get("checksums") if isinstance(info, dict) else None
            if not isinstance(sums_back, dict) or sums_back.get("sha256") != sha256 or sums_back.get("sha1") != sha1 \
                    or str(info.get("size")) != str(size):
                raise Failed(f"reading back '{name}': Artifactory holds other bytes than were sent "
                             "(sha256, sha1 or size differs)")
            note(f"'{name}' {how}, {size} bytes, sha256 {sha256}; read back.")
        print("state=uploaded", flush=True)
        if conf["build"] is not None:
            build_info(api, conf, files)
    finally:
        api.close()
        print(f"uploaded={uploaded}", flush=True)
    print("state=done")
    return 0


def build_document(conf, files, started):
    """The build-info JSON: the build, the run URL, and each uploaded file."""
    build = conf["build"]
    prefix = conf["target"] + "/" if conf["target"] else ""
    artifacts = [{"name": name, "type": name.rsplit(".", 1)[-1] if "." in name else "file",
                  "sha256": sha256, "sha1": sha1, "path": prefix + name, "originalDeploymentRepo": conf["repo"]}
                 for name, (sha256, sha1, _) in sorted(files.items())]
    return {"version": BUILD_INFO_VERSION, "name": build["name"], "number": build["number"], "started": started,
            "url": build["url"], "agent": {"name": AGENT}, "buildAgent": {"name": AGENT},
            "modules": [{"id": f"{build['name']}:{build['number']}", "artifacts": artifacts}]}


def build_info(api, conf, files):
    """PUT the build-info, once every file is uploaded and read back."""
    build = conf["build"]
    what = f"publishing build-info {build['name']} {build['number']}"
    started = time.strftime("%Y-%m-%dT%H:%M:%S.000+0000", time.gmtime())
    data = json.dumps(build_document(conf, files, started), sort_keys=True).encode("ascii")
    try:
        status, answer = api.call("PUT", api.url("api/build"), {"Content-Type": "application/json"},
                                  write=True, body=data)
    except Unsure:
        print("unsure=build-info", flush=True)
        raise
    if status == 403:
        raise Failed(f"{what}: the credential may not do this (403){message(answer)}. Deploy permission on builds "
                     "is needed for build-info.")
    if status == 401:
        raise refused(status, answer, what)
    if status not in (200, 201, 204):
        raise Failed(f"{what}: the server answered {status}{message(answer)}")
    print("build_info=true", flush=True)
    note(f"build-info {build['name']} {build['number']} published, {len(files)} file(s).")


def exists(conf, files):
    api = Api(conf, None)
    found = 0
    try:
        for name in files:
            path = api.url("api/storage", conf["repo"], conf["target"], name)
            status, info = api.call("GET", path)
            if status in (401, 403):
                print("credential=needed")
                return 0
            if status == 200:
                found += 1
                note(f"'{name}' already exists at the target.")
            elif status != 404:
                raise refused(status, info, "checking the repository")
    finally:
        api.close()
    print(f"existing={found}")
    return 0


def parse(argv):
    args = {}
    for word in argv:
        key, sep, value = word.partition("=")
        if not sep or key not in KEYS or key in args:
            return None
        args[key] = value
    return args if sorted(args) == sorted(KEYS) else None


def main(argv):
    try:
        if len(argv) == 4 and argv[1] == "manifest":
            limit = number(argv[3])
            if limit < 1:
                raise Failed("max_file_bytes is not a positive number")
            for name, (sha256, _, _) in scan(argv[2], limit).items():
                print(f"{sha256}  {name}")
            return 0
        args = parse(argv[2:]) if len(argv) > 2 else None
        if args is None or argv[1] not in ("check", "exists", "publish"):
            print("usage: artifactory_api.py manifest DIR MAX | check|exists|publish " +
                  " ".join(f"{k}=..." for k in KEYS), file=sys.stderr)
            return 2
        conf, files = checked(args)
        conf["payload"] = args["payload"]
        if argv[1] == "check":
            print(f"files={len(files)}")
            print(f"bytes={sum(f[2] for f in files.values())}")
            return 0
        if argv[1] == "exists":
            return exists(conf, files)
        return publish(conf, files)
    except Failed as exc:
        print(f"::error::artifactory_api: {clean(exc)}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
