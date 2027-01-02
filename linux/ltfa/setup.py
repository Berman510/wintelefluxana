"""Setup without a window: installs, repairs, changes, rescans and removes LTFA, step by step.

run() works through STEPS and reports each of them, so that a terminal, a window and a tray can show the same. Nothing is
changed before the first step, the checks, has passed.

THE WAY BACK. A step that fails goes back to what was there before. This is everything that setup changes, in its order. What
cannot be taken back, or only in part, comes as late as it can, most of it after values have arrived. SetupError.left and the
report "undone" name what is still there; whoever adds a change adds it here, and to tests/test_goback.py.

Step        What changes                             Going back                                 When it stays
download    settings.json, secrets.json              as they were                               the error says so; the next run tries again
            what was chosen for a first install      stays, for the next run                    named
            downloads in tools/                      stay: checked, and the next run needs them (not named)
program     app/<version>, the link, the command     as they were                               the error says so
servers     here: the link to --data-folder          removed while nothing was recorded there   named, with the recorded data
            here: units, settings, ports, whether    localstack.undo(); in a later run, which   the error says so
            they run and start at a sign-in, and     does not know how people used them since,
            Grafana's data at an upgrade             the choices from before
            here: newer versions of a run that was   stay, once Grafana ran: an older one may   named, with the LTFA that can change them
            cut off                                  not read its data
            here: the servers' data and passwords    stay: recorded data is never deleted       named after a first install
            a new database                           stays: others may write to it by now       named
            elsewhere: Grafana's datasource          deleted; that of a run that was cut off    named
                                                     stays: others may use it by now
            elsewhere: two accounts or tokens        deleted, with the administrator's sign-in  named; always with a datasource that
                                                                                                reads with it
services    the part that runs as root               stays: it would ask for the password again named
pc          the database's key for hardware marks    stays: one for all PCs, made once          (not named)
collector   pc.json                                  as it was; a first install keeps a new ID  (the name is named)
            the name, when nobody had it             stays, and the name from before counts     named
                                                     again
            Telegraf's settings, unit and sign-in,   as they were                               the error says so
            whether it runs and starts at a sign-in
            values of the next minute                stay: recorded data is never deleted       named when they went elsewhere than before
            ---- from here on values have arrived ----
publish     dashboards                               as they were, new ones deleted             named
            folders in Grafana                       stay: others may use them by now           named
commit      the name of a PC that is continued       its registration from before, again        named
            a shorter or longer history, last        the old length, at once: InfluxDB deletes  named
                                                     within the hour
(finish)    the control service, the tray icon and the side menu, with Steam's switch file: a failed run never touches their files, and
            restarts them when they may run its program
            what was kept for going back, older programs, a prototype, local servers that are not used any more
            last, the part that runs as root, when it was chosen to go without it. Nothing fails here: what did not work is a note

What was there is noted on disk before the first change (_Before), also what the run made elsewhere. A run that was cut off
leaves that note. The next run finishes it, and if it fails goes back to before the first. Unless values have arrived since:
then that install works, and what is there now is what a later run goes back to. The note also has the choices that no settings hold (UNSAVED),
and the next run goes on with those: _Run._go_on_as_chosen.

A FIRST INSTALL. What a person chose for it holds until an install has worked with it, or they choose something else: in a terminal and in the
window, for both kinds of servers, and through any number of runs that are cut off or fail. Going back deletes settings.json and the note, so
it is in a file of its own (chosen), from before the first change until the last step is done, or an uninstall. The sign-ins in it are those
of secrets.json, and its mode is 0600 too; an administrator's is never stored. A run that the checks refuse has changed nothing, here neither.
The days belong to the database that they were chosen for: another one is something else.

RECORDED DATA. Nothing that was recorded on this PC is deleted, and its history is not shortened, unless this very run was told to: by
Choices.days, or by uninstall(remove_data). What asked for it has said before what is lost (deletes_older). So a number from before, in the
settings or in the note of a run that was cut off, only counts for a database that is made now. That of a first install also counts for the
database that this install made, and where it makes the history longer. Settings.days says how long the database keeps its data, as the database
itself says it.

Two rules, which tests/test_goback.py checks after every run:
- No account is deleted while the settings on this PC, its collector or a datasource in Grafana name it. So this PC goes back first, then
  the datasources, then the accounts, and only _drop_logins deletes any.
- Going back needs no space and no note that can be written, as the disk may be full by then: files were copied beside their places before
  the first change (settings.keep) and are only renamed, and what the note says while a run goes on is a file that is deleted. There is one
  exception, for which the error says to run setup again when there is space: newer servers of a run that was cut off, which had other
  choices than before.
"""
import base64
import contextlib
import json
import os
import platform
import re
import secrets as random
import shutil
import signal
import socket
import sys
import tempfile
import threading
import time
from collections.abc import Callable, Iterator, Sequence
from dataclasses import asdict, dataclass, replace
from pathlib import Path
from typing import IO
from urllib.parse import quote

from . import collector, dashboards, downloads, grafana, localstack, paths, program, rootpart
from . import http as web
from . import pcidentity as identity
from . import settings as store
from .collector import Missing
from .grafana import Grafana
from .influx import Influx, InfluxError, quote_ident, quote_string
from .settings import EXISTING, LOCAL, Login, Pc, Secrets, Settings

try:
    import fcntl
except ImportError:      # not Linux: only the tests run here
    fcntl = None

__all__ = ["Choices", "Step", "Result", "SetupError", "STEPS", "run", "rescan", "uninstall", "status", "pause", "resume",
           "space_needed", "installed", "deletes_older", "busy", "cut_off", "chosen", "unfinished", "ERRORS"]

STEPS = {
    "check": "Check this PC",
    "download": "Download Telegraf and PowerShell",
    "program": "Install LTFA",
    "servers": "InfluxDB and Grafana",
    "services": "System services",
    "pc": "Which PC this is",
    "collector": "Start the collector",
    "scan": "Read the sensors",
    "dashboards": "Make the dashboards",
    "verify": "Check that values arrive",
    "publish": "Send the dashboards to Grafana",        # from here on values have arrived: see "the way back" above
    "commit": "Finish",
}
LOCAL_WRITER = "ltfa_collector"         # the local InfluxDB's account for Telegraf, which can only write
UNPACKED = 4                            # a program takes at most this many times its download
ROOM = 300_000_000                      # bytes for LTFA itself, the dashboards and the first days of data
ARRIVE = 60                             # seconds until the first values have to be in the database: an interval and a flush are 20
FRESH = 60                              # seconds after which the newest value counts as old
RUNNING = "Setup of LTFA is running. Wait until it is done."
# Choices that neither settings nor secrets hold, and the dashboards, as the settings of other servers begin with those that go with them.
UNSAVED = ("days", "data_folder", "pc_name", "continue_pc", "tray", "side_menu", "dashboards")
AHEAD = 60                              # seconds: a value from further ahead was stamped by a clock that was wrong
# A user service manager, and what these folders' names go into, cannot hold these.
_BAD_IN_A_PATH = re.compile(r'["\\$%`{}\x00-\x1f\x7f]')
ERRORS = (collector.CollectorError, dashboards.DashboardError, downloads.DownloadError, identity.IdentityError,
           localstack.StackError, store.SettingsError, web.ClientError)


# ---------------------------------------------------------------------- what goes in and comes out

@dataclass(frozen=True)
class Choices:
    """What someone wants. Everything left out stays as it is, or is the default of a first install."""
    mode: str = ""                          # LOCAL or EXISTING
    lan: bool | None = None                 # share the local Grafana with the home network
    days: int | None = None                 # of history in a local database, or in one made now; 0: forever. Fewer delete what is older
    data_folder: Path | None = None         # for the local database, for instance on another drive
    influx_url: str = ""
    database: str = ""
    org: str = ""                           # InfluxDB 2.x
    influx_admin: Login = Login()           # only used now and never stored: makes the database and the two others
    influx_write: Login = Login()
    influx_read: Login = Login()
    grafana_url: str | None = None          # '': no Grafana
    grafana: Login = Login()
    dashboards: tuple[str, ...] | None = None
    pc_name: str = ""                       # a name of its own
    continue_pc: str = ""                   # the name of the PC whose history goes on
    another_pc: bool = False                # ask which PC to continue
    system_services: bool | None = None     # False: without the part that runs as root
    package: Path | None = None             # the downloaded package, with its .sha256 beside it
    tray: bool | None = None                # the tray icon starts with the desktop; None: as it was, and in a first install it does
    side_menu: bool | None = None           # the entry in Steam's menu; None: as it was. Show sidemenu.warning() before it is True


@dataclass(frozen=True)
class Step:
    """A report. state: running, done, skipped, failed or undone. done and size: bytes of a download, or parts of a whole."""
    name: str
    title: str
    state: str
    detail: str = ""
    done: int = 0
    size: int = 0


@dataclass(frozen=True)
class Result:
    settings: Settings
    pc: str                                 # the name its data is stored under
    link: str                               # the dashboard to open first, '' without one
    missing: tuple[Missing, ...] = ()       # what is not measured, and why
    notes: tuple[str, ...] = ()             # what someone should know


class SetupError(Exception):
    """A step failed, or what was asked for cannot be done. The message says what to do, and holds no secret."""

    def __init__(self, message: str, step: str = "", left: Sequence[str] = ()):
        super().__init__(message)
        self.step = step
        self.left = tuple(left)             # what this run made and could not, or does not, take back


class _Skip(Exception):
    """A step has nothing to do, and says why."""


Report = Callable[[Step], None]
Ask = Callable[[identity.Question], identity.Answer | None]


# ---------------------------------------------------------------------- what was there before

BY = "before"       # in the names of the copies of files


def _note_file() -> Path:
    return paths.data_dir() / "setup-undo.json"


def _sent_file() -> Path:
    """Beside the note: when the run started the collector, and whether its values arrived. Without this file the note is the way back, so
    that deleting it, for which a full disk has room, is all it takes to begin going back."""
    return paths.data_dir() / "setup-undo.sent"


def _chosen_file() -> Path:
    return paths.data_dir() / "setup-chosen.json"


def _keep_chosen(settings: Settings, secrets: Secrets, choices: dict) -> None:
    store.write_file(_chosen_file(), json.dumps({"settings": asdict(settings), "secrets": asdict(secrets), "choices": choices}))


def chosen() -> tuple[Settings | None, Secrets, dict]:
    """What was chosen for a first install that is not done: settings, sign-ins, and the choices by the names in UNSAVED. The settings are None
    without one. While there is a settings.json that one counts, which has the same."""
    try:
        data = json.loads(_chosen_file().read_text(encoding="utf-8"))
        return store.read_settings(data["settings"]), store.read_secrets(data["secrets"]), dict(data["choices"])
    except (OSError, ValueError, TypeError, LookupError, AttributeError, store.SettingsError):
        return None, Secrets(), {}


