"""InfluxDB 1.x, 2.x and 3.x over HTTP, as src/scripts/Influx.psm1 and src/setup-influxdb.ps1 use it.

1.x: user name and password. 2.x: API token and organization, data in a bucket. 3.x: API token, data in a database.
All three answer InfluxQL at /query?db=<database>.
"""
import base64
import json
import re
from dataclasses import dataclass, field
from urllib.parse import quote, urlencode

from . import http as web

__all__ = ["Influx", "InfluxError", "Login", "quote_ident", "quote_string"]


class InfluxError(web.ClientError):
    pass


def _quoted(value: str, mark: str) -> str:
    # InfluxDB reads a carriage return as a line break (which no literal may hold) and NUL as the end of the statement;
    # neither has an escape. The value is not named: it may be a password.
    if "\r" in value or "\0" in value:
        raise ValueError("InfluxQL cannot hold a carriage return or a NUL character.")
    return mark + value.replace("\\", "\\\\").replace(mark, "\\" + mark).replace("\n", "\\n") + mark


def quote_ident(name: str) -> str:
    """A name (database, user, measurement, tag) as a quoted InfluxQL identifier."""
    return _quoted(name, '"')


def quote_string(value: str) -> str:
    """A value as an InfluxQL string literal."""
    return _quoted(value, "'")


@dataclass(frozen=True)
class Login:
    """What create_user made. 1.x: user and password. 2.x and 3.x: token ('' when an existing one cannot be shown)."""
    user: str = ""
    password: str = field(default="", repr=False)
    token: str = field(default="", repr=False)
    created: bool = True           # False: the login was there already
    password_set: bool = True      # False: it was there and kept its password, so the one given may not be it
    right: str = ""                # 'read', 'write' or 'all' on the database
    full_access: bool = False      # InfluxDB 3: the token can do everything


