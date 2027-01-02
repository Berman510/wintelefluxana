"""Control: the state of an install and what can be done with it, in one place for the tray, the side menu and the command.

Control holds the rules (docs/tray.md) and runs an action in a thread of its own, so it goes on when a menu closes. main() is the
user service ltfa-control on the session's D-Bus. Recording does not depend on it: nothing starts or stops with this service.

WHEN IT RUNS. The first call starts it, by D-Bus. It polls nothing: every look at the PC is the answer to somebody's call, and callers
within FRESH seconds share one. After IDLE seconds without a call it ends, unless an action runs.

WHAT STATUS() MAY SAY. InfluxDB and Grafana can take 10 seconds each to answer, or not to. So a look goes on in a thread, and:
1. Status() waits for it no longer than WAIT. What runs, the benchmarks and the last result are always those of now.
2. What the look has not found out yet is named in 'checking', and Changed follows when it has. Until then it is what the last look
   found, or unknown ('checking...') when there is none that still counts.
3. A look counts only while no action has ended since it began. So nothing from before an action is shown as the state after it.
4. What this PC says by itself (paused, the collector's state) comes first. When it is another than in the last look, that one does not
   count either: the command, or a person with systemctl, has done something. Only within FRESH seconds can that go unnoticed, also while
   a look waits for servers: then it is read again, and a look that began with something else is given up.

THE INTERFACE, io.github.berman510.Ltfa1. What is a structure is one text of JSON.
  Status() -> s             status() below
  Live() -> s               live(): the game, its frame rate, temperatures and power, read now
  Links() -> s              links(): what the tray opens. For the tray only: the one answer with addresses in it
  Pause() Resume() Rescan() StartBenchmark(name, game, seconds, delay, notes) StopBenchmark(cancel) ChooseGame(benchmark, program)
  Export(start, end, full)  times in seconds since 1970
                            These return as soon as the action has begun, or fail with the error .Refused and a sentence for people.
  CheckForUpdates() -> s    asks GitHub, up to 15 seconds: an updates.Answer
  Changed()                 a signal: Status() is another one now
  Finished(action, good, text)      a signal: an action has ended; text is for people

Every program of the signed-in user can call this. So it offers only what that user's programs can do anyway, tells no password, token
or server address (Links: the addresses to open, which hold no sign-in), and a text from a caller is only ever a name, a note or a
number: never a command, a path or an address. The side menu, whose channel others can read, gets all it shows from Status() and Live(),
and uses neither Links() nor Export() with full.

BENCHMARKS AND EXPORTS are the modules benchmark.py and export.py. Without them Status() says so, and menus leave their entries out. This
is all that is used of them (Benchmarks and Exports below); what they raise as `Error` is a sentence for people.
"""
import contextlib
import importlib
import json
import os
import re
import subprocess
import sys
import threading
import time
import traceback
import unicodedata
from collections.abc import Callable, Sequence
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field, replace
from pathlib import Path
from typing import Any, Protocol
from urllib.parse import urlsplit

if __name__ == "__main__":              # as the service, see unit(): python3 -IB <folder>/ltfa/control.py
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
    from ltfa.control import main
    os._exit(main())                    # not sys.exit, which would wait for a call that GitHub does not answer

from . import collect, collector, dashboards, paths, program, rootpart, setup, sidemenu, updates
from . import settings as store
from .settings import LOCAL, Settings, write_file

__all__ = ["BUS_NAME", "OBJECT", "UNIT", "Control", "Refused", "Stop", "Benchmarks", "Exports", "pause", "install", "remove", "files", "unit",
           "environment", "safe_url", "main"]

BUS_NAME = INTERFACE = "io.github.berman510.Ltfa1"
OBJECT = "/io/github/berman510/Ltfa1"
UNIT = "ltfa-control.service"
FRESH = 5                   # seconds that a look at the PC counts as now
WAIT = 0.3                  # seconds that Status() waits for a look: servers nearby have answered by then, and nothing has to be told twice
IDLE = 600                  # seconds without a call after which the service ends
STARTING = setup.FRESH      # seconds after the collector's start in which it is no problem that no values are there yet
ASK_AGAIN = 3600            # seconds until GitHub is asked again when it did not answer
# In the order of how bad they are, as in Tray.psm1. unknown: not known yet, never "fine".
RANK = {"healthy": 0, "paused": 0, "unknown": 2, "degraded": 3, "stale": 4, "unavailable": 5}
DOING = {"pause": "pausing the collection", "resume": "resuming the collection", "rescan": "rescanning the hardware",
         "benchmark": "running a benchmark", "export": "exporting diagnostics"}
LINES = ("collector", "sensors", "influxdb")
# What a look finds out, by its name in Status(). 'dashboard' is case_display and pc too.
CHECKED = ("paused", *LINES, "missing", "problems", "dashboard")


class Refused(Exception):
    """What was asked for is not possible now. The message is for people."""


class Stop(threading.Event):
    """Set to end a benchmark. cancelled, set before that: it is kept, marked aborted."""
    cancelled = False