class _Before:
    """What was there before the first change, and what setup made since that is not on this PC: in a file of mode 0600, as it
    holds the sign-ins. older: a run left it that was cut off."""

    def __init__(self, data: dict, older: bool = False):
        self.data, self.older = data, older

    @staticmethod
    def read() -> dict:
        """The note that an earlier run left, {} without one."""
        with contextlib.suppress(OSError, ValueError):
            data = json.loads(_note_file().read_text(encoding="utf-8"))
            if isinstance(data, dict) and isinstance(data.get("files"), dict) and isinstance(data.get("units"), dict):
                return data
        return {}

    @staticmethod
    def files() -> list[Path]:
        """Every file on this PC that setup changes, without the program's."""
        return [paths.settings_file(), paths.secrets_file(), store.pc_file(), paths.command(), *collector.files(), *localstack.files()]

    @classmethod
    def note(cls) -> "_Before":
        """Of now, or the older one of a run that was cut off before it worked."""
        old = cls.read()
        for made in (*old.get("logins", ()), *old.get("datasources", ()), *old.get("published", ())):
            made["older"] = True
        if old and not _works():
            _sent_file().unlink(missing_ok=True)        # from here on it is this run's collector that counts
            return cls(old, older=True)
        program.forget_older()
        # Of a run that was cut off once it worked: what its settings name is in use, what those of before it name no longer is.
        settings, then, failed = store.load_settings(), cls(old).settings() if old else None, chosen()[0]
        used, place = settings.accounts if settings else (), (settings.influx_url, settings.database) if settings else ()
        units = {unit: (collector.systemctl("show", "--property=UnitFileState", "--value", unit, check=False).strip(),
                        collector.systemctl("show", "--property=ActiveState", "--value", unit, check=False).strip() in ("active", "activating"))
                 for unit in (*localstack.ENABLED, collector.UNIT) if (paths.user_units_dir() / unit).exists()}
        try:
            before = cls({
                "files": {str(f): store.keep(f, BY) for f in cls.files()},
                "units": units, "version": program.current(), "local": localstack.installed(), "data_link": paths.influxdb_data_dir().is_symlink(),
                "data": _has_data(), "root": rootpart.installed_version(), "versions": localstack.versions(),
                "newer": [str(place) for place in localstack.newer()],
                "unfinished": bool(old),        # what is there now is of a run that was cut off: status goes on saying so
                "servers": False, "choices": old.get("choices", {}), "choices before": old.get("choices", {}),
                # What was made elsewhere, or stays: accounts, datasources, dashboards, the names registered, where values went, and words.
                "logins": [one for one in old.get("logins", []) if one["name"] not in used] if settings or not failed else
                          [{"url": failed.influx_url, "database": failed.database, "name": a, "older": True} for a in failed.accounts],
                "datasources": [one for one in old.get("datasources", []) if (one["influx"], one["database"]) != place],
                "retired": old.get("retired", []) + [{"url": then.influx_url, "database": then.database, "name": a}
                                                     for a in (then.accounts if then else ()) if a not in used],
                "published": [], "registered": [], "unregister": [], "recorded": [], "stays": []})
            before.save()
        except BaseException:                   # nothing is changed yet
            _delete_copies()
            raise
        _sent_file().unlink(missing_ok=True)
        return before

    def save(self, **values: object) -> None:
        """On disk before the change itself is made."""
        self.data.update(values)
        store.write_file(_note_file(), json.dumps(self.data))

    def add(self, name: str, value: object) -> None:
        if value not in self.data[name]:
            self.save(**{name: [*self.data[name], value]})

    def sent(self, started: float, arrived: bool = False) -> None:
        store.write_file(_sent_file(), json.dumps([started, arrived]))

    def _read(self, path: Path, as_what: Callable[[dict], object]) -> object:
        was = self.data["files"].get(str(path))
        try:
            return as_what(json.loads(was[0])) if was else None
        except (ValueError, store.SettingsError):
            return None

    def settings(self) -> Settings | None:
        return self._read(paths.settings_file(), store.read_settings)

    def pc(self) -> Pc | None:
        return self._read(store.pc_file(), store.read_pc)

    def go_back(self) -> list[str]:
        """This PC as it was. Each part is tried, and what did not work is raised at the end: then the note stays, for the next run.
        Returns what stays, in words."""
        problems, left, units, servers = [], [], self.data["units"], set(localstack.files())

        def attempt(what: str, action: Callable[[], object]) -> object:
            try:
                return action()
            except OSError as error:
                problems.append(f"{what}: {store.problem(error)}")
            except ERRORS as error:
                problems.append(f"{what}: {error}")

        attempt("collector", collector.stop)
        if collector.UNIT not in units:
            collector.systemctl("disable", collector.UNIT, check=False)
        undone = attempt("InfluxDB and Grafana", localstack.undo) is not None     # else its own note stays the way back
        if not self.data["local"] and localstack.installed():
            attempt("InfluxDB and Grafana", lambda: localstack.remove(False))
        if not self.data["data_link"]:
            attempt("data folder", _unlink_data)
        if undone:
            left += attempt("InfluxDB and Grafana", self._same_servers) or []
        other_program = attempt("program", lambda: program.undo(self.data["version"]))
        for path, was in ((Path(name), was) for name, was in self.data["files"].items()):
            if path in servers or path == store.pc_file() and not was and self.data["registered"]:
                continue                            # the database knows this PC by that new ID now, and the next setup has to as well
            attempt(str(path), lambda: store.put_back(path, was, BY))
        with contextlib.suppress(OSError):
            collector.secrets_dir().rmdir()
        collector.systemctl("daemon-reload", check=False)
        for unit, (enabled, active) in units.items():
            attempt(unit, lambda: _set_unit(unit, enabled, active))
        if other_program:                           # the tray calls the control service every minute, which then starts with the files it finds
            from . import control, sidemenu, tray
            for unit in (control.UNIT, tray.UNIT, sidemenu.UNIT):
                collector.systemctl("try-restart", unit, check=False)
        if problems:
            raise SetupError("; ".join(dict.fromkeys(problems)))
        return left + [f"what the newer version had made of its data, in {place}" for place in localstack.newer() if str(place) not in self.data["newer"]]

    def _same_servers(self) -> list[str]:
        """A run that was cut off changed the servers on this PC, and nobody knows what people did with them since. So their data stays as
        it is now, and only the choices from before count again. Newer versions stay too."""
        if not (self.older and self.data["servers"] and self.data["local"]):
            return []
        was, files = self.data["versions"], {f: self.data["files"].get(str(f)) for f in localstack.files()}
        if localstack.versions() == was:
            localstack.stop()
            for path, text in files.items():
                store.put_back(path, text, BY)
            localstack.forget()
            return []
        before = self.settings()
        programs = (localstack.INFLUXDB, localstack.GRAFANA)        # these units name the version
        same = all(path.is_file() and path.read_text(encoding="utf-8") == text[0] for path, text in files.items() if text and path.name not in programs)
        if before and not same:
            localstack.install(before.lan, database=before.database)
        else:
            localstack.forget()
        newer = [f"{name} {number}" for name, number in zip(("InfluxDB", "Grafana"), localstack.versions().values()) if number not in was.values()]
        return [f"{' and '.join(newer)} on this PC, newer than before, which only LTFA {program.version()} or newer can change"]

    def close(self) -> None:
        """Everything is as it was. The note stays when that was cut off work already, and then says only what of it is not in use."""
        if not self.data["unfinished"]:
            self.forget()
            return
        with contextlib.suppress(OSError):          # a full disk: then the next run takes its way back from here, which is the same
            self.save(published=[], registered=[], unregister=[], recorded=[], stays=[], choices=self.data["choices before"])
            self.sent(0, arrived=True)

    @staticmethod
    def forget() -> None:
        _note_file().unlink(missing_ok=True)
        _sent_file().unlink(missing_ok=True)
        _delete_copies()


def _written() -> list[Path]:
    """Every file that setup writes, as store.write_file does it: beside itself first."""
    from . import control, sidemenu, tray
    files = _Before.files()
    return [*files, *(store.kept(f, BY) for f in files), _note_file(), _sent_file(), _chosen_file(), *localstack.written(), *control.files(), *tray.files(),
            sidemenu.files()[0]]


def _delete_copies() -> None:
    for path in _Before.files():
        with contextlib.suppress(OSError):
            store.kept(path, BY).unlink()


