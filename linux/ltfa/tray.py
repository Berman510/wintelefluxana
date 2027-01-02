"""The tray icon of Desktop Mode: shows how the recording is doing, and passes what is chosen in its menu on to the control service.

It knows nothing by itself: every state and every action is control.py's, over D-Bus. Without it, or when it breaks, recording goes on.
Words and rules are those of the Windows tray (docs/tray.md).

The icon speaks org.kde.StatusNotifierItem and its menu com.canonical.dbusmenu, which KDE's panel shows, with what PyGObject has in
itself. GTK 3 is only for a window, which is a process of its own (--window): so the icon stays small, and a window that breaks does not
take it along. While a panel shows the icon the state is asked for once a minute and whenever the menu opens; without one, never.
"""
import contextlib
import html
import json
import math
import os
import struct
import sys
import time
import zlib
from collections.abc import Callable, Sequence
from dataclasses import dataclass
from enum import IntEnum
from functools import cache
from pathlib import Path
from typing import Any

if __name__ == "__main__":              # as the service, see unit(): python3 -IB <folder>/ltfa/tray.py
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
    from ltfa.tray import main
    sys.exit(main(sys.argv[1:]))

from . import paths
from .settings import write_file

__all__ = ["UNIT", "Id", "Item", "view", "overall", "tooltip", "paint", "install", "remove", "files", "unit", "main"]

UNIT = "ltfa-tray.service"
# As in control.py, which is not loaded here: it brings all of setup with it. A test compares them.
CONTROL, CONTROL_OBJECT = "io.github.berman510.Ltfa1", "/io/github/berman510/Ltfa1"
OWN_NAME = CONTROL + ".Tray"
WATCHER = "org.kde.StatusNotifierWatcher"
NOTIFICATIONS = "org.freedesktop.Notifications"
ITEM, MENU = "/StatusNotifierItem", "/MenuBar"
EVERY = 60                  # seconds between two looks while a panel shows the icon
CHECKING = "checking..."    # what control.py says of a line that it cannot know yet
OLD = 5                     # seconds after which opening the menu looks again
SETTLED = 120               # seconds after the start in which GitHub is not asked
SECOND_LOOK = 30            # seconds after which a problem that has just come is looked at again, before it is said
ICON = "utilities-system-monitor"
TOKENS = ("XDG_ACTIVATION_TOKEN", "DESKTOP_STARTUP_ID")     # what a new window needs to come to the front


# ---------------------------------------------------------------------- the menu: what it shows for a state

class Id(IntEnum):
    """The entries. Their numbers and their order never change while the tray runs, only what they show."""
    ROOT = 0
    TITLE, COLLECTOR, SENSORS, INFLUXDB, GAP, PROBLEM, SIDE_MENU = range(1, 8)
    DASHBOARD, CASE_DISPLAY = 10, 11
    PAUSE, BENCHMARK, CANCEL, CHANGE_GAME = range(20, 24)
    EXPORT, LAST_30, CUSTOM, EXPORTS_FOLDER = range(30, 34)
    UPDATE, SETTINGS, RESCAN, EXIT = range(40, 44)


SEPARATORS = range(90, 95)
TREE: dict[int, tuple[int, ...]] = {
    Id.ROOT: (Id.TITLE, Id.COLLECTOR, Id.SENSORS, Id.INFLUXDB, Id.GAP, Id.PROBLEM, Id.SIDE_MENU, 90, Id.DASHBOARD, Id.CASE_DISPLAY, 91,
              Id.PAUSE, Id.BENCHMARK, Id.CANCEL, Id.CHANGE_GAME, Id.EXPORT, 92, Id.UPDATE, Id.SETTINGS, Id.RESCAN, 93, Id.EXIT),
    Id.EXPORT: (Id.LAST_30, Id.CUSTOM, 94, Id.EXPORTS_FOLDER),
}


@dataclass(frozen=True)
class Item:
    label: str
    enabled: bool = True
    visible: bool = True
    dot: str = ""                       # a state: a dot in its colour is beside the text


def _short(text: str, most: int) -> str:
    return text if len(text) <= most else text[:most - 3] + "..."


def _gap(missing: Sequence[dict]) -> str:
    names, reasons = [m["what"] for m in missing], {m["why"] for m in missing}
    some = f"{names[0]}, {names[1]} and {len(names) - 2} more" if len(names) > 2 else " and ".join(names)
    return _short(f"Not measured: {some}{f' - {reasons.pop()}' if len(reasons) == 1 else ''}", 110) + "..."


def view(status: dict | None, error: str = "", now: float = 0, asking: bool = False) -> dict[int, Item]:
    """
    Every entry for an answer of Control.status(), None before the first one. error: why there is no answer. asking: GitHub is being asked.
    What this version or this install does not have is not visible.
    """
    s = status or {"installed": True, "version": "", "paused": None, "checking": [], "lines": {}, "error": "", "missing": [], "problems": [],
                   "dashboard": False, "case_display": False,
                   "settings": False, "actions": {}, "benchmarks": None, "exports": False, "update": "", "overall": "unknown"}
    error = error or s["error"]
    known, paused, actions = bool(status) and not error, s["paused"], s["actions"]
    usable = bool(status) and s["installed"]
    items = {Id.TITLE: Item(f"LTFA {s['version']} (beta)".replace("  ", " "), False)}
    for id_, key, name in ((Id.COLLECTOR, "collector", "Collector"), (Id.SENSORS, "sensors", "Sensors"), (Id.INFLUXDB, "influxdb", "InfluxDB")):
        line = s["lines"].get(key)
        if error:
            text, dot = _short(error, 110) if id_ == Id.COLLECTOR else f"{name}: unknown", ""
        elif line and line["detail"] != CHECKING:
            again = " (checking again)" if key in s["checking"] else ""
            text, dot = _short(f"{name}: {line['state']} - {line['detail']}", 110 - len(again)) + again, line["state"]
        else:
            text, dot = f"{name}: {CHECKING}", ""
        items[id_] = Item(text, False, dot=dot)
    items[Id.GAP] = Item(_gap(s["missing"]) if s["missing"] else "Not measured", visible=known and bool(s["missing"]))
    items[Id.PROBLEM] = Item(_short(f"Needs attention: {s['problems'][0]}", 107).rstrip(".") + "..." if s["problems"] else "Needs attention", visible=known and bool(s["problems"]))
    side = s.get("side_menu") or {"state": "off", "text": ""}           # a person can do something about these three only
    items[Id.SIDE_MENU] = Item(_short(f"Side menu: {side['text']}", 110), False, side["state"] in ("restart", "unsupported", "blocked"))

    items[Id.DASHBOARD] = Item("Open dashboard") if s["dashboard"] else Item(
        "Open dashboard (no address configured)" if known and "dashboard" not in s["checking"] else "Open dashboard", False)
    items[Id.CASE_DISPLAY] = Item("Open case display", visible=s["case_display"])

    going = "Pausing..." if "pause" in actions else "Resuming..." if "resume" in actions else ""
    # None without an error: right after an action, for a moment. Which of the two it is to be is not known yet.
    items[Id.PAUSE] = Item(going or ("Resume collection" if paused else "Pause collection"), usable and not going and (paused is not None or bool(error)))
    _benchmark_items(items, s, paused, usable, now)
    exporting = "export" in actions
    items[Id.EXPORT] = Item("Exporting diagnostics..." if exporting else "Export diagnostics", visible=s["exports"])
    for id_, text in ((Id.LAST_30, "Last 30 minutes..."), (Id.CUSTOM, "Custom range...")):
        items[id_] = Item(text, usable and not exporting, s["exports"])
    items[Id.EXPORTS_FOLDER] = Item("Open exports folder", visible=s["exports"])

    items[Id.UPDATE] = Item("Checking for updates...", False) if asking else \
        Item(f"Update available: {s['update']}..." if s["update"] else "Check for updates", bool(status))
    items[Id.SETTINGS] = Item("Settings...", visible=s["settings"])
    doing = actions.get("rescan")
    items[Id.RESCAN] = Item("Rescan hardware...", usable) if doing is None else Item(f"Rescanning hardware{f': {doing}' if doing else ''}...", False)
    items[Id.EXIT] = Item("Exit")
    return items


