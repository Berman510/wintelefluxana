"""Tests of ltfa/localstack.py with stand-ins for systemd, InfluxDB and Grafana. live_localstack.py uses the real ones."""
import configparser
import contextlib
import json
import os
import re
import shutil
import socket
import tempfile
import threading
import tomllib
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from unittest import mock

from ltfa import downloads, localstack, paths
from ltfa import http as web
from ltfa.localstack import GRAFANA, INFLUXDB, PORT, PORT_PROXY, StackError
from tests.fake_servers import Disk

POSIX = os.name == "posix"


class Killed(BaseException):
    """The run ends here, without a chance to clean up."""


class Home(unittest.TestCase):
    """A home folder of its own, with a space in its name."""

    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.home = Path(temporary.name).resolve() / "a player"
        self.home.mkdir()
        self.use(mock.patch.dict(os.environ, {"HOME": str(self.home), "XDG_RUNTIME_DIR": str(self.home / "run"), "XDG_DATA_HOME": "",
                                              "XDG_CONFIG_HOME": "", "XDG_STATE_HOME": ""}))

    def use(self, patch):
        value = patch.start()
        self.addCleanup(patch.stop)
        return value


class Texts(Home):
    @unittest.skipUnless(POSIX, "the file holds paths of Linux")
    def test_influxdb_wants_a_login_and_listens_on_this_pc_only(self):
        conf = tomllib.loads(localstack._influxdb_conf(Path("/data/a b")))
        self.assertIs(conf["http"]["auth-enabled"], True)
        self.assertEqual({conf["bind-address"], conf["http"]["bind-address"]}, {"127.0.0.1:0"})
        self.assertEqual(conf["http"]["unix-socket-permissions"], "0600")
        self.assertIs(conf["http"]["pprof-enabled"], False)
        self.assertIs(conf["reporting-disabled"], True)
        self.assertEqual(Path(conf["meta"]["dir"]), Path("/data/a b/meta"))

    def ini(self, lan: bool) -> configparser.ConfigParser:
        ini = configparser.ConfigParser(interpolation=None)
        ini.read_string(localstack._grafana_ini(Path("/data/a b"), 3001, lan))
        return ini

    def test_grafana_is_shared_only_when_asked(self):
        alone, shared = self.ini(False), self.ini(True)
        self.assertEqual(alone["server"]["http_addr"], "127.0.0.1")
        self.assertEqual(shared["server"]["http_addr"], "0.0.0.0")
        alone["server"]["http_addr"] = "0.0.0.0"
        self.assertEqual(alone, shared)

    def test_grafana_wants_a_login_and_reports_nothing(self):
        ini = self.ini(True)
        for section, key in (("users", "allow_sign_up"), ("auth.anonymous", "enabled"), ("analytics", "reporting_enabled"),
                             ("analytics", "check_for_updates"), ("analytics", "check_for_plugin_updates"),
                             ("news", "news_feed_enabled"), ("snapshots", "external_enabled")):
            self.assertEqual(ini[section][key], "false", key)
        self.assertRegex(ini["security"]["admin_password"], r'^"""\$__file\{.*admin-password\}"""$')
        self.assertRegex(ini["security"]["secret_key"], r'^"""\$__file\{.*secret-key\}"""$')
        self.assertNotIn("influxdb", ini["plugins"]["disable_plugins"].split(","))

    def test_units_restart_with_limits_and_hold_nothing_up(self):
        for unit in (localstack._influxdb_unit(Path("/tools/a b/influxd")), localstack._grafana_unit(Path("/tools/g/bin/grafana"))):
            for line in ("Restart=on-failure", "StartLimitBurst=5", "LimitCORE=0", "NoNewPrivileges=yes", "TimeoutStopSec=10",
                         "RestrictAddressFamilies=AF_UNIX AF_INET AF_NETLINK", "WantedBy=default.target"):
                self.assertIn(line, unit.splitlines())
            self.assertRegex(unit, r"(?m)^MemoryMax=\d+M$")
            self.assertNotRegex(unit, "Type=|ExecStartPre|network-online")
            self.assertRegex(unit, r'(?m)^ExecStart=/usr/bin/env -i "HOME=[^"]*a player[^"]*" ')
        self.assertIn('"/tools/a b/influxd"'.replace("/", os.sep), localstack._influxdb_unit(Path("/tools/a b/influxd")))
        self.assertIn("PrivateNetwork=yes", localstack._influxdb_unit(Path("/x")).splitlines())
        self.assertIn("ListenStream=127.0.0.1:8090", localstack._port_unit(8090).splitlines())

    def test_telegraf_starts_after_them(self):
        for unit in (localstack._influxdb_unit(Path("/x")), localstack._port_unit(1), localstack._grafana_unit(Path("/x/y/z"))):
            self.assertRegex(unit, r"(?m)^Before=.*ltfa-telegraf\.service")
        self.assertIn("After=ltfa-influxdb.service", localstack._grafana_unit(Path("/x/y/z")).splitlines())

    def test_folder_names_that_settings_files_cannot_hold_are_refused(self):
        for name in ('a"b', "a$b", "a%b", "a{b", "a\nb", "a=b"):
            with mock.patch.dict(os.environ, {"XDG_RUNTIME_DIR": "/run/" + name}), self.assertRaises(StackError):
                localstack._check_folders()