def _works() -> bool:
    """Whether the install of a run that was cut off works."""
    try:
        started, arrived = json.loads(_sent_file().read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return False
    return arrived or _has_recorded(started)


def _has_recorded(started: float) -> bool:
    """Whether values arrived since a run started the collector, and then was cut off. When nobody can tell, it counts as yes:
    going back to before that run could then remove an install that works."""
    if not started:
        return False
    try:
        settings, secrets, pc = store.load_settings(), store.load_secrets(), store.load_pc()
        if not settings or not pc:
            return False
        reader = _reader(settings, secrets)
        last = _last_value(reader, settings.influx_major, pc.name) if reader else started
    except web.ClientError:
        return True
    except store.SettingsError:
        return False
    return last is not None and last >= started


def _disk_full() -> bool:
    with contextlib.suppress(OSError):
        return any(shutil.disk_usage(_existing(place)).free < 1_000_000 for place in (paths.data_dir(), paths.influxdb_data_dir()))
    return False


def _set_unit(unit: str, enabled: str, active: bool) -> None:
    """A service as it was: whether it starts at a sign-in, and whether it runs."""
    if enabled in ("enabled", "disabled"):
        collector.systemctl(enabled[:-1], unit)
    if not active:
        collector.systemctl("stop", unit)
    elif unit != collector.UNIT:
        collector.systemctl("start", unit)
    else:
        collector.start()
        if enabled == "disabled":
            collector.systemctl("disable", unit)


# ---------------------------------------------------------------------- setup

def run(choices: Choices, report: Report = lambda step: None, *, ask: Ask | None = None) -> Result:
    """
    Install, repair, upgrade or change LTFA. Without choices an install keeps its settings, and a first one gets InfluxDB and
    Grafana on this PC. ask answers the question which PC this is; without it nobody is asked, and setup stops where it would
    have to guess. Raises SetupError, after going back to what was there; identity.Cancelled when ask gave no answer.
    """
    _not_as_root()
    with _locked():
        return _Run(choices, report, ask).go(STEPS)


def rescan(report: Report = lambda step: None) -> Result:
    """Read the sensors again after a change of hardware, and make the dashboards new. The collector has to be running."""
    _not_as_root()
    with _locked():
        settings = _installed_settings()
        if collector.paused():
            raise SetupError("The collection is paused, so the system services are idle too and a scan would miss their sensors. "
                             f"Resume it first: {paths.command_name()} resume")
        if collector.state() != "active":
            raise SetupError(f"The collector is not running. Run {paths.command_name()} setup to repair it.")
        return _Run(Choices(), report, None, settings).go(("scan", "dashboards", "publish", "commit"))


class _Run:
    def __init__(self, choices: Choices, report: Report, ask: Ask | None, settings: Settings | None = None):
        self.choices, self.tell, self.ask = choices, report, ask
        self.settings = settings or Settings()
        self.rescan = settings is not None
        self.secrets, self.pc = store.load_secrets(), store.load_pc()
        self.before: _Before | None = None
        self.step, self.notes, self.left, self.missing = "", [], [], []
        self.reader: identity.Reader | None = None
        self.database, self.marks = identity.Database(), []
        self.major, self.system_name = self.settings.influx_major, socket.gethostname()
        self.files: dict[str, Path] = {}
        self.restart, self.services = False, rootpart.installed_version() is not None
        self.newest: float | None = None
        self.grafana_version = ""
        self.program = paths.app_dir(program.version()) if self.rescan else program.HERE
        self.stage = Path()
        self.new_name = False                                   # nobody had this PC's name: registered before the collector starts
        self.published: dashboards.Before | None = None         # what publish and commit changed, to take it back
        self.old_days: Callable[[], None] | None = None
        self.new_days: int | None = None                        # of history in a database that is made now, when somebody chose them
        self.first = False                                      # the first install, which is not done: see chosen

    def report(self, state: str, detail: str = "", done: int = 0, size: int = 0) -> None:
        _tell(self.tell, Step(self.step, STEPS[self.step], state, detail, done, size))

    def note(self, text: str) -> None:
        if text not in self.notes:
            self.notes.append(text)

    def go(self, steps: Sequence[str]) -> Result:
        for path in paths.data_dir().glob(".setup-*"):         # of a run that was killed: only one runs at a time
            shutil.rmtree(path, ignore_errors=True)
        for path in store.drafts(_written()):
            with contextlib.suppress(OSError):
                path.unlink()
        with tempfile.TemporaryDirectory(prefix=".setup-", dir=paths.data_dir()) as stage:
            self.stage = Path(stage)
            try:
                for self.step in steps:
                    self.report("running")
                    try:
                        detail = getattr(self, "_" + self.step)() or ""
                    except _Skip as skip:
                        self.report("skipped", str(skip))
                    else:
                        self.report("done", detail)
            except BaseException as error:                  # Ctrl+C as well
                with _undisturbed():
                    self._failed(error)
            with _undisturbed():
                return self._finish()

    def _failed(self, error: BaseException) -> None:
        """Go back to what was there, and raise what people can read."""
        known = isinstance(error, (SetupError, rootpart.RootPartError, *ERRORS))
        text = str(error) if known else store.problem(error) if isinstance(error, OSError) else ""
        if text and _disk_full():           # the cause, which a server or another program tells in its own words, if at all
            text = store.DISK_FULL
        self.report("failed", text or type(error).__name__)
        self._take_back_history()
        if self.before:
            _sent_file().unlink(missing_ok=True)        # cut off from here on, the next run goes on going back
            if rootpart.installed_version() != self.before.data["root"]:            # also when Ctrl+C came as it ended
                self.left.append("the new system services" + ("" if self.before.settings() else ", which do nothing without the collector"))
        self._take_back()                       # first what is on the servers: those on this PC still run
        if self.before:
            self.left += self._stays()
            try:
                self.left += self.before.go_back()
            except SetupError as second:
                raise SetupError(f"{text or type(error).__name__} Going back to what was there failed too: {second} Run this again.",
                                 self.step, self.left) from error
            self._take_back_accounts()          # now that nothing on this PC names them
            if self.first and not installed():
                self.left.append(f"what was chosen for this setup{', with its sign-ins' if self.settings.mode == EXISTING else ''}, for the next one")
        if self.before or self.published:
            self.report("undone", "What was there before is back." + (f" Still there: {', '.join(self.left)}." if self.left else ""))
        if self.before:
            self.before.close()                 # once it is said: without the note nobody knows any more what is still there
        if text:
            raise SetupError(text, self.step, self.left) from error
        raise error

    def _stays(self) -> list[str]:
        """What this run, or the one that was cut off before it, made and does not take back."""
        note, was, left = self.before.data, self.before.settings(), []
        if not note["data"] and _has_data():
            left.append(f"what InfluxDB and Grafana on this PC keep in {_data_places()}, for the next setup")
        pc = self.before.pc()
        for name, url, database in note["recorded"]:
            if not (was and pc and (pc.name, was.influx_url, was.database) == (name, url, database)):
                left.append(f"what was recorded meanwhile as {name} in the database {database}")
        return [*note["stays"], *(f"the name {name} in the database {database}" for name, url, database in note["registered"]), *left]

    def _take_back_history(self) -> None:
        """First of all, as InfluxDB deletes what is older within the hour."""
        if self.old_days:
            try:
                self.old_days()
            except localstack.StackError as error:
                self.left.append(f"the new length of history, {self.choices.days} days ({error})")

    def _take_back(self) -> None:
        """What was changed on the servers, newest first. What does not work is named in left: a server that is gone stops nothing."""
        if self.published:
            self.left += dashboards.put_back(self._grafana(), self.published)
        if self.before:
            for made in self.before.data["published"]:
                if made.get("older"):
                    here = web.address(made["grafana"]) == web.address(self.settings.grafana_url)
                    found = [f"the new dashboards and folders in Grafana at {web.address(made['grafana'])}"]
                    if here:
                        found = dashboards.still_there(self._grafana(), made)
                    self.left += [one for one in found if one not in self.left]
            self._take_back_registration()

    def _take_back_registration(self) -> None:
        """The newest registration counts: so the one from before is written again."""
        was, pc, note = self.before.settings(), self.before.pc(), self.before.data
        here = (self.settings.influx_url, self.settings.database)
        lines = [identity._line("wtf_pc", one["host"], one["row"], time.time_ns()) + "\n"
                 for one in note["unregister"] if (one["url"], one["database"]) == here]
        new = [name for name, *place in note["registered"] if tuple(place) == here]
        known = any((r.get("host"), r.get("id")) == (pc.name, pc.id) for r in self.database.registrations) if pc else False
        if new and pc and pc.name not in new and (known or was and (was.influx_url, was.database) == here):
            lines.append(self._registration(pc, was.version if was else self.settings.version, host=pc.name, time_ns=time.time_ns()))
        lost = [one["database"] for one in note["unregister"] if (one["url"], one["database"]) != here]
        if lines:
            try:
                self._influx(self.secrets.influx_write).write(self.settings.database, "".join(lines))
            except web.ClientError:
                lost.append(self.settings.database)
        self.left += [f"this PC's registration in the database {database}" for database in dict.fromkeys(lost)]

    def _take_back_accounts(self) -> None:
        """First the datasources: one that stays keeps the account it reads with, or every later setup would fail on it."""
        note, stay = self.before.data, []
        for made in reversed(note["datasources"]):
            if name := self._datasource(made, delete=not made.get("older")):
                self.left.append(f"the datasource {name} in Grafana")
                stay.append({**made, "name": name})
        note["datasources"] = stay
        rest = self._drop_logins(note["logins"])
        self.left += [f"the InfluxDB account {login['name']}" for login in rest]
        settings, secrets, choices = chosen()
        gone = {login["name"] for login in note["logins"] if login not in rest} & {*(settings.accounts if settings else ())}
        if gone:                                    # a full disk: the next run finds that they are no good
            with contextlib.suppress(OSError):
                _keep_chosen(replace(settings, accounts=tuple(a for a in settings.accounts if a not in gone)),
                             replace(secrets, **{f"influx_{name.rpartition('_')[2]}": Login() for name in gone}), choices)
        with contextlib.suppress(OSError):          # a full disk: the next run finds that they are gone
            self.before.save(logins=rest)

    def _datasource(self, made: dict, delete: bool = False) -> str:
        """The name of a datasource that this run, or one that was cut off, made, when it is still there or that cannot be seen, else ''."""
        if web.address(self.settings.grafana_url) != web.address(made["grafana"]):
            return made["name"]
        try:
            client = self._grafana()
            there = self._datasources(client)
            for one in there or []:
                name, uid = str(one.get("name")), str(one.get("uid"))
                # Cut off before its ID was noted: by what it reads, and its name.
                new = "uid" not in made and uid not in made["there"] and grafana._points_there(one, made["influx"], made["database"])
                if uid == made.get("uid") or new and re.fullmatch(re.escape(made["name"]) + r"( \d+)?", name):
                    if not delete or _grafana_call(client, self.secrets.grafana, "api/datasources/uid/" + quote(uid, safe=""), "DELETE").status != 200:
                        return name
        except web.ClientError:
            there = None
        return made["name"] if there is None else ""

    def _datasources(self, client: Grafana) -> list[dict] | None:
        """All of them; None when this account may not see them, and so cannot add one either."""
        answer = _grafana_call(client, self.secrets.grafana, "api/datasources")
        found = answer.json() if answer.status == 200 else None
        return found if isinstance(found, list) else None

    def _drop_logins(self, logins: Sequence[dict]) -> list[dict]:
        """Delete accounts that setup made, and return those that stay. Nothing else deletes one, and this none that is still in use: by the
        settings and the collector that are on this PC now, or by a datasource in Grafana. It may stay for want of an administrator too."""
        settings, secrets, mine = store.load_settings(), store.load_secrets(), {}
        for name in ("influx_user", "influx_token"):
            with contextlib.suppress(OSError):
                mine[name] = (collector.secrets_dir() / name).read_text(encoding="utf-8")
        used = {*(settings.accounts if settings else ()), secrets.influx_write.user, secrets.influx_read.user, mine.get("influx_user")}
        unknown = mine.get("influx_token", secrets.influx_write.token) != secrets.influx_write.token     # a token does not tell its name
        return [login for login in logins if login["name"] in used or unknown and login["name"].endswith("_write")
                or self._read_by_grafana(login) or not self._drop_login(login)]

    def _read_by_grafana(self, login: dict) -> bool:
        """Whether a datasource signs in with this account, or may. Grafana tells the name of an account, but nothing of a token: that one
        belongs to the datasource that setup made for the same database."""
        if not login["name"].endswith("_read"):
            return False
        if any((made["influx"], made["database"]) == (login["url"], login["database"]) for made in self.before.data["datasources"]):
            return True
        there = None
        if self.settings.grafana_url:
            with contextlib.suppress(web.ClientError):
                there = self._datasources(self._grafana())
        return bool(self.settings.grafana_url and login.get("older")) if there is None else any(one.get("user") == login["name"] for one in there)

    def _drop_login(self, login: dict) -> bool:
        """Delete an account or token that setup made. Only an administrator may, whose sign-in is not stored."""
        if not self.choices.influx_admin or web.address(login["url"]) != web.address(self.settings.influx_url):
            return False
        admin, name = self._influx(self.choices.influx_admin), login["name"]
        try:
            if admin.major == 1:
                if any(row.get("user") == name for row in admin.query("", "SHOW USERS")):
                    admin.query("", f"DROP USER {quote_ident(name)}")
            elif admin.major == 2:
                found = admin._json("GET", "/api/v2/authorizations?org=" + quote(self.settings.org, safe=""))[1].get("authorizations") or []
                for one in found:
                    if str(one.get("description", "")).startswith(f"wintelefluxana {name} ("):
                        admin._request("DELETE", "/api/v2/authorizations/" + quote(str(one["id"]), safe=""))
            else:
                admin._request("DELETE", "/api/v3/configure/token?token_name=" + quote(f"wintelefluxana-{name}", safe=""), accept=(404,))
        except web.ClientError:
            return False
        return True

    # ------------------------------------------------------------------ the checks

    def _check(self) -> str:
        c = self.choices
        if sys.platform != "linux" or platform.machine() != "x86_64":
            raise SetupError("LTFA is for 64-bit Linux on a PC (x86_64).")
        for folder in (paths.home(), paths.data_dir(), paths.config_dir()):
            if _BAD_IN_A_PATH.search(str(folder)):
                raise SetupError(f"The folder {str(folder)!r} has a character in its name that the services cannot use.")
        collector.check_manager()
        _no_benchmark("Nothing was changed.")
        was = store.load_settings()
        there = program.current() or (was.version if was else "")       # the settings can be those of an upgrade that was cut off early
        if _number(there) > _number(program.version()):
            raise SetupError(f"LTFA {there} is installed, which is newer than this one ({program.version()}). Nothing was changed.")
        if was is None and (failed := chosen())[0]:
            was, self.secrets, _ = failed
        self._merge(was)
        if _system_id() != "steamos":
            self.note("LTFA is made for SteamOS. On this system some parts may not work.")
        details = [self._space()]
        if self.settings.mode == EXISTING:
            self._check_servers()
        else:
            details.append(self._ports())
        if not any(chip == "amdgpu" for chip in collector._chips()):
            self.note("No AMD graphics card was found. Others are not supported yet: its sensors and the frame rates may be missing.")
        if self.settings.system_services and rootpart.has_password() is False:
            self.note("This account has no password, so the system services cannot be installed. " + rootpart.SET_PASSWORD)
        return ", ".join(d for d in details if d)

    def _merge(self, was: Settings | None) -> None:
        """What is wanted: the choices, else what the install has, else what a prototype had, else the defaults."""
        c, old = self.choices, collector.prototype() if was is None else None
        if c.pc_name and c.continue_pc:
            raise SetupError("Give --pc-name or --continue-pc, not both: a name of its own, or another PC's history.")
        if c.pc_name and (why := identity.name_problem(c.pc_name)):
            raise SetupError(f"--pc-name {c.pc_name!r} cannot be used: {why}")
        if c.mode not in ("", LOCAL, EXISTING):
            raise SetupError("The servers are 'local' or 'existing'.")
        if c.dashboards is not None and (wrong := [k for k in c.dashboards if k not in dashboards.KINDS]):
            raise SetupError(f"There is no dashboard {', '.join(wrong)}. Choose from {', '.join(dashboards.KINDS)}.")
        mode = _mode(c, was)
        new = was or Settings()
        if mode == LOCAL:
            if c.influx_url or c.grafana_url or c.influx_admin or c.influx_write or c.influx_read or c.grafana or c.org:
                raise SetupError("Addresses and sign-ins are for existing servers. InfluxDB and Grafana on this PC get their own.")
            if not was or was.mode != LOCAL:
                new, self.secrets = replace(Settings(), dashboards=new.dashboards, system_services=new.system_services), Secrets()
            new = replace(new, lan=new.lan if c.lan is None else c.lan, database=c.database or new.database)
        else:
            if c.lan is not None or c.data_folder:
                raise SetupError("Sharing Grafana and a folder for the data are for InfluxDB and Grafana on this PC.")
            if not was or was.mode != EXISTING:
                new = replace(Settings(), dashboards=("Canvas", "Full", "AllPCs"), system_services=new.system_services)
                self.secrets = Secrets()
            if old:
                self.note("The settings of the prototype were taken over.")
                new = replace(new, influx_url=old.influx_url, database=old.database or new.database)
                self.secrets = replace(self.secrets, influx_write=old.login)
            new = self._other_servers(new)
        if c.dashboards is not None:
            new = replace(new, dashboards=tuple(k for k in dashboards.KINDS if k in c.dashboards))
        if c.days is not None:
            if c.days < 0:
                raise SetupError("The days of history cannot be negative.")
            if mode == EXISTING:                    # for a local database: when it has them
                new = replace(new, days=c.days)
        if c.system_services is not None:
            new = replace(new, system_services=c.system_services)
        self.settings = replace(new, mode=mode, version=program.version())

    def _other_servers(self, new: Settings) -> Settings:
        """Addresses and sign-ins of existing servers. A sign-in is never sent to another address than the one it was given for."""
        c, was = self.choices, new
        if c.influx_url:
            url = web.base_url(c.influx_url)
            if web.address(url) != web.address(new.influx_url):
                self.secrets = replace(self.secrets, influx_write=Login(), influx_read=Login())
                new = replace(new, accounts=())
            new = replace(new, influx_url=url)
        if c.grafana_url is not None:
            url = web.base_url(c.grafana_url) if c.grafana_url else ""
            if web.address(url) != web.address(new.grafana_url):
                self.secrets = replace(self.secrets, grafana=Login())
                new = replace(new, datasource=Settings.datasource, datasource_uid="", link="")
            new = replace(new, grafana_url=url)
        self._not_its_own(new)
        if not new.influx_url:
            raise SetupError("Give the address of InfluxDB: --influx-url http://server:8086")
        if c.influx_url and web.address(c.influx_url) != web.address(was.influx_url) or c.database and c.database != was.database:
            new = replace(new, datasource=Settings.datasource, datasource_uid="", link="")          # Grafana's for the old one is not for this
        own = {"_write": not c.influx_write, "_read": not c.influx_read}
        new = replace(new, database=c.database or new.database, org=c.org or new.org,
                      accounts=tuple(a for a in new.accounts if own.get(a[a.rfind("_"):])))
        self.secrets = Secrets(c.influx_write or self.secrets.influx_write, c.influx_read or self.secrets.influx_read,
                               c.grafana or self.secrets.grafana)
        if new.grafana_url and not self.secrets.grafana:
            raise SetupError("Give a service-account token for Grafana (--grafana-token-file), or a user name and password.")
        return new

    @staticmethod
    def _not_its_own(new: Settings) -> None:
        """An existing server is never one of LTFA's own on this PC, whatever its address is called: setup removes those when others are used.
        Nor does one of the two go with another server: each only knows the other one's sign-ins."""
        found = {name: web.address(url) for url in (new.influx_url, new.grafana_url) if url and (name := localstack.served_at(url))}
        if found:
            own = " and ".join(f"{name} at {url}" for name, url in found.items())
            raise SetupError(f"{own} {'is' if len(found) == 1 else 'are'} LTFA's own on this PC, and the two on this PC only work with each other. To use "
                             f"them, run {paths.command_name()} setup --local, without addresses. Or give the addresses of other servers"
                             f"{' (without a Grafana: --grafana-url with an empty text)' if [*found] == ['Grafana'] else ''}. Nothing was changed.")

    def _space(self) -> str:
        need = space_needed(self.settings.mode)
        place = paths.tools_dir()
        free = shutil.disk_usage(_existing(place)).free
        if free < need:
            raise SetupError(f"Not enough free space: {_size(need)} are needed for {place}, and {_size(free)} are free."
                             + (" With servers on another PC it is less." if self.settings.mode == LOCAL else ""))
        if self.choices.data_folder:
            _check_folder(self.choices.data_folder)
        return f"{_size(free)} free, {_size(need)} needed"

    def _ports(self) -> str:
        """Only to say it early: the servers take the next free port by themselves."""
        if localstack.installed():
            return ""
        taken = [f"{first} is in use by another program, so {name} gets {port}" for name, first in
                 (("InfluxDB", localstack.INFLUXDB_PORT), ("Grafana", localstack.GRAFANA_PORT)) if (port := localstack.free_port(first)) != first]
        for text in taken:
            self.note(f"Port {text}.")
        return ", ".join(f"port {t}" for t in taken)

    def _influx(self, login: Login) -> Influx:
        return Influx(self.settings.influx_url, login.user, login.password, login.token, self.settings.org)

    def _check_servers(self) -> None:
        """Both existing servers, with every sign-in that was given, before anything is changed."""
        s, c = self.settings, self.choices
        write, read, admin = self.secrets.influx_write, self.secrets.influx_read, c.influx_admin
        first = admin or write or read
        self.major = self._influx(first).major
        self.settings = s = replace(s, influx_major=self.major)
        if self.major == 2 and not s.org:
            raise SetupError("InfluxDB 2.x needs the name of the organization: --org NAME")
        collector._toml(s.influx_url), collector._toml(s.database), collector._toml(s.org)
        names = [s.database]
        if admin:
            names = self._influx(admin).databases()
            if self.major == 1:
                self._influx(admin).query("", "SHOW USERS")         # only an administrator may
            if s.database not in names:
                self.note(f"The database {s.database} did not exist and was made.")
        elif write or self.major == 1:
            if not _can_write(self._influx(write), s.database):
                raise SetupError(f"The InfluxDB sign-in may not write to the database {s.database}, or there is no such database. Give "
                                 "one that can, or an administrator's (--influx-admin-user), with which setup makes what is needed.")
        else:
            raise SetupError("Give a token for InfluxDB that can write (--influx-token-file), or an administrator's "
                             "(--influx-admin-token-file), with which setup makes what is needed.")
        if read and s.database in names:
            try:
                self._influx(read).query(s.database, _probe(self.major))
            except web.ClientError as error:
                # One that is saved from before may be for another database: an administrator makes a new one then.
                if c.influx_read or not admin or not identity.cannot_read(error):
                    raise SetupError(f"The InfluxDB sign-in for reading cannot read the database {s.database}: {error} Give one that can "
                                     "(--influx-read-user), or an administrator's (--influx-admin-user).") from None
        if web.unencrypted(s.influx_url):
            self.note("The sign-in for InfluxDB crosses your network unencrypted (http).")
        if s.grafana_url:
            self._check_grafana(admin, read, write)

    def _check_grafana(self, admin: Login, read: Login, write: Login) -> None:
        s = self.settings
        client = self._grafana()
        health = client.health()
        self.grafana_version = health["version"]
        if not health["can_write"]:
            raise SetupError("The Grafana account may not save dashboards. Use one with the Editor role, or Admin to add the datasource.")
        if health["unencrypted"]:
            self.note("The sign-in for Grafana crosses your network unencrypted (http).")
        if not read and not admin and (write or self.major > 1) and not self._has_datasource(client):
            raise SetupError(f"Grafana has no datasource for the database {s.database} yet. To add it, give an InfluxDB sign-in that can only read "
                             "(--influx-read-user or --influx-read-token-file), or an administrator's.")

    # ------------------------------------------------------------------ the changes

    def _download(self) -> str:
        # The first change: from here on the next run can finish this one, and a failure goes back.
        new = not any(path.exists() for path in (paths.settings_file(), _note_file(), _chosen_file()))
        try:
            if new:
                _keep_chosen(self.settings, self.secrets, self._given())
            self.before = _Before.note()
        except BaseException:
            if new:
                _chosen_file().unlink(missing_ok=True)
            raise
        self._go_on_as_chosen()
        self._save()
        for name in ("telegraf", "powershell"):
            downloads.fetch(name, paths.tools_dir(), lambda done, size, name=name: self.report("running", name, done, size))
        return "Telegraf and PowerShell are in place"

    def _keep_first(self) -> None:
        """Once the install works this run changes it, and when that fails what was chosen before counts."""
        if not self._has_install():
            _keep_chosen(self.settings, self.secrets, self.before.data["choices"])

    def _has_install(self) -> bool:
        """Whether there is an install to go back to."""
        return bool(self.before.data["files"].get(str(paths.settings_file())))

    def _save(self) -> None:
        """The sign-ins first: settings without theirs would be those of an install that needs none."""
        self._keep_first()
        store.save_secrets(self.secrets)
        store.save_settings(self.settings)

    def _chose(self, **more: object) -> None:
        """What became known of the choices meanwhile."""
        self.before.save(choices=self.before.data["choices"] | more)
        self._keep_first()

    def _given(self) -> dict:
        """What this run was given of UNSAVED, as the note has it, and for which database."""
        c = self.choices
        given = {name: value for name in UNSAVED if (value := getattr(c, name)) not in (None, "")}
        if c.data_folder:
            given["data_folder"] = str(c.data_folder)
        return given | ({"another_pc": True} if c.another_pc else {}) | {"place": [self.settings.mode, self.settings.database]}

    def _go_on_as_chosen(self) -> None:
        """What was chosen for a run that was cut off, or for a first install that failed, and nothing on this PC shows yet, counts as long as
        nothing else is chosen."""
        c, given, then = self.choices, self._given(), dict(self.before.data.get("choices") or chosen()[2])
        self.first = not self._has_install() or _chosen_file().exists()
        other = set() if self.first else {"dashboards"}
        if not self.before.older and self._has_install() or c.pc_name or c.continue_pc or c.another_pc:
            other |= {"pc_name", "continue_pc", "another_pc"}
        if not (self.before.older or self.first) or given["place"][0] != LOCAL:
            other |= {"days", "data_folder"}
        elif then.get("place") != given["place"]:   # another database
            other.add("days")
        now = {name: value for name, value in then.items() if name not in other} | given
        self.before.save(choices=now)
        self.new_days, folder = now.get("days"), now.get("data_folder")
        if folder and not c.data_folder:
            _check_folder(Path(folder))
        # The days are not among them: they could shorten the history of a database that is there. See _local_servers.
        self.choices = replace(c, data_folder=Path(folder) if folder else None,
                               **{n: now[n] for n in ("pc_name", "continue_pc", "another_pc", "tray", "side_menu") if n in now})
        if self.first and "dashboards" in now:
            self.settings = replace(self.settings, dashboards=tuple(k for k in dashboards.KINDS if k in now["dashboards"]))

    def _program(self) -> str:
        self.program, self.restart = program.install()
        return f"version {program.version()}"

    def _servers(self) -> str:
        return self._local_servers() if self.settings.mode == LOCAL else self._existing_servers()

    def _local_servers(self) -> str:
        c, s = self.choices, self.settings
        self.before.save(servers=True)
        if c.data_folder:
            _link_data(c.data_folder)

        def made(database: str) -> None:
            if self.before.data["data"]:            # a first install's data is named as a whole
                self.before.add("stays", f"the new database {database} in InfluxDB on this PC")
            self._chose(made=database)
        stack = localstack.install(s.lan, database=s.database, days=s.days if self.new_days is None else self.new_days, undoable=True, made=made,
                                   progress=lambda name, done, size: self.report("running", name, done, size))
        kept = Path(paths.influxdb_data_dir() / "secrets")
        login = {name: Login(name, (kept / name).read_text(encoding="utf-8").strip()) for name in (localstack.ADMIN, localstack.READER)}
        # The stack's own account reads and writes. Telegraf gets one that can only write.
        write = self.secrets.influx_write
        if write.user != LOCAL_WRITER or not write.password:
            write = Login(LOCAL_WRITER, random.token_urlsafe(24))
        self.settings = s = replace(s, influx_url=stack.influx_url, influx_major=1, database=stack.database, grafana_url=stack.grafana_url,
                                    datasource_uid=stack.datasource_uid, lan=stack.lan, days=stack.days)
        then, now = self.new_days, stack.days
        if self.first and c.days is None and None not in (then, now) and (self.before.data["choices"].get("made") == s.database or not then or 0 < now < then):
            self.choices = replace(c, days=then)    # the last step sees to it: nothing from before this install is lost by that
        admin = self._influx(login[localstack.ADMIN])
        admin.create_user(write.user, write.password, s.database, "write", reset=True)
        self.secrets = Secrets(write, login[localstack.READER], Login(token=stack.grafana_token))
        self.major, self.grafana_version = 1, downloads.pins()["grafana"].version
        self._after_servers()
        if s.lan:
            self.note("Grafana is shared with your home network over http, so its password crosses that network unencrypted. Other "
                      f"devices open it at http://<address of this PC>:{s.grafana_url.rpartition(':')[2]}")
        self.note(f"Grafana's user is admin; its password is in {paths.grafana_data_dir() / 'secrets/admin-password'}")
        return f"InfluxDB at {s.influx_url}, Grafana at {s.grafana_url}"

    def _existing_servers(self) -> str:
        s, c = self.settings, self.choices
        if c.influx_admin:
            admin = self._influx(c.influx_admin)
            new = s.database not in admin.databases()
            try:
                admin.create_database(s.database, s.days or 0)
            finally:
                if new:                         # also when only its second half failed
                    with contextlib.suppress(web.ClientError):
                        if s.database in admin.databases():
                            self.before.add("stays", f"the new database {s.database}")
            write, read = self.secrets.influx_write, self.secrets.influx_read
            if not write or not _can_write(self._influx(write), s.database):
                self._make_login(admin, "write")
            if not read or not self._may_read(read):
                self._make_login(admin, "read")
            s = self.settings
        if s.grafana_url:
            client, read = self._grafana(), self.secrets.influx_read
            there, noted = self._datasources(client), self.before.data["datasources"]
            place = {"grafana": client.root, "influx": s.influx_url, "database": s.database}
            others = [made for made in noted if not place.items() <= made.items()]
            new = {**place, "there": [d.get("uid") for d in there or []], "name": s.datasource}
            if there is not None and others == noted:           # else one of a run that was cut off is noted
                self.before.add("datasources", new)
            uid = client.ensure_datasource(s.influx_url, s.database, self.major, user=read.user, password=read.password,
                                           token=read.token or "none" if self.major > 1 else "", name=s.datasource)
            if there is not None:
                self.before.save(datasources=noted if uid in new["there"] else [*others, {**new, "uid": uid, "name": client.datasource_name}])
            self.settings = s = replace(s, datasource=client.datasource_name, datasource_uid=uid, grafana_url=client.root)
            try:
                self._through_grafana()(_probe(self.major))
            except web.ClientError as error:
                raise SetupError(f"Grafana cannot read InfluxDB with its datasource '{s.datasource}': {error} Correct the datasource in "
                                 "Grafana, or delete it and give setup an InfluxDB sign-in that can only read.") from None
        self._after_servers()
        if self.major == 3:
            self.note("InfluxDB 3 Core has only tokens that can do everything, so the collector's and Grafana's are not limited.")
        elif self.secrets.influx_read and _can_write(self._influx(self.secrets.influx_read), s.database):
            self.note("The InfluxDB sign-in for reading can also write. One that can only read is safer.")
        if self.major < 3 and self.secrets.influx_write and self._can_read(self.secrets.influx_write):
            self.note("The collector's InfluxDB sign-in can also read. One that can only write is safer.")
        return f"InfluxDB {self.major}.x at {web.address(s.influx_url)}" + (f", Grafana at {web.address(s.grafana_url)}" if s.grafana_url else "")

    def _make_login(self, admin: Influx, right: str) -> None:
        """An account with a name of its own, so that no other PC's is touched. Saved at once: the next run uses it when this one is cut off."""
        name = f"ltfa_{random.token_hex(4)}_{right}"
        self.before.add("logins", {"url": self.settings.influx_url, "database": self.settings.database, "name": name})
        made = admin.create_user(name, random.token_urlsafe(24), self.settings.database, right)
        self.secrets = replace(self.secrets, **{f"influx_{right}": Login(made.user, made.password, made.token)})
        self.settings = replace(self.settings, accounts=(*(a for a in self.settings.accounts if not a.endswith("_" + right)), name))
        self._save()

    def _may_read(self, login: Login) -> bool:
        try:
            self._influx(login).query(self.settings.database, _probe(self.major))
        except web.ClientError as error:
            if not identity.cannot_read(error):
                raise
            return False
        return True

    def _after_servers(self) -> None:
        self._save()
        self.reader = self._find_reader()
        self._look()

    def _services(self) -> str:
        """The part that runs as root. Setup goes on without it, and says what is then missing."""
        version, there = program.version(), rootpart.installed_version()
        if not self.settings.system_services:
            self.services = False
            raise _Skip("left out, as chosen" + ("; those that are there are removed at the end" if there else ""))
        if there and (_number(there) > _number(version) or there == version) and _all_active():
            return f"version {there} is running"
        if rootpart.has_password() is False:
            raise _Skip("this account has no password; setup goes on without them")
        self.report("running", "The system asks for your password now")
        keys = [key.key for key in self.database.keys]      # for this PC's hardware marks, one under each, which root alone can make
        try:
            # Only a first install trusts the package that was started. After that, also for a repair, root gets the release itself: any
            # program of the user can change the user's folder. A file that the person names is the exception.
            if there and not self.choices.package:
                self.marks = rootpart.update_root_part(version, keys)
            else:
                self.marks = rootpart.install_root_part(*self._package(), keys)
        except rootpart.RootPartError as error:
            # After Ctrl+C or a closed prompt: what counts is what is there now.
            if rootpart.installed_version() != version or not _all_active():
                if error.reason in ("changed", "busy"):
                    raise
                self.services = rootpart.installed_version() is not None
                done, why = "installed" if not there else "repaired" if there == version else "updated", str(error).splitlines()[0]
                self.note(f"The system services were not {done}: {why}" + ("" if error.reason == "unpublished" else f" Run {paths.command_name()} setup again for that."))
                raise _Skip(f"not {done}: {why}") from None
        self.services = True
        return f"version {rootpart.installed_version()} is running"

    def _package(self) -> tuple[Path, str]:
        package = self.choices.package
        if not package:
            return program.root_package(self.stage)
        try:
            words = Path(f"{package}.sha256").read_text(encoding="ascii").split()
        except (OSError, UnicodeDecodeError):
            words = []
        if not words:
            raise SetupError(f"The checksum {package}.sha256 is missing. Download it beside the package.")
        return package, words[0]

    def _pc(self) -> str:
        """Under which name the data goes: docs/data-model.md, "Which PC is this"."""
        cpu, gpu = collector.hardware()
        c, pc, was, wanted = self.choices, self.pc, self.before.data["files"] if self.before else {}, self.system_name
        if was.get(str(paths.settings_file())):
            name = pc.name if pc else self.system_name
        elif was.get(str(paths.telegraf_conf())) and not was.get(str(collector.registration_file())):
            # The prototype, which never registered a PC: it knew no IDs, and sent the system's own name. An ID that a failed run kept is this
            # install's only when it was registered under the name that is wanted now.
            name = self.system_name
            if pc and (c.pc_name or c.continue_pc or name) != pc.name:
                pc = None
        else:
            # An ID without an install (an uninstall that kept the data, a setup that failed): the database knows its name. One that does
            # not know this PC gets the name that it had, as the system's.
            name = pc.name if pc and not self.database.readable else ""
            wanted = pc.name if pc else self.system_name
        here = identity.Here(wanted, identity.new_id(), id=pc.id if pc else "", name=name, marks=tuple(self.marks), cpu=cpu, gpu=gpu)
        got = identity.answer(here, self.database, pc_name=c.pc_name, continue_pc=c.continue_pc, pick=c.another_pc, ask=self.ask,
                              again=self._read_pcs, say=lambda text: self.report("running", text))
        if c.another_pc:                            # answered: the next run does not ask again
            self._chose(another_pc=False, **{"continue_pc" if got.action == "continue" else "pc_name": got.name})
        if not got.checked:
            why = f"the look-up failed{identity.because(self.database.problem)}" if self.database.failed else "no sign-in here can read the database"
            self.note(f"Whether another PC already uses the name {got.name} could not be checked: {why}.")
        if got.shared:
            self.note(f"Another PC also stores its data as {got.name}, so both mix. Give one of them a name of its own: {paths.command_name()} setup --pc-name NAME")
        if got.running:
            self.note(f"Values for {', '.join(got.running)} still arrive from elsewhere: stop the other install, or both mix.")
        if self.database.looked_back and got.reason != "own-id":
            self.note(identity.looked_back(self.database))
        key = self.database.keys[0] if self.database.keys else None
        kept = self.pc.mark if self.pc and key and self.pc.key == key.key else ""
        mark = self.marks[0] if self.marks and self.marks[0] else kept          # '': root could not make one under that key
        self.pc = Pc(got.id, got.name, mark, key.key if key else "", key.created if key else 0)
        self.new_name = got.action == "register"
        return {"continue": f"goes on as {got.name}", "keep": f"stays {got.name}"}.get(got.action, got.name)

    def _look(self) -> None:
        """What the database knows about PCs, and its key for hardware marks, which has to be there before root makes one."""
        if not self.reader:
            self.database = identity.Database()
            return
        self.database = self._read_pcs()
        if self.database.readable and not self.database.keys:
            writer = self._influx(self.secrets.influx_write)
            keys = identity.ensure_key(self.reader, lambda text: writer.write(self.settings.database, text), self.major,
                                       self.pc.name if self.pc else self.system_name)
            self.database = replace(self.database, keys=keys)

    def _read_pcs(self) -> identity.Database:
        return identity.read_database(self.reader, self.major, self.system_name, collector.hardware()[1]) if self.reader else identity.Database()

    def _registration(self, pc: Pc | None = None, version: str = "", **more: object) -> str:
        pc = pc or self.pc
        key = identity.Key(pc.key, pc.created) if pc.key else None
        model = "; ".join(h for h in collector.hardware() if h)
        return identity.registration(pc.id, self.system_name, version or program.version(), pc.mark, model, key, **more)

    def _collector(self) -> str:
        s, pin = self.settings, downloads.pins()["telegraf"]
        telegraf = paths.tools_dir() / f"{pin.name}-{pin.version}" / pin.executable
        # A name that nobody had is registered before the first value is stored under it, so that the next setup knows both after a
        # failure. One that is there already changes hands in the last step: until then the collector repeats what it repeated before.
        # The ID is on the disk before the database has it: a PC that lost its ID would find its own name taken.
        place, was = [self.pc.name, s.influx_url, s.database], self.before.pc()
        self.before.add("recorded", place)
        if self.new_name:
            self.before.add("registered", place)
        store.save_pc(self.pc)
        if self.new_name:
            self._influx(self.secrets.influx_write).write(s.database, self._registration(host=self.pc.name, time_ns=time.time_ns()))
        same = was and (was.id, was.name) == (self.pc.id, self.pc.name) and collector.registration_file().exists()
        repeated = self._registration() if self.new_name else collector.registration_file().read_text(encoding="utf-8") if same else ""
        changed = collector.configure(s, self.pc.name, self.secrets.influx_write, repeated, telegraf, self.program)
        # What an older collector sends as it stops is not newer than this. When this run is cut off, newer values tell that it works.
        self.before.sent(time.time() + 20)
        collector.start(restart=changed or self.restart)
        # What an older collector sent as it stopped is there now. Newer than that comes from this one; no clock is compared.
        with contextlib.suppress(web.ClientError):
            self.newest = _last_value(self.reader, self.major, self.pc.name) or 0 if self.reader else None
        return "running"

    def _scan(self) -> str:
        if self.services:
            self.report("running", "Waiting for the system services' first values")
            self.missing = collector.wait_for_services()
        else:
            self.missing = collector.missing(False)
        collector.scan(self.stage / "scan.json", self.program)
        if not self.services and rootpart.installed_version():
            collector.drop_services(self.stage / "scan.json")
        found = json.loads((self.stage / "scan.json").read_text(encoding="utf-8"))["readings"]
        return f"{len(found)} readings"

    def _dashboards(self) -> str:
        s, pin = self.settings, downloads.pins()["powershell"]
        if not s.dashboards:
            raise _Skip("none were chosen")
        kinds = s.dashboards
        if s.grafana_url and not self.grafana_version:
            self.grafana_version = self._grafana().health()["version"]
        if s.grafana_url and not dashboards.can_draw(self.grafana_version):
            kinds = tuple(k for k in kinds if k not in dashboards.DRAWN)
            self.note(f"The Canvas and phone overviews need Grafana 11.6 or newer, and this is {self.grafana_version}: they are left out.")
        if not kinds:
            raise _Skip("this Grafana can draw none of those chosen")
        made = dashboards.generate(self.stage / "scan.json", self.stage, self.pc.name if self.pc else self.system_name, kinds,
                                   paths.tools_dir() / f"{pin.name}-{pin.version}" / pin.executable, self.program, s.datasource)
        for problem in made.problems:
            self.note(problem)
        if not made.files:
            raise SetupError("No dashboard could be made. " + " ".join(made.problems))
        self.files = made.files
        return ", ".join(dashboards.TITLES[k] for k in made.files)

    def _publish(self) -> str:
        if not self.files:
            raise _Skip("there are none")
        if not self.settings.grafana_url:
            self.note(f"No Grafana was given. Import the dashboards in {_dashboards_dir()} by hand.")
            raise _Skip("no Grafana was given")
        client, host = self._grafana(), self.pc.name if self.pc else self.system_name
        self.published = dashboards.before(client, self.files, host)
        if self.before:
            self.before.add("published", {"grafana": client.root, **self.published.note()})
        sent = dashboards.publish(client, self.files, host, program.version(), lambda done, size: self.report("running", "", done, size))
        self.settings = replace(self.settings, link=sent.link)
        if "copied" in sent.actions.values():
            self.note("A dashboard was edited in Grafana and was left alone: the new one is beside it.")
        return ", ".join(f"{dashboards.TITLES[kind]} {action}" for kind, action in sent.actions.items())

    def _commit(self) -> str:
        """What cannot be taken back as if nothing had been, the shorter history last of all."""
        s, days = self.settings, self.choices.days if self.settings.mode == LOCAL else None
        if days is not None:
            self.settings = s = replace(s, days=days)
        with _undisturbed():
            store.save_settings(s)
            if self.pc:
                if not self.rescan:
                    newest = max((r for r in self.database.registrations if r.get("host") == self.pc.name), key=lambda r: str(r.get("time")), default=None)
                    if newest:
                        row = {f: str(newest.get(f) or "") for f in ("id", "platform", "os_name", "hardware", "model", "version")}
                        self.before.save(unregister=[{"url": s.influx_url, "database": s.database, "host": self.pc.name, "row": row}])
                    self._influx(self.secrets.influx_write).write(s.database, self._registration(host=self.pc.name, time_ns=time.time_ns()))
                store.write_file(collector.registration_file(), self._registration())       # from now on the collector repeats this
            if days is not None:
                self.old_days = localstack.keep_days(s.database, days)
        return ""

    def _verify(self) -> str:
        try:
            found = self._wait_for_values()
        except _Skip:
            self._arrived()
            raise
        self._arrived()
        return found

    def _arrived(self) -> None:
        """This install works. Cut off from here on, a later run no longer goes back to before it."""
        if self.before:
            self.before.sent(0, arrived=True)

    def _wait_for_values(self) -> str:
        if not self.reader:
            raise _Skip("no sign-in here can read the database")
        end, problem = time.monotonic() + ARRIVE, ""
        while time.monotonic() < end:
            try:
                last = _last_value(self.reader, self.major, self.pc.name)
            except web.ClientError as error:
                last, problem = None, str(error)
            if last and self.newest is None:            # the look at the start failed: then from this one on
                self.newest = last
            elif last and last > self.newest:
                return f"values of {self.pc.name} are in the database"
            time.sleep(1)
        if self.database.failed and problem:            # it was chosen to go on without the look-up
            raise _Skip(f"the database could not be searched: {problem}")
        raise SetupError(f"No value of this PC arrived in the database within {ARRIVE} seconds. {problem} To see why: "
                         "journalctl --user -u ltfa-telegraf".replace("  ", " "))

    def _finish(self) -> Result:
        """Everything works: nothing of this may turn that into a failure."""
        from . import control, sidemenu, tray

        def attempt(action: Callable[[], object], what: str = "Clearing up") -> None:
            try:
                action()
            except (OSError, SetupError, sidemenu.SideMenuError, *ERRORS) as error:
                self.note(f"{what}: {store.problem(error) if isinstance(error, OSError) else error}")

        if not self.rescan:
            attempt(self._retire_accounts)
            attempt(_Before.forget)             # from here on what was there before is being deleted
            attempt(localstack.finish)
        attempt(self._keep_dashboards)
        if not self.rescan:
            if self.settings.mode == EXISTING and localstack.installed():
                attempt(lambda: localstack.remove(False))
                self.note(f"InfluxDB and Grafana on this PC were removed. What they recorded stays in {paths.data_dir()}.")
            # Before the older program goes, which those that run now came from.
            again = f"could not be set up, and everything else works. To try it again, run {paths.command_name()} setup. The reason"
            menu = {True: again.replace(" setup. ", " setup --side-menu. "), None: again,
                    False: f"could not be removed, and everything else works. To try it again, run {paths.command_name()} setup --no-side-menu. The reason"}
            attempt(control.install, f"The control service, which the tray icon and the side menu use, {again}")
            attempt(lambda: tray.install(self.choices.tray), f"The tray icon {again}")
            attempt(self._side_menu, f"The side menu {menu[self.choices.side_menu]}")
            attempt(lambda: _chosen_file().unlink(missing_ok=True))
            attempt(program.finish)
            attempt(_remove_old_tools)
            attempt(self._remove_prototype)
            if not self.settings.system_services and rootpart.is_there():
                self._remove_services()
        elif not self.services and self.settings.system_services:
            self.note(f"The system services are not installed. Run {paths.command_name()} setup to add them.")
        return Result(self.settings, self.pc.name if self.pc else self.system_name, self.settings.link, tuple(self.missing), tuple(self.notes))

    def _side_menu(self) -> None:
        from . import sidemenu
        if self.choices.side_menu is False:         # also when it is off: a switch file of ours can be left that could not be deleted
            if left := sidemenu.remove(self.note):
                raise SetupError("; ".join(left))
        elif text := sidemenu.install(self.choices.side_menu):
            self.note(text)

    def _remove_services(self) -> None:
        """Last of all: it waits for a password, and only with another one could it be taken back."""
        self.report("running", "The system asks for your password now, to remove the system services")
        try:
            rootpart.remove_root_part()
        except rootpart.RootPartError as error:
            self.report("done", "the system services are still there")
            self.note(f"The system services are still there and run: {str(error).splitlines()[0]} To remove them, run "
                      f"{paths.command_name()} setup --no-system-services again.")
        else:
            self.report("done", "the system services are removed")
            self.missing = collector.missing(False)

    def _retire_accounts(self) -> None:
        """What this PC does not use any more, or never did, on existing servers: accounts of the database or server before this one, which
        Grafana may still read, and what a run that was cut off made."""
        was, now, note = self.before.settings(), self.settings, self.before.data
        here, found = (now.influx_url, now.database), []
        for made in note["datasources"]:
            if name := self._datasource(made):
                found.append(made)
                if (made["influx"], made["database"]) != here or now.mode == LOCAL:
                    self.note(f"The datasource {name} in Grafana at {web.address(made['grafana'])} stays: a setup that was cut off made it, and others "
                              "may use it by now.")
        note["datasources"] = found
        unused = self._drop_logins([login for login in note["logins"] if login["name"] not in now.accounts])
        unused += [{"url": was.influx_url, "database": was.database, "name": a} for a in (was.accounts if was else ()) if a not in now.accounts]
        unused += [login for login in note["retired"] if login not in unused and login["name"] not in now.accounts]
        # The one that the datasource in use reads with is this PC's, also when setup itself now reads with another.
        there = self._datasources(self._grafana()) if now.mode == EXISTING and now.grafana_url else None
        reads = next((one.get("user") for one in there or [] if one.get("uid") == now.datasource_uid), "")
        ours = [login for login in unused if (login["url"], login["database"]) == here and (
            login["name"] == reads or self.major > 1 and now.grafana_url and login["name"].endswith("_read"))]
        if ours:
            self.settings = replace(now, accounts=(*now.accounts, *(login["name"] for login in ours)))
            store.save_settings(self.settings)
        unused = [login for login in unused if login not in ours]
        for url in dict.fromkeys(login["url"] for login in unused):
            self.note(_stay_on_server([login["name"] for login in unused if login["url"] == url], url, "This PC does not use them any more. "
                                      "An administrator can delete them when no datasource in Grafana does either."))

    def _keep_dashboards(self) -> None:
        """The files of this run in place of the last one's, for an import by hand."""
        new, old = self.stage / "new", self.stage / "old"
        new.mkdir()
        for path in self.stage.glob("*.json"):
            os.replace(path, new / path.name)
        if _dashboards_dir().exists():
            os.replace(_dashboards_dir(), old)
        os.replace(new, _dashboards_dir())

    def _remove_prototype(self) -> None:
        env = paths.telegraf_env()
        old = collector.prototype()
        if old and web.address(old.influx_url) != web.address(self.settings.influx_url):
            self.note(f"The prototype sent its data to {web.address(old.influx_url)}. What it recorded stays there, and its settings in {env}.")
        else:
            env.unlink(missing_ok=True)
        for path in _prototype_files():
            path.unlink(missing_ok=True)

    # ------------------------------------------------------------------ the servers

    def _grafana(self) -> Grafana:
        login = self.secrets.grafana
        return Grafana(self.settings.grafana_url, login.token, login.user, login.password)

    def _has_datasource(self, client: Grafana) -> bool:
        """Whether ensure_datasource will find one, by the same names. Without the right to look, it tells by itself."""
        for name in [self.settings.datasource] + [f"{self.settings.datasource} {n}" for n in range(2, 21)]:
            answer = _grafana_call(client, self.secrets.grafana, "api/datasources/name/" + quote(name, safe=""))
            if answer.status != 200:
                return answer.status != 404
            if grafana._points_there(answer.json(), web.base_url(self.settings.influx_url), self.settings.database):
                return True
        return False

    def _through_grafana(self) -> identity.Reader:
        return _through_grafana(self._grafana(), self.secrets.grafana, self.settings)

    def _can_read(self, login: Login) -> bool:
        return _answers(lambda query: self._influx(login).query(self.settings.database, query), self.major)

    def _find_reader(self) -> identity.Reader | None:
        return _reader(self.settings, self.secrets)


# ---------------------------------------------------------------------- helpers

def _tell(report: Report, step: Step) -> None:
    """Nobody may be there to see it, as in a terminal that was closed. That stops neither setup nor the way back."""
    with contextlib.suppress(Exception):
        report(step)


def _stay_on_server(names: Sequence[str], url: str, why: str) -> str:
    return f"These accounts, which setup made, stay in InfluxDB at {web.address(url)}: {', '.join(names)}. {why}"


def _number(version: str) -> tuple[int, ...]:
    return tuple(int(part) for part in re.findall(r"\d+", version)[:3])


def _size(count: int) -> str:
    return f"{count / 1e9:.1f} GB" if count >= 1e9 else f"{count / 1e6:.0f} MB"


def _existing(path: Path) -> Path:
    while not path.exists():
        path = path.parent
    return path


def _system_id() -> str:
    try:
        return platform.freedesktop_os_release().get("ID", "")
    except OSError:
        return ""


def _has_data() -> bool:
    return any(os.path.lexists(p) for p in (paths.influxdb_data_dir(), paths.grafana_data_dir()))


def _recorded(c: Choices) -> bool:
    """Whether a database is on this PC, also one that only the chosen folder has: this home folder may be new."""
    folder = c.data_folder or (_Before.read().get("choices") or chosen()[2]).get("data_folder")
    try:
        return os.path.lexists(paths.influxdb_data_dir()) or bool(folder) and any(_database_in(Path(folder)).iterdir())
    except FileNotFoundError:
        return False
    except OSError:                                 # nobody can look at it now
        return True


def _mode(c: Choices, was: Settings | None) -> str:
    """Where the servers are: what is chosen, else as it is, else as a prototype had them."""
    return c.mode or (EXISTING if c.influx_url or c.grafana_url else was.mode if was else EXISTING if collector.prototype() else LOCAL)


def deletes_older(c: Choices, was: Settings | None) -> str:
    """What these choices delete of the history on this PC, in words: to be said before run(). '' when nothing is lost: nothing was recorded
    here, or it is known that the database keeps no more days now. was: the settings of the install."""
    known = was.days if was and was.mode == LOCAL and c.database in ("", was.database) else None
    if not c.days or _mode(c, was) != LOCAL or known and known <= c.days or not _recorded(c):
        return ""
    return f"What is older than {c.days} day{'' if c.days == 1 else 's'} is deleted from this PC for good, soon after setup."


def _results() -> dict[Path, bool]:
    """The folders of benchmarks and exports, and whether one holds any."""
    return {folder: any(not p.name.startswith(".") for p in folder.iterdir())
            for folder in (paths.data_dir() / "benchmarks", paths.data_dir() / "exports") if folder.is_dir()}


def _no_benchmark(more: str) -> None:
    """Setup and uninstall restart or end the collector and the control service, which would cut a benchmark off that runs. One that is cut
    off already is in nobody's way."""
    from . import benchmark
    running = benchmark.state()["running"]
    if running and not running["interrupted"]:
        raise SetupError(f"The benchmark '{running['name']}' is running, and this would cut it off. Wait for its end, or end it: "
                         f"{paths.command_name()} benchmark stop. {more}")


def _data_places() -> str:
    """Where the recorded data of this PC is, also on another drive."""
    link = paths.influxdb_data_dir()
    return f"{paths.data_dir()}{f' and {os.readlink(link)}' if link.is_symlink() else ''}"


def _dashboards_dir() -> Path:
    return paths.data_dir() / "dashboards"


def _prototype_files() -> list[Path]:
    return [paths.data_dir() / name for name in ("ltfa-collect.py", "telegraf") if (paths.data_dir() / name).is_file()]


def _all_active() -> bool:
    states = rootpart.service_states()
    return len(states) == len(rootpart.SERVICES) and set(states.values()) == {"active"}


def space_needed(mode: str) -> int:
    """Bytes of free space that setup needs for the programs that are not there yet, one after the other."""
    need = used = 0
    for name in ("telegraf", "powershell", *(("influxdb", "grafana") if mode == LOCAL else ())):
        pin = downloads.pins()[name]
        if (paths.tools_dir() / f"{pin.name}-{pin.version}" / downloads.MARKER).exists():
            continue
        need, used = max(need, used + pin.size * downloads.SPACE_FACTOR), used + pin.size * UNPACKED
    return max(need, used) + ROOM


def _can_write(client: Influx, database: str) -> bool:
    """Whether a sign-in may write to the database, tried with an empty text, which stores nothing."""
    try:
        client.write(database, "")
    except InfluxError as error:
        if error.status == 400:             # it got as far as the missing text
            return True
        if error.status in (401, 403, 404):
            return False
        raise
    return True


def _reader(settings: Settings, secrets: Secrets) -> identity.Reader | None:
    """A way to ask the database: with the sign-in that can read, with the collector's if that can, or through Grafana. One that
    fails for now, but not because it may not read, counts when no other answers: then the look-up fails, and setup says so."""
    fails = None
    for login in (secrets.influx_read, secrets.influx_write):
        if not login and settings.influx_major > 1:
            continue
        client = Influx(settings.influx_url, login.user, login.password, login.token, settings.org, major=settings.influx_major, timeout=15)

        def ask(query: str, client: Influx = client) -> list[dict]:
            return client.query(settings.database, query)
        try:
            ask(_probe(settings.influx_major))
            return ask
        except web.ClientError as error:
            fails = fails or (None if identity.cannot_read(error) else ask)
    if settings.grafana_url and settings.datasource_uid and secrets.grafana:
        login = secrets.grafana
        with contextlib.suppress(web.ClientError):
            ask = _through_grafana(Grafana(settings.grafana_url, login.token, login.user, login.password), login, settings)
            if _answers(ask, settings.influx_major):
                return ask
    return fails


def _probe(major: int) -> str:
    """A question that only an account that can read gets an answer to. InfluxDB 2.x answers SHOW with an empty list to one that
    can only write, as if there were no data and no other PC; 3.x, where every token can read, knows no SELECT from a missing table."""
    return "SHOW MEASUREMENTS LIMIT 1" if major == 3 else 'SELECT * FROM "wtf_pc" LIMIT 1'


def _answers(reader: identity.Reader, major: int) -> bool:
    try:
        reader(_probe(major))
    except web.ClientError:
        return False
    return True


def _grafana_call(client: Grafana, login: Login, path: str, method: str = "GET") -> web.Response:
    sign = f"Bearer {login.token}" if login.token else "Basic " + base64.b64encode(f"{login.user}:{login.password}".encode()).decode()
    return web.send(method, f"{client.root}/{path}", "Grafana", headers={"Authorization": sign, "Accept": "application/json"})


def _through_grafana(client: Grafana, login: Login, settings: Settings) -> identity.Reader:
    """Grafana's datasource as the reader: for a PC whose own sign-in can only write."""
    def ask(query: str) -> list[dict]:
        answer = _grafana_call(client, login, f"api/datasources/proxy/uid/{quote(settings.datasource_uid, safe='')}/query?"
                                              f"db={quote(settings.database, safe='')}&q={quote(query, safe='')}")
        data = answer.json()
        try:
            result = data["results"][0]
        except (TypeError, LookupError):
            raise web.ClientError(f"Grafana's datasource did not answer ({answer.status}).", answer.status) from None
        if result.get("error"):
            raise web.ClientError(f"InfluxDB, through Grafana: {str(result['error'])[:200]}", answer.status)
        return [{**(series.get("tags") or {}), **dict(zip(series["columns"], row))}
                for series in result.get("series") or [] for row in series.get("values") or []]
    return ask


def _last_value(reader: identity.Reader, major: int, host: str) -> float | None:
    """When the newest value of this PC was taken, in seconds since 1970. One from the future says nothing: this PC's clock, which
    stamps the values, was ahead then. Its own time is compared, as the server's can differ."""
    limit = f" AND time <= {time.time_ns() + AHEAD * 10**9}" + (" AND time > now() - 3d" if major == 3 else "")
    rows = reader(f'SELECT last("readings") AS "v" FROM "wtf_collector_health" WHERE "host" = {quote_string(host)}{limit}')
    at = identity._time(rows[0].get("time")) if rows else None
    return at.timestamp() if at else None


def _check_folder(folder: Path) -> None:
    """Whether the local database can be kept in it."""
    if not folder.is_absolute() or not folder.is_dir():
        raise SetupError(f"The folder for the data, {folder}, is not there. Give the full path of one that is.")
    if _BAD_IN_A_PATH.search(str(folder)):
        raise SetupError(f"The folder {str(folder)!r} has a character in its name that InfluxDB cannot use here.")
    if shutil.disk_usage(folder).free < ROOM:
        raise SetupError(f"Not enough free space in {folder}: {_size(ROOM)} are needed to begin with.")


def _database_in(folder: Path) -> Path:
    return folder / "ltfa-influxdb"


def _link_data(folder: Path) -> None:
    """Keep the local database in this folder, through a link. Recorded data is never moved."""
    link, target = paths.influxdb_data_dir(), _database_in(folder)
    if link.exists() and link.resolve() == target.resolve():
        return
    _unlink_data()                                  # of a run that was cut off, when nothing was recorded there
    if link.is_symlink() or (link.is_dir() and any(link.iterdir())):
        raise SetupError(f"The database is in {link.resolve()} already, and setup does not move it. Leave --data-folder out.")
    target.mkdir(mode=0o700, exist_ok=True)
    target.chmod(0o700)
    if target.stat().st_mode & 0o077:
        with contextlib.suppress(OSError):
            target.rmdir()
        raise SetupError(f"The drive of {folder} cannot keep files private from other users, which the database needs. Use one with a "
                         "Linux file system, such as ext4.")
    if link.is_dir():
        link.rmdir()
    link.parent.mkdir(parents=True, exist_ok=True)
    link.symlink_to(target)


def _unlink_data() -> None:
    link = paths.influxdb_data_dir()
    if link.is_symlink():
        target = link.resolve()
        with contextlib.suppress(OSError):          # not empty: what was recorded stays, and the link with it
            target.rmdir()
            link.unlink()


def _remove_old_tools() -> None:
    """Older versions of the programs that only setup looks after; localstack does it for the servers."""
    used = {f"{name}-{pin.version}" for name, pin in downloads.pins().items()}
    for name in ("telegraf", "powershell"):
        for path in paths.tools_dir().glob(f"{name}-*"):
            if path.name not in used:
                shutil.rmtree(path, ignore_errors=True)


def _not_as_root(more: str = "") -> None:
    """Before anything is made: where sudo keeps the home folder, a file of root's in it would stop every later setup."""
    if getattr(os, "geteuid", lambda: 1)() == 0:
        raise SetupError("Run this as yourself, without sudo. It asks for your password when it needs it." + more)


@contextlib.contextmanager
def _locked() -> Iterator[None]:
    """One setup at a time. The system releases the lock of a killed run."""
    try:
        paths.data_dir().mkdir(parents=True, exist_ok=True)
        with open(_lock_file(), "a", encoding="utf-8") as file:
            if fcntl and not _lock(file, fcntl.LOCK_EX):
                raise SetupError("Another setup of LTFA is running. Wait until it is done.")
            yield
    except OSError as error:                        # before or between the steps, which tell their own
        raise SetupError(store.problem(error)) from error


def busy() -> bool:
    """Whether a setup, a rescan or an uninstall is at work, in any process. What it would cut off, such as a benchmark, makes itself known
    first and asks this then: setup takes its lock first and looks for a benchmark then, so that one of the two sees the other."""
    try:
        with open(_lock_file(), "rb") as file:
            return bool(fcntl) and not _lock(file, fcntl.LOCK_SH)
    except FileNotFoundError:
        return False


def _lock_file() -> Path:
    return paths.data_dir() / ".setup.lock"


def _lock(file: IO, how: int) -> bool:
    """Not at the first try, as somebody who only looks has it for a moment."""
    end = time.monotonic() + 0.5
    while True:
        try:
            fcntl.flock(file, how | fcntl.LOCK_NB)
            return True
        except BlockingIOError:
            if time.monotonic() > end:
                return False
        time.sleep(0.02)


@contextlib.contextmanager
def _undisturbed() -> Iterator[None]:
    """Going back is not interrupted halfway by another Ctrl+C."""
    if threading.current_thread() is not threading.main_thread():
        yield
        return
    was = {number: signal.signal(number, signal.SIG_IGN) for number in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)}
    try:
        yield
    finally:
        for number, handler in was.items():
            signal.signal(number, handler)