class Benchmarks(Protocol):
    """What control uses of benchmark.py."""
    Error: type[Exception]

    def state(self) -> dict:
        """Quick, from files. running: None, or {id, name, started, ending, interrupted, open_because}: seconds since 1970, later than now
        while it waits; ending when its recording is over and its result is being worked out; interrupted when nothing records it any
        more, and then why it is still open: 'restart' (of the PC, or of the process that
        ran it), 'influxdb' (its result needs an answer from there) or 'not begun' (cut short while it waited for its start: nothing was
        recorded). last: None, or {id, name, programs}, where programs are those that drew frames: [{name, frames, seconds, fps, used}],
        used for the one the result is about."""

    def run(self, request: dict, stop: Stop, report: Callable[[str], None]) -> str:
        """One whole benchmark: waits request['delay'] seconds, measures until request['seconds'] are over (0: until stop is set),
        and stores the result. request: name, game ('' to find it), seconds, delay, notes. Returns the line with the result.
        report: called when state() is another one, as soon as it has the new one in running, with what it is doing, in some words;
        they begin with 'working out' when nothing is measured any more."""

    def stop(self, cancel: bool) -> bool:
        """End one that another process runs (the command). False when none does. Raises Error when it has ended by then."""

    def finish(self, cancel: bool) -> str:
        """Close the one that was cut short, marked interrupted, or aborted with cancel. Returns its line."""

    def choose(self, benchmark: str, program: str) -> str:
        """Work out the result of a finished one again, for another of its programs. Returns its line."""


class Export(Protocol):
    def text(self) -> str:
        """For people: the name of the file, what a limit cut short and what was not exported."""


class Exports(Protocol):
    """What control and the tray use of export.py."""
    Error: type[Exception]

    def run(self, start: float, end: float, full: bool, report: Callable[[str], None]) -> Export:
        """Save the ZIP of this time in folder(). report: called with what it is doing, in some words."""

    def folder(self) -> Path:
        """Where the finished ZIPs are. It may not be there yet."""

    def parse_time(self, text: str) -> float:
        """'30 minutes ago', 'yesterday at 10pm': seconds since 1970. Raises ValueError with a sentence."""


def part(name: str) -> Any:
    """A module of this package that a version can be without, or None. One that is broken counts as missing, and the journal says why."""
    try:
        return importlib.import_module(f"ltfa.{name}")
    except ModuleNotFoundError as error:
        if error.name != f"ltfa.{name}":
            traceback.print_exc()
    except Exception:
        traceback.print_exc()
    return None


# ---------------------------------------------------------------------- what the state is made of

def _line(state: str, detail: str) -> dict[str, str]:
    return {"state": state, "detail": detail}


def not_installed() -> str:
    return f"LTFA is not installed. Run {paths.command_name()} setup."


def _hosts() -> list[str]:
    """The names or addresses of this install's servers."""
    with contextlib.suppress(OSError, ValueError, store.SettingsError):
        if settings := store.load_settings():
            return [host for url in (settings.influx_url, settings.grafana_url) if (host := urlsplit(url).hostname)]
    return []


def plain(text: str, hosts: Sequence[str] = ()) -> str:
    """A message without the addresses of servers, for menus that others may see. hosts: names that can be in it by themselves, as in the
    error about a certificate. IPv4 addresses are never left in it."""
    text = re.sub(r"(?:(?: at)? )?[a-z][a-z0-9+]*://[^\s,;)]*[^\s,;).:]", "", text)
    text = "\n".join(" ".join(line.split()) for line in text.splitlines())
    for host in hosts:
        # Not inside a longer name or a path. InfluxDB is the program, and influxdb may be the PC it is on.
        text = re.sub(rf"(?<![\w./-]){re.escape(host)}(?::\d+)?(?![\w-]|\.\w)", lambda m: m[0] if m[0] in ("InfluxDB", "Grafana") else "the server", text,
                      flags=re.IGNORECASE)
    return re.sub(r"(?<![\d.])\d{1,3}(?:\.\d{1,3}){3}(?::\d+)?(?!\d)", "the server", text)


def _first(text: str) -> str:
    """Its first sentence, to go on a line: 'Cannot reach InfluxDB (...). Check ...' becomes 'cannot reach InfluxDB (...)'."""
    sentence = re.split(r"\.(?:\s|$)", plain(text), maxsplit=1)[0].rstrip(".")
    return sentence[:1].lower() + sentence[1:]


