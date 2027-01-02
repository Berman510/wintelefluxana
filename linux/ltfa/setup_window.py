"""The setup window: a first install, and for an LTFA that is there its settings, repair, rescan and uninstall.

It decides nothing. It gathers setup.Choices, lets setup do the work and shows its steps, its question and its result. What nobody changed
goes to setup as not chosen, and a choice that deletes recorded data says so beside it and on the last page. Order and words are those of
the Windows setup (src/app/Wtf.Wizard). Three parts: Answers, what was filled in and what of it is wrong; Job and _work(), setup
in a process of its own; Window, the GTK 3 part. Only Window needs a screen.

Setup runs in the main thread of its own process, because only there can it be interrupted, which it answers by going back to what was
there. When the window is gone it works on to its end, and when the PC goes off in the middle, the next start of the window says so. Passwords
reach that process through its standard input: they are in no argument, no variable, no file and no message.
"""
import contextlib
import json
import os
import re
import signal
import socket
import subprocess
import sys
import threading
import time
from collections.abc import Callable, Sequence
from dataclasses import asdict, dataclass, field, fields, replace
from enum import Enum
from pathlib import Path
from typing import Any

if __name__ == "__main__":              # python3 -IB <folder>/ltfa/setup_window.py
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
    from ltfa.setup_window import _work, main
    sys.exit(_work() if sys.argv[1:] == ["--work"] else main())

from . import dashboards, localstack, paths, pcidentity, program, rootpart, setup, sidemenu, tray
from . import http as web
from . import settings as store
from .influx import Influx
from .settings import EXISTING, LOCAL, Login, Secrets, Settings

__all__ = ["Page", "Install", "Answers", "Job", "installed", "for_people", "main"]

WORKER = (sys.executable, "-IB", str(Path(__file__).resolve()), "--work")
MORE = ("frame rates of games", "CPU power", "motherboard fans, voltages and temperatures", "drive health")    # what the system services measure
KEEP, OWN, OTHER = "keep", "own", "other"           # this PC's name: as it is, a new one, that of another PC whose history goes on
NO_WINDOW = 5                                       # the exit code, as in cli.py
DASHBOARDS = {"Canvas": ("Canvas overview", "this PC as a picture"), "Full": ("Full dashboard", "every reading and its history"),
              "Phone": ("Phone overview", "the most important readings in one column"),
              "Case": ("Case display", "large tiles for a small screen in or next to the case"),
              "AllPCs": ("All PCs", "every PC that sends to the same database, side by side")}
PROGRAMS = {"telegraf": "Telegraf", "powershell": "PowerShell", "influxdb": "InfluxDB", "grafana": "Grafana"}       # as setup names a download


# ---------------------------------------------------------------------- what is filled in

class Page(Enum):
    """The questions, in their order. The values are the headings."""
    SERVERS = "What do you want to do?"
    LOCAL = "InfluxDB and Grafana on this PC"
    INFLUX = "InfluxDB server"
    ACCOUNT = "Account for InfluxDB"
    GRAFANA = "Grafana dashboard"
    SERVICES = "System services"
    NAME = "This PC's name"
    OPTIONS = "Options"
    SUMMARY = "Summary"


@dataclass(frozen=True)
class Install:
    """The LTFA that is on this PC."""
    settings: Settings
    secrets: Secrets = field(default=Secrets(), repr=False)
    name: str = ""                          # its data is stored under
    tray: bool = True                       # the icon starts with the desktop
    version: str = ""
    side_menu: bool = False                 # LTFA's entry in Steam's menu
    days: int | None = None                 # of history, as chosen for a first install that is not done, when the database may keep others
    another_pc: bool = False                # that setup was to continue another PC, and has not asked yet which


def installed() -> Install | None:
    """None before the first install. Raises SettingsError for settings that cannot be used. Of a setup that was cut off, and of a first install
    that failed, it has what was chosen, as that counts when it is finished."""
    settings, first, chosen, days = store.load_settings(), setup.chosen(), setup.unfinished(), None
    secrets = store.load_secrets() if settings else first[1]
    settings = settings or first[0]
    if settings is None:
        return None
    pc = store.load_pc()
    if settings.mode == LOCAL and settings.days is None and not setup._recorded(setup.Choices()):
        settings = replace(settings, days=chosen.get("days", localstack.DAYS))
    elif first[0] and chosen.get("place") == [LOCAL, settings.database] and chosen.get("days") != settings.days:
        days = chosen.get("days")
    there = [f.parent for f in tray.files() if f.exists()]
    starts = not there or paths.autostart_dir() in there        # a first install, which has none of them yet, makes it start
    return Install(settings, secrets, chosen.get("pc_name") or chosen.get("continue_pc") or (pc.name if pc else socket.gethostname()),
                   chosen.get("tray", starts), program.current() or settings.version, chosen.get("side_menu", sidemenu.is_on()),
                   days, chosen.get("another_pc", False))


Problem = tuple[str, str]                   # the field, and what is wrong with it