# ---------------------------------------------------------------------- an install that is there

def installed() -> bool:
    return paths.settings_file().exists()


def _not_installed() -> str:
    return f"LTFA is not installed. Run {paths.command_name()} setup."


def _installed_settings() -> Settings:
    settings = store.load_settings()
    if settings is None:
        raise SetupError(_not_installed())
    return settings


def cut_off() -> bool:
    """Whether a setup did not get to its end, and is not one that works now."""
    return _note_file().exists() and not busy() and _note_file().exists()


def unfinished() -> dict:
    """What was chosen for a setup that was cut off, or for a first install that failed, by the names in UNSAVED: the next one goes on with it,
    see _go_on_as_chosen."""
    return dict(cut_off() and _Before.read().get("choices") or chosen()[2])


def pause() -> None:
    """Stop the collection, and the servers on this PC, until resume(), also after a restart. The system services then idle."""
    _not_as_root()
    settings = _installed_settings()
    with _locked():
        collector.pause()
        if settings.mode == LOCAL and localstack.installed():
            localstack.stop()
            collector.systemctl("disable", *localstack.ENABLED)


def resume() -> None:
    _not_as_root()
    settings = _installed_settings()
    with _locked():
        if settings.mode == LOCAL and localstack.installed():
            collector.systemctl("enable", *localstack.ENABLED)
            localstack.start()
        collector.resume()