def lines(got: dict, readings: int = 0, errors: int = 0, running_for: float | None = None, fails: bool = False,
          going: str = "") -> dict[str, dict[str, str]]:
    """
    The three lines of the menus, from setup.status(). readings and errors: of a look at the sensors now. running_for: seconds since
    the collector's start, None when that is not known. fails: it ends right after each start. going: 'pause' or 'resume' while that is
    under way: each turns the service off or on first, and then stops or starts it. The words are those of the Windows tray.
    While got['influxdb'] is None, which is before it has answered, the lines that depend on it are left out.
    """
    paused, state, influx = got["state"] == "paused", got["collector"], got["influxdb"]
    running = state == "active"
    if paused and state not in ("active", "activating"):
        return {"collector": _line("paused", "until you resume it, also after a restart"), "sensors": _line("paused", "not read while paused"),
                "influxdb": _line("paused", "stopped with the collector" if got["mode"] == LOCAL else "not written while paused")}
    asked = influx is not None and not (paused and got["mode"] == LOCAL)        # setup.status() does not ask one that a pause has stopped
    age, error = (influx["newest_value_seconds"], influx["error"]) if asked else (None, "")
    early = running and running_for is not None and running_for < STARTING
    old = running and not error and (age is None or age > setup.FRESH)

    if paused and going == "pause":
        collector_ = _line("unknown", "stopping")
    elif paused:        # started by hand, or a pause that could not stop it
        collector_ = _line("degraded", f"{'running' if running else 'starting'} although paused: resume it, or run {paths.command_name()} pause")
    elif fails:
        collector_ = _line("unavailable", "service failed, and is started again and again (journalctl --user -u ltfa-telegraf)")
    elif state == "activating" or going == "resume" and state in ("inactive", "failed"):
        collector_ = _line("unknown", "service starting")
    elif not running:
        collector_ = _line("unavailable", f"service {state}") if state else _line("unknown", "the service manager does not answer")
    elif old and not early:
        collector_ = _line("stale", "running, but its last value is " + (f"{age} s old" if age is not None else "not in the database"))
    else:
        collector_ = _line("unknown", "running; no values yet") if old else _line("healthy", "running")

    if not running:
        sensors = _line("unknown", "no current collector status")
    elif not readings:
        sensors = _line("degraded", "no readings: this PC's sensors could not be read")
    elif errors:
        sensors = _line("degraded", f"readings arriving, with {errors} error{'s' if errors != 1 else ''} (journalctl --user -u ltfa-telegraf)")
    else:
        sensors = _line("healthy", f"{readings} readings")

    found = {"collector": collector_, "sensors": sensors}
    if influx is None:
        return found if paused or not running else {"sensors": sensors}
    if not asked:
        influxdb = _line("unknown", "not looked at while paused")
    elif error and error in got["problems"]:
        influxdb = _line("degraded", _first(error) + ("; data is kept in the buffer" if running else ""))
    elif error:
        influxdb = _line("unknown", "answers, but no sign-in here can read whether values arrive")
    elif old:
        influxdb = _line("unknown", "answers; no values yet" if early else "answers, but no new values arrive")
    else:
        influxdb = _line("healthy", "writing") if running else _line("unknown", "nothing is written while the collector is not running")
    return {**found, "influxdb": influxdb}


def can_be_a_program(name: str) -> bool:
    """What a file can be called: the rule of benchmark.py for the names that it offers. Such a name is compared, and never started."""
    return re.fullmatch(r'[^"\\/:*?<>|]{1,128}', name) is not None and not any(unicodedata.category(c) in ("Cc", "Cf") for c in name)


def safe_url(url: str) -> bool:
    """Whether the tray may open it: http or https, with a server and without a sign-in in it."""
    try:
        parts = urlsplit(url)
        return parts.scheme in ("http", "https") and bool(parts.hostname) and "@" not in parts.netloc and all("!" <= c <= "~" for c in url)
    except ValueError:
        return False


def _case_display(settings: Settings) -> str:
    """Its address in the same Grafana, from the file of the dashboard that was sent. A setup that did not make one leaves no such file."""
    try:
        uid = json.loads((paths.data_dir() / "dashboards" / dashboards.FILES["Case"]).read_text(encoding="utf-8-sig"))["uid"]
    except (OSError, ValueError, LookupError, TypeError):
        return ""
    root, found, _ = settings.link.rpartition("/d/")
    return f"{root}/d/{uid}?kiosk&autofitpanels" if found and isinstance(uid, str) and re.fullmatch(r"[\w-]{1,40}", uid, re.ASCII) else ""


def _uptime() -> float | None:
    """Seconds since the collector started. The time the PC slept does not count: no value can come then."""
    began = collector.systemctl("show", "--property=ActiveEnterTimestampMonotonic", "--value", collector.UNIT, check=False).strip()
    return time.monotonic() - int(began) / 1e6 if began.isdecimal() and int(began) else None


def _fails() -> bool:
    """The collector ended, and systemd waits to start it again."""
    return collector.systemctl("show", "--property=SubState", "--value", collector.UNIT, check=False).strip() == "auto-restart"


def _facts() -> tuple[bool, str]:
    """Whether collection is paused, and the collector's state: what setup.status() begins with."""
    return collector.paused(), collector.state()


def _here(settings: Settings, paused: bool, state: str) -> dict:
    """What setup.status() says that takes no server. influxdb: None, for not known yet."""
    pc = store.load_pc()
    missing = [] if paused else collector.missing(rootpart.installed_version() is not None)
    return {"state": "paused" if paused else "working", "mode": settings.mode, "pc": pc.name if pc else "", "collector": state, "influxdb": None,
            "link": settings.link, "missing": [{"what": m.what, "why": m.why} for m in missing]}


def _cut_off() -> bool:
    """A setup that did not get to its end, and not one that runs now."""
    if not setup._note_file().exists():
        return False
    return not setup.busy() and setup._note_file().exists()


# ---------------------------------------------------------------------- the state, the rules and the actions

@dataclass
class _Look:
    """One look at the PC and its servers, in a thread of its own."""
    ended: int                          # how many actions had ended when it began. It counts only while there are no more
    seen: dict                          # what Status() says of it; 'checking' in it: what it has not found out yet
    facts: tuple[bool, str] | None      # _facts() that seen belongs to, None: seen is made up of nothing
    at: float = field(default_factory=time.monotonic)       # when this PC's own state was read, which it is once more at its end
    done: threading.Event = field(default_factory=threading.Event)
    over: bool = False                  # that state is another by now: the look counts no more


