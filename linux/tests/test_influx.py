"""Tests of ltfa/influx.py (and ltfa/http.py) against a stand-in server on this PC."""
import base64
import json
import os
import re
import shutil
import ssl
import subprocess
import tempfile
import threading
import time
import unittest
from dataclasses import dataclass
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

from ltfa import http as web
from ltfa.influx import Influx, InfluxError, quote_ident, quote_string

SECRET = "s3cret-Password"
TOKEN = "made-up-token"


@dataclass
class Req:
    method: str
    path: str
    query: dict
    headers: dict          # lower-case names
    body: bytes

    def form(self) -> dict:
        return {k: v[0] for k, v in parse_qs(self.body.decode()).items()}

    def json(self):
        return json.loads(self.body)


class Server:
    """A stand-in HTTP server. handler(Req) -> (status, body[, headers]); a dict or list body is sent as JSON."""

    def __init__(self, handler=lambda req: (404, ""), context: ssl.SSLContext | None = None):
        self.handler = handler
        self.requests: list[Req] = []
        outer = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def _serve(self):
                parts = urlsplit(self.path)
                req = Req(self.command, parts.path, {k: v[0] for k, v in parse_qs(parts.query).items()},
                          {k.lower(): v for k, v in self.headers.items()},
                          self.rfile.read(int(self.headers.get("Content-Length") or 0)))
                outer.requests.append(req)
                status, body, *rest = outer.handler(req)
                headers = dict(rest[0]) if rest else {}
                if isinstance(body, (dict, list)):
                    body = json.dumps(body)
                    headers.setdefault("Content-Type", "application/json")
                if isinstance(body, str):
                    body = body.encode()
                try:
                    self.send_response(status)
                    for name, value in headers.items():
                        self.send_header(name, value)
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                except OSError:
                    pass           # the client gave up (timeout tests)

            do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = _serve

        self.httpd = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.httpd.handle_error = lambda *a: None
        if context:
            self.httpd.socket = context.wrap_socket(self.httpd.socket, server_side=True)
        self.port = self.httpd.server_address[1]
        self.url = f"{'https' if context else 'http'}://127.0.0.1:{self.port}"
        threading.Thread(target=self.httpd.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True).start()

    def close(self):
        self.httpd.shutdown()
        self.httpd.server_close()

    def calls(self) -> list[str]:
        return [f"{r.method} {r.path}" for r in self.requests]


class Case(unittest.TestCase):
    def serve(self, handler=lambda req: (404, ""), **more) -> Server:
        server = Server(handler, **more)
        self.addCleanup(server.close)
        return server


def unquote(literal: str) -> str:
    """Reads one quoted InfluxQL literal as InfluxDB's scanner does; fails if it ends early or has a bad escape."""
    end, out, i = literal[0], [], 1
    while i < len(literal):
        c = literal[i]
        if c == end:
            assert i == len(literal) - 1, f"the literal ends before its last character: {literal!r}"
            return "".join(out)
        assert c not in "\n\r\0", f"a raw control character in {literal!r}"
        if c == "\\":
            i += 1
            out.append({"n": "\n", "\\": "\\", '"': '"', "'": "'"}[literal[i]])
        else:
            out.append(c)
        i += 1
    raise AssertionError(f"not closed: {literal!r}")


class Quoting(unittest.TestCase):
    def test_strings(self):
        self.assertEqual(quote_string("it's"), "'it\\'s'")
        self.assertEqual(quote_string("a\\"), "'a\\\\'")
        self.assertEqual(quote_string("a\nb"), "'a\\nb'")

    def test_identifiers(self):
        self.assertEqual(quote_ident('a"b'), '"a\\"b"')
        self.assertEqual(quote_ident("a\\"), '"a\\\\"')
        self.assertEqual(quote_ident("a\nb"), '"a\\nb"')
        self.assertEqual(quote_ident("o'brien"), "\"o'brien\"")

    def test_whatever_goes_in_comes_out_as_one_literal(self):
        for value in ["x'; DROP DATABASE y; --", 'x"; DROP USER z', "\\'", "\\\\\"", "line\nline\n", "tab\there",
                      "ümlaut ✓", "", "\\n", "ends with backslash \\"]:
            with self.subTest(value=value):
                self.assertEqual(unquote(quote_string(value)), value)
                self.assertEqual(unquote(quote_ident(value)), value)

    def test_what_influxql_cannot_hold_is_refused_without_naming_the_value(self):
        # InfluxDB reads a CR as a line break and a NUL as the end: neither can be carried.
        for value in ["pa55\rword", "pa55\0word"]:
            for quote in (quote_string, quote_ident):
                with self.subTest(value=value, quote=quote.__name__), self.assertRaises(ValueError) as error:
                    quote(value)
                self.assertNotIn("pa55", str(error.exception))


