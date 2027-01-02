"""Stand-ins for what a setup talks to: InfluxDB 1.x, Grafana, systemd and the disk. test_goback.py puts them together.

World.send takes the place of http.send, so the real clients are used. A server here answers as the real one does to what LTFA asks; the
parts of live_setup.py and live_localstack.py ask the real ones the same.
"""
import base64
import builtins
import contextlib
import errno
import io
import json
import os
import re
import shutil
import time
import tomllib
from collections.abc import Callable, Iterator
from datetime import UTC, datetime
from email.message import Message
from unittest import mock
from urllib.parse import parse_qs, unquote, urlsplit

from ltfa import collector, localstack, paths
from ltfa import http as web
from ltfa.collector import UNIT
from ltfa.localstack import GRAFANA, INFLUXDB, PORT

SERVER, BOARD = "http://10.0.0.5:8086", "http://10.0.0.5:3000"


class Disk:
    """Files are made on it until it is full: from write number full_at on, and from fill() on, nothing new fits. What needs no space still
    works, as on a real one: renaming, deleting, and opening a file that is there."""

    def __init__(self):
        self.writes, self.full_at, self.full = 0, 0, False

    def fill(self) -> None:
        self.full = True

    def empty(self) -> None:
        self.writes, self.full_at, self.full = 0, 0, False

    def write(self, path: object) -> None:
        self.writes += 1
        self.full |= self.writes == self.full_at
        if self.full:
            raise OSError(errno.ENOSPC, os.strerror(errno.ENOSPC), str(path))

    @contextlib.contextmanager
    def watched(self) -> Iterator[None]:
        real = {"open": builtins.open, "os": os.open, "mkdir": os.mkdir, "symlink": os.symlink, "link": os.link}

        def opened(file, mode="r", *a, **k):
            if not isinstance(file, int) and (set(mode) & set("wx+") or "a" in mode and not os.path.exists(file)):
                self.write(file)
            return real["open"](file, mode, *a, **k)

        def os_open(path, flags, *a, **k):
            if flags & os.O_CREAT and not os.path.exists(path):
                self.write(path)
            return real["os"](path, flags, *a, **k)

        def made(name: str) -> Callable:
            def make(*a, **k):
                place = a[0] if name == "mkdir" else a[1]
                if not os.path.lexists(place):          # else it is refused for that
                    self.write(place)
                return real[name](*a, **k)
            return make
        usage = shutil.disk_usage
        with mock.patch.object(shutil, "disk_usage", lambda path: mock.Mock(free=0) if self.full else usage(path)), mock.patch.object(builtins, "open", opened), mock.patch.object(io, "open", opened), mock.patch.object(os, "open", os_open), \
                mock.patch.object(os, "mkdir", made("mkdir")), mock.patch.object(os, "symlink", made("symlink")), mock.patch.object(os, "link", made("link")):
            yield


def answer(status: int, data: object = None, **headers: str) -> web.Response:
    message = Message()
    for name, value in headers.items():
        message[name.replace("_", "-")] = value
    return web.Response(status, message, b"" if data is None else json.dumps(data).encode())


def stamp(seconds: float) -> str:
    return datetime.fromtimestamp(seconds, UTC).isoformat().replace("+00:00", "Z")


