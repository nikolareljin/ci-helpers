"""Every client's clean() blanks a credential in each form a server may echo
back in an error answer: raw, URL-encoded (upper and lower hex), form-encoded,
and the base64 Basic pair where the client sends Basic auth.

A 401 that echoes the request body holds client_secret=S3cr%2Bt%2FVa%3Dl,
which a replace of the raw value leaves in the log."""

import base64
import importlib.util
import pathlib
import re
import unittest
import urllib.parse

ROOT = pathlib.Path(__file__).resolve().parents[1]
# The value a stand-in server echoes: "+", "/", "=" and "~" all encode.
PLANTED = "S3cr+t/Va=l~x"
USER = "ci-user"


def load(name):
    spec = importlib.util.spec_from_file_location(name, ROOT / "scripts" / f"{name}.py")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def answers(extra=()):
    """Error answers a stand-in server gives, each echoing the secret."""
    lower = re.sub(r"%[0-9A-F]{2}", lambda m: m.group().lower(), urllib.parse.quote(PLANTED, safe=""))
    out = [
        "401 invalid_client: " + urllib.parse.urlencode({"client_id": "id-x", "client_secret": PLANTED}),
        "403 bad token in /v1/auth?key=" + urllib.parse.quote(PLANTED, safe=""),
        "403 bad token in /v1/auth?key=" + urllib.parse.quote(PLANTED),
        "400 request: token=" + lower,
        "401 raw: " + PLANTED,
    ]
    for pair in extra:
        out += ["401 Authorization: Basic " + pair,
                "401 header=" + urllib.parse.quote(pair, safe="")]
    return out


def pair(user):
    return base64.b64encode(f"{user}:{PLANTED}".encode()).decode()


def leaks(text, pairs=()):
    probes = ["S3cr", "s3cr"] + [p[:12] for p in pairs]
    return [p for p in probes if p in text]


class SecretFormsBlanked(unittest.TestCase):
    def check(self, mod, pairs=()):
        for answer in answers(pairs):
            got = mod.clean(answer)
            self.assertEqual(leaks(got, pairs), [], f"{mod.__name__}: {got!r}")
            self.assertIn("***", got)

    def test_hidden_list_clients(self):
        for name in ("aws_s3", "azure_blob", "gcp_run", "railway_api", "render_api", "alicloud_oss"):
            with self.subTest(name):
                mod = load(name)
                mod.hidden.append(PLANTED)
                self.check(mod)

    def test_netlify(self):
        mod = load("netlify_api")
        mod.token = PLANTED
        self.check(mod)

    def test_browser_extension(self):
        mod = load("browser_extension_publish")
        mod.SECRETS.append(PLANTED)
        self.check(mod)

    def test_browser_extension_firefox_jwt(self):
        mod = load("browser_extension_publish")
        token = mod.jwt("user:1:2", PLANTED)
        got = mod.clean("401 Authorization: JWT " + token)
        self.assertNotIn(token.rsplit(".", 1)[1], got)

    def test_amazon_appstore(self):
        mod = load("amazon_appstore")
        mod.SECRETS.append(PLANTED)
        self.check(mod)

    def test_artifactory_basic_pair(self):
        mod = load("artifactory_api")
        p = pair(USER)
        mod.secrets.append(p)
        mod.secrets.append(PLANTED)
        self.check(mod, [p])

    def test_vscode_token_and_basic_pair(self):
        mod = load("vscode_publish")
        mod.SECRET = PLANTED
        mod.AUTH_PAIR = pair("OAuth")
        self.check(mod, [mod.AUTH_PAIR])


if __name__ == "__main__":
    unittest.main()