def status() -> dict:
    """
    How the install is doing, for people and programs: state is 'not installed', 'paused', 'problem' or 'working', problems says
    what is wrong, missing what is not measured and why. Changes nothing.
    """
    settings = store.load_settings()
    if settings is None:
        again = chosen()[0] and not busy()
        return {"state": "not installed", "problems": [
            f"LTFA is not installed, as the last setup did not get to its end. What was chosen for it is kept. Run {paths.command_name()} setup to finish it."
            if again else _not_installed()]}
    secrets, pc, paused, state = store.load_secrets(), store.load_pc(), collector.paused(), collector.state()
    problems, at_work = [], busy()
    if cut_off():
        problems.append(f"The last setup was cut off. Run {paths.command_name()} setup to finish it.")
    if not paused and state != "active":
        problems.append("The collector is not running. To see why: journalctl --user -u ltfa-telegraf")
    version = rootpart.installed_version()
    services = {"version": version, "states": rootpart.service_states() if version else {}}
    age, influx_error, grafana_error = None, "" if settings.influx_url else "not set up yet", ""
    if settings.influx_url and not (paused and settings.mode == LOCAL):
        try:
            Influx(settings.influx_url, major=settings.influx_major, timeout=10)._send("GET", "/ping", {})
            reader = _reader(settings, secrets)
            last = _last_value(reader, settings.influx_major, pc.name) if reader and pc else None
            age = None if last is None else max(0, round(time.time() - last))
            if not reader:
                influx_error = "no sign-in here can read the database, so whether values arrive is not known"
            elif not paused and (age is None or age > FRESH):
                problems.append("No new values arrive in the database." if age is None else f"The newest value in the database is {age} seconds old.")
        except web.ClientError as error:
            influx_error = str(error)
            problems.append(influx_error)
        if settings.grafana_url:
            try:
                login = secrets.grafana
                Grafana(settings.grafana_url, login.token, login.user, login.password, timeout=10).health()
            except web.ClientError as error:
                grafana_error = str(error)
                problems.append(grafana_error)
    missing = [] if paused else collector.missing(version is not None)
    if at_work:                                     # what it has stopped meanwhile is no problem of its own
        problems = [RUNNING]
    return {"state": "paused" if paused else "problem" if problems else "working", "problems": problems,
            "version": program.current() or settings.version,
            "mode": settings.mode, "pc": pc.name if pc else "", "collector": state, "system_services": services,
            "influxdb": {"url": settings.influx_url, "database": settings.database, "newest_value_seconds": age, "error": influx_error},
            "grafana": {"url": settings.grafana_url, "shared": settings.lan, "error": grafana_error}, "link": settings.link,
            "missing": [{"what": m.what, "why": m.why} for m in missing]}


