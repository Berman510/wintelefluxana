"""Tests of ltfa/setup.py with stand-ins for the servers, systemd, the downloads and the part that runs as root. The real ones: live_setup.py."""
import ast
import json
import os
import re
import subprocess
import tempfile
import threading
import time
import unittest
from datetime import UTC, datetime
from pathlib import Path
from unittest import mock

from ltfa import benchmark, collector, control, dashboards, downloads, localstack, paths, pcidentity, program, rootpart, setup, sidemenu, tray
from ltfa import settings as store
from ltfa.influx import InfluxError
from ltfa.settings import EXISTING, LOCAL, Login, Pc, Secrets, Settings
from ltfa.setup import Choices, SetupError

POSIX = os.name == "posix"
VERSION = program.version()
OLD_ROOT, NO_ROOT = "0.0.1", None


class FakeInflux:
    """One database with no PCs; accounts by name. Writing with an account whose right is 'read' is refused."""
    databases_, users, down = [], {}, False

    def __init__(self, url, user="", password="", token="", org="", *, major=None, timeout=30):
        self.url, self.user, self.password, self.major = url, user, password, major or 1

    def _may(self, *rights):
        if self.down:
            raise InfluxError("InfluxDB does not answer.")
        if self.user not in self.users or self.users[self.user][0] != self.password:
            raise InfluxError("InfluxDB refused the sign-in (401).", 401)
        if self.users[self.user][1] not in rights:
            raise InfluxError("This account may not do that (403).", 403)

    def _send(self, *_):
        if self.down:
            raise InfluxError("InfluxDB does not answer.")

    def query(self, db, q):
        self._may("admin", *(() if q.startswith(("SHOW USERS", "DROP")) else ("read", "all")))
        if q.startswith("DROP USER"):
            del self.users[q.split('"')[1]]
        return [{"user": name} for name in self.users] if q == "SHOW USERS" else []

    def write(self, db, lines):
        self._may("write", "all", "admin")

    def databases(self):
        self._may("admin")
        return list(self.databases_)

    def create_database(self, name, days=0):
        self._may("admin")
        new = name not in self.databases_
        self.databases_.append(name)
        return new

    def create_user(self, name, password, db, right, *, reset=False):
        self._may("admin")
        self.users[name] = (password, right)
        return mock.Mock(user=name, password=password, token="")