class Ports(unittest.TestCase):
    def test_the_next_free_one(self):
        with mock.patch.object(localstack, "_listeners", return_value={"1": 8086, "2": 8087, "3": 3000}):
            self.assertEqual(localstack.free_port(8086), 8088)
            self.assertEqual(localstack.free_port(8086, 8090), 8090)
            self.assertEqual(localstack.free_port(8086, 8087), 8088)
            self.assertEqual(localstack.free_port(9000), 9000)

    def test_none_free(self):
        with mock.patch.object(localstack, "_listeners", return_value={str(p): p for p in range(8086, 8186)}):
            with self.assertRaises(StackError):
                localstack.free_port(8086)

    @unittest.skipUnless(POSIX, "reads /proc")
    def test_listeners_of_this_pc(self):
        import socket
        with socket.socket() as one:
            one.bind(("127.0.0.1", 0))
            port = one.getsockname()[1]
            self.assertNotIn(port, localstack._listeners().values())
            one.listen()
            self.assertIn(port, localstack._listeners().values())
            self.assertIn(port, localstack._listening(os.getpid()))
            self.assertEqual(localstack.free_port(port), port + 1 if port + 1 not in localstack._listeners().values() else localstack.free_port(port))

    @unittest.skipUnless(POSIX, "reads /proc")
    def test_what_keeps_others_from_an_ipv4_address(self):
        """IPv4 sockets, and those of IPv6 that stand for an IPv4 address, as Java makes them. No other socket of IPv6."""
        for address, counts in (("::1", False), ("::ffff:127.0.0.1", True)):
            with self.subTest(address), socket.socket(socket.AF_INET6) as one:
                one.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
                one.bind((address, 0))
                one.listen()
                port = one.getsockname()[1]
                self.assertIn(port, localstack._listeners().values())
                self.assertEqual(port in localstack._listeners(ipv4=True).values(), counts)
        with socket.socket() as one:
            one.bind(("127.0.0.2", 0))
            one.listen()
            self.assertIn(one.getsockname()[1], localstack._listeners(ipv4=True).values())
            number = str(os.fstat(one.fileno()).st_ino)
            self.assertIn(number, localstack._sockets(os.getpid()))
            self.assertIn(number, localstack._listeners(ipv4=True))
        self.assertEqual(localstack._sockets(0), set())


class World:
    """systemd, the programs and both servers. calls holds what happened; step number fail_at raises failure."""

    def __init__(self):
        self.calls: list[str] = []
        self.step = 0
        self.active: set[str] = set()
        self.enabled: set[str] = set()
        self.users: dict[str, str] = {}
        self.databases: dict[str, int] = {}
        self.grants = {"telegraf": "all", "grafana": "read"}
        self.tokens: set[str] = set()
        self.ports: dict[str, int] = {}
        self.versions = {"influxdb": "1.13.2", "grafana": "13.4.1"}
        self.broken: set[str] = set()            # versions that do not start
        self.apart = True                        # InfluxDB has a network of its own
        self.fail_at, self.failure = 0, StackError("made to fail")
        self.fail_on = ""                        # a step by its name

    def happened(self, what: str) -> None:
        self.calls.append(what)
        self.step += 1
        if self.step == self.fail_at or what == self.fail_on:
            raise self.failure

    def systemctl(self, verb: str, *units: str, check: bool = True) -> str:
        if verb == "show":
            unit = units[-1]
            if "--property=ActiveState" in units:
                return "active" if unit in self.active else "inactive"
            return "0"
        what = f"{verb} {' '.join(units)}"
        if check:
            self.happened(what)
        else:
            self.calls.append(what)             # its failure is not noticed
        if verb in ("start", "restart"):
            for unit in units:
                path = paths.user_units_dir() / unit
                if not path.exists():
                    raise StackError(f"Unit {unit} not found")
                self.active.add(unit)
                if any(f"-{version}" in path.read_text() for version in self.broken):
                    self.active.discard(unit)
                    (paths.grafana_data_dir() / "data/grafana.db").write_text("damaged")
                elif unit == INFLUXDB:
                    (paths.influxdb_data_dir() / "meta").mkdir(exist_ok=True)
                elif unit == GRAFANA:
                    (paths.grafana_data_dir() / "data").mkdir(exist_ok=True)
                    database = paths.grafana_data_dir() / "data/grafana.db"
                    if not database.exists():
                        database.write_text("new")
        elif verb == "stop":
            self.active -= set(units)
        elif verb == "enable":
            self.enabled |= set(units)
        elif verb == "disable":
            self.enabled -= set(units)
        return ""

    def grafana_up(self) -> str | None:
        if GRAFANA not in self.active:
            return None
        return re.search(r"grafana-(\d+\.\d+\.\d+)", (paths.user_units_dir() / GRAFANA).read_text())[1]

    def fetch(self, name: str, into: Path, progress=None) -> Path:
        self.happened(f"fetch {name}")
        folder = into / f"{name}-{self.versions[name]}"
        folder.mkdir(parents=True, exist_ok=True)
        if progress:
            progress(1, 1)
        return folder

    def pins(self) -> dict[str, downloads.Pin]:
        return {name: downloads.Pin(name, version, "", "", 1, "", "bin/" + name) for name, version in self.versions.items()}

    def ask(self, path: str, statement: str = "", login: tuple[str, str] | None = None) -> tuple[int, dict]:
        if INFLUXDB not in self.active:
            raise ConnectionRefusedError
        if path == "/ping":
            return 204, {}
        if statement.startswith("CREATE USER"):
            self.happened("first administrator")
            if self.users:
                return 401, {}
            self.users[localstack.ADMIN] = re.search("PASSWORD '(.*)' WITH", statement)[1]
            return 200, {}
        if not login or self.users.get(login[0]) != login[1]:
            return 401 if self.users else 403, {}
        return 200, {"results": [{"series": [{"values": [[u, u == localstack.ADMIN] for u in self.users]}]}]}

    def influx(self, url: str, user: str, password: str) -> "FakeInflux":
        assert self.users[user] == password and PORT in self.active
        return FakeInflux(self)

    def new_token(self, url: str, password: str) -> str:
        self.happened("token")
        self.tokens.add(f"token{len(self.tokens)}")
        return f"token{len(self.tokens) - 1}"