def _benchmark_items(items: dict[int, Item], s: dict, paused: bool | None, usable: bool, now: float) -> None:
    b, doing = s["benchmarks"] or {"running": None, "last": None}, s["actions"].get("benchmark")
    there, runs = s["benchmarks"] is not None, b["running"]
    name = _short(runs["name"], 40) if runs else ""
    # By what it does where that is known: after the clock was set back its start can be later than now although it runs.
    ending = bool(runs) and bool(runs.get("ending"))
    waits = bool(runs) and not runs["interrupted"] and not ending and runs["started"] > now and not (doing or "").startswith("measuring")
    empty = bool(runs) and runs["interrupted"] and runs.get("open_because") == "not begun"
    if empty:                                   # there is nothing to finish: it can only be removed, which is what Cancel does
        item = Item(f"Benchmark cut short before its start: {name}", False)
    elif runs and runs["interrupted"]:
        item = Item({"restart": f"Finish benchmark that was cut short: {name}...", "influxdb": f"Finish benchmark (its result needs InfluxDB): {name}..."}.get(
            runs.get("open_because", ""), f"Finish benchmark: {name}..."), usable)
    elif doing == "stopping" and not ending:
        item = Item("Stopping the benchmark...", False)
    elif ending or doing and doing.startswith("working out"):
        item = Item("Working out the benchmark...", False)
    elif waits:
        item = Item(f"Benchmark starts in {math.ceil(runs['started'] - now)} s: switch to the game", False)
    elif runs:
        gone = max(0, int(now - runs["started"]))
        item = Item(f"Stop benchmark: {name} ({gone // 60}:{gone % 60:02})", usable)
    elif doing is not None:
        item = Item("Starting the benchmark...", False)
    elif paused:
        item = Item("Start benchmark... (resume collection first)", False)
    else:
        item = Item("Start benchmark...", usable)
    items[Id.BENCHMARK] = Item(item.label, item.enabled, there)
    items[Id.CANCEL] = Item(f"Cancel benchmark ({'nothing is recorded yet' if waits else 'nothing was recorded' if empty else 'kept, marked aborted'})",
                            usable, bool(runs) and (item.enabled or empty or waits and doing != "stopping"))
    last = b["last"]
    items[Id.CHANGE_GAME] = Item("Change the game of the last benchmark...", usable, not runs and doing is None and bool(last) and len(last["programs"]) > 1)


def overall(status: dict | None, error: str = "") -> str:
    """The state that the icon shows."""
    return "unknown" if error or not status or status["error"] and status["installed"] else status["overall"]


def tooltip(status: dict | None, error: str = "") -> tuple[str, str]:
    """Title and text."""
    error = error or (status["error"] if status else "")
    if error:
        return "LTFA", _short(error, 110)
    if not status:
        return "LTFA", "checking"
    if status["overall"] == "paused":
        return "LTFA", f"Collection is paused {status['lines']['collector']['detail']}"
    benchmark = status["benchmarks"] and status["benchmarks"]["running"]
    names = (("collector", "Collector"), ("sensors", "Sensors"), ("influxdb", "InfluxDB"))
    lines = [(name, status["lines"][key]) for key, name in names]
    return "LTFA: benchmark running" if benchmark and not benchmark["interrupted"] and not benchmark.get("ending") else "LTFA", "\n".join(
        _short(f"{name}: {line['state']}{'' if line['state'] == 'healthy' else ' - ' + line['detail']}", 80) for name, line in lines)


# ---------------------------------------------------------------------- what the windows show

def _message(heading: str, text: str, ok: str = "", cancel: str = "Close", problem: str = "", rows: Sequence[dict] = ()) -> dict:
    return {"heading": heading, "text": text, "ok": ok, "cancel": cancel, "problem": problem, "rows": list(rows)}


def gap_window(missing: Sequence[dict]) -> dict:
    return _message("Not measured", "\n".join(f"- {m['what']}: {m['why']}" for m in missing)
                    + "\n\nIf that changed since, choose 'Rescan hardware...' in this menu.")


def rescan_window() -> dict:
    return _message("Rescan hardware", "Scans this PC's hardware again (after adding or changing a graphics card, a fan controller, a drive...) and rebuilds "
                    "its dashboards with the panels for every device found. Collection is not interrupted.", "Rescan", "Cancel")


def update_window(answer: dict) -> dict:
    """For an updates.Answer."""
    installed, latest = answer["installed"], answer["latest"]
    if answer["state"] == "available":
        return _message(f"Version {latest} is available", f"Installed version: {installed}\nNew version: {latest}\n\nTo install it, download the package for Linux "
                        "from the release page, extract it, and open its LTFA Setup. Your settings and your history stay.", "Open the release page", "Cancel")
    if answer["state"] == "current":
        more = "and there is no newer one." if installed == latest else f"and the newest release is {latest}." if answer["for_linux"] else \
            f"and the newest release, {latest}, has no package for Linux."
        return _message("You have the latest release", f"Version {installed} is installed, {more}")
    if answer["state"] == "unknown":
        return _message("The versions could not be compared", f"Installed version: {installed}. Newest release: {latest}.", "Try again")
    return _message("Could not check for updates", f"Installed version: {installed}.", "Try again", problem=answer["problem"])


DETECT = "Detect automatically"