class Home(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.home = Path(temporary.name).resolve() / "a player"
        self.home.mkdir()
        self.use(mock.patch.dict(os.environ, {"HOME": str(self.home), "XDG_DATA_HOME": "", "XDG_CONFIG_HOME": "", "XDG_STATE_HOME": "",
                                              "LTFA_TEST_ROOT": str(self.home / "no system")}))
        self.steps = []

    def use(self, patch):
        self.addCleanup(patch.stop)
        return patch.start()

    def files(self):
        return {str(p.relative_to(self.home)): os.readlink(p) if p.is_symlink() else p.read_text(encoding="utf-8", errors="replace")
                for p in self.home.rglob("*") if (p.is_file() or p.is_symlink()) and not p.name.endswith(".lock")}

    def merged(self, was=None, secrets=Secrets(), **choices):
        run = setup._Run(Choices(**choices), lambda step: None, None)
        run.secrets = secrets
        run._merge(was)
        return run


class WhatIsWanted(Home):
    """Choices, what the install has, and what a prototype had."""
    THERE = dict(mode=EXISTING, influx_url="http://db:8086", grafana_url="http://db:3000", grafana=Login(token="g"))

    def test_a_first_install_gets_servers_of_its_own(self):
        s = self.merged().settings
        self.assertEqual((s.mode, s.database, s.lan, s.dashboards, s.version), (LOCAL, "pcmetrics", False, ("Canvas", "Full"), VERSION))

    def test_without_choices_an_install_keeps_its_settings(self):
        was = Settings(version="0.1.0", mode=EXISTING, influx_url="http://db:8086", influx_major=2, database="games", org="home",
                       grafana_url="http://db:3000", dashboards=("Phone",), datasource="PC Metrics 2", datasource_uid="u", system_services=False)
        secrets = Secrets(Login(token="w"), Login(token="r"), Login(token="g"))
        run = self.merged(was, secrets)
        self.assertEqual(run.settings, setup.replace(was, version=VERSION))
        self.assertEqual(run.secrets, secrets)

    def test_an_address_of_a_server_means_a_server_that_is_there(self):
        self.assertEqual(self.merged(influx_url="http://db:8086").settings.mode, EXISTING)

    def test_a_sign_in_is_not_sent_to_another_address(self):
        was = Settings(mode=EXISTING, influx_url="http://db:8086", grafana_url="http://db:3000", datasource_uid="u")
        secrets = Secrets(Login("w", "1"), Login("r", "2"), Login(token="g"))
        run = self.merged(was, secrets, influx_url="http://other:8086")
        self.assertEqual(run.secrets, Secrets(grafana=Login(token="g")))
        with self.assertRaisesRegex(SetupError, "Grafana"):
            self.merged(was, secrets, grafana_url="http://other:3000")
        self.assertEqual(self.merged(was, secrets, influx_url="http://db:8086/").secrets, secrets)
        self.assertEqual(self.merged(was, secrets, mode=LOCAL).secrets, Secrets())

    def test_the_prototypes_settings_are_taken_over(self):
        paths.telegraf_env().parent.mkdir(parents=True)
        paths.telegraf_env().write_text("LTFA_INFLUX_URL=http://db:8086\nLTFA_INFLUX_DB=ltfa_dev\nLTFA_INFLUX_USER=u\nLTFA_INFLUX_PASSWORD=p\n")
        run = self.merged()
        self.assertEqual((run.settings.mode, run.settings.influx_url, run.settings.database), (EXISTING, "http://db:8086", "ltfa_dev"))
        self.assertEqual(run.secrets.influx_write, Login("u", "p"))
        self.assertEqual(self.merged(mode=LOCAL).settings.mode, LOCAL)
        # Its password is not for another address.
        self.assertFalse(self.merged(influx_url="http://other:8086").secrets.influx_write)

    def test_what_cannot_be_is_refused(self):
        for choices, said in ((dict(mode="cloud"), "local"), (dict(pc_name="a", continue_pc="b"), "not both"), (dict(pc_name="a\nb"), "cannot be used"),
                              (dict(dashboards=("Full", "Nice")), "Nice"), (dict(days=-1), "negative"), (dict(mode=LOCAL, influx_url="http://db:8086"), "existing servers"),
                              (dict(mode=EXISTING), "--influx-url"), (dict(mode=EXISTING, influx_url="http://db:8086", lan=True), "on this PC"),
                              (dict(mode=EXISTING, influx_url="http://db:8086", grafana_url="http://db:3000"), "token for Grafana")):
            with self.subTest(said), self.assertRaisesRegex(SetupError, said):
                self.merged(**choices)

    def test_no_secret_is_in_the_text_of_choices(self):
        login = Login("me", "hidden-word", "hidden-word")
        self.assertNotIn("hidden-word", repr(Choices(influx_admin=login, influx_write=login, influx_read=login, grafana=login)))


class Space(Home):
    def test_it_is_enough_for_every_download_after_the_others(self):
        pins = {n: mock.Mock(size=s, version="1") for n, s in (("telegraf", 100), ("powershell", 10), ("influxdb", 20), ("grafana", 200))}
        for name, pin in pins.items():
            pin.name = name
        self.use(mock.patch.object(downloads, "pins", lambda: pins))
        self.assertEqual(setup.space_needed(EXISTING) - setup.ROOM, 500)                     # telegraf packed and unpacked; the other fits after it
        # telegraf, powershell and influxdb unpacked, then grafana packed and unpacked
        self.assertEqual(setup.space_needed(LOCAL) - setup.ROOM, 4 * 130 + 5 * 200)
        marker = paths.tools_dir() / "grafana-1" / downloads.MARKER
        marker.parent.mkdir(parents=True)
        marker.write_text("x")
        self.assertEqual(setup.space_needed(LOCAL) - setup.ROOM, 4 * 110 + 5 * 20)


@unittest.skipUnless(POSIX, "setup needs Linux")
class Runs(Home):
    def setUp(self):
        super().setUp()
        self.root, self.states, self.enabled, self.arrived, self.pages = NO_ROOT, {}, {}, True, 0
        FakeInflux.databases_, FakeInflux.down = [], False
        FakeInflux.users = {"ltfa_admin": ("a", "admin"), "grafana": ("r", "read")}
        self.calls = []

        def systemctl(*arguments, check=True):
            verb, unit = arguments[0], arguments[-1]
            self.calls.append(arguments)
            if verb in ("start", "restart"):
                self.states[unit] = "active"
            elif verb == "stop":
                self.states[unit] = "inactive"
            elif verb in ("enable", "disable"):
                self.enabled.update({u: verb + "d" for u in arguments[1:]})
            elif "--property=ActiveState" in arguments:
                return self.states.get(unit, "inactive")
            elif "--property=UnitFileState" in arguments:
                return self.enabled.get(unit, "")
            return ""
        self.use(mock.patch.object(collector, "systemctl", systemctl))
        self.use(mock.patch.object(collector.time, "sleep", lambda s: None))
        self.use(mock.patch.object(collector, "start", lambda restart=False: systemctl("enable", collector.UNIT) + systemctl("start", collector.UNIT)))
        self.use(mock.patch.object(collector, "hardware", lambda: ("CPU", "GPU")))
        self.use(mock.patch.object(collector, "wait_for_services", lambda: []))
        self.use(mock.patch.object(collector, "scan", lambda into, tree: into.write_text('{"readings": [{"reading": "cpu_total_usage"}]}')))
        self.use(mock.patch.object(control, "_reload_bus", lambda: None))
        self.use(mock.patch.object(tray, "_has_panel", lambda: False))

        def generate(scan, into, host, kinds, *_):
            (into / "dashboard.json").write_text("{}")
            return dashboards.Made({"Full": into / "dashboard.json"}, [])
        self.use(mock.patch.object(dashboards, "generate", generate))
        self.use(mock.patch.object(dashboards, "publish", lambda *a: dashboards.Published("http://127.0.0.1:3000/d/x", {"Full": "created"})))
        self.use(mock.patch.multiple(dashboards, before=lambda *a: dashboards.Before({}, {}), put_back=mock.Mock(return_value=[])))
        self.use(mock.patch.object(downloads, "fetch", lambda name, into, progress=None: into))
        self.use(mock.patch.object(setup, "Influx", FakeInflux))
        self.use(mock.patch.object(setup, "Grafana")).return_value = mock.Mock(
            root="http://127.0.0.1:3000", datasource_name="PC Metrics", ensure_datasource=lambda *a, **k: "uid",
            health=lambda: {"version": "13.4.1", "can_write": True, "unencrypted": False})
        self.use(mock.patch.object(setup, "_through_grafana", lambda *a: lambda query: []))
        self.use(mock.patch.object(setup._Run, "_datasources", lambda run, client: []))
        self.use(mock.patch.object(setup.web, "send", mock.Mock(side_effect=AssertionError("a test asked a real server"))))
        values = iter(range(1, 10**9))
        self.use(mock.patch.object(setup, "_last_value", lambda *a: float(next(values)) if self.arrived else None))
        self.use(mock.patch.object(setup, "ARRIVE", 0.2))
        self.use(mock.patch.object(setup.identity, "read_database", lambda *a: pcidentity.Database(True)))
        self.use(mock.patch.object(setup.identity, "ensure_key", lambda *a: ()))
        unit = paths.user_units_dir() / localstack.INFLUXDB

        def install(lan, *, database, days, progress, undoable, made):
            self.assertTrue(undoable)
            unit.parent.mkdir(parents=True, exist_ok=True)
            unit.write_text("x")
            for name, word in (("ltfa_admin", "a"), ("grafana", "r")):
                store.write_file(paths.influxdb_data_dir() / "secrets" / name, word)
            return localstack.Stack("http://127.0.0.1:8086", "telegraf", "t", database, "http://127.0.0.1:3000", "admin", "p", "grafana-word", "uid", lan)
        self.use(mock.patch.multiple(localstack, install=install, undo=mock.Mock(return_value=[]), finish=mock.Mock(), installed=unit.exists,
                                     keep_days=mock.Mock(), start=mock.Mock(),
                                     stop=mock.Mock(), remove=mock.Mock(side_effect=lambda data: unit.unlink(missing_ok=True)), free_port=lambda first: first))

        def has(version):
            def act(*_):
                self.root = version
                self.calls.append(("root", version))
                return []
            return mock.Mock(side_effect=act)
        self.use(mock.patch.multiple(rootpart, installed_version=lambda: self.root, install_root_part=has(VERSION), update_root_part=has(VERSION),
                                     remove_root_part=has(None), has_password=lambda: True,
                                     service_states=lambda: {s: "active" for s in rootpart.SERVICES}))

    def run_setup(self, *, ask=None, **choices):
        return setup.run(Choices(**choices), self.steps.append, ask=ask)

    def asked_for_root(self):
        return [c for c in self.calls if c[0] == "root"]

    def test_every_step_is_reported(self):
        result = self.run_setup()
        self.assertEqual([(s.name, s.state) for s in self.steps if s.state != "running"], [(name, "done") for name in setup.STEPS])
        self.assertEqual((result.link, result.missing), ("http://127.0.0.1:3000/d/x", ()))
        self.assertFalse((paths.data_dir() / "setup-undo.json").exists())
        self.assertFalse(list(paths.data_dir().glob(".setup-*")))

    def test_the_collector_has_a_login_that_can_only_write(self):
        self.run_setup()
        writer = store.load_secrets().influx_write
        self.assertEqual(FakeInflux.users[writer.user], (writer.password, "write"))
        self.assertEqual((collector.secrets_dir() / "influx_user").read_text(), writer.user)

    def test_a_second_run_asks_for_no_password_and_changes_nothing(self):
        self.run_setup()
        before = self.files()
        self.calls.clear()
        self.run_setup()
        self.assertEqual(self.asked_for_root(), [])
        self.assertEqual([c for c in self.calls if c[0] in ("restart", "stop")], [])
        self.assertEqual(self.files(), before)

    def test_a_failure_at_any_step_goes_back(self):
        for step in setup.STEPS:
            for error in (SetupError("made up"), OSError(28, "No space left on device"), KeyboardInterrupt(), RuntimeError("bug")):
                with self.subTest(step, error=type(error).__name__):
                    real = getattr(setup._Run, "_" + step)

                    def worse(run):
                        real(run)
                        raise error
                    with mock.patch.object(setup._Run, "_" + step, worse), \
                            self.assertRaises(SetupError if isinstance(error, (SetupError, OSError)) else type(error)):
                        self.run_setup()
                    left = {n for n in self.files() if "influxdb" not in n and not n.endswith("pc.json")}
                    kept = setup._chosen_file()         # what was chosen, for the next run
                    self.assertEqual(left, set() if step == "check" else {str(kept.relative_to(self.home))})
                    if step != "check":
                        self.assertEqual(kept.stat().st_mode & 0o777, 0o600)
                        kept.unlink()
                    self.assertFalse(localstack.installed())
                    self.assertNotEqual(self.states.get(collector.UNIT), "active")

    def test_a_failed_change_leaves_the_install_running(self):
        self.run_setup()
        before = self.files()
        self.arrived = False
        with self.assertRaisesRegex(SetupError, "No value of this PC arrived"):
            self.run_setup(dashboards=("Phone",), days=90)
        after = self.files()
        self.assertEqual(before, after)
        self.assertEqual(self.states[collector.UNIT], "active")
        localstack.undo.assert_called()

    def test_the_last_values_of_an_older_collector_do_not_count(self):
        with mock.patch.object(setup, "_last_value", lambda *a: 5.0), self.assertRaisesRegex(SetupError, "No value of this PC arrived"):
            self.run_setup()

    def test_what_stays_after_a_failure_is_named(self):
        FakeInflux.users["w"] = ("1", "all")
        self.arrived = False
        with self.assertRaises(SetupError) as caught:
            self.run_setup(influx_url="http://127.0.0.1:8086", influx_write=Login("w", "1"), influx_read=Login("grafana", "r"),
                           grafana_url="http://127.0.0.1:3000", grafana=Login(token="g"))
        self.assertEqual([x.split(",")[0].split(" as ")[0] for x in caught.exception.left],
                         ["the new system services", f"the name {setup.socket.gethostname()} in the database pcmetrics", "what was recorded meanwhile", "what was chosen for this setup"])
        self.assertIn(", ".join(caught.exception.left), self.steps[-1].detail)

    def test_a_run_cut_off_while_clearing_up_is_done(self):
        """What was there before is being deleted by then, so a failure of the next run must not go back to it."""
        old = paths.app_dir("0.0.1")
        old.mkdir(parents=True)
        program._link("0.0.1")
        real = program.finish

        def cut():
            real()
            raise SystemExit
        with mock.patch.object(program, "finish", cut), self.assertRaises(SystemExit):
            self.run_setup()
        self.arrived = False
        with self.assertRaises(SetupError):
            self.run_setup()
        self.assertTrue((paths.current_link() / "ltfa").is_dir())
        self.assertEqual(self.states[collector.UNIT], "active")

    def test_what_is_kept_for_going_back_is_from_this_run(self):
        self.run_setup()
        stale = paths.app_root() / f".before-{VERSION}"
        stale.mkdir()
        (paths.app_dir(VERSION) / "ltfa/cli.py").write_text("old")
        self.arrived = False
        with self.assertRaises(SetupError):
            self.run_setup()
        self.assertEqual((paths.app_dir(VERSION) / "ltfa/cli.py").read_text(), "old")

    def test_ctrl_c_at_the_password_says_when_the_system_services_stay(self):
        def done_all_the_same(*_):
            self.root = VERSION
            raise KeyboardInterrupt
        with mock.patch.object(rootpart, "install_root_part", side_effect=done_all_the_same), self.assertRaises(KeyboardInterrupt):
            self.run_setup()
        self.assertIn("system services", self.steps[-1].detail)

    def test_a_paused_install_is_paused_again_after_a_failure(self):
        self.run_setup()
        setup.pause()
        self.assertTrue(collector.paused())
        self.arrived = False
        with self.assertRaises(SetupError):
            self.run_setup()
        self.assertTrue(collector.paused())
        self.assertNotEqual(self.states[collector.UNIT], "active")

    def test_a_run_that_was_cut_off_still_goes_back_to_before_it(self):
        with mock.patch.object(setup._Run, "_failed", lambda run, error: (_ for _ in ()).throw(SystemExit)), \
                mock.patch.object(setup._Run, "_scan", mock.Mock(side_effect=RuntimeError)), self.assertRaises(SystemExit):
            self.run_setup()
        self.assertTrue(paths.settings_file().exists())
        self.arrived = False
        with self.assertRaises(SetupError):
            self.run_setup()
        self.assertFalse(paths.settings_file().exists())
        self.assertFalse(paths.app_root().exists())
        self.assertFalse(localstack.installed())

    def test_going_back_that_fails_is_told_and_tried_again_next_time(self):
        self.arrived = False
        with mock.patch.object(program, "undo", mock.Mock(side_effect=OSError("made up"))), self.assertRaisesRegex(SetupError, "failed too.*made up"):
            self.run_setup()
        self.assertTrue((paths.data_dir() / "setup-undo.json").exists())

    def test_an_older_or_missing_root_part(self):
        for there, used in ((OLD_ROOT, rootpart.update_root_part), (NO_ROOT, rootpart.install_root_part)):
            with self.subTest(there):
                self.root = there
                self.run_setup()
                self.assertEqual((used.call_count, self.root), (1, VERSION))

    def test_a_repair_as_root_takes_nothing_from_the_users_folder(self):
        """Any program of the user can change what is in there. Root gets the release itself, unless the person names a file."""
        self.run_setup()
        self.assertEqual(rootpart.install_root_part.call_count, 1)          # a first install trusts the package that was started
        rootpart.install_root_part.reset_mock()
        installed = paths.app_dir(VERSION)
        (installed / "root/install").write_text("touch /owned")
        down = mock.patch.object(rootpart, "service_states", lambda: {s: "failed" for s in rootpart.SERVICES})
        with down, mock.patch.object(program, "HERE", installed), mock.patch.object(program, "root_package", wraps=program.root_package) as packed:
            self.run_setup()
            rootpart.update_root_part.assert_called_once_with(VERSION, [])
            packed.assert_not_called()
            rootpart.install_root_part.assert_not_called()
            package = self.home / "package.tar.gz"
            Path(f"{package}.sha256").write_text("ab12  package.tar.gz\n")
            self.run_setup(package=package)
            rootpart.install_root_part.assert_called_once_with(package, "ab12", [])
            packed.assert_not_called()

    def test_a_version_that_is_no_release_needs_its_package(self):
        with mock.patch.object(rootpart.subprocess, "run", return_value=mock.Mock(returncode=16, stderr=b"")), \
                self.assertRaises(rootpart.RootPartError) as caught:
            rootpart._as_root(["made up"])
        code, message = caught.exception.reason, str(caught.exception)
        for there, done in ((VERSION, "repaired"), (OLD_ROOT, "updated")):
            with self.subTest(there):
                self.root = there
                with mock.patch.object(rootpart, "service_states", lambda: {s: "failed" for s in rootpart.SERVICES}), \
                        mock.patch.object(rootpart, "update_root_part", side_effect=rootpart.RootPartError(code, message)):
                    notes = self.run_setup().notes
                self.assertIn(f"The system services were not {done}: {message}", notes)         # and not to run the same again
                self.assertIn("Give its package: ~/.local/bin/ltfa setup --package FILE", message)
                self.assertEqual(self.root, there)

    def test_a_package_is_used_with_its_checksum(self):
        package = self.home / "package.tar.gz"
        with self.assertRaisesRegex(SetupError, "sha256 is missing"):
            self.run_setup(package=package)
        Path(f"{package}.sha256").write_text("ab12  package.tar.gz\n")
        self.run_setup(package=package)
        rootpart.install_root_part.assert_called_once_with(package, "ab12", [])

    def test_setup_goes_on_without_the_system_services(self):
        for reason in ("no_password", "cancelled", "refused", "newer", "download", "failed"):
            with self.subTest(reason):
                self.root = None
                with mock.patch.object(rootpart, "install_root_part", side_effect=rootpart.RootPartError(reason, "Made up.")):
                    result = self.run_setup()
                self.assertIn("frame rates of games", [m.what for m in result.missing])
                self.assertTrue(any("Made up." in note for note in result.notes))
                self.assertEqual(next(s.state for s in self.steps[::-1] if s.name == "services"), "skipped")

    def test_a_package_that_was_changed_stops_it(self):
        with mock.patch.object(rootpart, "install_root_part", side_effect=rootpart.RootPartError("changed", "Made up.")), self.assertRaises(SetupError):
            self.run_setup()
        self.assertFalse(paths.settings_file().exists())

    def test_ctrl_c_at_the_password_that_came_too_late_counts_what_is_there(self):
        def installed_after_all(*_):
            self.root = VERSION
            raise rootpart.RootPartError("cancelled", "Made up.")
        with mock.patch.object(rootpart, "install_root_part", side_effect=installed_after_all):
            self.assertEqual(self.run_setup().missing, ())

    def test_an_account_without_a_password_is_not_asked(self):
        with mock.patch.object(rootpart, "has_password", lambda: False):
            result = self.run_setup()
        self.assertEqual(self.asked_for_root(), [])
        self.assertTrue(any("passwd" in n for n in result.notes))

    def test_marks_from_the_root_part_are_used(self):
        """Of an install and of an update alike, for all of the database's keys; the first key is the one that counts."""
        keys = tuple(pcidentity.Key(k * 32, n) for n, k in enumerate(("cd", "ef")))
        seen = []
        real = pcidentity.answer
        for there, name in ((NO_ROOT, "install_root_part"), (OLD_ROOT, "update_root_part")):
            with self.subTest(name), mock.patch.object(rootpart, name, return_value=["ab" * 32, "12" * 32]) as act, \
                    mock.patch.object(setup.identity, "answer", lambda here, *a, **k: seen.append(here) or real(here, *a, **k)), \
                    mock.patch.object(setup.identity, "read_database", lambda *a: pcidentity.Database(True, keys=keys)):
                self.root = there
                store.pc_file().unlink(missing_ok=True)
                self.run_setup()
                self.assertEqual(act.call_args.args[-1], ["cd" * 32, "ef" * 32])
                self.assertEqual((store.load_pc().mark, store.load_pc().key, seen[-1].marks), ("ab" * 32, "cd" * 32, ("ab" * 32, "12" * 32)))
                self.assertIn(f'hardware="{"ab" * 32}"', collector.registration_file().read_text())

    def test_a_look_up_that_fails_stops_a_new_install_and_not_one_that_is_there(self):
        bad = pcidentity.Database(problem="made up", failed=True)
        with mock.patch.object(setup.identity, "read_database", lambda *a: bad):
            with self.assertRaisesRegex(SetupError, r"could not be looked up \(made up\)"):
                self.run_setup()
            self.assertEqual(self.run_setup(pc_name="mine").pc, "mine")
            again = self.run_setup()
        self.assertEqual(again.pc, "mine")
        self.assertTrue(any("look-up failed (made up)" in n for n in again.notes), again.notes)

    def test_it_says_how_far_back_an_influxdb_3_was_searched(self):
        with mock.patch.object(setup.identity, "read_database", lambda *a: pcidentity.Database(True, looked_back=(90, 7))):
            self.assertTrue(any("look back 90 days" in n for n in self.run_setup().notes))
            self.assertFalse(any("look back" in n for n in self.run_setup().notes))         # it knows its own ID: nothing was searched for

    def last_check(self, *looks, failed=False):
        """The last check alone, after the look at the start failed; looks: what each one finds, the last of them again and again."""
        run = setup._Run(Choices(), lambda step: None, None, Settings())
        run.reader, run.pc, run.database = (lambda q: []), Pc("x", "deck"), pcidentity.Database(failed=failed)
        looks = list(looks)

        def look(*_):
            one = looks.pop(0) if len(looks) > 1 else looks[0]
            if isinstance(one, Exception):
                raise one
            return one
        ticks = iter(range(10000))
        with mock.patch.object(setup, "_last_value", look), mock.patch.object(setup.time, "sleep", lambda s: None), \
                mock.patch.object(setup.time, "monotonic", lambda: next(ticks)), mock.patch.object(setup, "ARRIVE", 20):
            return run._verify()

    def test_an_old_value_is_not_taken_for_a_new_one_when_the_look_at_the_start_failed(self):
        self.assertIn("are in the database", self.last_check(5.0, 5.0, 6.0))
        with self.assertRaisesRegex(SetupError, "No value of this PC arrived"):
            self.last_check(5.0)

    def test_a_database_that_was_not_searched_by_choice_does_not_fail_the_last_check(self):
        broken = InfluxError("timeout")
        with self.assertRaisesRegex(setup._Skip, "timeout"):
            self.last_check(broken, failed=True)
        with self.assertRaisesRegex(SetupError, "timeout"):
            self.last_check(broken)

    def test_an_id_without_an_install_goes_on_with_the_name_it_registered(self):
        store.save_pc(Pc("1f0e6c1a-5a51-4c7e-9a10-3b1f5b0c2d4e", "old-name"))
        seen = []
        real = pcidentity.answer
        with mock.patch.object(setup.identity, "answer", lambda here, *a, **k: seen.append(here) or real(here, *a, **k)):
            self.run_setup()
            self.run_setup()
        self.assertEqual([(h.id[:4], h.name) for h in seen], [("1f0e", ""), ("1f0e", seen[0].system_name)])

    def test_the_id_of_a_failed_run_is_not_given_to_a_prototype_of_another_name(self):
        """It is the name that the prototype sends under that counts, unless the kept one is asked for."""
        kept = Pc("1f0e6c1a-5a51-4c7e-9a10-3b1f5b0c2d4e", "chosen-before")
        seen = []
        real = pcidentity.answer
        with mock.patch.object(setup.identity, "answer", lambda here, *a, **k: seen.append(here) or real(here, *a, **k)):
            for name in ("", "chosen-before"):
                store.save_pc(kept)
                store.write_file(paths.telegraf_conf(), "# of the prototype")
                self.run_setup(pc_name=name)
                setup.uninstall()
        self.assertEqual([(h.id[:4], h.name == h.system_name) for h in seen], [("", True), ("1f0e", True)])

    def test_without_a_look_at_the_database_it_keeps_the_name_it_had(self):
        store.save_pc(Pc("1f0e6c1a-5a51-4c7e-9a10-3b1f5b0c2d4e", "old-name"))
        FakeInflux.users["w"] = ("1", "write")
        self.assertEqual(self.run_setup(influx_url="http://127.0.0.1:8086", influx_write=Login("w", "1")).pc, "old-name")

    def test_a_name_that_is_taken_stops_it_before_the_collector(self):
        with mock.patch.object(setup.identity, "answer", side_effect=pcidentity.IdentityError("taken")), self.assertRaisesRegex(SetupError, "taken"):
            self.run_setup()
        self.assertIsNone(store.load_pc())

    def test_nothing_is_changed_without_space_or_as_root(self):
        before = self.files()
        with mock.patch.object(setup.shutil, "disk_usage", lambda p: mock.Mock(free=10**8)), self.assertRaisesRegex(SetupError, "free space"):
            self.run_setup()
        with mock.patch.object(os, "geteuid", lambda: 0), self.assertRaisesRegex(SetupError, "without sudo"):
            self.run_setup()
        with mock.patch.object(setup.platform, "machine", lambda: "aarch64"), self.assertRaisesRegex(SetupError, "64-bit"):
            self.run_setup()
        self.assertEqual(self.files(), before)

    def test_an_older_version_does_not_replace_a_newer_one(self):
        store.save_settings(Settings(version="99.0.0"))
        with self.assertRaisesRegex(SetupError, "newer"):
            self.run_setup()

    def test_one_setup_at_a_time(self):
        inside, go_on = threading.Event(), threading.Event()
        real = setup._Run._check

        def slow(run):
            inside.set()
            go_on.wait(10)
            return real(run)
        with mock.patch.object(setup._Run, "_check", slow):
            first = threading.Thread(target=self.run_setup)
            first.start()
            inside.wait(10)
            try:
                with self.assertRaisesRegex(SetupError, "Another setup"):
                    self.run_setup()
            finally:
                go_on.set()
                first.join()

    def test_others_can_see_that_it_is_at_work(self):
        """A benchmark, which setup would cut off, looks late whether one runs."""
        self.assertFalse(setup.busy())
        self.assertEqual(self.files(), {})
        seen, real = [], setup._Run._check
        with mock.patch.object(setup._Run, "_check", lambda run: seen.append(setup.busy()) or real(run)):
            self.run_setup()
        with mock.patch.object(setup._Run, "_scan", lambda run: seen.append(setup.busy())):
            setup.rescan()
        self.assertFalse(setup.busy())
        with mock.patch.object(collector, "remove", lambda: seen.append(setup.busy()) or []):
            setup.uninstall()
        self.assertEqual(seen, [True] * 3)
        self.assertFalse(setup.busy())

    @unittest.skipIf(setup.fcntl is None, "needs the locks of Linux")
    def test_a_setup_at_work_is_not_taken_for_one_that_was_cut_off(self):
        """It works on when its window or terminal is gone, and the next look at it must not ask for a repair, which fails then."""
        running, real, seen = "Setup of LTFA is running. Wait until it is done.", setup._Run._scan, []
        self.run_setup()
        with mock.patch.object(setup, "_last_value", lambda *a: time.time() - 500):
            self.states[collector.UNIT] = "inactive"
            self.assertEqual(len(setup.status()["problems"]), 2)
            with mock.patch.object(setup._Run, "_scan", lambda run: seen.append(setup.status()) or real(run)):
                self.run_setup()
            self.states[collector.UNIT] = "inactive"
            setup._note_file().write_text("{}")
            with setup._locked():
                seen.append(setup.status())
        for got in seen:                            # what setup has stopped meanwhile is no problem of its own
            self.assertEqual((got["state"], got["problems"]), ("problem", [running]))
        self.assertEqual(len(seen), 2)
        self.states[collector.UNIT] = "active"
        with mock.patch.object(setup, "_last_value", lambda *a: time.time()):
            self.assertEqual(setup.status()["problems"], ["The last setup was cut off. Run ~/.local/bin/ltfa setup to finish it."])
            # It ends between the two looks.
            with mock.patch.object(setup, "busy", lambda: setup._note_file().unlink(missing_ok=True)):
                self.assertEqual(setup.status()["problems"], [])

    @unittest.skipIf(setup.fcntl is None, "needs the locks of Linux")
    def test_looking_disturbs_neither_setup_nor_another_look(self):
        self.run_setup()
        with open(paths.data_dir() / ".setup.lock", "rb") as look:
            setup.fcntl.flock(look, setup.fcntl.LOCK_SH)
            self.assertFalse(setup.busy())
            threading.Timer(0.1, lambda: setup.fcntl.flock(look, setup.fcntl.LOCK_UN)).start()
            self.run_setup()

    def test_data_on_another_drive(self):
        drive = self.home / "drive"
        drive.mkdir()
        self.run_setup(data_folder=drive)
        self.assertEqual(paths.influxdb_data_dir().resolve(), drive / "ltfa-influxdb")
        self.run_setup(data_folder=drive)
        other = self.home / "other"
        other.mkdir()
        with self.assertRaisesRegex(SetupError, "does not move it"):
            self.run_setup(data_folder=other)
        self.assertEqual(paths.influxdb_data_dir().resolve(), drive / "ltfa-influxdb")

    def test_a_drive_that_cannot_keep_files_private_is_refused(self):
        (self.home / "drive/ltfa-influxdb").mkdir(parents=True, mode=0o755)
        with mock.patch.object(Path, "chmod", lambda *a: None), self.assertRaisesRegex(SetupError, "private"):
            setup._link_data(self.home / "drive")
        self.assertFalse(paths.influxdb_data_dir().is_symlink())

    def test_a_pause_stops_the_servers_on_this_pc_also_at_the_next_sign_in(self):
        self.run_setup()
        setup.pause()
        localstack.stop.assert_called_once()
        self.assertEqual({self.enabled[u] for u in (*localstack.ENABLED, collector.UNIT)}, {"disabled"})
        setup.resume()
        localstack.start.assert_called_once()
        self.assertEqual({self.enabled[u] for u in (*localstack.ENABLED, collector.UNIT)}, {"enabled"})

    def test_data_removed_with_the_empty_folders_that_influxdb_makes(self):
        """A library in it makes .cache/snowflake in its home, which would keep the folder."""
        self.run_setup()
        empty, full = paths.influxdb_data_dir() / ".cache/snowflake", paths.influxdb_data_dir() / "mine/too"
        empty.mkdir(parents=True)
        full.mkdir(parents=True)
        (full / "file").write_text("x")
        setup.uninstall(remove_data=True)
        self.assertEqual((empty.parent.exists(), (full / "file").exists()), (False, True))

    def test_existing_servers_get_logins_of_their_own_and_lose_them_again(self):
        admin = dict(influx_url="http://127.0.0.1:8086", influx_admin=Login("ltfa_admin", "a"))
        self.arrived = False
        with self.assertRaises(SetupError):
            self.run_setup(**admin)
        self.assertEqual(set(FakeInflux.users), {"ltfa_admin", "grafana"})
        self.arrived = True
        self.run_setup(**admin)
        secrets = store.load_secrets()
        self.assertEqual([FakeInflux.users[x.user][1] for x in (secrets.influx_write, secrets.influx_read)], ["write", "read"])
        self.assertNotIn('"ltfa_admin"', paths.secrets_file().read_text())
        self.run_setup(**admin)
        self.assertEqual(store.load_secrets(), secrets)

    def test_a_login_for_reading_is_tried_once_there_is_a_database(self):
        admin = dict(influx_url="http://127.0.0.1:8086", influx_admin=Login("ltfa_admin", "a"), influx_read=Login("grafana", "wrong"))
        FakeInflux.databases_ = ["pcmetrics"]
        with self.assertRaisesRegex(SetupError, "401"):
            self.run_setup(**admin)
        self.assertEqual(self.files(), {})
        FakeInflux.databases_ = []
        self.run_setup(**(admin | {"influx_read": Login("grafana", "r")}))

    def test_a_login_that_cannot_write_is_refused_before_anything_is_changed(self):
        for login in (Login("grafana", "r"), Login("grafana", "wrong")):
            with self.assertRaisesRegex(SetupError, "may not write"):
                self.run_setup(influx_url="http://127.0.0.1:8086", influx_write=login)
        self.assertEqual(self.files(), {})

    def test_without_a_login_that_can_read_setup_says_what_it_could_not_check(self):
        FakeInflux.users["w"] = ("1", "write")
        result = self.run_setup(influx_url="http://127.0.0.1:8086", influx_write=Login("w", "1"))
        self.assertTrue(any("could not be checked" in n for n in result.notes))
        self.assertEqual(next(s.state for s in self.steps if s.name == "verify" and s.state != "running"), "skipped")

    def test_from_local_to_existing_servers_removes_the_local_ones_but_not_their_data(self):
        self.run_setup()
        FakeInflux.users["w"] = ("1", "all")
        result = self.run_setup(influx_url="http://127.0.0.1:9086", influx_write=Login("w", "1"))
        localstack.remove.assert_called_once_with(False)
        self.assertTrue(any("stays in" in n for n in result.notes))

    def test_rescan_needs_a_running_collector(self):
        with self.assertRaisesRegex(SetupError, "not installed"):
            setup.rescan()
        self.run_setup()
        setup.rescan(self.steps.append)
        setup.pause()
        with self.assertRaisesRegex(SetupError, "paused"):
            setup.rescan()
        setup.resume()
        self.assertFalse(collector.paused())

    def test_status(self):
        self.assertEqual(setup.status()["state"], "not installed")
        self.run_setup()
        with mock.patch.object(setup, "_last_value", lambda *a: time.time() - 5):
            got = setup.status()
            self.assertEqual((got["state"], got["problems"], got["influxdb"]["newest_value_seconds"]), ("working", [], 5))
            self.assertIn("frame rates of games", [m["what"] for m in got["missing"]])
            json.dumps(got)
        with mock.patch.object(setup, "_last_value", lambda *a: time.time() - 500):
            self.assertEqual(setup.status()["state"], "problem")
        FakeInflux.down = True
        self.assertEqual(setup.status()["problems"], ["InfluxDB does not answer."])
        setup.pause()
        self.assertEqual((setup.status()["state"], setup.status()["problems"]), ("paused", []))
        text = json.dumps(setup.status())
        for login in (store.load_secrets().influx_write, store.load_secrets().grafana):
            self.assertNotIn(login.password or login.token, text)

    def test_uninstall_keeps_the_data_and_the_pcs_id(self):
        self.run_setup()
        notes = setup.uninstall()
        self.assertEqual({n for n in self.files() if "influxdb" not in n}, {".local/share/ltfa/pc.json"})
        localstack.remove.assert_called_once_with(False)
        self.assertTrue(any("stays in" in n for n in notes))

    def test_uninstall_goes_on_after_a_problem_and_can_be_repeated(self):
        self.run_setup()
        with mock.patch.object(rootpart, "remove_root_part", side_effect=rootpart.RootPartError("cancelled", "Made up.")), \
                self.assertRaisesRegex(SetupError, "Made up.*again"):
            setup.uninstall(remove_data=True)
        localstack.remove.assert_called_once_with(True)
        self.assertTrue(paths.command().exists())
        self.assertFalse(paths.settings_file().exists())
        setup.uninstall(remove_data=True)
        self.assertEqual({n for n in self.files() if "influxdb" not in n}, set())
        self.assertIsNone(self.root)

    def test_uninstall_deletes_nothing_when_the_collector_cannot_be_stopped(self):
        """Without an answer of the service manager, as another user, or with another home it would say removed, and values went on."""
        self.run_setup()
        before = self.files()
        for answer, said in ((collector.CollectorError("Failed to connect to bus: made up"), "Failed to connect to bus"),
                             (f"/home/else/.config/systemd/user/{collector.UNIT}\n", "/home/else/.config")):
            real = collector.systemctl

            def systemctl(*arguments, check=True):
                if "--property=FragmentPath" not in arguments and not isinstance(answer, Exception):
                    return real(*arguments, check=check)
                if isinstance(answer, Exception):
                    if check:
                        raise answer
                    return ""
                return answer
            with self.subTest(said), mock.patch.object(collector, "systemctl", systemctl), self.assertRaisesRegex(SetupError, f"{said}.*Nothing was deleted"):
                setup.uninstall(remove_data=True)
            self.assertEqual(self.files(), before)
        with mock.patch.object(setup.os, "geteuid", lambda: 0), self.assertRaisesRegex(SetupError, "without sudo.*Nothing was deleted"):
            setup.uninstall()
        self.assertEqual(self.files(), before)
        self.assertEqual(self.root, VERSION)

    def test_nobody_has_to_see_the_reports(self):
        """The terminal was closed: every report fails. Setup goes on, and when it fails it still goes back."""
        def closed(step):
            raise BrokenPipeError(32, "Broken pipe")
        setup.run(Choices(), closed)
        before = self.files()
        self.arrived = False
        with self.assertRaisesRegex(SetupError, "No value of this PC"):
            setup.run(Choices(lan=True, pc_name="other"), closed)
        self.assertEqual(self.files(), before)
        self.assertEqual(self.states[collector.UNIT], "active")
        setup.uninstall(True, closed)
        self.assertFalse(paths.settings_file().exists())

    def test_uninstall_of_nothing(self):
        self.assertEqual(setup.uninstall(), [])
        self.assertEqual(self.asked_for_root(), [])
        self.assertEqual(self.files(), {})

    def test_uninstall_ends_the_tray_and_the_control_service_first(self):
        """And the side menu: both call the control service, which the desktop starts for every call, and that one reads what the collector has."""
        (self.home / ".steam/steam").mkdir(parents=True)
        self.run_setup(side_menu=True)
        self.states |= {control.UNIT: "active", tray.UNIT: "active"}
        self.calls.clear()
        setup.uninstall(report=self.steps.append)
        self.assertEqual([c[-1] for c in self.calls if c[0] == "stop"][:4], [sidemenu.UNIT, tray.UNIT, control.UNIT, collector.UNIT])
        self.assertEqual([s.state for s in self.steps if s.name == "tray"], ["running", "done"])
        self.assertFalse([f for f in (*control.files(), *tray.files(), *sidemenu.files()) if f.exists()])

    def test_a_tray_that_cannot_be_removed_is_named_and_the_rest_goes_on(self):
        self.run_setup()
        with mock.patch.object(tray, "remove", return_value=["a file (made up)"]), self.assertRaisesRegex(SetupError, "a file .made up.*uninstall again"):
            setup.uninstall()
        self.assertFalse(paths.settings_file().exists())
        self.assertNotEqual(self.states[collector.UNIT], "active")

    def results(self) -> list[Path]:
        made = [paths.data_dir() / "benchmarks/20270101-a/session.json", paths.data_dir() / "exports/one.zip"]
        for file in made:
            file.parent.mkdir(parents=True)
            file.write_text("{}")
            (paths.data_dir() / file.relative_to(paths.data_dir()).parts[0] / ".lock").touch()
        return made

    def test_uninstall_keeps_benchmarks_and_exports_with_the_data_and_deletes_them_with_it(self):
        FakeInflux.users["w"] = ("1", "all")
        there = dict(influx_url="http://127.0.0.1:8086", influx_write=Login("w", "1"))
        for choices, words in ((there, "What you have measured and exported stays in"), ({}, "What was recorded stays in")):
            with self.subTest(words):
                self.run_setup(**choices)
                made = self.results()
                notes = setup.uninstall()
                self.assertTrue(all(f.exists() for f in made))
                self.assertTrue(any(n.startswith(words) and "~/.local/bin/ltfa uninstall --remove-data" in n for n in notes), notes)
                self.run_setup(**choices)
                setup.uninstall(remove_data=True)
                self.assertEqual({n for n in self.files() if "influxdb" not in n}, set())
                self.assertFalse([f for f in (paths.data_dir() / "benchmarks", paths.data_dir() / "exports") if f.exists()])

    def test_uninstall_leaves_no_folders_without_results(self):
        self.run_setup()
        for file in self.results():
            file.unlink()
        (paths.data_dir() / "benchmarks/20270101-a").rmdir()
        setup.uninstall()
        self.assertFalse([f for f in (paths.data_dir() / "benchmarks", paths.data_dir() / "exports") if f.exists()])

    def test_a_benchmark_that_runs_is_not_cut_off(self):
        """Before anything is changed or deleted. One that is cut off already stops nothing."""
        self.run_setup()
        before, running = self.files(), {"id": "x", "name": "My game", "started": 1.0, "interrupted": False}
        with mock.patch.object(benchmark, "state", lambda: {"running": running, "last": None}):
            self.calls.clear()
            for action, said in ((self.run_setup, "Nothing was changed"), (lambda: setup.uninstall(True), "Nothing was deleted")):
                with self.assertRaisesRegex(SetupError, f"'My game' is running.*~/.local/bin/ltfa benchmark stop. {said}"):
                    action()
                self.assertEqual(self.files(), before)
            self.assertFalse([c for c in self.calls if c[0] not in ("show", "is-system-running")], "a service was touched")
            running["interrupted"] = True
            self.run_setup()
            setup.uninstall()

    def test_uninstall_leaves_what_is_not_ours(self):
        self.run_setup()
        for folder in (paths.data_dir(), paths.config_dir(), paths.tools_dir(), paths.user_units_dir()):
            folder.mkdir(parents=True, exist_ok=True)
            (folder / "mine.txt").write_text("x")
        setup.uninstall()
        self.assertEqual(sum(n.endswith("mine.txt") for n in self.files()), 4)


class CommandName(Home):
    """How a person can type the command. SteamOS does not look for programs in ~/.local/bin."""

    @unittest.skipUnless(POSIX, "the command is for Linux")
    def test_it_is_the_short_one_only_when_that_is_this_install(self):
        other = self.home / "other"
        for command in (paths.command(), other / "ltfa"):
            command.parent.mkdir(parents=True)
            command.write_text("#!/bin/sh\n")
            command.chmod(0o755)
        mine = str(paths.command().parent)
        for path, name in (("/usr/bin:/bin", "~/.local/bin/ltfa"), (f"/usr/bin:{mine}", "ltfa"), (f"{other}:{mine}", "~/.local/bin/ltfa"),
                           (f"{mine}:{other}", "ltfa")):
            with self.subTest(path), mock.patch.dict(os.environ, {"PATH": path}):
                self.assertEqual(paths.command_name(), name)
        paths.command().unlink()
        with mock.patch.dict(os.environ, {"PATH": str(other)}):
            self.assertEqual(paths.command_name(), "~/.local/bin/ltfa")

    def test_no_message_names_it_in_another_way(self):
        for file in Path(setup.__file__).parent.glob("*.py"):
            tree = ast.parse(file.read_text(encoding="utf-8"))
            about = {id(n.body[0].value) for n in ast.walk(tree) if isinstance(n, (ast.Module, ast.ClassDef, ast.FunctionDef)) and n.body
                     and isinstance(n.body[0], ast.Expr)}
            texts = [n.value for n in ast.walk(tree) if isinstance(n, ast.Constant) and isinstance(n.value, str) and id(n) not in about]
            self.assertFalse([t for t in texts if re.search(r"(^|[^/\w}-])ltfa (setup|status|rescan|uninstall|pause|resume|settings|benchmark|export)\b", t)], file.name)


@unittest.skipUnless(POSIX, "setup needs Linux")
class Program(Home):
    """ltfa/program.py: the files of a version, the link and the command."""

    def test_install_undo_finish(self):
        dest, changed = program.install()
        self.assertTrue(changed)
        self.assertEqual(program.install(), (dest, False))
        self.assertEqual({p.name for p in dest.iterdir()} - set(program.ALSO), {"ltfa", "root", "src", "dependencies.json"})
        self.assertEqual({p.name for p in (dest / "src").iterdir()}, {"VERSION", "scripts"})
        said = subprocess.run([paths.command(), "--version"], capture_output=True, text=True, env={"HOME": str(self.home)})
        self.assertEqual(said.stdout, f"LTFA {VERSION}\n", said.stderr)
        self.assertFalse(list(dest.rglob("__pycache__")))
        program.undo("")
        self.assertFalse(paths.app_root().exists())

    def test_other_files_of_the_same_version_are_put_back(self):
        dest, _ = program.install()
        (dest / "ltfa/cli.py").write_text("old")
        self.assertEqual(program.install(), (dest, True))
        self.assertNotEqual((dest / "ltfa/cli.py").read_text(), "old")
        program.undo(VERSION)
        self.assertEqual((dest / "ltfa/cli.py").read_text(), "old")

    def test_after_an_upgrade_only_the_new_version_is_left(self):
        old = paths.app_dir("0.0.1")
        old.mkdir(parents=True)
        program._link("0.0.1")
        dest, _ = program.install()
        program.undo("0.0.1")
        self.assertEqual((program.current(), dest.exists(), old.exists()), ("0.0.1", False, True))
        program.install()
        program.finish()
        self.assertEqual((program.current(), old.exists()), (VERSION, False))

    def test_the_root_package_is_the_same_every_time_and_has_its_version(self):
        import tarfile
        path, sha256 = program.root_package(self.home)
        self.assertEqual(program.root_package(self.home), (path, sha256))
        with tarfile.open(path) as tar:
            self.assertIn("root/install", tar.getnames())
            self.assertEqual(tar.extractfile("root/VERSION").read().decode().strip(), VERSION)


class WhoCanRead(unittest.TestCase):
    def test_a_login_that_fails_for_now_is_not_taken_for_one_that_cannot_read(self):
        """Else a new install would go on without having looked."""
        here = Settings(influx_url="http://127.0.0.1:8086", influx_major=1)
        secrets = Secrets(influx_read=Login("r", "1"), influx_write=Login("w", "1"))
        for error, found in ((InfluxError("timeout"), True), (InfluxError("not authorized", 403), False)):
            with mock.patch.object(setup.Influx, "query", side_effect=error):
                self.assertEqual(setup._reader(here, secrets) is not None, found, error)

        def only_the_second(client, database, query):
            if client.user == "r":
                raise InfluxError("timeout")
            return [{"from": "w"}]
        with mock.patch.object(setup.Influx, "query", only_the_second):
            self.assertEqual(setup._reader(here, secrets)("x"), [{"from": "w"}])

    def test_an_empty_answer_to_show_is_not_taken_for_an_empty_database(self):
        """InfluxDB 2.8 with a token that can only write."""
        def writer(query):
            if query.startswith("SELECT"):
                raise InfluxError("InfluxDB: database not found: x")
            return []
        self.assertFalse(setup._answers(writer, 2))
        self.assertTrue(setup._answers(lambda q: [], 1))

    def test_influxdb_3_is_not_asked_for_a_table_that_may_be_missing(self):
        def server(query):
            if query.startswith("SELECT"):
                raise InfluxError("table not found")
            return []
        self.assertTrue(setup._answers(server, 3))


class Time(unittest.TestCase):
    def test_the_time_of_the_newest_value(self):
        rows = [{"time": "2027-01-01T00:00:00.5Z", "v": 3}]
        self.assertEqual(setup._last_value(lambda q: rows, 1, "a"), datetime(2027, 1, 1, tzinfo=UTC).timestamp() + 0.5)
        self.assertIsNone(setup._last_value(lambda q: [], 1, "a"))
        asked = []
        setup._last_value(lambda q: asked.append(q) or [], 3, "o'x")
        self.assertIn("'o\\'x'", asked[0])

    def test_a_time_ahead_of_this_pcs_clock_is_not_asked_for(self):
        for major in (1, 2, 3):
            asked = []
            setup._last_value(lambda q: asked.append(q) or [], major, "a")
            limit = int(re.search(r"AND time <= (\d+)\b", asked[0])[1]) / 1e9
            self.assertAlmostEqual(limit, time.time() + setup.AHEAD, delta=5)


if __name__ == "__main__":
    unittest.main()
