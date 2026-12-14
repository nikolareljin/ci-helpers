"""Every client's clean() blanks a credential in each form a server may echo
back in an error answer: raw, percent-encoded in any hex case, form-encoded,
JSON-escaped, and the base64 Basic pair where the client sends Basic auth.

A 401 that echoes the request body holds client_secret=S3cr%2Bt%2FVa%3Dl,
which a replace of the raw value leaves in the log."""

import ast
import base64
import importlib.util
import json
import pathlib
import re
import unittest
import urllib.parse

ROOT = pathlib.Path(__file__).resolve().parents[1]
# The value a stand-in server echoes: "+", "/", "=" and "~" all encode.
PLANTED = 'S3cr+t/Va=l~x"q\\z'
CLIENTS = ("alicloud_oss", "amazon_appstore", "artifactory_api", "aws_s3", "azure_blob",
           "browser_extension_publish", "facebook_instant_games", "gcp_run", "netlify_api", "notify_webhook", "railway_api",
           "render_api", "vscode_publish")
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
        # Hex case mixed within one value, and "~" encoded as older encoders do.
        "403 key=S3cr%2Bt%2fVa%3Dl%7ex%22q%5Cz",
        # JSON as a server writes it: "/" as \\/, quote and backslash escaped.
        "400 " + json.dumps({"client_secret": PLANTED}).replace("/", "\\/"),
        "400 " + json.dumps({"client_secret": PLANTED}, ensure_ascii=True).replace("+", "\\u002B"),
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

    def test_facebook_instant_games(self):
        mod = load("facebook_instant_games")
        mod.SECRETS.append(PLANTED)
        mod.SECRETS.append("1234|" + PLANTED)
        self.check(mod)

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

    def test_notify_webhook_url(self):
        mod = load("notify_webhook")
        mod.secrets.extend(mod.scrub_parts("https://hooks.example.com/services/T0/B0/" + PLANTED))
        self.check(mod)

    def test_vscode_token_and_basic_pair(self):
        mod = load("vscode_publish")
        mod.SECRET = PLANTED
        mod.AUTH_PAIR = pair("OAuth")
        self.check(mod, [mod.AUTH_PAIR])




class SecretFormsInSync(unittest.TestCase):
    def test_blank_is_one_text_in_every_client(self):
        texts = {}
        for name in CLIENTS:
            src = (ROOT / "scripts" / f"{name}.py").read_text()
            fns = [n for n in ast.parse(src).body if isinstance(n, ast.FunctionDef) and n.name == "blank"]
            self.assertEqual(len(fns), 1, name)
            texts.setdefault(ast.get_source_segment(src, fns[0]), []).append(name)
        self.assertEqual(len(texts), 1, sorted(texts.values()))


class JwtsBounded(unittest.TestCase):
    def test_amo_jwts_do_not_pile_up(self):
        mod = load("browser_extension_publish")
        tokens = [mod.jwt("user:1:2", PLANTED) for _ in range(50)]
        self.assertLessEqual(len(mod.SECRETS) + len(getattr(mod, "JWTS", [])), 5)
        self.assertNotIn(tokens[-1].rsplit(".", 1)[1], mod.clean("401 JWT " + tokens[-1]))


class ShortValue(unittest.TestCase):
    def test_overlapping_values_longest_first(self):
        mod = load("aws_s3")
        mod.hidden.extend(["abc", "abcdef"])
        self.assertEqual(mod.clean("x abcdef y abc z"), "x *** y *** z")


if __name__ == "__main__":
    unittest.main()
