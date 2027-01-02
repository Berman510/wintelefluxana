"""Tests of ltfa/control.py: what the state is made of, the rules, and the service on a session bus of its own.

The service runs in a process of its own, which this file is too (--service): with stand-ins for setup's functions, and for the modules of
benchmarks and exports. Those need Linux, dbus-daemon and PyGObject.
"""
import contextlib
import inspect
import io
import json
import os
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import types
import unittest
from pathlib import Path
from unittest import mock

if __name__ == "__main__":
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from ltfa import collector, control, paths, program, rootpart, setup, sidemenu, updates
from ltfa import settings as store
from ltfa.control import Control, Refused
from ltfa.http import ClientError
from ltfa.settings import EXISTING, LOCAL, Settings
from tests import fake_system

try:
    from gi.repository import Gio, GLib
except ImportError:
    Gio = GLib = None

WHY = "needs Linux, dbus-daemon and PyGObject (python3-gi)"
HAS_BUS = os.name == "posix" and Gio is not None and shutil.which("dbus-daemon") is not None
GRAFANA = "http://192.0.2.7:3000"
LINK = f"{GRAFANA}/d/wtf-canvas-deck"
SETUP_STATUS = setup.status                 # the real one, which the stand-ins replace


def got(state: str = "working", **more: object) -> dict:
    """What setup.status() returns."""
    influx = {"url": "http://192.0.2.7:8086", "database": "pcmetrics", "newest_value_seconds": 7, "error": ""} | more.pop("influx", {})
    return {"state": state, "problems": [], "version": "2.2.0", "mode": EXISTING, "pc": "deck", "collector": "active",
            "system_services": {"version": "2.2.0", "states": {}}, "influxdb": influx,
            "grafana": {"url": GRAFANA, "shared": False, "error": ""}, "link": LINK, "missing": []} | more


class Benchmarks(types.ModuleType):
    """A stand-in for benchmark.py that keeps its session in a file."""
    class Error(Exception):
        pass

    def __init__(self, folder: Path):
        super().__init__("benchmark")
        self.file = folder / "benchmark.json"

    def state(self):
        """Only the process that runs one can have it run: for every other it was cut short."""
        s = json.loads(self.file.read_text()) if self.file.exists() else {"running": None, "last": None}
        return s if not s["running"] else s | {"running": s["running"] | {"interrupted": s["running"].get("pid") != os.getpid()}}

    def save(self, running=None, last=None):
        store.write_file(self.file, json.dumps({"running": running, "last": last}))

    def run(self, request, stop, report):
        time.sleep(0.1)
        self.save({"id": "1", "name": request["name"], "started": time.time() + request["delay"], "pid": os.getpid()})
        report("waiting" if request["delay"] else "measuring")
        if request["name"] == "broken":
            self.save()
            raise self.Error("No frames were recorded at http://192.0.2.7:8086.")
        ended = stop.wait(request["seconds"] or None)
        return self.end(request["name"], "aborted" if ended and stop.cancelled else "completed")

    def end(self, name, how):
        self.save(None, {"id": "1", "name": name, "programs": [{"name": "Game", "frames": 900, "seconds": 9, "fps": 100, "used": True},
                                                               {"name": "Launcher", "frames": 90, "seconds": 3, "fps": 30, "used": False}]})
        return f"{how}: {name} - 100 fps average"

    def stop(self, cancel):
        return False

    def finish(self, cancel):
        return self.end(self.state()["running"]["name"], "aborted" if cancel else "interrupted")

    def choose(self, benchmark, program_):
        return f"completed: {benchmark} - 30 fps average ({program_})"


class Saved:
    """A stand-in for export.Export."""
    def __init__(self, path: Path):
        self.path = path

    def text(self):
        return f"The export is saved: {self.path}\nCut short by a limit: wtf_sensor."


class Exports(types.ModuleType):
    class Error(Exception):
        pass

    def __init__(self, folder: Path):
        super().__init__("export")
        self.place = folder / "exports"

    def run(self, start, end, full, report, stop=None):
        report("checking it for names")
        time.sleep(0.2)
        return Saved(self.place / f"{round(end - start)}-{'full' if full else 'shareable'}.zip")

    def folder(self):
        return self.place

    def parse_time(self, text):
        if not text.endswith(" ago"):
            raise ValueError(f"'{text}' is not a time.")
        return time.time() - 60 * int(text.split()[0])


class Home(unittest.TestCase):
    """A made-up PC with an install, and setup's functions as stand-ins."""

    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.home = Path(temporary.name).resolve()
        self.use(mock.patch.dict(os.environ, {"HOME": str(self.home), "XDG_DATA_HOME": "", "XDG_CONFIG_HOME": "", "XDG_STATE_HOME": "",
                                              "LTFA_TEST_ROOT": ""}))
        store.save_settings(Settings(version="2.2.0", mode=EXISTING, grafana_url=GRAFANA, link=LINK))
        store.save_pc(store.Pc("made-up", "deck"))
        self.status, self.calls, self.paused = got(), [], False
        self.gate = threading.Event()                   # setup's functions end when it is set
        self.gate.set()

        def action(name):
            def run(*arguments):
                self.calls.append(name)
                self.assertTrue(self.gate.wait(10))
            return run
        self.use(mock.patch.multiple(setup, status=self.look, pause=action("pause"), resume=action("resume"), rescan=self.rescan))
        self.use(mock.patch.multiple(collector, systemctl=lambda *a, **k: "", state=lambda: self.now().get("collector", ""), missing=lambda services: [],
                                     paused=lambda: self.paused or self.now()["state"] == "paused"))
        self.use(mock.patch.object(rootpart, "installed_version", lambda: "2.2.0"))
        self.use(mock.patch.object(Control, "_read_sensors", lambda c: (self.rows, self.errors)))
        self.use(mock.patch.object(control, "WAIT", 20))        # answers are whole, however busy this PC is. Looks is about those that are not
        self.rows, self.errors = [reading("cpu_package_temperature", 60)] * 120, 0
        self.ended, self.changes = [], 0
        self.control = self.make()
        self.addCleanup(self.all_end)

    def all_end(self):
        """What a test has started, before the stand-ins go: it must not meet the real functions."""
        self.gate.set()
        for thread in threading.enumerate():
            if thread.name in ("look", *control.DOING):
                thread.join(30)

    def use(self, patch):
        self.addCleanup(patch.stop)
        return patch.start()

    def make(self, *modules):
        """A Control with these modules: 'benchmark' and 'export'."""
        there = {"benchmark": Benchmarks(self.home), "export": Exports(self.home)}
        with mock.patch.object(control, "part", lambda name: there[name] if name in modules else None):
            return Control(self.changed, lambda *what: self.ended.append(what))

    def changed(self):
        self.changes += 1

    def look(self):
        self.calls.append("status")
        if isinstance(self.status, Exception):
            raise self.status
        return self.status

    def now(self):
        """What the service manager knows: the same state as setup.status() tells."""
        return got() if isinstance(self.status, Exception) else self.status

    def rescan(self, report):
        self.calls.append("rescan")
        report(setup.Step("dashboards", "Make the dashboards", "running"))
        self.assertTrue(self.gate.wait(10))
        return setup.Result(Settings(), "deck", "", notes=("The system services are not installed.",))

    def until(self, what, seconds=5):
        end = time.monotonic() + seconds
        while not what():
            self.assertLess(time.monotonic(), end, "it did not happen")
            time.sleep(0.005)

    def refused(self, says, action, *arguments):
        with self.assertRaises(Refused) as raised:
            action(*arguments)
        self.assertIn(says, str(raised.exception))


def reading(name: str, value: float, **tags: str) -> dict:
    return {"component": "cpu", "sensor": "cpu", "reading": name, "unit": "x", "value": value, "tags": tags, "name": "", "label": ""}