class Control:
    """
    changed() is called when status() is another one, finished(action, good, text) when an action has ended, both from any thread.
    check_for_updates() can take seconds; the others return at once or raise Refused.
    """

    def __init__(self, changed: Callable[[], None] = lambda: None, finished: Callable[[str, bool, str], None] = lambda action, good, text: None):
        self._changed, self._finished = changed, finished
        self.benchmarks: Benchmarks | None = part("benchmark")
        self.exports: Exports | None = part("export")
        self._guard, self._reading = threading.Lock(), threading.Lock()
        self._running: dict[str, str] = {}              # the actions that run, and what each does now
        self._threads: list[threading.Thread] = []
        self._result: dict | None = None
        self._stop: Stop | None = None
        self._ended = 0                                 # how many actions have ended
        self._look: _Look | None = None                 # the newest one
        self._unsure = False                            # somebody got an answer with something in 'checking', and waits for changed()
        self._asked: float | None = None
        self._collector: collect.Collector | None = None

    # ------------------------------------------------------------------ the state

    def status(self) -> dict:
        """
        Returns at once, by the rules at the top of this file. checking: which of CHECKED are being looked at again.
        installed, version, pc; overall (the worst of the three) and lines: collector, sensors and influxdb, each with state and detail.
        paused: whether collection is, None when that is not known. It is not the same as overall 'paused': the collector may run all the same.
        error: why all this is not known, or ''. missing: what is not measured, each with what and why. problems: others, as sentences.
        dashboard, case_display, settings: whether there is one to open. actions: those that run, and what each does now (a benchmark:
        'starting', 'stopping', 'working out', or what it says itself).
        result: the last one that ended, with action, good, text and at, in seconds since 1970.
        benchmarks: None without them, or {running, last, games}. exports: whether there are any. side_menu: sidemenu.state().
        update: a newer release that is known, or ''. update_due: whether it is time to ask for one.
        """
        while True:
            look = self._newest_look()
            look.done.wait(WAIT)
            with self._guard:                           # one moment for all of it: the look still counts, and these are the actions
                if look.ended == self._ended and not look.over:
                    seen, actions, result = look.seen, dict(self._running), self._result
                    self._unsure = self._unsure or bool(seen["checking"])
                    break
        return {**seen, "actions": actions, "result": result, "benchmarks": self._benchmark_state(seen), "exports": self.exports is not None,
                "side_menu": sidemenu.state(), "update": updates.newer(seen["version"]), "update_due": updates.due() and not self._asked_lately()}

    def _newest_look(self) -> _Look:
        """The one that goes on, or that was done FRESH seconds ago or less. Else a new one, which begins with what the last one found."""
        with self._guard:
            last = self._look if self._look and self._look.ended == self._ended and not self._look.over else None
            old = last and time.monotonic() - last.at > FRESH
            if last and not (old and last.done.is_set()):
                if old:
                    last.at = time.monotonic()
                    threading.Thread(target=self._read_again, args=(last,), name="look", daemon=True).start()
                return last
            look = _Look(self._ended, {**(last.seen if last else self._nothing_yet()), "checking": list(CHECKED)}, last and last.facts)
            threading.Thread(target=self._see, args=(look,), name="look", daemon=True).start()
            self._look = look
            return look

    def _read_again(self, look: _Look) -> None:
        """What this PC says, while a look waits for servers. A new look each time would never get the answer of a slow one."""
        with contextlib.suppress(OSError, subprocess.SubprocessError, *setup.ERRORS):
            facts = _facts()
            with self._guard:
                if look.facts in (None, facts) or look.done.is_set():
                    return
                look.over = True
                look.done.set()                         # whoever waits for it takes the next one
                tell, self._unsure = self._unsure, False
            if tell:
                self._changed()

    @staticmethod
    def _nothing_yet() -> dict:
        return {"installed": True, "version": program.version(), "pc": "", "paused": None, "overall": "unknown",
                "lines": dict.fromkeys(LINES, _line("unknown", "checking...")), "error": "", "missing": [], "problems": [], "games": [], "dashboard": False,
                "case_display": False, "settings": (program.HERE / "ltfa/setup_window.py").is_file(), "checking": []}

    def _see(self, look: _Look) -> None:
        """All of a look: first what this PC says, then with what the servers do."""
        nothing = self._nothing_yet() | {"lines": {}}
        try:
            for tries in (1, 2, 3):
                facts, settings = _facts(), store.load_settings()
                look.at = time.monotonic()
                if settings:
                    sensors = self._read_sensors() if facts[1] == "active" else ([], 0)
                    self._found(look, self._put_together(_here(settings, *facts), settings, sensors, look if look.facts == facts else None), facts)
                    got = setup.status()
                if settings is None or got["state"] == "not installed":
                    self._found(look, {**nothing, "installed": False, "overall": "unavailable", "error": not_installed()}, None)
                    break
                # Otherwise the command has paused it meanwhile, for instance: once more. A collector that starts again and again is never the same.
                if facts == (got["state"] == "paused", got["collector"]) == _facts() or tries == 3:
                    self._found(look, self._put_together(got, settings, sensors), facts)
                    break
        except (OSError, subprocess.SubprocessError, *setup.ERRORS) as error:
            self._found(look, {**nothing, "error": f"Status could not be read: {self._plain(str(error))}"}, None)
        except Exception as error:
            traceback.print_exc()                       # for the journal
            self._found(look, {**nothing, "error": f"Status could not be read: {_journal(error)}"}, None)
        finally:
            look.at = time.monotonic()
            look.done.set()

    def _found(self, look: _Look, seen: dict, facts: tuple[bool, str] | None) -> None:
        with self._guard:
            look.seen, look.facts = seen, facts
            tell = self._unsure and look is self._look and look.ended == self._ended and not look.over
            if tell:
                self._unsure = False
        if tell:
            self._changed()

    def _put_together(self, got: dict, settings: Settings, sensors: tuple[list[dict], int], last: _Look | None = None) -> dict:
        """What Status() says of got, which is setup.status(), or _here() while the servers have not answered: last is what was found before."""
        rows, errors = sensors
        with self._guard:
            going = next((action for action in ("pause", "resume") if action in self._running), "")
        known = lines(got, len(rows), errors, _uptime(), got["collector"] == "activating" and _fails(), going)
        before = last.seen if last else self._nothing_yet()
        lines_ = {name: {**known[name], "detail": self._plain(known[name]["detail"])} if name in known else before["lines"][name] for name in LINES}
        problems = [f"The last setup was cut off. Run {paths.command_name()} setup to finish it."] if _cut_off() else []
        if got["influxdb"] is None:
            problems = before["problems"] or problems
        elif got["grafana"]["error"]:
            problems.append(self._plain(got["grafana"]["error"]))
        games = dict.fromkeys(r["tags"]["process"] for r in rows if "process" in r["tags"])
        return {**self._nothing_yet(), "pc": got["pc"], "paused": got["state"] == "paused", "lines": lines_,
                "overall": max((line["state"] for line in lines_.values()), key=RANK.__getitem__), "missing": got["missing"], "problems": problems,
                "games": [game for game in games if can_be_a_program(game) and game == game.strip()], "dashboard": safe_url(got["link"]),
                "case_display": bool(_case_display(settings)),
                "checking": [*(name for name in LINES if name not in known), "problems"] if got["influxdb"] is None else []}

    @staticmethod
    def _plain(text: str) -> str:
        """For everything that somebody else wrote. The home folder's name is that of the account."""
        return plain(text, _hosts()).replace(f"{paths.home()}{os.sep}", "~/")

    def _read_sensors(self) -> tuple[list[dict], int]:
        """The readings as the collector takes them, read here from the kernel: no password is needed for that, and no server."""
        with self._reading:
            if self._collector is None:
                collect.use_root(collector.test_root())
                self._collector = collect.Collector()
            return self._collector.gather(), self._collector.errors

    def live(self) -> dict:
        """The game that draws most and what it and the PC do now. What is not known is left out."""
        rows, _ = self._read_sensors()
        first: dict[str, float] = {}                    # the games are in the order of their frames, the graphics cards the separate one first
        for row in rows:
            first.setdefault(row["reading"], row["value"])
        game = next((r["tags"]["process"] for r in rows if "process" in r["tags"]), "")
        names = {"fps": "framerate_presented_avg", "fps_1_low": "framerate_presented_1_low", "cpu_temperature": "cpu_package_temperature",
                 "cpu_power": "cpu_package_power", "gpu_temperature": "gpu_temperature", "gpu_hot_spot": "gpu_hot_spot_temperature",
                 "gpu_power": "gpu_power", "gpu_usage": "gpu_core_usage"}
        return {"game": game, **{name: round(first[reading], 1) for name, reading in names.items() if reading in first}}

    def links(self) -> dict:
        """dashboard, case_display: addresses; exports: a folder. '' for what there is not."""
        settings = store.load_settings() or Settings()
        found = {"dashboard": settings.link, "case_display": _case_display(settings)}
        if self.exports and setup.installed():
            paths.private_dir(self.exports.folder())    # before the first export there is none, and nothing would open
        return {**{name: url if safe_url(url) else "" for name, url in found.items()}, "exports": str(self.exports.folder()) if self.exports else ""}

    # ------------------------------------------------------------------ actions

    def busy(self) -> bool:
        with self._guard:
            return bool(self._running)

    def wait(self, seconds: float) -> None:
        """Until the actions have ended, but for a benchmark: that one can be finished after a restart."""
        end = time.monotonic() + seconds
        for thread in self._threads:
            if thread.name != "benchmark":
                thread.join(max(0, end - time.monotonic()))

    def _begin(self, action: str, work: Callable[[], str], apart_from: tuple[str, ...] = (), stop: Stop | None = None,
               doing: str = "") -> None:
        """Start it, unless one of these runs."""
        with self._guard:
            for other in (action, *apart_from):
                if other in self._running:
                    raise Refused(f"LTFA is still {DOING[other]}. Wait until it has finished.")
            self._running[action] = doing
            if action == "benchmark":
                self._stop = stop
            thread = threading.Thread(target=self._work, args=(action, work), name=action, daemon=True)
            self._threads = [t for t in self._threads if t.is_alive()] + [thread]
            thread.start()
        self._changed()

    def _work(self, action: str, work: Callable[[], str]) -> None:
        errors = tuple(m.Error for m in (self.benchmarks, self.exports) if m)
        good = False
        try:
            text, good = self._plain(work()), True
        except (OSError, subprocess.SubprocessError, *setup.ERRORS, setup.SetupError, *errors) as error:
            text = self._plain(str(error))
        except Exception as error:
            traceback.print_exc()                       # for the journal
            text = _journal(error)
        with self._guard:
            del self._running[action]
            self._result = {"action": action, "good": good, "text": text, "at": time.time()}
            self._ended += 1                            # every look that began before this counts no more
        self._finished(action, good, text)
        self._changed()

    def _says(self, action: str, text: str) -> None:
        """What an action does now."""
        text = self._plain(text)
        with self._guard:
            if self._running.get(action) in (None, text):
                return
            self._running[action] = text
        self._changed()

    @staticmethod
    def _needs_install() -> None:
        if not setup.installed():
            raise Refused(not_installed())

    def pause(self) -> None:
        self._needs_install()
        if why := no_pause(self.benchmarks):
            raise Refused(why)
        self._begin("pause", lambda: setup.pause() or "", ("resume", "rescan", "benchmark", "export"))

    def resume(self) -> None:
        self._needs_install()
        self._begin("resume", lambda: setup.resume() or "", ("pause", "rescan"))

    def rescan(self) -> None:
        self._needs_install()

        def work() -> str:
            result = setup.rescan(lambda step: self._says("rescan", step.title) if step.state == "running" else None)
            return " ".join(["The hardware was read again, and the dashboards are new.", *result.notes])
        self._begin("rescan", work, ("pause", "resume"))

    def check_for_updates(self) -> updates.Answer:
        self._asked = time.monotonic()
        answer = updates.check(program.version())
        self._changed()
        return replace(answer, problem=self._plain(answer.problem))

    def _asked_lately(self) -> bool:
        return self._asked is not None and time.monotonic() - self._asked < ASK_AGAIN

    # ------------------------------------------------------------------ benchmarks and exports

    def _benchmark_state(self, seen: dict) -> dict | None:
        """benchmark.state(), and the games that draw now, to choose from."""
        if not self.benchmarks:
            return None
        try:
            state = self.benchmarks.state()
        except (OSError, self.benchmarks.Error) as error:
            print(f"The benchmarks could not be read: {error}", file=sys.stderr, flush=True)
            state = {"running": None, "last": None}
        return {**state, "games": seen["games"]}

    def _with_benchmarks(self) -> Benchmarks:
        if not self.benchmarks:
            raise Refused("This version of LTFA has no benchmarks.")
        self._needs_install()
        return self.benchmarks

    def start_benchmark(self, name: str, game: str, seconds: int, delay: int, notes: str) -> None:
        module, request = self._with_benchmarks(), benchmark_request(name, game, seconds, delay, notes)
        if running := module.state()["running"]:
            raise Refused(_worked_out(running) or f"A benchmark is there already ({running['name']}): stop or finish it first.")
        if collector.paused():
            raise Refused("Collection is paused: resume it first, or the benchmark would have no data.")
        if "rescan" not in self._running and setup.busy():          # a rescan of this service's own is named below
            raise Refused("Setup of LTFA is running. Wait until it is done.")
        stop = Stop()
        self._begin("benchmark", lambda: module.run(request, stop, lambda text: self._says("benchmark", "stopping" if stop.is_set() else text)),
                    ("pause", "resume", "rescan"), stop, "starting")

    def stop_benchmark(self, cancel: bool) -> None:
        """Stop the one that runs, here or in another process, or finish the one that was cut short. cancel: keep it, marked aborted."""
        module = self._with_benchmarks()
        running = module.state()["running"]
        if why := _worked_out(running):
            raise Refused(why)
        with self._guard:
            runs = "benchmark" in self._running and self._stop
        if runs:
            runs.cancelled = cancel
            runs.set()
            self._says("benchmark", "stopping")
        elif running:
            try:
                ends = module.stop(cancel)
            except module.Error as error:
                raise Refused(str(error)) from None
            if not ends:
                self._begin("benchmark", lambda: module.finish(cancel), doing="working out")
        else:
            raise Refused("No benchmark is running.")

    def choose_game(self, benchmark: str, program_: str) -> None:
        """Only one that the benchmark has recorded."""
        module = self._with_benchmarks()
        last = module.state()["last"]
        if not last or last["id"] != benchmark or program_ not in [p["name"] for p in last["programs"]]:
            raise Refused("That is no longer the last benchmark, or the program is not in it.")
        self._begin("benchmark", lambda: module.choose(benchmark, program_), doing="working out")

    def export(self, start: float, end: float, full: bool) -> None:
        if not self.exports:
            raise Refused("This version of LTFA has no exports.")
        self._needs_install()
        now = time.time()
        if end <= start:
            raise Refused("The end of the window must be after its start.")
        if end > now + 60:
            raise Refused("The end of the window is in the future.")
        if end - start > 24 * 3600:
            raise Refused(f"That is {(end - start) / 3600:.1f} hours: export at most 24 hours at a time.")
        if start < now - 400 * 24 * 3600:
            raise Refused("That is more than 400 days ago.")
        module = self.exports
        self._begin("export", lambda: module.run(start, end, full, lambda text: self._says("export", text)).text(), ("pause",))