def benchmark_window(values: dict, games: Sequence[str], problem: str = "") -> dict:
    def row(name: str, label: str, kind: str, hint: str, **more: object) -> dict:
        return {"name": name, "label": label, "kind": kind, "hint": hint, "value": values[name], **more}
    return _message("Start a benchmark", "", "Start", "Cancel", problem, [
        row("name", "Name", "text", "same name before and after a change, to compare", most=100),
        row("game", "Game", "pick", "also finds games and tests that open later; or pick yours, or type its name", options=[DETECT, *games], most=128),
        row("seconds", "Length (s)", "number", "0 = until you stop it from this menu", most=7200),
        row("delay", "Delay (s)", "number", "time to switch to the game first", most=600),
        row("notes", "Notes", "text", "optional, e.g. driver version or setting changed", most=500)])


def game_window(last: dict) -> dict:
    def about(p: dict) -> str:
        drew = f"{p['seconds'] / 60:.1f} min" if p["seconds"] >= 90 else f"{p['seconds']:.0f} s"
        return f"{p['name']}: {p['frames']} frames, drew for {drew}, {p['fps']:.0f} FPS on average"
    used = next((p["name"] for p in last["programs"] if p["used"]), "")
    return _message("Which one was the game?", f"More than one program drew frames during '{last['name']}'. Pick the one the result should be about: its FPS, "
                    "and the temperatures, power and load while it was drawing.", "Use this one", "Keep this result",
                    rows=[{"name": "program", "label": "", "kind": "choice", "hint": "", "value": used, "options": [[p["name"], about(p)] for p in last["programs"]]}])


def export_window(custom: bool, problem: str = "", start: str = "30 minutes ago", end: str = "now") -> dict:
    times = [{"name": "start", "label": "From", "kind": "time", "hint": "", "value": start},
             {"name": "end", "label": "To", "kind": "time", "hint": "", "value": end}] if custom else []
    text = "For example: 30 minutes ago, now, yesterday at 10pm, last monday 22:30, 2026-12-08 21:14\n\n" if custom else "The last 30 minutes.\n\n"
    return _message("Export diagnostics", text + "Saves this PC's measurements of that time as one ZIP in your exports folder. Nothing is uploaded.",
                    "Export", "Cancel", problem, [*times, {"name": "privacy", "label": "", "kind": "choice", "hint": "", "value": "shareable", "options": [
                        ["shareable", "Shareable (for a vendor or a forum): hardware readings and the names of games, without notes. This PC's names, addresses and "
                         "serial numbers are replaced where the check finds them; its README says what it cannot find. Look through it before you publish it."],
                        ["full", "Full (for your own analysis): everything recorded, with this PC's name. Do not post it."]]}])


# ---------------------------------------------------------------------- the icon, drawn as TrayIcons.cs does

GREEN, AMBER, RED, GREY, BLUE = (46, 160, 67), (240, 160, 32), (229, 72, 77), (138, 143, 152), (59, 160, 255)
TILE, EDGE, WHITE, QUIET = (24, 36, 52), (70, 92, 120), (255, 255, 255), (140, 140, 140)
COLOURS = {"healthy": GREEN, "degraded": AMBER, "stale": RED, "unavailable": RED, "paused": GREY}
Shape = Callable[[float, float], float]         # how far a point is outside of it, in units of a 16th of the icon


def _box(x: float, y: float, width: float, height: float, round_: float = 0) -> Shape:
    half_w, half_h = width / 2 - round_, height / 2 - round_
    cx, cy = x + width / 2, y + height / 2

    def outside(px: float, py: float) -> float:
        dx, dy = abs(px - cx) - half_w, abs(py - cy) - half_h
        return math.hypot(max(dx, 0), max(dy, 0)) + min(max(dx, dy), 0) - round_
    return outside


def _disc(x: float, y: float, radius: float) -> Shape:
    return lambda px, py: math.hypot(px - x, py - y) - radius


def _arrow(x: float, y: float) -> tuple[Shape, Shape]:
    """Three quarters of a ring around this point, and the arrow head at its end: starting."""
    def ring(px: float, py: float) -> float:
        open_ = 210 < math.degrees(math.atan2(py - y, px - x)) % 360 < 300
        return 9 if open_ else abs(math.hypot(px - x, py - y) - 2.2) - 0.8
    tip = [(x - 0.1, y - 1.9), (x + 3.0, y - 3.3), (x + 3.0, y + 0.1)]

    def head(px: float, py: float) -> float:
        return max(((ay - by) * (px - ax) + (bx - ax) * (py - ay)) / -math.hypot(bx - ax, by - ay) for (ax, ay), (bx, by) in zip(tip, tip[1:] + tip[:1]))
    return ring, head


def _shapes(state: str) -> list[tuple[tuple[int, int, int], Shape]]:
    tile = _box(0.5, 0.5, 15, 15, 3.5)
    bars = [(colour, _box(x, y, 2.3, 12.8 - y)) for x, y, colour in ((2.6, 8.6, (47, 128, 237)), (5.6, 5.8, BLUE), (8.6, 2.8, (120, 200, 255)))]
    at, middle = 9.4, 12.7
    shapes = [(TILE, tile), (EDGE, lambda x, y: abs(tile(x, y)) - 0.5), *bars, (TILE, _disc(middle, middle, 4.3))]
    if state == "unknown":
        return shapes + [(BLUE, shape) for shape in _arrow(middle, middle)]
    shapes.append((COLOURS[state], _disc(middle, middle, 3.3)))
    return shapes + ([(WHITE, _box(at + x, at + 1.6, 1.1, 3.4)) for x in (1.8, 3.7)] if state == "paused" else [])


def _draw(shapes: Sequence[tuple[tuple[int, int, int], Shape]], size: int) -> bytes:
    """Red, green, blue and alpha of every pixel, row by row."""
    unit_, out = size / 16, bytearray()
    for row in range(size):
        for column in range(size):
            red = green = blue = alpha = 0.0
            for (r, g, b), outside in shapes:
                cover = min(1.0, max(0.0, 0.5 - outside((column + 0.5) / unit_, (row + 0.5) / unit_) * unit_))
                red, green, blue = red + (r - red) * cover, green + (g - green) * cover, blue + (b - blue) * cover
                alpha += (1 - alpha) * cover
            # The colours have the alpha in them while they are mixed, and a picture has them without it.
            out += bytes(min(255, round(v / alpha)) if alpha else 0 for v in (red, green, blue)) + bytes([round(alpha * 255)])
    return bytes(out)


@cache
def paint(state: str, size: int) -> bytes:
    """The icon of a state, in the order that the tray protocol wants: alpha, red, green, blue."""
    rgba = _draw(_shapes(state), size)
    return b"".join(rgba[i + 3:i + 4] + rgba[i:i + 3] for i in range(0, len(rgba), 4))


