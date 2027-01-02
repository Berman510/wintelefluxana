"""Setup without a window: installs, repairs, changes, rescans and removes LTFA, step by step.

run() works through STEPS and reports each of them, so that a terminal, a window and a tray can show the same. Nothing is
changed before the first step, the checks, has passed.

THE WAY BACK. A step that fails goes back to what was there before. This is everything that setup changes, in its order. What
cannot be taken back, or only in part, comes as late as it can, most of it after values have arrived. SetupError.left and the
report "undone" name what is still there; whoever adds a change adds it here, and to tests/test_goback.py.

Step        What changes                             Going back                                 When it stays
download    settings.json, secrets.json              as they were                               the error says so; the next run tries again
            downloads in tools/                      stay: checked, and the next run needs them (not named)
program     app/<version>, the link, the command     as they were                               the error says so
servers     here: the link to --data-folder          removed while nothing was recorded there   named, with the recorded data
            here: units, settings, ports, whether    localstack.undo(); in a later run, the     the error says so
            they run and start at a sign-in, and     choices from before with the servers as
            Grafana's data at an upgrade             they are by then, as people used them
            here: the servers' data and passwords    stay: recorded data is never deleted       named after a first install
            a new database                           stays: others may write to it by now       named
            elsewhere: two accounts or tokens        deleted, with the administrator's sign-in  named
            elsewhere: Grafana's datasource          deleted                                    named, and its account stays too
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
(finish)    what was kept for going back, older programs, a prototype, local servers that are not used any more: nothing fails here

What was there is noted on disk before the first change (_Before), also what the run made elsewhere. A run that was cut off
leaves that note. The next run finishes it, and if it fails goes back to before the first. Unless values have arrived since:
then that install works, and what is there now is what a later run goes back to.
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
from dataclasses import dataclass, replace
from pathlib import Path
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
           "space_needed", "installed", "ERRORS"]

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
    days: int | None = None                 # of history in a local database, or in one made now; 0: forever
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

def _note_file() -> Path:
    return paths.data_dir() / "setup-undo.json"


class _Before:
    """What was there before the first change, and what setup made since that is not on this PC: in a file of mode 0600, as it
    holds the sign-ins. older: a run left it that was cut off."""

    def __init__(self, data: dict, older: bool = False):
        self.data, self.older = data, older

    @classmethod
    def note(cls) -> "_Before":
        """Of now, or the older one of a run that was cut off before it worked."""
        old = {}
        with contextlib.suppress(OSError, ValueError):
            data = json.loads(_note_file().read_text(encoding="utf-8"))
            if isinstance(data, dict) and isinstance(data.get("files"), dict) and isinstance(data.get("units"), dict):
                old = data
        if old and not (old["arrived"] or _has_recorded(old["started"])):
            return cls(old, older=True)
        program.forget_older()
        # Of a run that was cut off once it worked: the accounts of its settings are in use, those of the settings before it no longer.
        settings = cls({"files": {str(f): [f.read_text(encoding="utf-8")] for f in [paths.settings_file()] if f.is_file()}}).settings()
        used, then = settings.accounts if settings else (), cls(old).settings() if old else None
        files = [paths.settings_file(), paths.secrets_file(), store.pc_file(), paths.command(), *collector.files()]
        units = {unit: (collector.systemctl("show", "--property=UnitFileState", "--value", unit, check=False).strip(),
                        collector.systemctl("show", "--property=ActiveState", "--value", unit, check=False).strip() in ("active", "activating"))
                 for unit in (*localstack.ENABLED, collector.UNIT) if (paths.user_units_dir() / unit).exists()}
        before = cls({
            "files": {str(f): [f.read_text(encoding="utf-8"), f.stat().st_mode & 0o777] if f.is_file() else None for f in files},
            "units": units, "version": program.current(), "local": localstack.installed(), "data_link": paths.influxdb_data_dir().is_symlink(),
            "data": _has_data(),
            "unfinished": bool(old),        # what is there now is of a run that was cut off: status goes on saying so
            "arrived": False, "started": 0, "servers": False,
            # What was made elsewhere, or stays: accounts, datasources, the names registered, where values went, and words.
            "logins": [login for login in old.get("logins", []) if login["name"] not in used], "datasources": [],
            "retired": old.get("retired", []) + [{"url": then.influx_url, "name": a} for a in (then.accounts if then else ()) if a not in used],
            "registered": [], "recorded": [], "stays": []})
        before.save()
        return before

    def save(self, **values: object) -> None:
        """On disk before the change itself is made."""
        self.data.update(values)
        store.write_file(_note_file(), json.dumps(self.data))

    def add(self, name: str, value: object) -> None:
        if value not in self.data[name]:
            self.save(**{name: [*self.data[name], value]})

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
        """This PC as it was. Each part is tried, and what did not work is raised at the end. Returns what stays, in words."""
        problems, left, units = [], [], self.data["units"]
        self.save(arrived=False, started=0)         # cut off from here on, the next run goes on going back

        def attempt(what: str, action: Callable[[], object]) -> object:
            try:
                return action()
            except (OSError, *ERRORS) as error:
                problems.append(f"{what}: {error}")

        attempt("collector", collector.stop)
        if collector.UNIT not in units:
            collector.systemctl("disable", collector.UNIT, check=False)
        left += [f"what the newer version had made of its data, in {place}" for place in attempt("InfluxDB and Grafana", localstack.undo) or []]
        if not self.data["local"] and localstack.installed():
            attempt("InfluxDB and Grafana", lambda: localstack.remove(False))
        if not self.data["data_link"]:
            attempt("data folder", _unlink_data)
        attempt("program", lambda: program.undo(self.data["version"]))
        for name, was in self.data["files"].items():
            path = Path(name)
            if path == store.pc_file() and not was and self.data["registered"]:
                continue                            # the database knows this PC by that ID now, and the next setup has to as well
            attempt(name, lambda: store.write_file(path, was[0], was[1]) if was else path.unlink(missing_ok=True))
        with contextlib.suppress(OSError):
            collector.secrets_dir().rmdir()
        collector.systemctl("daemon-reload", check=False)
        attempt("InfluxDB and Grafana", self._same_servers)
        for unit, (enabled, active) in units.items():
            attempt(unit, lambda: _set_unit(unit, enabled, active))
        if problems:
            raise SetupError("; ".join(problems))
        if self.data["unfinished"]:
            self.save(arrived=True, datasources=[], registered=[], recorded=[], stays=[])
        else:
            self.forget()
        return left

    def _same_servers(self) -> None:
        """A run that was cut off changed the servers on this PC, and nobody knows what people did with them since. So their data
        and versions stay as they are now, and only the choices from before count again."""
        was = self.settings()
        if self.older and self.data["servers"] and self.data["local"] and was and was.mode == LOCAL:
            localstack.install(was.lan, database=was.database)

    @staticmethod
    def forget() -> None:
        _note_file().unlink(missing_ok=True)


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
    with _locked():
        return _Run(choices, report, ask).go(STEPS)


def rescan(report: Report = lambda step: None) -> Result:
    """Read the sensors again after a change of hardware, and make the dashboards new. The collector has to be running."""
    with _locked():
        settings = _installed_settings()
        if collector.paused():
            raise SetupError("The collection is paused, so the system services are idle too and a scan would miss their sensors. "
                             "Resume it first: ltfa resume")
        if collector.state() != "active":
            raise SetupError("The collector is not running. Run ltfa setup to repair it.")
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
        self.root_before = rootpart.installed_version()
        self.restart, self.services = False, self.root_before is not None
        self.newest: float | None = None
        self.grafana_version = ""
        self.program = paths.app_dir(program.version()) if self.rescan else program.HERE
        self.stage = Path()
        self.new_name = False                                   # nobody had this PC's name: registered before the collector starts
        self.published: dashboards.Before | None = None         # what publish and commit changed, to take it back
        self.unregister: list[dict] = []
        self.old_days: Callable[[], None] | None = None

    def report(self, state: str, detail: str = "", done: int = 0, size: int = 0) -> None:
        _tell(self.tell, Step(self.step, STEPS[self.step], state, detail, done, size))

    def note(self, text: str) -> None:
        if text not in self.notes:
            self.notes.append(text)

    def go(self, steps: Sequence[str]) -> Result:
        for path in paths.data_dir().glob(".setup-*"):         # of a run that was killed: only one runs at a time
            shutil.rmtree(path, ignore_errors=True)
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
        text = str(error) if known else f"{type(error).__name__}: {error}" if isinstance(error, OSError) else ""
        self.report("failed", text or type(error).__name__)
        if not self.rescan and rootpart.installed_version() != self.root_before:        # also when Ctrl+C came as it ended
            self.left.append("the new system services" + ("" if self.before and self.before.settings() else ", which do nothing without the collector"))
        self._take_back()                       # first what is on the servers: those on this PC still run
        if self.before:
            self.left += self._stays()
            try:
                self.left += self.before.go_back()
            except SetupError as second:
                raise SetupError(f"{text or type(error).__name__} Going back to what was there failed too: {second} Run this again.",
                                 self.step, self.left) from error
        if self.before or self.published:
            self.report("undone", "What was there before is back." + (f" Still there: {', '.join(self.left)}." if self.left else ""))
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

    def _take_back(self) -> None:
        """What was changed on the servers, newest first. What does not work is named in left: a server that is gone stops nothing."""
        if self.old_days:
            try:
                self.old_days()
            except localstack.StackError as error:
                self.left.append(f"the new length of history, {self.settings.days} days ({error})")
        if self.published:
            self.left += dashboards.put_back(self._grafana(), self.published)
        if self.before:
            self._take_back_registration()
            self._take_back_accounts()

    def _take_back_registration(self) -> None:
        """The newest registration counts: so the one from before is written again."""
        was, pc, note = self.before.settings(), self.before.pc(), self.before.data
        lines = [identity._line("wtf_pc", str(row["host"]), {f: str(row.get(f) or "") for f in ("id", "platform", "os_name", "hardware", "model", "version")},
                                time.time_ns()) + "\n" for row in self.unregister]
        here = [name for name, url, database in note["registered"] if (url, database) == (self.settings.influx_url, self.settings.database)]
        known = any((r.get("host"), r.get("id")) == (pc.name, pc.id) for r in self.database.registrations) if pc else False
        if here and pc and pc.name not in here and (known or was and (was.influx_url, was.database) == (self.settings.influx_url, self.settings.database)):
            lines.append(self._registration(pc, was.version if was else self.settings.version, host=pc.name, time_ns=time.time_ns()))
        if lines:
            try:
                self._influx(self.secrets.influx_write).write(self.settings.database, "".join(lines))
            except web.ClientError:
                self.left.append(f"this PC's registration in the database {self.settings.database}")

    def _take_back_accounts(self) -> None:
        """First the datasource: one that stays keeps the account it reads with, or every later setup would fail on it."""
        note, keep = self.before.data, ""
        for made in reversed(note["datasources"]):
            if name := self._take_back_datasource(made):
                self.left.append(f"the datasource {name} in Grafana")
                keep = "_read"
        rest = [login for login in note["logins"] if keep and login["name"].endswith(keep) or not self._drop_login(login)]
        self.left += [f"the InfluxDB account {login['name']}" for login in rest]
        self.before.save(logins=rest, datasources=[])

    def _take_back_datasource(self, made: dict) -> str:
        """Delete the datasource that this run, or the one that was cut off, made. The name of one that is still there, else ''."""
        if web.address(self.settings.grafana_url) != web.address(made["grafana"]):
            return made["name"]
        try:
            client = self._grafana()
            for one in self._datasources(client) or []:
                name, uid = str(one.get("name")), str(one.get("uid"))
                if uid not in made["there"] and re.fullmatch(re.escape(made["name"]) + r"( \d+)?", name) \
                        and grafana._points_there(one, made["influx"], made["database"]):
                    done = _grafana_call(client, self.secrets.grafana, "api/datasources/uid/" + quote(uid, safe=""), "DELETE")
                    if done.status != 200:
                        return name
        except web.ClientError:
            return made["name"]
        return ""

    def _datasources(self, client: Grafana) -> list[dict] | None:
        """All of them; None when this account may not see them, and so cannot add one either."""
        answer = _grafana_call(client, self.secrets.grafana, "api/datasources")
        found = answer.json() if answer.status == 200 else None
        return found if isinstance(found, list) else None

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
        if os.geteuid() == 0:
            raise SetupError("Run this as yourself, without sudo. It asks for your password when it needs it.")
        for folder in (paths.home(), paths.data_dir(), paths.config_dir()):
            if _BAD_IN_A_PATH.search(str(folder)):
                raise SetupError(f"The folder {str(folder)!r} has a character in its name that the services cannot use.")
        collector.check_manager()
        was = store.load_settings()
        if was and _number(was.version) > _number(program.version()):
            raise SetupError(f"LTFA {was.version} is installed, which is newer than this one ({program.version()}). Nothing was changed.")
        self._merge(was)
        if _system_id() != "steamos":
            self.note("LTFA is tested on SteamOS only. On this system some parts may not work.")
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
        mode = c.mode or (EXISTING if c.influx_url or c.grafana_url else was.mode if was else EXISTING if old else LOCAL)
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

    def _space(self) -> str:
        need = space_needed(self.settings.mode)
        place = paths.tools_dir()
        free = shutil.disk_usage(_existing(place)).free
        if free < need:
            raise SetupError(f"Not enough free space: {_size(need)} are needed for {place}, and {_size(free)} are free."
                             + (" With servers on another PC it is less." if self.settings.mode == LOCAL else ""))
        folder = self.choices.data_folder
        if folder:
            if not folder.is_absolute() or not folder.is_dir():
                raise SetupError(f"The folder for the data, {folder}, is not there. Give the full path of one that is.")
            if _BAD_IN_A_PATH.search(str(folder)):
                raise SetupError(f"The folder {str(folder)!r} has a character in its name that InfluxDB cannot use here.")
            if shutil.disk_usage(folder).free < ROOM:
                raise SetupError(f"Not enough free space in {folder}: {_size(ROOM)} are needed to begin with.")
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
        self.before = _Before.note()
        store.save_settings(self.settings)
        store.save_secrets(self.secrets)
        for name in ("telegraf", "powershell"):
            downloads.fetch(name, paths.tools_dir(), lambda done, size, name=name: self.report("running", name, done, size))
        return "Telegraf and PowerShell are in place"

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
        stack = localstack.install(s.lan, database=s.database, days=s.days, undoable=True, made=made,
                                   progress=lambda name, done, size: self.report("running", name, done, size))
        kept = Path(paths.influxdb_data_dir() / "secrets")
        login = {name: Login(name, (kept / name).read_text(encoding="utf-8").strip()) for name in (localstack.ADMIN, localstack.READER)}
        # The stack's own account reads and writes. Telegraf gets one that can only write.
        write = self.secrets.influx_write
        if write.user != LOCAL_WRITER or not write.password:
            write = Login(LOCAL_WRITER, random.token_urlsafe(24))
        self.settings = s = replace(s, influx_url=stack.influx_url, influx_major=1, database=stack.database, grafana_url=stack.grafana_url,
                                    datasource_uid=stack.datasource_uid, lan=stack.lan)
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
            if there is not None and not any(place.items() <= made.items() for made in noted):      # one of a run that was cut off is noted
                self.before.add("datasources", {**place, "there": [d.get("uid") for d in there], "name": s.datasource})
            uid = client.ensure_datasource(s.influx_url, s.database, self.major, user=read.user, password=read.password,
                                           token=read.token or "none" if self.major > 1 else "", name=s.datasource)
            if there is not None and uid in [d.get("uid") for d in there]:
                self.before.save(datasources=noted)         # it was there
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
        self.before.add("logins", {"url": self.settings.influx_url, "name": name})
        made = admin.create_user(name, random.token_urlsafe(24), self.settings.database, right)
        self.secrets = replace(self.secrets, **{f"influx_{right}": Login(made.user, made.password, made.token)})
        self.settings = replace(self.settings, accounts=(*(a for a in self.settings.accounts if not a.endswith("_" + right)), name))
        store.save_secrets(self.secrets)
        store.save_settings(self.settings)

    def _may_read(self, login: Login) -> bool:
        try:
            self._influx(login).query(self.settings.database, _probe(self.major))
        except web.ClientError as error:
            if not identity.cannot_read(error):
                raise
            return False
        return True

    def _after_servers(self) -> None:
        store.save_settings(self.settings)
        store.save_secrets(self.secrets)
        self.reader = self._find_reader()
        self._look()

    def _services(self) -> str:
        """The part that runs as root. Setup goes on without it, and says what is then missing."""
        version, there = program.version(), rootpart.installed_version()
        if not self.settings.system_services:
            self.services = there is not None
            raise _Skip("left out, as chosen")
        if there and (_number(there) > _number(version) or there == version) and _all_active():
            return f"version {there} is running"
        if rootpart.has_password() is False:
            raise _Skip("this account has no password; setup goes on without them")
        self.report("running", "The system asks for your password now")
        keys = [key.key for key in self.database.keys]      # for this PC's hardware marks, one under each, which root alone can make
        try:
            if there and _number(there) < _number(version) and not self.choices.package:
                self.marks = rootpart.update_root_part(version, keys)   # root gets the release itself: nothing of the user's is trusted again
            else:
                self.marks = rootpart.install_root_part(*self._package(), keys)
        except rootpart.RootPartError as error:
            # After Ctrl+C or a closed prompt: what counts is what is there now.
            if rootpart.installed_version() != version or not _all_active():
                if error.reason in ("changed", "busy"):
                    raise
                self.services = rootpart.installed_version() is not None
                self.note(f"The system services were not installed: {str(error).splitlines()[0]} Run ltfa setup again to add them.")
                raise _Skip(f"not installed: {str(error).splitlines()[0]}") from None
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
        c, pc, was = self.choices, self.pc, self.before.data["files"] if self.before else {}
        if was.get(str(paths.settings_file())):
            name = pc.name if pc else self.system_name
        elif was.get(str(paths.telegraf_conf())):
            # The prototype: it knew no IDs, and sent the system's own name. An ID that a failed run kept is this install's only
            # when it was registered under the name that is wanted now.
            name = self.system_name
            if pc and (c.pc_name or c.continue_pc or name) != pc.name:
                pc = None
        else:
            # An ID without an install (an uninstall that kept the data, a setup that failed): the database knows its name.
            name = pc.name if pc and not self.database.readable else ""
        here = identity.Here(self.system_name, identity.new_id(), id=pc.id if pc else "", name=name, marks=tuple(self.marks), cpu=cpu, gpu=gpu)
        got = identity.answer(here, self.database, pc_name=c.pc_name, continue_pc=c.continue_pc, pick=c.another_pc, ask=self.ask,
                              again=self._read_pcs, say=lambda text: self.report("running", text))
        if not got.checked:
            why = f"the look-up failed{identity.because(self.database.problem)}" if self.database.failed else "no sign-in here can read the database"
            self.note(f"Whether another PC already uses the name {got.name} could not be checked: {why}.")
        if got.shared:
            self.note(f"Another PC also stores its data as {got.name}, so both mix. Give one of them a name of its own: ltfa setup --pc-name NAME")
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
        self.before.save(started=time.time() + 20)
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
        sent = dashboards.publish(client, self.files, host, program.version(), lambda done, size: self.report("running", "", done, size))
        self.settings = replace(self.settings, link=sent.link)
        if "copied" in sent.actions.values():
            self.note("A dashboard was edited in Grafana and was left alone: the new one is beside it.")
        return ", ".join(f"{dashboards.TITLES[kind]} {action}" for kind, action in sent.actions.items())

    def _commit(self) -> str:
        """What cannot be taken back as if nothing had been, the shorter history last of all."""
        s = self.settings
        with _undisturbed():
            store.save_settings(s)
            if self.pc:
                if not self.rescan:
                    newest = max((r for r in self.database.registrations if r.get("host") == self.pc.name), key=lambda r: str(r.get("time")), default=None)
                    self.unregister = [newest] if newest else []
                    self._influx(self.secrets.influx_write).write(s.database, self._registration(host=self.pc.name, time_ns=time.time_ns()))
                store.write_file(collector.registration_file(), self._registration())       # from now on the collector repeats this
            if s.mode == LOCAL and s.days is not None and not self.rescan:
                self.old_days = localstack.keep_days(s.database, s.days)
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
            self.before.save(arrived=True)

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
        def attempt(action: Callable[[], object]) -> None:
            try:
                action()
            except (OSError, *ERRORS) as error:
                self.note(f"Clearing up: {error}")

        if not self.rescan:
            attempt(self._retire_accounts)
            attempt(_Before.forget)             # from here on what was there before is being deleted
            attempt(localstack.finish)
        attempt(self._keep_dashboards)
        if not self.rescan:
            if self.settings.mode == EXISTING and localstack.installed():
                attempt(lambda: localstack.remove(False))
                self.note(f"InfluxDB and Grafana on this PC were removed. What they recorded stays in {paths.data_dir()}.")
            attempt(program.finish)
            attempt(_remove_old_tools)
            attempt(self._remove_prototype)
        elif not self.services and self.settings.system_services:
            self.note("The system services are not installed. Run ltfa setup to add them.")
        return Result(self.settings, self.pc.name if self.pc else self.system_name, self.settings.link, tuple(self.missing), tuple(self.notes))

    def _retire_accounts(self) -> None:
        """Accounts on an existing InfluxDB that this PC does not use any more, or never did: of the database or server before this
        one, which Grafana may still read, and of a run that was cut off."""
        was, now = self.before.settings(), self.settings.accounts
        unused = [login for login in self.before.data["logins"] if login["name"] not in now and not self._drop_login(login)]
        unused += [*self.before.data["retired"], *({"url": was.influx_url, "name": a} for a in (was.accounts if was else ()) if a not in now)]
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


def _link_data(folder: Path) -> None:
    """Keep the local database in this folder, through a link. Recorded data is never moved."""
    link, target = paths.influxdb_data_dir(), folder / "ltfa-influxdb"
    if link.exists() and link.resolve() == target.resolve():
        return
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


@contextlib.contextmanager
def _locked() -> Iterator[None]:
    """One setup at a time. The system releases the lock of a killed run."""
    paths.data_dir().mkdir(parents=True, exist_ok=True)
    with open(paths.data_dir() / ".setup.lock", "a", encoding="utf-8") as file:
        if fcntl:
            try:
                fcntl.flock(file, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except OSError:
                raise SetupError("Another setup of LTFA is running. Wait until it is done.") from None
        yield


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


def _installed_settings() -> Settings:
    settings = store.load_settings()
    if settings is None:
        raise SetupError("LTFA is not installed. Run ltfa setup.")
    return settings


def pause() -> None:
    """Stop the collection, and the servers on this PC, until resume(), also after a restart. The system services then idle."""
    settings = _installed_settings()
    with _locked():
        collector.pause()
        if settings.mode == LOCAL and localstack.installed():
            localstack.stop()
            collector.systemctl("disable", *localstack.ENABLED)


def resume() -> None:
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
        return {"state": "not installed", "problems": ["LTFA is not installed. Run ltfa setup."]}
    secrets, pc, paused, state = store.load_secrets(), store.load_pc(), collector.paused(), collector.state()
    problems = []
    if _note_file().exists():
        problems.append("The last setup was cut off. Run ltfa setup to finish it.")
    if not paused and state != "active":
        problems.append("The collector is not running. To see why: journalctl --user -u ltfa-telegraf")
    version = rootpart.installed_version()
    services = {"version": version, "states": rootpart.service_states() if version else {}}
    age, influx_error, grafana_error = None, "", ""
    if not (paused and settings.mode == LOCAL):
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
    return {"state": "paused" if paused else "problem" if problems else "working", "problems": problems, "version": settings.version,
            "mode": settings.mode, "pc": pc.name if pc else "", "collector": state, "system_services": services,
            "influxdb": {"url": settings.influx_url, "database": settings.database, "newest_value_seconds": age, "error": influx_error},
            "grafana": {"url": settings.grafana_url, "shared": settings.lan, "error": grafana_error}, "link": settings.link,
            "missing": [{"what": m.what, "why": m.why} for m in missing]}


def uninstall(remove_data: bool = False, report: Report = lambda step: None) -> list[str]:
    """
    Remove LTFA, also when parts of it are gone. Recorded data stays unless remove_data, and then only what is on this PC goes:
    nothing is deleted on other servers. Returns notes; raises SetupError, at the end, with what could not be removed.
    """
    if os.geteuid() == 0:
        raise SetupError("Run this as yourself, without sudo. It asks for your password when it needs it. Nothing was deleted.")
    with _locked():
        problems: list[str] = []
        try:
            collector.check_manager()                       # without an answer nobody can stop the collector, nor tell whether it runs
            if remove_data:
                localstack.check_drives()
        except (collector.CollectorError, localstack.StackError) as error:
            raise SetupError(f"{str(error).removesuffix(' Nothing was deleted.')} Nothing was deleted.") from None
        try:
            settings = store.load_settings()
        except store.SettingsError:
            settings = None                                 # it is deleted anyway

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

        step("collector", "Collector", collector.remove)
        root_there = rootpart.installed_version() is not None or Path(paths.ROOT_DIR).exists() or any(
            Path(paths.SYSTEM_UNITS_DIR / f"{name}.service").exists() for name in rootpart.SERVICES)
        step("services", "System services (asks for your password)", rootpart.remove_root_part, "" if root_there else "not installed")
        local = localstack.installed() or any(paths.tools_dir().glob("grafana-*")) or any(paths.tools_dir().glob("influxdb-*"))
        has_data, places = _has_data(), _data_places()

        def servers() -> None:
            if remove_data:         # a library in InfluxDB makes .cache/snowflake in its home, which would keep that folder
                _remove_empty(paths.influxdb_data_dir())
            localstack.remove(remove_data)
        step("servers", "InfluxDB and Grafana on this PC", servers,
             "" if local or (remove_data and has_data) else "not installed")
        step("files", "Settings and programs", lambda: _remove_files(remove_data, keep_program=bool(problems)))
        if problems:
            raise SetupError("Could not remove everything: " + "; ".join(problems) + ". Run ltfa uninstall again for the rest.")
        notes = []
        if settings and settings.mode == EXISTING:
            notes.append(f"What was recorded stays in the database {settings.database} at {web.address(settings.influx_url)}"
                         + (f", and the dashboards in Grafana at {web.address(settings.grafana_url)}." if settings.grafana_url else "."))
            if settings.accounts:
                notes.append(_stay_on_server(settings.accounts, settings.influx_url, "Their passwords are deleted here, and another setup makes new ones. "
                                             "An administrator can delete them; Grafana reads what was recorded with the one for reading."))
        if not remove_data and has_data:
            notes.append(f"What was recorded stays in {places}. To delete it too: ltfa uninstall --remove-data, after another setup, "
                         "or delete it there.")
        return notes


def _remove_empty(folder: Path) -> None:
    """Delete the folders in it that hold nothing but empty folders."""
    for path, _, _ in os.walk(folder.resolve(), topdown=False):
        if Path(path) != folder.resolve():
            with contextlib.suppress(OSError):
                os.rmdir(path)


def _remove_files(remove_data: bool, keep_program: bool) -> list[str]:
    problems = []
    gone = [paths.settings_file(), paths.secrets_file(), _note_file(), _dashboards_dir(), *_prototype_files(),
            *paths.data_dir().glob(".setup-*"), *(p for n in ("telegraf", "powershell") for p in paths.tools_dir().glob(f"{n}-*")),
            *paths.tools_dir().glob(".*")]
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
