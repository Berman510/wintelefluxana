"""The command ltfa. Passwords and tokens come from a prompt or a file, never from an argument, which every program can see."""
import argparse
import contextlib
import getpass
import json
import os
import signal
import sys
import threading
import time
from collections.abc import Callable, Sequence
from dataclasses import replace
from pathlib import Path

from . import benchmark, control, dashboards, export, paths, pcidentity, program, setup, sidemenu
from . import settings as store
from .settings import EXISTING, LOCAL, Login

__all__ = ["main"]

DONE, FAILED, USAGE, INCOMPLETE, NOT_INSTALLED, NO_WINDOW, CANCELLED = 0, 1, 2, 3, 4, 5, 130        # NO_WINDOW: ltfa-setup knows it
EXIT_CODES = {
    "setup": "exit codes: 0 done, 1 failed and taken back, 2 wrong arguments, 3 done but something is not measured, 130 cancelled",
    "status": "exit codes: 0 working, 1 a problem, 2 wrong arguments, 3 paused, 4 not installed",
    "uninstall": "exit codes: 0 done, 1 something could not be removed (run it again), 2 wrong arguments, 130 cancelled",
    "export": "exit codes: 0 saved, 1 failed, 2 wrong arguments, 3 saved without some of it, 4 not installed, 130 cancelled",
    "settings": "exit codes: 0 done, 1 failed, 2 wrong arguments, 5 no window can open here",
    "": "exit codes: 0 done, 1 failed, 2 wrong arguments, 4 not installed",
}
NO_DESKTOP = "there is no desktop"
LOGINS = {
    "influx": ("influx_write", "InfluxDB, for the collector (needs only the right to write)"),
    "influx-read": ("influx_read", "InfluxDB, for Grafana (needs only the right to read)"),
    "influx-admin": ("influx_admin", "InfluxDB's administrator: used once to make the database and the two sign-ins above, not stored"),
    "grafana": ("grafana", "Grafana, to send the dashboards"),
}


class _Usage(Exception):
    pass


