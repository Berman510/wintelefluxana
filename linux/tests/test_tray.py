"""Tests of ltfa/tray.py: what the menu, the icon and the windows say for each state, and the tray on a session bus of its own.

There a stand-in for the desktop's panel reads the icon and the menu and clicks on its entries, as KDE's does; the service is the one of
test_control.py. The tray runs in a process of its own, which this file is too (--tray). Needs Linux, dbus-daemon and PyGObject.
"""
import json
import os
import stat
import struct
import subprocess
import sys
import tempfile
import time
import unittest
import zlib
from pathlib import Path
from unittest import mock

if __name__ == "__main__":
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from ltfa import collector, control, paths, tray, updates
from ltfa.tray import Id, view
from tests.test_control import HAS_BUS, LINK, WHY, Bus, GLib, Gio, got

MISSING = [{"what": "frame rates of games", "why": "the system services are not installed"}, {"what": "CPU power", "why": "the system services are not installed"}]
PROGRAMS = [{"name": "Game", "frames": 900, "seconds": 120, "fps": 100.4, "used": True}, {"name": "Launcher", "frames": 90, "seconds": 3, "fps": 30, "used": False}]


def state(**more: object) -> dict:
    """An answer of Control.status(). setup: what setup.status() says; everything else replaces a value."""
    setup_ = more.pop("setup", {})
    lines = control.lines(got(**setup_) if "state" not in setup_ else got(**setup_), 124, 0, 3600)
    worst = max((line["state"] for line in lines.values()), key=control.RANK.__getitem__)
    return {"installed": True, "version": "2.2.0", "pc": "deck", "paused": setup_.get("state") == "paused", "checking": [], "overall": worst, "lines": lines, "error": "", "missing": [], "problems": [], "games": [],
            "dashboard": True, "case_display": False, "settings": False, "actions": {}, "result": None, "benchmarks": None, "exports": False,
            "side_menu": {"state": "off", "text": "off", "at": 0},
            "update": "", "update_due": False} | more


def benchmarks(running: dict | None = None, last: dict | None = None) -> dict:
    return {"running": None if running is None else {"id": "1", "name": "Run", "started": 1000, "interrupted": False} | running, "last": last, "games": ["Game"]}


NOT_YET = dict.fromkeys(("collector", "sensors", "influxdb"), {"state": "unknown", "detail": "checking..."})
PAUSED = {"setup": {"state": "paused", "collector": "inactive"}}
ERROR = "Cannot reach InfluxDB at http://192.0.2.7:8086 (Connection refused). Check the address and that it is running."
# Every state with a menu of its own, at the time 1000 + 272 s. The report of this work shows them as a table: python3 test_tray.py --menus
STATES: dict[str, dict] = {
    "before the first answer": {"status": None},
    "the control service does not answer": {"status": None, "error": "Status could not be read: LTFA's control service does not answer. Recording goes on without it."},
    "working": {"status": state()},
    "working, everything there is": {"status": state(case_display=True, settings=True, exports=True, benchmarks=benchmarks(), update="2.3.0", missing=MISSING)},
    "paused": {"status": state(**PAUSED, benchmarks=benchmarks(), exports=True)},
    "pausing": {"status": state(actions={"pause": ""})},
    "rescanning": {"status": state(actions={"rescan": "Make the dashboards"})},
    "looking again": {"status": state(checking=["influxdb", "problems"])},
    "right after an action": {"status": state(lines=NOT_YET, overall="unknown", paused=None, dashboard=False, checking=list(control.CHECKED))},
    "running although paused": {"status": state(setup={"state": "paused"}, benchmarks=benchmarks())},
    "collector failed": {"status": state(setup={"state": "problem", "collector": "failed"})},
    "InfluxDB does not answer": {"status": state(setup={"state": "problem", "influx": {"newest_value_seconds": None, "error": ERROR}, "problems": [ERROR]})},
    "no new values": {"status": state(setup={"state": "problem", "influx": {"newest_value_seconds": 95}})},
    "the last setup was cut off": {"status": state(problems=["The last setup was cut off. Run ltfa setup to finish it."])},
    "not installed": {"status": state(installed=False, lines={}, overall="unavailable", error=control.not_installed(), dashboard=False)},
    "benchmark waits": {"status": state(benchmarks=benchmarks({"started": 1280}), actions={"benchmark": ""})},
    "benchmark runs": {"status": state(benchmarks=benchmarks({}), exports=True, actions={"benchmark": ""})},
    "benchmark stops": {"status": state(benchmarks=benchmarks({}), actions={"benchmark": "stopping"})},
    "benchmark of the command whose result is worked out": {"status": state(benchmarks=benchmarks({"ending": True}), exports=True)},
    "benchmark cut short by a restart": {"status": state(benchmarks=benchmarks({"interrupted": True, "open_because": "restart"}))},
    "benchmark cut short before its start": {"status": state(benchmarks=benchmarks({"interrupted": True, "open_because": "not begun"}))},
    "benchmark whose result needs InfluxDB": {"status": state(benchmarks=benchmarks({"interrupted": True, "open_because": "influxdb"}))},
    "two programs drew in the last one": {"status": state(benchmarks=benchmarks(last={"id": "1", "name": "Run", "programs": PROGRAMS}))},
    "side menu that this Steam does not take": {"status": state(side_menu={"state": "unsupported", "text": "not supported by this Steam version", "at": 1})},
    "exporting": {"status": state(exports=True, actions={"export": "checking it for names"})},
}


def menu(items: dict, id_: int = 0) -> list[str]:
    """The entries that can be seen, as a person reads them: grey ones in brackets, those of a submenu after its name."""
    out = []
    for child in tray.TREE[id_]:
        if child in tray.SEPARATORS or not items[child].visible:
            continue
        item = items[child]
        out.append(f"[{item.label}]" if not item.enabled else item.label)
        if child in tray.TREE:
            out += [f"{item.label} > {one}" for one in menu(items, child)]
    return out