@dataclass
class Answers:
    """What was filled in. Fields of a sign-in are in typed, as "influx_write.password"."""
    was: Install | None = None
    mode: str = LOCAL
    days: str | None = None                 # of history, as typed; None: not touched
    lan: bool = False
    influx_url: str = ""
    major: int = 0                          # the version of the InfluxDB that answered at this address, 0: not asked yet
    database: str = Settings.database
    org: str = ""
    admin: bool = True                      # an administrator's sign-in, used once, or the two that are used later
    send: bool = True                       # the dashboards to a Grafana that is there
    grafana_url: str = ""
    by_token: bool = True
    services: bool = True
    naming: str = KEEP
    name: str = ""
    tray: bool = True
    side_menu: bool = False
    dashboards: set[str] = field(default_factory=lambda: {"Canvas", "Full", "AllPCs"})
    typed: dict[str, str] = field(default_factory=dict, repr=False)

    @classmethod
    def of(cls, was: Install) -> "Answers":
        """The settings of an install. Of a saved sign-in only the user name is filled in."""
        s, existing = was.settings, was.settings.mode == EXISTING
        users = {f"{kind}.user": getattr(was.secrets, kind).user for kind in ("influx_write", "influx_read", "grafana")} if existing else {}
        return cls(was, s.mode, None if was.days is None else str(was.days), s.lan,
                   s.influx_url if existing else "", s.influx_major if existing else 0, s.database, s.org, admin=not existing, send=bool(s.grafana_url),
                   grafana_url=s.grafana_url if existing else "", by_token=not (existing and was.secrets.grafana.user), services=s.system_services,
                   naming=OTHER if was.another_pc else KEEP, tray=was.tray, side_menu=was.side_menu,
                   dashboards={*s.dashboards, *(() if existing else ("AllPCs",))}, typed=users)

    def get(self, name: str) -> Any:
        if name == "days" and self.days is None:
            return self.days_now()
        return self.typed.get(name, "") if "." in name else getattr(self, name)

    def put(self, name: str, value: Any) -> None:
        if "." in name:
            self.typed[name] = value
        else:
            setattr(self, name, value)
        if name == "influx_url":
            self.major = 0                  # another server may have another version
        if self.naming == OTHER and not self.offers_other():
            self.naming = KEEP

    def forget(self) -> None:
        """The passwords and tokens, once they are not needed any more."""
        self.typed = {name: text for name, text in self.typed.items() if name.endswith(".user")}

    def days_now(self) -> str:
        """The days of history that the database on this PC keeps, or will when it is made. '' when one is there and nobody knows."""
        if self.was and self.was.settings.mode == LOCAL:
            return "" if self.was.settings.days is None else str(self.was.settings.days)
        return "" if data_from_before() else str(localstack.DAYS)

    def deletes(self) -> str:
        """What these answers delete of what was recorded on this PC, in words."""
        return "" if self.mode != LOCAL or self.problem(Page.LOCAL) else setup.deletes_older(self.choices(), self.was and self.was.settings)

    def name_now(self) -> str:
        """This PC's name until now, also of an LTFA that was uninstalled. '' when it never had one."""
        pc = None if self.was else store.load_pc()
        return self.was.name if self.was else pc.name if pc else ""

    def offers_other(self) -> bool:
        """Whether another PC's history can go on here: a database that is made now knows none."""
        return self.mode == EXISTING or bool(self.was and self.was.settings.mode == LOCAL)

    def offers(self, dashboard: str) -> bool:
        """All PCs is for a database that several send to, unless the command made it here too."""
        return dashboard != "AllPCs" or self.mode == EXISTING or bool(self.was and dashboard in self.was.settings.dashboards)

    def saved(self, kind: str) -> Login:
        """The saved sign-in that counts while nothing else is typed: only for the server that it was given for."""
        if not self.was or self.was.settings.mode != EXISTING or kind == "influx_admin":
            return Login()
        then, now = (self.was.settings.grafana_url, self.grafana_url) if kind == "grafana" else (self.was.settings.influx_url, self.influx_url)
        return getattr(self.was.secrets, kind) if web.address(then) == web.address(now) else Login()

    def _with_token(self, kind: str) -> bool:
        return self.by_token if kind == "grafana" else self.major > 1

    def login(self, kind: str) -> Login:
        """What was typed; an empty one leaves the saved one as it is."""
        if self._with_token(kind):
            return Login(token=self.get(f"{kind}.token").strip())
        user, password = self.get(f"{kind}.user").strip(), self.get(f"{kind}.password")
        return Login(user, password) if user and (password or user != self.saved(kind).user) else Login()

    # ---- the pages
    def _server_pages(self) -> list[Page]:
        return [Page.LOCAL] if self.mode == LOCAL else [Page.INFLUX, Page.ACCOUNT, Page.GRAFANA]

    def pages(self) -> list[Page]:
        return [Page.SERVERS, *self._server_pages(), Page.SERVICES, Page.NAME, Page.OPTIONS, Page.SUMMARY]

    def way(self, page: Page) -> list[Page]:
        """The pages in order from a first install's beginning, or those that belong to one setting: then the summary leads to each."""
        if not self.was:
            return self.pages()
        others = self._server_pages() if self.mode != self.was.settings.mode else []
        if page is Page.SERVERS or page in others:
            return [Page.SERVERS, *others, Page.SUMMARY]
        return [Page.INFLUX, Page.ACCOUNT, Page.SUMMARY] if page in (Page.INFLUX, Page.ACCOUNT) else [page, Page.SUMMARY]

    def problem(self, page: Page) -> Problem | None:
        """What is wrong or missing on a page. Whether the servers take it, setup finds out before it changes anything."""
        days = self.get("days").strip()
        if page is Page.LOCAL and days != self.days_now() and not (days.isdecimal() and int(days) < 1_000_000):
            return "days", "Enter a whole number of days (0 keeps everything)."
        if page is Page.INFLUX:
            if wrong := address_problem(self.influx_url, "http://192.168.1.10:8086"):
                return "influx_url", wrong
            return None if self.database.strip() else ("database", "Enter the name of the database.")
        if page is Page.ACCOUNT:
            if not self.major:
                return "influx_url", "Press Next: setup looks for the server first."
            if self.major == 2 and not self.org.strip():
                return "org", "Enter the organization's name."
            if self.admin:
                return self._login_problem("influx_admin")
            return self._login_problem("influx_write", needed=self.major > 1) or self._login_problem("influx_read", needed=False)
        if page is Page.GRAFANA and self.send:
            if wrong := address_problem(self.grafana_url, "http://192.168.1.10:3000"):
                return "grafana_url", wrong
            return self._login_problem("grafana")
        if page is Page.NAME and self.naming == OWN and (wrong := pcidentity.name_problem(self.name.strip())):
            return "name", wrong
        return None

    def _login_problem(self, kind: str, needed: bool = True) -> Problem | None:
        saved, user = self.saved(kind), self.get(f"{kind}.user").strip()
        if self._with_token(kind):
            return (f"{kind}.token", "Enter the token.") if needed and not (self.get(f"{kind}.token").strip() or saved.token) else None
        if not user:
            return (f"{kind}.user", "Enter the user name.") if needed or saved.user or self.get(f"{kind}.password") else None
        if self.get(f"{kind}.password") or user == saved.user:
            return None
        return f"{kind}.password", "Enter the password of this user: the saved one is for the user before." if saved.user else "Enter the password."

    def first_problem(self) -> tuple[Page, Problem] | None:
        return next(((page, found) for page in self.pages() if (found := self.problem(page))), None)

    # ---- what they mean
    def choices(self) -> setup.Choices:
        """What nobody changed is left out. Setup then goes on with what it has: after one that did not get to its end also with what this window
        sent the last time, so what is shown is then said as it is."""
        was, local, now = self.was, self.mode == LOCAL, installed() if setup.unfinished() else None
        name, then = self.name_now() or socket.gethostname(), replace(self, was=now)

        def sign_in(kind: str) -> Login:
            return self.login(kind) or (self.saved(kind) if now and self.saved(kind) != then.saved(kind) else Login())
        servers: dict[str, Any] = {"influx_url": self.influx_url.strip(), "database": self.database.strip(), "org": self.org.strip() if self.major == 2 else "",
                                   "grafana_url": self.grafana_url.strip() if self.send else ""}
        kinds = (("influx_admin",) if self.admin else ("influx_write", "influx_read")) + (("grafana",) if self.send else ())
        if local:
            days = self.get("days").strip()
            servers, kinds = {"lan": self.lan, "days": None if not days or not now and days == self.days_now() else int(days)}, ()
        return setup.Choices(
            mode=self.mode, **servers, **{kind: sign_in(kind) for kind in kinds},
            dashboards=tuple(k for k in dashboards.KINDS if k in self.dashboards and self.offers(k)), system_services=self.services,
            tray=None if not now and was and was.tray == self.tray else self.tray,      # None keeps what was set in the desktop's own settings
            side_menu=None if not now and self.side_menu == bool(was and was.side_menu) else self.side_menu,
            pc_name=self.name.strip() if self.naming == OWN else
            name if self.naming == KEEP and now and (now.another_pc or now.name != name) else "",
            another_pc=self.naming == OTHER)

    def summary(self) -> list[tuple[str, str, Page]]:
        """What was chosen, in words, and the page to change it. Of a secret only whether there is one."""
        rows = [("InfluxDB and Grafana", "on this PC" if self.mode == LOCAL else "servers that are there already", Page.SERVERS)]
        if self.mode == LOCAL:
            days = self.get("days").strip()
            rows += [("Keep data", "as it is now" if not days else "forever" if days.strip("0") == "" else f"{days} day{'' if days == '1' else 's'}", Page.LOCAL),
                     ("Grafana on the network", "yes" if self.lan else "no", Page.LOCAL)]
        else:
            version = f" (version {self.major}.x)" if self.major else ""
            rows += [("InfluxDB", f"{self.influx_url.strip()}{version}, database {self.database.strip()}", Page.INFLUX),
                     ("Account for InfluxDB", "an administrator's, used once and not stored" if self.admin else self._in_words("influx_write"), Page.ACCOUNT),
                     ("Grafana", f"{self.grafana_url.strip()}, {self._in_words('grafana')}" if self.send else "you import the dashboards yourself", Page.GRAFANA)]
        made = [DASHBOARDS[k][0] for k in dashboards.KINDS if k in self.dashboards and self.offers(k)]
        there = self.name_now() or socket.gethostname()
        return [*rows, ("System services", f"no: without {', '.join(MORE)}" if not self.services else
                          "yes" if self.was and self.was.settings.system_services else "yes; the system asks for your password", Page.SERVICES),
                ("This PC's name", {KEEP: there, OWN: self.name.strip(), OTHER: "that of another PC, which setup asks for"}[self.naming], Page.NAME),
                ("Tray icon", "yes" if self.tray else "no", Page.OPTIONS),
                ("Side menu", "yes, through Steam's debugging port" if self.side_menu else "no", Page.OPTIONS),
                ("Dashboards", ", ".join(made) or "none: readings go to InfluxDB only", Page.OPTIONS)]

    def _in_words(self, kind: str) -> str:
        new, saved = self.login(kind), self.saved(kind)
        if self._with_token(kind):
            return "token given" if new else "the saved token"
        return f"user {new.user} (password given)" if new else f"user {saved.user} (the saved password)" if saved else "no sign-in"


