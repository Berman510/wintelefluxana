"""The side menu: an entry of our own in Steam's quick access menu ("..."), for Game Mode. Off until someone turns it on.

Steam's interface is web pages, and Steam opens Chromium's debugging port for them, on this PC only, when a switch file is there. This
service connects to that port, puts sidemenu.js into the page that draws the menu, and keeps the entry there. It opens no port itself.
Like the tray it knows nothing by itself: every state and every action is control.py's, over D-Bus. Without it recording goes on.

WHAT IS TRUSTED. Nothing that comes over the port: any program that can reach it can control Steam's interface, and can press our buttons.
So the page never says what to do. It gets a list of buttons, and sends back the name of one; that name has to be in the list that was
sent last, and the action with all its values is the one kept here beside it. Presses are limited in number. What is shown comes from Status()
and Live(), which hold no address and no secret, and an export is always the shareable one. Links() is never asked.

WHO HAS THE PORT. Before anything is sent, the program that listens there has to be Steam's: /proc/net/tcp gives its account, which has to be
ours, and its socket, which has to be open in a process steamwebhelper whose program is in this account's Steam folder. After connecting the same
is checked for the other end of our own connection, so nobody can have taken its place in between. What cannot be known counts as no. This finds
other programs and other accounts; a program of this account can change Steam itself, and no check here could help against that. A program that
listens for IPv6 can have the port for IPv4 too; it is never Steam's, and gets nothing but a connection that is closed again.

WHAT IT COSTS. Without Steam two files in /proc are read every WAIT seconds. Once the entry is in, a look every CHECK seconds sees whether it
still is; Steam's page also says so itself when its menu is built anew. Status and values are asked for only while our tab is on the screen: the
script learns that from what Steam gives the menu's contents to draw, and every answer to new values says it again.

WHEN STEAM CHANGED and its menu is not as expected, the script touches nothing, and state() says "unsupported". It says so too when the entry is
in and only the controller does not reach its buttons; the panel then says it as well.
"""
import base64
import contextlib
import hashlib
import json
import os
import re
import secrets
import socket
import sys
import time
import traceback
from collections import deque
from collections.abc import Callable, Iterator, Sequence
from dataclasses import dataclass, replace
from pathlib import Path
from typing import Any

if __name__ == "__main__":              # as the service, see unit(): python3 -IB <folder>/ltfa/sidemenu.py
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
    from ltfa.sidemenu import main
    sys.exit(main())

from . import paths, tray
from .settings import problem, write_file
from .tray import CONTROL, CONTROL_OBJECT, Id

__all__ = ["UNIT", "SideMenuError", "warning", "state", "panel", "Picks", "Broken", "WebSocket", "pages", "owner", "Steam", "install", "remove",
           "is_on", "files", "unit", "take_out", "main"]

UNIT = "ltfa-sidemenu.service"
OWN_NAME = CONTROL + ".SideMenu"
PORT = 8080                 # Steam's, as Decky Loader uses it too
WAIT = 10                   # seconds between two tries while Steam is not there
CHECK = 60                  # seconds between two looks at whether the entry is still there
SOON = 5                    # the same while the menu is being built
SETTLE = 60                 # seconds that Game Mode has for building its menu before it counts as one that we do not know
EVERY = 2                   # seconds between new values while the menu is open
STATUS_EVERY = 6            # the same for Status(), whose looks are 5 seconds apart anyway
PATIENCE = 5                # seconds for connecting, and for sending
ANSWER = 10                 # seconds for an answer
MOST = 4 << 20              # bytes of one message
BINDING = "ltfaSidemenu"    # what the page calls
GOODBYE = 3                 # seconds for taking the entry out of Steam's menu
NO_CONTROLLER = "the controller does not reach its buttons in this Steam version; touch and a mouse do"


class SideMenuError(Exception):
    """It cannot be turned on. The message is for people."""


class Broken(Exception):
    """The other side is gone, or does not speak as agreed."""


# ---------------------------------------------------------------------- what the panel shows

LENGTHS = ((120, "2 minutes"), (180, "3 minutes"), (300, "5 minutes"), (600, "10 minutes"), (0, "until you stop it"), (60, "1 minute"))
DELAYS = ((10, "in 10 seconds"), (30, "in 30 seconds"), (60, "in a minute"), (0, "at once"))
RANGES = ((1800, "Last 30 minutes"), (3600, "Last hour"), (3 * 3600, "Last 3 hours"), (12 * 3600, "Last 12 hours"), (24 * 3600, "Last 24 hours"))
VALUES = (("fps", "FPS", ""), ("fps_1_low", "1% low", ""), ("gpu_temperature", "GPU", " °C"), ("gpu_hot_spot", "GPU hot spot", " °C"), ("gpu_power", "GPU power", " W"),
          ("gpu_usage", "GPU load", "%"), ("cpu_temperature", "CPU", " °C"), ("cpu_power", "CPU power", " W"))
FAILED = {"pause": "Pause did not complete", "resume": "Resume did not complete", "rescan": "The hardware was not read again",
          "benchmark": "The benchmark did not complete", "export": "Nothing was exported"}
RESULT_STAYS = 600          # seconds that the result of the last action is shown


@dataclass(frozen=True)
class Picks:
    """What is unfolded, and what is chosen for the next benchmark."""
    section: str = ""
    game: str = ""                      # '': find it
    length: int = LENGTHS[0][0]
    delay: int = DELAYS[0][0]


def _after(now: object, choices: Sequence[Any]) -> Any:
    """The next one, and the first after the last."""
    return choices[(choices.index(now) + 1) % len(choices)] if now in choices else choices[0]