def _journal(error: Exception) -> str:
    """For one that nobody expected: its own text can hold anything."""
    return f"{type(error).__name__}. To see more: journalctl --user -u ltfa-control"


def _worked_out(running: dict | None) -> str:
    """Why this benchmark can be neither stopped nor cancelled, '' when it can."""
    return f"The benchmark {running['name']} has ended, and its result is being worked out. Wait until it is done." if running and running.get("ending") else ""


def no_pause(benchmarks: Benchmarks | None) -> str:
    """Why collection cannot be paused now, '' when it can. One that was cut short is no reason."""
    running = benchmarks.state()["running"] if benchmarks else None
    if not running or running["interrupted"]:
        return ""
    return _worked_out(running) or f"A benchmark is running ({running['name']}): stop it before pausing collection, or it would have no data."


def benchmark_request(name: str, game: str, seconds: int, delay: int, notes: str) -> dict:
    """What a caller asks for, checked as Test-TrayBenchmarkRequest (Tray.psm1) does, or Refused. Its names of programs are narrower."""
    name, notes, game = name.strip(), notes.strip(), re.sub(r"\.exe$", "", game.strip(), flags=re.IGNORECASE)
    if not name:
        raise Refused("Give the benchmark a name.")
    if len(name) > 100:
        raise Refused("The name is longer than 100 characters.")
    if len(notes) > 500:
        raise Refused("The notes are longer than 500 characters.")
    if any(unicodedata.category(c) in ("Cc", "Zl", "Zp") for c in name + notes):
        raise Refused("The name and notes must be one line of text.")
    if game and not can_be_a_program(game):
        raise Refused("That is not the name of a program.")
    if seconds and not 5 <= seconds <= 7200:
        raise Refused("The length must be 0 or 5 to 7200 seconds.")
    if not 0 <= delay <= 600:
        raise Refused("The delay must be 0 to 600 seconds.")
    return {"name": name, "game": game, "seconds": seconds, "delay": delay, "notes": notes}