class Lines(unittest.TestCase):
    """The three lines and the worst of them, for each state of an install."""

    def check(self, collector_, sensors, influxdb, status, readings=120, errors=0, running_for=3600.0, fails=False):
        found = control.lines(status, readings, errors, running_for, fails)
        for name, want in (("collector", collector_), ("sensors", sensors), ("influxdb", influxdb)):
            self.assertEqual((found[name]["state"], found[name]["detail"]), want, name)
            self.assertIn(found[name]["state"], control.RANK)

    def test_working(self):
        self.check(("healthy", "running"), ("healthy", "120 readings"), ("healthy", "writing"), got())

    def test_paused(self):
        line = "until you resume it, also after a restart"
        self.check(("paused", line), ("paused", "not read while paused"), ("paused", "not written while paused"), got("paused", collector="inactive"))
        self.check(("paused", line), ("paused", "not read while paused"), ("paused", "stopped with the collector"),
                   got("paused", mode=LOCAL, collector="inactive"))

    def test_a_collector_that_runs_although_it_is_paused(self):
        """Started by hand, or a pause that could not stop it: a recording that goes on is never denied."""
        line = f"running although paused: resume it, or run {paths.command_name()} pause"
        self.check(("degraded", line), ("healthy", "120 readings"), ("healthy", "writing"), got("paused"))
        self.check(("degraded", line.replace("running", "starting")), ("unknown", "no current collector status"),
                   ("unknown", "nothing is written while the collector is not running"), got("paused", collector="activating"), readings=0)
        nobody_asked = {"newest_value_seconds": None, "error": ""}
        self.check(("degraded", line), ("healthy", "120 readings"), ("unknown", "not looked at while paused"), got("paused", mode=LOCAL, influx=nobody_asked))
        for stopped in ("inactive", "failed", "deactivating"):
            self.assertEqual(control.lines(got("paused", collector=stopped))["collector"]["state"], "paused")

    def test_what_is_on_its_way_is_no_problem(self):
        """A pause turns the service off and then stops it, and resume turns it on and then starts it: between the two nobody has to do anything."""
        for action, status, want in (("pause", got("paused"), "stopping"), ("pause", got("paused", collector="activating"), "stopping"),
                                     ("resume", got("problem", collector="inactive"), "service starting"), ("resume", got("problem", collector="failed"), "service starting")):
            self.assertEqual(control.lines(status, 120, 0, 3600, going=action)["collector"], {"state": "unknown", "detail": want})
        for action in ("pause", "resume"):
            self.assertEqual(control.lines(got(), 120, 0, 3600, going=action), control.lines(got(), 120, 0, 3600))
            stopped = got("paused", collector="inactive")
            self.assertEqual(control.lines(stopped, going=action), control.lines(stopped))

    def test_what_is_not_known_before_influxdb_has_answered(self):
        for status, known in ((got(), {"sensors"}), (got("paused", collector="inactive"), {"collector", "sensors", "influxdb"}),
                              (got(collector="failed"), {"collector", "sensors"}), (got(collector="activating"), {"collector", "sensors"}),
                              (got("paused"), {"collector", "sensors"})):
            self.assertEqual(set(control.lines(status | {"influxdb": None}, 120, 0, 3600)), known)

    def test_stopped_starting_and_unknown(self):
        nothing, influx = ("unknown", "no current collector status"), ("unknown", "nothing is written while the collector is not running")
        for state, line in (("failed", ("unavailable", "service failed")), ("inactive", ("unavailable", "service inactive")),
                            ("activating", ("unknown", "service starting")), ("", ("unknown", "the service manager does not answer"))):
            self.check(line, nothing, influx, got("problem", collector=state), readings=0)

    def test_a_collector_that_ends_after_each_start_is_not_starting(self):
        found = control.lines(got("problem", collector="activating"), fails=True)
        self.assertEqual(found["collector"]["state"], "unavailable")

    def test_no_new_values(self):
        for age, text in ((95, "95 s old"), (None, "not in the database")):
            self.check(("stale", f"running, but its last value is {text}"), ("healthy", "120 readings"),
                       ("unknown", "answers, but no new values arrive"), got("problem", influx={"newest_value_seconds": age}))

    def test_just_resumed_is_no_problem_yet(self):
        self.check(("unknown", "running; no values yet"), ("healthy", "120 readings"), ("unknown", "answers; no values yet"),
                   got("problem", influx={"newest_value_seconds": 4000}), running_for=5)

    def test_influxdb_does_not_answer(self):
        error = "Cannot reach InfluxDB at http://192.0.2.7:8086 (Connection refused). Check the address and that it is running."
        status = got("problem", influx={"newest_value_seconds": None, "error": error}, problems=[error])
        self.check(("healthy", "running"), ("healthy", "120 readings"),
                   ("degraded", "cannot reach InfluxDB (Connection refused); data is kept in the buffer"), status)

    def test_nobody_here_can_read(self):
        status = got(influx={"newest_value_seconds": None, "error": "no sign-in here can read the database, so ..."})
        self.check(("healthy", "running"), ("healthy", "120 readings"), ("unknown", "answers, but no sign-in here can read whether values arrive"), status)

    def test_sensors(self):
        self.assertEqual(control.lines(got(), 0, 3, 99)["sensors"]["state"], "degraded")
        self.assertIn("with 1 error (", control.lines(got(), 9, 1, 99)["sensors"]["detail"])
        self.assertIn("with 2 errors (", control.lines(got(), 9, 2, 99)["sensors"]["detail"])