def data_from_before() -> bool:
    """Whether a database is on this PC: of this install, or of one before it."""
    return os.path.lexists(paths.influxdb_data_dir())


def address_problem(address: str, example: str) -> str:
    """What is wrong with a server's address, without repeating it: people paste passwords into addresses."""
    if "@" in address:
        return "Do not put a user name or password in the address: setup asks for them separately."
    try:
        web.base_url(address)
    except web.ClientError:
        return f"Enter a full address such as {example}."
    return ""


def for_people(text: str) -> str:
    """A message of setup without the options of its command, for which the window has fields. Whole commands stay."""
    text = re.sub(r" \(--[a-z][^)]*\)", "", text).replace(" with --continue-pc.", f'. Choose something else under "{Page.NAME.value}".')
    text = text.replace("--continue-pc needs", "To continue another PC's history, setup needs")
    kept = [part for part in re.split(r"(?<=[.?!]) (?=[A-Z])", text) if "--" not in part or "ltfa " in part]
    return " ".join(kept) or text


# ---------------------------------------------------------------------- setup, in a process of its own

def pack(choices: setup.Choices) -> dict:
    return json.loads(json.dumps(asdict(choices), default=str))


def unpack(data: dict) -> setup.Choices:
    kinds = {f.name: type(f.default) for f in fields(setup.Choices)}
    values = {name: Login(**value) if kinds[name] is Login else tuple(value) if isinstance(value, list) else value for name, value in data.items()}
    for name in ("data_folder", "package"):
        values[name] = Path(values[name]) if values.get(name) else None
    return setup.Choices(**values)


class Job:
    """
    Setup at work. order: do ("setup", "rescan" or "uninstall"), with choices or data. post gets its messages, in another thread: kind is
    "step" (a setup.Step), "ask" (a pcidentity.Question, to be answered with answer()) and last "end", when the process is gone: how is
    "done", "failed", "stopped" or "lost", the last for one that was killed.
    """

    def __init__(self, order: dict, post: Callable[[dict], object]):
        # A session of its own: what is pressed in the terminal that the window was started in does not reach it.
        self.process = subprocess.Popen(WORKER, stdin=subprocess.PIPE, stdout=subprocess.PIPE, start_new_session=True)
        self.answer(order)
        threading.Thread(target=self._read, args=(post,), daemon=True).start()

    def answer(self, message: dict | None) -> None:
        with contextlib.suppress(OSError):
            self.process.stdin.write(json.dumps(message).encode() + b"\n")
            self.process.stdin.flush()

    def stop(self) -> None:
        """As Ctrl+C in a terminal: to everything that setup started too, such as a password prompt. Setup then goes back."""
        if self.process.returncode is None:
            with contextlib.suppress(ProcessLookupError, PermissionError):
                os.killpg(self.process.pid, signal.SIGINT)

    def _read(self, post: Callable[[dict], object]) -> None:
        end = {"kind": "end", "how": "lost"}
        for line in self.process.stdout:
            try:
                message = json.loads(line)
            except ValueError:
                continue
            if message["kind"] == "end":
                end = message               # said once the process has gone, and its lock with it: then it can be started again
            else:
                post(message)
        self.process.wait()
        post(end)


def _work() -> int:
    """The process of a Job."""
    signals = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)        # from the window, and at the end of the session

    def interrupted(number: int, frame: object) -> None:
        for one in signals:                 # once: another must not cut off the way back
            signal.signal(one, signal.SIG_IGN)
        raise KeyboardInterrupt
    _no_core_dump()

    def send(**message: object) -> None:
        with contextlib.suppress(OSError):  # the window is gone: setup works on
            os.write(1, b"\n" + json.dumps(message).encode() + b"\n")       # the first line break ends a message that was cut off

    def report(step: setup.Step) -> None:
        send(kind="step", **asdict(step))

    def ask(question: pcidentity.Question) -> pcidentity.Answer | None:
        send(kind="ask", **asdict(question))
        answer = json.loads(sys.stdin.readline() or "null")         # null: nobody is there any more
        return pcidentity.Answer(**answer) if answer else None

    def failed(text: str) -> None:
        send(kind="end", how="failed", text=text)
    try:
        for one in signals:
            signal.signal(one, interrupted)
        order = json.loads(sys.stdin.readline())
        if order["do"] == "uninstall":
            send(kind="end", how="done", notes=setup.uninstall(order["data"], report))
            return 0
        result = setup.rescan(report) if order["do"] == "rescan" else setup.run(unpack(order["choices"]), report, ask=ask)
        send(kind="end", how="done", pc=result.pc, link=result.link, missing=[[m.what, m.why] for m in result.missing], notes=result.notes)
        return 0
    except (KeyboardInterrupt, pcidentity.Cancelled):
        send(kind="end", how="stopped")
    except OSError as error:
        failed(store.problem(error))
    except (setup.SetupError, store.SettingsError, *setup.ERRORS) as error:
        failed(str(error))
    except Exception as error:              # its text is for nobody: it could hold anything
        failed(f"Something went wrong that setup does not know ({type(error).__name__}).")
    return 1


def _no_core_dump() -> None:
    """The memory holds passwords, and a crash would write it to the disk."""
    with contextlib.suppress(ImportError, OSError, ValueError):
        import resource
        resource.setrlimit(resource.RLIMIT_CORE, (0, 0))


# ---------------------------------------------------------------------- the window

Gtk: Any = None
Gdk: Any = None
Gio: Any = None
GLib: Any = None
Pango: Any = None