def pause() -> None:
    """For the command ltfa pause: setup.pause(), but not while a benchmark runs. Works without the service."""
    if why := no_pause(part("benchmark")):
        raise setup.SetupError(why)
    setup.pause()


# ---------------------------------------------------------------------- the service on D-Bus

INTROSPECTION = f"""<node><interface name="{INTERFACE}">
<method name="Status"><arg name="json" type="s" direction="out"/></method>
<method name="Live"><arg name="json" type="s" direction="out"/></method>
<method name="Links"><arg name="json" type="s" direction="out"/></method>
<method name="Pause"/><method name="Resume"/><method name="Rescan"/>
<method name="StartBenchmark"><arg name="name" type="s" direction="in"/><arg name="game" type="s" direction="in"/>
<arg name="seconds" type="u" direction="in"/><arg name="delay" type="u" direction="in"/><arg name="notes" type="s" direction="in"/></method>
<method name="StopBenchmark"><arg name="cancel" type="b" direction="in"/></method>
<method name="ChooseGame"><arg name="benchmark" type="s" direction="in"/><arg name="program" type="s" direction="in"/></method>
<method name="Export"><arg name="start" type="x" direction="in"/><arg name="end" type="x" direction="in"/><arg name="full" type="b" direction="in"/></method>
<method name="CheckForUpdates"><arg name="json" type="s" direction="out"/></method>
<signal name="Changed"/>
<signal name="Finished"><arg name="action" type="s"/><arg name="good" type="b"/><arg name="text" type="s"/></signal>
</interface></node>"""