def panel(status: dict | None, live: dict, error: str = "", now: float = 0, picks: Picks = Picks(), asking: bool = False,
          said: tuple[bool, str] | None = None) -> tuple[dict, dict[str, tuple]]:
    """
    What the page gets, and what each of its buttons does: the name of a button -> ('pick', new Picks), ('call', method, its types, values),
    ('export', seconds) or ('update',). One that is off is not in the second, and one without an id is only a text. Entries and words are
    those of the tray. said: whether it is good news, and the text.
    """
    items, s = tray.view(status, error, now, asking), status or {}
    buttons: list[dict] = []
    does: dict[str, tuple] = {}

    def button(name: str, text: str, do: tuple, on: bool = True, inside: bool = False, place: str = "") -> None:
        # place: that of the button, which stays the same one on the screen when it is for something else now, and keeps the focus.
        buttons.append({"id": name, "place": place or name, "text": text, "off": not on, "in": inside})
        if on:
            does[name] = do

    def about(name: str, text: str) -> None:
        buttons.append({"place": f"about-{name}", "text": text})

    def unfold(name: str, text: str, on: bool = True) -> bool:
        open_ = picks.section == name and on
        button(name, text, ("pick", replace(picks, section="" if open_ else name)), on)
        return open_

    notes = [{"text": said[1], "bad": not said[0]}] if said else []
    result = s.get("result")
    if result and not said and 0 <= now - result["at"] < RESULT_STAYS and (result["text"] or not result["good"]):
        notes.append({"text": result["text"] if result["good"] else f"{FAILED.get(result['action'], 'That did not complete')}: {result['text']}", "bad": not result["good"]})

    paused, item = s.get("paused"), items[Id.PAUSE]
    button("resume" if paused else "pause", item.label, ("call", "Resume" if paused else "Pause", "", ()), item.enabled, place="pause")
    _benchmark_buttons(items, s, picks, button, unfold)
    if items[Id.EXPORT].visible and unfold("export", items[Id.EXPORT].label, items[Id.LAST_30].enabled):
        about("export", "For a vendor or a forum: hardware readings and the names of games, without notes. This PC's names, addresses and serial numbers are replaced "
                        "where the check finds them. Look through it before you publish it. Saved on this PC, and not uploaded.")
        for seconds, text in RANGES:
            button(f"export-{seconds}", text, ("export", seconds), inside=True)
    if unfold("rescan", items[Id.RESCAN].label, items[Id.RESCAN].enabled):
        about("rescan", tray.rescan_window()["text"])
        button("rescan-now", "Rescan now", ("call", "Rescan", "", ()), inside=True)
    button("update", items[Id.UPDATE].label, ("update",), items[Id.UPDATE].enabled)

    lines = [{"text": items[id_].label, "dot": items[id_].dot} for id_ in (Id.COLLECTOR, Id.SENSORS, Id.INFLUXDB)]
    if items[Id.PROBLEM].visible:
        lines += [{"text": f"Needs attention: {problem}", "dot": "degraded"} for problem in s["problems"]]
    if items[Id.GAP].visible:
        lines += [{"text": f"Not measured: {m['what']} - {m['why']}", "dot": ""} for m in s["missing"]]
    return {"head": str(live["game"] or "No game is running") if "game" in live else "",
            "values": [[name, f"{live[key]:.0f}{mark}"] for key, name, mark in VALUES if isinstance(live.get(key), (int, float))],
            "notes": notes, "lines": lines[:15], "buttons": buttons, "back": bool(picks.section),
            "foot": f"Settings, dashboards and full exports are in Desktop Mode. {items[Id.TITLE].label}"}, does


def _benchmark_buttons(items: dict[int, tray.Item], s: dict, picks: Picks, button: Callable[..., None], unfold: Callable[..., bool]) -> None:
    item, there = items[Id.BENCHMARK], s.get("benchmarks") or {"running": None, "last": None, "games": []}
    if not item.visible:
        return
    if runs := there["running"]:
        button("finish" if runs["interrupted"] else "stop", item.label, ("call", "StopBenchmark", "(b)", (False,)), item.enabled, place="benchmark")
    elif unfold("benchmark", item.label, item.enabled):
        games = ["", *there["games"]]
        game = picks.game if picks.game in games else ""            # it may have ended since
        button("game", f"Game: {game or 'detect automatically'}", ("pick", replace(picks, game=_after(game, games))), inside=True)
        button("length", f"Length: {dict(LENGTHS)[picks.length]}", ("pick", replace(picks, length=_after(picks.length, [n for n, _ in LENGTHS]))), inside=True)
        button("delay", f"Begins: {dict(DELAYS)[picks.delay]}", ("pick", replace(picks, delay=_after(picks.delay, [n for n, _ in DELAYS]))), inside=True)
        button("start", "Start", ("call", "StartBenchmark", "(ssuus)", (game or "Benchmark", game, picks.length, picks.delay, "")), inside=True)
    if items[Id.CANCEL].visible:
        button("cancel", items[Id.CANCEL].label, ("call", "StopBenchmark", "(b)", (True,)), items[Id.CANCEL].enabled)
    if items[Id.CHANGE_GAME].visible and unfold("programs", items[Id.CHANGE_GAME].label, items[Id.CHANGE_GAME].enabled):
        last = there["last"]
        for number, p in enumerate(last["programs"][:8]):
            button(f"program-{number}", f"{p['name']}: {p['fps']:.0f} FPS on average{' (this result)' if p['used'] else ''}",
                   ("call", "ChooseGame", "(ss)", (last["id"], p["name"])), not p["used"], True)


def _update_text(answer: dict) -> tuple[bool, str]:
    """For an updates.Answer. Installing needs the password, and Game Mode has nowhere to ask for it."""
    if answer["state"] == "available":
        return True, f"Version {answer['latest']} is available. Install it in Desktop Mode, from LTFA's tray icon: that needs your password."
    shown = tray.update_window(answer)
    return answer["state"] != "failed", f"{shown['heading']}. {shown['problem'] or shown['text']}"


# ---------------------------------------------------------------------- HTTP and WebSocket, as far as the debugging port needs them

def _some(connection: socket.socket, end: float) -> bytes:
    left = end - time.monotonic()
    if left <= 0:
        raise Broken("no answer in time")
    try:
        connection.settimeout(left)
        data = connection.recv(65536)
    except OSError as error:
        raise Broken(f"no answer ({type(error).__name__})") from None
    if not data:
        raise Broken("the connection was closed")
    return data