TASKS = {       # how a run ends, by what it does: done, failed
    "install": ("LTFA is set up", "Setup failed"),
    "change": ("The settings are applied", "The settings were not applied"),
    "rescan": ("The hardware was scanned", "The scan failed"),
    "uninstall": ("LTFA is removed", "Not everything could be removed"),
}
STATES = {"running": "Working", "done": "Done", "skipped": "Skipped", "failed": "Failed"}
CSS = """
.ltfa { font-size: 1.1em; }
.ltfa .banner { background-image: linear-gradient(to bottom, #1a2b3c, #0c1522); color: #ffffff; padding: 8px 24px; }
.ltfa .name { font-size: 1.25em; font-weight: bold; }
.ltfa .title { font-size: 1.5em; font-weight: bold; }
.ltfa .strong { font-weight: bold; }
.ltfa .good { color: #2a9d4f; }
.ltfa .bad { color: #e5484d; font-weight: bold; }
.ltfa .soft { opacity: 0.75; }
.ltfa .note { border-left: 4px solid #e0a030; padding: 8px 14px; background-color: alpha(#e0a030, 0.13); }
.ltfa .foot { min-height: 50px; padding: 12px 24px; border-top: 1px solid @borders; }
.ltfa button { min-height: 32px; padding: 8px 20px; }
.ltfa entry { min-height: 44px; padding: 0 12px; }
.ltfa checkbutton { padding: 6px 4px; }
.ltfa check { min-width: 22px; min-height: 22px; }
.ltfa .choice { padding: 10px 16px; font-weight: normal; }
.ltfa .choice, .ltfa .choice:checked { color: @theme_fg_color; background-image: none; background-color: @theme_base_color; border: 1px solid @borders; }
.ltfa .choice:checked { border-color: @theme_selected_bg_color; box-shadow: inset 0 0 0 1px @theme_selected_bg_color; }
.ltfa .mark { min-width: 10px; min-height: 10px; border: 5px solid @theme_base_color; border-radius: 50%; box-shadow: 0 0 0 2px alpha(@theme_fg_color, 0.5); }
.ltfa .choice:checked .mark { background-color: @theme_selected_bg_color; box-shadow: 0 0 0 2px @theme_selected_bg_color; }
.ltfa .go { color: @theme_selected_fg_color; background-image: none; background-color: @theme_selected_bg_color; font-weight: bold; }
.ltfa .go:disabled { opacity: 0.5; }
.ltfa button:focus, .ltfa checkbutton:focus { outline: 3px solid #f0a020; outline-offset: 1px; -gtk-outline-radius: 6px; }
.ltfa .choice:focus, .ltfa entry:focus { outline: none; box-shadow: 0 0 0 3px #f0a020; }
"""


def _name_of_command() -> str:
    """Setup in a terminal, as it can be typed there."""
    return f"{paths.command_name()} setup" if paths.command().exists() else f'{program.PYTHON} "{program.HERE}/ltfa/__main__.py" setup'


def _load_gtk() -> str:
    """Why there can be no window, in one sentence; '' when there can."""
    global Gtk, Gdk, Gio, GLib, Pango
    instead = f"set LTFA up in a terminal instead: {_name_of_command()}"
    try:
        import gi
        gi.require_version("Gdk", "3.0")
        gi.require_version("Gtk", "3.0")
        from gi.repository import Gdk, Gio, GLib, Gtk, Pango
    except (ImportError, ValueError):
        return f"The setup window needs GTK 3 for Python (python-gobject), which is not on this system: {instead}"
    return "" if Gtk.init_check([])[0] else f"There is no screen for the setup window here: open it in Desktop Mode, or {instead}"


def game_mode() -> bool:
    return os.environ.get("XDG_CURRENT_DESKTOP", "").lower() == "gamescope"


Button = tuple[str, Callable[[], object]]