@cache
def dot(state: str) -> bytes:
    """A dot in the colour of a state, as a PNG."""
    rgba = _draw([(COLOURS.get(state, QUIET), _disc(8, 8, 5))], 16)

    def chunk(kind: bytes, data: bytes) -> bytes:
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    rows = b"".join(b"\0" + rgba[i:i + 64] for i in range(0, len(rgba), 64))
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 16, 16, 8, 6, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b"")


# ---------------------------------------------------------------------- the tray

ITEM_XML = """<node><interface name="org.kde.StatusNotifierItem">
<property name="Category" type="s" access="read"/><property name="Id" type="s" access="read"/><property name="Title" type="s" access="read"/>
<property name="Status" type="s" access="read"/><property name="WindowId" type="i" access="read"/><property name="IconName" type="s" access="read"/>
<property name="IconPixmap" type="a(iiay)" access="read"/><property name="OverlayIconName" type="s" access="read"/>
<property name="OverlayIconPixmap" type="a(iiay)" access="read"/><property name="AttentionIconName" type="s" access="read"/>
<property name="AttentionIconPixmap" type="a(iiay)" access="read"/><property name="AttentionMovieName" type="s" access="read"/>
<property name="ToolTip" type="(sa(iiay)ss)" access="read"/><property name="ItemIsMenu" type="b" access="read"/><property name="Menu" type="o" access="read"/>
<method name="ProvideXdgActivationToken"><arg name="token" type="s" direction="in"/></method>
<method name="ContextMenu"><arg name="x" type="i" direction="in"/><arg name="y" type="i" direction="in"/></method>
<method name="Activate"><arg name="x" type="i" direction="in"/><arg name="y" type="i" direction="in"/></method>
<method name="SecondaryActivate"><arg name="x" type="i" direction="in"/><arg name="y" type="i" direction="in"/></method>
<method name="Scroll"><arg name="delta" type="i" direction="in"/><arg name="orientation" type="s" direction="in"/></method>
<signal name="NewTitle"/><signal name="NewIcon"/><signal name="NewToolTip"/><signal name="NewStatus"><arg name="status" type="s"/></signal>
</interface></node>"""
MENU_XML = """<node><interface name="com.canonical.dbusmenu">
<property name="Version" type="u" access="read"/><property name="TextDirection" type="s" access="read"/><property name="Status" type="s" access="read"/>
<property name="IconThemePath" type="as" access="read"/>
<method name="GetLayout"><arg name="parentId" type="i" direction="in"/><arg name="recursionDepth" type="i" direction="in"/>
<arg name="propertyNames" type="as" direction="in"/><arg name="revision" type="u" direction="out"/><arg name="layout" type="(ia{sv}av)" direction="out"/></method>
<method name="GetGroupProperties"><arg name="ids" type="ai" direction="in"/><arg name="propertyNames" type="as" direction="in"/>
<arg name="properties" type="a(ia{sv})" direction="out"/></method>
<method name="GetProperty"><arg name="id" type="i" direction="in"/><arg name="name" type="s" direction="in"/><arg name="value" type="v" direction="out"/></method>
<method name="Event"><arg name="id" type="i" direction="in"/><arg name="eventId" type="s" direction="in"/><arg name="data" type="v" direction="in"/>
<arg name="timestamp" type="u" direction="in"/></method>
<method name="EventGroup"><arg name="events" type="a(isvu)" direction="in"/><arg name="idErrors" type="ai" direction="out"/></method>
<method name="AboutToShow"><arg name="id" type="i" direction="in"/><arg name="needUpdate" type="b" direction="out"/></method>
<method name="AboutToShowGroup"><arg name="ids" type="ai" direction="in"/><arg name="updatesNeeded" type="ai" direction="out"/>
<arg name="idErrors" type="ai" direction="out"/></method>
<signal name="ItemsPropertiesUpdated"><arg type="a(ia{sv})"/><arg type="a(ias)"/></signal>
<signal name="LayoutUpdated"><arg name="revision" type="u"/><arg name="parent" type="i"/></signal>
</interface></node>"""