def ping(version: str, build: str = "OSS"):
    return (204, "", {"X-Influxdb-Version": version, "X-Influxdb-Build": build})


def results(*series, error: str | None = None):
    result: dict = {"statement_id": 0}
    if series:
        result["series"] = list(series)
    if error:
        result["error"] = error
    return (200, {"results": [result]})


def column(name: str, *values):
    return {"name": "x", "columns": [name], "values": [[v] for v in values]}


class Version(Case):
    def test_1x_without_sending_the_password(self):
        server = self.serve(lambda r: ping("1.13.2"))
        self.assertEqual(Influx(server.url, "admin", SECRET).version(), (1, 13, 2))
        self.assertNotIn("authorization", server.requests[0].headers)

    def test_2x_with_a_v(self):
        server = self.serve(lambda r: ping("v2.7.11"))
        self.assertEqual(Influx(server.url, token=TOKEN).version(), (2, 7, 11))

    def test_3x_asks_for_a_token_even_for_ping(self):
        def handler(r):
            if r.headers.get("authorization") == f"Token {TOKEN}":
                return (200, {"version": "3.4.1", "revision": "x"})
            return (401, "the request was not authenticated", {"cluster-uuid": "u"})

        server = self.serve(handler)
        self.assertEqual(Influx(server.url, token=TOKEN).version(), (3, 4, 1))
        self.assertNotIn("authorization", server.requests[0].headers)
        self.assertEqual(Influx(server.url).version(), (3,))

    def test_1x_that_wants_a_sign_in_for_ping(self):
        def handler(r):
            if "authorization" in r.headers:
                return ping("1.8.10")
            return (401, {"error": "unable to parse authentication credentials"})

        server = self.serve(handler)
        self.assertEqual(Influx(server.url, "admin", SECRET).version(), (1, 8, 10))

    def test_not_an_influxdb(self):
        server = self.serve(lambda r: (200, "<html>a router</html>"))
        with self.assertRaisesRegex(InfluxError, "not.*InfluxDB"):
            Influx(server.url).version()

    def test_nothing_there(self):
        server = Server()
        server.close()
        with self.assertRaisesRegex(InfluxError, "Cannot reach InfluxDB"):
            Influx(server.url, timeout=15).version()

    def test_a_chosen_version_is_not_asked_for(self):
        server = self.serve()
        self.assertEqual(Influx(server.url, token=TOKEN, major=2).version(), (2,))
        self.assertEqual(server.requests, [])