def _request(port: int, path: str, more: str = "", end: float | None = None) -> tuple[socket.socket, int, dict[str, str], bytes, float]:
    """Send a request to this PC. Returns the connection, the status, the head, what came after it, and until when the rest has to be there."""
    end = end or time.monotonic() + PATIENCE
    try:
        connection = socket.create_connection(("127.0.0.1", port), max(0.01, end - time.monotonic()))
    except OSError as error:
        raise Broken(f"no connection ({type(error).__name__})") from None
    try:
        try:
            # No Origin: with one Chromium takes it for a web page, and refuses.
            connection.sendall(f"GET {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n{more}\r\n".encode("ascii"))
        except OSError as error:
            raise Broken(f"nothing could be sent ({type(error).__name__})") from None
        data = b""
        while b"\r\n\r\n" not in data:
            if len(data) > 16384:
                raise Broken("an answer without an end of its head")
            data += _some(connection, end)
        head, _, rest = data.partition(b"\r\n\r\n")
        first, *lines = head.decode("latin-1").split("\r\n")
        if not (found := re.fullmatch(r"HTTP/1\.[01] (\d{3})(?: .*)?", first)):
            raise Broken("no HTTP")
        named = dict(line.split(":", 1) for line in lines if ":" in line)
        return connection, int(found[1]), {name.strip().lower(): value.strip() for name, value in named.items()}, rest, end
    except BaseException:
        connection.close()
        raise


def pages(port: int = PORT, end: float | None = None) -> list[dict[str, str]]:
    """The pages that can be connected to, each with id, title and url."""
    connection, status, head, data, end = _request(port, "/json", "Connection: close\r\n", end)
    with connection:
        length = head.get("content-length", "")
        if status != 200 or not re.fullmatch(r"\d{1,7}", length) or int(length) > MOST:
            raise Broken("not the answer of a debugging port")
        while len(data) < int(length):
            data += _some(connection, end)
    try:
        found = json.loads(data[:int(length)])
    except (ValueError, RecursionError):
        raise Broken("not the answer of a debugging port") from None
    wanted = ("id", "title", "url")
    return [{name: p[name] for name in wanted} for p in (found if isinstance(found, list) else []) if isinstance(p, dict) and p.get("type") == "page"
            and all(isinstance(p.get(name), str) for name in wanted) and re.fullmatch(r"[\w-]{1,64}", p["id"], re.ASCII)]


def _shared_page(port: int, end: float | None = None) -> str:
    """The one that draws the menu, by its id. '' while Steam is starting."""
    return next((p["id"] for p in pages(port, end) if p["title"] in ("SharedJSContext", "Steam Shared Context presented by Valve™")
                 and p["url"].startswith("https://steamloopback.host/")), "")