class InfluxDB:
    """An InfluxDB 1.x: accounts, databases with their history, registrations and the values of each PC."""

    def __init__(self, **users: str):
        self.users = {name: [password, True] for name, password in users.items()}
        self.grants: dict[tuple[str, str], str] = {}                    # user, database: READ, WRITE or ALL PRIVILEGES
        self.databases: dict[str, str] = {}                             # name: duration
        self.points: dict[str, list[dict]] = {}                         # by database: registrations and keys
        self.values: dict[str, list[tuple[str, float]]] = {}            # by database: host and time
        self.shortened: list[str] = []
        self.down = False
        self.before_select = lambda: None

    def send(self, method: str, path: str, query: dict[str, str], headers: dict[str, str], body: str) -> web.Response:
        if self.down:
            raise web.ClientError("InfluxDB does not answer.")
        if path == "/ping":
            return answer(204, X_Influxdb_Version="1.13.2")
        user, _, password = base64.b64decode(headers.get("Authorization", "Basic ").split(" ")[1]).decode().partition(":")
        if user not in self.users or self.users[user][0] != password:
            return answer(401, {"error": "authorization failed"})
        database = query.get("db", "")
        if path == "/write":
            if not self.may(user, database, "WRITE"):
                return answer(403, {"error": "not authorized to write"})
            if database not in self.databases:
                return answer(404, {"error": "database not found"})
            for line in body.splitlines():
                self.write(database, line)
            return answer(204)
        return self.query(user, query.get("db", ""), query["q"])

    def may(self, user: str, database: str, right: str) -> bool:
        return self.users[user][1] or self.grants.get((user, database)) in (right, "ALL PRIVILEGES")

    def write(self, database: str, line: str) -> None:
        name, host, fields, at = re.fullmatch(r"(\w+),host=(\S+) (.*) (\d+)", line).groups()
        values = {k: v[1:-1] if v.startswith('"') else int(v[:-1]) for k, v in re.findall(r'(\w+)=("[^"]*"|\d+i)', fields)}
        self.points[database].append({"_": name, "host": host, "time": stamp(int(at) / 1e9), **values})

    def query(self, user: str, database: str, q: str) -> web.Response:
        def rows(*found: dict) -> web.Response:
            return answer(200, {"results": [{"series": [{"columns": list(f), "values": [list(f.values())]} for f in found]}]})

        def refused(text: str) -> web.Response:
            return answer(200, {"results": [{"error": text}]})
        names = [n.replace('\\"', '"') for n in re.findall(r'"([^"]*)"', q)]
        if re.match("SELECT|SHOW (MEASUREMENTS|TAG)", q):
            if not self.may(user, database, "READ"):
                return answer(403, {"error": f"{user} not authorized to read"})
            if database not in self.databases:
                return refused(f"database not found: {database}")
            self.before_select()
            if 'FROM "wtf_pc' in q:
                kept = [p for p in self.points[database] if p["_"] == re.search(r'FROM "(\w+)"', q)[1]]
                return rows(*sorted(kept, key=lambda p: p["time"], reverse=True))
            values = self.values[database]
            if limit := re.search(r"time <= (\d+)", q):
                values = [v for v in values if v[1] * 1e9 <= int(limit[1])]
            if host := re.search(r"\"host\" = '([^']*)'", q):
                values = [v for v in values if v[0] == host[1]]
            last = {host: max(t for h, t in values if h == host) for host, _ in values}
            if q.startswith("SHOW TAG"):
                return rows(*({"key": "host", "value": host} for host in last if "wtf_sensor" in q))
            return rows(*({"host": host, "time": stamp(at), "v": 1} for host, at in last.items() if "wtf_collector_health" in q))
        if not self.users[user][1]:
            return answer(403, {"error": "requires admin privilege"})
        if q == "SHOW USERS":
            return rows(*({"user": name, "admin": admin} for name, (_, admin) in self.users.items()))
        if q == "SHOW DATABASES":
            return rows(*({"name": name} for name in self.databases))
        if q.startswith("SHOW RETENTION"):
            return rows({"name": "autogen", "duration": self.databases[names[0]], "shardGroupDuration": "24h0m0s", "default": True})
        if q.startswith("SHOW GRANTS"):
            return rows(*({"database": db, "privilege": right} for (name, db), right in self.grants.items() if name == names[0]))
        if q.startswith("CREATE DATABASE"):
            days = re.search(r"DURATION (\d+)d SHARD", q)
            self.databases[names[0]], self.points[names[0]], self.values[names[0]] = f"{int(days[1]) * 24}h0m0s" if days else "0s", [], []
        elif q.startswith("ALTER RETENTION"):
            said = re.search(r"DURATION (\S+) SHARD", q)[1]
            hours = 0 if said == "INF" else int(said[:-1]) * 24 if said.endswith("d") else int(said.split("h")[0])
            had = int(self.databases[names[1]].split("h")[0].rstrip("s"))
            if hours and (not had or hours < had):
                self.shortened.append(names[1])
            self.databases[names[1]] = f"{hours}h0m0s" if hours else "0s"
        elif q.startswith("CREATE USER"):
            self.users[names[0]] = [re.search("PASSWORD '([^']*)'", q)[1], "ALL PRIVILEGES" in q]
        elif q.startswith("SET PASSWORD"):
            self.users[names[0]][0] = re.search("= '([^']*)'", q)[1]
        elif q.startswith("DROP USER"):
            del self.users[names[0]]
            self.grants = {k: v for k, v in self.grants.items() if k[0] != names[0]}
        elif q.startswith("GRANT"):
            self.grants[names[1], names[0]] = q.split(" ON ")[0][6:].replace("ALL", "ALL PRIVILEGES")
        elif q.startswith("REVOKE"):
            self.grants.pop((names[1], names[0]), None)
        else:
            raise AssertionError(q)
        return rows()