class _Service:
    def __init__(self, Gio: Any, GLib: Any, idle: float):
        self.Gio, self.GLib, self.idle = Gio, GLib, idle
        self.loop = GLib.MainLoop()
        self.code, self.last, self.open = 0, time.monotonic(), 0
        self.pool = ThreadPoolExecutor(8)               # so that GitHub, which may not answer, holds up nothing else
        self.bus = Gio.bus_get_sync(Gio.BusType.SESSION, None)
        self.control = Control(lambda: self._signal("Changed"),
                               lambda action, good, text: self._signal("Finished", GLib.Variant("(sbs)", (action, good, text))))
        c = self.control
        self.methods: dict[str, Callable[..., object]] = {
            "Status": c.status, "Live": c.live, "Links": c.links, "Pause": c.pause, "Resume": c.resume, "Rescan": c.rescan,
            "StartBenchmark": c.start_benchmark, "StopBenchmark": c.stop_benchmark, "ChooseGame": c.choose_game, "Export": c.export,
            "CheckForUpdates": lambda: vars(c.check_for_updates())}

    def run(self) -> int:
        Gio, GLib = self.Gio, self.GLib
        self.bus.register_object(OBJECT, Gio.DBusNodeInfo.new_for_xml(INTROSPECTION).interfaces[0], self._called, None, None)
        self.name = Gio.bus_own_name_on_connection(self.bus, BUS_NAME, Gio.BusNameOwnerFlags.DO_NOT_QUEUE, None, self._lost)
        for number in (2, 15):                          # SIGINT, SIGTERM
            GLib.unix_signal_add(GLib.PRIORITY_DEFAULT, number, self._end)
        GLib.timeout_add_seconds(max(1, round(self.idle)), self._look_idle)
        self.loop.run()
        self.control.wait(25)                           # less than TimeoutStopSec
        return self.code

    def _lost(self, bus: Any, name: str) -> None:
        print(f"{BUS_NAME} is taken on this bus: the service runs already.", file=sys.stderr, flush=True)
        self.code = 1
        self.loop.quit()

    def _end(self) -> bool:
        """Give the name back first. What is called from then on starts the next one; what came before is still answered."""
        self.Gio.bus_unown_name(self.name)
        self.last = time.monotonic()
        self.GLib.timeout_add(300, self._quit_when_answered)
        return False

    def _quit_when_answered(self) -> bool:
        if self.open and time.monotonic() - self.last < 5:
            return True
        self.loop.quit()
        return False

    def _look_idle(self) -> bool:
        left = self.idle - (time.monotonic() - self.last)
        if left <= 0 and not self.open and not self.control.busy():
            return self._end()
        self.GLib.timeout_add_seconds(max(1, round(left)) if left > 0 else 60, self._look_idle)
        return False

    def _signal(self, name: str, values: Any = None) -> None:
        def emit() -> bool:
            self.last = time.monotonic()
            with contextlib.suppress(self.GLib.Error):
                self.bus.emit_signal(None, OBJECT, INTERFACE, name, values)
            return False
        self.GLib.idle_add(emit)

    def _called(self, bus: Any, sender: str, path: str, interface: str, method: str, values: Any, invocation: Any) -> None:
        self.last = time.monotonic()
        self.open += 1
        self.pool.submit(self._answer, method, values.unpack(), invocation)

    def _answer(self, method: str, values: tuple, invocation: Any) -> None:
        """In a thread. The reply goes out from the main one."""
        answer, error = None, ()
        try:
            got = self.methods[method](*values)
            answer = None if got is None else self.GLib.Variant("(s)", (json.dumps(got, ensure_ascii=False),))
        except Refused as refused:
            error = (f"{INTERFACE}.Refused", str(refused))
        except Exception as problem:
            # Its text can hold what is not for everyone who can call this, so it goes to the journal.
            traceback.print_exc()
            error = (f"{INTERFACE}.Failed", _journal(problem))

        def reply() -> bool:
            self.open -= 1
            self.last = time.monotonic()
            if error:
                invocation.return_dbus_error(*error)
            else:
                invocation.return_value(answer)
            return False
        self.GLib.idle_add(reply)