def _parser() -> argparse.ArgumentParser:
    main_ = argparse.ArgumentParser(prog="ltfa", description="LTFA records this PC's sensors and the frame rates of its games.", allow_abbrev=False)
    main_.add_argument("--version", action="store_true", help="show the version")
    commands = main_.add_subparsers(dest="command", metavar="COMMAND")

    def command(name: str, help_: str, codes: str = "") -> argparse.ArgumentParser:
        return commands.add_parser(name, help=help_, description=help_, epilog=EXIT_CODES[codes], allow_abbrev=False)

    s = command("setup", "Install, repair, upgrade or change LTFA. Run again without options, it keeps its settings.", "setup")
    where = s.add_argument_group("servers")
    where.add_argument("--local", action="store_true", help="InfluxDB and Grafana on this PC (about 550 MB to download)")
    where.add_argument("--share-grafana", action=argparse.BooleanOptionalAction, default=None, help="open the local Grafana to your home network")
    where.add_argument("--data-folder", type=Path, metavar="FOLDER", help="keep the local database in this folder, for instance on another drive")
    where.add_argument("--influx-url", default="", metavar="URL", help="an InfluxDB that is there, 1.x, 2.x or 3.x")
    where.add_argument("--grafana-url", metavar="URL", help="a Grafana that is there; '' for none")
    where.add_argument("--database", default="", metavar="NAME", help="the database or bucket (pcmetrics)")
    where.add_argument("--org", default="", metavar="NAME", help="the organization, for InfluxDB 2.x")
    where.add_argument("--days", type=int, metavar="N", help="days of history in the database on this PC, where what is older is deleted, or in one made now; 0 for all")
    signs = s.add_argument_group("sign-ins for servers that are there", "With a user name and no file, the password is asked for.")
    for name, (_, about) in LOGINS.items():
        signs.add_argument(f"--{name}-user", default="", metavar="NAME", help=about)
        signs.add_argument(f"--{name}-password-file", type=Path, metavar="FILE", help="a file with the password")
        signs.add_argument(f"--{name}-token-file", type=Path, metavar="FILE", help="a file with a token, instead of a name and password")
    this = s.add_argument_group("this PC")
    names = this.add_mutually_exclusive_group()
    names.add_argument("--pc-name", default="", metavar="NAME", help="store this PC's data under this name")
    names.add_argument("--continue-pc", nargs="?", const="?", default="", metavar="NAME",
                       help="go on with the history of the PC of this name; without a name, choose one")
    this.add_argument("--dashboards", metavar="LIST", help=f"which to make, with commas: {','.join(dashboards.KINDS)}")
    this.add_argument("--system-services", action=argparse.BooleanOptionalAction, default=None,
                      help="the services for frame rates, CPU power, motherboard sensors and drive health, which need your password")
    this.add_argument("--tray", action=argparse.BooleanOptionalAction, default=None, help="show the tray icon when the desktop starts")
    this.add_argument("--side-menu", action=argparse.BooleanOptionalAction, default=None,
                      help="an entry in Steam's quick access menu (...) in Game Mode; it uses Steam's debugging port, and setup says what that means")
    this.add_argument("--package", type=Path, metavar="FILE", help="the downloaded package, with its .sha256 beside it")
    s.add_argument("--yes", action="store_true", help="ask nothing: stop where an answer is needed")
    st = command("status", "Show whether everything works, and what is not measured.", "status")
    st.add_argument("--json", action="store_true", help="for programs")
    command("rescan", "Read the sensors again after a change of hardware, and make the dashboards new.")
    u = command("uninstall", "Remove LTFA. What was recorded stays.", "uninstall")
    u.add_argument("--remove-data", action="store_true", help="delete what was recorded on this PC too; other servers are not touched")
    u.add_argument("--yes", action="store_true", help="do not ask before recorded data is deleted")
    command("pause", f"Stop recording until {paths.command_name()} resume, also after a restart.")
    command("resume", "Record again.")
    command("settings", "Open the window for settings and repair, or for the first install.", "settings")
    _benchmark_parser(command("benchmark", "Measure a game for some time, and compare what was measured."))
    e = command("export", "Save what was recorded in some hours as a ZIP file, without what identifies this PC.", "export")
    e.add_argument("--from", dest="start", default="30 minutes ago", metavar="TIME", help="as in '2 hours ago' or 'yesterday at 10pm' (%(default)s)")
    e.add_argument("--to", dest="end", default="now", metavar="TIME", help="at most 24 hours later (%(default)s)")
    e.add_argument("--full", action="store_true", help="with the names of this PC and its devices: do not post it publicly")
    return main_


def _benchmark_parser(parser: argparse.ArgumentParser) -> None:
    actions = parser.add_subparsers(dest="action", required=True, metavar="ACTION")

    def action(name: str, help_: str) -> argparse.ArgumentParser:
        return actions.add_parser(name, help=help_, description=help_, epilog=EXIT_CODES[""], allow_abbrev=False)
    b = action("start", f"Measure until the time is over, Ctrl+C or {paths.command_name()} benchmark stop.")
    b.add_argument("name")
    b.add_argument("--game", default="", metavar="PROGRAM", help="as in Game.exe; without it, the one with the most frames")
    b.add_argument("--seconds", type=int, default=0, metavar="N", help="how long (5 to 7200)")
    b.add_argument("--delay", type=int, default=0, metavar="N", help="begin so many seconds later (up to 600)")
    b.add_argument("--gpu", type=int, default=-1, metavar="NUMBER", help="the graphics card, when there are several")
    b.add_argument("--notes", default="", metavar="TEXT")
    action("stop", "End the one that runs, and keep its result.")
    action("cancel", "End the one that runs, or close one that was left open, marked as aborted.")
    action("finish", "Work out the result of one that was cut short or left open, and close it.")
    action("list", "Show what was measured.")
    c = action("compare", "Show two of them beside each other.")
    c.add_argument("baseline", help="an id from the list, its beginning, or latest")
    c.add_argument("candidate")
    c = action("choose", "Work out a result again, for another of its programs.")
    c.add_argument("benchmark")
    c.add_argument("program")
    action("send", "Send a result to InfluxDB again.").add_argument("benchmark")