def uninstall(remove_data: bool = False, report: Report = lambda step: None) -> list[str]:
    """
    Remove LTFA, also when parts of it are gone. Recorded data stays unless remove_data, and then only what is on this PC goes:
    nothing is deleted on other servers. Returns notes; raises SetupError, at the end, with what could not be removed.
    """
    from . import control, sidemenu, tray
    _not_as_root(" Nothing was deleted.")
    with _locked():
        problems: list[str] = []
        try:
            collector.check_manager()                       # without an answer nobody can stop the collector, nor tell whether it runs
            if remove_data:
                localstack.check_drives()
        except (collector.CollectorError, localstack.StackError) as error:
            raise SetupError(f"{str(error).removesuffix(' Nothing was deleted.')} Nothing was deleted.") from None
        _no_benchmark("Nothing was deleted.")
        try:
            settings = store.load_settings()
        except store.SettingsError:
            settings = None                                 # it is deleted anyway
        elsewhere = _stays_elsewhere(settings, _Before.read())

        def step(name: str, title: str, action: Callable[[], object], skip: str = "") -> None:
            if skip:
                _tell(report, Step(name, title, "skipped", skip))
                return
            _tell(report, Step(name, title, "running"))
            try:
                found = action() or []
            except (OSError, rootpart.RootPartError, *ERRORS) as error:
                found = [str(error).splitlines()[0]]
            problems.extend(found)
            _tell(report, Step(name, title, "failed" if found else "done", "; ".join(found)))

        # The first two call the control service, and the desktop starts that one for every call.
        port: list[str] = []                                # what there is to know about Steam's debugging port
        step("tray", "Side menu, tray icon and control service", lambda: sidemenu.remove(port.append) + tray.remove() + control.remove())
        step("collector", "Collector", collector.remove)
        step("services", "System services (asks for your password)", rootpart.remove_root_part, "" if rootpart.is_there() else "not installed")
        local = localstack.installed() or any(paths.tools_dir().glob("grafana-*")) or any(paths.tools_dir().glob("influxdb-*"))
        has_data, places, results = _has_data(), _data_places(), any(_results().values())

        def servers() -> None:
            if remove_data:         # a library in InfluxDB makes .cache/snowflake in its home, which would keep that folder
                _remove_empty(paths.influxdb_data_dir())
            localstack.remove(remove_data)
        step("servers", "InfluxDB and Grafana on this PC", servers,
             "" if local or (remove_data and has_data) else "not installed")
        step("files", "Settings and programs", lambda: _remove_files(remove_data, keep_program=bool(problems)))
        if problems:
            raise SetupError(" ".join(["Could not remove everything: " + "; ".join(problems) + f". Run {paths.command_name()} uninstall again for the rest.",
                                       *elsewhere, *port]))
        notes = elsewhere + port
        if not remove_data and (has_data or results):
            what = "What was recorded" if has_data else "What you have measured and exported"
            notes.append(f"{what} stays in {places}. To delete it too: {paths.command_name()} uninstall --remove-data, after another setup, "
                         "or delete it there.")
        return notes