class State(Home):
    def test_status(self):
        s = self.control.status()
        self.assertEqual((s["installed"], s["version"], s["pc"], s["overall"], s["error"]), (True, program.version(), "deck", "healthy", ""))
        self.assertEqual((s["dashboard"], s["case_display"], s["benchmarks"], s["exports"], s["actions"], s["result"]), (True, False, None, False, {}, None))
        self.assertEqual((s["paused"], s["checking"]), (False, []))
        self.assertEqual(s["side_menu"], {"state": "off", "text": "off", "at": 0})
        json.dumps(s)

    def test_the_side_menu(self):
        """Where somebody can read it: Steam's interface does not say that an entry is missing."""
        found = {"state": "unsupported", "text": "not supported by this Steam version", "at": 7}
        with mock.patch.object(sidemenu, "state", lambda: found):
            self.assertEqual(self.control.status()["side_menu"], found)

    def test_the_worst_line_counts(self):
        self.status = got("problem", collector="failed")
        self.assertEqual(self.control.status()["overall"], "unavailable")
        self.status, other = got("problem", influx={"newest_value_seconds": 400}), self.make()
        self.assertEqual(other.status()["overall"], "stale")

    def test_no_address_and_no_secret_is_told(self):
        error = "Cannot reach Grafana at http://192.0.2.7:3000 (timed out). Check the address and that it is running."
        self.status = got("problem", grafana={"url": GRAFANA, "shared": False, "error": error}, problems=[error])
        store.save_secrets(store.Secrets(store.Login("collector", "a made-up word"), store.Login(token="another made-up word")))
        for text in (json.dumps(self.control.status()), json.dumps(self.control.live())):
            for hidden in ("192.0.2.7", "http", "made-up word"):
                self.assertNotIn(hidden, text)
        self.assertEqual(self.control.status()["problems"], ["Cannot reach Grafana (timed out). Check the address and that it is running."])

    def test_the_name_and_the_address_of_a_server_are_not_told_either(self):
        """The certificate's own error names the server again, without http in front of it."""
        for host, url, said in (("192.0.2.7", "https://192.0.2.7:8086", "IP address mismatch, certificate is not valid for '192.0.2.7'."),
                                ("nas.example.net", "https://NAS.example.net", "Hostname mismatch, certificate is not valid for 'NAS.example.net'."),
                                ("2001:db8::7", "https://[2001:db8::7]:8086", "IP address mismatch, certificate is not valid for '2001:db8::7'."),
                                ("influxdb", "https://influxdb:8086", "Hostname mismatch, certificate is not valid for 'influxdb'.")):
            store.save_settings(Settings(version="2.2.0", influx_url=url, grafana_url=url, link=LINK))
            error = f"The certificate of InfluxDB at {url} is not accepted: {said}. Fix the certificate, or give the name it is for."
            other = f"The certificate of Grafana at {url} is not accepted: {said}. Fix the certificate, or give the name it is for."
            self.status = got("problem", influx={"newest_value_seconds": None, "error": error}, problems=[error, other],
                              grafana={"url": url, "shared": False, "error": other})
            one = self.make()
            s = one.status()
            self.assertEqual(s["lines"]["influxdb"]["detail"], "the certificate of InfluxDB is not accepted: "
                             f"{said.split(' for ')[0]} for 'the server'; data is kept in the buffer")
            with mock.patch.object(setup, "resume", mock.Mock(side_effect=ClientError(error))):
                one.resume()
                self.until(lambda: self.ended)
            self.status = ClientError(error)
            for text in (json.dumps(s), str(self.ended.pop()), json.dumps(one.status())):
                self.assertNotIn(f"'{host}" if host == "influxdb" else host, text.lower())
                self.assertIn("he certificate of InfluxDB is not accepted", text)

    def test_what_is_no_address_stays(self):
        store.save_settings(Settings(version="2.2.0", influx_url="http://deck:8086", grafana_url="http://deck:3000", link=LINK))
        for text in ("Saved as ltfa-deck-2.zip in /home/deck/.local/share.", "Telegraf 1.40.4 of steamdeck", "InfluxDB and Grafana"):
            self.assertEqual(self.control._plain(text), text)
        self.assertEqual(self.control._plain("deck:8086 and 192.0.2.9:8086 refused"), "the server and the server refused")
        self.assertEqual(self.control._plain("http://192.0.2.9/x: refused\ntcp://nas.example:1 too (http://nas.example)"), ": refused\ntoo ()")
        paths.settings_file().write_text("{", encoding="utf-8")
        self.assertEqual(self.control._plain("It is at http://deck:8086/x."), "It is.")

    def test_not_installed(self):
        paths.settings_file().unlink()
        self.status = {"state": "not installed", "problems": ["LTFA is not installed. Run ltfa setup."]}
        s = self.control.status()
        self.assertEqual((s["installed"], s["overall"], s["error"]), (False, "unavailable", control.not_installed()))
        self.assertIn(f"Run {paths.command_name()} setup.", s["error"])
        for action in (self.control.pause, self.control.resume, self.control.rescan):
            self.refused("not installed", action)
        self.assertEqual(self.control.links(), {"dashboard": "", "case_display": "", "exports": ""})

    def test_a_state_that_cannot_be_read_is_not_the_last_known_one(self):
        self.assertEqual(self.control.status()["overall"], "healthy")
        for error in (store.SettingsError("settings.json is damaged."), ClientError("It is at http://192.0.2.7:1/x."), OSError("no"),
                      subprocess.TimeoutExpired("systemctl", 1), KeyError("http://192.0.2.7")):
            self.status = error
            with contextlib.redirect_stderr(io.StringIO()):
                s = self.make().status()
            self.assertEqual((s["overall"], s["lines"]), ("unknown", {}))
            self.assertTrue(s["error"].startswith("Status could not be read: "))
            self.assertNotIn("192.0.2.7", s["error"])

    def test_callers_share_one_look(self):
        self.gate.clear()
        found = []

        def slow():
            self.calls.append("status")
            self.assertTrue(self.gate.wait(10))
            return got()
        with mock.patch.object(setup, "status", slow):
            threads = [threading.Thread(target=lambda: found.append(self.control.status())) for _ in range(6)]
            for t in threads:
                t.start()
            self.until(lambda: self.calls)
            self.gate.set()
            for t in threads:
                t.join()
        self.assertEqual((len(found), self.calls), (6, ["status"]))

    def test_nothing_is_looked_at_while_nobody_asks(self):
        time.sleep(0.1)
        self.assertEqual(self.calls, [])

    def test_a_setup_that_was_cut_off(self):
        setup._note_file().write_text("{}", encoding="utf-8")
        self.assertEqual(self.control.status()["problems"], [f"The last setup was cut off. Run {paths.command_name()} setup to finish it."])

    @unittest.skipUnless(os.name == "posix", "the lock needs Linux")
    def test_a_setup_that_runs_is_none_that_was_cut_off(self):
        setup._note_file().write_text("{}", encoding="utf-8")
        with setup._locked():
            self.assertEqual(self.control.status()["problems"], [])

    def test_live(self):
        self.rows = [reading("cpu_package_temperature", 61.26), reading("cpu_package_power", 88.0), reading("gpu_temperature", 55),
                     reading("gpu_power", 250), reading("gpu_power", 9), reading("framerate_presented_avg", 142.04, process="A Game"),
                     reading("framerate_presented_1_low", 99, process="A Game"), reading("framerate_presented_avg", 30, process="Other")]
        self.assertEqual(self.control.live(), {"game": "A Game", "fps": 142.0, "fps_1_low": 99, "cpu_temperature": 61.3, "cpu_power": 88.0,
                                               "gpu_temperature": 55, "gpu_power": 250})
        self.rows = []
        self.assertEqual(self.control.live(), {"game": ""})

    def case_display(self, uid):
        file = paths.data_dir() / "dashboards/case-display.json"
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(json.dumps({"uid": uid}), encoding="utf-8")

    def test_links(self):
        self.case_display("wintelefluxana-case2-deck")
        found = self.make("export").links()
        self.assertEqual(found, {"dashboard": LINK, "case_display": f"{GRAFANA}/d/wintelefluxana-case2-deck?kiosk&autofitpanels",
                                 "exports": str(self.home / "exports")})
        self.assertTrue((self.home / "exports").is_dir(), "also before the first export")
        self.assertTrue(self.control.status()["case_display"])

    def test_links_that_are_not_opened(self):
        for link in ("file:///etc/passwd", "javascript:alert(1)", "http://me:word@192.0.2.7/d/x", "https://", "http://a b/d/x", "http://a\n/d/x",
                     "-http://a/d/x", ""):
            store.save_settings(Settings(link=link))
            self.assertEqual(self.control.links()["dashboard"], "", link)
            self.status = got(link=link)
            self.assertFalse(self.make().status()["dashboard"], link)
        store.save_settings(Settings(link=LINK))
        for uid in ("../../x", "a b", 7, None, "x" * 41, "é"):
            self.case_display(uid)
            self.assertEqual(self.control.links()["case_display"], "", uid)

    def test_updates(self):
        s = self.control.status()
        self.assertEqual((s["update"], s["update_due"]), ("", True))
        with mock.patch.object(updates, "check", lambda installed: updates.Answer("failed", installed, problem="No.")):
            self.assertEqual(self.control.check_for_updates().state, "failed")
        self.assertFalse(self.control.status()["update_due"], "not again and again when there is no answer")
        self.control._asked -= control.ASK_AGAIN
        self.assertTrue(self.control.status()["update_due"])
        updates._save("999.0.0")
        s = self.control.status()
        self.assertEqual((s["update"], s["update_due"]), ("999.0.0", False))

    @unittest.skipUnless(os.name == "posix", "the made-up PC needs Linux")
    def test_the_sensors_of_a_made_up_pc(self):
        mock.patch.stopall()
        root = fake_system.make(self.home / "system")
        fake_system.services(root)
        fake_system.write(root / "run/ltfa-frames/games.json", json.dumps({"games": [
            {"process": "A Game", "fps": {"framerate_presented_avg": 141.96, "framerate_presented_1_low": 99}, "ms": {}}]}))
        with mock.patch.dict(os.environ, {"LTFA_TEST_ROOT": str(root)}):
            live = Control().live()
        self.addCleanup(control.collect.use_root, "")
        self.assertEqual(live, {"game": "A Game", "fps": 142.0, "fps_1_low": 99.0, "cpu_temperature": 51.0, "cpu_power": 45.1,
                                "gpu_temperature": 40.0, "gpu_hot_spot": 45.0, "gpu_power": 30.0, "gpu_usage": 12.0})