class SigningInAndErrors(Case):
    def test_headers(self):
        server = self.serve(lambda r: results())
        Influx(server.url, "bob", SECRET, major=1).query("db", "SHOW MEASUREMENTS")
        Influx(server.url, token=TOKEN, major=2).query("db", "SHOW MEASUREMENTS")
        Influx(server.url, token=TOKEN, major=3).query("db", "SHOW MEASUREMENTS")
        basic = "Basic " + base64.b64encode(f"bob:{SECRET}".encode()).decode()
        self.assertEqual([r.headers["authorization"] for r in server.requests], [basic, f"Token {TOKEN}", f"Token {TOKEN}"])

    def test_refused_sign_in_says_what_to_do_and_keeps_the_secret(self):
        server = self.serve(lambda r: (401, {"error": "authorization failed"}))
        for client, word in ((Influx(server.url, "bob", SECRET, major=1), "password"),
                             (Influx(server.url, token=TOKEN, major=2), "token")):
            with self.assertRaises(InfluxError) as error:
                client.query("db", "SHOW MEASUREMENTS")
            self.assertEqual(error.exception.status, 401)
            self.assertIn(word, str(error.exception))
            self.assertNotIn(SECRET, str(error.exception))
            self.assertNotIn(TOKEN, str(error.exception))

    def test_a_server_that_echoes_the_secret_is_not_quoted(self):
        basic = base64.b64encode(f"bob:{SECRET}".encode()).decode()
        for echo in (SECRET, basic, "x" * 290 + SECRET):
            server = self.serve(lambda r, echo=echo: (500, {"error": f"got {echo}"}))
            with self.assertRaises(InfluxError) as error:
                Influx(server.url, "bob", SECRET, major=1).query("db", "SHOW MEASUREMENTS")
            self.assertNotIn(SECRET[:6], str(error.exception))
            self.assertNotIn(basic[:10], str(error.exception))
            self.assertIn("500", str(error.exception))

    def test_2x_needs_a_token(self):
        server = self.serve(lambda r: results())
        with self.assertRaisesRegex(InfluxError, "token"):
            Influx(server.url, "bob", SECRET, major=2).query("db", "SHOW MEASUREMENTS")

    def test_a_secret_that_no_header_can_carry_is_not_repeated(self):
        server = self.serve(lambda r: results())
        for token in ("abc\ndef-token", "abc-tökén"):
            with self.assertRaises(InfluxError) as error:
                Influx(server.url, token=token, major=2).query("db", "SHOW MEASUREMENTS")
            self.assertNotIn("abc", str(error.exception))
            self.assertIsNone(error.exception.__cause__)
        self.assertEqual(server.requests, [])

    def test_a_redirect_is_never_followed(self):
        other = self.serve(lambda r: results())
        for status in (301, 302, 303, 307, 308):
            server = self.serve(lambda r, s=status: (s, "", {"Location": f"{other.url}/query?x=1"}))
            client = Influx(server.url, "bob", SECRET, major=1)
            for call in (lambda: client.query("db", "SHOW MEASUREMENTS"), lambda: client.query("db", "CREATE DATABASE x"),
                         lambda: client.write("db", "m v=1")):
                with self.assertRaisesRegex(InfluxError, f"leads to another one.*127.0.0.1:{other.port}"):
                    call()
        self.assertEqual(other.requests, [])

    def test_a_redirect_of_ping_is_not_followed_either(self):
        other = self.serve(lambda r: ping("1.13.2"))
        server = self.serve(lambda r: (302, "", {"Location": other.url + "/ping"}))
        with self.assertRaisesRegex(InfluxError, "leads to another one"):
            Influx(server.url).version()
        self.assertEqual(other.requests, [])

    def test_timeout(self):
        server = self.serve(lambda r: (time.sleep(0.6), results())[1])
        with self.assertRaisesRegex(InfluxError, "did not answer"):
            Influx(server.url, major=1, timeout=0.1).query("db", "SHOW MEASUREMENTS")

    def test_an_address_with_a_sign_in_is_refused_and_not_repeated(self):
        for url in (f"http://bob:{SECRET}@127.0.0.1:1", f"bob:{SECRET}@127.0.0.1:1", f"ftp://bob:{SECRET}@host"):
            with self.assertRaises(InfluxError) as error:
                Influx(url)
            self.assertNotIn(SECRET, str(error.exception))
        for url in ("127.0.0.1:8086", "http://", "http://host:port"):
            with self.assertRaises(InfluxError):
                Influx(url)

    def test_plain_http_to_another_pc_is_said(self):
        self.assertTrue(Influx("http://influx.example:8086").unencrypted)
        self.assertFalse(Influx("https://influx.example:8086").unencrypted)
        for url in ("http://127.0.0.1:8086", "http://localhost:8086", "http://[::1]:8086"):
            self.assertFalse(Influx(url).unencrypted, url)
        for wrong in ("http://[fe80::1:3000", "http://[", "nothing", ""):           # while somebody types one
            self.assertFalse(web.unencrypted(wrong), wrong)

    def test_no_proxy_of_the_environment_gets_the_request(self):
        proxy = self.serve(lambda r: results())
        server = self.serve(lambda r: results())
        old = {k: os.environ.get(k) for k in ("http_proxy", "HTTP_PROXY", "no_proxy", "NO_PROXY")}
        try:
            os.environ["http_proxy"] = os.environ["HTTP_PROXY"] = proxy.url
            os.environ.pop("no_proxy", None)
            os.environ.pop("NO_PROXY", None)
            Influx(server.url, "bob", SECRET, major=1).query("db", "SHOW MEASUREMENTS")
        finally:
            for name, value in old.items():
                os.environ.pop(name, None)
                if value is not None:
                    os.environ[name] = value
        self.assertEqual((len(server.requests), len(proxy.requests)), (1, 0))

    @unittest.skipUnless(shutil.which("openssl"), "needs the openssl program to make a certificate")
    def test_a_certificate_nobody_signed_is_refused(self):
        with tempfile.TemporaryDirectory() as folder:
            cert, key = os.path.join(folder, "cert.pem"), os.path.join(folder, "key.pem")
            subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1", "-subj", "/CN=127.0.0.1",
                            "-addext", "subjectAltName=IP:127.0.0.1", "-keyout", key, "-out", cert], check=True, capture_output=True)
            context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            context.load_cert_chain(cert, key)
            server = self.serve(lambda r: results(), context=context)
            with self.assertRaisesRegex(InfluxError, "certificate"):
                Influx(server.url, "bob", SECRET, major=1, timeout=5).query("db", "SHOW MEASUREMENTS")
        self.assertEqual(server.requests, [])

    def test_certificates_are_checked(self):
        context = web.tls_context()
        self.assertEqual(context.verify_mode, ssl.CERT_REQUIRED)
        self.assertTrue(context.check_hostname)