def _stays_elsewhere(settings: Settings | None, note: dict) -> list[str]:
    """What an uninstall leaves on existing servers, in words: what the settings name, and what only the note of a run knows that was cut off."""
    before = _Before(note).settings() if note else None
    texts, accounts = [], {}
    for s in (settings, before):
        if s and s.mode == EXISTING:
            texts.append(f"What was recorded stays in the database {s.database} at {web.address(s.influx_url)}"
                         + (f", and the dashboards in Grafana at {web.address(s.grafana_url)}." if s.grafana_url else "."))
            accounts.setdefault(s.influx_url, []).extend(s.accounts)
    if failed := chosen()[0]:
        accounts.setdefault(failed.influx_url, []).extend(failed.accounts)
    for login in (*note.get("logins", ()), *note.get("retired", ())):
        accounts.setdefault(login["url"], []).append(login["name"])
    texts += [_stay_on_server(list(dict.fromkeys(names)), url, "Their passwords are deleted here, and another setup makes new ones. An administrator can delete "
                              "them; Grafana reads what was recorded with the one for reading.") for url, names in accounts.items() if names]
    texts += [f"The datasource {made['name']} in Grafana at {web.address(made['grafana'])} stays too." for made in note.get("datasources", ())]
    return list(dict.fromkeys(texts))