# ---------------------------------------------------------------------- what is shown

def _say(text: str = "", end: str = "\n", error: bool = False) -> None:
    """Show it, when somebody is there: a terminal that was closed, or a pipe that nobody reads, stops nothing."""
    stream = sys.stderr if error else sys.stdout
    try:
        print(text, end=end, file=stream, flush=True)
    except OSError:
        with contextlib.suppress(OSError):          # what is left in it goes nowhere, or Python would fail on it at its end
            nowhere = os.open(os.devnull, os.O_WRONLY)
            os.dup2(nowhere, stream.fileno())
            os.close(nowhere)


class _Progress:
    """Setup's steps as lines: one when a step is done, and on a terminal a changing one while it runs."""

    def __init__(self) -> None:
        self.live, self.width, self.last = sys.stdout.isatty(), 0, ""

    def _show(self, text: str, keep: bool) -> None:
        if self.live:
            _say("\r" + text[:110].ljust(self.width), end="\n" if keep else "")
            self.width = 0 if keep else min(len(text), 110)
        else:
            _say(text)

    def __call__(self, step: setup.Step) -> None:
        if step.state == "running":
            amount = f" {100 * step.done // step.size}%" if step.size else ""
            text = f"  ...     {step.title}{': ' + step.detail if step.detail else ''}"
            # Into a file or a pipe each text goes once, without the percentages.
            if self.live or (step.detail and text != self.last):
                self._show(text + amount, False)
            self.last = text
            return
        label = {"done": "ok", "skipped": "skipped", "failed": "FAILED", "undone": "undone"}[step.state]
        title = "" if step.state == "undone" else step.title
        self._line(f"  {label:<8}{title}{': ' if title and step.detail else ''}{step.detail}")

    def _line(self, text: str) -> None:
        if self.live and self.width:
            _say("\r" + " " * self.width + "\r", end="")
        self.width = 0
        _say(text)


def _result(result: setup.Result) -> int:
    _say(f"\nThis PC records as {result.pc}.")
    if result.link:
        _say(f"Open the dashboard: {result.link}")
    if result.missing:
        _say("\nNot measured:")
        for m in result.missing:
            _say(f"  - {m.what}: {m.why}")
    if result.notes:
        _say("\nGood to know:")
        for note in result.notes:
            _say(f"  - {note}")
    return INCOMPLETE if result.missing else DONE


# ---------------------------------------------------------------------- what is asked

def _ask(text: str, default: str = "") -> str:
    return input(f"{text}{f' [{default}]' if default else ''}: ").strip() or default


def _yes(text: str, default: bool) -> bool:
    return _ask(f"{text} ({'Y/n' if default else 'y/N'})").lower()[:1] in (("y", "") if default else ("y",))


def _which_pc(q: pcidentity.Question) -> pcidentity.Answer | None:
    print(f"\n{q.title}\n{q.text}")
    for number, option in enumerate(q.options, 1):
        print(f"  {number}. {option.label}{' - ' + option.text if option.text else ''}")
    own = len(q.options) + 1
    print(f"  {own}. A name of its own")
    first = next((n for n, o in enumerate(q.options, 1) if o.name == q.selected), None)
    while True:
        said = _ask("Number", str(first or own if q.reason != "choose" else ""))
        if said.isdecimal() and 1 <= int(said) < own:
            return pcidentity.Answer(continue_pc=q.options[int(said) - 1].name)
        if said == str(own):
            return pcidentity.Answer(pc_name=_ask("Name", q.proposed))


def _secret_file(path: Path) -> str:
    try:
        text = path.read_text(encoding="utf-8").strip("\r\n")
    except (OSError, UnicodeDecodeError) as error:
        raise _Usage(f"{path} could not be read: {getattr(error, 'strerror', None) or 'it is not text'}") from None
    if not text or "\n" in text:
        raise _Usage(f"{path} has to hold the password or token as its only line.")
    return text