class Queries(Case):
    def test_rows_with_their_tags(self):
        server = self.serve(lambda r: results(
            {"name": "m", "tags": {"host": "a"}, "columns": ["time", "v"], "values": [["t1", 1], ["t2", 2]]},
            {"name": "m", "tags": {"host": "b"}, "columns": ["time", "v"], "values": [["t1", 3]]}))
        rows = Influx(server.url, major=1).query("my db&x", "SELECT * FROM m")
        self.assertEqual(rows, [{"host": "a", "time": "t1", "v": 1}, {"host": "a", "time": "t2", "v": 2}, {"host": "b", "time": "t1", "v": 3}])
        self.assertEqual(server.requests[0].method, "GET")
        self.assertEqual(server.requests[0].query, {"db": "my db&x", "q": "SELECT * FROM m"})

    def test_no_series_is_no_rows(self):
        server = self.serve(lambda r: results())
        self.assertEqual(Influx(server.url, major=1).query("db", "SHOW MEASUREMENTS"), [])

    def test_a_change_is_posted_and_not_in_the_address(self):
        server = self.serve(lambda r: results())
        Influx(server.url, major=1).query("", "DROP SERIES FROM m")
        request = server.requests[0]
        self.assertEqual((request.method, request.query, request.form()), ("POST", {}, {"q": "DROP SERIES FROM m"}))

    def test_an_error_in_the_answer_is_raised(self):
        server = self.serve(lambda r: results(error="database not found: nothing"))
        with self.assertRaisesRegex(InfluxError, "database not found"):
            Influx(server.url, major=1).query("nothing", "SHOW MEASUREMENTS")

    def test_an_answer_that_is_not_influxdbs(self):
        server = self.serve(lambda r: (200, "<html>hello</html>"))
        with self.assertRaisesRegex(InfluxError, "InfluxDB"):
            Influx(server.url, major=1).query("db", "SHOW MEASUREMENTS")