class Tray:
    def __init__(self, Gio: Any, GLib: Any):
        self.Gio, self.GLib = Gio, GLib
        self.loop = GLib.MainLoop()
        self.bus = Gio.bus_get_sync(Gio.BusType.SESSION, None)
        self.code = 0
        self.status: dict | None = None
        self.error = ""
        self.items = view(None)
        self.shown = ("unknown", tooltip(None))
        self.looked, self.looking, self.again, self.timer = 0.0, False, False, 0
        self.began, self.asking, self.asked, self.told = time.monotonic(), False, False, ""
        self.was_healthy, self.doubted = False, None      # when a problem was seen first
        self.sent: set[str] = set()             # calls of the service and windows that are not over: a second click does nothing
        self.update_notice, self.token = 0, ""

    def run(self) -> int:
        Gio, GLib, bus, none = self.Gio, self.GLib, self.bus, self.Gio.DBusSignalFlags.NONE
        bus.register_object(ITEM, Gio.DBusNodeInfo.new_for_xml(ITEM_XML).interfaces[0], self._item_called, self._item_property, None)
        bus.register_object(MENU, Gio.DBusNodeInfo.new_for_xml(MENU_XML).interfaces[0], self._menu_called, self._menu_property, None)
        bus.signal_subscribe(CONTROL, CONTROL, None, CONTROL_OBJECT, None, none, self._control_says)
        bus.signal_subscribe(NOTIFICATIONS, NOTIFICATIONS, "ActionInvoked", None, None, none, self._notice_clicked)
        Gio.bus_own_name_on_connection(bus, OWN_NAME, Gio.BusNameOwnerFlags.DO_NOT_QUEUE, lambda *_: self._find_panel(), self._second)
        for number in (2, 15):                  # SIGINT, SIGTERM
            GLib.unix_signal_add(GLib.PRIORITY_DEFAULT, number, self.loop.quit)
        self.loop.run()
        bus.flush_sync(None)
        return self.code

    def _second(self, bus: Any, name: str) -> None:
        print("The tray icon runs already.", file=sys.stderr, flush=True)
        self.loop.quit()

    def _find_panel(self) -> None:
        self.Gio.bus_watch_name_on_connection(self.bus, WATCHER, self.Gio.BusNameWatcherFlags.NONE, self._panel_came, self._panel_left)

    def _panel_came(self, bus: Any, name: str, owner: str) -> None:
        """At the start, and when the panel was started again."""
        self._call(WATCHER, "/StatusNotifierWatcher", WATCHER, "RegisterStatusNotifierItem", self.GLib.Variant("(s)", (bus.get_unique_name(),)),
                   lambda answer, error: error and print(f"The panel did not take the icon: {error[1]}", file=sys.stderr, flush=True))
        self.look()
        if not self.timer:
            self.timer = self.GLib.timeout_add_seconds(EVERY, self._tick)

    def _panel_left(self, bus: Any, name: str) -> None:
        if self.timer:                          # nobody sees it: nothing is asked
            self.GLib.source_remove(self.timer)
            self.timer = 0

    def _tick(self) -> bool:
        self.look()
        return True

    # ------------------------------------------------------------------ calls

    def _call(self, name: str, path: str, interface: str, method: str, values: Any, then: Callable[[Any, tuple[str, str] | None], object],
              seconds: int = 30) -> None:
        """then(answer, None) or then(None, (the error's name, its text)), later."""
        def done(bus: Any, result: Any) -> None:
            try:
                answer, error = bus.call_finish(result), None
            except self.GLib.Error as problem:
                kind = self.Gio.DBusError.get_remote_error(problem) or ""
                answer, error = None, (kind, problem.message.split(f"{kind}: ", 1)[-1] if kind else problem.message)
            then(answer, error)
        self.bus.call(name, path, interface, method, values, None, self.Gio.DBusCallFlags.NONE, seconds * 1000, None, done)

    def control(self, method: str, values: Any = None, then: Callable[[Any], object] = lambda answer: None,
                failed: Callable[[str], object] | None = None, seconds: int = 30) -> None:
        """Ask the service. What it refuses is shown, unless failed takes it. One call of a method at a time."""
        if method in self.sent:
            return
        self.sent.add(method)

        def done(answer: Any, error: tuple[str, str] | None) -> None:
            self.sent.discard(method)
            if not error:
                got = answer.unpack()
                then(json.loads(got[0]) if got else None)
                return
            said = error[1] if error[0].startswith(CONTROL) else "LTFA's control service does not answer. Recording goes on without it."
            (failed or (lambda text: self.tell("message", _message("That was not done", "", problem=text))))(said)
        self._call(CONTROL, CONTROL_OBJECT, CONTROL, method, values, done, seconds)

    # ------------------------------------------------------------------ the state

    def look(self) -> None:
        if self.looking:
            self.again = True
            return
        self.looking = True

        def done(status: dict | None, error: str) -> None:
            self.looking, self.looked = False, time.monotonic()
            # Never the last known state with an error.
            self.status, self.error = status, f"Status could not be read: {error}" if error else ""
            self.show()
            self._announce()
            if self.again:
                self.again = False
                self.look()
        self.control("Status", None, lambda status: done(status, ""), lambda text: done(None, text), 120)

    def show(self) -> bool:
        """Tell the panel what is another now. Whether anything in the menu is."""
        GLib, items = self.GLib, view(self.status, self.error, time.time(), self.asking)
        changed = [id_ for id_, item in items.items() if item != self.items[id_]]
        self.items = items
        if changed:
            self._emit(MENU, "com.canonical.dbusmenu", "ItemsPropertiesUpdated",
                       GLib.Variant("(a(ia{sv})a(ias))", ([(id_, self._properties(id_)) for id_ in changed], [])))
        shown = (overall(self.status, self.error), tooltip(self.status, self.error))
        if shown != self.shown:
            new_icon, self.shown = shown[0] != self.shown[0], shown
            for signal in (["NewIcon"] if new_icon else []) + ["NewToolTip"]:
                self._emit(ITEM, "org.kde.StatusNotifierItem", signal, None)
        return bool(changed)

    def _emit(self, path: str, interface: str, name: str, values: Any) -> None:
        with contextlib.suppress(self.GLib.Error):
            self.bus.emit_signal(None, path, interface, name, values)

    def _announce(self) -> None:
        """Say that a healthy state has gone bad when a second look finds it too: after a sleep of the PC the last value is old for a moment."""
        state = overall(self.status, self.error)
        if self.status and set(self.status["checking"]) & set(self.status["lines"]):
            pass                                # the service says when it knows
        elif state in ("healthy", "paused"):
            self.was_healthy, self.doubted = state == "healthy", None
        elif state in ("degraded", "stale", "unavailable") and self.was_healthy:
            if self.doubted is None:
                self.doubted = time.monotonic()
                self.GLib.timeout_add_seconds(SECOND_LOOK, lambda: bool(self.look()))
            elif time.monotonic() - self.doubted >= SECOND_LOOK - 1:
                self.was_healthy = False
                worst = [line["detail"] for line in self.status["lines"].values() if line["state"] == state]
                self.notify("LTFA", f"Collection needs attention: {(worst or [self.status['error']])[0]}")
        s = self.status
        if s and not self.asking and time.monotonic() - self.began > SETTLED and (s["update_due"] or s["update"] and not self.asked):
            # Also for an update that is only remembered: a newer one may be out by now.
            self._ask_github(self._say_update)

    # ------------------------------------------------------------------ what is chosen in the menu

    def choose(self, id_: int) -> None:
        item = self.items.get(id_)
        if not item or not item.enabled or not item.visible:
            return                              # the menu was open while that changed
        s = self.status or {}
        if id_ == Id.GAP:
            self.window("gap", gap_window(s["missing"]))
        elif id_ == Id.PROBLEM:
            self.window("problem", _message("Needs attention", "\n\n".join(s["problems"])))
        elif id_ in (Id.DASHBOARD, Id.CASE_DISPLAY, Id.EXPORTS_FOLDER):
            self._open_link({Id.DASHBOARD: "dashboard", Id.CASE_DISPLAY: "case_display", Id.EXPORTS_FOLDER: "exports"}[Id(id_)])
        elif id_ == Id.PAUSE:
            self.control("Resume" if s["paused"] else "Pause")
        elif id_ == Id.BENCHMARK:
            if s["benchmarks"]["running"]:
                self.control("StopBenchmark", self.GLib.Variant("(b)", (False,)))
            else:
                self._ask_benchmark({"game": DETECT, "name": "Benchmark", "seconds": 0, "delay": 10, "notes": ""} | _remembered())
        elif id_ == Id.CANCEL:
            self.control("StopBenchmark", self.GLib.Variant("(b)", (True,)))
        elif id_ == Id.CHANGE_GAME:
            self._ask_game(s["benchmarks"]["last"])
        elif id_ in (Id.LAST_30, Id.CUSTOM):
            self._ask_export(id_ == Id.CUSTOM)
        elif id_ == Id.UPDATE:
            self._ask_github(self._show_update)
        elif id_ == Id.SETTINGS:
            self._start([sys.executable, "-IB", str(Path(__file__).with_name("__main__.py")), "settings"])
        elif id_ == Id.RESCAN:
            self.window("rescan", rescan_window(), lambda _: self.control("Rescan"))
        elif id_ == Id.EXIT:
            self.loop.quit()

    def _open_link(self, name: str) -> None:
        def done(links: dict) -> None:
            if links[name]:
                self._start(["xdg-open", links[name]])
        self.control("Links", None, done)

    def _start(self, command: Sequence[str]) -> None:
        """A program that is not the tray's, started by the service manager: it goes on without the tray, and has none of its limits."""
        # What the panel gave for this click. With it the desktop lets a new window come to the front.
        token = [f"--setenv={name}={self.token}" for name in TOKENS] if self.token else []
        self.token = ""
        try:
            self.Gio.Subprocess.new(["systemd-run", "--user", "--quiet", "--collect", "--property=ExitType=cgroup", *token, "--", *command],
                                    self.Gio.SubprocessFlags.NONE)
        except self.GLib.Error as error:
            self.tell("message", _message("That could not be opened", "", problem=error.message))

    def tell(self, key: str, shown: dict, then: Callable[[dict], object] = lambda values: None) -> None:
        """A window for what has come just now. While the last one of its key is still open, the text comes as a notification."""
        if f"window {key}" in self.sent:
            self._say(shown)
        else:
            self.window(key, shown, then)

    def _say(self, shown: dict) -> None:
        self.notify("LTFA", " ".join(t for t in (shown["heading"], shown["problem"] or shown["text"]) if t))

    def window(self, key: str, shown: dict, then: Callable[[dict], object] = lambda values: None) -> None:
        """Show it in a process of its own. then(values) when its first button was chosen. One of each key at a time: a second click does
        nothing."""
        if f"window {key}" in self.sent:
            return
        self.sent.add(f"window {key}")
        flags = self.Gio.SubprocessFlags
        launcher = self.Gio.SubprocessLauncher.new(flags.STDIN_PIPE | flags.STDOUT_PIPE)
        if self.token:
            for name in TOKENS:
                launcher.setenv(name, self.token, True)
            self.token = ""

        def done(process: Any, result: Any) -> None:
            self.sent.discard(f"window {key}")
            try:
                _, out, _ = process.communicate_utf8_finish(result)
                values = json.loads(out)
            except (self.GLib.Error, ValueError):       # no GTK, or no screen: then at least the text
                self._say(shown)
                return
            if values is not None:
                then(values)
        try:
            process = launcher.spawnv([sys.executable, "-IB", __file__, "--window"])
        except self.GLib.Error as error:
            self.sent.discard(f"window {key}")
            print(f"No window could be opened: {error.message}", file=sys.stderr, flush=True)
            return
        process.communicate_utf8_async(json.dumps(shown), None, done)

    # ------------------------------------------------------------------ benchmarks and exports

    def _ask_benchmark(self, values: dict, problem: str = "") -> None:
        def start(chosen: dict) -> None:
            game = "" if chosen["game"].strip().lower() == DETECT.lower() else chosen["game"]
            request = self.GLib.Variant("(ssuus)", (chosen["name"], game, chosen["seconds"], chosen["delay"], chosen["notes"]))
            self.control("StartBenchmark", request, lambda _: _remember(chosen), lambda text: self._ask_benchmark(chosen, text))
        games = self.status["benchmarks"]["games"] if self.status else []
        self.window("benchmark", benchmark_window(values, games, problem), start)

    def _ask_game(self, last: dict) -> None:
        used = next((p["name"] for p in last["programs"] if p["used"]), "")

        def use(chosen: dict) -> None:
            if chosen["program"] != used:
                self.control("ChooseGame", self.GLib.Variant("(ss)", (last["id"], chosen["program"])))
        self.window("game", game_window(last), use)

    def _ask_export(self, custom: bool, problem: str = "") -> None:
        def export(chosen: dict) -> None:
            now = int(time.time())
            values = (int(chosen.get("start", now - 1800)), int(chosen.get("end", now)), chosen["privacy"] == "full")
            self.control("Export", self.GLib.Variant("(xxb)", values), failed=lambda text: self._ask_export(custom, text))
        self.window("export", export_window(custom, problem), export)

    # ------------------------------------------------------------------ updates

    def _ask_github(self, then: Callable[[dict], object]) -> None:
        if self.asking:
            return
        self.asking = self.asked = True
        self.show()

        def done(answer: dict) -> None:
            self.asking = False
            self.show()
            then(answer)
        self.control("CheckForUpdates", None, done, lambda text: done({"state": "failed", "installed": self.status["version"] if self.status else "",
                                                                      "latest": "", "problem": text, "for_linux": True}))

    def _show_update(self, answer: dict) -> None:
        def go_on(_: dict) -> None:
            if answer["state"] == "available":
                from . import updates           # only now: it brings the whole of Python's HTTP with it
                self._start(["xdg-open", updates.release_page(answer["latest"])])
            else:
                self._ask_github(self._show_update)
        self.tell("update", update_window(answer), go_on)

    def _say_update(self, answer: dict) -> None:
        """After a check of the tray's own, which says nothing when there is no update. Once for each version."""
        if answer["state"] == "available" and answer["latest"] != self.told:
            self.told = answer["latest"]
            self.notify("LTFA", f"Version {answer['latest']} is available. To install it, click here or choose 'Update available: {answer['latest']}...' in this menu.",
                        True)

    # ------------------------------------------------------------------ what the service and the desktop say

    def _control_says(self, bus: Any, sender: str, path: str, interface: str, signal: str, values: Any) -> None:
        if signal == "Changed":
            self.look()
        elif signal == "Finished":
            self._finished(*values.unpack())

    def _finished(self, action: str, good: bool, text: str) -> None:
        if not good:
            failed = {"pause": "Pause did not complete", "resume": "Resume did not complete", "rescan": "The hardware was not read again",
                      "benchmark": "The benchmark did not complete", "export": "Nothing was exported"}
            self.tell("message", _message(failed.get(action, "That did not complete"), "", problem=text))
        elif action == "benchmark":
            self.notify("LTFA benchmark", text)
        elif action == "rescan":
            self.notify("LTFA", text)
        elif action == "export":
            self.tell("exported", _message("Export diagnostics", text, "Open exports folder"), lambda _: self._open_link("exports"))

    def notify(self, title: str, text: str, is_update: bool = False) -> None:
        """A notification. The desktop keeps it back while 'do not disturb' is on, which KDE can do by itself for full-screen programs."""
        Variant = self.GLib.Variant
        hints = {"urgency": Variant("y", 1), "desktop-entry": Variant("s", "ltfa")}
        values = Variant("(susssasa{sv}i)", ("LTFA", 0, ICON, title, html.escape(text, quote=False), ["default", "Open"] if is_update else [], hints, -1))

        def sent(answer: Any, error: tuple[str, str] | None) -> None:
            if is_update and not error:
                self.update_notice = answer.unpack()[0]
        self._call(NOTIFICATIONS, "/org/freedesktop/Notifications", NOTIFICATIONS, "Notify", values, sent)

    def _notice_clicked(self, bus: Any, sender: str, path: str, interface: str, signal: str, values: Any) -> None:
        number, _ = values.unpack()
        if number == self.update_notice:
            self._ask_github(self._show_update)

    # ------------------------------------------------------------------ the icon, as the panel sees it

    def _item_property(self, bus: Any, sender: str, path: str, interface: str, name: str) -> Any:
        Variant = self.GLib.Variant
        state, (title, text) = self.shown
        if name == "IconPixmap":
            return Variant("a(iiay)", [(size, size, paint(state, size)) for size in (22, 32, 48)])
        if name == "ToolTip":                   # markup, unlike all other texts
            return Variant("(sa(iiay)ss)", ("", [], title, html.escape(text, quote=False).replace("\n", "<br>")))
        if name.endswith("Pixmap"):
            return Variant("a(iiay)", [])
        return {"Category": Variant("s", "Hardware"), "Id": Variant("s", "ltfa"), "Title": Variant("s", "LTFA"), "Status": Variant("s", "Active"),
                "WindowId": Variant("i", 0), "ItemIsMenu": Variant("b", True), "Menu": Variant("o", MENU)}.get(name) or Variant("s", "")

    def _item_called(self, bus: Any, sender: str, path: str, interface: str, method: str, values: Any, invocation: Any) -> None:
        invocation.return_value(None)
        if method == "ProvideXdgActivationToken":
            self.token = values.unpack()[0]
        elif method == "Activate":              # from panels that do not open the menu for it
            self.choose(Id.DASHBOARD)

    # ------------------------------------------------------------------ the menu, as the panel sees it

    def _properties(self, id_: int, wanted: Sequence[str] = ()) -> dict[str, Any]:
        Variant = self.GLib.Variant
        if id_ == Id.ROOT:
            found = {"children-display": Variant("s", "submenu")}
        elif id_ in SEPARATORS:
            found = {"type": Variant("s", "separator"), "visible": Variant("b", id_ != 94 or self.items[Id.EXPORT].visible)}
        else:
            item = self.items[id_]
            # All of them each time, also those that are like the protocol's defaults: nothing has to be taken back then.
            found = {"label": Variant("s", item.label.replace("_", "__")), "enabled": Variant("b", item.enabled), "visible": Variant("b", item.visible),
                     "icon-data": Variant("ay", dot(item.dot) if item.dot else b"")}
            if id_ in TREE:
                found["children-display"] = Variant("s", "submenu")
        return {name: value for name, value in found.items() if not wanted or name in wanted}

    def _layout(self, id_: int, depth: int, wanted: Sequence[str]) -> tuple:
        children = [self.GLib.Variant("(ia{sv}av)", self._layout(c, depth - 1, wanted)) for c in TREE.get(id_, ())] if depth else []
        return int(id_), self._properties(id_, wanted), children

    def _menu_property(self, bus: Any, sender: str, path: str, interface: str, name: str) -> Any:
        Variant = self.GLib.Variant
        return {"Version": Variant("u", 3), "TextDirection": Variant("s", "ltr"), "Status": Variant("s", "normal"), "IconThemePath": Variant("as", [])}[name]

    def _menu_called(self, bus: Any, sender: str, path: str, interface: str, method: str, values: Any, invocation: Any) -> None:
        Variant, v = self.GLib.Variant, values.unpack()
        ids = [Id.ROOT, *self.items, *SEPARATORS]
        answer, clicked = None, []
        if method == "GetLayout":
            if v[0] not in ids:
                invocation.return_dbus_error("com.canonical.dbusmenu.Error", "There is no such entry.")
                return
            answer = Variant("(u(ia{sv}av))", (1, self._layout(v[0], v[1], v[2])))
        elif method == "GetGroupProperties":
            answer = Variant("(a(ia{sv}))", ([(int(i), self._properties(i, v[1])) for i in v[0] or ids if i in ids],))
        elif method == "GetProperty":
            found = self._properties(v[0]).get(v[1]) if v[0] in ids else None
            if found is None:
                invocation.return_dbus_error("com.canonical.dbusmenu.Error", "There is no such property.")
                return
            answer = Variant("(v)", (found,))
        elif method == "Event":
            clicked = [v[0]] if v[1] == "clicked" else []
        elif method == "EventGroup":
            clicked = [event[0] for event in v[0] if event[1] == "clicked" and event[0] in ids]
            answer = Variant("(ai)", ([event[0] for event in v[0] if event[0] not in ids],))
        elif method == "AboutToShow":
            answer = Variant("(b)", (v[0] == Id.ROOT and self._opens(),))
        elif method == "AboutToShowGroup":
            answer = Variant("(aiai)", ([int(Id.ROOT)] if Id.ROOT in v[0] and self._opens() else [], [i for i in v[0] if i not in ids]))
        invocation.return_value(answer)
        for id_ in clicked:
            self.choose(id_)

    def _opens(self) -> bool:
        """The menu is about to be shown: how long a benchmark runs is another by now, and the rest may be."""
        if time.monotonic() - self.looked > OLD:
            self.look()
        return self.show()