class Looks(Home):
    """
    The rule: Status() never waits for a server longer than WAIT. It says what is known now, names the rest in 'checking', and then
    Changed follows. And what was seen before an action ended is never in an answer after it.
    """

    def setUp(self):
        super().setUp()
        self.use(mock.patch.object(control, "WAIT", 0.3))
        self.server = threading.Event()                 # InfluxDB answers when it is set
        self.server.set()
        self.looks = 0

        def status():
            """As the real one: first what this PC says, then the servers, which can take long."""
            found, self.looks = self.look(), self.looks + 1
            self.assertTrue(self.server.wait(20))
            return found
        self.use(mock.patch.object(setup, "status", status))
        self.addCleanup(self.server.set)

        def switch(name, status):
            def run():
                self.calls.append(name)
                self.assertTrue(self.gate.wait(10))
                self.status = status
            return run
        self.use(mock.patch.multiple(setup, pause=switch("pause", got("paused", collector="inactive")), resume=switch("resume", got())))

    def ask(self, **want):
        """An answer of Status(), which has to come at once."""
        began = time.monotonic()
        s = self.control.status()
        self.assertLess(time.monotonic() - began, 3)
        self.assertLessEqual(set(s["checking"]), {"paused", "collector", "sensors", "influxdb", "missing", "problems", "dashboard"})
        for name, value in want.items():
            self.assertEqual(s[name], value, name)
        return s

    def whole(self, **want):
        """Ask until nothing is being looked at any more, as somebody does who hears Changed."""
        self.until(lambda: self.control.status()["checking"] == [], 20)
        return self.ask(checking=[], **want)

    def states(self, s):
        return tuple(s["lines"][name]["state"] for name in ("collector", "sensors", "influxdb"))

    def test_a_look_from_before_a_pause_is_not_shown_after_it(self):
        self.gate.clear()
        self.server.clear()
        self.control.pause()
        first = []
        asks = threading.Thread(target=lambda: first.append(self.control.status()))
        asks.start()
        self.until(lambda: self.looks)                  # it has read the old state, and waits for InfluxDB
        self.gate.set()
        self.until(lambda: self.ended)
        self.ask_while_dead()
        self.server.set()
        asks.join()
        for _ in range(20):
            self.ask(overall="paused", paused=True)
            time.sleep(0.01)
        self.whole(overall="paused")

    def test_an_action_that_ends_while_somebody_waits_for_the_answer(self):
        """A rescan changes neither the pause nor the collector's state, so the look itself cannot notice."""
        why = [{"what": "CPU power", "why": "the system services are not installed"}]
        self.status = got(missing=why)
        self.gate.clear()
        self.server.clear()

        def rescan(report):
            self.assertTrue(self.gate.wait(10))
            self.status = got()
            return setup.Result(Settings(), "deck", "")
        self.use(mock.patch.object(setup, "rescan", rescan))
        self.control.rescan()
        answers = []
        with mock.patch.object(control, "WAIT", 20):
            asks = threading.Thread(target=lambda: answers.append(self.control.status()))
            asks.start()
            self.until(lambda: self.looks)
            self.gate.set()
            self.until(lambda: self.ended)
            self.server.set()
            asks.join(20)
        self.assertEqual([(s["missing"], s["checking"], s["actions"]) for s in answers], [([], [], {})])

    def ask_while_dead(self):
        s = self.ask(overall="paused", paused=True, actions={}, checking=["problems"])
        self.assertEqual(self.states(s), ("paused", "paused", "paused"))

    def test_what_is_known_is_said_at_once(self):
        self.server.clear()
        s = self.ask(installed=True, pc="deck", paused=False, dashboard=True, overall="unknown", checking=["collector", "influxdb", "problems"])
        self.assertEqual(s["lines"], {"collector": {"state": "unknown", "detail": "checking..."}, "sensors": {"state": "healthy", "detail": "120 readings"},
                                      "influxdb": {"state": "unknown", "detail": "checking..."}})
        self.gate.clear()
        self.control.pause()
        self.ask(actions={"pause": ""})
        self.gate.set()
        self.until(lambda: self.ended)
        self.ask_while_dead()
        self.control.resume()
        self.until(lambda: len(self.ended) == 2)
        s = self.ask(overall="unknown", paused=False, actions={})
        self.assertEqual(self.states(s), ("unknown", "healthy", "unknown"), "neither paused nor healthy: nobody knows yet")

    def test_a_benchmark_can_be_stopped_while_influxdb_does_not_answer(self):
        self.control = self.make("benchmark", "export")
        self.server.clear()
        self.control.start_benchmark("Run", "", 0, 0, "")
        self.until(lambda: self.ask()["benchmarks"]["running"])
        self.control.stop_benchmark(False)
        self.until(lambda: self.ended)
        s = self.ask(actions={})
        self.assertEqual((s["benchmarks"]["running"], s["result"]["good"]), (None, True))

    def test_the_last_answer_is_kept_and_marked_while_nothing_has_ended(self):
        s = self.whole(overall="healthy")
        with mock.patch.object(control, "FRESH", 0):
            self.server.clear()
            self.assertEqual(self.ask(overall="healthy", checking=["collector", "influxdb", "problems"])["lines"], s["lines"])
            self.status = got("problem", collector="failed")
            self.server.set()
            self.until(lambda: self.ask()["overall"] == "unavailable")

    def test_what_this_pc_says_takes_the_place_of_the_last_answer(self):
        """The collector ended, or the command paused it: that is known without InfluxDB."""
        for status, want in ((got("problem", collector="failed"), ("unavailable", "unknown", "unknown")),
                             (got("paused", collector="inactive"), ("paused", "paused", "paused"))):
            self.control, self.status = self.make(), got()
            self.whole(overall="healthy")
            self.server.clear()
            self.status = status
            with mock.patch.object(control, "FRESH", 0):
                self.until(lambda want=want: self.states(self.ask()) == want)
            self.server.set()

    def test_a_pause_by_the_command_during_a_look_is_seen_by_it(self):
        self.server.clear()
        self.ask(overall="unknown")
        self.status = got("paused", collector="inactive")
        changes = self.changes
        self.server.set()
        self.until(lambda: self.changes > changes)
        self.whole(overall="paused")

    def test_what_changes_while_a_server_does_not_answer(self):
        """The command pauses or resumes, or somebody stops the collector: what the look read when it began counts for FRESH seconds only."""
        self.use(mock.patch.object(control, "FRESH", 0.4))
        for status, want in ((got("paused", collector="inactive"), dict(overall="paused", paused=True)), (got(), dict(paused=False)),
                             (got("problem", collector="inactive"), dict(overall="unavailable", paused=False))):
            self.server.clear()
            self.ask()
            self.status = status
            time.sleep(0.5)
            changes = self.changes
            self.until(lambda want=want: self.ask()["checking"] and self.states_are(**want))
            for _ in range(3):
                time.sleep(0.3)
                self.ask(**want)
            self.assertLessEqual(self.changes, changes + 3)
        self.server.set()
        self.whole(**want)

    def states_are(self, **want):
        s = self.control.status()
        return all(s[name] == value for name, value in want.items())

    def test_a_tray_that_has_its_answer_hears_of_such_a_change(self):
        """It asked once, the facts took longer than WAIT to read, and it does not ask again by itself."""
        self.use(mock.patch.object(control, "FRESH", 0.3))
        self.server.clear()
        self.ask(paused=False)
        self.status = got("paused", collector="inactive")
        time.sleep(0.4)
        real = control._facts
        with mock.patch.object(control, "_facts", lambda: time.sleep(0.6) or real()):
            changes = self.changes
            self.ask(paused=False)
            self.until(lambda: self.changes > changes)
        self.until(lambda: self.states_are(paused=True, overall="paused"))

    def test_a_slow_server_still_gets_to_answer(self):
        """What this PC says is read again and again meanwhile. Nothing is another, so the look that waits goes on."""
        self.use(mock.patch.object(control, "FRESH", 0.1))
        self.server.clear()
        self.ask()
        for _ in range(8):
            time.sleep(0.15)
            self.ask(overall="unknown")
        self.assertEqual(self.looks, 1)
        self.server.set()
        self.until(lambda: self.states_are(overall="healthy"))

    def test_a_pause_that_is_under_way_is_no_problem(self):
        """The service is off already and ends: 'running although paused' would tell people to do what was just done."""
        self.whole(overall="healthy")
        self.server.clear()
        self.gate.clear()
        with mock.patch.object(control, "FRESH", 0):
            self.control.pause()
            self.status = got("paused")                     # the unit is off, and Telegraf still writes its last values
            self.until(lambda: self.states_are(paused=True))
            s = self.ask(actions={"pause": ""}, overall="unknown")
            self.assertEqual(s["lines"]["collector"], {"state": "unknown", "detail": "stopping"})
            self.server.set()
            self.until(lambda: self.ask()["lines"]["influxdb"]["state"] == "healthy")
            self.ask(overall="unknown")
        self.server.clear()
        self.gate.set()
        self.until(lambda: self.ended)
        self.ask_while_dead()
        self.assertEqual(self.ended[0][:2], ("pause", True))

    def test_a_pause_that_stopped_nothing_is_one(self):
        self.use(mock.patch.object(setup, "pause", mock.Mock(side_effect=collector.CollectorError("It did not stop."))))
        self.status = got("paused")
        self.control.pause()
        self.until(lambda: self.ended)
        self.assertIn("running although paused", self.whole(overall="degraded")["lines"]["collector"]["detail"])

    def test_one_look_for_many_who_ask(self):
        self.server.clear()
        for _ in range(5):
            self.ask(overall="unknown")
        self.assertEqual(self.looks, 1)
        self.server.set()
        self.until(lambda: self.changes)
        self.whole(overall="healthy")
        time.sleep(0.05)
        self.assertEqual((self.looks, self.changes), (1, 1), "told once")

    def test_an_answer_that_was_whole_needs_no_signal(self):
        with mock.patch.object(control, "WAIT", 20):
            self.ask(overall="healthy", checking=[])
        time.sleep(0.05)
        self.assertEqual(self.changes, 0)

    def test_a_service_manager_that_does_not_answer(self):
        """Not even this PC's own state is known: nothing is made up, and a running action and its end are told all the same."""
        answers = threading.Event()
        self.addCleanup(answers.set)
        with mock.patch.object(collector, "paused", lambda: answers.wait(20) and False):
            s = self.ask(overall="unknown", paused=None, missing=[], problems=[], checking=list(control.CHECKED))
            self.assertEqual(self.states(s), ("unknown",) * 3)
            self.control.pause()
            self.until(lambda: self.ended)
            self.ask(overall="unknown", paused=None, actions={})
            answers.set()

    def server_that(self, answer):
        """A real InfluxDB's place on the network: answer(connection) for each one that comes."""
        listener = socket.create_server(("127.0.0.1", 0))
        open_ = [listener]

        def serve():
            with contextlib.suppress(OSError):
                while True:
                    connection = listener.accept()[0]
                    open_.append(connection)
                    threading.Thread(target=answer, args=(connection,), daemon=True).start()
        threading.Thread(target=serve, daemon=True).start()

        def close():
            for one in open_:
                with contextlib.suppress(OSError):
                    one.shutdown(socket.SHUT_RDWR)
                one.close()
        self.addCleanup(close)
        store.save_settings(Settings(version="2.2.0", mode=EXISTING, influx_url=f"http://127.0.0.1:{listener.getsockname()[1]}", link=LINK))
        self.use(mock.patch.object(rootpart, "service_states", lambda: {}))
        self.use(mock.patch.object(setup, "status", SETUP_STATUS))
        return close

    def test_a_dead_influxdb_and_the_real_clients(self):
        """It takes connections and says nothing: each look takes 10 seconds."""
        close = self.server_that(lambda connection: None)
        began = time.monotonic()
        self.ask(overall="unknown", checking=["collector", "influxdb", "problems"])
        self.control.pause()
        self.until(lambda: self.ended)
        self.ask_while_dead()
        self.control.resume()
        self.until(lambda: len(self.ended) == 2)
        self.ask(overall="unknown", paused=False)
        self.assertLess(time.monotonic() - began, 9, "nobody waited for it")
        close()
        self.assertIn("InfluxDB", self.whole(overall="degraded")["lines"]["influxdb"]["detail"])

    def test_a_slow_influxdb_and_the_real_clients(self):
        for delay in (0.02, 0.1, 0.5):
            def answer(connection, delay=delay):
                with contextlib.suppress(OSError):
                    connection.recv(4096)
                    time.sleep(delay)
                    connection.sendall(b"HTTP/1.1 204 No Content\r\nX-Influxdb-Version: 1.13.2\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                    connection.close()
            close = self.server_that(answer)
            self.status, self.control = got(), self.make()
            for action, paused in (("pause", True), ("resume", False), ("pause", True)):
                self.control.status()                   # one that begins before the action, or goes on from the last round
                getattr(self.control, action)()
                while not self.ended:
                    self.ask()
                self.ended.clear()
                until = time.monotonic() + 3 * delay
                while time.monotonic() < until:
                    s = self.ask(paused=paused)
                    self.assertEqual(s["overall"] == "paused", paused, delay)
                self.whole(paused=paused)
            close()


class Actions(Home):
    def test_pause_resume_and_rescan(self):
        for action in ("pause", "resume", "rescan"):
            getattr(self.control, action)()
            self.until(lambda: self.ended)
            name, good, text = self.ended.pop()
            self.assertEqual((name, good), (action, True), text)
        self.assertEqual(text, "The hardware was read again, and the dashboards are new. The system services are not installed.")
        result = self.control.status()["result"]
        self.assertLess(abs(time.time() - result.pop("at")), 60)
        self.assertEqual(result, {"action": "rescan", "good": True, "text": text})
        self.assertEqual(self.calls, ["pause", "resume", "rescan", "status"])

    def test_it_returns_at_once_and_says_what_it_does(self):
        self.gate.clear()
        self.control.rescan()
        self.until(lambda: self.control.status()["actions"] == {"rescan": "Make the dashboards"})
        self.assertTrue(self.control.busy())
        self.refused("LTFA is still rescanning the hardware. Wait until it has finished.", self.control.pause)
        self.refused("still rescanning", self.control.rescan)
        self.gate.set()
        self.until(lambda: self.ended)
        self.assertFalse(self.control.busy())
        self.assertEqual(self.calls.count("pause"), 0)

    def test_the_state_after_an_action_is_a_new_one(self):
        self.assertEqual(self.control.status()["overall"], "healthy")
        self.status = got("paused", collector="inactive")
        self.assertEqual(self.control.status()["overall"], "healthy", "seen just now")
        self.control.pause()
        self.until(lambda: self.ended)
        self.assertEqual(self.control.status()["overall"], "paused")
        self.assertGreaterEqual(self.changes, 2)

    def test_what_fails_is_told_without_addresses(self):
        for error, text in ((setup.SetupError("Another setup of LTFA is running."), "Another setup of LTFA is running."),
                            (collector.CollectorError("It did not start."), "It did not start."),
                            (ClientError("Cannot reach Grafana at http://192.0.2.7:3000 (x)."), "Cannot reach Grafana (x).")):
            with mock.patch.object(setup, "resume", mock.Mock(side_effect=error)):
                self.control.resume()
                self.until(lambda: self.ended)
            self.assertEqual(self.ended.pop(), ("resume", False, text))

    def test_what_an_action_does_now_is_told_without_addresses(self):
        self.gate.clear()

        def rescan(report):
            report(setup.Step("publish", "Send the dashboards to http://192.0.2.7:3000", "running"))
            return self.rescan(lambda step: None)
        with mock.patch.object(setup, "rescan", rescan):
            self.control.rescan()
            self.until(lambda: self.control.status()["actions"] == {"rescan": "Send the dashboards to"})
            self.gate.set()
            self.until(lambda: self.ended)

    def test_an_error_nobody_expected_ends_the_action_and_not_the_service(self):
        with mock.patch.object(setup, "resume", mock.Mock(side_effect=KeyError("a made-up word"))), contextlib.redirect_stderr(io.StringIO()) as journal:
            self.control.resume()
            self.until(lambda: self.ended)
        self.assertEqual(self.ended, [("resume", False, "KeyError. To see more: journalctl --user -u ltfa-control")])
        self.assertIn("Traceback", journal.getvalue())
        self.assertFalse(self.control.busy())

    def test_without_benchmarks_and_exports(self):
        self.refused("no benchmarks", self.control.start_benchmark, "a", "", 0, 0, "")
        self.refused("no benchmarks", self.control.stop_benchmark, False)
        self.refused("no benchmarks", self.control.choose_game, "1", "x")
        self.refused("no exports", self.control.export, time.time() - 9, time.time(), False)


class Modules(Home):
    """With stand-ins for benchmark.py and export.py."""

    def setUp(self):
        super().setUp()
        self.control = self.make("benchmark", "export")
        self.benchmarks = self.control.benchmarks

    def start(self, name="Run", seconds=0):
        self.control.start_benchmark(name, "", seconds, 0, "")
        self.until(lambda: self.benchmarks.state()["running"] or self.ended)

    def test_start_and_stop(self):
        self.start()
        b = self.control.status()["benchmarks"]
        self.assertEqual((b["running"]["name"], b["running"]["interrupted"], b["last"]), ("Run", False, None))
        self.control.stop_benchmark(False)
        self.until(lambda: self.ended)
        self.assertEqual(self.ended, [("benchmark", True, "completed: Run - 100 fps average")])
        self.assertEqual(self.control.status()["benchmarks"]["last"]["id"], "1")
        self.refused("No benchmark is running.", self.control.stop_benchmark, False)

    def test_what_it_does_is_told(self):
        begins, real = threading.Event(), self.benchmarks.run
        with mock.patch.object(self.benchmarks, "run", lambda *a: self.assertTrue(begins.wait(10)) or real(*a)):
            self.control.start_benchmark("Run", "", 0, 0, "")
            self.assertEqual(self.control.status()["actions"], {"benchmark": "starting"})
            begins.set()
            self.until(lambda: self.control.status()["actions"] == {"benchmark": "measuring"})
        self.control.stop_benchmark(False)
        self.until(lambda: self.ended)
        self.assertEqual(self.control.status()["actions"], {})

    def test_cancel(self):
        self.start()
        self.control.stop_benchmark(True)
        self.until(lambda: self.ended)
        self.assertTrue(self.ended[0][2].startswith("aborted"))

    def test_the_rules(self):
        self.start()
        self.refused("A benchmark is running (Run): stop it before pausing collection, or it would have no data.", self.control.pause)
        self.refused("A benchmark is there already (Run)", self.control.start_benchmark, "Two", "", 0, 0, "")
        self.control.stop_benchmark(False)
        self.until(lambda: self.ended)
        self.paused = True
        self.refused("Collection is paused: resume it first", self.control.start_benchmark, "Two", "", 0, 0, "")
        self.assertEqual(self.calls, [])

    def test_one_that_was_cut_short_can_be_finished_and_stops_no_pause(self):
        self.benchmarks.save({"id": "0", "name": "Before", "started": time.time() - 999})
        self.assertTrue(self.control.status()["benchmarks"]["running"]["interrupted"])
        self.refused("is there already (Before)", self.control.start_benchmark, "Two", "", 0, 0, "")
        self.control.pause()
        self.until(lambda: self.ended)
        self.control.stop_benchmark(False)
        self.until(lambda: len(self.ended) == 2)
        self.assertEqual(self.ended[1], ("benchmark", True, "interrupted: Before - 100 fps average"))

    def test_no_benchmark_while_setup_runs(self):
        with mock.patch.object(setup, "busy", lambda: True):
            self.refused("Setup of LTFA is running. Wait until it is done.", self.control.start_benchmark, "Run", "", 0, 0, "")
        self.gate.clear()
        self.control.rescan()
        self.refused("LTFA is still rescanning the hardware", self.control.start_benchmark, "Run", "", 0, 0, "")
        self.assertIsNone(self.benchmarks.state()["running"])
        self.gate.set()
        self.until(lambda: self.ended)
        self.start()
        self.control.rescan()                           # a rescan restarts nothing
        self.until(lambda: len(self.ended) == 2)
        self.assertEqual(self.ended[1][:2], ("rescan", True))
        self.control.stop_benchmark(False)

    def test_another_game(self):
        self.start(seconds=5)
        self.control.stop_benchmark(False)
        self.until(lambda: self.ended)
        self.refused("no longer the last", self.control.choose_game, "0", "Launcher")
        self.refused("no longer the last", self.control.choose_game, "1", "rm -rf /")
        self.control.choose_game("1", "Launcher")
        self.until(lambda: len(self.ended) == 2)
        self.assertEqual(self.ended[1], ("benchmark", True, "completed: 1 - 30 fps average (Launcher)"))

    def test_one_that_fails(self):
        self.start("broken")
        self.until(lambda: self.ended)
        self.assertEqual(self.ended, [("benchmark", False, "No frames were recorded.")])

    def test_what_can_be_asked_for(self):
        good = {"name": "Run", "game": "", "seconds": 0, "delay": 10, "notes": ""}
        self.assertEqual(control.benchmark_request(" Run ", " Game-1 (x).EXE ", 5, 600, "über"), good | {
            "game": "Game-1 (x)", "seconds": 5, "delay": 600, "notes": "über"})
        for wrong, says in (({"name": " "}, "Give the benchmark a name"), ({"name": "x" * 101}, "100 characters"), ({"notes": "x" * 501}, "500 characters"),
                            ({"name": "a\nb"}, "one line"), ({"notes": "a\x1bb"}, "one line"), ({"game": "/bin/sh"}, "not the name"),
                            ({"game": "C:x"}, "not the name"), ({"game": "x" * 129}, "not the name"), ({"game": "a\tb"}, "not the name"),
                            ({"game": "a\u202eb"}, "not the name"), ({"seconds": 4}, "5 to 7200"),
                            ({"seconds": 7201}, "5 to 7200"), ({"delay": 601}, "0 to 600")):
            self.refused(says, lambda wrong=wrong: control.benchmark_request(**(good | wrong)))

    def test_every_game_that_is_offered_is_accepted(self):
        names = ["Tom's Game", "A & B", "Game!", "Game [x64]", "a,b", "$(x)", "x" * 128, "Spiel \u00fc\u4e16", "Game.x86_64"]
        odd = ["/bin/sh", "C:x", "a\nb", "a\u202eb", "x" * 129, " ", ""]
        self.rows = [reading("framerate_presented_avg", 60, process=name) for name in names + odd]
        self.assertEqual(self.control.status()["benchmarks"]["games"], names)
        for name in names:
            self.assertEqual(control.benchmark_request("x", name, 0, 0, "")["game"], name)

    def test_the_same_rule_for_games_as_in_the_list_of_a_benchmark(self):
        """benchmark._candidates() gives the names that come back with ChooseGame."""
        module = control.part("benchmark")
        for name in ("Tom's Game", "a/b", "a:b", "x" * 128, "x" * 129, "a\u202eb"):
            stream = module._Stream(name)
            stream.add([10.0] * 200, 0, 2)
            stream.settle()
            used = module._programs([stream], 10)[0]
            self.assertEqual(bool(module._candidates([used], used, "")), control.can_be_a_program(name), name)

    def test_export(self):
        now = time.time()
        for start, end, says in ((now, now - 1, "after its start"), (now, now + 999, "in the future"), (now - 25 * 3600, now, "25.0 hours"),
                                 (now - 500 * 86400, now - 499.5 * 86400, "400 days")):
            self.refused(says, self.control.export, start, end, False)
        self.control.export(now - 1800, now, False)
        self.until(lambda: self.control.status()["actions"] == {"export": "checking it for names"})
        self.refused("LTFA is still exporting diagnostics", self.control.pause)
        self.until(lambda: self.ended)
        self.assertEqual(self.ended, [("export", True, f"The export is saved: ~/exports{os.sep}1800-shareable.zip\nCut short by a limit: wtf_sensor.")],
                         "without the name of the account")

    def test_benchmarks_that_cannot_be_read_hide_nothing_else(self):
        with mock.patch.object(self.benchmarks, "state", mock.Mock(side_effect=OSError("no"))), contextlib.redirect_stderr(io.StringIO()):
            s = self.control.status()
        self.assertEqual((s["overall"], s["benchmarks"]["running"]), ("healthy", None))

    def test_the_command_does_not_pause_during_a_benchmark(self):
        with mock.patch.object(control, "part", lambda name: self.benchmarks):
            self.benchmarks.save({"id": "1", "name": "Run", "started": 1, "pid": os.getpid()})
            with self.assertRaises(setup.SetupError) as raised:
                control.pause()
            self.assertIn("A benchmark is running (Run)", str(raised.exception))
            self.benchmarks.save({"id": "1", "name": "Run", "started": 1})
            control.pause()                             # it was cut short
        with mock.patch.object(control, "part", lambda name: None):
            control.pause()
        self.assertEqual(self.calls, ["pause", "pause"])

    def test_one_that_the_command_runs(self):
        self.benchmarks.save({"id": "1", "name": "Run", "started": 1, "pid": os.getpid()})
        self.refused("A benchmark is running (Run)", self.control.pause)
        with mock.patch.object(self.benchmarks, "stop", mock.Mock(return_value=True)) as stop:
            self.control.stop_benchmark(True)
        stop.assert_called_once_with(True)
        self.assertFalse(self.control.busy())

    def test_one_whose_result_is_worked_out(self):
        """By the command or by this service: what could no longer have an effect is refused, in words that say why."""
        worked_out = "The benchmark Run has ended, and its result is being worked out. Wait until it is done."
        self.benchmarks.save({"id": "1", "name": "Run", "started": 1, "pid": os.getpid(), "ending": True})
        for action, arguments in ((self.control.stop_benchmark, (False,)), (self.control.stop_benchmark, (True,)), (self.control.pause, ()),
                                  (self.control.start_benchmark, ("Two", "", 0, 0, ""))):
            self.refused(worked_out, action, *arguments)
        self.assertEqual((self.control.busy(), self.calls), (False, []))
        self.benchmarks.save()
        self.start()
        self.benchmarks.save(self.benchmarks.state()["running"] | {"ending": True})
        self.refused(worked_out, self.control.stop_benchmark, True)
        self.assertNotEqual(self.control.status()["actions"], {"benchmark": "stopping"})
        self.control._stop.set()
        self.until(lambda: self.ended)
        self.assertTrue(self.ended[0][2].startswith("completed"))

    def test_one_that_ends_just_when_it_is_cancelled(self):
        """benchmark.stop() sees it then, and control says it as its own refusal."""
        self.benchmarks.save({"id": "1", "name": "Run", "started": 1, "pid": os.getpid()})
        with mock.patch.object(self.benchmarks, "stop", mock.Mock(side_effect=self.benchmarks.Error("It has ended already."))):
            self.refused("It has ended already.", self.control.stop_benchmark, True)
        self.assertFalse(self.control.busy())

    def test_what_control_uses_is_there(self):
        """The real modules, when this version has them, against what control.py says of them."""
        for name, wanted in (("benchmark", control.Benchmarks), ("export", control.Exports)):
            module = control.part(name)
            if module is None:
                continue
            self.assertTrue(issubclass(module.Error, Exception), name)
            for function in (f for f in vars(wanted) if not f.startswith("_")):
                want = [p for p in inspect.signature(getattr(wanted, function)).parameters if p != "self"]
                self.assertEqual(list(inspect.signature(getattr(module, function)).parameters)[:len(want)], want, f"{name}.{function}")
            if name == "export":
                self.assertEqual(list(inspect.signature(module.Export.text).parameters), ["self"])


class Answers(unittest.TestCase):
    def test_what_goes_wrong_inside_is_not_told_to_the_caller(self):
        def breaks():
            raise ValueError("http://me:word@192.0.2.7")
        service, invocation = control._Service.__new__(control._Service), mock.Mock()
        service.methods, service.GLib, service.open = {"Status": breaks}, types.SimpleNamespace(idle_add=lambda f: f()), 1
        with contextlib.redirect_stderr(io.StringIO()) as journal:
            service._answer("Status", (), invocation)
        invocation.return_dbus_error.assert_called_once_with(f"{control.INTERFACE}.Failed", "ValueError. To see more: journalctl --user -u ltfa-control")
        self.assertIn("ValueError", journal.getvalue())


class Parts(unittest.TestCase):
    def test_a_missing_module_and_a_broken_one(self):
        self.assertIsNone(control.part("nobody_has_this"))
        with mock.patch.object(control.importlib, "import_module", mock.Mock(side_effect=SyntaxError("x"))), \
                contextlib.redirect_stderr(io.StringIO()) as journal:
            self.assertIsNone(control.part("benchmark"))
        self.assertIn("SyntaxError", journal.getvalue())


class Files(Home):
    def setUp(self):
        super().setUp()
        self.manager = []
        self.use(mock.patch.object(collector, "systemctl", lambda *a, **k: self.manager.append(a) or ""))
        self.use(mock.patch.object(control, "_reload_bus", lambda: None))

    def test_install_and_remove(self):
        control.install()
        unit, service = (f.read_text(encoding="utf-8") for f in control.files())
        self.assertIn(f'ExecStart=/usr/bin/python3 -IB "{paths.current_link()}/ltfa/control.py"\n', unit)
        self.assertIn(f"BusName={control.BUS_NAME}\n", unit)
        self.assertNotIn("WantedBy", unit)
        self.assertIn(f"Name={control.BUS_NAME}\n", service)
        self.assertIn(f"SystemdService={control.UNIT}\n", service)
        self.assertIn(("try-restart", control.UNIT), self.manager)
        updates._save("2.3.0")
        self.assertEqual(control.remove(), [])
        self.assertFalse(any(f.exists() for f in control.files()) or paths.state_dir().exists() or (self.home / ".local/share/dbus-1").exists())
        self.assertEqual(control.remove(), [], "twice")

    def test_recording_does_not_depend_on_it(self):
        text = collector.unit(Path("/x/telegraf")).replace(str(paths.config_dir()), "")
        self.assertNotIn("control", text)
        self.assertNotIn("telegraf", control.unit())

    def test_other_folders_are_passed_on(self):
        self.assertNotIn("Environment", control.unit())
        with mock.patch.dict(os.environ, {"XDG_CONFIG_HOME": str(self.home / "other"), "XDG_DATA_HOME": "relative"}):
            self.assertIn(f'Environment="XDG_CONFIG_HOME={self.home / "other"}"\n', control.unit())
            self.assertNotIn("relative", control.unit())


# ---------------------------------------------------------------------- the service, in a process of its own

def service(folder: Path) -> int:
    """LTFA's service with stand-ins: folder/status.json is what setup.status() returns, folder/calls what was called. While folder/hang
    is there the servers do not answer, and while folder/hold is there no action ends."""
    def now():
        return json.loads((folder / "status.json").read_text(encoding="utf-8"))

    def said(name):
        with open(folder / "calls", "a", encoding="utf-8") as file:
            file.write(name + "\n")

    def status():
        said("status")
        found = now()                                   # as the real one: first what this PC says, then the servers, which can take long
        while (folder / "hang").exists():
            time.sleep(0.05)
        return found

    def switch(state):
        def run():
            said(state)
            time.sleep(0.3)
            while (folder / "hold").exists():
                time.sleep(0.02)
            store.write_file(folder / "status.json", json.dumps(got(state, collector="inactive" if state == "paused" else "active")))
        return run

    def rescan(report):
        said("rescan")
        for name in ("scan", "dashboards"):
            report(setup.Step(name, setup.STEPS[name], "running"))
            time.sleep(0.3)
            while (folder / "hold").exists():
                time.sleep(0.02)
        return setup.Result(Settings(), "deck", "")
    setup.status, setup.pause, setup.resume, setup.rescan = status, switch("paused"), switch("working"), rescan
    collector.systemctl = lambda *a, **k: ""
    collector.paused, collector.state, collector.missing = lambda: now()["state"] == "paused", lambda: now()["collector"], lambda services: []
    Control._read_sensors = lambda c: ([reading("gpu_temperature", 55), reading("framerate_presented_avg", 100, process="Game")], 0)
    control.FRESH, control.WAIT = float(os.environ.get("LTFA_FRESH", control.FRESH)), float(os.environ["LTFA_WAIT"])
    modules = {"benchmark": Benchmarks(folder), "export": Exports(folder)} if (folder / "modules").exists() else {}
    control.part = modules.get
    answer = folder / "update"
    updates.check = lambda installed: updates.Answer("available", installed, answer.read_text()) if answer.exists() else updates.Answer(
        "failed", installed, problem="Cannot reach GitHub at https://api.github.com:443.")
    return control.main(float(os.environ.get("LTFA_IDLE", "600")))


class Bus:
    """A session bus of its own, and a PC with the service's stand-ins. Used by test_tray.py too."""

    def __init__(self, test: unittest.TestCase, modules: bool = False, idle: float = 600, wait: float = 9):
        """wait: seconds for WAIT of control.py. So long an answer is whole, however busy this PC is."""
        temporary = tempfile.TemporaryDirectory(prefix="ltfa-test-")
        test.addCleanup(temporary.cleanup)
        self.folder = Path(temporary.name)
        self.env = {"HOME": str(self.folder), "PATH": "/usr/bin:/bin", "XDG_DATA_HOME": str(self.folder / "data"), "XDG_RUNTIME_DIR": str(self.folder),
                    "XDG_CONFIG_HOME": str(self.folder / "config"), "XDG_STATE_HOME": str(self.folder / "state"), "LTFA_IDLE": str(idle), "LTFA_WAIT": str(wait),
                    **{k: v for k, v in os.environ.items() if k == "LTFA_FRESH"},
                    "DBUS_SESSION_BUS_ADDRESS": f"unix:path={self.folder}/bus"}
        with mock.patch.dict(os.environ, self.env):
            store.save_settings(Settings(version="2.2.0", mode=EXISTING, grafana_url=GRAFANA, link=LINK))
            store.save_pc(store.Pc("made-up", "deck"))
            place = control._service_file()
        self.set_status(got())
        if modules:
            (self.folder / "modules").touch()
        place.parent.mkdir(parents=True)                # the bus starts the service, as the real one does
        place.write_text(f"[D-BUS Service]\nName={control.BUS_NAME}\nExec={sys.executable} -B \"{__file__}\" --service {self.folder}\n")
        self.journal = open(self.folder / "journal", "wb")
        self.daemon = subprocess.Popen(["dbus-daemon", "--session", "--nofork", "--print-address", f"--address={self.env['DBUS_SESSION_BUS_ADDRESS']}"],
                                       env=self.env, stdout=subprocess.PIPE, stderr=self.journal)
        test.addCleanup(self.stop)
        self.daemon.stdout.readline()
        self.bus = self.connect()

    def connect(self):
        flags = Gio.DBusConnectionFlags.AUTHENTICATION_CLIENT | Gio.DBusConnectionFlags.MESSAGE_BUS_CONNECTION
        return Gio.DBusConnection.new_for_address_sync(self.env["DBUS_SESSION_BUS_ADDRESS"], flags, None, None)

    def stop(self):
        if pid := self.pid():
            with contextlib.suppress(ProcessLookupError):       # it may end by itself just now
                os.kill(pid, 9)
        self.bus.close_sync(None)
        self.daemon.terminate()
        self.daemon.wait(10)
        self.daemon.stdout.close()
        self.journal.close()

    def set_status(self, status: dict) -> None:
        new = self.folder / "status.new"
        new.write_text(json.dumps(status), encoding="utf-8")
        os.replace(new, self.folder / "status.json")

    def calls(self) -> list[str]:
        file = self.folder / "calls"
        return file.read_text().split() if file.exists() else []

    def ask(self, name, path, interface, method, values=None, seconds=10):
        answer = self.bus.call_sync(name, path, interface, method, values, None, Gio.DBusCallFlags.NONE, seconds * 1000, None)
        return answer.unpack()

    def call(self, method, signature="()", *values):
        """Call the service. An answer in JSON comes back as what it says."""
        answer = self.ask(control.BUS_NAME, control.OBJECT, control.INTERFACE, method, GLib.Variant(signature, values) if values else None)
        return json.loads(answer[0]) if answer else None

    def owner(self, name: str) -> str:
        try:
            return self.ask("org.freedesktop.DBus", "/", "org.freedesktop.DBus", "GetNameOwner", GLib.Variant("(s)", (name,)))[0]
        except GLib.Error:
            return ""

    def pid(self, name: str = control.BUS_NAME) -> int:
        """0 when nobody has the name."""
        try:
            return self.ask("org.freedesktop.DBus", "/", "org.freedesktop.DBus", "GetConnectionUnixProcessID", GLib.Variant("(s)", (name,)))[0]
        except GLib.Error:
            return 0

    def kill(self, number: int = 9) -> int:
        """End the service, which has to run: a process 0 would be this one and its group."""
        pid = self.pid()
        if pid <= 1:
            raise AssertionError("the service does not run")
        os.kill(pid, number)
        return pid

    def turn(self, until, seconds: float = 10) -> bool:
        """Let signals come in until something is so."""
        context, end = GLib.MainContext.default(), time.monotonic() + seconds
        while not until():
            if time.monotonic() > end:
                return False
            context.iteration(False)
            time.sleep(0.005)
        return True


def ended(pid: int) -> bool:
    """Whether a process is gone, or is only still listed because nobody has asked for its result."""
    try:
        return "State:\tZ" in Path(f"/proc/{pid}/status").read_text(encoding="utf-8")
    except (FileNotFoundError, ProcessLookupError):     # the second when it ends between the opening and the reading
        return True


@unittest.skipUnless(HAS_BUS, WHY)
class Service(unittest.TestCase):
    def signals(self, bus):
        got_ = []
        bus.bus.signal_subscribe(control.BUS_NAME, control.INTERFACE, None, control.OBJECT, None, Gio.DBusSignalFlags.NONE,
                                 lambda *a: got_.append((a[4], a[5].unpack())))
        return got_

    def error(self, action, *arguments):
        with self.assertRaises(GLib.Error) as raised:
            action(*arguments)
        return Gio.DBusError.get_remote_error(raised.exception), raised.exception.message.split(": ", 1)[1]

    def test_a_call_starts_it_and_it_answers(self):
        bus = Bus(self)
        self.assertEqual(bus.owner(control.BUS_NAME), "")
        s = bus.call("Status")
        self.assertEqual((s["overall"], s["pc"], s["benchmarks"]), ("healthy", "deck", None))
        self.assertEqual(bus.call("Live"), {"game": "Game", "fps": 100, "gpu_temperature": 55})
        self.assertEqual(bus.call("Links")["dashboard"], LINK)
        self.assertEqual(bus.call("CheckForUpdates")["problem"], "Cannot reach GitHub.")
        self.assertNotIn("192.0.2.7", json.dumps([s, bus.call("Status")]))

    def test_an_action_goes_on_alone_and_tells_its_end(self):
        bus = Bus(self)
        signals = self.signals(bus)
        (bus.folder / "hold").touch()
        self.assertIsNone(bus.call("Pause"))            # it returns although the pause has not ended
        kind, text = self.error(bus.call, "Resume")
        self.assertEqual((kind, text), (control.INTERFACE + ".Refused", "LTFA is still pausing the collection. Wait until it has finished."))
        (bus.folder / "hold").unlink()
        self.assertTrue(bus.turn(lambda: ("Finished", ("pause", True, "")) in signals), signals)
        self.assertEqual(bus.call("Status")["overall"], "paused")
        self.assertIn(("Changed", ()), signals)
        del signals[:]
        bus.call("Rescan")
        self.assertTrue(bus.turn(lambda: any(name == "Finished" for name, _ in signals)))

    def test_benchmark_and_export(self):
        bus = Bus(self, modules=True)
        signals = self.signals(bus)
        bus.call("StartBenchmark", "(ssuus)", "Run", "", 0, 0, "")
        self.assertTrue(bus.turn(lambda: bus.call("Status")["benchmarks"]["running"]))
        self.assertIn("A benchmark is running (Run)", self.error(bus.call, "Pause")[1])
        bus.call("StopBenchmark", "(b)", True)
        self.assertTrue(bus.turn(lambda: ("Finished", ("benchmark", True, "aborted: Run - 100 fps average")) in signals), signals)
        now = int(time.time())
        bus.call("Export", "(xxb)", now - 1800, now, False)
        self.assertTrue(bus.turn(lambda: any(v[:2] == ("export", True) for _, v in signals if v)))
        self.assertIn("not the name of a program", self.error(bus.call, "StartBenchmark", "(ssuus)", "Run", "/bin/sh -c x", 0, 0, "")[1])

    def test_what_the_side_menu_shows_and_does(self):
        """The table in part 4 of DESIGN.md, each line of it with Status(), Live() and the actions, and no address in what they say."""
        bus = Bus(self, modules=True)
        signals, said = self.signals(bus), []

        def status():
            said.append(bus.call("Status"))
            return said[-1]

        def does(method, *values):
            del signals[:]
            bus.call(method, *values)
            self.assertTrue(bus.turn(lambda: any(name == "Finished" for name, _ in signals)), method)
            said.append(signals[:])
            return next(v for name, v in signals if name == "Finished")
        bus.set_status(got(missing=[{"what": "CPU power", "why": "the system services are not installed"}]))
        s = status()
        self.assertEqual({name: set(line) for name, line in s["lines"].items()}, dict.fromkeys(("collector", "sensors", "influxdb"), {"state", "detail"}))
        self.assertEqual(s["missing"], [{"what": "CPU power", "why": "the system services are not installed"}])
        said.append(bus.call("Live"))
        self.assertEqual(said[-1], {"game": "Game", "fps": 100, "gpu_temperature": 55})
        self.assertEqual((s["benchmarks"]["games"], s["benchmarks"]["running"], s["exports"]), (["Game"], None, True))
        bus.call("StartBenchmark", "(ssuus)", "Run", "Game", 0, 0, "")
        self.assertTrue(bus.turn(lambda: status()["benchmarks"]["running"]))
        self.assertLessEqual({"name", "started", "interrupted"}, set(said[-1]["benchmarks"]["running"]))
        self.assertEqual(does("StopBenchmark", "(b)", False)[:2], ("benchmark", True))
        last = status()["benchmarks"]["last"]
        self.assertEqual([p["name"] for p in last["programs"]], ["Game", "Launcher"])
        self.assertIn("Launcher", does("ChooseGame", "(ss)", last["id"], "Launcher")[2])
        now = int(time.time())
        self.assertIn("1800-shareable.zip", does("Export", "(xxb)", now - 1800, now, False)[2])
        self.assertEqual(status()["result"]["action"], "export")
        does("Pause")
        self.assertTrue(status()["paused"])
        does("Resume")
        self.assertFalse(status()["paused"])
        self.assertEqual(does("Rescan")[:2], ("rescan", True))
        said.append(bus.call("CheckForUpdates"))
        self.assertEqual(said[-1]["problem"], "Cannot reach GitHub.")
        self.assertIn("settings", status())
        for hidden in ("192.0.2.7", "http", str(bus.folder)):
            self.assertNotIn(hidden, json.dumps(said))

    def test_a_benchmark_survives_the_service(self):
        bus = Bus(self, modules=True)
        bus.call("StartBenchmark", "(ssuus)", "Run", "", 0, 0, "")
        self.assertTrue(bus.turn(lambda: bus.call("Status")["benchmarks"]["running"]))
        bus.kill(signal.SIGTERM)
        self.assertTrue(bus.turn(lambda: not bus.pid()))
        self.assertTrue(bus.call("Status")["benchmarks"]["running"]["interrupted"], "the next one can finish it")

    def test_it_ends_when_nobody_asks(self):
        bus = Bus(self, idle=1)
        bus.call("Status")
        pid = bus.pid()
        self.assertTrue(bus.turn(lambda: not bus.owner(control.BUS_NAME), 8))
        self.assertTrue(bus.turn(lambda: ended(pid), 8))
        self.assertEqual(bus.calls(), ["status"])
        self.assertEqual(bus.call("Status")["overall"], "healthy", "and starts again")

    def test_it_does_not_end_while_it_is_called(self):
        bus, pids = Bus(self, idle=1), set()
        for _ in range(12):
            bus.call("Live")
            pids.add(bus.pid())
            time.sleep(0.2)
        self.assertEqual(len(pids), 1)

    def test_it_does_not_end_during_a_benchmark(self):
        bus = Bus(self, modules=True, idle=1)
        bus.call("StartBenchmark", "(ssuus)", "Run", "", 0, 0, "")
        pid = bus.pid()
        time.sleep(3)
        self.assertEqual(bus.pid(), pid)

    def test_no_call_is_lost_when_it_ends(self):
        bus = Bus(self, idle=1)
        bus.call("Status")
        pids = set()
        for _ in range(4):
            pids.add(pid := bus.kill(signal.SIGTERM))
            while bus.pid() in (0, pid):
                self.assertEqual(bus.call("Live")["game"], "Game")
        self.assertEqual(len(pids), 4)

    def test_a_look_that_hangs_holds_up_nothing(self):
        bus = Bus(self, modules=True, wait=0.3)
        bus.call("Live")
        signals = self.signals(bus)
        (bus.folder / "hang").touch()
        s = bus.call("Status")
        self.assertEqual((s["overall"], s["pc"], s["checking"]), ("unknown", "deck", ["collector", "influxdb", "problems"]))
        bus.call("StartBenchmark", "(ssuus)", "Run", "", 0, 0, "")
        self.assertTrue(bus.turn(lambda: bus.call("Status")["benchmarks"]["running"]))
        bus.call("StopBenchmark", "(b)", False)
        self.assertTrue(bus.turn(lambda: any(name == "Finished" for name, _ in signals)))
        (bus.folder / "hold").touch()
        self.assertIsNone(bus.call("Pause"))
        self.assertEqual(bus.call("Status")["actions"], {"pause": ""})
        (bus.folder / "hold").unlink()
        self.assertTrue(bus.turn(lambda: ("Finished", ("pause", True, "")) in signals), signals)
        self.assertEqual(bus.call("Status")["overall"], "paused")
        self.assertEqual(bus.call("Live")["game"], "Game")
        bus.kill(signal.SIGTERM)
        self.assertTrue(bus.turn(lambda: not bus.pid(), 9), "it has to end all the same")

    def test_the_end_of_a_slow_look_is_told(self):
        bus = Bus(self, wait=0.3)
        bus.call("Live")
        signals = self.signals(bus)
        (bus.folder / "hang").touch()
        self.assertTrue(bus.call("Status")["checking"])
        bus.turn(lambda: False, 0.5)
        self.assertEqual(signals, [])
        (bus.folder / "hang").unlink()
        self.assertTrue(bus.turn(lambda: signals))
        s = bus.call("Status")
        self.assertEqual((s["overall"], s["checking"]), ("healthy", []))
        bus.turn(lambda: False, 0.3)
        self.assertEqual((signals, bus.calls()), ([("Changed", ())], ["status"]), "told once, and looked once")

    def test_what_makes_no_sense_ends_nothing(self):
        bus = Bus(self)
        bus.call("Status")
        pid = bus.pid()
        for method, signature, values in (("Nothing", "()", ()), ("Pause", "(s)", ("x",)), ("Export", "(s)", ("/etc/passwd",)),
                                          ("StartBenchmark", "(s)", ("x",))):
            self.error(bus.call, method, signature, *values)
        self.assertEqual(bus.pid(), pid)
        self.assertEqual(bus.calls(), ["status"])

    def test_one_at_a_time(self):
        bus = Bus(self)
        bus.call("Status")
        second = subprocess.run([sys.executable, "-B", __file__, "--service", str(bus.folder)], env=bus.env, capture_output=True, text=True, timeout=20)
        self.assertEqual(second.returncode, 1, second.stderr)
        self.assertIn("runs already", second.stderr)
        self.assertEqual(bus.call("Live")["game"], "Game")


if __name__ == "__main__":
    if sys.argv[1:2] == ["--service"]:
        os._exit(service(Path(sys.argv[2])))
    unittest.main()