class Databases(Case):
    def test_1x(self):
        server = self.serve(lambda r: results(column("name", "_internal", "pcmetrics")))
        self.assertEqual(Influx(server.url, major=1).databases(), ["_internal", "pcmetrics"])

    def test_2x_buckets(self):
        server = self.serve(lambda r: (200, {"buckets": [{"name": "_monitoring", "type": "system"}, {"name": "pcmetrics", "type": "user"}]}))
        self.assertEqual(Influx(server.url, token=TOKEN, major=2).databases(), ["pcmetrics"])

    def test_3x(self):
        server = self.serve(lambda r: (200, [{"iox::database": "_internal"}, {"iox::database": "pcmetrics"}]))
        self.assertEqual(Influx(server.url, token=TOKEN, major=3).databases(), ["_internal", "pcmetrics"])
        self.assertEqual((server.requests[0].path, server.requests[0].query), ("/api/v3/configure/database", {"format": "json"}))

    def statements(self, server: Server) -> list[str]:
        return [r.form()["q"] for r in server.requests if r.method == "POST"]

    def test_1x_new_with_retention(self):
        server = self.serve(lambda r: results(column("name", "_internal")) if r.method == "GET" else results())
        self.assertTrue(Influx(server.url, major=1).create_database('pc"metrics', days=30))
        self.assertEqual(self.statements(server),
                         ['CREATE DATABASE "pc\\"metrics" WITH DURATION 30d SHARD DURATION 1d NAME "autogen"'])

    def test_1x_retention_is_not_lost_when_a_run_fails(self):
        # A stand-in that keeps what it was told, and fails one change once: the first, and in the second round the second.
        for failing in (1, 2):
            with self.subTest(failing=failing):
                kept: dict[str, int] = {}          # database -> days, 0: forever
                changes: list[str] = []

                def handler(r):
                    if r.method == "GET":
                        return results(column("name", *kept))
                    q = r.form()["q"]
                    changes.append(q)
                    if len(changes) == failing:
                        return (500, {"error": "timeout"})
                    days = re.search(r"DURATION (\d+)d", q)
                    kept[re.search(r'(?:DATABASE|ON) "(\w+)"', q)[1]] = int(days[1]) if days else 0
                    return results()

                client = Influx(self.serve(handler).url, major=1)
                for _ in range(3):                 # setup is run again until it works
                    try:
                        client.create_database("pc", days=30)
                    except InfluxError:
                        continue
                self.assertEqual(kept, {"pc": 30})

    def test_1x_a_user_whose_grant_failed_gets_it_on_the_next_run(self):
        users: list[str] = []
        granted: list[str] = []

        def handler(r):
            q = r.query.get("q") or r.form()["q"]
            if q == "SHOW USERS":
                return results(column("user", *users))
            if q.startswith("SHOW GRANTS"):
                return results()
            if q.startswith("CREATE USER"):
                users.append("telegraf")
                return results()
            granted.append(q)
            return (500, {"error": "timeout"}) if len(granted) == 1 else results()

        client = Influx(self.serve(handler).url, major=1)
        with self.assertRaises(InfluxError):
            client.create_user("telegraf", "first", "pc", "write")
        login = client.create_user("telegraf", "second", "pc", "write")
        self.assertEqual(granted, ['GRANT WRITE ON "pc" TO "telegraf"'] * 2)
        self.assertFalse(login.password_set)          # the password of the first run stays, and the caller is told

    def test_1x_new_kept_forever(self):
        server = self.serve(lambda r: results())
        self.assertTrue(Influx(server.url, major=1).create_database("pcmetrics"))
        self.assertEqual(self.statements(server), ['CREATE DATABASE "pcmetrics"'])

    def test_1x_a_database_that_is_there_keeps_its_history(self):
        server = self.serve(lambda r: results(column("name", "pcmetrics")))
        self.assertFalse(Influx(server.url, major=1).create_database("pcmetrics", days=1))
        self.assertEqual(self.statements(server), [])

    def two(self, buckets=(), maps=(), orgs=({"id": "o1", "name": "home"},)):
        def handler(r):
            if r.path == "/api/v2/orgs":
                return (200, {"orgs": list(orgs)}) if orgs else (404, {"code": "not found", "message": "organization not found"})
            if r.path == "/api/v2/buckets" and r.method == "GET":
                return (200, {"buckets": list(buckets)}) if buckets else (404, {"message": "bucket not found"})
            if r.path == "/api/v2/buckets":
                return (201, {"id": "b1", "name": r.json()["name"]})
            if r.path == "/api/v2/dbrps" and r.method == "GET":
                return (200, {"content": list(maps)})
            if r.path == "/api/v2/dbrps":
                return (201, {})
            if r.path == "/api/v2/authorizations":
                return (201, {"token": "new-token-123"})
            return (404, "")
        return self.serve(handler)

    def posts(self, server: Server) -> dict:
        return {r.path: r.json() for r in server.requests if r.method == "POST"}

    def test_2x_new_bucket_and_its_mapping(self):
        server = self.two(maps=[{"virtual": True, "bucketID": "b1"}])
        self.assertTrue(Influx(server.url, token=TOKEN, org="home", major=2).create_database("pcmetrics", days=2))
        self.assertEqual(self.posts(server), {
            "/api/v2/buckets": {"orgID": "o1", "name": "pcmetrics", "retentionRules": [{"type": "expire", "everySeconds": 172800}]},
            "/api/v2/dbrps": {"orgID": "o1", "bucketID": "b1", "database": "pcmetrics", "retention_policy": "autogen", "default": True}})

    def test_2x_a_mapping_a_run_failed_to_make_is_made_by_the_next(self):
        server = self.two(buckets=[{"id": "b1", "name": "pcmetrics"}])
        self.assertFalse(Influx(server.url, token=TOKEN, org="home", major=2).create_database("pcmetrics", days=2))
        self.assertEqual(list(self.posts(server)), ["/api/v2/dbrps"])

    def test_2x_all_there(self):
        server = self.two(buckets=[{"id": "b1", "name": "pcmetrics"}], maps=[{"bucketID": "b1"}])
        self.assertFalse(Influx(server.url, token=TOKEN, org="home", major=2).create_database("pcmetrics", days=2))
        self.assertEqual(self.posts(server), {})

    def test_2x_a_mapping_to_another_bucket_is_not_changed(self):
        server = self.two(buckets=[{"id": "b1", "name": "pcmetrics"}], maps=[{"bucketID": "other"}])
        with self.assertRaisesRegex(InfluxError, "another bucket"):
            Influx(server.url, token=TOKEN, org="home", major=2).create_database("pcmetrics")
        self.assertEqual(self.posts(server), {})

    def test_2x_organization(self):
        with self.assertRaisesRegex(InfluxError, "organization"):
            Influx(self.two().url, token=TOKEN, major=2).create_database("pcmetrics")
        with self.assertRaisesRegex(InfluxError, "nowhere"):
            Influx(self.two(orgs=()).url, token=TOKEN, org="nowhere", major=2).create_database("pcmetrics")

    def test_3x(self):
        server = self.serve(lambda r: (200, ""))
        self.assertTrue(Influx(server.url, token=TOKEN, major=3).create_database("pcmetrics", days=7))
        self.assertEqual(server.requests[0].json(), {"db": "pcmetrics", "retention_period": "7d"})
        there = self.serve(lambda r: (409, "attempted to create a resource that already exists"))
        self.assertFalse(Influx(there.url, token=TOKEN, major=3).create_database("pcmetrics"))