# ---------------------------------------------------------------------- what the benchmark window begins with

def _memory_file() -> Path:
    return paths.state_dir() / "tray.json"


def _remembered() -> dict:
    """The name, game and times of the last one. Losing them loses nothing."""
    try:
        data = json.loads(_memory_file().read_text(encoding="utf-8"))
        return {name: data[name] for name, kind in (("name", str), ("game", str), ("seconds", int), ("delay", int)) if type(data.get(name)) is kind}
    except (OSError, ValueError, AttributeError):
        return {}


def _remember(values: dict) -> None:
    with contextlib.suppress(OSError):
        write_file(_memory_file(), json.dumps({name: values[name] for name in ("name", "game", "seconds", "delay")}) + "\n")


# ---------------------------------------------------------------------- a window, in a process of its own

def show_window(shown: dict, parse_time: Callable[[str], float] | None = None) -> dict | None:
    """
    One window: a heading, a text, rows to fill in and up to two buttons. Returns the values of the rows when the first button was
    chosen. Every text is set as text, never as markup. A time has to be one before the window takes it.
    """
    import gi
    gi.require_version("Gtk", "3.0")
    from gi.repository import Gtk
    if not Gtk.init_check()[0]:
        raise OSError("There is no screen.")
    window = Gtk.Dialog(title=f"{shown['heading']} - LTFA", icon_name=ICON, resizable=False, window_position=Gtk.WindowPosition.CENTER)
    window.add_button(shown["cancel"], Gtk.ResponseType.CANCEL)
    if shown["ok"]:
        window.add_button(shown["ok"], Gtk.ResponseType.OK).set_can_default(True)
        window.set_default_response(Gtk.ResponseType.OK)
    grid = Gtk.Grid(column_spacing=12, row_spacing=8, margin=16)
    window.get_content_area().add(grid)

    def label(text: str, row: int, column: int = 0, width: int = 1, *classes: str) -> Any:
        made = _label(Gtk, text)
        for name in classes:
            made.get_style_context().add_class(name)
        grid.attach(made, column, row, width, 1)
        return made

    label(shown["heading"], 0, 0, 2, "title-4", "heading")
    for row, text in ((1, shown["problem"]), (2, shown["text"])):
        if text:
            label(text, row, 0, 2, *(["error"] if row == 1 else []))
    values: dict[str, Callable[[], Any]] = {}
    times: list[Callable[[], bool]] = []
    for number, asked in enumerate(shown["rows"]):
        row = 3 + 2 * number
        if asked["label"]:
            label(asked["label"], row)
        values[asked["name"]], field = _field(Gtk, asked)
        grid.attach(field, 1 if asked["label"] else 0, row, 1 if asked["label"] else 2, 1)
        below = label(asked["hint"], row + 1, 1, 1, "dim-label") if asked["hint"] or asked["kind"] == "time" else None
        if asked["kind"] == "time":
            times.append(_time_field(field, below, values, asked["name"], parse_time))
    if times:
        def check(*_: object) -> None:
            window.set_response_sensitive(Gtk.ResponseType.OK, all([good() for good in times]))
        for child in grid.get_children():
            if isinstance(child, Gtk.Entry):
                child.connect("changed", check)
        check()
    window.show_all()
    window.present()
    chosen = window.run() == Gtk.ResponseType.OK
    return {name: value() for name, value in values.items()} if chosen else None