def _login(options: argparse.Namespace, name: str, asks: bool) -> Login:
    key = name.replace("-", "_")
    user, password, token = (getattr(options, f"{key}_{part}") for part in ("user", "password_file", "token_file"))
    if token and (user or password):
        raise _Usage(f"Give --{name}-token-file or --{name}-user, not both.")
    if password and not user:
        raise _Usage(f"--{name}-password-file needs --{name}-user.")
    if token:
        return Login(token=_secret_file(token))
    if not user:
        return Login()
    if not password and not asks:
        raise _Usage(f"--{name}-user needs --{name}-password-file when nothing can be asked.")
    return Login(user, _secret_file(password) if password else getpass.getpass(f"Password of {user}: "))


def _sign_in(what: str) -> Login:
    user = _ask(f"User name for {what} (empty to use a token)")
    if user:
        return Login(user, getpass.getpass("Password: "))
    return Login(token=getpass.getpass("Token: ").strip())


def _choices(o: argparse.Namespace, asks: bool) -> setup.Choices:
    if o.local and (o.influx_url or o.grafana_url):
        raise _Usage("Give --local or the addresses of servers that are there, not both.")
    got = {field: _login(o, name, asks) for name, (field, _) in LOGINS.items()}
    mode, url, grafana_url, share = LOCAL if o.local else "", o.influx_url, o.grafana_url, o.share_grafana
    untouched = not (o.local or url or grafana_url is not None or any(got.values()) or share is not None or o.data_folder)
    if asks and untouched and not (setup.installed() or setup.chosen()[0]) and not paths.telegraf_env().exists():
        print("Where should the data go?\n  1. InfluxDB and Grafana on this PC (about 550 MB to download)\n  2. Servers that are there already")
        if _ask("Number", "1") == "2":
            mode, url = EXISTING, _ask("Address of InfluxDB, for instance http://server:8086")
            print("An administrator's sign-in is used once, to make the database and sign-ins with few rights. It is not stored.")
            admin = _yes("Do you have an administrator's sign-in for InfluxDB", True)
            got["influx_admin" if admin else "influx_write"] = _sign_in("InfluxDB")
            grafana_url = _ask("Address of Grafana, empty for none")
            if grafana_url:
                got["grafana"] = _sign_in("Grafana")
        else:
            mode, share = LOCAL, _yes("Share Grafana with your home network, to open the dashboards on other devices", False)
    return setup.Choices(
        mode=mode, lan=share, days=o.days, data_folder=o.data_folder, influx_url=url, database=o.database, org=o.org, grafana_url=grafana_url,
        dashboards=None if o.dashboards is None else tuple(k for k in o.dashboards.split(",") if k), pc_name=o.pc_name,
        continue_pc="" if o.continue_pc == "?" else o.continue_pc, another_pc=o.continue_pc == "?", system_services=o.system_services,
        package=o.package, tray=o.tray, side_menu=o.side_menu, **got)


# ---------------------------------------------------------------------- the commands

def _setup(o: argparse.Namespace) -> int:
    asks = not o.yes and sys.stdin.isatty()
    choices = _choices(o, asks)
    if asks and (lost := setup.deletes_older(choices, store.load_settings())) and not _yes(f"{lost} Go on", False):
        raise pcidentity.Cancelled("Nothing was changed.")
    if choices.side_menu and not sidemenu.is_on():
        _say(sidemenu.warning())
        if asks and not _yes("Turn the side menu on", False):
            choices = replace(choices, side_menu=False)     # None would be what was chosen for a setup that was cut off
    _say(f"LTFA {program.version()} (beta)")
    code, ltfa = _result(setup.run(choices, _Progress(), ask=_which_pc if asks else None)), paths.command_name()
    _say(f"\nLater, in a terminal: {ltfa} status shows how it is doing, and {ltfa} --help what else there is.")
    return code