class Users(Case):
    def one(self, users=(), grants=()):
        def handler(r):
            q = r.query.get("q") or r.form().get("q")
            if q == "SHOW USERS":
                return results({"columns": ["user", "admin"], "values": [[u, False] for u in users]} if users else {"columns": ["user", "admin"]})
            if q.startswith("SHOW GRANTS"):
                return results({"columns": ["database", "privilege"], "values": [list(g) for g in grants]} if grants else {"columns": ["database", "privilege"]})
            return results()
        return self.serve(handler)

    def changes(self, server: Server) -> list[str]:
        return [r.form()["q"] for r in server.requests if r.method == "POST"]

    def test_1x_new_user(self):
        server = self.one()
        password = "p'w\\d\n;x"
        login = Influx(server.url, "admin", SECRET, major=1).create_user('tele"graf', password, "pcmetrics", "write")
        self.assertEqual(self.changes(server), [
            "CREATE USER \"tele\\\"graf\" WITH PASSWORD 'p\\'w\\\\d\\n;x'",
            'GRANT WRITE ON "pcmetrics" TO "tele\\"graf"'])
        self.assertEqual((login.user, login.password, login.token, login.created, login.right), ('tele"graf', password, "", True, "write"))
        self.assertNotIn("p'w", repr(login))
        for request in server.requests:
            self.assertNotIn("p'w", str(request.query))

    def test_1x_an_existing_user_keeps_password_and_right(self):
        server = self.one(users=["telegraf"], grants=[("pcmetrics", "ALL PRIVILEGES")])
        login = Influx(server.url, major=1).create_user("telegraf", "new", "pcmetrics", "write")
        self.assertEqual(self.changes(server), [])
        self.assertEqual((login.created, login.right), (False, "all"))

    def test_1x_an_existing_user_without_a_right_there_gets_it(self):
        server = self.one(users=["grafana"], grants=[("other", "READ")])
        login = Influx(server.url, major=1).create_user("grafana", "new", "pcmetrics", "read")
        self.assertEqual(self.changes(server), ['GRANT READ ON "pcmetrics" TO "grafana"'])
        self.assertFalse(login.created)

    def test_1x_reset(self):
        server = self.one(users=["grafana"], grants=[("pcmetrics", "READ")])
        login = Influx(server.url, major=1).create_user("grafana", "new", "pcmetrics", "read", reset=True)
        self.assertEqual(self.changes(server), ["SET PASSWORD FOR \"grafana\" = 'new'"])
        self.assertFalse(login.created)
        self.assertTrue(login.password_set)

    def test_a_password_is_not_in_an_error(self):
        def handler(r):
            if (r.form().get("q") or "").startswith("CREATE USER"):
                return (400, {"error": "error parsing query: found Passw0, expected string at line 1"})
            return results()

        server = self.serve(handler)
        with self.assertRaises(InfluxError) as error:
            Influx(server.url, major=1).create_user("telegraf", "Passw0rd-longer", "pcmetrics", "write")
        self.assertNotIn("Passw0", str(error.exception))

    def test_bad_input(self):
        server = self.one()
        client = Influx(server.url, major=1)
        with self.assertRaises(ValueError):
            client.create_user("u", "p", "db", "admin")
        with self.assertRaisesRegex(InfluxError, "password"):
            client.create_user("u", "", "db", "read")
        with self.assertRaisesRegex(InfluxError, "colon"):
            client.create_user("a:b", "p", "db", "read")
        self.assertEqual(server.requests, [])

    def test_2x_makes_a_token(self):
        server = Databases.two(self, buckets=[{"id": "b1", "name": "pcmetrics"}])
        login = Influx(server.url, token=TOKEN, org="home", major=2).create_user("telegraf", "", "pcmetrics", "write")
        self.assertEqual(server.requests[-1].json(), {
            "orgID": "o1", "description": "wintelefluxana telegraf (write pcmetrics)",
            "permissions": [{"action": "write", "resource": {"type": "buckets", "id": "b1", "orgID": "o1"}}]})
        self.assertEqual((login.token, login.password, login.created, login.full_access), ("new-token-123", "", True, False))
        self.assertNotIn("new-token", repr(login))

    def test_3x_tokens_have_full_access(self):
        server = self.serve(lambda r: (201, {"token": "apiv3_new"}))
        login = Influx(server.url, token=TOKEN, major=3).create_user("grafana", "", "pcmetrics", "read")
        self.assertEqual(server.requests[0].json(), {"token_name": "wintelefluxana-grafana"})
        self.assertEqual((login.token, login.created, login.full_access), ("apiv3_new", True, True))
        there = self.serve(lambda r: (409, "token name already exists"))
        login = Influx(there.url, token=TOKEN, major=3).create_user("grafana", "", "pcmetrics", "read")
        self.assertEqual((login.token, login.created), ("", False))


