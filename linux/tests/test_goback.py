"""The way back as a whole: setup fails, or is killed, at every step with every kind of changed choice, and then everything is as it was.

setup.py, localstack.py, collector.py, program.py, dashboards.py and both HTTP clients are the real ones. Stand-ins: systemd, the two
servers behind web.send (World), the downloads, PowerShell, the sensors and the part that runs as root. The same with real servers: the
part "back" of live_setup.py. What may differ afterwards has to be in the table at the top of setup.py, and named by setup.
"""
import base64
import contextlib
import copy
import json
import os
import re
import shutil
import time
import tomllib
import unittest
from datetime import UTC, datetime
from email.message import Message
from pathlib import Path
from unittest import mock
from urllib.parse import parse_qs, unquote, urlsplit

from ltfa import collector, dashboards, downloads, localstack, paths, pcidentity, program, rootpart, setup
from ltfa import http as web
from ltfa import settings as store
from ltfa.collector import UNIT
from ltfa.localstack import GRAFANA, INFLUXDB, PORT
from ltfa.settings import EXISTING, LOCAL, Login, Settings
from ltfa.setup import Choices, SetupError
from tests.test_setup import Home

POSIX = os.name == "posix"
SERVER, BOARD = "http://10.0.0.5:8086", "http://10.0.0.5:3000"
HOST = setup.socket.gethostname()
X_ID = "1f0e6c1a-5a51-4c7e-9a10-3b1f5b0c2d4e"


class Killed(BaseException):
    """The run ends here, without a chance to clean up."""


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
            return answer(200, {"database": "ok", "version": "13.4.1"})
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
        self.sends = True                                   # the collector's values arrive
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
        if isinstance(server, Board):
            return server.send(method, parts.path, query, json.loads(text) if text else None)
        if "form-urlencoded" in (headers or {}).get("Content-Type", ""):
            query |= {k: v[0] for k, v in parse_qs(text).items()}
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
        if statement.startswith("CREATE USER") and not self.here.users:
            self.here.users[localstack.ADMIN] = [re.search("PASSWORD '(.*)' WITH", statement)[1], True]
            return 200, {}
        sign = base64.b64encode(":".join(login or ("", "")).encode()).decode()
        got = self.here.send("GET", "/query", {"q": statement}, {"Authorization": "Basic " + sign}, "")
        return got.status, {"results": [{"series": [{"values": [[u, admin] for u, (_, admin) in self.here.users.items()]}]}]}

    def collect(self) -> None:
        """What the collector sent since somebody looked last: with the settings, sign-in and name that are in its files now."""
        if UNIT not in self.active or not self.sends:
            return
        conf = tomllib.loads(paths.telegraf_conf().read_text(encoding="utf-8"))
        out, secret = conf["outputs"]["influxdb"][0], lambda name: (collector.secrets_dir() / name).read_text()
        found = self.local(out["urls"][0])
        server = self.influx.get(out["urls"][0]) or found and found[0]
        if server.users.get(secret("influx_user"), [""])[0] == secret("influx_password") and server.may(secret("influx_user"), out["database"], "WRITE"):
            values, host = server.values[out["database"]], conf["agent"]["hostname"]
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
                self.active.add(unit)
                self.restarts.append(unit)
                if unit == GRAFANA:
                    (paths.grafana_data_dir() / "data").mkdir(exist_ok=True)
                    (paths.grafana_data_dir() / "data/grafana.db").touch()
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
            elif verb in ("enable", "disable"):
                self.enabled[unit] = verb + "d"
        return ""