class Window:
    """One window that shows one page at a time. Every text from elsewhere is set as text, never as markup."""

    def __init__(self, closed: Callable[[], object]):
        self.closed, self.answers = closed, Answers()
        self.job: Job | None = None
        self.order: dict = {}               # what the job does, to do it again
        self.task = "install"
        self.steps: dict[str, dict] = {}    # the last message of each step
        self.stopping = self.confirming = self.answered = False
        self.said = ""                      # by setup since its question was answered: why it asks once more
        self.undone = ""
        self.shown = 0                      # counts the pages: what was asked for on an earlier one is not shown on this
        self.fields: dict[str, Any] = {}
        self.reading = False                # a page with nothing to fill in: the arrow keys scroll it
        self._foot: tuple = ()

        style = Gtk.CssProvider()
        style.load_from_data(CSS.encode())
        Gtk.StyleContext.add_provider_for_screen(Gdk.Screen.get_default(), style, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION)
        self.window = Gtk.Window(title="LTFA Setup", icon_name=tray.ICON, default_width=980, default_height=680, window_position=Gtk.WindowPosition.CENTER)
        self.window.get_style_context().add_class("ltfa")
        self.window.connect("delete-event", lambda *_: self.close() or True)
        self.window.connect("key-press-event", self._key)
        if game_mode():
            self.window.maximize()
        banner = Gtk.Box(spacing=12)
        for text, name in (("LTFA", "name"), ("Gaming PC telemetry setup (beta)", "")):
            banner.add(_label(text, name))
        banner.get_style_context().add_class("banner")
        self.body = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=10, margin_top=18, margin_bottom=18, margin_start=24, margin_end=24)
        self.scroll = Gtk.ScrolledWindow(hscrollbar_policy=Gtk.PolicyType.NEVER, overlay_scrolling=False, vexpand=True)
        self.scroll.add(self.body)
        self.body.set_focus_vadjustment(self.scroll.get_vadjustment())
        self.scroll.connect("size-allocate", self._keep_lines_short)
        self.foot = Gtk.Box(spacing=10)
        self.foot.get_style_context().add_class("foot")
        whole = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
        # GTK asks for the height that the page needs at its least width. At the width of a word a question is as high as the screen.
        whole.set_size_request(640, -1)
        for part in (banner, self.scroll, self.foot):
            whole.add(part)
        self.window.add(whole)
        whole.show_all()
        self.start()
        self.window.show_all()

    # ---- the frame
    def _keep_lines_short(self, _: Any, space: Any) -> None:
        margin = max(24, (space.width - 900) // 2)
        if self.body.get_margin_start() != margin:
            GLib.idle_add(lambda: self.body.set_margin_start(margin) or self.body.set_margin_end(margin))

    def _key(self, _: Any, event: Any) -> bool:
        """Esc, which is also B on a controller. And on a page to read, the keys that find nothing there to go to scroll it."""
        key = Gdk.keyval_name(event.keyval) or ""
        if key == "Escape":
            self._foot[2]()
            return True
        down = {"Down": 1, "Page_Down": 1, "Up": -1, "Page_Up": -1}.get(key, 0)
        if not down or not (self.reading or key.startswith("Page")):
            return False
        bar = self.scroll.get_vadjustment()
        before = bar.get_value()
        bar.set_value(before + down * (80 if len(key) < 5 else bar.get_page_size() * 0.9))
        return bar.get_value() != before

    def begin(self, title: str, style: str = "title", reading: bool = False) -> None:
        """An empty page with its heading."""
        self.shown += 1
        self.fields, self.reading = {}, reading
        for child in self.body.get_children():
            child.destroy()
        self.body.set_sensitive(True)
        self.scroll.get_vadjustment().set_value(0)
        self.heading = _label(title, "title", *([style] if style != "title" else []))
        self.body.add(self.heading)

    def end(self, *buttons: Button, escape: Callable[[], object], status: str = "", focus: str = "") -> None:
        """Its buttons, of which the last one is the one to go on with, and what has the focus: a field or the last button."""
        self.confirming = False
        self.buttons(*buttons, escape=escape, status=status)
        self.body.show_all()
        self.window.set_focus_visible(True)         # also before a key was pressed: a controller has nothing else to point with
        if first := self.fields.get(focus) or self.go:
            first.grab_focus()

    def buttons(self, *buttons: Button, escape: Callable[[], object], status: str = "") -> None:
        self._foot = (buttons, status, escape)
        for child in self.foot.get_children():
            child.destroy()
        self.status = _label(status, hexpand=True)
        self.foot.add(self.status)
        self.go = None
        for text, action in buttons:
            self.go = self._button(text, action)
            self.foot.add(self.go)
        self.foot.show_all()
        if self.go:
            if not self.go.get_label().startswith("Stop"):
                self.go.get_style_context().add_class("go")
            self.go.set_can_default(True)
            self.go.grab_default()

    def confirm(self, text: str, yes: Button, no: str) -> None:
        """A question in the place of the buttons, as another window can stay hidden in Game Mode. Its safe answer has the focus."""
        before = self._foot
        self.confirming = True
        self.body.set_sensitive(False)

        def back() -> None:
            self.confirming = False
            self.body.set_sensitive(True)
            self.buttons(*before[0], escape=before[2], status=before[1])
            self.go.grab_focus()
            self._password()
        self.buttons(yes, (no, back), escape=back, status=text)
        self.status.get_style_context().add_class("strong")
        self.go.grab_focus()

    def close(self) -> None:
        """Setup at work is not left alone without a question."""
        if not self.job:
            self.answers.forget()
            self.window.destroy()
            self.closed()
        elif not (self.confirming or self.stopping) and self.task != "uninstall":
            self.confirm("Setup is still working. Stop it? It then puts back what was there before.", ("Stop setup", self.stop), "Keep going")

    def away(self, work: Callable[[], Any], then: Callable[[Any, str], object]) -> None:
        """work() in a thread, as a server can take its time; then(its result, what went wrong), unless another page is shown by then."""
        number = self.shown

        def done(result: Any, problem: str) -> None:
            if number == self.shown and self.window.get_child():
                then(result, problem)

        def run() -> None:
            result, problem = None, ""
            try:
                result = work()
            except (OSError, setup.SetupError, store.SettingsError, *setup.ERRORS) as error:
                problem = for_people(str(error))
            GLib.idle_add(done, result, problem)
        threading.Thread(target=run, daemon=True).start()

    # ---- what a page is made of
    def _button(self, text: str, action: Callable[[], object]) -> Any:
        made = Gtk.Button(label=text, valign=Gtk.Align.CENTER)
        made.connect("clicked", lambda _: action())
        return made

    def say(self, text: str, *styles: str) -> Any:
        made = _label(text, *styles)
        self.body.add(made)
        return made

    def choice(self, name: str, options: Sequence[tuple[Any, str, str]], chosen: Any, choose: Callable[[Any], object]) -> None:
        """One of several. The arrow keys only move the focus, so that they lead out of the list again, which a controller needs."""
        group = None
        for value, title, text in options:
            made = Gtk.RadioButton.new_from_widget(group)
            group = group or made
            made.set_mode(False)
            made.set_receives_default(True)         # Enter chooses it, and is not "Next" with what was chosen before
            made.get_style_context().add_class("choice")
            line = Gtk.Box(spacing=16)
            mark = Gtk.Box(valign=Gtk.Align.CENTER)
            mark.get_style_context().add_class("mark")
            line.add(mark)
            line.add(_two_lines(title, text))
            made.add(line)
            made.get_accessible().set_name(f"{title}. {text}")
            made.set_active(value == chosen)
            made.connect("toggled", lambda button, value=value: button.get_active() and choose(value))
            self.body.add(made)
            self.fields[f"{name}={value}"] = made
            if value == chosen:
                self.fields[name] = made

    def pick(self, page: Page, name: str, options: Sequence[tuple[Any, str, str]]) -> None:
        """A choice that is an answer, and changes what the page asks."""
        def choose(value: Any) -> None:
            self.answers.put(name, value)
            GLib.idle_add(self.show, page, None, f"{name}={value}")         # not while the button is still being pressed
        self.choice(name, options, self.answers.get(name), choose)

    def tick(self, name: str, title: str, text: str, on: bool, set_: Callable[[bool], object], within: Any = None) -> None:
        made = Gtk.CheckButton(active=on, receives_default=True)
        made.add(_two_lines(title, text, margin_start=10))
        made.get_accessible().set_name(f"{title}. {text}")
        made.connect("toggled", lambda button: set_(button.get_active()))
        (within or self.body).add(made)
        self.fields[name] = made

    def entry(self, name: str, title: str, value: str, set_: Callable[[str], object], hint: str = "", problem: str = "", secret: bool = False) -> None:
        caption = self.say(title, "strong")
        made = Gtk.Entry(text=value, visibility=not secret, activates_default=True, max_length=500)
        made.set_input_purpose(Gtk.InputPurpose.PASSWORD if secret else Gtk.InputPurpose.FREE_FORM)
        made.connect("changed", lambda field_: set_(field_.get_text()))
        caption.set_mnemonic_widget(made)           # so a screen reader reads it with the field
        made.get_accessible().set_name(title)
        self.body.add(made)
        if problem:
            self.say(problem, "bad")
        if hint:
            self.say(hint, "soft")
        self.fields[name] = made

    def ask_for(self, name: str, title: str, hint: str = "", problem: Problem | None = None, secret: bool = False) -> None:
        """A field that is an answer."""
        self.entry(name, title, self.answers.get(name), lambda text: self.answers.put(name, text), hint, problem[1] if problem and problem[0] == name else "", secret)

    def ask_login(self, kind: str, problem: Problem | None, hint: str = "", use: str = "") -> None:
        """use: what it is for, when a page asks for two."""
        a = self.answers
        keep = " (leave it empty to keep the saved one)" if a.saved(kind) else ""
        if a._with_token(kind):
            self.ask_for(f"{kind}.token", ("Service-account token" if kind == "grafana" else f"API token{use}") + keep, hint, problem, True)
        else:
            self.ask_for(f"{kind}.user", f"User name{use}", hint, problem)
            self.ask_for(f"{kind}.password", ("Its password" if use else "Password") + keep, "", problem, True)

    # ---- the beginning
    def start(self) -> None:
        self.job, self.task = None, "install"
        try:
            was = installed()
        except store.SettingsError as error:
            self.home(None, str(error))
            return
        self.answers = Answers.of(was) if was else Answers()
        if was:
            self.home(was)
        else:
            self.show(Page.SERVERS)

    def home(self, was: Install | None, problem: str = "") -> None:
        """What can be done with an LTFA that is there."""
        new = program.version()
        older = was and was.version != new
        options = [("change", "Change the settings of this install", "servers, system services, this PC's name, tray icon, side menu, dashboards"),
                   ("install", "Upgrade the existing install", f"same settings as last time; version {was.version} is installed, this setup is version {new}") if older else
                   ("install", "Repair the existing install", "reinstall with the recorded settings, also to finish a setup that was cut off")] if was else []
        if was and setup.installed():           # else a first install failed: there is only what was chosen for it
            options.append(("rescan", "Rescan hardware", "after adding or changing a graphics card, a fan controller, a drive..."))
        options.append(("uninstall", "Uninstall", "remove LTFA, with or without what was recorded"))
        chosen = ["install" if older else options[0][0]]
        self.begin(Page.SERVERS.value)
        news = self.say("Looking at this PC...", "soft")
        self.choice("do", options, chosen[0], lambda value: chosen.__setitem__(0, value))

        def go() -> None:
            {"change": lambda: self.show(Page.SUMMARY), "install": self.repair, "rescan": self.rescan, "uninstall": self.uninstall}[chosen[0]]()
        self.end(("Close", self.close), ("Next >", go), escape=self.close, focus="do")

        def tell(status: dict | None, wrong: str) -> None:
            style = news.get_style_context()
            style.remove_class("soft")
            # Here that is a choice of this page.
            cut = f"Run {paths.command_name()} setup"
            problems = [for_people(p).replace(cut, "Repair the install") for p in status["problems"]] if status else [wrong]
            if status and any(cut in p for p in status["problems"]) and self.window.get_focus() == self.fields["do"]:
                self.fields["do=install"].set_active(True)          # nothing was chosen here yet
                self.fields["do=install"].grab_focus()
            state = "is being set up" if status and setup.RUNNING in status["problems"] else \
                {"working": "is working", "paused": "is paused"}.get(status["state"] if status else "", "needs attention")
            lines = [f"LTFA {was.version} {state}. This PC records as {was.name}."] if was and setup.installed() else []
            if problems:
                style.add_class("note")
            news.set_text("\n".join(lines + problems))
        if problem:
            tell(None, problem)
        else:
            self.away(setup.status, tell)

    def repair(self) -> None:
        what = "Upgrade" if self.answers.was.version != program.version() else "Repair"
        self.begin(what)
        self.say("Setup installs LTFA again, with the recorded settings. Collecting restarts briefly.")
        if self.answers.was.settings.system_services:
            self.say("The system may ask for your password, for the system services.")
        self.say("Nothing on this PC is changed before you press the button below.")
        self.end(("< Back", self.start), (what, lambda: self.run("install", {"do": "setup", "choices": pack(setup.Choices())})), escape=self.start)

    def rescan(self) -> None:
        self.begin("Rescan hardware")
        self.say(tray.rescan_window()["text"])
        self.end(("< Back", self.start), ("Rescan", lambda: self.run("rescan", {"do": "rescan"})), escape=self.start)

    def uninstall(self) -> None:
        here = any(os.path.lexists(p) for p in (paths.influxdb_data_dir(), paths.grafana_data_dir(), paths.data_dir() / "benchmarks", paths.data_dir() / "exports"))
        data = [False]
        self.begin("Uninstall")
        self.say("This removes LTFA's programs, services and settings from this PC." + (" The system asks for your password, to remove the system services."
                                                                                     if rootpart.installed_version() else ""))
        if here:
            self.choice("data", [(False, "Keep what was recorded", "it stays on this PC, and another setup goes on with it"),
                                 (True, "Delete what was recorded on this PC too", "it cannot be brought back; other servers are not touched")],
                        False, lambda value: data.__setitem__(0, value))
        else:
            self.say("What was recorded is on your server, and stays there.")

        def sure() -> None:
            text = "Remove LTFA and delete everything that was recorded on this PC? It cannot be brought back." if data[0] else "Remove LTFA from this PC? What was recorded stays."
            self.confirm(text, ("Delete it all" if data[0] else "Uninstall", lambda: self.run("uninstall", {"do": "uninstall", "data": data[0]})), "Keep LTFA")
        self.end(("< Back", self.start), ("Uninstall...", sure), escape=self.start, focus="data")

    # ---- the questions
    def show(self, page: Page, problem: Problem | None = None, focus: str = "") -> None:
        a, way = self.answers, self.answers.way(page)
        at, first = way.index(page), not a.was
        self.begin(page.value if first else {Page.SUMMARY: "Settings", Page.SERVERS: "InfluxDB and Grafana"}.get(page, page.value))
        default = getattr(self, "_" + page.name.lower())(page, problem)
        if problem and problem[0] not in self.fields:
            self.say(problem[1], "bad")
        back = (lambda: self.show(way[at - 1])) if at else self.close if first else self.start if page is Page.SUMMARY else lambda: self.show(Page.SUMMARY)
        if page is Page.SUMMARY:
            back = (lambda: self.show(way[at - 1])) if first else self.start
            go = ("Install" if first else "Apply", self.apply)
        else:
            go = ("Next >" if len(way) > 2 or a.was is None else "OK", lambda: self.next(page))
        buttons: list[Button] = [("< Back", back)] if at or not first else []
        if first:
            buttons.append(("Cancel", self.close))
        self.end(*buttons, go, escape=back, status=f"Step {at + 1} of {len(way)}" if first else "", focus=focus or (problem[0] if problem else default))

    def next(self, page: Page) -> None:
        a = self.answers
        if problem := a.problem(page):
            self.show(page, problem)
            return
        way = a.way(page)
        after = way[way.index(page) + 1]
        if page is not Page.INFLUX:
            self.show(after)
            return
        asked, before = a.influx_url, self._foot

        def found(major: int | None, wrong: str) -> None:
            if a.influx_url != asked:               # changed meanwhile: this says nothing about the new one
                self.buttons(*before[0], escape=before[2], status=before[1])
            elif major:
                a.major = major
                self.show(after)
            else:
                self.show(page, ("influx_url", wrong))
        self.go.set_sensitive(False)
        self.status.set_text("Looking for the server...")
        self.away(lambda: Influx(asked, timeout=10).major, found)

    def apply(self) -> None:
        if wrong := self.answers.first_problem():
            page, problem = wrong
            self.show(Page.INFLUX if problem[0] == "influx_url" else page, problem)
        else:
            self.run("change" if self.answers.was else "install", {"do": "setup", "choices": pack(self.answers.choices())})

    def _servers(self, page: Page, problem: Problem | None) -> str:
        if not self.answers.was:
            self.say(f"Setup installs what is needed to watch and keep this PC's temperatures, clocks, power and game performance. This is version {program.version()}.")
        self.pick(page, "mode", [(LOCAL, "Install InfluxDB + Grafana on this PC", "recommended for a first install; about 550 MB to download"),
                                 (EXISTING, "Send to an existing InfluxDB server", "if you already run InfluxDB + Grafana elsewhere")])
        was = self.answers.was
        if was and was.settings.mode != self.answers.mode:
            self.say("InfluxDB and Grafana on this PC are removed then. What they recorded is kept on this PC, and is not moved to the server."
                     if was.settings.mode == LOCAL else "What was recorded stays on your server. It is not moved to this PC.", "note")
        return "mode"

    def _local(self, page: Page, problem: Problem | None) -> str:
        a = self.answers
        if not (a.was and a.was.settings.mode == LOCAL) and data_from_before():
            self.say("What was recorded before is still on this PC, and setup goes on with it.")

        def warn() -> None:
            lost.set_text(a.deletes())
            lost.set_visible(bool(lost.get_text()))
        self.entry("days", "Days of history to keep", a.get("days"), lambda text: (a.put("days", text), warn()),
                   ("" if a.days_now() else "Leave it empty to keep it as it is now. ") + "0 keeps everything.", problem[1] if problem else "")
        lost = self.say("", "note")
        lost.set_no_show_all(True)
        warn()
        self.tick("lan", "Share Grafana with the home network", "phones and other PCs can open the dashboards, after signing in; InfluxDB stays on this PC only",
                  a.lan, lambda on: a.put("lan", on))
        self.say("Grafana's user name is admin. Setup makes a password for it, and says at the end where it is.", "soft")
        self.say("Both programs run only for you, and a pause stops them too. A separate machine (NAS, Home Assistant, home server) keeps your history if this "
                 "PC is reinstalled.", "soft")
        return "days"

    def _influx(self, page: Page, problem: Problem | None) -> str:
        self.ask_for("influx_url", "InfluxDB address", "For example http://192.168.1.10:8086. Setup finds out which InfluxDB version it is.", problem)
        self.ask_for("database", "Database (InfluxDB 2: bucket)", "An administrator's sign-in, on the next page, makes one that is not there yet.", problem)
        return "influx_url"

    def _account(self, page: Page, problem: Problem | None) -> str:
        a = self.answers
        self.say(f"InfluxDB {a.major}.x answers at {web.address(a.influx_url)}.")
        if web.unencrypted(a.influx_url.strip()):
            self.say("This server's address is plain http: what you enter here crosses your network unencrypted. https is recommended.", "note")
        if a.major == 2:
            self.ask_for("org", "Organization", "", problem)
        what = "token" if a.major > 1 else "sign-in"
        self.pick(page, "admin", [(True, f"Use an administrator's {what} once", "setup makes the database and two accounts with few rights; the administrator's is not stored"),
                                  (False, f"Use {what}s that are there already", "one that can write, for this PC, and one that can read, for Grafana")])
        if a.admin:
            self.ask_login("influx_admin", problem)
            return "influx_admin.token" if a.major > 1 else "influx_admin.user"
        self.ask_login("influx_write", problem, "" if a.major > 1 else "Leave it empty only if your server asks for none.",
                       " for this PC's readings, with the right to write")
        self.ask_login("influx_read", problem, "Leave it empty if Grafana has a data source for this database already.", " for Grafana, with the right to read")
        return "influx_write.token" if a.major > 1 else "influx_write.user"

    def _grafana(self, page: Page, problem: Problem | None) -> str:
        a = self.answers
        self.pick(page, "send", [(True, "Send the dashboards to my Grafana", "now and after every rescan"),
                                 (False, "I will import the dashboards myself", "Dashboards > New > Import; the end of the install says where the files are")])
        if not a.send:
            return "send"
        self.ask_for("grafana_url", "Grafana address", "For example http://192.168.1.10:3000", problem)
        if web.unencrypted(a.grafana_url.strip()):
            self.say("This server's address is plain http: what you enter here crosses your network unencrypted. https is recommended.", "note")
        self.say("Sign in to Grafana with", "strong")
        self.pick(page, "by_token", [(True, "A service-account token", "recommended; with the role Admin it can add the data source, with Editor only dashboards"),
                                     (False, "A user name and password", "a Grafana user with one of these roles")])
        self.ask_login("grafana", problem)
        return "grafana_url"

    def _services(self, page: Page, problem: Problem | None) -> str:
        there = rootpart.installed_version()
        self.say("Some values can be read by the system only. Two small services do that:")
        self.say("\n".join(f"-  {what}" for what in MORE))
        self.say("Everything else is recorded without them too.")
        self.pick(page, "services", [(True, "Install them", f"version {there} is installed; the password is asked for only when they change" if there else
                                      "recommended; the system asks for your password once, in a window of its own"),
                                     (False, "Go on without them", "they are removed, for which the system asks for your password; the values above are then missing"
                                      if there else "the values above are then missing; you can add them later in the settings")])
        if not self.answers.services:
            return "services"
        if rootpart.has_password() is False:
            self.say("This account has no password yet, as SteamOS comes, so they cannot be installed now. Open Konsole in Desktop Mode, type passwd and choose a "
                     "password. Then press Look again. Without one, setup goes on and leaves them out.", "note")
            self.fields["look"] = self._button("Look again", lambda: self.show(page, None, "look"))
            self.fields["look"].set_halign(Gtk.Align.START)
            self.body.add(self.fields["look"])
        elif game_mode() and not there:
            self.say("Game Mode shows no password prompt, so they cannot be installed here. Open LTFA Setup in Desktop Mode for them.", "note")
        else:
            self.say("You type the password into the system's own window. LTFA does not see it, and does not store it.", "soft")
        return "services"

    def _name(self, page: Page, problem: Problem | None) -> str:
        a, was = self.answers, self.answers.was
        known = a.name_now()
        options = [(KEEP, f"Keep the name {known}", "its history goes on" if was else "this PC had it before; its history goes on, when it is in the database") if known else
                   (KEEP, f"Use the name {socket.gethostname()}", "this PC's own; setup asks when another PC has it, or when it knows this PC from before"),
                   (OWN, "Another name", "from now on the data goes there; what was recorded stays under the old name" if known else "for example when several PCs have the same one")]
        if a.offers_other():
            options.append((OTHER, "Continue another PC's history...", "setup shows the PCs in the database, and you choose one; nothing is moved"))
        self.say("The data of this PC is stored under this name, and the dashboards show it.")
        self.pick(page, "naming", options)
        if a.naming == OWN:
            self.ask_for("name", "Name", "Letters, digits, hyphens, dots and underscores. The system's own name is not changed.", problem)
            return "name"
        return "naming"

    def _options(self, page: Page, problem: Problem | None) -> str:
        a = self.answers
        self.tick("tray", "Tray icon", "status, dashboards, pause, benchmarks and exports in the panel of Desktop Mode", a.tray, lambda on: a.put("tray", on))
        self.tick("side_menu", "Side menu in Game Mode", "an entry in Steam's quick access menu (...): status, pause, benchmarks and exports", a.side_menu,
                  lambda on: a.put("side_menu", on))
        self.say(sidemenu.warning(), "soft")
        self.say("Which dashboards do you want?", "strong")

        def make(kind: str, on: bool) -> None:
            (a.dashboards.add if on else a.dashboards.discard)(kind)
        pair: Any = None                            # two beside each other, so that the page needs no scrolling
        for number, kind in enumerate(kind for kind in DASHBOARDS if a.offers(kind)):
            if number % 2 == 0:
                pair = Gtk.Box(homogeneous=True, spacing=12)
                self.body.add(pair)
            self.tick(kind, *DASHBOARDS[kind], kind in a.dashboards, lambda on, kind=kind: make(kind, on), pair)
        self.say("With none ticked, readings still go to InfluxDB, and you can add dashboards later.", "soft")
        return "tray"

    def _summary(self, page: Page, problem: Problem | None) -> str:
        """Before a first install a list. For an install each line leads to its page."""
        if lost := self.answers.deletes():          # above them, where it is seen without scrolling
            self.say(lost, "note")
        grid = Gtk.Grid(column_spacing=24, row_spacing=14)
        for number, (name, text, its) in enumerate(self.answers.summary()):
            if self.answers.was:
                made = self._button("", lambda its=its: self.show(its))
                made.remove(made.get_child())
                made.get_style_context().add_class("choice")
                made.get_accessible().set_name(f"{name}: {text}. Change")
                line = Gtk.Box(spacing=24)
                for part in (_label(name, "strong", width_chars=22), _label(text, hexpand=True), _label("Change", "soft", wrap=False)):
                    line.add(part)
                made.add(line)
                self.body.add(made)
                self.fields[f"row {number}"] = made
            else:
                grid.attach(_label(name, "strong", valign=Gtk.Align.START), 0, number, 1, 1)
                grid.attach(_label(text, hexpand=True), 1, number, 1, 1)
        if not self.answers.was:
            self.body.add(grid)
        self.say("Applying runs setup with these settings: collecting restarts briefly." if self.answers.was else
                 "Nothing on this PC is changed before you press the button below.", "soft")
        return "row 0"

    # ---- setup at work
    def run(self, task: str, order: dict) -> None:
        self.asks_password = False
        self.task, self.order, self.stopping, self.answered, self.said, self.undone = task, order, False, False, "", ""
        self.steps = {name: {"title": title, "state": ""} for name, title in setup.STEPS.items()} if order["do"] == "setup" else {}
        self.began = time.monotonic()
        self.job = Job(order, lambda message: GLib.idle_add(self.heard, message))
        self.progress()

    def progress(self) -> None:
        self.begin("Starting...", reading=True)
        self.about = self.say("")
        self.bar = Gtk.ProgressBar()
        self.body.add(self.bar)
        self.grid = Gtk.Grid(column_spacing=18, row_spacing=7)
        self.rows: dict[str, tuple[Any, Any, Any]] = {}
        self.body.add(self.grid)
        for name in self.steps:
            self._row(name)
        number = self.shown

        def tick() -> bool:
            if number != self.shown:
                return False
            self._tell_time()
            return True
        self._tell_time()
        GLib.timeout_add(500, tick)
        stoppable = self.task != "uninstall" and not self.stopping
        self.end(*([("Stop setup...", self.close)] if stoppable else []), escape=self.close)

    def _tell_time(self) -> None:
        so_far = int(time.monotonic() - self.began)
        text = "Going back to what was there before. This can take a minute." if self.stopping else "This can take a minute." if self.task == "uninstall" else \
            "This can take several minutes, longer when programs have to be downloaded."
        self.about.set_text(f"{text} {so_far // 60}:{so_far % 60:02} so far.")
        now = next((s for s in self.steps.values() if s["state"] == "running"), None)
        if now and now.get("size"):
            self.bar.set_fraction(min(1, now["done"] / now["size"]))
        else:
            self.bar.pulse()

    def _row(self, name: str) -> None:
        step, count = self.steps[name], len(self.rows)
        if name not in self.rows:
            self.rows[name] = (_label("", width_chars=8, valign=Gtk.Align.START), _label(step["title"], valign=Gtk.Align.START), _label("", hexpand=True))
            for column, label in enumerate(self.rows[name]):
                self.grid.attach(label, column, count, 1, 1)
            self.grid.show_all()
        state, title, detail = self.rows[name]
        state.set_text(STATES.get(step["state"], ""))
        for label, style, of in ((state, "good", "done"), (state, "bad", "failed"), (title, "strong", "running"), (title, "soft", "")):
            (label.get_style_context().add_class if step["state"] == of else label.get_style_context().remove_class)(style)
        amount = f" ({step['done'] / 1e6:.0f} of {step['size'] / 1e6:.0f} MB)" if step.get("size", 0) > 1e6 else ""
        text = step.get("detail", "")
        detail.set_text(PROGRAMS.get(text, for_people(text)) + amount)

    def heard(self, message: dict) -> None:
        """A message of the job."""
        if message["kind"] == "ask":
            self.question(message)
        elif message["kind"] == "end":
            self.job = None
            self.finished(message)
        elif message["state"] == "undone":
            self.undone = message["detail"]
        else:
            if message["state"] == "running" and message["detail"]:
                self.said = message["detail"]
            self.steps[message["name"]] = message
            self._row(message["name"])
            if message["state"] == "running":
                self.heading.set_text(message["title"].partition(" (")[0] + "...")
            self.asks_password = message["state"] == "running" and "asks for your password" in message["title"] + message["detail"]
            self._password()

    def _password(self) -> None:
        if self.job and not self.confirming:
            self.status.set_text("Type your password into the system's window. It can be behind this one." if self.asks_password else "")

    def question(self, q: dict) -> None:
        """Which PC this is: one of those the database knows, or a name of its own."""
        own = {"name": q["proposed"]}
        known = [(o["name"], o["label"], o["text"]) for o in q["options"]]
        chosen = [q["selected"] if q["selected"] else None if q["reason"] == "choose" else ""]
        self._ask(q, known, chosen, own, for_people(self.said) if self.answered else "")
        self.window.set_urgency_hint(True)

    def _ask(self, q: dict, known: list, chosen: list, own: dict, why: str = "", focus: str = "pc") -> None:
        self.begin(q["title"])
        if why:
            self.say(why, "note")
        self.say(q["text"])

        def choose(value: str) -> None:
            chosen[0] = value
            GLib.idle_add(lambda: self._ask(q, known, chosen, own, "", f"pc={value}") if self.job else None)
        self.choice("pc", [*known, ("", "Give this PC a name of its own", "its history begins now")], chosen[0], choose)
        if chosen[0] == "":
            self.entry("name", "Name", own["name"], lambda text: own.update(name=text), "No other PC in the database has the name that is proposed.")

        def answer() -> None:
            wrong = "Choose one of them." if chosen[0] is None else pcidentity.name_problem(own["name"].strip()) if chosen[0] == "" else ""
            if wrong:
                self._ask(q, known, chosen, own, wrong, "name" if chosen[0] == "" else "pc")
                return
            self.answered, self.said = True, ""
            self.job.answer({"pc_name": own["name"].strip()} if chosen[0] == "" else {"continue_pc": chosen[0]})
            self.progress()
        self.end(("Stop setup...", self.close), ("Go on", answer), escape=self.close, focus=focus)

    def stop(self) -> None:
        self.stopping = True
        self.job.stop()
        self.progress()

    def finished(self, end: dict) -> None:
        """How it ended: with the dashboard, or with the reason and what to do."""
        how, (good, bad) = end["how"], TASKS[self.task]
        done, stopped = how == "done", how == "stopped" or how == "lost" and self.stopping
        self.begin(good if done else "Setup was stopped" if stopped else bad, "good" if done else "title" if stopped else "bad", reading=True)
        texts = [f"This PC records as {end['pc']}."] if end.get("pc") else []
        if how == "failed":
            texts.append(for_people(end["text"]))
        if how == "lost":
            texts.append("Setup ended in the middle of its work, and could not put things back. Press Try again: it finishes what was begun, or takes it back.")
        if self.undone and not done:
            texts.append(for_people(self.undone))
        elif stopped and how != "lost":
            texts.append("Nothing was changed.")
        if end.get("link"):
            texts.append(f"The dashboard is at {end['link']}")
        for text in texts:
            self.say(text)
        for title, lines in (("Not measured", [f"{what}: {why}" for what, why in end.get("missing", ())]), ("Good to know", end.get("notes", ()))):
            if lines:
                self.say(title, "strong")
                self.say("\n".join(f"-  {for_people(line)}" for line in lines))
                texts += [f"{title}:", *lines]
        buttons: list[Button] = [("Copy the text", lambda: self._copy("\n".join([self.heading.get_text(), *texts])))]
        if done:
            self.answers.forget()
            self.order = {}                 # its passwords
            buttons.append(("Close", self.close))
            if str(end.get("link", "")).startswith(("http://", "https://")):
                buttons.append(("Open the dashboard", lambda: self._open(end["link"])))
        else:
            filled_in = how != "lost" and (self.task == "change" or self.task == "install" and not self.answers.was)
            change = (lambda: self.show(Page.SUMMARY)) if filled_in else self.start
            buttons += [("Close", self.close), ("< Back", change), ("Try again", lambda: self.run(self.task, self.order))]
        self.end(*buttons, escape=self.close)
        self.window.set_urgency_hint(True)

    def _copy(self, text: str) -> None:
        Gtk.Clipboard.get(Gdk.SELECTION_CLIPBOARD).set_text(text, -1)
        self.status.set_text("Copied.")

    def _open(self, link: str) -> None:
        try:
            Gio.AppInfo.launch_default_for_uri(link, None)
        except GLib.Error:
            self.status.set_text("No browser could be opened here. Open the address in one, for example in Desktop Mode.")


def _label(text: str, *styles: str, **more: Any) -> Any:
    made = Gtk.Label(**{"label": text, "xalign": 0, "wrap": True, "wrap_mode": Pango.WrapMode.WORD_CHAR, **more})
    for style in styles:
        if style:
            made.get_style_context().add_class(style)
    return made


def _two_lines(title: str, text: str, **more: Any) -> Any:
    box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, **more)
    box.add(_label(title, "strong"))
    box.add(_label(text, "soft"))
    return box


def main() -> int:
    """Open the window, or bring the one that is open to the front. Returns when it is closed."""
    if os.geteuid() == 0:
        print("Run this as yourself, without sudo. The system asks for your password when it is needed.", file=sys.stderr)
        return 1
    if why := _load_gtk():
        print(why, file=sys.stderr)
        return NO_WINDOW
    _no_core_dump()
    # With the version in its name: the window of a newer package is not taken for the one that is open.
    app = Gtk.Application(application_id=f"io.github.berman510.Ltfa1.Setup{re.sub('[^0-9]', '_', program.version())}")
    opened: list[Window] = []

    def activate(_: Any) -> None:
        if not opened:
            opened.append(Window(app.quit))
            app.add_window(opened[0].window)
        opened[0].window.present()
    app.connect("activate", activate)
    for number in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):       # Ctrl+C, and the end of the session. Setup at work is a process of its own
        if signal.getsignal(number) != signal.SIG_IGN:                  # as under nohup
            signal.signal(number, signal.SIG_DFL)                       # else Python's own, which only leaves a traceback in GTK's loop
            GLib.unix_signal_add(GLib.PRIORITY_DEFAULT, number, app.quit)
    return app.run([])