class Hosts(Case):
    def handler(self, health, legacy):
        def handle(r):
            q = r.query["q"]
            if "wtf_collector_health" in q:
                return results(*[{"name": "wtf_collector_health", "tags": {"host": h, "source": s}, "columns": ["time", "last"],
                                  "values": [[t, 1]]} for h, s, t in health])
            return results({"name": "hwinfo", "columns": ["key", "value"], "values": [["host", h] for h in legacy]}) if legacy else results()
        return handle

    def test_name_and_the_source_that_wrote_last(self):
        server = self.serve(self.handler([("DECK", "kernel", 200), ("PC", "hwinfo", 100), ("PC", "lhm", 300), ("DUAL", "kernel", 500),
                                          ("DUAL", "lhm", 400)], ["OLD", "PC"]))
        self.assertEqual(Influx(server.url, major=1).hosts("pcmetrics"), {"DECK": "kernel", "PC": "lhm", "DUAL": "kernel", "OLD": "hwinfo"})
        self.assertEqual(server.requests[0].query["epoch"], "s")

    def test_empty(self):
        server = self.serve(self.handler([], []))
        self.assertEqual(Influx(server.url, major=1).hosts("pcmetrics"), {})

    def test_3x_that_refuses_all_of_time_is_asked_for_three_days(self):
        normal = self.handler([("DECK", "kernel", 200)], [])

        def handle(r):
            if "wtf_collector_health" in r.query["q"] and "WHERE time" not in r.query["q"]:
                return (400, {"error": "error while planning query: External error: Query would exceed file limit of 432 "
                                       "parquet files."})
            return normal(r)

        server = self.serve(handle)
        self.assertEqual(Influx(server.url, token=TOKEN, major=3).hosts("pcmetrics"), {"DECK": "kernel"})

    def test_3x_any_other_failure_is_not_answered_with_three_days(self):
        # Three days would leave out a PC that was off longer, and its name would then look free.
        normal = self.handler([("DECK", "kernel", 200)], [])
        for answer in ((500, {"error": "boom"}), (503, "unavailable"), results(error="boom")):
            with self.subTest(answer=answer):
                def handle(r, answer=answer):
                    if "wtf_collector_health" in r.query["q"] and "WHERE time" not in r.query["q"]:
                        return answer
                    return normal(r)

                server = self.serve(handle)
                with self.assertRaises(InfluxError):
                    Influx(server.url, token=TOKEN, major=3).hosts("pcmetrics")
                self.assertEqual(len(server.requests), 1)