class Board:
    """A Grafana: datasources, folders and dashboards with their versions. Every token may do everything."""

    def __init__(self, world: "World"):
        self.world, self.down = world, False
        self.datasources: dict[str, dict] = {}
        self.folders: dict[str, str] = {}
        self.dashboards: dict[str, list[dict]] = {}

    def send(self, method: str, path: str, query: dict[str, str], body: dict) -> web.Response:
        if self.down:
            raise web.ClientError("Grafana does not answer.")
        parts = path.strip("/").split("/")[1:]
        what, name = parts[0], unquote(parts[-1])
        if what == "health":
            return answer(200, {"database": "ok", "version": self.world.grafana() if self is self.world.board else "13.4.1"})
        if what in ("user", "org"):
            return answer(200, {"login": "sa", "name": "Main", "id": 1})
        if what == "access-control":
            return answer(200, {"dashboards:create": ["*"], "folders:create": ["*"], "dashboards:write": ["*"]})
        if what == "folders":
            if method == "POST":
                self.folders[body["uid"]] = body["title"]
            return answer(200 if (body or {}).get("uid", name) in self.folders else 404, {"uid": name, "title": self.folders.get(name)})
        if what == "datasources":
            return self.datasource(method, parts, name, query, body)
        if parts[1:] == ["db"]:
            one = dict(body["dashboard"])
            versions = self.dashboards.setdefault(one["uid"], [])
            one["version"] = len(versions) + 1
            versions.append({"dashboard": one, "meta": {"folderUid": body.get("folderUid", "")}, "message": body["message"]})
            return answer(200, {"uid": one["uid"], "url": "/d/" + one["uid"]})
        versions = self.dashboards.get(parts[2])
        if not versions:
            return answer(404)
        if method == "DELETE":
            del self.dashboards[parts[2]]
            return answer(200, {})
        if "versions" in parts:
            return answer(200, {"versions": [{"version": n, "message": v["message"], "data": v["dashboard"]} for n, v in enumerate(versions, 1)]})
        return answer(200, versions[-1])

    def datasource(self, method: str, parts: list[str], name: str, query: dict[str, str], body: dict) -> web.Response:
        if method == "POST":
            self.datasources[body["name"]] = {**body, "uid": f"uid{len(self.datasources)}-{body['name']}"}
            return answer(200, {"datasource": self.datasources[body["name"]]})
        if len(parts) == 1:
            return answer(200, list(self.datasources.values()))
        if parts[-1] == "health":
            return answer(200, {"status": "OK"})
        if parts[1] == "name":
            return answer(200, self.datasources[name]) if name in self.datasources else answer(404)
        if parts[1] == "proxy":
            one = next(d for d in self.datasources.values() if d["uid"] == unquote(parts[3]))
            sign = base64.b64encode(f"{one['user']}:{one['secureJsonData']['password']}".encode()).decode()
            there = (self.world.influx.get(web.address(one["url"])) or self.world.here).send("GET", "/query", query, {"Authorization": "Basic " + sign}, "")
            return answer(there.status if there.status == 200 else 400, there.json())
        uid = next((n for n, d in self.datasources.items() if d["uid"] == name), None)
        if method == "DELETE" and uid:
            del self.datasources[uid]
        return answer(200 if uid else 404, {"status": "OK"})