def _label(Gtk: Any, text: str) -> Any:
    """Long lines are wrapped at 60 characters. Without a width GTK makes the window as narrow as it can."""
    return Gtk.Label(label=text, xalign=0, wrap=True, width_chars=min(60, max(map(len, text.splitlines() or [""]))), max_width_chars=60)


def _field(Gtk: Any, asked: dict) -> tuple[Callable[[], Any], Any]:
    """What someone fills in, and how to read it."""
    kind, value = asked["kind"], asked["value"]
    if kind == "number":
        field = Gtk.SpinButton.new_with_range(0, asked["most"], 1)
        field.set_value(value)
        return field.get_value_as_int, field
    if kind == "pick":
        field = Gtk.ComboBoxText.new_with_entry()
        for option in asked["options"]:
            field.append_text(option)
        entry = field.get_child()
        entry.set_max_length(asked["most"])
        entry.set_text(value)
        return entry.get_text, field
    if kind == "choice":
        field, buttons = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6), {}
        for name, text in asked["options"]:
            button = Gtk.RadioButton(group=next(iter(buttons.values()), None), active=name == value)
            button.add(_label(Gtk, text))
            field.add(button)
            buttons[name] = button
        return lambda: next(name for name, button in buttons.items() if button.get_active()), field
    field = Gtk.Entry(text=value, max_length=asked.get("most", 60), width_chars=36, activates_default=True)
    return field.get_text, field