class Menu(unittest.TestCase):
    def view(self, name: str) -> dict:
        return view(STATES[name]["status"], STATES[name].get("error", ""), 1272)

    def has(self, name, *labels):
        shown = menu(self.view(name))
        for label in labels:
            self.assertIn(label, shown, name)
        return shown

    def test_every_state_has_every_entry(self):
        for name in STATES:
            items = self.view(name)
            self.assertEqual(set(items), {i for children in tray.TREE.values() for i in children} - set(tray.SEPARATORS), name)
            for item in items.values():
                self.assertTrue(item.label.strip(), name)
                self.assertLessEqual(len(item.label), 113, name)
                self.assertNotIn("192.0.2.7", item.label)
            self.assertIn("Exit", menu(items))

    def test_working(self):
        self.assertEqual(menu(self.view("working")), [
            "[LTFA 2.2.0 (beta)]", "[Collector: healthy - running]", "[Sensors: healthy - 124 readings]", "[InfluxDB: healthy - writing]", "Open dashboard",
            "Pause collection", "Check for updates", "Rescan hardware...", "Exit"])

    def test_everything(self):
        shown = self.has("working, everything there is", "Open case display", "Start benchmark...", "Export diagnostics > Last 30 minutes...",
                         "Export diagnostics > Custom range...", "Export diagnostics > Open exports folder", "Update available: 2.3.0...", "Settings...",
                         "Not measured: frame rates of games and CPU power - the system services are not installed...")
        self.assertNotIn("Cancel benchmark (kept, marked aborted)", shown)

    def test_entries_of_missing_modules_are_hidden(self):
        for id_ in (Id.BENCHMARK, Id.CANCEL, Id.CHANGE_GAME, Id.EXPORT, Id.LAST_30, Id.CUSTOM, Id.EXPORTS_FOLDER, Id.SETTINGS, Id.CASE_DISPLAY):
            self.assertFalse(self.view("working")[id_].visible, id_)

    def test_paused(self):
        self.has("paused", "Resume collection", "[Start benchmark... (resume collection first)]", "[Collector: paused - until you resume it, also after a restart]",
                 "Export diagnostics > Last 30 minutes...")
        self.has("pausing", "[Pausing...]")
        self.assertIn("[Resuming...]", menu(view(state(actions={"resume": ""}))))
        self.has("running although paused", "Resume collection", "[Start benchmark... (resume collection first)]",
                 f"[Collector: degraded - running although paused: resume it, or run {paths.command_name()} pause]", "[Sensors: healthy - 124 readings]")

    def test_what_is_being_looked_at_again_is_marked(self):
        self.has("looking again", "[InfluxDB: healthy - writing (checking again)]", "[Collector: healthy - running]", "Pause collection", "Open dashboard")
        self.has("right after an action", "[Collector: checking...]", "[Sensors: checking...]", "[InfluxDB: checking...]", "[Open dashboard]", "[Pause collection]")
        long = state(setup={"state": "problem", "influx": {"newest_value_seconds": None, "error": "x" * 200}, "problems": ["x" * 200]}, checking=["influxdb"])
        self.assertTrue(view(long)[Id.INFLUXDB].label.endswith("... (checking again)"))

    def test_benchmarks(self):
        self.has("benchmark waits", "[Benchmark starts in 8 s: switch to the game]", "Cancel benchmark (nothing is recorded yet)")
        self.has("benchmark runs", "Stop benchmark: Run (4:32)", "Cancel benchmark (kept, marked aborted)")
        self.assertNotIn("Cancel benchmark (kept, marked aborted)", self.has("benchmark stops", "[Stopping the benchmark...]"))
        self.has("benchmark cut short by a restart", "Finish benchmark that was cut short: Run...", "Cancel benchmark (kept, marked aborted)")
        self.has("benchmark whose result needs InfluxDB", "Finish benchmark (its result needs InfluxDB): Run...", "Cancel benchmark (kept, marked aborted)")
        shown = self.has("benchmark cut short before its start", "[Benchmark cut short before its start: Run]", "Cancel benchmark (nothing was recorded)")
        self.assertFalse([text for text in shown if "Finish" in text or "aborted" in text or text == "Start benchmark..."])
        self.assertIn("Finish benchmark: Run...", menu(view(state(benchmarks=benchmarks({"interrupted": True})))), "no reason is known")
        self.has("two programs drew in the last one", "Start benchmark...", "Change the game of the last benchmark...")
        for doing, running, text in (("starting", None, "[Starting the benchmark...]"), ("working out", None, "[Working out the benchmark...]"),
                                     ("working out the result", {}, "[Working out the benchmark...]")):
            shown = menu(view(state(benchmarks=benchmarks(running), actions={"benchmark": doing}), now=1272))
            self.assertIn(text, shown)
            self.assertNotIn("Cancel benchmark (kept, marked aborted)", shown)
        for more, doing in (({}, {}), ({"started": 1280}, {}), ({}, {"benchmark": "stopping"})):       # it was waiting by a clock that was set back, or stopped
            shown = menu(view(state(benchmarks=benchmarks({"ending": True} | more), actions=doing), now=1272))
            self.assertEqual([text for text in shown if "benchmark" in text.lower()], ["[Working out the benchmark...]"])
        self.assertIn("Stop benchmark: Run (0:00)", menu(view(state(benchmarks=benchmarks({"started": 1280}), actions={"benchmark": "measuring"}), now=1272)),
                      "the clock was set back")
        self.assertIn(f"Stop benchmark: {'x' * 37}... (0:00)", menu(view(state(benchmarks=benchmarks({"name": "x" * 99})), now=1000)))

    def test_the_side_menu_is_named_when_somebody_has_to_do_something(self):
        self.has("side menu that this Steam does not take", "[Side menu: not supported by this Steam version]")
        for name, seen in (("off", False), ("waiting", False), ("ready", False), ("restart", True), ("unsupported", True), ("blocked", True)):
            shown = menu(view(state(side_menu={"state": name, "text": "x" * 200, "at": 1})))
            self.assertEqual([text for text in shown if text.startswith("[Side menu: xx")], [f"[Side menu: {'x' * 96}...]"] if seen else [], name)
        self.assertEqual(tray.overall(STATES["side menu that this Steam does not take"]["status"]), "healthy", "recording goes on")

    def test_rescan_export_and_updates(self):
        self.has("rescanning", "[Rescanning hardware: Make the dashboards...]", "Pause collection")
        self.has("exporting", "Exporting diagnostics... > [Custom range...]", "Exporting diagnostics... > Open exports folder")
        self.assertIn("[Checking for updates...]", menu(view(state(), asking=True)))

    def test_problems(self):
        self.has("the last setup was cut off", "Needs attention: The last setup was cut off. Run ltfa setup to finish it...")
        self.has("not installed", f"[{control.not_installed()}]", "[Sensors: unknown]", "[Pause collection]", "[Rescan hardware...]")
        self.has("InfluxDB does not answer", "[InfluxDB: degraded - cannot reach InfluxDB (Connection refused); data is kept in the buffer]")
        shown = self.has("the control service does not answer", "[Sensors: unknown]", "[InfluxDB: unknown]", "[Open dashboard]", "[Pause collection]")
        self.assertTrue(shown[1].startswith("[Status could not be read: LTFA's control service"))

    def test_the_last_state_does_not_stay_when_there_is_no_answer(self):
        self.assertIn("[InfluxDB: unknown]", menu(view(state(), "no answer")))
        self.assertEqual(tray.overall(state(), "no answer"), "unknown")

    def test_what_is_not_measured(self):
        many = [*MISSING, {"what": "drive health", "why": "other"}, {"what": "graphics card", "why": "other"}]
        self.assertEqual(view(state(missing=many))[Id.GAP].label, "Not measured: frame rates of games, CPU power and 2 more...")
        self.assertIn("- drive health: other\n", tray.gap_window(many)["text"])
        self.assertEqual(tray.overall(state(missing=many)), "healthy", "a PC can be healthy without them")

    def test_the_icon_shows_the_worst(self):
        want = {"right after an action": "unknown", "running although paused": "degraded", "before the first answer": "unknown", "the control service does not answer": "unknown", "paused": "paused", "collector failed": "unavailable",
                "InfluxDB does not answer": "degraded", "no new values": "stale", "not installed": "unavailable"}
        for name, s in STATES.items():
            self.assertEqual(tray.overall(s["status"], s.get("error", "")), want.get(name, "healthy"), name)

    def test_tooltip(self):
        tips = {name: tray.tooltip(s["status"], s.get("error", "")) for name, s in STATES.items()}
        self.assertEqual(tips["working"], ("LTFA", "Collector: healthy\nSensors: healthy\nInfluxDB: healthy"))
        self.assertEqual(tips["before the first answer"], ("LTFA", "checking"))
        self.assertEqual(tips["paused"][1], "Collection is paused until you resume it, also after a restart")
        self.assertEqual(tips["benchmark runs"][0], "LTFA: benchmark running")
        self.assertEqual(tips["benchmark cut short by a restart"][0], "LTFA")
        self.assertEqual(tips["benchmark of the command whose result is worked out"][0], "LTFA")
        self.assertIn("InfluxDB: degraded - cannot reach", tips["InfluxDB does not answer"][1])
        self.assertEqual(tips["not installed"][1], control.not_installed())

    def test_the_names_on_the_bus_are_those_of_the_service(self):
        self.assertEqual((tray.CONTROL, tray.CONTROL, tray.CONTROL_OBJECT), (control.BUS_NAME, control.INTERFACE, control.OBJECT))
        self.assertEqual({line["detail"] for line in control.Control._nothing_yet()["lines"].values()}, {tray.CHECKING})