def _status(o: argparse.Namespace) -> int:
    got = setup.status()
    if o.json:
        _say(json.dumps(got, indent=2))
    elif got["state"] == "not installed":
        _say(got["problems"][0])
    else:
        newest, services = got["influxdb"]["newest_value_seconds"], got["system_services"]
        where = "on this PC" if got["mode"] == LOCAL else "existing server"
        states = ", ".join(f"{name} {state}" for name, state in services["states"].items())
        _say(f"LTFA {got['version']} (beta): {got['state']}\n"
             f"  This PC          {got['pc']}\n"
             f"  Collector        {got['collector'] or 'unknown'}\n"
             f"  System services  {states or 'not installed'}\n"
             f"  InfluxDB         {got['influxdb']['url']} ({where}), "
             f"{got['influxdb']['error'] or ('newest value ' + str(newest) + ' seconds old' if newest is not None else 'no values')}\n"
             f"  Grafana          {got['grafana']['error'] or got['link'] or got['grafana']['url'] or 'none'}")
        for title, lines in (("Problems", got["problems"]), ("Not measured", [f"{m['what']}: {m['why']}" for m in got["missing"]])):
            if lines:
                _say(f"\n{title}:\n" + "\n".join(f"  - {line}" for line in lines))
    return {"working": DONE, "paused": INCOMPLETE, "not installed": NOT_INSTALLED}.get(got["state"], FAILED)


def _uninstall(o: argparse.Namespace) -> int:
    if o.remove_data and not o.yes:
        if not sys.stdin.isatty():
            raise _Usage("--remove-data needs --yes when nothing can be asked.")
        if not _yes("Delete everything that was recorded on this PC? It cannot be brought back", False):
            return CANCELLED
    for note in setup.uninstall(o.remove_data, _Progress()):
        _say(note)
    _say("LTFA is removed.")
    return DONE


def _simple(action: Callable[[], None], said: str) -> Callable[[argparse.Namespace], int]:
    def run(o: argparse.Namespace) -> int:
        if not setup.installed():
            return _not_installed()
        action()
        _say(said)
        return DONE
    return run


def _rescan(o: argparse.Namespace) -> int:
    if not setup.installed():
        return _not_installed()
    _result(setup.rescan(_Progress()))
    return DONE


def _settings(o: argparse.Namespace) -> int:
    if why := _no_window():
        instead = f"{paths.command_name()} setup --help" if setup.installed() else "sh ltfa-setup in the folder of the package"
        _say(f"The settings window cannot open here, as {why}: {'open it in Desktop Mode, or ' if why == NO_DESKTOP else ''}type {instead}.", error=True)
        return NO_WINDOW
    from . import setup_window
    return setup_window.main()


def _no_window() -> str:
    """Why no window can open, '' when one can. It needs GTK, which the desktop of SteamOS has."""
    if not (os.environ.get("DISPLAY") or os.environ.get("WAYLAND_DISPLAY")):
        return NO_DESKTOP
    try:
        import gi
        gi.require_version("Gtk", "3.0")
        from gi.repository import Gtk
    except (ImportError, ValueError):
        return "GTK 3 for Python is missing"
    return "" if Gtk.init_check()[0] else "the desktop does not answer"