def main(idle: float = IDLE) -> int:
    if os.geteuid() == 0:
        print("Run this as yourself, without sudo.", file=sys.stderr)
        return 1
    from gi.repository import Gio, GLib
    return _Service(Gio, GLib, idle).run()


# ---------------------------------------------------------------------- its files

def _service_file() -> Path:
    """Tells D-Bus how to start the service at the first call."""
    return paths.applications_dir().parent / f"dbus-1/services/{BUS_NAME}.service"


def files() -> list[Path]:
    return [paths.user_units_dir() / UNIT, _service_file()]


def command(module: str) -> str:
    return f'{collector.PYTHON} -IB "{paths.current_link()}/ltfa/{module}.py"'


def environment() -> str:
    """Lines of a unit: the folders of this install, when it is not in the usual ones. The service manager may not know of them."""
    names = [n for n in ("XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME") if os.path.isabs(os.environ.get(n, ""))]
    return "".join(f'Environment="{name}={os.environ[name]}"\n' for name in [*names, *(["LTFA_TEST_ROOT"] if collector.test_root() else [])])


def unit() -> str:
    # Not wanted by any target: a call starts it. Killed before the game when memory runs out. A rescan, which starts PowerShell, runs in
    # it, so there is no limit to its memory.
    return f'''[Unit]
Description=LTFA control: status, pause, benchmarks and exports for the tray and the side menu

[Service]
Type=dbus
BusName={BUS_NAME}
ExecStart={command("control")}
{environment()}Restart=on-failure
RestartSec=10
TimeoutStopSec=30
KillMode=mixed
Nice=10
OOMScoreAdjust=500
LimitCORE=0
UMask=0077
NoNewPrivileges=yes
'''


def install() -> None:
    """
    Write the service's files, or those of a newer version, and restart one that runs. Call it after program.install(). Raises
    collector.CollectorError. An install works without this service, so a setup must not fail with it.
    """
    write_file(paths.user_units_dir() / UNIT, unit(), 0o644)
    write_file(_service_file(), f"[D-BUS Service]\nName={BUS_NAME}\nExec={command('control')}\nSystemdService={UNIT}\n", 0o644)
    collector.systemctl("daemon-reload")
    collector.systemctl("reset-failed", UNIT, check=False)
    collector.systemctl("try-restart", UNIT)
    _reload_bus()


def remove() -> list[str]:
    """Stop the service and delete its files and what it remembers. Returns what could not be removed."""
    collector.systemctl("stop", UNIT, check=False)
    problems = []
    for path in files():
        try:
            path.unlink(missing_ok=True)
        except OSError as error:
            problems.append(f"{path} ({error.strerror})")
    for folder in (_service_file().parent, _service_file().parent.parent):
        with contextlib.suppress(OSError):              # others have files there
            folder.rmdir()
    updates.forget()
    collector.systemctl("daemon-reload", check=False)
    _reload_bus()
    return problems


def _reload_bus() -> None:
    """Some buses look for new files only when they are told."""
    with contextlib.suppress(OSError, subprocess.SubprocessError):
        subprocess.run(["busctl", "--user", "call", "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "ReloadConfig"],
                       stdin=subprocess.DEVNULL, capture_output=True, timeout=10)