class Windows(unittest.TestCase):
    def test_updates(self):
        for answer, heading, text, ok in (
                (updates.Answer("available", "2.2.0", "2.3.0"), "Version 2.3.0 is available", "Your settings and your history stay", "Open the release page"),
                (updates.Answer("current", "2.3.0", "2.3.0"), "You have the latest release", "there is no newer one", ""),
                (updates.Answer("current", "2.4.0", "2.3.0"), "You have the latest release", "the newest release is 2.3.0.", ""),
                (updates.Answer("current", "2.2.0", "2.3.0", for_linux=False), "You have the latest release", "has no package for Linux", ""),
                (updates.Answer("unknown", "x", "2.3.0"), "The versions could not be compared", "Newest release: 2.3.0", "Try again"),
                (updates.Answer("failed", "2.2.0", problem="No answer."), "Could not check for updates", "2.2.0", "Try again")):
            shown = tray.update_window(vars(answer))
            self.assertEqual((shown["heading"], shown["ok"], shown["problem"]), (heading, ok, answer.problem))
            self.assertIn(text, shown["text"])

    def test_an_update_is_said_once_and_the_next_one_again(self):
        said, one = [], tray.Tray.__new__(tray.Tray)
        one.told, one.notify = "", lambda title, text, is_update: said.append(text.split()[1])
        for state_, latest in (("current", "2.2.0"), ("available", "2.3.0"), ("available", "2.3.0"), ("failed", ""), ("available", "2.4.0")):
            one._say_update({"state": state_, "latest": latest})
        self.assertEqual(said, ["2.3.0", "2.4.0"])

    def test_the_name_of_a_game_can_be_as_long_as_the_service_takes_it(self):
        row = next(r for r in tray.benchmark_window({"name": "", "game": "", "seconds": 0, "delay": 0, "notes": ""}, [])["rows"] if r["name"] == "game")
        self.assertEqual(control.benchmark_request("x", "x" * row["most"], 0, 0, "")["game"], "x" * 128)

    def test_what_is_only_remembered_is_no_reason_for_a_notice(self):
        """The second look goes on: whether the problem is still there is not known yet."""
        said, one = [], tray.Tray.__new__(tray.Tray)
        one.error, one.asking, one.asked, one.began, one.was_healthy, one.doubted = "", False, False, time.monotonic(), True, time.monotonic() - 999
        one.notify = lambda title, text: said.append(text)
        bad = {"setup": {"state": "problem", "collector": "failed"}}
        one.status = state(**bad, checking=["influxdb", "problems"])
        one._announce()
        self.assertEqual(said, [])
        one.status = state(setup={"state": "problem", "collector": "failed"})
        one._announce()
        self.assertEqual(said, ["Collection needs attention: service failed"])

    def test_which_game(self):
        row = tray.game_window({"id": "1", "name": "Run", "programs": PROGRAMS})["rows"][0]
        self.assertEqual(row["value"], "Game")
        self.assertEqual(row["options"][0], ["Game", "Game: 900 frames, drew for 2.0 min, 100 FPS on average"])
        self.assertEqual(row["options"][1][1], "Launcher: 90 frames, drew for 3 s, 30 FPS on average")

    def test_shareable_is_chosen_first(self):
        for custom in (False, True):
            rows = {row["name"]: row["value"] for row in tray.export_window(custom)["rows"]}
            self.assertEqual(rows, ({"start": "30 minutes ago", "end": "now"} if custom else {}) | {"privacy": "shareable"})

    def test_what_a_shareable_export_is_said_to_be(self):
        """It has the names of programs, and the check for names cannot find every spelling: nothing is promised that it cannot keep."""
        text = dict(tray.export_window(False)["rows"][0]["options"])["shareable"]
        self.assertIn("names of games", text)
        self.assertIn("Look through it before you publish it", text)
        self.assertNotIn("no names", text)