def _benchmark(o: argparse.Namespace) -> int:
    if not setup.installed():
        return _not_installed()
    if o.action == "start":
        stop = threading.Event()
        for name in ("SIGINT", "SIGTERM", "SIGHUP"):            # its end, which keeps the result
            with contextlib.suppress(AttributeError):
                if signal.getsignal(getattr(signal, name)) != signal.SIG_IGN:       # as in main()
                    signal.signal(getattr(signal, name), lambda *_: stop.set())
        request = {name: getattr(o, name) for name in ("name", "game", "seconds", "delay", "gpu", "notes")}
        _say(benchmark.run(request, stop, lambda text: _say(f"{text}...")))
    elif o.action in ("stop", "cancel"):
        if benchmark.stop(o.action == "cancel"):
            _say("The benchmark ends now.")
        elif o.action == "cancel":
            _say(benchmark.finish(cancel=True))         # one that was left open; that says so too when there is none
        else:
            there, ltfa = benchmark.state()["running"], paths.command_name()
            _say(f"The benchmark {there['name']} has ended already, and is still open: {ltfa} benchmark finish works out its result, and "
                 f"{ltfa} benchmark cancel closes it also without InfluxDB, marked as aborted." if there else "No benchmark is running.", error=True)
            return FAILED
    elif o.action == "finish":
        _say(benchmark.finish())
    elif o.action == "choose":
        _say(benchmark.choose(o.benchmark, o.program))
    elif o.action == "send":
        _say(benchmark.send(o.benchmark))
    elif o.action == "list":
        for one in benchmark.sessions():
            fps = one.get("results", {}).get("fps_avg")
            _say(f"{one['id']}  {one['status']:<11}  {f'{fps} FPS' if fps else '':<12}  {one['name']}")
    else:
        got = benchmark.compare(o.baseline, o.candidate)
        for row in got["rows"]:
            percent = "" if row["percent"] is None else f"{row['percent']:+.1f} %"
            _say(f"{row['metric']:<24}{row['baseline']:>12g}{row['candidate']:>12g}{percent:>10}  {row['verdict']}".rstrip())
        for row in got["config"]:
            _say(f"{row['label']}: {row['old'] or 'unknown'} -> {row['new'] or 'unknown'}")
        for text in got["warnings"]:
            _say(f"Note: {text}")
    return DONE


def _export(o: argparse.Namespace) -> int:
    if not setup.installed():
        return _not_installed()
    try:
        start, end = export.parse_time(o.start), export.parse_time(o.end)
    except ValueError as error:
        raise _Usage(str(error)) from None
    now = time.time()
    made = export.run(min(start, now), min(end, now), o.full, lambda text: _say(f"{text}..."), threading.Event())
    _say(made.text())
    return INCOMPLETE if made.truncated or made.failed else DONE


def _not_installed() -> int:
    _say(f"LTFA is not installed. Run {paths.command_name()} setup.", error=True)
    return NOT_INSTALLED


def main(arguments: Sequence[str] | None = None) -> int:
    parser = _parser()
    options = parser.parse_args(arguments)
    if options.version:
        _say(f"LTFA {program.version()}")
        return DONE
    if not options.command:
        parser.print_help()
        return USAGE

    def interrupted(number: int, frame: object) -> None:
        # Once is enough: a closed terminal sends SIGHUP twice, its shell as well, and the second must not cut off the way back.
        for other in numbers:
            signal.signal(other, signal.SIG_IGN)
        raise KeyboardInterrupt
    numbers = []
    for name in ("SIGINT", "SIGTERM", "SIGHUP"):        # a closed terminal: go back to what was there, as after Ctrl+C
        with contextlib.suppress(AttributeError, ValueError):
            number = getattr(signal, name)
            if signal.getsignal(number) != signal.SIG_IGN:      # as under nohup, or in the background of a script
                signal.signal(number, interrupted)
                numbers.append(number)
    command = {"setup": _setup, "status": _status, "rescan": _rescan, "uninstall": _uninstall, "pause": _simple(control.pause, "Recording is paused."),
               "resume": _simple(setup.resume, "Recording again."), "settings": _settings, "benchmark": _benchmark, "export": _export}[options.command]
    try:
        return command(options)
    except _Usage as error:
        _say(f"ltfa {options.command}: {error}", error=True)
        return USAGE
    except (KeyboardInterrupt, EOFError, pcidentity.Cancelled):
        _say("\nCancelled.", error=True)
        return CANCELLED
    except setup.SetupError as error:
        _say(f"\n{error}", error=True)
        return FAILED
    except (benchmark.Error, export.Error, store.SettingsError, OSError, *setup.ERRORS) as error:
        _say(f"\n{error}", error=True)
        return FAILED