class Writing(Case):
    def test_each_version(self):
        server = self.serve(lambda r: (204, ""))
        Influx(server.url, major=1).write("my db", "m v=1\nm v=2")
        Influx(server.url, token=TOKEN, org="my org", major=2).write("pcmetrics", "m v=1")
        Influx(server.url, token=TOKEN, major=3).write("pcmetrics", "m v=1")
        self.assertEqual([(r.path, r.query) for r in server.requests], [
            ("/write", {"db": "my db"}),
            ("/api/v2/write", {"org": "my org", "bucket": "pcmetrics", "precision": "ns"}),
            ("/api/v2/write", {"bucket": "pcmetrics", "precision": "ns"})])
        self.assertEqual(server.requests[0].body, b"m v=1\nm v=2")

    def test_refused(self):
        server = self.serve(lambda r: (403, {"error": "\"bob\" user is not authorized to write to database"}))
        with self.assertRaisesRegex(InfluxError, "not authorized"):
            Influx(server.url, "bob", SECRET, major=1).write("db", "m v=1")

    def test_a_sub_path_of_a_proxy(self):
        server = self.serve(lambda r: (204, ""))
        Influx(server.url + "/influx/", major=1).write("db", "m v=1")
        self.assertEqual(server.requests[0].path, "/influx/write")


if __name__ == "__main__":
    unittest.main()