class FakeInflux:
    def __init__(self, world: World):
        self.world = world

    def databases(self) -> list[str]:
        return list(self.world.databases)

    def create_database(self, name: str, days: int) -> None:
        self.world.databases[name] = 0
        self.world.happened("create database")
        self.world.databases[name] = days

    def create_user(self, name: str, password: str, db: str, right: str, *, reset: bool):
        self.world.happened(f"user {name}")
        assert reset
        self.world.users[name] = password
        return mock.Mock(right=self.world.grants[name])

    def query(self, db: str, statement: str) -> list[dict]:
        self.world.happened(statement)
        if statement.startswith("SHOW RETENTION"):
            days = self.world.databases[re.search(r'ON "(.*?)"', statement)[1]]
            return [{"name": "autogen", "duration": f"{days * 24}h0m0s" if days else "0s", "shardGroupDuration": "24h0m0s" if days else "168h0m0s"}]
        if "ALTER RETENTION" in statement:
            self.world.databases[re.search(r'ON "(.*?)"', statement)[1]] = \
                int((re.search(r"DURATION (\d+)d SH", statement) or [0, 0])[1]) or int((re.search(r"DURATION (\d+)h0m0s", statement) or [0, 0])[1]) // 24
        return []


@unittest.skipUnless(POSIX, "the services, folders and locks are those of Linux")
class Install(Home):
    def setUp(self):
        super().setUp()
        self.world = world = World()
        self.real_systemctl = localstack._systemctl
        for name, value in (("_systemctl", world.systemctl), ("_ask_influxdb", world.ask), ("Influx", world.influx), ("_new_token", world.new_token),
                            ("_check_system", lambda: None), ("_apart", lambda pid: world.apart), ("_listeners", lambda ipv4=False: dict(world.ports)), ("_healthy", lambda url: True),
                            ("_listening", lambda pid: set(range(3000, 3100)) if GRAFANA in world.active else set()),
                            ("_sockets", lambda pid: {"ours"} if GRAFANA in world.active else set()),
                            ("_grafana_up", world.grafana_up),
                            ("_check_datasource", lambda url, token: world.happened("datasource")),
                            ("Grafana", lambda url, token="", **login: token or login), ("_accepted", lambda who: isinstance(who, dict) or who in world.tokens)):
            self.use(mock.patch.object(localstack, name, value))
        self.use(mock.patch.object(downloads, "fetch", world.fetch))
        self.use(mock.patch.object(downloads, "pins", world.pins))

    def secrets(self) -> dict[str, str]:
        return {f"{n}/{f.name}": f.read_text() for n in localstack.DATA_NAMES for f in (localstack._data(n) / "secrets").glob("*")}

    def units(self) -> dict[str, str]:
        return {u: (paths.user_units_dir() / u).read_text() for u in localstack.UNITS if (paths.user_units_dir() / u).exists()}

    def check_running(self, stack: localstack.Stack) -> None:
        self.assertEqual(self.world.active, {INFLUXDB, PORT, GRAFANA})
        self.assertEqual(self.world.enabled, {INFLUXDB, PORT, GRAFANA})
        self.assertEqual(self.world.databases, {"pcmetrics": 30})
        self.assertEqual(stack.influx_password, self.world.users["telegraf"])
        self.assertIn(stack.grafana_token, self.world.tokens)
        self.assertFalse((paths.data_dir() / "localstack-undo").exists())

    def test_first_install(self):
        seen = []
        stack = localstack.install(False, progress=lambda *what: seen.append(what))
        self.check_running(stack)
        self.assertEqual((stack.influx_url, stack.grafana_url), ("http://127.0.0.1:8086", "http://127.0.0.1:3000"))
        self.assertEqual(seen, [("influxdb", 1, 1), ("grafana", 1, 1)])
        self.assertEqual(len(set(self.secrets().values())), 6)
        for name in self.secrets():
            folder, file = name.split("/")
            self.assertEqual((localstack._data(folder) / "secrets" / file).stat().st_mode & 0o777, 0o600)

    def test_the_port_opens_only_after_the_administrator_exists(self):
        localstack.install(False)
        calls = self.world.calls
        self.assertLess(calls.index("restart " + INFLUXDB), calls.index("first administrator"))
        self.assertLess(calls.index("first administrator"), calls.index("start " + PORT))
        self.assertLess(calls.index("user grafana"), calls.index("restart " + GRAFANA))

    def test_passwords_are_only_in_their_files(self):
        stack = localstack.install(True)
        values = self.secrets().values()
        for file in [*paths.config_dir().rglob("*"), *paths.user_units_dir().rglob("*"), *paths.data_dir().rglob("*")]:
            if file.is_file() and file.parent.name != "secrets":
                self.assertFalse([v for v in values if v in file.read_text()], file)
        for value in values:
            self.assertNotIn(value, repr(stack))

    def test_a_second_run_restarts_nothing(self):
        first = localstack.install(False)
        self.world.calls.clear()
        self.assertEqual(localstack.install(False), first)
        self.assertFalse([c for c in self.world.calls if c.startswith(("restart", "stop", "start", "ALTER"))])

    def test_sharing_restarts_grafana_only(self):
        localstack.install(False)
        self.world.calls.clear()
        self.assertTrue(localstack.install(True).lan)
        self.assertEqual([c for c in self.world.calls if c.startswith("restart")], ["restart " + GRAFANA])

    def test_taken_ports(self):
        self.world.ports = {"a": 8086, "b": 3000}
        stack = localstack.install(False)
        self.assertEqual((stack.influx_url, stack.grafana_url), ("http://127.0.0.1:8087", "http://127.0.0.1:3001"))
        self.world.ports = {}                      # free again: ours stay where they are
        localstack.stop()
        self.assertEqual(localstack.install(False), stack)
        localstack.stop()
        self.world.ports = {"a": 8087}             # taken while ours was stopped
        self.assertEqual(localstack.install(False).influx_url, "http://127.0.0.1:8086")
        self.assertIn("http://127.0.0.1:8086", localstack._datasource_file().read_text())

    def steps(self) -> int:
        """How many things an install does, to fail or be killed at each."""
        localstack.install(False)
        steps = self.world.step
        localstack.remove(True)
        self.forget_servers()
        return steps

    def forget_servers(self) -> None:
        self.world.__dict__.update(World().__dict__)

    def test_a_failure_at_any_step_leaves_nothing_running_and_keeps_the_passwords(self):
        for step in range(1, self.steps() + 1):
            with self.subTest(step=step):
                self.world.fail_at = step
                with self.assertRaises(StackError) as caught:
                    localstack.install(False)
                self.assertEqual((self.world.active, self.units()), (set(), {}))
                before = self.secrets()
                self.assertFalse([v for v in before.values() if v in str(caught.exception)])
                self.world.fail_at = 0
                self.check_running(localstack.install(False))
                self.assertLessEqual(before.items(), self.secrets().items())
            localstack.remove(True)
            self.forget_servers()

    def test_killed_at_any_step_the_next_run_finishes_with_the_same_passwords(self):
        for step in range(1, self.steps() + 1):
            with self.subTest(step=step):
                self.world.fail_at, self.world.failure = step, Killed()
                with mock.patch.object(localstack, "_go_back"), self.assertRaises(Killed):
                    localstack.install(False)
                before = self.secrets()
                self.world.fail_at = 0
                self.check_running(localstack.install(False))
                self.assertLessEqual(before.items(), self.secrets().items())
            localstack.remove(True)
            self.forget_servers()

    def test_an_interrupted_run_goes_back(self):
        self.world.fail_at, self.world.failure = 8, KeyboardInterrupt()
        with self.assertRaises(KeyboardInterrupt):
            localstack.install(False)
        self.assertEqual((self.world.active, self.units()), (set(), {}))

    def installed_old(self) -> tuple[localstack.Stack, dict]:
        self.world.versions = {"influxdb": "1.13.1", "grafana": "13.3.2"}
        stack = localstack.install(False)
        (paths.grafana_data_dir() / "data/grafana.db").write_text("made by 13.3.2")
        before = self.units()
        self.world.versions = {"influxdb": "1.13.2", "grafana": "13.4.1"}
        return stack, before

    def tools(self) -> list[str]:
        return sorted(p.name for p in paths.tools_dir().iterdir())

    def test_upgrade(self):
        old, _ = self.installed_old()
        self.check_running(localstack.install(False))
        self.assertEqual(self.tools(), ["grafana-13.4.1", "influxdb-1.13.2"])
        self.assertEqual(localstack.install(False), old)
        self.assertEqual((paths.grafana_data_dir() / "data/grafana.db").read_text(), "made by 13.3.2")

    def test_a_broken_new_version_leaves_the_old_one_running_on_its_data(self):
        _, before = self.installed_old()
        self.world.broken = {"13.4.1"}
        with self.assertRaisesRegex(StackError, "journalctl --user -u ltfa-grafana"):
            localstack.install(False)
        self.assertEqual(self.units(), before)
        self.assertEqual(self.world.active, {INFLUXDB, PORT, GRAFANA})
        self.assertEqual((paths.grafana_data_dir() / "data/grafana.db").read_text(), "made by 13.3.2")
        self.assertEqual(localstack._read_state("grafana")["version"], "13.3.2")
        self.assertIn("grafana-13.3.2", self.tools())

    def test_an_upgrade_killed_twice_still_goes_back_to_the_data_from_before_it(self):
        self.installed_old()
        self.kill_at("restart " + GRAFANA)                 # the new version never comes up
        (paths.grafana_data_dir() / "data/grafana.db").write_text("half changed")
        self.world.versions["grafana"] = "13.5.0"          # a newer LTFA is used for the next try
        self.world.broken = {"13.5.0"}
        with self.assertRaises(StackError):
            localstack.install(False)
        self.assertEqual((paths.grafana_data_dir() / "data/grafana.db").read_text(), "made by 13.3.2")

    def kill_at(self, step: str) -> None:
        """An install that ends at this step without a chance to clean up."""
        self.world.fail_on, self.world.failure = step, Killed()
        with mock.patch.object(localstack, "_go_back"), self.assertRaises(Killed):
            localstack.install(False)
        self.world.fail_on, self.world.failure = "", StackError("made to fail")

    def database(self) -> Path:
        return paths.grafana_data_dir() / "data/grafana.db"

    def failed_install(self, step: str) -> str:
        self.world.fail_on = step
        with self.assertRaises(StackError) as caught:
            localstack.install(False)
        self.world.fail_on = ""
        return str(caught.exception)

    def kept(self) -> list[str]:
        """The databases kept beside the one in use."""
        return sorted(f.read_text() for f in (paths.grafana_data_dir() / "data.newer").rglob("grafana.db"))

    def test_work_saved_after_a_killed_upgrade_survives_a_failed_run(self):
        for running in (True, False):              # False: it was stopped since, and the note alone knows that it came up
            with self.subTest(running=running):
                self.installed_old()
                self.kill_at("datasource")
                self.database().write_text("saved later")
                if not running:
                    self.world.active.discard(GRAFANA)
                self.failed_install("datasource")
                self.assertEqual(self.database().read_text(), "saved later")
                self.assertIn("grafana-13.4.1", self.units()[GRAFANA])
            localstack.remove(True)
            self.forget_servers()

    def test_a_new_version_that_came_up_after_a_restart_of_the_pc_is_not_taken_back(self):
        self.installed_old()
        self.kill_at("restart " + GRAFANA)          # the unit is written, and systemd starts it at the next sign-in
        self.world.active.add(GRAFANA)
        self.database().write_text("weeks on the new version")
        self.failed_install("datasource")
        self.assertEqual(self.database().read_text(), "weeks on the new version")

    def test_the_old_version_that_ran_on_after_a_killed_run_is_copied_anew(self):
        self.installed_old()
        write = localstack._write_unit

        def ends_here(unit: str, text: str) -> bool:
            if unit == GRAFANA:
                raise Killed()
            return write(unit, text)

        with mock.patch.object(localstack, "_write_unit", ends_here), mock.patch.object(localstack, "_go_back"):
            with self.assertRaises(Killed):         # the version is noted as new, the unit is still the old one
                localstack.install(False)
        self.world.active |= {INFLUXDB, PORT, GRAFANA}
        self.database().write_text("weeks on the old version")
        self.world.broken = {"13.4.1"}
        self.failed_install("")
        self.assertEqual(self.database().read_text(), "weeks on the old version")
        self.assertEqual(localstack._read_state("grafana")["version"], "13.3.2")
        self.assertEqual(self.world.active, {INFLUXDB, PORT, GRAFANA})

    def test_services_that_ran_before_a_killed_run_run_again_after_a_failed_one(self):
        self.installed_old()
        self.kill_at(f"stop {PORT} {INFLUXDB}")        # nothing of InfluxDB is changed yet
        self.world.active -= {PORT, INFLUXDB}                      # as that step leaves it
        self.failed_install("datasource")
        self.assertEqual(self.world.active, {INFLUXDB, PORT, GRAFANA})

    def test_a_failure_after_the_new_version_came_up_still_goes_back_and_says_where_its_data_is(self):
        self.installed_old()
        self.world.fail_on = "datasource"
        with self.assertRaises(StackError) as caught:
            localstack.install(False)
        self.assertEqual(self.database().read_text(), "made by 13.3.2")
        self.assertIn("grafana-13.3.2", self.units()[GRAFANA])
        self.assertIn("made to fail", str(caught.exception))
        self.assertIn(str(paths.grafana_data_dir() / "data.newer"), str(caught.exception))

    def test_newer_data_that_was_kept_is_never_overwritten(self):
        self.installed_old()
        self.failed_install("datasource")
        first = self.kept()
        self.database().write_text("made by 13.3.2, used again")
        self.failed_install("datasource")
        self.assertEqual(len(self.kept()), 2)
        self.assertLessEqual(set(first), set(self.kept()))
        localstack.remove(True)
        self.assertFalse(paths.grafana_data_dir().exists())

    def test_undo_takes_back_nothing_of_an_earlier_run(self):
        self.installed_old()
        localstack.install(False, undoable=True)          # never finished
        now = self.units()
        self.database().write_text("weeks of work")
        self.failed_install("fetch influxdb")             # a later setup that fails before it changes anything
        localstack.undo()
        self.assertEqual((self.units(), self.database().read_text()), (now, "weeks of work"))

    def test_undo_takes_back_nothing_of_another_process(self):
        """A setup that was killed after its install had returned, weeks of work, and one that fails before it gets to the install."""
        self.installed_old()
        localstack.install(False, undoable=True)
        now = self.units()
        self.database().write_text("weeks of work")
        with mock.patch.object(localstack, "_undoable", False, create=True):        # as in a new process
            self.assertFalse(localstack.undo())
        self.assertEqual((self.units(), self.database().read_text(), localstack._read_state("grafana")["version"]), (now, "weeks of work", "13.4.1"))

    def test_undo_says_where_the_newer_data_is_kept(self):
        self.installed_old()
        localstack.install(False, undoable=True)
        self.assertEqual(localstack.undo(), [paths.grafana_data_dir() / "data.newer/1"])
        self.assertEqual(self.database().read_text(), "made by 13.3.2")

    def test_undo_takes_back_nothing_of_a_killed_run(self):
        self.installed_old()
        self.kill_at("datasource")
        self.database().write_text("weeks of work")
        localstack.undo()
        self.assertEqual(self.database().read_text(), "weeks of work")

    def test_undo_takes_back_a_killed_run_whose_grafana_never_ran(self):
        """Nobody can have used it, so this loses nothing. It makes no new file, as the disk may be full by then."""
        self.installed_old()
        units, versions = self.units(), localstack.versions()
        self.kill_at(f"restart {GRAFANA}")
        self.assertNotEqual(self.units(), units)
        disk = Disk()
        disk.fill()
        with disk.watched():
            localstack.undo()
        self.assertEqual((self.units(), localstack.versions(), self.database().read_text()), (units, versions, "made by 13.3.2"))
        self.assertFalse([p for p in self.home.rglob("*") if "ltfa-servers" in p.name or p.name.endswith((".back", ".part"))])
        self.assertFalse((paths.data_dir() / "localstack-undo").exists())

    def test_forget_keeps_what_is_here_now(self):
        self.installed_old()
        self.kill_at("datasource")
        now = self.units()
        localstack.forget()
        localstack.undo()
        self.assertEqual((self.units(), localstack.newer()), (now, []))
        self.assertEqual(localstack.versions(), {"influxdb": "1.13.2", "grafana": "13.4.1"})

    def test_sharing_when_another_program_has_the_port_at_another_address(self):
        first = localstack.install(False)
        self.world.ports = {"ours": 3000, "other": 3000}          # the other one at the address on the home network
        self.assertEqual(localstack.install(False), first)        # not shared: it is in nobody's way
        shared = localstack.install(True)
        self.assertEqual(shared.grafana_url, "http://127.0.0.1:3001")
        self.assertIn("http_port = 3001", paths.grafana_conf().read_text())
        self.world.ports = {"ours": 3001, "other": 3000}
        self.assertEqual(localstack.install(True), shared)

    def test_a_port_taken_just_before_grafana_started_is_named(self):
        restart = localstack._restart

        def taken(unit: str) -> None:
            restart(unit)
            if unit == GRAFANA:                    # another program was quicker, and ours gave up
                self.world.ports = {"other": 3000}
                self.world.active.discard(GRAFANA)

        with mock.patch.object(localstack, "_restart", taken):
            with self.assertRaisesRegex(StackError, "ltfa-grafana\nAnother program listens on port 3000"):
                localstack.install(False)

    def test_a_shared_grafana_keeps_its_port(self):
        localstack.install(False)
        self.world.ports = {"ours": 3000}
        self.assertEqual(localstack.install(True).grafana_url, "http://127.0.0.1:3000")

    def unreachable(self) -> None:
        """The real systemctl, as it answers in a shell without a session bus."""
        done = mock.Mock(returncode=1, stdout="", stderr="Failed to connect to bus: No such file or directory")
        self.use(mock.patch.object(localstack, "_systemctl", self.real_systemctl))
        self.use(mock.patch.object(localstack.subprocess, "run", return_value=done))

    def everything(self) -> dict[str, str]:
        roots = (paths.data_dir(), paths.config_dir(), paths.user_units_dir())
        return {str(f): f.read_text() for root in roots for f in root.rglob("*") if f.is_file()}

    def test_remove_deletes_nothing_when_the_service_manager_does_not_answer(self):
        localstack.install(False)
        before, programs = self.everything(), self.tools()
        self.unreachable()
        for data in (False, True):
            with self.subTest(data=data), self.assertRaisesRegex(StackError, "does not answer.*Nothing was deleted"):
                localstack.remove(data)
            self.assertEqual((self.everything(), self.tools()), (before, programs))

    def test_remove_deletes_nothing_when_the_state_of_a_unit_is_unknown(self):
        localstack.install(False)
        before = self.everything()
        for unit in localstack.UNITS:
            answers = lambda verb, *a, check=True, unit=unit: "" if verb != "show" or a[-1] == unit else "inactive"
            with self.subTest(unit), mock.patch.object(localstack, "_systemctl", answers):
                with self.assertRaisesRegex(StackError, "nothing was deleted"):
                    localstack.remove(True)
            self.assertEqual(self.everything(), before)

    def test_stop_and_undo_do_not_take_no_answer_for_stopped(self):
        self.installed_old()
        localstack.install(False, undoable=True)
        before = self.everything()
        self.unreachable()
        for action in (localstack.stop, localstack.undo):
            with self.subTest(action.__name__), self.assertRaisesRegex(StackError, "does not answer"):
                action()
            self.assertEqual(self.everything(), before)

    def test_a_folder_name_with_an_equals_sign_is_refused_before_the_download(self):
        with mock.patch.dict(os.environ, {"XDG_DATA_HOME": str(self.home / "a=b")}):
            with self.assertRaisesRegex(StackError, "character"):
                localstack.install(False)
        self.assertEqual(self.world.calls, [])

    def test_undo_and_finish(self):
        _, before = self.installed_old()
        localstack.install(False, undoable=True)
        self.assertIn("grafana-13.3.2", self.tools())
        localstack.undo()
        self.assertEqual(self.units(), before)
        localstack.install(False, undoable=True)
        localstack.finish()
        self.assertEqual(self.tools(), ["grafana-13.4.1", "influxdb-1.13.2"])
        now = self.units()
        localstack.undo()                       # nothing to take back any more
        self.assertEqual(self.units(), now)

    def test_a_run_that_was_never_finished_is_not_undone_by_a_later_one(self):
        self.installed_old()
        localstack.install(False, undoable=True)
        now = self.units()
        (paths.grafana_data_dir() / "data/grafana.db").write_text("weeks of work")
        self.world.fail_at = self.world.step + 6
        with self.assertRaises(StackError):
            localstack.install(True)
        self.assertEqual(self.units(), now)
        self.assertEqual((paths.grafana_data_dir() / "data/grafana.db").read_text(), "weeks of work")

    def test_data_that_is_not_ours_or_from_a_newer_version_is_refused_before_anything_changes(self):
        localstack.install(False)
        localstack.remove(False)
        self.world.calls.clear()
        for name, file in (("influxdb", "state.json"), ("influxdb", "secrets/ltfa_admin"), ("grafana", "state.json"), ("grafana", "secrets/secret-key")):
            path = localstack._data(name) / file
            path.rename(path.with_name("away"))
            with self.subTest(missing=file), self.assertRaisesRegex(StackError, "Nothing was changed"):
                localstack.install(False)
            path.with_name("away").rename(path)
        self.world.versions["grafana"] = "13.3.9"
        with self.assertRaisesRegex(StackError, "newer"):
            localstack.install(False)
        self.assertEqual(self.world.calls, [])
        self.assertEqual(self.units(), {})

    def test_a_missing_drive_is_not_replaced_by_an_empty_folder(self):
        paths.data_dir().mkdir(parents=True)
        paths.influxdb_data_dir().symlink_to(self.home / "sd card")
        with self.assertRaisesRegex(StackError, "drive"):
            localstack.install(False)
        self.assertFalse((self.home / "sd card").exists())

    def test_history_of_a_database_that_is_there(self):
        localstack.install(False)
        self.world.databases["pcmetrics"] = 365              # changed by hand
        localstack.install(False)
        self.assertEqual(self.world.databases["pcmetrics"], 365)
        localstack.install(False, days=0)
        self.assertEqual(self.world.databases["pcmetrics"], 0)

    def test_it_says_how_long_the_history_is(self):
        """As it is in the database, whatever was asked for."""
        for asked, want in ((None, 30), (7, 30), (None, 30)):
            self.assertEqual(localstack.install(False, days=asked, undoable=True).days, want)
        for there, want in ((0, 0), (365, 365)):
            self.world.databases["pcmetrics"] = there
            self.assertEqual(localstack.install(False, undoable=True).days, want)
        self.assertEqual(localstack.install(False, days=7).days, 7)
        for odd in ("36h0m0s", "10m0s"):                    # set by hand
            with mock.patch.object(localstack, "_policy", lambda *_: {"duration": odd}):
                self.assertIsNone(localstack.install(False, undoable=True).days)
        with mock.patch.object(localstack, "_policy", lambda *_: None):
            self.assertIsNone(localstack.install(False, undoable=True).days)

    def test_a_shorter_history_is_the_last_thing_that_happens(self):
        """InfluxDB deletes what is older within the hour: a run that fails must not have asked for it."""
        localstack.install(False, days=365)
        self.world.step, begun = 0, len(self.world.calls)
        localstack.install(False, days=7)
        steps = self.world.step
        self.assertIn("ALTER RETENTION", self.world.calls[-1])
        localstack.install(False, days=365)
        for step in range(1, steps + 1):
            with self.subTest(step=step, what=self.world.calls[begun:][step - 1]):
                self.world.step, self.world.fail_at = 0, step
                with self.assertRaises(StackError):
                    localstack.install(False, days=7)
                self.world.fail_at = 0
                self.assertEqual(self.world.databases, {"pcmetrics": 365})

    def test_an_install_that_can_be_undone_leaves_the_history_to_its_caller(self):
        localstack.install(False, days=365)
        for days in (7, 0):
            localstack.install(False, days=days, undoable=True, made=self.fail)
            self.assertEqual(self.world.databases, {"pcmetrics": 365})
            back = localstack.keep_days("pcmetrics", days)
            self.assertEqual(self.world.databases, {"pcmetrics": days})
            back()
            self.assertEqual(self.world.databases, {"pcmetrics": 365})
        self.world.calls.clear()
        localstack.keep_days("pcmetrics", 365)()
        self.assertFalse([c for c in self.world.calls if "ALTER" in c])
        made = []
        localstack.install(False, database="new", days=7, undoable=True, made=made.append)
        self.assertEqual(made, ["new"])
        self.assertEqual(self.world.databases, {"pcmetrics": 365, "new": 7})

    def test_data_on_a_drive_that_is_not_there_is_not_taken_for_deleted(self):
        card = self.home / "sd card"
        card.mkdir()
        paths.data_dir().mkdir(parents=True)
        paths.influxdb_data_dir().symlink_to(card)
        localstack.install(False)
        before = self.units(), self.tools()
        card.rename(self.home / "away")
        with self.assertRaisesRegex(StackError, "sd card, which is not there now.*Nothing was deleted"):
            localstack.remove(True)
        self.assertEqual((self.units(), self.tools(), self.world.active), (*before, {INFLUXDB, PORT, GRAFANA}))
        localstack.remove(False)
        self.assertEqual((self.units(), paths.influxdb_data_dir().is_symlink()), ({}, True))

    def test_grafanas_account_never_keeps_more_than_reading(self):
        self.world.grants["grafana"] = "all"
        localstack.install(False)
        revoke = self.world.calls.index('REVOKE ALL ON "pcmetrics" FROM "grafana"')
        self.assertEqual(self.world.calls[revoke + 1], 'GRANT READ ON "pcmetrics" TO "grafana"')

    def test_somebody_elses_administrator_is_not_accepted(self):
        self.world.users = {"thief": "x"}
        with self.assertRaisesRegex(StackError, "does not accept the password"):
            localstack.install(False)
        self.assertNotIn("start " + PORT, self.world.calls)

    def test_no_account_is_made_where_others_reach_influxdb(self):
        self.world.apart = False
        with self.assertRaisesRegex(StackError, "network of its own"):
            localstack.install(False)
        self.assertEqual((self.world.active, self.world.users), (set(), {}))

    def test_a_refused_token_is_replaced(self):
        first = localstack.install(False)
        self.world.tokens.clear()
        self.world.tokens |= {"another"}
        second = localstack.install(False)
        self.assertNotEqual(first.grafana_token, second.grafana_token)
        self.assertEqual(localstack._read_secret(paths.grafana_data_dir() / "secrets/token"), second.grafana_token)

    def test_names_and_days_are_checked(self):
        for wrong in ({"database": 'a"b'}, {"database": "$x"}, {"database": ""}, {"days": -1}):
            with self.subTest(wrong), self.assertRaises(StackError):
                localstack.install(False, **wrong)

    def test_one_run_at_a_time(self):
        with localstack._locked(), self.assertRaisesRegex(StackError, "is running"):
            localstack.install(False)

    def test_remove_keeps_the_data(self):
        stack = localstack.install(False)
        before = self.secrets()
        localstack.remove(False)
        self.assertEqual((self.world.active, self.world.enabled, self.units(), self.tools()), (set(), set(), {}, []))
        self.assertFalse(paths.influxdb_conf().exists() or paths.grafana_conf().exists() or localstack.installed())
        self.assertEqual(self.secrets(), before)
        self.assertEqual(localstack.install(False), stack)

    def test_what_a_run_that_was_killed_was_writing_is_deleted(self):
        """Also in the folders for the data, which would stay for it."""
        for action in (lambda: localstack.install(False), lambda: localstack.install(False), lambda: localstack.remove(False), lambda: localstack.remove(True)):
            left = [f.with_name(f".{f.name}.a1b2c3_d") for f in localstack.written()]
            for path in left:
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text("PASSWORD")
            action()
            self.assertEqual([p for p in left if p.exists()], [])
        self.assertFalse(paths.influxdb_data_dir().exists() or paths.grafana_data_dir().exists())

    def test_every_file_with_a_password_is_among_those_written(self):
        localstack.install(False)
        made = {p for name in localstack.DATA_NAMES for p in (localstack._data(name) / "secrets").iterdir()}
        self.assertEqual(made - set(localstack.written()), set())

    def test_remove_with_data_leaves_what_is_not_ours(self):
        localstack.install(False)
        (paths.grafana_data_dir() / "mine.txt").touch()
        localstack.remove(True)
        self.assertFalse(paths.influxdb_data_dir().exists())
        self.assertEqual([p.name for p in paths.grafana_data_dir().iterdir()], ["mine.txt"])
        localstack.remove(True)                # again: nothing is there, and that is fine

    def test_remove_data_on_another_drive(self):
        card = self.home / "sd card"
        card.mkdir()
        paths.data_dir().mkdir(parents=True)
        paths.influxdb_data_dir().symlink_to(card)
        localstack.install(False)
        self.assertTrue((card / "secrets").exists())
        localstack.remove(True)
        self.assertFalse(card.exists() or paths.influxdb_data_dir().is_symlink())

    def test_remove_deletes_nothing_while_something_runs(self):
        localstack.install(False)
        with mock.patch.object(localstack, "_systemctl", lambda verb, *a, **k: "active" if verb == "show" else ""):
            with self.assertRaisesRegex(StackError, "nothing was deleted"):
                localstack.remove(True)
        self.assertEqual(len(self.units()), 4)
        self.assertEqual(len(self.secrets()), 6)

    def test_stop_and_start(self):
        localstack.install(False)
        localstack.stop()
        self.assertEqual(self.world.active, set())
        localstack.start()
        self.assertEqual(self.world.active, {INFLUXDB, PORT, GRAFANA})
        localstack.remove(False)
        localstack.stop()
        with self.assertRaises(StackError):
            localstack.start()