class World:
    """The servers, systemd and the part that runs as root."""

    def __init__(self):
        self.influx, self.boards = {SERVER: InfluxDB(root="r00t")}, {BOARD: Board(self)}
        self.here, self.board = InfluxDB(), Board(self)     # those on this PC, which answer while their services run
        self.asked, self.fail_at = 0, 0                     # requests to servers and systemd, and the one that gets no answer
        self.enabled: dict[str, str] = {}
        self.active: set[str] = set()
        self.root: str | None = None
        self.disk = Disk()
        self.sends = True                                   # the collector's values arrive
        self.sender: tuple[dict, str, str] | None = None    # its settings, user and password
        self.restarts: list[str] = []
        for server in (self.here, *self.influx.values()):
            server.before_select = self.collect

    def local(self, url: str) -> tuple[object, str] | None:
        """The server of this PC behind an address, and the unit that has to run for it."""
        for unit, server, file, port in ((PORT, self.here, paths.user_units_dir() / PORT, r"ListenStream=127.0.0.1:(\d+)"),
                                         (GRAFANA, self.board, paths.grafana_conf(), r"http_port = (\d+)")):
            if file.exists() and f"http://127.0.0.1:{re.search(port, file.read_text())[1]}" == url:
                return server, unit
        return None

    def send(self, method: str, url: str, what: str, *, headers: dict | None = None, body: bytes | None = None, timeout: float = 0) -> web.Response:
        self.ask(web.ClientError)
        parts = urlsplit(url)
        base, query = f"{parts.scheme}://{parts.netloc}", {k: v[0] for k, v in parse_qs(parts.query).items()}
        server = {**self.influx, **self.boards}.get(base)
        if server is None:
            server, unit = self.local(base) or (None, "")
            if unit not in self.active or INFLUXDB not in self.active:
                raise web.ClientError(f"Cannot reach {what} at {base}.")
        text = (body or b"").decode()
        if "form-urlencoded" in (headers or {}).get("Content-Type", ""):
            query |= {k: v[0] for k, v in parse_qs(text).items()}
        changes = method != "GET" if isinstance(server, Board) else parts.path == "/write" or not re.match("SELECT|SHOW|$", query.get("q", ""))
        if changes and self.disk.full and server in (self.here, self.board):
            return answer(500, {"error": "no space left on device", "message": "database or disk is full"})
        if isinstance(server, Board):
            return server.send(method, parts.path, query, json.loads(text) if text else None)
        return server.send(method, parts.path, query, headers or {}, text)

    def ask(self, error: type[Exception]) -> None:
        self.asked += 1
        if self.asked == self.fail_at:
            raise error("made up")

    def ask_influxdb(self, path: str, statement: str = "", login: tuple[str, str] | None = None) -> tuple[int, dict]:
        self.ask(ConnectionRefusedError)
        if INFLUXDB not in self.active:
            raise ConnectionRefusedError
        if path == "/ping":
            return 204, {}
        if statement.startswith("CREATE USER") and self.disk.full:
            return 500, {}
        if statement.startswith("CREATE USER") and not self.here.users:
            self.here.users[localstack.ADMIN] = [re.search("PASSWORD '(.*)' WITH", statement)[1], True]
            return 200, {}
        sign = base64.b64encode(":".join(login or ("", "")).encode()).decode()
        got = self.here.send("GET", "/query", {"q": statement}, {"Authorization": "Basic " + sign}, "")
        return got.status, {"results": [{"series": [{"values": [[u, admin] for u, (_, admin) in self.here.users.items()]}]}]}

    def collect(self) -> None:
        """What the collector sent since somebody looked last: with the settings, sign-in and name that it read when it was started."""
        if UNIT not in self.active or not self.sends:
            return
        conf, user, password = self.sender
        out, host = conf["outputs"]["influxdb"][0], conf["agent"]["hostname"]
        found = self.local(out["urls"][0])
        server = self.influx.get(out["urls"][0]) or found and found[0]
        if server and not (server is self.here and self.disk.full) and server.users.get(user, [""])[0] == password and server.may(user, out["database"], "WRITE"):
            values = server.values[out["database"]]
            # Later than the last one also when the clock of a virtual machine is set back, for which a test does not wait.
            values.append((host, max([time.time(), *(at + 0.001 for name, at in values if name == host and at < time.time() + 60)])))

    def systemctl(self, verb: str, *units: str, check: bool = True) -> str:
        if check:
            self.ask(collector.CollectorError)
        if verb == "show":
            unit, there = units[-1], (paths.user_units_dir() / units[-1]).exists()
            return {"--property=ActiveState": "active" if unit in self.active else "inactive", "--property=MainPID": "0",
                    "--property=FragmentPath": str(paths.user_units_dir() / unit) if there else "",
                    "--property=UnitFileState": self.enabled.get(unit, "disabled") if there else ""}.get(units[0], "")
        for unit in units:
            if verb in ("start", "restart"):
                if not (paths.user_units_dir() / unit).exists():
                    raise collector.CollectorError(f"Unit {unit} not found")
                if unit == GRAFANA and not self.opens_its_data():
                    self.active.discard(unit)               # it ends at once, which systemctl does not tell
                    continue
                if unit == UNIT and (verb == "restart" or unit not in self.active):
                    self.sender = (tomllib.loads(paths.telegraf_conf().read_text(encoding="utf-8")),
                                   *((collector.secrets_dir() / name).read_text() for name in ("influx_user", "influx_password")))
                self.active.add(unit)
                self.restarts.append(unit)
                if unit == GRAFANA:
                    # Provisioned at its start, from the file that localstack wrote.
                    text = localstack._datasource_file().read_text()
                    self.board.datasources["PC Metrics"] = {"name": "PC Metrics", "uid": localstack.DATASOURCE_UID, "type": "influxdb",
                                                            "url": re.search("url: (.*)", text)[1], "user": "grafana",
                                                            "jsonData": {"dbName": json.loads(re.search("dbName: (.*)", text)[1])},
                                                            "secureJsonData": {"password": (paths.influxdb_data_dir() / "secrets/grafana").read_text()}}
                elif unit == INFLUXDB:
                    (paths.influxdb_data_dir() / "meta").mkdir(exist_ok=True)
            elif verb == "stop":
                self.active.discard(unit)
            elif verb == "try-restart" and unit in self.active:
                self.restarts.append(unit)
            elif verb in ("enable", "disable"):
                if verb == "enable" and self.disk.full and self.enabled.get(unit) != "enabled":     # it makes a link
                    raise collector.CollectorError("systemctl --user enable failed: No space left on device")
                self.enabled[unit] = verb + "d"
        return ""

    def grafana(self) -> str:
        """The version of Grafana that its unit starts."""
        return re.search(r"grafana-(\d+\.\d+\.\d+)", (paths.user_units_dir() / GRAFANA).read_text())[1]

    def opens_its_data(self) -> bool:
        """A newer Grafana changes the database to its form, and an older one then ends at once."""
        database, mine = paths.grafana_data_dir() / "data/grafana.db", tuple(map(int, self.grafana().split(".")))
        there = tuple(map(int, database.read_text().split("."))) if database.exists() else (0,)
        if there < mine:
            database.parent.mkdir(exist_ok=True)
            database.write_text(self.grafana())
        return there <= mine