def _time_field(field: Any, below: Any, values: dict, name: str, parse_time: Callable[[str], float] | None) -> Callable[[], bool]:
    """Shows below the field which time is understood. The value is that time, in seconds since 1970."""
    found = [0.0]

    def good() -> bool:
        try:
            found[0] = parse_time(field.get_text())
            below.set_text(time.strftime("%A %Y-%m-%d %H:%M:%S", time.localtime(found[0])))
            return True
        except (ValueError, TypeError, OverflowError) as error:
            below.set_text(str(error))
            return False
    values[name] = lambda: found[0]
    return good


def _window_main() -> int:
    shown = json.load(sys.stdin)
    parse_time = None
    if any(row["kind"] == "time" for row in shown["rows"]):
        from . import export
        parse_time = export.parse_time
    print(json.dumps(show_window(shown, parse_time)), flush=True)
    return 0


def main(arguments: Sequence[str] = ()) -> int:
    if os.geteuid() == 0:
        print("Run this as yourself, without sudo.", file=sys.stderr)
        return 1
    if list(arguments) == ["--window"]:
        return _window_main()
    from gi.repository import Gio, GLib
    return Tray(Gio, GLib).run()


# ---------------------------------------------------------------------- its files

def _autostart() -> Path:
    return paths.autostart_dir() / "ltfa-tray.desktop"


def files() -> list[Path]:
    return [paths.user_units_dir() / UNIT, _autostart(), paths.applications_dir() / "ltfa.desktop"]


def unit() -> str:
    from . import control
    # Ends with the desktop. Its autostart entry starts it, which the desktop's own settings show and can turn off.
    return f'''[Unit]
Description=LTFA tray icon
PartOf=graphical-session.target

[Service]
ExecStart={control.command("tray")}
{control.environment()}Restart=on-failure
RestartSec=10
TimeoutStopSec=5
Nice=10
OOMScoreAdjust=500
MemoryMax=400M
LimitCORE=0
UMask=0077
NoNewPrivileges=yes
'''


def _desktop_entry(comment: str) -> str:
    return f'''[Desktop Entry]
Type=Application
Name=LTFA
Comment={comment}
Exec=systemctl --user start {UNIT}
Icon={ICON}
Terminal=false
Categories=System;
'''


def install(autostart: bool | None = None) -> None:
    """
    Write the tray's files, or those of a newer version, and restart one that runs. autostart: whether it starts with the desktop; None:
    as it was, and a first install does. In a desktop that is open it appears at once, and goes at once when it is not wanted. Call it
    after control.install(). Raises collector.CollectorError. An install works without the tray, so a setup must not fail with it.
    """
    from . import collector
    first = not (paths.user_units_dir() / UNIT).exists()
    write_file(paths.user_units_dir() / UNIT, unit(), 0o644)
    write_file(paths.applications_dir() / "ltfa.desktop", _desktop_entry("The tray icon of LTFA, which records the sensors of this PC"), 0o644)
    if autostart is False:
        _autostart().unlink(missing_ok=True)
    elif autostart or first:                    # else somebody may have turned it off in the desktop's settings
        write_file(_autostart(), _desktop_entry("Shows an icon while the desktop is open"), 0o644)
    collector.systemctl("daemon-reload")
    collector.systemctl("reset-failed", UNIT, check=False)
    collector.systemctl("stop" if autostart is False else "start" if (autostart or first) and _has_panel() else "try-restart", UNIT)


def _has_panel() -> bool:
    """Whether a desktop that shows tray icons is open now. In Game Mode there is none."""
    import subprocess
    try:
        return subprocess.run(["busctl", "--user", "status", WATCHER], stdin=subprocess.DEVNULL, capture_output=True, timeout=10).returncode == 0
    except (OSError, subprocess.SubprocessError):
        return False


def remove() -> list[str]:
    """End the tray and delete its files. Returns what could not be removed."""
    from . import collector
    collector.systemctl("stop", UNIT, check=False)
    problems = []
    for path in (*files(), _memory_file()):
        try:
            path.unlink(missing_ok=True)
        except OSError as error:
            problems.append(f"{path} ({error.strerror})")
    with contextlib.suppress(OSError):
        paths.state_dir().rmdir()
    collector.systemctl("daemon-reload", check=False)
    return problems