@unittest.skipUnless(POSIX, "setup needs Linux")
class Back(Home):
    def setUp(self):
        super().setUp()
        self.kind = None
        self.use(mock.patch.dict(os.environ, {"XDG_RUNTIME_DIR": str(self.home / "run")}))
        self.world = world = World()
        source = self.home.parent / "program"               # a small one: it is copied at every run
        for name in ("ltfa", "root", "src/scripts"):
            (source / name).mkdir(parents=True)
            (source / name / "file").write_text("of this version")
        (source / "dependencies.json").write_text("{}")
        (source / "src/VERSION").write_text("2.0.0")
        self.source = source
        versions = {"telegraf": "1", "powershell": "7", "influxdb": "1.13.2", "grafana": "13.4.1"}

        def fetch(name, into, progress=None):
            folder = into / f"{name}-{versions[name]}"
            folder.mkdir(parents=True, exist_ok=True)
            return folder
        self.versions = versions

        def generate(scan, into, host, kinds, powershell, files, datasource):
            made = {}
            for kind in kinds:
                made[kind] = into / dashboards.FILES[kind]
                made[kind].write_text(json.dumps({"uid": f"{kind}-{host}".lower(), "title": kind, "panels": [datasource, program.version(files), self.content],
                                                  "templating": {"list": [{"name": "host", "type": "constant", "query": host}]}}))
            return dashboards.Made(made, [])
        self.content = "first"

        def root(version):
            def act(*_):
                world.root = version
                return []
            return act
        for what, changes in ((web, {"send": world.send}), (program, {"HERE": source}),
                              (collector, {"systemctl": world.systemctl, "hardware": lambda: ("CPU", "GPU"), "wait_for_services": lambda: [],
                                           "missing": lambda services: [], "scan": lambda into, tree: into.write_text('{"readings": [1]}')}),
                              (localstack, {"_systemctl": world.systemctl, "_ask_influxdb": world.ask_influxdb, "_check_system": lambda: None, "_apart": lambda pid: True,
                                            "_listeners": lambda ipv4=False: {}, "_healthy": lambda url: GRAFANA in world.active, "_sockets": lambda pid: set(),
                                            "_listening": lambda pid: set(range(3000, 3100)), "_new_token": lambda url, password: "token",
                                            "_grafana_up": lambda: "13.4.1" if GRAFANA in world.active else None}),
                              (downloads, {"fetch": fetch, "pins": lambda: {n: downloads.Pin(n, v, "", "", 1, "", "bin/" + n) for n, v in versions.items()}}),
                              (dashboards, {"generate": generate}), (setup, {"ARRIVE": 2}),
                              (rootpart, {"installed_version": lambda: world.root, "install_root_part": root("2.0.0"), "update_root_part": root("2.0.0"),
                                          "remove_root_part": root(None), "has_password": lambda: True,
                                          "service_states": lambda: {s: "active" for s in rootpart.SERVICES}})):
            self.use(mock.patch.multiple(what, **changes))
        self.use(mock.patch.object(collector.time, "sleep", lambda s: None))
        self.use(mock.patch.object(os, "fsync", lambda handle: None))
        ensure_key = pcidentity.ensure_key
        self.use(mock.patch.object(pcidentity, "ensure_key", lambda *a: ensure_key(*a, pause=lambda s: None)))
        monotonic = iter(range(10**9))
        self.use(mock.patch.object(collector.time, "monotonic", lambda: next(monotonic) / 10))

    # ------------------------------------------------------------------ what there is

    def picture(self) -> dict[str, object]:
        """Everything that setup can change, but for the recorded values and when a registration was written."""
        servers = {"this PC": (self.world.here, self.world.board), "elsewhere": (self.world.influx[SERVER], self.world.boards[BOARD])}
        found = {"files": {n: t for n, t in self.files().items() if not re.search(r"ltfa/(influxdb|grafana)/(data|meta)|/tools/", n)},
                 "modes": {n: (self.home / n).stat().st_mode & 0o777 for n in self.files() if "secret" in n},
                 "runs": {u for u in self.world.active}, "starts": {u for u, state in self.world.enabled.items() if state == "enabled"},
                 "services": self.world.root, "status": store.load_settings() and setup.status()["state"]}
        if GRAFANA not in self.world.active:                # it reads the file that localstack wrote, which is in files, at its next start
            self.world.board.datasources.pop("PC Metrics", None)
        for name, (influx, board) in servers.items():
            found |= {f"{name}: accounts": copy.deepcopy(influx.users), f"{name}: rights": dict(influx.grants), f"{name}: history": dict(influx.databases),
                      f"{name}: datasources": copy.deepcopy(board.datasources), f"{name}: folders": dict(board.folders),
                      f"{name}: dashboards": {uid: ({k: v for k, v in versions[-1]["dashboard"].items() if k != "version"}, versions[-1]["meta"])
                                              for uid, versions in board.dashboards.items()},
                      f"{name}: PCs": {db: {(p.name, p.id, p.mark, p.model, p.current) for p in pcidentity.known_pcs(
                          pcidentity.Database(True, tuple(x for x in points if x["_"] == "wtf_pc")), datetime.now(UTC))} for db, points in influx.points.items()}}
        return found

    def assert_same(self, before: dict, after: dict, left: str) -> None:
        """Nothing differs but what setup named, by the words of the table in setup.py."""
        for what, was in before.items():
            now = after[what]
            if was == now:
                continue
            if what == "services" and "system services" in left:
                continue
            new = {k: v for k, v in now.items() if was.get(k, None) != v} if isinstance(now, dict) else now - was if isinstance(now, set) else now
            gone = {k: v for k, v in was.items() if k not in now} if isinstance(was, dict) else was - now if isinstance(was, set) else was
            self.assertFalse(gone, f"{what}: gone")
            if what.endswith(("history", "PCs", "rights")):           # of databases that are new, or names
                for key, value in new.items():
                    database = key[1] if what.endswith("rights") else key
                    if what.endswith("rights") and f"the InfluxDB account {key[0]}" in left:
                        continue
                    if f"the new database {database}" in left or "what InfluxDB and Grafana on this PC keep" in left and what.startswith("this PC"):
                        continue
                    if what.endswith("PCs"):
                        self.assertLessEqual(was[key], value, f"{what}: {key}")           # the PCs of before still count
                    names = {p[0] for p in value - was[key]} if what.endswith("PCs") else set()
                    self.assertTrue(names and all(f"the name {n} in the database {database}" in left for n in names), f"{what}: {key} {value} against {was.get(key)}")
                continue
            if what.endswith("folders"):
                self.assertTrue(all(f"the folder {title} in Grafana" in left for title in new.values()), (new, left))
                continue
            if what.endswith(("accounts", "datasources")) and what.startswith("elsewhere"):
                named = "the InfluxDB account {}" if what.endswith("accounts") else "the datasource {} in Grafana"
                new = {k: v for k, v in new.items() if k in was or named.format(k) not in left}
            if what.startswith("this PC") and "what InfluxDB and Grafana on this PC keep" in left:
                continue
            if what in ("files", "modes"):
                new = {n: v for n, v in new.items() if not (n.endswith("ltfa/pc.json") and n not in was and "the name " in left)
                       and not ("what InfluxDB and Grafana" in left and re.search("ltfa/(influxdb|grafana)", n))}
            self.assertFalse({k: (was.get(k), v) for k, v in new.items()} if isinstance(new, dict) else new, f"{what}: new or other")

    # ------------------------------------------------------------------ installs, and choices that change them

    def elsewhere(self, **more) -> dict:
        return dict(influx_url=SERVER, grafana_url=BOARD, grafana=Login(token="g"), influx_admin=Login("root", "r00t")) | more

    def other_pc(self) -> None:
        """A PC called server, off since yesterday, in every database there is."""
        for influx in (self.world.here, self.world.influx[SERVER]):
            for database in influx.databases:
                influx.points[database].append({"_": "wtf_pc", "host": "server", "time": stamp(time.time() - 86400), "id": X_ID, "platform": "linux",
                                                "os_name": "server", "hardware": "ab" * 32, "model": "Other; Other", "version": "1.9.0"})
                influx.values[database].append(("server", time.time() - 86400))

    def install(self, mode: str, paused: bool = False) -> None:
        setup.run(Choices(**(self.elsewhere() if mode == EXISTING else dict(mode=LOCAL, days=0))))
        self.other_pc()
        if paused:
            setup.pause()
        for influx in (self.world.here, self.world.influx[SERVER]):
            influx.shortened.clear()

    def changes(self, mode: str) -> dict[str, dict]:
        """Every kind of choice that an install can be changed with."""
        drive = self.home.parent / "drive"
        drive.mkdir(exist_ok=True)
        both = {"none": {}, "another PC": dict(continue_pc="server"), "a new name": dict(pc_name="new-name"), "dashboards": dict(dashboards=("Phone", "AllPCs")),
                "without the system services": dict(system_services=False)}
        if mode == LOCAL:
            return both | {"shorter": dict(days=1), "shared": dict(lan=True), "a new database": dict(database="games"),
                           "other servers": self.elsewhere(), "all": dict(days=1, lan=True, database="games", pc_name="new-name", dashboards=("Full",))}
        return both | {"a new database": self.elsewhere(database="games"), "this PC": dict(mode=LOCAL), "a drive": dict(mode=LOCAL, data_folder=drive),
                       "its own sign-in": dict(influx_read=Login("root", "r00t")),
                       "all": self.elsewhere(database="games", continue_pc="", pc_name="new-name", dashboards=("Full", "Case"), days=5)}

    def fails(self, step: str, choices: dict, error: BaseException) -> str:
        """What setup names as still there when this step fails after its work."""
        real = getattr(setup._Run, "_" + step)

        def worse(run):
            with contextlib.suppress(setup._Skip):
                real(run)
            raise error
        said = []
        with mock.patch.object(setup._Run, "_" + step, worse), self.assertRaises(type(error) if isinstance(error, Killed) else (SetupError, type(error))):
            if isinstance(error, Killed):
                with mock.patch.object(setup._Run, "_failed", lambda run, e: (_ for _ in ()).throw(e)):
                    setup.run(Choices(**choices), said.append)
            else:
                setup.run(Choices(**choices), said.append)
        if isinstance(error, Killed):
            localstack._undoable = False                    # the next run is a process of its own
        return said[-1].detail if said and said[-1].state == "undone" else ""

    def as_new(self, mode: str, paused: bool = False) -> None:
        """Another PC, as it is after an install, with other servers. Of the same kind as the last one it is a copy of that."""
        kept = self.home.parent / "kept"
        if self.kind != (mode, paused):
            self.doCleanups()
            self.setUp()
            self.install(mode, paused)
            self.kind, kept, self.world_then = (mode, paused), self.home.parent / "kept", copy.deepcopy(self.world)
            shutil.copytree(self.home, kept, symlinks=True)
        else:
            for folder in (self.home, self.home.parent / "drive"):
                shutil.rmtree(folder, ignore_errors=True)
            shutil.copytree(kept, self.home, symlinks=True)
            self.world.__dict__ = copy.deepcopy(self.world_then).__dict__
            localstack._undoable = False
        self.content = "second"                             # the next dashboards differ

    # ------------------------------------------------------------------ the tests

    def check_failures(self, mode: str, names: list[str] | None = None, paused: bool = False) -> None:
        for name in names or self.changes(mode):
            for step in setup.STEPS:
                for error in (SetupError("made up"), KeyboardInterrupt()) if step in ("servers", "collector", "commit") else (SetupError("made up"),):
                    with self.subTest(mode, change=name, step=step, error=type(error).__name__, paused=paused):
                        self.as_new(mode, paused)
                        choices, before = self.changes(mode)[name], self.picture()
                        left = self.fails(step, choices, error)
                        self.assert_same(before, self.picture(), left)
                        for influx in (self.world.here, self.world.influx[SERVER]):
                            self.assertFalse(influx.shortened if step != "commit" else [], "the history was shortened")
                        self.assertFalse((paths.data_dir() / "setup-undo.json").exists())
                        setup.run(Choices(**choices))       # and nothing that is still there is in the way of the same again
                        self.assertEqual(setup.status()["state"], "working")

    def test_an_install_with_its_own_servers_is_as_it_was_after_a_failure(self):
        self.check_failures(LOCAL)

    def test_an_install_with_other_servers_is_as_it_was_after_a_failure(self):
        self.check_failures(EXISTING)

    def test_a_paused_install_is_as_it_was_after_a_failure(self):
        self.check_failures(LOCAL, ["none", "all", "other servers"], paused=True)
        self.check_failures(EXISTING, ["none", "all", "this PC"], paused=True)

    def test_a_paused_install_is_as_it_was_after_a_run_that_was_killed(self):
        self.check_killed(LOCAL, ["none", "all"], paused=True)
        self.check_killed(EXISTING, ["this PC"], paused=True)

    def check_killed(self, mode: str, names: list[str] | None = None, paused: bool = False) -> None:
        """Killed at a step, and then a later setup without choices fails: early, and after everything was done."""
        for name in names or self.changes(mode):
            for step in setup.STEPS:
                if step == "check":
                    continue                                # nothing is changed by it
                for then in ("download", "verify") if name in ("none", "all", "other servers", "this PC") else ("verify",):
                    with self.subTest(mode, change=name, killed=step, then=then, paused=paused):
                        self.as_new(mode, paused)
                        choices, before = self.changes(mode)[name], self.picture()
                        self.fails(step, choices, Killed())
                        self.assertEqual(setup.status()["problems"][:1], ["The last setup was cut off. Run ltfa setup to finish it."])
                        killed = self.picture()
                        # Values that arrived in time, or after it: see _has_recorded. Otherwise it goes back to before the first.
                        works = step in ("verify", "publish", "commit")
                        again = {k: v for k, v in choices.items() if k in ("influx_admin", "data_folder")}      # neither is stored
                        left = self.fails(then, again, SetupError("made up"))
                        if works:
                            now = self.picture()
                            for files in (killed["files"], now["files"]):           # the notes for going back
                                files.pop(".local/share/ltfa/localstack-undo/before.json", None)
                                files.pop(".local/share/ltfa/setup-undo.json")
                            self.assert_same({**killed, "services": "2.0.0"}, now, left)
                            self.assertTrue((paths.data_dir() / "setup-undo.json").exists())        # status goes on saying so
                        else:
                            self.assert_same(before, self.picture(), left)
                            self.assertFalse((paths.data_dir() / "setup-undo.json").exists())
                        notes = " ".join(setup.run(Choices(**choices)).notes)
                        self.assertEqual(setup.status()["state"], "working")
                        self.assertFalse((paths.data_dir() / "setup-undo.json").exists())
                        unused = {u for u in self.world.influx[SERVER].users if u.startswith("ltfa_")} - {*store.load_settings().accounts}
                        self.assertFalse({u for u in unused if u not in notes + left}, "accounts left behind without a word")

    def test_an_install_with_its_own_servers_is_as_it_was_after_a_run_that_was_killed(self):
        self.check_killed(LOCAL)

    def test_an_install_with_other_servers_is_as_it_was_after_a_run_that_was_killed(self):
        self.check_killed(EXISTING)

    def test_what_a_killed_run_made_elsewhere_is_named_without_an_administrator(self):
        """A later setup has no right to delete the accounts, and names them. With an administrator the next one does it."""
        for name in ("a new database", "all"):
            for step in ("servers", "collector", "dashboards"):
                with self.subTest(change=name, killed=step):
                    self.as_new(EXISTING)
                    choices, before = self.changes(EXISTING)[name], self.picture()
                    self.fails(step, choices, Killed())
                    left = self.fails("verify", {}, SetupError("made up"))
                    self.assertIn("the InfluxDB account ltfa_", left)
                    self.assert_same(before, self.picture(), left)
                    self.assertEqual(setup.status()["state"], "working")

    def test_any_request_can_fail(self):
        """To a server or to systemd, in the middle of a step. Either setup copes with it, or everything is as it was."""
        for mode, name, paused, every in ((EXISTING, "all", False, 1), (LOCAL, "all", False, 3), (EXISTING, "this PC", False, 4), (LOCAL, "other servers", True, 4)):
            self.as_new(mode, paused)
            begun = self.world.asked
            setup.run(Choices(**self.changes(mode)[name]))
            failed = 0
            for number in range(1, self.world.asked - begun + 1, every):
                with self.subTest(mode, change=name, request=number, paused=paused):
                    self.as_new(mode, paused)
                    choices, before, said = self.changes(mode)[name], self.picture(), []
                    self.world.asked, self.world.fail_at = 0, number
                    try:
                        setup.run(Choices(**choices), said.append)
                    except SetupError as error:
                        self.world.fail_at, failed = 0, failed + 1
                        self.assertNotIn("Going back to what was there failed", str(error))
                        self.assert_same(before, self.picture(), said[-1].detail)
                        setup.run(Choices(**choices))
                    self.world.fail_at = 0
                    self.assertEqual(setup.status()["state"], "working")
            self.assertGreater(failed, 10)

    def test_a_value_of_a_clock_that_was_ahead_stops_nothing(self):
        """Stored months from now, it would be the newest for months."""
        for mode in (LOCAL, EXISTING):
            with self.subTest(mode):
                self.as_new(mode)
                influx = self.world.here if mode == LOCAL else self.world.influx[SERVER]
                influx.values["pcmetrics"].append((HOST, time.time() + 90 * 86400))
                self.assertEqual(setup.status()["state"], "working")
                setup.run(Choices())
                self.assertEqual(setup.status()["state"], "working")
                self.world.sends = False
                influx.values["pcmetrics"] = [(HOST, time.time() - 500), (HOST, time.time() + 90 * 86400)]
                with self.assertRaisesRegex(SetupError, "No value of this PC arrived"):
                    setup.run(Choices())
                self.assertRegex(" ".join(setup.status()["problems"]), "50[0-9] seconds old")

    def test_a_drive_that_is_away_is_not_taken_for_deleted_data(self):
        drive = self.home.parent / "drive"
        drive.mkdir()
        setup.run(Choices(mode=LOCAL, data_folder=drive))
        drive.rename(self.home.parent / "away")
        before = self.picture()
        with self.assertRaisesRegex(SetupError, "drive/ltfa-influxdb, which is not there now.*Nothing was deleted"):
            setup.uninstall(remove_data=True)
        self.assert_same(before, self.picture(), "")
        self.assertIn(f"and {drive}/ltfa-influxdb. To delete it too", " ".join(setup.uninstall()))

    def test_a_shorter_history_comes_after_everything_else(self):
        self.install(LOCAL)
        setup.run(Choices(days=1))
        self.assertEqual((self.world.here.databases, self.world.here.shortened), ({"pcmetrics": "24h0m0s"}, ["pcmetrics"]))
        setup.run(Choices(days=0))
        self.world.sends, self.world.here.shortened = False, []
        with self.assertRaises(SetupError):
            setup.run(Choices(days=1))
        self.assertEqual((self.world.here.databases, self.world.here.shortened), ({"pcmetrics": "0s"}, []))

    def test_an_uninstall_names_the_accounts_that_stay(self):
        self.install(EXISTING)
        made = {u for u in self.world.influx[SERVER].users if u.startswith("ltfa_")}
        self.assertEqual(len(made), 2)
        notes = " ".join(setup.uninstall())
        for name in made:
            self.assertIn(name, notes)
        self.as_new(EXISTING)
        old = {u for u in self.world.influx[SERVER].users if u.startswith("ltfa_")}
        notes = " ".join(setup.run(Choices(**self.elsewhere(database="games"))).notes)         # and one that moves on those of before
        for name in old:
            self.assertIn(name, notes)

    def test_a_first_install_leaves_only_what_it_names(self):
        for mode, choices in ((LOCAL, {}), (EXISTING, self.elsewhere(database="games"))):
            for step in setup.STEPS:
                with self.subTest(mode, step=step):
                    self.doCleanups()
                    self.setUp()
                    before = self.picture()
                    self.assert_same(before, self.picture(), "")
                    left = self.fails(step, choices, SetupError("made up"))
                    self.assert_same(before, self.picture(), left)
                    setup.run(Choices(**choices))
                    self.assertEqual(setup.status()["state"], "working")


if __name__ == "__main__":
    unittest.main()