class WebSocket:
    """A connection to one page (RFC 6455), for text only. Every error is Broken, and then it is of no more use."""

    def __init__(self, port: int, page: str, end: float | None = None):
        key = base64.b64encode(secrets.token_bytes(16)).decode()
        self.socket, status, head, rest, _ = _request(port, f"/devtools/page/{page}", "Connection: Upgrade\r\nUpgrade: websocket\r\n"
                                                      f"Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: {key}\r\n", end)
        want = base64.b64encode(hashlib.sha1(f"{key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11".encode(), usedforsecurity=False).digest()).decode()
        if status != 101 or head.get("upgrade", "").lower() != "websocket" or head.get("sec-websocket-accept") != want:
            self.socket.close()
            raise Broken("no WebSocket")
        self._data, self._message = bytearray(rest), None

    def send(self, text: str) -> None:
        self._frame(1, text.encode("utf-8"))

    def _frame(self, kind: int, data: bytes) -> None:
        size = len(data)
        length = bytes([0x80 | size]) if size < 126 else b"\xfe" + size.to_bytes(2, "big") if size < 65536 else b"\xff" + size.to_bytes(8, "big")
        mask = secrets.token_bytes(4)
        covered = int.from_bytes(data, "big") ^ int.from_bytes((mask * (size // 4 + 1))[:size], "big")
        try:
            self.socket.settimeout(PATIENCE)
            self.socket.sendall(bytes([0x80 | kind]) + length + mask + covered.to_bytes(size, "big"))
        except OSError as error:
            raise Broken(f"nothing could be sent ({type(error).__name__})") from None

    def read(self, end: float | None = None) -> list[str]:
        """Wait for data, and return the messages that are whole now."""
        self._data += _some(self.socket, end or time.monotonic() + PATIENCE)
        return list(self._messages())

    def _messages(self) -> Iterator[str]:
        while (frame := self._next()) is not None:
            last, kind, data = frame
            if kind == 8:
                with contextlib.suppress(Broken):
                    self._frame(8, data[:2])
                raise Broken("the page has ended")
            if kind == 9:
                self._frame(10, data)
            if kind > 7:
                continue
            if (kind == 1) != (self._message is None):          # a beginning inside a message, or a rest without a beginning
                raise Broken("frames out of order")
            message = self._message if self._message is not None else bytearray()
            message += data
            if len(message) > MOST:
                raise Broken("a message that is too long")
            self._message = None if last else message
            if last:
                try:
                    yield message.decode("utf-8")
                except UnicodeDecodeError:
                    raise Broken("a message that is no text") from None

    def _next(self) -> tuple[bool, int, bytes] | None:
        """One frame, when all of it is there."""
        data = self._data
        if len(data) < 2:
            return None
        last, kind, size = bool(data[0] & 0x80), data[0] & 0x0f, data[1]
        if data[0] & 0x70 or size > 127 or kind not in (0, 1, 8, 9, 10) or (kind > 7 and (size > 125 or not last)):
            raise Broken("a frame that is not allowed")         # extensions, a mask, binary data
        begin = 2
        if size > 125:
            begin = 4 if size == 126 else 10
            if len(data) < begin:
                return None
            size = int.from_bytes(data[2:begin], "big")
        if size > MOST:
            raise Broken("a message that is too long")
        if len(data) < begin + size:
            return None
        frame = bytes(data[begin:begin + size])
        del data[:begin + size]
        return last, kind, frame

    def ask(self, script: str, end: float) -> Any:
        """What a script in the page returns. For a connection that is for this question only."""
        self.send(json.dumps({"id": 1, "method": "Runtime.evaluate", "params": {"expression": script, "returnByValue": True, "silent": True}}))
        while True:
            for text in self.read(end):
                try:
                    message = json.loads(text)
                    if message.get("id") == 1:
                        return message["result"]["result"].get("value")
                except (ValueError, LookupError, TypeError, AttributeError, RecursionError):
                    raise Broken("not a message of the protocol") from None

    def close(self) -> None:
        self.socket.close()


# ---------------------------------------------------------------------- whose port it is

PROC = Path("/proc")
LISTENS, CONNECTED = "0A", "01"


def _written(address: bytes) -> str:
    """As /proc/net/tcp and tcp6 write it."""
    return "".join(f"{int.from_bytes(address[n:n + 4], sys.byteorder):08X}" for n in range(0, len(address), 4))


LOCAL, ALL = _written(bytes([127, 0, 0, 1])), _written(bytes(4))
MAPPED = bytes(10) + b"\xff\xff"                                             # the addresses of IPv4 in IPv6
FOR_BOTH = [_written(bytes(16)), _written(MAPPED + bytes(4)), _written(MAPPED + bytes([127, 0, 0, 1]))]


def _sockets(table: str = "tcp") -> Iterator[tuple[str, str, str, int, str]]:
    """Every TCP socket for IPv4 on this PC, or for IPv6 with tcp6: both ends, its state, its account and its number."""
    with open(PROC / "net" / table, encoding="ascii") as file:
        next(file, None)
        for line in file:
            f = line.split()
            yield f[1], f[2], f[3], int(f[7]), f[9]


def _steam_folder() -> Path:
    return paths.home() / ".steam/steam"


def _web_processes() -> Iterator[Path]:
    """The processes of this account that draw Steam's interface, as folders in /proc."""
    folders = tuple(f"{os.path.realpath(folder)}/" for folder in (_steam_folder(), paths.home() / ".local/share/Steam"))
    try:
        there = list(PROC.iterdir())
    except OSError:
        return
    for process in there:
        if process.name.isdecimal():
            with contextlib.suppress(OSError):                              # it has ended, or is somebody else's
                if process.stat().st_uid == os.getuid() and (process / "comm").read_text().strip() == "steamwebhelper" \
                        and os.readlink(process / "exe").removesuffix(" (deleted)").startswith(folders):
                    yield process


def _has(process: Path, number: str) -> bool:
    """Whether this socket is open in it."""
    with contextlib.suppress(OSError), os.scandir(process / "fd") as entries:
        for entry in entries:
            with contextlib.suppress(OSError):
                if os.readlink(entry.path) == f"socket:[{number}]":
                    return True
    return False


def _listeners(port: int, addresses: Sequence[str], table: str = "tcp") -> list[tuple[int, str]]:
    return [(account, number) for here, _, state_, account, number in _sockets(table) if state_ == LISTENS and here in [f"{a}:{port:04X}" for a in addresses]]


def _takes_ipv4(port: int) -> bool:
    """Whether somebody answers there for IPv4. Only for one who listens for IPv6: /proc does not say whether that is for both."""
    with contextlib.suppress(OSError):
        socket.create_connection(("127.0.0.1", port), 1).close()
        return True
    return False


def owner(port: int = PORT) -> tuple[str, Path | None]:
    """Who listens there: 'nobody', 'steam' with its process, 'other' for another program, or 'account' for one of another account."""
    there = _listeners(port, (LOCAL, ALL))
    both = []
    if not there:
        with contextlib.suppress(FileNotFoundError):                        # a PC without IPv6
            both = _listeners(port, FOR_BOTH, "tcp6")
        if not both or not _takes_ipv4(port):
            return "nobody", None
    if any(account != os.getuid() for account, _ in there or both):
        return "account", None
    process = next((p for p in _web_processes() if all(_has(p, number) for _, number in there)), None) if there else None
    return ("steam", process) if process else ("other", None)


def _speaks_to(connection: socket.socket, process: Path) -> bool:
    """Whether the other end of our connection is open in this process."""
    (_, own), (_, port) = connection.getsockname(), connection.getpeername()
    return any(here == f"{LOCAL}:{port:04X}" and there == f"{LOCAL}:{own:04X}" and state_ == CONNECTED and account == os.getuid() and _has(process, number)
               for here, there, state_, account, number in _sockets())


def _steam_runs() -> bool:
    with contextlib.suppress(OSError, ValueError):
        pid = int((paths.home() / ".steam/steam.pid").read_text())
        return (PROC / str(pid) / "comm").read_text().strip() == "steam"
    return False


# ---------------------------------------------------------------------- the entry in Steam's menu

def take_out(port: int = PORT) -> bool:
    """Take the entry out of Steam's menu, over a connection only for that: the service has none just now, or has ended. Whether none is left."""
    end = time.monotonic() + GOODBYE
    try:
        _, process = owner(port)
        if not process or not (page := _shared_page(port, end)):
            return True                                         # no Steam with a menu
        with contextlib.closing(WebSocket(port, page, end)) as connection:
            return _speaks_to(connection.socket, process) and \
                connection.ask('(() => { const ours = window[Symbol.for("ltfa.sidemenu")]; return ours ? ours.remove() : true; })()', end) is True
    except (Broken, OSError, ValueError, LookupError):
        return False


class Steam:
    """
    Puts the entry into Steam's menu and keeps it there. heard(what, name) gets 'open' and 'close' when our tab comes to the screen and leaves
    it, and 'press' with the name of a button. tells(state, text) is called with what state() says from then on.
    """

    def __init__(self, GLib: Any, heard: Callable[[str, str], None], tells: Callable[[str, str], None], port: int = PORT):
        self.GLib, self.heard, self.tells, self.port = GLib, heard, tells, port
        self.script = Path(__file__).with_suffix(".js").read_text(encoding="utf-8")
        self.connection: WebSocket | None = None
        self.source = self.timer = 0
        self.object = ""                                        # the script's, in the page
        self.number = 0
        self.asked: dict[int, tuple[Callable[[dict | None], None], int]] = {}
        self.messages: deque[float] = deque()
        self.since: float | None = None                         # since when it is not as it should be
        self.closed_since: float | None = None                  # since when Steam runs without its port
        self.looked: dict = {}                                  # the last answer of look()
        self.ending = False

    # ------------------------------------------------------------------ coming and going

    def start(self) -> None:
        self._next(0, self._connect)

    def _next(self, seconds: float, what: Callable[[], None]) -> None:
        """The one thing that is done next, instead of what was to be."""
        if self.timer:
            self.GLib.source_remove(self.timer)

        def now() -> bool:
            self.timer = 0
            what()
            return False
        self.timer = self.GLib.timeout_add(round(seconds * 1000), now) if seconds < 1 else self.GLib.timeout_add_seconds(round(seconds), now)

    def _connect(self) -> None:
        wait = WAIT
        try:
            who, process = owner(self.port)
            if who == "nobody":
                self._is_closed()
            elif who == "account":
                self.tells("blocked", f"another account of this PC uses port {self.port}, which Steam needs for it")
            elif process is None:
                self.tells("blocked", f"another program uses port {self.port}, which Steam needs for it")
            else:
                self.closed_since = None
                if page := _shared_page(self.port):
                    connection = WebSocket(self.port, page)
                    if _speaks_to(connection.socket, process):
                        self._connected(connection)
                        return
                    connection.close()
                    self.tells("blocked", f"another program uses port {self.port}, which Steam needs for it")
                else:
                    self.tells("waiting", "Steam is starting")
                    wait = SOON
        except (Broken, OSError, ValueError, LookupError) as error:         # also a line of /proc that is not as expected
            self.tells("waiting", "Steam does not answer")
            print(f"Steam does not answer: {error}", file=sys.stderr, flush=True)
        self._next(wait, self._connect)

    def _is_closed(self) -> None:
        if not _steam_runs():
            self.closed_since = None
            self.tells("waiting", "Steam is not running")
            return
        self.closed_since = self.closed_since or time.monotonic()
        if time.monotonic() - self.closed_since < SETTLE:
            self.tells("waiting", "Steam is starting")
        else:
            self.tells("restart", "restart Steam once, and it is there" if _switch().exists() else
                       "Steam's switch for it is gone, which Decky's uninstaller removes too: turn the side menu off and on again")

    def _connected(self, connection: WebSocket) -> None:
        GLib = self.GLib
        self.connection, self.object, self.since = connection, "", None
        self.source = GLib.io_add_watch(connection.socket.fileno(), GLib.PRIORITY_DEFAULT, GLib.IOCondition.IN | GLib.IOCondition.HUP | GLib.IOCondition.ERR,
                                        self._readable)
        self._next(0, self._look)

    def _lost(self, why: str, wait: float = 0) -> None:
        """Steam has ended, or what came from there cannot be used."""
        if not self.connection:
            return
        print(f"The connection to Steam ended: {why}.", file=sys.stderr, flush=True)
        self.GLib.source_remove(self.source)
        self.connection.close()
        self.connection, self.object = None, ""
        for _, timer in self.asked.values():
            self.GLib.source_remove(timer)
        self.asked.clear()
        self.messages.clear()
        self.heard("close", "")
        if not self.ending:
            self.tells("waiting", "Steam is not running")
            self._next(wait or WAIT, self._connect)

    def stop(self, done: Callable[[], object]) -> None:
        """Take the entry out of Steam's menu. done() is called then, or after GOODBYE seconds."""
        self.ending = True
        if self.timer:
            self.GLib.source_remove(self.timer)
            self.timer = 0
        if not self.connection or not self.object:              # Steam did not answer, or the script failed: the entry can be there all the same
            if not take_out(self.port):
                print("The entry may stay in Steam's menu until Steam starts again.", file=sys.stderr, flush=True)
            done()
            return
        self.GLib.timeout_add_seconds(GOODBYE, done)
        self._page("remove", then=lambda _: self._ask("Runtime.removeBinding", {"name": BINDING}, lambda _: done()))

    # ------------------------------------------------------------------ talking

    def _ask(self, method: str, values: dict, then: Callable[[dict | None], None] = lambda result: None) -> None:
        """then(result), or then(None) when the page refuses. Without an answer the connection is given up."""
        if not self.connection:
            return
        self.number += 1
        self.asked[self.number] = then, self.GLib.timeout_add_seconds(ANSWER, self._late)
        try:
            self.connection.send(json.dumps({"id": self.number, "method": method, "params": values}))
        except Broken as error:
            self._lost(str(error))

    def _late(self) -> bool:
        self._lost("no answer in time")
        return True                                             # _lost() has removed this timer

    def _page(self, function: str, *values: object, then: Callable[[Any], None] = lambda answer: None) -> None:
        """Call a function of the script's object. The values are arguments of the protocol, and never part of a program's text."""
        def done(result: dict | None) -> None:
            if result is None or "exceptionDetails" in result:
                # The page was loaded anew, and the script is gone with the old one. Otherwise an error of the script's own: a new one it is, too.
                self.object = ""
                self.heard("close", "")
                if self.ending:
                    then(None)
                else:
                    self._next(1 if result is None else SOON, self._look)
                return
            answer = result.get("result")
            then(answer.get("value") if isinstance(answer, dict) else None)
        self._ask("Runtime.callFunctionOn", {"functionDeclaration": f"function(...values) {{ return this.{function}(...values); }}", "objectId": self.object,
                                             "arguments": [{"value": value} for value in values], "returnByValue": True, "silent": True}, done)

    def _readable(self, *_: object) -> bool:
        connection = self.connection
        try:
            for message in connection.read():
                self._got(message)
                if self.connection is not connection:           # given up because of it
                    return False
        except Broken as error:
            self._lost(str(error))
            return False
        except Exception:
            traceback.print_exc()
            self._lost("an error of ours")
            return False
        return True

    def _got(self, text: str) -> None:
        try:
            message = json.loads(text)
        except (ValueError, RecursionError):
            raise Broken("no JSON") from None
        if not isinstance(message, dict):
            raise Broken("not a message of the protocol")
        number, result, values = message.get("id"), message.get("result"), message.get("params")
        if type(number) is int and number in self.asked:
            then, timer = self.asked.pop(number)
            self.GLib.source_remove(timer)
            then(result if isinstance(result, dict) else None)
        elif message.get("method") == "Runtime.bindingCalled" and isinstance(values, dict) and values.get("name") == BINDING:
            self._called(values.get("payload"))

    def _called(self, payload: object) -> None:
        """What the page says. Anyone who can reach the port can say it."""
        now = time.monotonic()
        while self.messages and now - self.messages[0] > 10:
            self.messages.popleft()
        self.messages.append(now)
        if len(self.messages) > 60:                             # nobody presses that fast
            self._lost("too many messages from the page", CHECK)
            return
        try:
            message = json.loads(payload) if isinstance(payload, str) and len(payload) <= 300 else None
        except (ValueError, RecursionError):
            return
        if not isinstance(message, dict):
            return
        what, name = message.get("do"), message.get("id")
        if what == "look" and not self.ending:
            self._next(1, self._look)
        elif what in ("open", "close"):
            self.heard(what, "")
        elif what == "press" and isinstance(name, str) and re.fullmatch(r"[a-z0-9-]{1,30}", name):
            self.heard("press", name)

    # ------------------------------------------------------------------ the entry

    def _look(self) -> None:
        if not self.connection:
            return
        if self.object:
            self._page("look", then=self._looked)
            return

        def made(result: dict | None) -> None:
            there = (result or {}).get("result")
            name = there.get("objectId") if isinstance(there, dict) else None
            if isinstance(name, str) and "exceptionDetails" not in result:
                self.object = name
                self._ask("Runtime.removeBinding", {"name": BINDING})       # the script before took it away, and while it counts as there it is not made again
                self._ask("Runtime.addBinding", {"name": BINDING})
                self._page("look", then=self._looked)
            else:
                self._looked({"state": "unfit", "why": "the script did not run", "game_mode": True})
        self._ask("Runtime.evaluate", {"expression": self.script, "objectGroup": "ltfa", "silent": True}, made)

    def _looked(self, answer: object) -> None:
        self.looked = answer = answer if isinstance(answer, dict) else {}
        if answer.get("state") == "in":
            self.since = None
            self.tells(*(("unsupported", NO_CONTROLLER) if self.without_controller() else ("ready", "in Steam's quick access menu")))
            self._next(CHECK, self._look)
            return
        if answer.get("state") == "deaf":                       # the page cannot call us: a new script, and the way back with it
            self.object = ""
        now = time.monotonic()
        self.since = self.since or now
        waited = now - self.since
        if not (answer.get("game_mode") is True or self._has_menu()):
            self.since = now                                    # the time for building the menu begins with Game Mode
            self.tells("waiting", "it is in Game Mode only")
            self._next(WAIT, self._look)
            return
        if waited >= SETTLE:
            self.tells("unsupported", "not supported by this Steam version")
            print(f"Steam's menu is not as expected: {str(answer.get('why', ''))[:200]!r}", file=sys.stderr, flush=True)
        self._next(CHECK if waited >= SETTLE else SOON, self._look)

    def without_controller(self) -> bool:
        """Whether the buttons of our page are ones that a controller does not reach."""
        return self.looked.get("controller") is False

    def _has_menu(self) -> bool:
        """Whether the window of the menu is there, by its name, which is not translated."""
        try:
            return any(p["title"].startswith("QuickAccess") for p in pages(self.port))
        except Broken:
            return False

    def show(self, view: dict, seen: Callable[[bool], None]) -> None:
        """What the panel says from now on. seen(whether it is on the screen)."""
        if self.object and not self.ending:
            self._page("show", view, then=lambda answer: seen(answer is True))


# ---------------------------------------------------------------------- the service

class Service:
    """Between Steam's menu and the control service."""

    def __init__(self, Gio: Any, GLib: Any, port: int = PORT):
        self.Gio, self.GLib = Gio, GLib
        self.loop = GLib.MainLoop()
        self.bus = Gio.bus_get_sync(Gio.BusType.SESSION, None)
        self.steam = Steam(GLib, self._heard, _remember, port)
        self.status: dict | None = None
        self.live: dict = {}
        self.error = ""
        self.picks, self.said = Picks(), None
        self.does: dict[str, tuple] = {}                        # what each button did that was sent last
        self.asked_status = 0.0
        self.pending: set[str] = set()                          # methods without an answer yet
        self.again = False                                      # the state changed while it was being asked for
        self.timer, self.asking = 0, False
        self.actions: deque[float] = deque()

    def run(self) -> int:
        Gio, GLib = self.Gio, self.GLib
        self.bus.signal_subscribe(CONTROL, CONTROL, "Changed", CONTROL_OBJECT, None, Gio.DBusSignalFlags.NONE, lambda *_: self._ask_status() if self.timer else None)
        Gio.bus_own_name_on_connection(self.bus, OWN_NAME, Gio.BusNameOwnerFlags.DO_NOT_QUEUE, lambda *_: self.steam.start(), self._second)
        for number in (2, 15):                                  # SIGINT, SIGTERM
            GLib.unix_signal_add(GLib.PRIORITY_DEFAULT, number, self._end)
        self.loop.run()
        return 0

    def _second(self, bus: Any, name: str) -> None:
        print("The side menu runs already.", file=sys.stderr, flush=True)
        self.loop.quit()

    def _end(self) -> bool:
        self.steam.stop(self.loop.quit)
        return False

    # ------------------------------------------------------------------ the control service

    def _control(self, method: str, types: str = "", values: tuple = (), then: Callable[[Any], None] = lambda answer: None,
                 failed: Callable[[str], None] | None = None) -> None:
        """One call of a method at a time. What it refuses is shown, unless failed takes it."""
        if method in self.pending:
            return
        self.pending.add(method)

        def done(bus: Any, result: Any) -> None:
            self.pending.discard(method)
            try:
                answer = bus.call_finish(result).unpack()
            except self.GLib.Error as problem:
                kind = self.Gio.DBusError.get_remote_error(problem) or ""
                (failed or (lambda text: self._say(False, text)))(problem.message.split(f"{kind}: ", 1)[-1] if kind.startswith(CONTROL) else
                                                                  "LTFA's control service does not answer. Recording goes on without it.")
                return
            then(json.loads(answer[0]) if answer else None)
        self.bus.call(CONTROL, CONTROL_OBJECT, CONTROL, method, self.GLib.Variant(types, values) if types else None, None, self.Gio.DBusCallFlags.NONE,
                      30000, None, done)

    def _ask_status(self) -> None:
        if "Status" in self.pending:
            self.again = True
            return
        self.asked_status = time.monotonic()

        def done(status: dict | None, error: str) -> None:
            self.status, self.error = status, error             # never the last known state with an error
            self._show()
            if self.again:
                self.again = False
                self._ask_status()
        self._control("Status", then=lambda status: done(status, ""), failed=lambda text: done(None, f"Status could not be read: {text}"))

    def _ask_live(self) -> None:
        def done(live: dict) -> None:
            self.live = live
            self._show()
        self._control("Live", then=done, failed=lambda text: done({}))

    # ------------------------------------------------------------------ the menu

    def _heard(self, what: str, name: str) -> None:
        if what == "open" and not self.timer:
            self.status, self.live, self.error, self.picks, self.said = None, {}, "", Picks(), None
            self.timer = self.GLib.timeout_add_seconds(EVERY, self._tick)
            self._ask_status()
            self._ask_live()
        elif what == "close" and self.timer:
            self.GLib.source_remove(self.timer)
            self.timer, self.does = 0, {}
        elif what == "press" and self.timer:
            self._pressed(name)

    def _tick(self) -> bool:
        self._ask_live()
        if time.monotonic() - self.asked_status >= STATUS_EVERY - 0.5:
            self._ask_status()
        self._show()                                            # also without an answer: it says whether anybody looks
        return True

    def _show(self) -> None:
        if not self.timer:
            return
        view, self.does = panel(self.status, self.live, self.error, time.time(), self.picks, self.asking, self.said)
        if self.steam.without_controller():
            view["notes"].append({"text": f"{NO_CONTROLLER[0].upper()}{NO_CONTROLLER[1:]}.", "bad": True})
        self.steam.show(view, lambda seen: None if seen else self._heard("close", ""))

    def _say(self, good: bool, text: str) -> None:
        self.said = good, text
        self._show()

    def _pressed(self, name: str) -> None:
        do = ("pick", replace(self.picks, section="")) if name == "back" else self.does.get(name)
        if do and do[0] == "pick":
            self.picks, self.said = do[1], None
        elif do and self._too_many():
            self.said = False, "That was a lot at once. Wait a minute."
        elif do:
            self.picks, self.said = replace(self.picks, section=""), None
            if do[0] == "update":
                self._check_for_updates()
            elif do[0] == "export":
                now = int(time.time())
                self._control("Export", "(xxb)", (now - do[1], now, False), lambda _: self._ask_status())
            else:
                self._control(*do[1:], lambda _: self._ask_status())
        self._show()                                            # also after one that is no longer there: the page shows an old list

    def _too_many(self) -> bool:
        now = time.monotonic()
        while self.actions and now - self.actions[0] > 60:
            self.actions.popleft()
        if len(self.actions) >= 12:
            return True
        self.actions.append(now)
        return False

    def _check_for_updates(self) -> None:
        def done(good: bool, text: str) -> None:
            self.asking = False
            self._say(good, text)
        self.asking = True
        self._control("CheckForUpdates", then=lambda answer: done(*_update_text(answer)), failed=lambda text: done(False, text))


def main() -> int:
    if os.geteuid() == 0:
        print("Run this as yourself, without sudo.", file=sys.stderr)
        return 1
    from gi.repository import Gio, GLib
    return Service(Gio, GLib).run()


# ---------------------------------------------------------------------- what others get to know

def _state_file() -> Path:
    return paths.state_dir() / "sidemenu.json"


def _remember(now: str, text: str) -> None:
    """For state(). That this Steam version is not supported is found in Game Mode and read in Desktop Mode, so waiting does not replace it."""
    old = _read(_state_file())
    if (old.get("state"), old.get("text")) == (now, text) or (now == "waiting" and old.get("state") == "unsupported"):
        return
    with contextlib.suppress(OSError):
        write_file(_state_file(), json.dumps({"state": now, "text": text, "at": int(time.time())}) + "\n")


def _read(file: Path) -> dict:
    try:
        found = json.loads(file.read_text(encoding="utf-8"))
        return found if isinstance(found, dict) else {}
    except (OSError, ValueError):
        return {}


STATES = ("off", "waiting", "restart", "ready", "unsupported", "blocked")


def state() -> dict:
    """
    For control.status(): state, text (the rest of a sentence that begins with 'Side menu:') and at, seconds since 1970, since when.
    off; waiting: for Steam or its Game Mode, nothing is wrong; ready; and those that a person should see: restart (of Steam, once),
    unsupported (by this Steam version, as a whole or with the controller) and blocked (somebody else has the port; or it is off, and our switch
    file is still there). Quick, from files.
    """
    if not is_on():
        return {"state": "blocked", "text": "off, but Steam's debugging port is still open: run LTFA's setup again, and it closes", "at": 0} if _is_left() else \
            {"state": "off", "text": "off", "at": 0}
    found = _read(_state_file())
    if found.get("state") in STATES[1:] and isinstance(found.get("text"), str) and type(found.get("at")) is int:
        return {name: found[name] for name in ("state", "text", "at")}
    return {"state": "waiting", "text": "starting", "at": 0}


# ---------------------------------------------------------------------- Steam's switch
#
# One that we made is never forgotten, and never left without saying so. It is noted before it gets its name, and the note goes after it, so an
# end at any moment leaves nothing that is not noted. The note says in which folder it is: ~/.steam/steam is a link, which people delete, and
# Steam makes it anew. While the note is there and the side menu is off, state() says so, and the next run of setup or uninstall tries again.

DECKY_UNIT = Path("/etc/systemd/system/plugin_loader.service")


def _switch() -> Path:
    """
    With this file Steam opens the debugging port at its next start. Name and place are from Decky Loader's public installer, which makes
    the same one: github.com/SteamDeckHomebrew/decky-installer, cli/install_release.sh, line 50. Its cli/uninstall.sh always deletes it.
    """
    return _steam_folder() / ".cef-enable-remote-debugging"


def _new_switch() -> Path:
    """Its name until it is noted. It means nothing to Steam."""
    return _switch().with_name(f"{_switch().name}.ltfa")


def _made_file() -> Path:
    """Which switch file we made."""
    return paths.state_dir() / "sidemenu-switch.json"


def _ours() -> Path:
    """The switch that we made, where the note says; without one there, where Steam looks. Raises OSError when that cannot be seen."""
    folder = _read(_made_file()).get("folder")
    if isinstance(folder, str):
        with contextlib.suppress(FileNotFoundError):
            (there := Path(folder) / _switch().name).lstat()
            return there
    return _switch()


def _has_decky() -> bool:
    try:
        return DECKY_UNIT.exists() or (paths.home() / "homebrew/services/PluginLoader").exists()
    except OSError:                         # its folder is root's
        return True


def _identity(file: Path) -> dict:
    """Of one file. Decky's installer, for instance, makes it anew or sets its time: then it is no longer only ours."""
    found = file.lstat()
    return {"number": found.st_ino, "time": found.st_mtime_ns, "size": found.st_size}


def _is_ours() -> bool:
    """Whether the switch that is there is the one we made. Raises OSError when that cannot be seen."""
    try:
        return _identity(_ours()).items() <= json.loads(_made_file().read_text(encoding="utf-8")).items()
    except (FileNotFoundError, ValueError, AttributeError):
        return False


def _is_left() -> bool:
    """Whether the switch is there only because of us."""
    with contextlib.suppress(OSError):
        return _is_ours() and not _has_decky()
    return False


def _make_switch() -> bool:
    """Create it when it is missing. Whether this did."""
    if not _steam_folder().is_dir():
        raise SideMenuError("Steam's folder was not found in this account. Start Steam once, then turn the side menu on.")
    if os.path.lexists(_switch()):
        return False
    if _is_ours():                              # in the folder where Steam was before: the new note is not of that one
        _ours().unlink()
    new = _new_switch()
    try:
        new.touch(0o644)
        write_file(_made_file(), json.dumps(_identity(new) | {"folder": os.path.realpath(new.parent)}) + "\n")
        try:
            os.link(new, _switch())
        except FileExistsError:                 # somebody else made it just now, and the note is not of that one
            return False
        return True
    finally:
        new.unlink(missing_ok=True)


def _remove_switch() -> str:
    """Delete it when it is the one we made and nobody else needs it. Returns what there is to say about it."""
    switch = _ours()
    try:
        switch.lstat()
    except FileNotFoundError:
        return ""
    if _has_decky():
        return "Steam's debugging port stays open: Decky Loader uses it."
    if not _is_ours():
        return f"Steam's debugging port stays open: its switch file was not made by LTFA. To close it, delete {switch} and restart Steam."
    switch.unlink()
    return "Steam's debugging port closes at Steam's next start."


def warning() -> str:
    """What a person has to read before turning it on."""
    return ("The side menu uses Steam's debugging port. While that port is open, any program on this PC can control Steam's interface through it: it can see what "
            "Steam shows, act in Steam as you, and press the buttons of LTFA's menu. So that menu shows no address or password, and deletes nothing. "
            "The port answers on this PC only, and it stays open until you turn the side menu off and restart Steam."
            + (" On this PC it is open already, because Decky Loader uses it." if _has_decky() and _switch().exists() else ""))


# ---------------------------------------------------------------------- its files

def files() -> list[Path]:
    return [paths.user_units_dir() / UNIT, paths.user_units_dir() / "default.target.wants" / UNIT]


def is_on() -> bool:
    return files()[0].exists()


def unit() -> str:
    from . import control
    return f'''[Unit]
Description=LTFA side menu: an entry in Steam's quick access menu

[Service]
ExecStart={control.command("sidemenu")}
{control.environment()}Restart=on-failure
RestartSec=10
TimeoutStopSec=20
Nice=10
OOMScoreAdjust=500
MemoryMax=200M
LimitCORE=0
UMask=0077
NoNewPrivileges=yes

[Install]
WantedBy=default.target
'''


def install(on: bool | None = None) -> str:
    """
    on: turn it on; show warning() first. None: as it was, with the files of a newer version when it is on, and when it is off without a switch
    of ours that was left. Turning it on or off may have been cut off, and has left the unit then: that counts as on, and is finished.
    Returns what to do next, or ''. Raises SideMenuError, OSError or collector.CollectorError; then it is off as before.
    Call it after control.install().
    """
    from . import collector
    was, said = is_on(), []
    if not (on or was):
        if _is_left() and (left := remove(said.append)):
            raise SideMenuError(f"Could not remove {'; '.join(left)}.")
        return " ".join(said)
    try:
        made = _make_switch() if on else False
        on = on or not (files()[1].exists() and _state_file().exists())        # not enabled, or its service has never run since
        write_file(files()[0], unit(), 0o644)
        collector.systemctl("daemon-reload")
        collector.systemctl("reset-failed", UNIT, check=False)
        if not was:
            _state_file().unlink(missing_ok=True)
        if on:                                  # also when it was: that turning on may have ended before this
            collector.systemctl("enable", UNIT)
        collector.systemctl("restart" if on else "try-restart", UNIT)
    except BaseException as error:
        if not was and (left := remove()) and isinstance(error, Exception):
            raise SideMenuError(f"{problem(error) if isinstance(error, OSError) else error} And this could not be removed again: {'; '.join(left)}.") from error
        raise
    if not on:
        return ""
    return "Restart Steam once. Then LTFA is in the quick access menu (...) of Game Mode." if made else \
        "LTFA is in the quick access menu (...) of Game Mode. If it is not, restart Steam once."


def remove(say: Callable[[str], object] = lambda text: None) -> list[str]:
    """Turn it off: the service takes its entry out of Steam's menu as it ends. say: gets what there is to know about Steam's menu and port.
    Returns what could not be removed; calling it again tries that again."""
    from . import collector
    was, problems = is_on(), []
    with contextlib.suppress(OSError):          # before its service ends, so that state() never calls it ready without one; again below
        _state_file().unlink(missing_ok=True)
    collector.systemctl("stop", UNIT, check=False)
    collector.systemctl("disable", UNIT, check=False)
    if was and not take_out():
        say("If LTFA is still in the quick access menu, restart Steam once.")
    try:
        if (was or _made_file().exists()) and (text := _remove_switch()):
            say(text)
        note = [] if _is_ours() else [_made_file()]
    except OSError as error:
        problems.append(f"{error.filename or _switch()} ({error.strerror})")
        note = []
    for path in (_new_switch(), _state_file(), *note, *reversed(files())):          # the unit last: until then it counts as on
        try:
            path.unlink(missing_ok=True)
        except OSError as error:
            problems.append(f"{path} ({error.strerror})")
    with contextlib.suppress(OSError):
        paths.state_dir().rmdir()
    collector.systemctl("daemon-reload", check=False)
    return problems