class Errors(Home):
    def test_without_a_service_manager(self):
        done = mock.Mock(returncode=1, stdout="", stderr="Failed to connect to bus: No medium found")
        with mock.patch.object(localstack.subprocess, "run", return_value=done):
            with self.assertRaisesRegex(StackError, "without sudo"):
                localstack._systemctl("show")
            self.assertEqual(localstack._systemctl("show", check=False), "")

    def test_a_system_without_private_networks_is_refused(self):
        with mock.patch.object(localstack, "_systemctl"), mock.patch.object(localstack, "PROXY", str(self.home)):
            for outcome in ({"return_value": mock.Mock(returncode=1)}, {"side_effect": FileNotFoundError}):
                with self.subTest(outcome), mock.patch.object(localstack.subprocess, "run", **outcome):
                    with self.assertRaisesRegex(StackError, "user namespaces"):
                        localstack._check_system()
            with mock.patch.object(localstack.subprocess, "run", return_value=mock.Mock(returncode=0)):
                localstack._check_system()

    def test_wait_says_where_to_look(self):
        with mock.patch.object(localstack, "_state", return_value="activating"):
            with self.assertRaisesRegex(StackError, "journalctl --user -u ltfa-influxdb$"):
                localstack._wait("InfluxDB", INFLUXDB, 60, lambda: False)

    def test_errors_of_the_clients_and_the_disk_become_sentences(self):
        for error, said in ((web.ClientError("Grafana said no"), "said no"), (OSError(13, "Permission denied", "/x"), "^Permission denied: /x$"),
                            (OSError(28, "No space left on device", "/x"), "^The disk is full. Free some space and run this again.$"),
                            # A folder that was copied.
                            (shutil.Error([("/x", "/y", "[Errno 28] No space left on device: '/y'")]), "^The disk is full")):
            with self.subTest(error), self.assertRaisesRegex(StackError, said), localstack._plain_errors():
                raise error

    def test_a_state_that_cannot_be_asked_is_an_error_and_not_an_answer(self):
        done = mock.Mock(returncode=1, stdout="", stderr="Failed to connect to bus: No medium found")
        with mock.patch.object(localstack.subprocess, "run", return_value=done):
            for ask in (localstack._state, localstack._main_pid):
                with self.subTest(ask.__name__), self.assertRaisesRegex(StackError, "does not answer"):
                    ask(GRAFANA)

    def test_a_unit_whose_state_is_unknown_is_stopped_all_the_same(self):
        with mock.patch.object(localstack, "_systemctl", return_value="") as systemctl:
            localstack.stop()
        self.assertEqual(systemctl.call_args, mock.call("stop", *localstack.STOP_ORDER))

    def test_which_grafana_runs_now(self):
        answer = {"status": 200, "body": b'{"database":"ok","version":"13.3.2"}'}

        class Handler(BaseHTTPRequestHandler):
            def do_GET(self):
                self.send_response(answer["status"])
                self.end_headers()
                self.wfile.write(answer["body"])

            def log_message(self, *_):
                pass

        server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        state = self.use(mock.patch.object(localstack, "_state", return_value="active"))
        self.use(mock.patch.object(localstack, "_main_pid", return_value=1))
        ports = self.use(mock.patch.object(localstack, "_listening", return_value={server.server_port}))
        self.assertEqual(localstack._grafana_up(), "13.3.2")
        answer["body"] = b'{"database":"ok"}'              # it can hide its version
        self.assertEqual(localstack._grafana_up(), "")
        answer["status"] = 503
        self.assertIsNone(localstack._grafana_up())
        answer["status"] = 200
        ports.return_value = set()                          # what listens there is not ours
        self.assertIsNone(localstack._grafana_up())
        ports.return_value, state.return_value = {server.server_port}, "activating"
        self.assertIsNone(localstack._grafana_up())

    def test_writing_replaces_as_a_whole(self):
        path = self.home / "new/file"
        self.assertTrue(localstack._write(path, "one"))
        self.assertFalse(localstack._write(path, "one"))
        with mock.patch.object(localstack.os, "replace", side_effect=OSError), contextlib.suppress(OSError):
            localstack._write(path, "two")
        self.assertEqual(path.read_text(), "one")
        self.assertEqual([p.name for p in path.parent.iterdir()], ["file"])

    def test_state_that_cannot_be_read_counts_as_none(self):
        paths.influxdb_data_dir().mkdir(parents=True)
        for text in ("", "[1]", "{"):
            (paths.influxdb_data_dir() / "state.json").write_text(text)
            self.assertEqual(localstack._read_state("influxdb"), {})
        localstack._save_state("influxdb", port=1)
        self.assertEqual(json.loads((paths.influxdb_data_dir() / "state.json").read_text()), {"port": 1})


if __name__ == "__main__":
    unittest.main()