def _remove_empty(folder: Path) -> None:
    """Delete the folders in it that hold nothing but empty folders."""
    for path, _, _ in os.walk(folder.resolve(), topdown=False):
        if Path(path) != folder.resolve():
            with contextlib.suppress(OSError):
                os.rmdir(path)


def _remove_files(remove_data: bool, keep_program: bool) -> list[str]:
    problems = []
    gone = [paths.settings_file(), paths.secrets_file(), _note_file(), _sent_file(), _chosen_file(), *(store.kept(f, BY) for f in _Before.files()),
            *store.drafts(_written()),
            _dashboards_dir(), *_prototype_files(),
            *paths.data_dir().glob(".setup-*"), *(p for n in ("telegraf", "powershell") for p in paths.tools_dir().glob(f"{n}-*")),
            *paths.tools_dir().glob(".*")]
    gone += [folder for folder, used in _results().items() if remove_data or not used]
    if remove_data:
        gone.append(store.pc_file())
    for path in gone:
        try:
            if path.is_dir() and not path.is_symlink():
                shutil.rmtree(path)
            else:
                path.unlink(missing_ok=True)
        except OSError as error:
            problems.append(f"{path} ({error.strerror})")
    if not (keep_program or problems):              # with a problem the command stays, to run this again
        problems += program.remove()
        for name in (".setup.lock", ".localstack.lock"):
            (paths.data_dir() / name).unlink(missing_ok=True)
    for folder in (paths.tools_dir(), paths.data_dir(), paths.config_dir()):
        with contextlib.suppress(OSError):          # not empty: what was recorded, or something that is not ours
            folder.rmdir()
    return problems