class Influx:
    def __init__(self, url: str, user: str = "", password: str = "", token: str = "", org: str = "", *,
                 major: int | None = None, timeout: float = 30.0):
        try:
            self.url = web.base_url(url)
        except web.ClientError as error:
            raise InfluxError(str(error)) from None
        self.user, self._password, self._token, self.org = user, password, token, org
        self.timeout = timeout
        self._version: tuple[int, ...] | None = (major,) if major else None

    @property
    def unencrypted(self) -> bool:
        """Plain http to another PC: allowed on a home network, and for the caller to say."""
        return web.unencrypted(self.url)

    # ------------------------------------------------------------------ requests

    def _basic(self) -> str:
        return base64.b64encode(f"{self.user}:{self._password}".encode()).decode()

    def _secrets(self) -> tuple[str, ...]:
        return (self._password, self._token, self._basic() if self._password else "")

    def _auth(self, major: int) -> dict[str, str]:
        if major >= 2:
            if not self._token:
                raise InfluxError(f"InfluxDB {major}.x needs an API token.")
            return {"Authorization": f"Token {self._token}"}
        return {"Authorization": f"Basic {self._basic()}"} if self.user else {}

    def _send(self, method: str, path: str, headers: dict[str, str], body: bytes | None = None) -> web.Response:
        url = self.url + path
        try:
            response = web.send(method, url, "InfluxDB", headers=headers, body=body, timeout=self.timeout)
        except web.ClientError as error:
            raise InfluxError(str(error)) from None
        if 300 <= response.status < 400:
            raise InfluxError(str(web.redirect_error(url, response, "InfluxDB")), response.status)
        return response

    def _request(self, method: str, path: str, *, body: bytes | None = None, content_type: str = "",
                 accept: tuple[int, ...] = (), secrets: tuple[str, ...] = ()) -> web.Response:
        """A signed-in request. Raises on a status of 400 and more, unless it is in accept."""
        major = self.major
        headers = self._auth(major)
        if content_type:
            headers["Content-Type"] = content_type
        response = self._send(method, path, headers, body)
        if response.status >= 400 and response.status not in accept:
            raise self._error(response, secrets)
        return response

    def _error(self, response: web.Response, secrets: tuple[str, ...] = ()) -> InfluxError:
        status = response.status
        said = web.server_message(response, self._secrets() + secrets)
        if secrets and "parsing" in said:
            said = ""          # a parser error quotes part of the statement, which holds a password
        what = f" InfluxDB says: {said}" if said else ""
        if status == 401:
            hint = "Check the user name and password." if self.major == 1 else "Check the API token."
            return InfluxError(f"InfluxDB refused the sign-in (401). {hint}{what}", status)
        if status == 403:
            return InfluxError("This account may not do that (403). Use an administrator (1.x), an operator or all-access "
                               f"token (2.x) or the admin token (3.x).{what}", status)
        if status == 404:
            return InfluxError(f"Nothing of InfluxDB's answers there (404). Check the address.{what}", status)
        return InfluxError(f"InfluxDB refused the request ({status}).{what}", status)

    def _json(self, method: str, path: str, body=None, accept: tuple[int, ...] = ()) -> tuple[int, dict | list]:
        data = None if body is None else json.dumps(body).encode()
        response = self._request(method, path, body=data, content_type="application/json" if data else "", accept=accept)
        if response.status >= 400 or not response.body.strip():
            return response.status, {}
        answer = response.json()
        if not isinstance(answer, (dict, list)):
            raise InfluxError("The answer is not InfluxDB's. Check the address.", response.status)
        return response.status, answer

    # ------------------------------------------------------------------ version

    def version(self) -> tuple[int, ...]:
        """For instance (1, 13, 2); (3,) when InfluxDB 3 does not tell without a token. Asked once."""
        if self._version is None:
            self._version = self._detect()
        return self._version

    @property
    def major(self) -> int:
        return self.version()[0]

    def _detect(self) -> tuple[int, ...]:
        # Without the sign-in first: /ping normally needs none.
        response = self._send("GET", "/ping", {})
        if response.status == 401 and (response.headers.get("cluster-uuid") or "not authenticated" in response.text):
            if self._token:           # InfluxDB 3 wants a token even here
                response = self._send("GET", "/ping", {"Authorization": f"Token {self._token}"})
                if response.status == 401:
                    raise InfluxError("InfluxDB refused the sign-in (401). Check the API token.", 401)
            else:
                return (3,)
        elif response.status == 401 and (self._token or self.user):
            response = self._send("GET", "/ping", self._auth(2 if self._token else 1))
        if response.status == 401:
            raise InfluxError("InfluxDB wants a sign-in to tell its version. Give a user name and password (1.x) or an API "
                              "token (2.x, 3.x).", 401)
        data = response.json()
        text = response.headers.get("X-Influxdb-Version") or (data.get("version") if isinstance(data, dict) else "") or ""
        found = re.match(r"v?(\d+)(?:\.(\d+))?(?:\.(\d+))?", str(text))
        if response.status >= 300 or not found or int(found[1]) not in (1, 2, 3):
            raise InfluxError(f"What answers at {web.address(self.url)} is not a known InfluxDB (1.x, 2.x or 3.x). Check the "
                              "address, or choose the version.", response.status)
        return tuple(int(part) for part in found.groups() if part is not None)

    # ------------------------------------------------------------------ InfluxQL and writing

    def query(self, db: str, q: str) -> list[dict]:
        """One InfluxQL statement; one dict per row, with the series' tags. SELECT and SHOW are read, all else is posted."""
        return self._query(db, q)

    def _query(self, db: str, q: str, *, secrets: tuple[str, ...] = (), **more: str) -> list[dict]:
        values = {"q": q, **({"db": db} if db else {}), **more}
        words = q.split(None, 1)
        if words and words[0].upper() in ("SELECT", "SHOW"):
            response = self._request("GET", "/query?" + urlencode(values, quote_via=quote), secrets=secrets)
        else:      # in the body: a statement can hold a password, and servers log addresses
            response = self._request("POST", "/query", body=urlencode(values).encode(),
                                     content_type="application/x-www-form-urlencoded", secrets=secrets)
        data = response.json()
        try:
            result = data["results"][0]
            error = result.get("error")
        except (TypeError, KeyError, IndexError, AttributeError):
            raise InfluxError("The answer is not InfluxDB's. Check the address.", response.status) from None
        if error:
            said = str(error)
            if any(s and s in said for s in self._secrets() + secrets) or (secrets and "parsing" in said):
                said = "the statement was refused"
            raise InfluxError(f"InfluxDB: {said[:300]}", response.status)
        rows = []
        for series in result.get("series") or []:
            for values_ in series.get("values") or []:
                rows.append({**(series.get("tags") or {}), **dict(zip(series["columns"], values_))})
        return rows

    def write(self, db: str, lines: str) -> None:
        """Line protocol, written the way Telegraf does for this version."""
        if self.major == 1:
            path = "/write?" + urlencode({"db": db}, quote_via=quote)
        else:
            values = {"bucket": db, "precision": "ns"}
            if self.major == 2:
                values = {"org": self._need_org(), **values}
            path = "/api/v2/write?" + urlencode(values, quote_via=quote)
        self._request("POST", path, body=lines.encode(), content_type="text/plain; charset=utf-8")

    # ------------------------------------------------------------------ databases

    def databases(self) -> list[str]:
        """The databases (1.x, 3.x) or buckets (2.x) this sign-in sees."""
        if self.major == 1:
            return [row["name"] for row in self.query("", "SHOW DATABASES")]
        if self.major == 2:
            names: list[str] = []
            offset = 0
            while True:
                buckets = self._json("GET", f"/api/v2/buckets?limit=100&offset={offset}")[1].get("buckets") or []
                names += [b["name"] for b in buckets if b.get("type") != "system"]
                if len(buckets) < 100:
                    return names
                offset += 100
        return [row["iox::database"] for row in self._json("GET", "/api/v3/configure/database?format=json")[1]]

    def create_database(self, name: str, days: int = 0) -> bool:
        """
        Creates the database or bucket, keeping days of history (0: forever). True when it was made now; one that is there
        keeps its history. On 2.x the InfluxQL mapping of the same name is made as well.
        """
        if days < 0:
            raise ValueError("days cannot be negative")
        if self.major == 1:
            if name in self.databases():
                return False
            # In one statement: after a second one that failed, the database would be there and keep everything for ever.
            keep = f' WITH DURATION {int(days)}d SHARD DURATION 1d NAME "autogen"' if days else ""
            self.query("", f"CREATE DATABASE {quote_ident(name)}{keep}")
            return True
        if self.major == 3:
            body = {"db": name, **({"retention_period": f"{int(days)}d"} if days else {})}
            return self._json("POST", "/api/v3/configure/database", body, accept=(409,))[0] != 409
        org = self._org_id()
        bucket = self._bucket(org, name)
        made = bucket is None
        if bucket is None:
            rules = [{"type": "expire", "everySeconds": int(days) * 86400}] if days else []
            bucket = self._json("POST", "/api/v2/buckets", {"orgID": org, "name": name, "retentionRules": rules})[1]
        found = self._json("GET", "/api/v2/dbrps?" + urlencode({"orgID": org, "db": name}, quote_via=quote))[1]
        maps = [m for m in found.get("content") or [] if not m.get("virtual")]      # 2.x shows a made-up one per bucket too
        if not maps:
            self._json("POST", "/api/v2/dbrps", {"orgID": org, "bucketID": bucket["id"], "database": name,
                                                 "retention_policy": "autogen", "default": True})
        elif all(m.get("bucketID") != bucket["id"] for m in maps):
            raise InfluxError(f"The database name '{name}' is already mapped to another bucket, which is left as it is. "
                              "Give another bucket name.")
        return made

    def _need_org(self) -> str:
        if not self.org:
            raise InfluxError("InfluxDB 2.x needs the organization name.")
        return self.org

    def _org_id(self) -> str:
        name = self._need_org()
        answer = self._json("GET", "/api/v2/orgs?" + urlencode({"org": name}, quote_via=quote), accept=(404,))[1]
        orgs = answer.get("orgs") or []
        if not orgs:
            raise InfluxError(f"InfluxDB has no organization '{name}' that this token sees. Check the name.", 404)
        return orgs[0]["id"]

    def _bucket(self, org: str, name: str) -> dict | None:
        # 2.x answers 404 for a bucket name that does not exist.
        answer = self._json("GET", "/api/v2/buckets?" + urlencode({"orgID": org, "name": name}, quote_via=quote), accept=(404,))[1]
        return next(iter(answer.get("buckets") or []), None)

    # ------------------------------------------------------------------ logins

    def create_user(self, name: str, password: str, db: str, right: str, *, reset: bool = False) -> Login:
        """
        A login of its own with right 'read', 'write' or 'all' on db.

        1.x: a user with this password. One that is there keeps its password (unless reset) and any right it has on db, as
        a grant would replace it. 2.x: a new token for db. 3.x: a token named wintelefluxana-<name>, which has full access;
        one that is there cannot be shown again. password is used on 1.x only.
        """
        right = right.lower()
        if right not in ("read", "write", "all"):
            raise ValueError("right is 'read', 'write' or 'all'")
        major = self.major
        if major == 1:
            return self._user(name, password, db, right, reset)
        if major == 3:
            status, answer = self._json("POST", "/api/v3/configure/token/named_admin",
                                        {"token_name": f"wintelefluxana-{name}"}, accept=(409,))
            if status == 409:
                return Login(created=False, password_set=False, right="all", full_access=True)
            return Login(token=answer["token"], right="all", full_access=True)
        org = self._org_id()
        bucket = self._bucket(org, db)
        if bucket is None:
            raise InfluxError(f"InfluxDB has no bucket '{db}' that this token sees. Create it first.", 404)
        resource = {"type": "buckets", "id": bucket["id"], "orgID": org}
        actions = ["read", "write"] if right == "all" else [right]
        answer = self._json("POST", "/api/v2/authorizations", {
            "orgID": org, "description": f"wintelefluxana {name} ({right} {db})",
            "permissions": [{"action": action, "resource": resource} for action in actions]})[1]
        return Login(token=answer["token"], right=right)

    def _user(self, name: str, password: str, db: str, right: str, reset: bool) -> Login:
        if not password:
            raise InfluxError(f"A password is needed for the InfluxDB user '{name}'.")
        if ":" in name:
            raise InfluxError("An InfluxDB user name cannot hold a colon: signing in would split it there.")
        user, database = quote_ident(name), quote_ident(db)
        there = any(row.get("user") == name for row in self.query("", "SHOW USERS"))
        grant = f"GRANT {'ALL' if right == 'all' else right.upper()} ON {database} TO {user}"
        if not there:
            secrets = (password, quote_string(password)[1:-1])
            self._query("", f"CREATE USER {user} WITH PASSWORD {quote_string(password)}", secrets=secrets)
            self.query("", grant)
            return Login(user=name, password=password, right=right)
        if reset:
            secrets = (password, quote_string(password)[1:-1])
            self._query("", f"SET PASSWORD FOR {user} = {quote_string(password)}", secrets=secrets)
        has = ""
        for row in self.query("", f"SHOW GRANTS FOR {user}"):
            if row.get("database") == db and not str(row.get("privilege", "")).startswith("NO"):
                has = str(row["privilege"]).split()[0].lower()       # READ, WRITE, ALL PRIVILEGES
        if not has:
            self.query("", grant)
        return Login(user=name, password=password, created=False, password_set=reset, right=has or right)

    # ------------------------------------------------------------------ what is recorded

    def hosts(self, db: str) -> dict[str, str]:
        """
        The PCs with data in db: name to the source that wrote last ('kernel': a Linux PC; 'lhm' or 'hwinfo': Windows).
        """
        health = 'SELECT last("written") FROM "wtf_collector_health"{} GROUP BY "host", "source"'
        try:
            rows = self._query(db, health.format(""), epoch="s")
        except InfluxError as error:
            # InfluxDB 3 Core refuses a query over more files than its limit ("would exceed file limit of 432 parquet
            # files"). Only that is answered with less: after any other failure a PC off for three days would be left out.
            if self.major != 3 or "file limit" not in str(error):
                raise
            rows = self._query(db, health.format(" WHERE time > now() - 72h"), epoch="s")
        found: dict[str, str] = {}
        newest: dict[str, int] = {}
        for row in rows:
            host = row.get("host") or ""
            if host and row["time"] >= newest.get(host, row["time"]):
                newest[host], found[host] = row["time"], row.get("source") or ""
        # 1.x data has no source tag; it came from HWiNFO.
        for row in self.query(db, 'SHOW TAG VALUES FROM "hwinfo" WITH KEY = "host"'):
            found.setdefault(row["value"], "hwinfo")
        return found