class Pictures(unittest.TestCase):
    def pixel(self, state_, x, y, size=32):
        at = 4 * (y * size + x)
        return tuple(tray.paint(state_, size)[at:at + 4])

    def test_the_badge_has_the_colour_of_the_state(self):
        for state_, colour in tray.COLOURS.items():
            self.assertEqual(self.pixel(state_, 25, 21), (255, *colour), state_)
        self.assertEqual(self.pixel("unknown", 25, 25), (255, *tray.TILE), "a ring, not a disc")
        self.assertEqual(len({tray.paint(s, 22) for s in ("healthy", "degraded", "stale", "paused", "unknown")}), 5)
        self.assertEqual(set(control.RANK), {*tray.COLOURS, "unknown"})

    def test_sizes_and_corners(self):
        for size in (22, 32, 48):
            picture = tray.paint("healthy", size)
            self.assertEqual(len(picture), 4 * size * size)
            self.assertEqual(picture[0], 0, "see-through at the corner")
            self.assertEqual(picture[4 * (size // 2 * size + size // 2)], 255)

    def test_dot_is_a_png(self):
        data = tray.dot("degraded")
        self.assertEqual(data[:8], b"\x89PNG\r\n\x1a\n")
        at, found = 8, {}
        while at < len(data):
            length, kind = struct.unpack(">I4s", data[at:at + 8])
            body = data[at + 8:at + 8 + length]
            self.assertEqual(struct.unpack(">I", data[at + 8 + length:at + 12 + length])[0], zlib.crc32(kind + body))
            found[kind], at = body, at + 12 + length
        rows = zlib.decompress(found[b"IDAT"])
        self.assertEqual(len(rows), 16 * 65)
        self.assertEqual(tuple(rows[8 * 65 + 1 + 32:8 * 65 + 1 + 36]), (*tray.AMBER, 255))


class Files(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.home, self.calls, self.panel = Path(temporary.name).resolve(), [], False
        for patch in (mock.patch.dict(os.environ, {"HOME": str(self.home), "XDG_DATA_HOME": "", "XDG_CONFIG_HOME": "", "XDG_STATE_HOME": "", "LTFA_TEST_ROOT": ""}),
                      mock.patch.object(collector, "systemctl", lambda *a, **k: self.calls.append(a) or ""), mock.patch.object(tray, "_has_panel", lambda: self.panel)):
            patch.start()
            self.addCleanup(patch.stop)

    def test_a_first_install_and_upgrades(self):
        tray.install()
        unit, autostart, entry = tray.files()
        self.assertTrue(unit.exists() and autostart.exists() and entry.exists())
        self.assertIn("PartOf=graphical-session.target\n", unit.read_text())
        self.assertNotIn("[Install]", unit.read_text())
        self.assertIn(("try-restart", tray.UNIT), self.calls, "no desktop is open")
        autostart.write_text("[Desktop Entry]\nHidden=true\n")
        tray.install()
        self.assertIn("Hidden", autostart.read_text(), "turned off in the desktop's settings")
        autostart.unlink()
        tray.install()
        self.assertFalse(autostart.exists(), "removed there")
        tray.install(autostart=True)
        self.assertTrue(autostart.exists())
        tray.install(autostart=False)
        self.assertFalse(autostart.exists())

    def test_it_appears_at_once_in_an_open_desktop(self):
        self.panel = True
        tray.install()
        self.assertIn(("start", tray.UNIT), self.calls)
        self.calls.clear()
        tray.install()
        self.assertIn(("try-restart", tray.UNIT), self.calls, "one that was closed stays closed")
        tray.install(autostart=True)
        self.assertEqual(self.calls[-1], ("start", tray.UNIT))

    def test_without_the_icon_there_is_none_in_an_open_desktop(self):
        """Neither at a first install nor when somebody does not want it any more: one that runs goes at once."""
        self.panel = True
        for times in (1, 2):
            tray.install(autostart=False)
            self.assertEqual(self.calls[-1], ("stop", tray.UNIT), times)
            self.assertFalse([c for c in self.calls if c[0] in ("start", "try-restart")])
        self.calls.clear()
        tray.install()
        self.assertEqual(self.calls[-1], ("try-restart", tray.UNIT), "an upgrade does not bring it back")
        self.assertFalse(tray.files()[1].exists())

    def test_remove_leaves_nothing(self):
        tray.install()
        tray._remember({"name": "Run", "game": "", "seconds": 5, "delay": 1, "notes": "private"})
        self.assertNotIn("private", tray._memory_file().read_text())
        self.assertEqual(tray._remembered(), {"name": "Run", "game": "", "seconds": 5, "delay": 1})
        self.assertEqual(tray.remove(), [])
        self.assertFalse(any(f.exists() for f in tray.files()) or paths.state_dir().exists())
        self.assertEqual(tray.remove(), [])

    def test_a_damaged_memory(self):
        paths.state_dir().mkdir(parents=True)
        for text in ("", "[]", '{"name": 5, "seconds": "x", "delay": true}'):
            tray._memory_file().write_text(text)
            self.assertEqual(tray._remembered(), {})


# ---------------------------------------------------------------------- the tray in a process of its own, and the panel's stand-in

def run_tray() -> int:
    """The tray, with times from the environment, and a stand-in for its window: it notes what it is to show, and gives the next answer."""
    for name, value in json.loads(os.environ.get("LTFA_TIMES", "{}")).items():
        setattr(tray, name, value)
    tray.__file__ = str(Path(os.environ["HOME"]) / "window.py")
    return tray.main()


WINDOW = """import json, os, sys, time
home = os.environ["HOME"]
with open(home + "/windows", "a") as f:
    f.write(json.dumps(json.load(sys.stdin) | {"token": os.environ.get("XDG_ACTIVATION_TOKEN", "")}) + "\\n")
while os.path.exists(home + "/keep-open"):
    time.sleep(0.02)
try:
    answers = open(home + "/answers").read().splitlines()
except FileNotFoundError:
    answers = []
open(home + "/answers", "w").write("\\n".join(answers[1:]))
with open(home + "/closed", "a") as f:
    f.write("x")
print(answers[0] if answers else "null")
"""


class Panel:
    """What KDE's panel does: takes the icon, reads the menu once, keeps it by what the tray tells, and clicks."""

    WATCHER = """<node><interface name="org.kde.StatusNotifierWatcher"><method name="RegisterStatusNotifierItem"><arg type="s" direction="in"/></method>
        </interface></node>"""
    NOTICES = """<node><interface name="org.freedesktop.Notifications"><method name="Notify"><arg type="s" direction="in"/><arg type="u" direction="in"/>
        <arg type="s" direction="in"/><arg type="s" direction="in"/><arg type="s" direction="in"/><arg type="as" direction="in"/><arg type="a{sv}" direction="in"/>
        <arg type="i" direction="in"/><arg type="u" direction="out"/></method></interface></node>"""

    def __init__(self, bus: Bus):
        self.pc, self.bus = bus, bus.connect()
        self.item, self.items, self.children, self.notices, self.signals = "", {}, {}, [], []

        def called(connection, sender, path, interface, method, values, invocation):
            if method == "Notify":
                self.notices.append(values.unpack())
                invocation.return_value(GLib.Variant("(u)", (len(self.notices),)))
            else:
                self.item = values.unpack()[0]
                invocation.return_value(None)
        for path, xml in (("/StatusNotifierWatcher", self.WATCHER), ("/org/freedesktop/Notifications", self.NOTICES)):
            self.bus.register_object(path, Gio.DBusNodeInfo.new_for_xml(xml).interfaces[0], called, None, None)
        for path in (tray.MENU, tray.ITEM):
            self.bus.signal_subscribe(None, None, None, path, None, Gio.DBusSignalFlags.NONE, self.told)
        self.owned = [Gio.bus_own_name_on_connection(self.bus, tray.NOTIFICATIONS, 0, None, None)]
        self.appear()

    def appear(self):
        self.owned.append(Gio.bus_own_name_on_connection(self.bus, tray.WATCHER, 0, None, None))

    def leave(self):
        Gio.bus_unown_name(self.owned.pop())

    def told(self, connection, sender, path, interface, name, values):
        self.signals.append(name)
        if name == "ItemsPropertiesUpdated":
            changed, gone = values.unpack()
            for id_, properties in changed:
                self.items.setdefault(id_, {}).update(properties)
            assert not gone

    def ask(self, path, interface, method, signature="()", *values, then=lambda answer: None):
        """Signals are let in while it waits. then(answer) is called before the signals that came after it, so the order of the two is kept."""
        answers = []

        def done(bus, result):
            answers.append(bus.call_finish(result).unpack())
            then(answers[0])
        self.bus.call(self.item, path, interface, method, GLib.Variant(signature, values) if values else None, None, 0, 10000, None, done)
        assert self.pc.turn(lambda: answers)
        return answers[0]

    def read(self):
        def take(node):
            id_, properties, children = node
            self.items[id_], self.children[id_] = properties, [child[0] for child in children]
            for child in children:
                take(child)
        self.ask(tray.MENU, "com.canonical.dbusmenu", "GetLayout", "(iias)", 0, -1, [], then=lambda answer: take(answer[1]))

    def opens(self):
        """Somebody opens the menu."""
        if self.ask(tray.MENU, "com.canonical.dbusmenu", "AboutToShow", "(i)", 0)[0]:
            self.read()

    def texts(self, id_=0):
        """What can be seen, as menu() gives it."""
        out = []
        for child in self.children[id_]:
            p = self.items[child]
            if p.get("type") == "separator" or not p.get("visible", True):
                continue
            label = p["label"].replace("__", "_")
            out.append(label if p.get("enabled", True) else f"[{label}]")
            out += [f"{label} > {one}" for one in self.texts(child)] if self.children[child] else []
        return out

    def shows(self, text, seconds=10):
        if not self.pc.turn(lambda: text in self.texts(), seconds):
            raise AssertionError(f"{text!r} is not in {self.texts()}")

    def click(self, text):
        """An entry by its text, as a person finds it: one that is grey just now is waited for."""
        name = text.split(" > ")[-1]

        def there():
            return [i for i, p in self.items.items() if p.get("label", "").replace("__", "_") == name and p["visible"] and p["enabled"]]
        if not self.pc.turn(there):
            raise AssertionError(f"{text!r} cannot be clicked in {self.texts()}")
        id_ = there()[0]
        self.ask(tray.MENU, "com.canonical.dbusmenu", "Event", "(isvu)", id_, "clicked", GLib.Variant("i", 0), 0)

    def icon(self, name):
        return self.ask(tray.ITEM, "org.freedesktop.DBus.Properties", "Get", "(ss)", "org.kde.StatusNotifierItem", name)[0]

    def state(self):
        """The state whose picture the icon is now."""
        size, _, data = self.icon("IconPixmap")[0]
        return next((s for s in control.RANK if tray.paint(s, size) == bytes(data)), None)


@unittest.skipUnless(HAS_BUS, WHY)
class Live(unittest.TestCase):
    def start(self, panel=True, **times):
        """Without modules there are no benchmarks and exports. times: seconds for the constants of tray.py."""
        modules = times.pop("modules", False)
        with mock.patch.dict(os.environ, {"LTFA_FRESH": "0.2"}):
            self.bus = Bus(self, modules=modules, wait=0.3)
        self.home = self.bus.folder
        (self.home / "window.py").write_text(WINDOW)
        self.addCleanup(self.close_all)
        (self.home / "bin").mkdir()
        fake = self.home / "bin/systemd-run"
        fake.write_text('#!/bin/sh\nfor a; do printf "%s\\n" "$a"; done > "$HOME/started.new"; mv "$HOME/started.new" "$HOME/started"\n')
        fake.chmod(fake.stat().st_mode | stat.S_IXUSR)
        self.env = self.bus.env | {"PATH": f"{self.home}/bin:/usr/bin:/bin", "LTFA_TIMES": json.dumps(times)}
        self.panel = Panel(self.bus) if panel else None
        self.run_tray()
        if panel:
            self.assertTrue(self.bus.turn(lambda: self.panel.item), (self.home / "journal").read_text())
            self.panel.read()

    def run_tray(self):
        self.tray = subprocess.Popen([sys.executable, "-B", __file__, "--tray"], env=self.env, stderr=self.bus.journal)
        self.addCleanup(self.tray.wait)
        self.addCleanup(self.tray.kill)

    def windows(self):
        file = self.home / "windows"
        return [json.loads(line) for line in file.read_text().splitlines()] if file.exists() else []

    def window(self, number=1):
        self.assertTrue(self.bus.turn(lambda: len(self.windows()) >= number), self.windows())
        return self.windows()[number - 1]

    def answer(self, *answers):
        (self.home / "answers").write_text("\n".join(map(json.dumps, answers)))

    def started(self):
        self.assertTrue(self.bus.turn(lambda: (self.home / "started").exists()))
        return (self.home / "started").read_text().splitlines()

    def test_the_menu_as_a_panel_reads_it(self):
        self.start()
        self.panel.shows("[InfluxDB: healthy - writing]")
        shown = self.panel.texts()
        self.assertEqual(shown[1:], ["[Collector: healthy - running]", "[Sensors: healthy - 2 readings]", "[InfluxDB: healthy - writing]", "Open dashboard",
                                     "Pause collection", "Check for updates", "Settings...", "Rescan hardware...", "Exit"])
        kept = {k: dict(v) for k, v in self.panel.items.items()}
        self.panel.read()
        self.assertEqual(self.panel.items, kept, "what it told is what it has")
        self.assertEqual(bytes(self.panel.items[Id.COLLECTOR]["icon-data"]), tray.dot("healthy"))

    def test_the_icon(self):
        self.start()
        self.panel.shows("[InfluxDB: healthy - writing]")
        self.assertEqual({n: self.panel.icon(n) for n in ("Id", "Title", "Status", "Menu", "ItemIsMenu", "IconName")},
                         {"Id": "ltfa", "Title": "LTFA", "Status": "Active", "Menu": tray.MENU, "ItemIsMenu": True, "IconName": ""})
        self.assertEqual(self.panel.state(), "healthy")
        self.assertEqual(self.panel.icon("ToolTip")[2:], ("LTFA", "Collector: healthy<br>Sensors: healthy<br>InfluxDB: healthy"))
        everything = self.panel.ask(tray.ITEM, "org.freedesktop.DBus.Properties", "GetAll", "(s)", "org.kde.StatusNotifierItem")[0]
        self.assertEqual(len(everything), 15)

    def test_pause_and_resume(self):
        self.start()
        self.panel.shows("Pause collection")
        self.hold()
        self.panel.click("Pause collection")
        self.panel.shows("[Pausing...]")
        self.go_on()
        self.panel.shows("Resume collection")
        self.assertEqual(self.panel.state(), "paused")
        self.panel.click("Resume collection")
        self.panel.shows("Pause collection")
        self.assertEqual(self.panel.state(), "healthy")
        self.assertEqual([c for c in self.bus.calls() if c != "status"], ["paused", "working"])
        self.assertEqual((self.windows(), self.panel.notices), ([], []))

    def test_resume_when_it_runs_although_it_is_paused(self):
        self.start(EVERY=1)
        self.bus.set_status(got("paused"))
        self.panel.shows("Resume collection")
        self.assertEqual(self.panel.state(), "degraded")
        self.panel.click("Resume collection")
        self.panel.shows("Pause collection")
        self.assertEqual([c for c in self.bus.calls() if c != "status"], ["working"])

    def test_servers_that_do_not_answer_hide_no_pause_and_no_benchmark(self):
        self.start(modules=True)
        self.panel.shows("[InfluxDB: healthy - writing]")
        (self.home / "hang").touch()
        self.hold()
        self.panel.click("Pause collection")
        self.panel.shows("[Pausing...]")
        self.go_on()
        self.panel.shows("Resume collection")
        self.panel.shows("[Collector: paused - until you resume it, also after a restart]")
        self.assertEqual(self.panel.state(), "paused")
        self.panel.click("Resume collection")
        self.panel.shows("[InfluxDB: checking...]")
        self.assertEqual((self.panel.state(), self.panel.notices), ("unknown", []))
        self.answer({"name": "Run", "game": "", "seconds": 0, "delay": 0, "notes": ""})
        self.panel.click("Start benchmark...")
        self.assertTrue(self.stop_entry().startswith("Stop benchmark: Run"))
        (self.home / "hang").unlink()
        self.panel.shows("[InfluxDB: healthy - writing]")
        self.assertEqual(self.panel.state(), "healthy")

    def hold(self):
        """No action of the service ends from now on."""
        (self.home / "hold").touch()

    def go_on(self):
        (self.home / "hold").unlink()

    def stop_entry(self):
        """The entry that stops the benchmark, with its time. It is waited for."""
        found = []
        self.assertTrue(self.bus.turn(lambda: found.extend(t for t in self.panel.texts() if t.startswith("Stop benchmark")) or found), self.panel.texts())
        return found[0]

    def closed(self, number):
        """So many windows have taken their answer. The tray hears of it a little later."""
        file = self.home / "closed"
        self.assertTrue(self.bus.turn(lambda: not number or file.exists() and len(file.read_text()) >= number))

    def close_all(self):
        """They write in the folder of this test, which is deleted at its end."""
        (self.home / "keep-open").unlink(missing_ok=True)
        self.closed(len(self.windows()))

    def click_for_window(self, text, number):
        """Click until it is there: while the one before is not quite gone, a click does nothing."""
        for _ in range(20):
            self.panel.click(text)
            if self.bus.turn(lambda: len(self.windows()) >= number, 1):
                break
        return self.window(number)

    def test_a_pause_from_the_command_is_seen_when_the_menu_opens(self):
        self.start(OLD=0)
        self.panel.shows("Pause collection")
        self.bus.set_status(got("paused", collector="inactive"))
        time.sleep(0.3)
        self.panel.opens()
        self.panel.shows("Resume collection")

    def test_rescan_asks_first(self):
        self.start()
        self.panel.shows("Rescan hardware...")
        self.panel.click("Rescan hardware...")
        self.assertIn("Collection is not interrupted.", self.window()["text"])
        self.closed(1)
        time.sleep(0.3)
        self.assertNotIn("rescan", self.bus.calls(), "the window was closed")
        self.answer({})
        self.hold()
        self.click_for_window("Rescan hardware...", 2)
        self.panel.shows("[Rescanning hardware: Read the sensors...]")
        self.go_on()
        self.assertTrue(self.bus.turn(lambda: self.panel.notices))
        self.assertEqual(self.panel.notices[0][3:5], ("LTFA", "The hardware was read again, and the dashboards are new."))

    def test_open_dashboard(self):
        self.start()
        self.panel.shows("Open dashboard")
        self.panel.ask(tray.ITEM, "org.kde.StatusNotifierItem", "ProvideXdgActivationToken", "(s)", "a-token")
        self.panel.click("Open dashboard")
        said = self.started()
        self.assertEqual(said[-3:], ["--", "xdg-open", LINK])
        self.assertIn("--setenv=XDG_ACTIVATION_TOKEN=a-token", said)

    def test_updates(self):
        self.start()
        self.panel.shows("Check for updates")
        self.panel.click("Check for updates")
        self.assertEqual((self.window()["heading"], self.window()["problem"]), ("Could not check for updates", "Cannot reach GitHub."))
        self.closed(1)
        (self.home / "update").write_text("999.3.0")
        self.answer({}, {})
        self.assertEqual(self.click_for_window("Check for updates", 2)["heading"], "Version 999.3.0 is available")
        self.assertEqual(self.started()[-1], "https://github.com/Berman510/wintelefluxana/releases/tag/v999.3.0")

    def test_an_answer_about_updates_while_the_last_one_is_open(self):
        """The open window goes on showing the old answer. The new one comes as a notification, for the menu's entry and for a click on a notice."""
        self.start()
        (self.home / "keep-open").touch()
        self.panel.shows("Check for updates")
        self.panel.click("Check for updates")
        self.assertEqual(self.window()["heading"], "Could not check for updates")
        self.panel.click("Check for updates")
        self.assertTrue(self.bus.turn(lambda: self.panel.notices))
        self.assertEqual(self.panel.notices[0][4], "Could not check for updates Cannot reach GitHub.")
        (self.home / "update").write_text("999.3.0")
        self.panel.click("Check for updates")
        self.assertTrue(self.bus.turn(lambda: len(self.panel.notices) == 2))
        self.assertTrue(self.panel.notices[1][4].startswith("Version 999.3.0 is available Installed version:"))
        self.assertEqual(len(self.windows()), 1)

    def test_a_click_on_the_notice_while_an_older_answer_is_open(self):
        self.start(SETTLED=0, EVERY=1)
        (self.home / "update").write_text("999.3.0")
        self.assertTrue(self.bus.turn(lambda: self.panel.notices))
        (self.home / "keep-open").touch()
        for number in (1, 2):                           # the first click opens the window, and the second one finds it open
            self.panel.bus.emit_signal(None, "/org/freedesktop/Notifications", tray.NOTIFICATIONS, "ActionInvoked", GLib.Variant("(us)", (1, "default")))
            self.assertTrue(self.bus.turn(lambda number=number: len(self.windows()) + len(self.panel.notices) == 1 + number), number)
            self.panel.shows("Check for updates")
        self.assertEqual(len(self.windows()), 1)
        self.assertTrue(self.panel.notices[1][4].startswith("Version 999.3.0 is available Installed version:"))

    def test_an_update_is_said_once(self):
        self.start(SETTLED=0, EVERY=1)
        (self.home / "update").write_text("999.3.0")
        self.assertTrue(self.bus.turn(lambda: self.panel.notices))
        self.assertIn("Version 999.3.0 is available.", self.panel.notices[0][4])
        self.assertEqual(self.panel.notices[0][5], ["default", "Open"])
        self.bus.turn(lambda: False, 2.5)
        self.assertEqual(len(self.panel.notices), 1)
        self.panel.bus.emit_signal(None, "/org/freedesktop/Notifications", tray.NOTIFICATIONS, "ActionInvoked", GLib.Variant("(us)", (1, "default")))
        self.assertEqual(self.window()["heading"], "Version 999.3.0 is available")

    def test_what_has_gone_bad_is_said_after_a_second_look(self):
        self.start(EVERY=1, SECOND_LOOK=4)
        self.panel.shows("[Collector: healthy - running]")
        self.bus.set_status(got("problem", collector="failed"))
        self.panel.shows("[Collector: unavailable - service failed]", 15)
        self.bus.turn(lambda: False, 2)                 # it looks in between, as the menu opens or the minute is over
        self.assertEqual(self.panel.notices, [])
        self.assertTrue(self.bus.turn(lambda: self.panel.notices))
        self.assertEqual(self.panel.notices[0][4], "Collection needs attention: service failed")
        self.bus.turn(lambda: False, 3)
        self.assertEqual(len(self.panel.notices), 1)

    def test_benchmark(self):
        self.start(modules=True)
        self.panel.shows("Start benchmark...")
        broken = {"name": "", "game": "detect AUTOMATICALLY", "seconds": 0, "delay": 0, "notes": ""}
        self.answer(broken, broken | {"name": "A_B & <i>"})
        self.panel.click("Start benchmark...")
        self.assertEqual(self.window(2)["problem"], "Give the benchmark a name.")
        first = {row["name"]: row["value"] for row in self.window(1)["rows"]}
        self.assertEqual(first, {"name": "Benchmark", "game": "Detect automatically", "seconds": 0, "delay": 10, "notes": ""})
        self.assertEqual(self.window(1)["rows"][1]["options"], ["Detect automatically", "Game"])
        self.assertTrue(self.stop_entry().startswith("Stop benchmark: A_B & <i> (0:0"))
        self.assertIn("A__B", self.panel.items[Id.BENCHMARK]["label"], "a single one would mark a key")
        self.assertEqual(self.panel.icon("ToolTip")[2], "LTFA: benchmark running")
        self.panel.click("Pause collection")
        self.assertIn("A benchmark is running (A_B & <i>): stop it", self.window(3)["problem"])
        time.sleep(1.1)
        self.panel.opens()
        self.panel.click(self.stop_entry())
        self.assertTrue(self.bus.turn(lambda: self.panel.notices))
        self.assertEqual(self.panel.notices[0][3:5], ("LTFA benchmark", "completed: A_B &amp; &lt;i&gt; - 100 fps average"))
        self.panel.shows("Change the game of the last benchmark...")
        self.answer({"program": "Launcher"})
        self.panel.click("Change the game of the last benchmark...")
        self.assertTrue(self.bus.turn(lambda: len(self.panel.notices) == 2))
        self.assertIn("30 fps average (Launcher)", self.panel.notices[1][4])
        self.panel.click("Start benchmark...")
        self.assertEqual(self.window(5)["rows"][0]["value"], "A_B & <i>", "the same name again")

    def test_export(self):
        self.start(modules=True)
        self.panel.shows("Export diagnostics > Last 30 minutes...")
        self.answer({"privacy": "shareable"}, {})
        self.panel.click("Export diagnostics > Last 30 minutes...")
        self.assertEqual(self.window(2)["ok"], "Open exports folder")
        self.assertEqual(self.window(2)["text"], "The export is saved: ~/exports/1800-shareable.zip\nCut short by a limit: wtf_sensor.")
        self.assertEqual(self.started()[-2:], ["xdg-open", str(self.home / "exports")])
        now = int(time.time())
        self.closed(2)
        self.answer({"start": now, "end": now - 5, "privacy": "full"})
        self.click_for_window("Export diagnostics > Custom range...", 3)
        self.assertEqual(self.window(4)["problem"], "The end of the window must be after its start.")

    def test_a_second_click_opens_no_second_window(self):
        self.start()
        (self.home / "keep-open").touch()
        self.panel.shows("Rescan hardware...")
        for _ in range(3):
            self.panel.click("Rescan hardware...")
        self.window()
        self.bus.turn(lambda: False, 0.5)
        self.assertEqual(len(self.windows()), 1)
        (self.home / "keep-open").unlink()

    def test_what_ends_while_a_window_is_open_is_said_as_a_notification(self):
        self.start(modules=True)
        self.panel.shows("Start benchmark...")
        broken = {"name": "broken", "game": "", "seconds": 0, "delay": 0, "notes": ""}
        now = int(time.time())
        self.bus.call("StartBenchmark", "(ssuus)", *broken.values())
        self.assertEqual(self.window(1)["heading"], "The benchmark did not complete")
        self.closed(1)
        (self.home / "keep-open").touch()               # from now on nobody closes a window
        for number in (1, 2):
            self.assertTrue(self.bus.turn(lambda: "benchmark" not in self.bus.call("Status")["actions"]))
            self.bus.call("StartBenchmark", "(ssuus)", *broken.values())
            self.assertTrue(self.bus.turn(lambda number=number: len(self.windows()) + len(self.panel.notices) == 1 + number), number)
        self.assertEqual(self.panel.notices[-1][3:5], ("LTFA", "The benchmark did not complete No frames were recorded."))
        before = len(self.windows()), len(self.panel.notices)
        for number, seconds in ((1, 600), (2, 1200)):
            self.assertTrue(self.bus.turn(lambda: "export" not in self.bus.call("Status")["actions"]))
            self.bus.call("Export", "(xxb)", now - seconds, now, False)
            self.assertTrue(self.bus.turn(lambda number=number: len(self.windows()) + len(self.panel.notices) == sum(before) + number), number)
        self.assertEqual(self.panel.notices[-1][4], "Export diagnostics The export is saved: ~/exports/1200-shareable.zip\nCut short by a limit: wtf_sensor.")
        (self.home / "keep-open").unlink()

    def test_without_a_window_there_is_at_least_the_text(self):
        self.start()
        (self.home / "window.py").write_text("raise SystemExit('no GTK')")
        self.panel.shows("Rescan hardware...")
        self.panel.click("Rescan hardware...")
        self.assertTrue(self.bus.turn(lambda: self.panel.notices))
        self.assertIn("Rescan hardware Scans this PC", self.panel.notices[0][4])
        self.assertNotIn("rescan", self.bus.calls())

    def test_the_service_ends_and_comes_back(self):
        self.start(EVERY=1)
        self.panel.shows("[InfluxDB: healthy - writing]")
        old = self.bus.kill()
        self.assertTrue(self.bus.turn(lambda: self.bus.pid() not in (0, old)), "the next look starts it again")
        self.panel.shows("[InfluxDB: healthy - writing]")
        # One that cannot be started any more: nothing is shown as if it were known.
        service = Path(self.bus.env["XDG_DATA_HOME"]) / f"dbus-1/services/{control.BUS_NAME}.service"
        service.write_text(f"[D-BUS Service]\nName={control.BUS_NAME}\nExec=/bin/false\n")
        self.bus.ask("org.freedesktop.DBus", "/", "org.freedesktop.DBus", "ReloadConfig")
        self.bus.kill()
        self.panel.shows("[InfluxDB: unknown]", 20)
        self.assertEqual(self.panel.state(), "unknown")
        self.assertIn("Recording goes on without it", self.panel.icon("ToolTip")[3])

    def test_the_panel_is_started_again(self):
        self.start(EVERY=1)
        self.panel.shows("[InfluxDB: healthy - writing]")
        self.panel.leave()
        self.bus.turn(lambda: False, 0.3)
        looks = len(self.bus.calls())
        self.bus.turn(lambda: False, 2)
        self.assertEqual(len(self.bus.calls()), looks, "nobody sees it, so nothing is asked")
        self.panel.item = ""
        self.panel.appear()
        self.assertTrue(self.bus.turn(lambda: self.panel.item))

    def test_without_a_panel_it_waits_and_asks_nothing(self):
        self.start(panel=False, EVERY=1)
        self.assertTrue(self.bus.turn(lambda: self.bus.owner(tray.OWN_NAME)))
        self.bus.turn(lambda: False, 2)
        self.assertEqual(self.bus.calls(), [])
        self.assertIsNone(self.tray.poll())

    def test_exit_and_one_at_a_time(self):
        self.start()
        self.panel.shows("Exit")
        first = self.tray
        self.run_tray()
        self.assertEqual(self.tray.wait(10), 0)
        self.assertIsNone(first.poll())
        self.panel.click("Exit")
        self.assertEqual(first.wait(10), 0)
        self.assertEqual([c for c in self.bus.calls() if c != "status"], [], "the collection goes on")

    def test_odd_calls_of_a_panel(self):
        self.start()
        self.panel.shows("Pause collection")
        ask = lambda *a: self.panel.ask(tray.MENU, "com.canonical.dbusmenu", *a)      # noqa: E731
        _, (id_, properties, children) = ask("GetLayout", "(iias)", 0, 0, ["label"])
        self.assertEqual((id_, children), (0, []))
        _, (_, _, children) = ask("GetLayout", "(iias)", 0, 1, ["label"])
        self.assertEqual(children[0][1], {"label": self.panel.items[Id.TITLE]["label"]})
        self.assertEqual([i for i, _ in ask("GetGroupProperties", "(aias)", [int(Id.EXIT), 4711], ["label"])[0]], [Id.EXIT])
        self.assertEqual(ask("GetProperty", "(is)", int(Id.EXIT), "label"), ("Exit",))
        self.assertEqual(ask("AboutToShowGroup", "(ai)", [0, 4711])[1], [4711])
        nothing = GLib.Variant("i", 0)
        self.assertEqual(ask("EventGroup", "(a(isvu))", [(int(Id.EXIT), "hovered", nothing, 0), (4711, "clicked", nothing, 0)]), ([4711],))
        for id_, event in ((Id.EXIT, "hovered"), (Id.ROOT, "opened"), (Id.COLLECTOR, "clicked"), (Id.BENCHMARK, "clicked"), (Id.LAST_30, "clicked"), (90, "clicked"), (4711, "clicked")):
            ask("Event", "(isvu)", int(id_), event, nothing, 0)
        for method, values in (("GetLayout", ("(iias)", 4711, -1, [])), ("GetProperty", ("(is)", int(Id.EXIT), "nothing"))):
            with self.assertRaises(GLib.Error):
                self.bus.bus.call_sync(self.panel.item, tray.MENU, "com.canonical.dbusmenu", method, GLib.Variant(values[0], values[1:]), None, 0, 5000, None)
        self.bus.turn(lambda: False, 0.5)
        self.assertIsNone(self.tray.poll())
        self.assertEqual(self.windows(), [])
        self.assertNotIn("Traceback", (self.home / "journal").read_text())


def print_menus() -> None:
    """Every state as Markdown: its icon and the entries that can be seen, grey ones in brackets."""
    for name, s in STATES.items():
        print(f"| {name} | {tray.overall(s['status'], s.get('error', ''))} | {'<br>'.join(menu(view(s['status'], s.get('error', ''), 1272)))} |")


if __name__ == "__main__":
    if sys.argv[1:] == ["--tray"]:
        sys.exit(run_tray())
    if sys.argv[1:] == ["--menus"]:
        print_menus()
        sys.exit()
    unittest.main()
