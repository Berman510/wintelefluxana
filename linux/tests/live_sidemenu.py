#!/usr/bin/env python3
"""Live check of the side menu on a SteamOS PC in Game Mode, with the real Steam, a controller and a game. It takes about 5 minutes.

    python3 linux/tests/live_sidemenu.py                from another PC over SSH, while this one is in Game Mode
    systemd-run --user --unit=ltfa-live --collect python3 <full path>/linux/tests/live_sidemenu.py
                                                        or in Desktop Mode, and then switch to Game Mode: it waits for 15 minutes.
                                                        What it found is then shown by: journalctl --user -u ltfa-live -o cat

It puts an entry with a heartbeat line into the "..." menu, by sidemenu.py and sidemenu.js as they are here. Its panel says what to press, and each
answer of Steam is written down with the kind of event that came, so that a press with A is told from a click. Then it opens a window of GTK 3
twice while a game runs, and asks what was to be seen. That decides whether the settings window can be used in Game Mode.

It works without an install of LTFA, calls none of its services, writes no file, and does not touch Steam's switch file: without the port it only says
so. At the end, also after Ctrl+C, it takes its entry and its window away and looks whether they are gone. What it prints holds no name of this
PC or its account; names of games are not read.
"""
import argparse
import ctypes
import ctypes.util
import json
import os
import signal
import subprocess
import sys
import time
from pathlib import Path

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from ltfa import paths, sidemenu
from ltfa.sidemenu import Broken

STEP = 180              # seconds for one step
WINDOW = 25             # seconds that the window stays when nobody closes it


def say(text: str) -> None:
    print(f"{time.strftime('%H:%M:%S')}  {text.replace(str(paths.home()), '~')}", flush=True)


# ---------------------------------------------------------------------- the window, in a process of its own

class Screen:
    """As much of Xlib as is needed for two properties."""

    def __init__(self):
        x = self.x = ctypes.CDLL(ctypes.util.find_library("X11") or "libX11.so.6")
        x.XOpenDisplay.restype, x.XDefaultRootWindow.restype, x.XInternAtom.restype = ctypes.c_void_p, ctypes.c_ulong, ctypes.c_ulong
        x.XDefaultRootWindow.argtypes, x.XInternAtom.argtypes = [ctypes.c_void_p], [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_int]
        x.XChangeProperty.argtypes = [ctypes.c_void_p, *[ctypes.c_ulong] * 3, ctypes.c_int, ctypes.c_int, ctypes.c_void_p, ctypes.c_int]
        x.XGetWindowProperty.argtypes = [ctypes.c_void_p, ctypes.c_ulong, ctypes.c_ulong, ctypes.c_long, ctypes.c_long, ctypes.c_int, ctypes.c_ulong, *[ctypes.c_void_p] * 5]
        x.XSync.argtypes, x.XFree.argtypes = [ctypes.c_void_p, ctypes.c_int], [ctypes.c_void_p]
        self.display = x.XOpenDisplay(None)
        if not self.display:
            raise OSError("no screen")
        self.root = x.XDefaultRootWindow(self.display)

    def read(self, name: str) -> int:
        """A number that gamescope keeps at the root window, 0 without it."""
        kind, form, count, left, data = ctypes.c_ulong(), ctypes.c_int(), ctypes.c_ulong(), ctypes.c_ulong(), ctypes.POINTER(ctypes.c_ulong)()
        self.x.XGetWindowProperty(self.display, self.root, self.x.XInternAtom(self.display, name.encode(), 0), 0, 1, 0, 0, *map(ctypes.byref, (kind, form, count, left, data)))
        found = data[0] if count.value and form.value == 32 else 0
        if data:
            self.x.XFree(data)
        return found

    def write(self, window: int, name: str, value: int) -> None:
        cardinal, replace_ = 6, 0
        self.x.XChangeProperty(self.display, window, self.x.XInternAtom(self.display, name.encode(), 0), cardinal, 32, replace_, ctypes.byref(ctypes.c_ulong(value)), 1)
        self.x.XSync(self.display, 0)


def window(as_game: bool) -> int:
    """Show a window, and print what reached it. as_game: marked as a window of the game that is in front, which is how gamescope chooses."""
    import gi
    gi.require_version("Gtk", "3.0")
    gi.require_version("GdkX11", "3.0")
    from gi.repository import GdkX11, GLib, Gtk  # noqa: F401 - the second makes get_xid() known
    if not Gtk.init_check()[0]:
        raise OSError("no screen")
    screen, seen = Screen(), {"in_front": False, "focus": False, "keys": [], "clicks": 0, "gamescope": False, "game": 0, "pressed": []}
    top = Gtk.Window(title="LTFA test", default_width=900, default_height=520, window_position=Gtk.WindowPosition.CENTER)
    box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=16, margin=32)
    top.add(box)
    box.add(Gtk.Label(label="This is a window of LTFA.\nWith the controller: go from button to button, press A on one of them.\nB or the last button closes it. "
                      f"It closes by itself after {WINDOW} seconds."))
    for name in ("one", "two", "close"):
        button = Gtk.Button(label=name)
        button.connect("clicked", lambda _, name=name: (seen["pressed"].append(name), name == "close" and Gtk.main_quit()))
        box.add(button)
    top.connect("focus-in-event", lambda *_: seen.update(focus=True))
    top.connect("button-press-event", lambda *_: seen.update(clicks=seen["clicks"] + 1))
    top.connect("key-press-event", lambda _, event: (seen["keys"].append(event.keyval) if len(seen["keys"]) < 30 else None, event.keyval == 0xff1b and Gtk.main_quit())[1] or False)
    top.connect("destroy", lambda *_: Gtk.main_quit())
    top.realize()
    own = top.get_window().get_xid()
    seen["gamescope"], seen["game"] = bool(screen.read("GAMESCOPE_FOCUSED_WINDOW")), screen.read("GAMESCOPE_FOCUSED_APP")
    if as_game and seen["game"]:
        screen.write(own, "STEAM_GAME", seen["game"])

    def look() -> bool:
        seen["in_front"] = seen["in_front"] or screen.read("GAMESCOPE_FOCUSED_WINDOW") == own
        return True
    GLib.timeout_add(300, look)
    GLib.timeout_add_seconds(WINDOW, Gtk.main_quit)
    top.show_all()
    top.present()
    Gtk.main()
    print(json.dumps(seen), flush=True)
    return 0


def steams_screen() -> dict[str, str]:
    """DISPLAY and XAUTHORITY of Steam's own process: a service has none."""
    found = {}
    try:
        for part in Path(f"/proc/{int((paths.home() / '.steam/steam.pid').read_text())}/environ").read_bytes().split(b"\0"):
            name, _, value = part.decode("utf-8", "replace").partition("=")
            if name in ("DISPLAY", "XAUTHORITY"):
                found[name] = value
    except (OSError, ValueError):
        pass
    return found


# ---------------------------------------------------------------------- the steps

class Steam(sidemenu.Steam):
    """The one of the service, which also tells what kind of event a press was."""
    kind = ""

    def _called(self, payload: object) -> None:
        self.kind = ""
        try:
            kind = json.loads(payload).get("by", "")
            self.kind = kind if isinstance(kind, str) and kind.replace("_", "").isalnum() else ""
        except (TypeError, ValueError, AttributeError):
            pass
        super()._called(payload)


class Live:
    """Each step: its name, what the panel says, its buttons, and what has to come: 'open', 'close', or 'press' of a button."""
    STEPS = (
        ("open", "", {}, ("open", "")),
        ("A", "1. With the controller: go right into this page, then down to the SECOND button, and press A.", {"first": "Not this one", "second": "This one: press A"}, ("press", "second")),
        ("B", "2. Press B. Something is unfolded, so the menu has to stay open.", {"first": "An unfolded part"}, ("press", "back")),
        ("leave", "3. Go to another tab of the menu, for instance the gear.", {}, ("close", "")),
        ("return", "", {}, ("open", "")),
        ("game", "4. Start a game now, or go on with one that runs. In the game open this menu again, come to this page, and press the button.", {"game": "A game is running"}, ("press", "game")),
        ("window", "5. Press the button, then press ... or B so that the menu closes, and look for 20 seconds whether a window comes over the game. Then come back to this page.",
         {"open": "Open the window"}, ("press", "open")),
        ("window seen", "6. Did a window of LTFA come over the game?", {"yes-moved": "Yes, and the controller worked in it", "yes": "Yes, but the controller did nothing in it", "no": "No"}, None),
        ("second", "7. The same again with another kind of window. Press the button, close the menu, look, and come back.", {"open": "Open the second window"}, ("press", "open")),
        ("second seen", "8. And this time?", {"yes-moved": "Yes, and the controller worked in it", "yes": "Yes, but the controller did nothing in it", "no": "No"}, None),
        ("thanks", "That was all. The entry goes away by itself now.", {}, None),
    )

    def __init__(self, GLib, port: int, step: int):
        self.GLib, self.loop, self.limit = GLib, GLib.MainLoop(), step
        self.steam = Steam(GLib, self.heard, lambda state, text: say(f"Side menu: {state} ({text})"), port)
        self.at, self.found, self.timer, self.child = -1, {}, 0, None
        self.windows: dict[str, str] = {}               # what each window said of itself

    def run(self, wait: int) -> None:
        for number in (1, 2, 15):
            self.GLib.unix_signal_add(self.GLib.PRIORITY_DEFAULT, number, self.end, "stopped by hand")
        self.steam.start()
        self.GLib.timeout_add_seconds(2, self.tick)
        self.timer = self.GLib.timeout_add_seconds(wait, self.end, "Steam's menu did not come: is this PC in Game Mode?")
        self.GLib.timeout_add(200, self.begins)
        self.loop.run()

    def begins(self) -> bool:
        if self.steam.looked.get("state") != "in":
            return True
        say(f"The entry is in. Steam's component for the controller: {'found' if self.steam.looked.get('controller') else 'NOT FOUND, so there are plain buttons'}")
        say("Press the ... button, and go down to the icon with a heartbeat line. The page says what comes next.")
        self.next()
        return False

    def next(self) -> None:
        self.at += 1
        if self.timer:
            self.GLib.source_remove(self.timer)
        self.timer = self.GLib.timeout_add_seconds(self.limit, self.late)
        if self.STEPS[self.at][0] == "thanks":
            self.GLib.timeout_add_seconds(min(8, self.limit), self.end, "")
        self.show()

    def late(self) -> bool:
        self.timer = 0
        self.note("nothing came in time")
        self.next()
        return False

    def note(self, text: str) -> None:
        name = self.STEPS[self.at][0]
        self.found[name] = text
        say(f"Step '{name}': {text}")

    def show(self) -> None:
        name, text, buttons, _ = self.STEPS[self.at]
        listed = [{"place": "about", "text": text}] + [{"id": id_, "place": f"{name}-{id_}", "text": label, "off": False, "in": False} for id_, label in buttons.items()]
        listed += [{"id": "skip", "place": "skip", "text": "This does not work: go on", "off": False, "in": False}] if text and name != "thanks" else []
        self.steam.show({"head": "LTFA: a test of this menu", "values": [["now", time.strftime("%H:%M:%S")]], "notes": [], "lines": [], "buttons": listed,
                         "back": name == "B", "foot": "The time above has to go on every 2 seconds."}, lambda seen: None)

    def tick(self) -> bool:
        if 0 <= self.at:
            self.show()
        return True

    def heard(self, what: str, name: str) -> None:
        if not 0 <= self.at < len(self.STEPS) - 1:
            return
        by = {"vgp_onok": "the controller's A", "vgp_oncancel": "the controller's B", "click": "a click"}.get(self.steam.kind, f"'{self.steam.kind}'")
        step, _, _, wanted = self.STEPS[self.at]
        if name == "skip":
            self.note(f"SKIPPED by the person, by {by}")
        elif (what, name) == wanted or wanted is None and what == "press":
            self.note({"open": "our page is on the screen", "close": "our page left the screen"}.get(what, f"'{name}' by {by}"))
            if name == "open":
                self.open_window(step)
        else:
            if what == "press" or step in ("A", "B"):
                say(f"  ({what} {name}{f' by {by}' if what == 'press' else ''}, which is not what this step waits for)")
            if what == "open":
                self.show()
            return
        self.next()

    def open_window(self, step: str) -> None:
        env = {k: v for k, v in os.environ.items() if k != "WAYLAND_DISPLAY"} | {"GDK_BACKEND": "x11"} | steams_screen()
        self.child = subprocess.Popen([sys.executable, "-B", __file__, "--window", *(["--as-game"] if step == "second" else [])], env=env, stdin=subprocess.DEVNULL,
                                      stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        child = self.child

        def ended() -> bool:
            if child.poll() is None:
                return True
            out, problem = child.communicate()
            self.windows[step] = out.strip() or (problem.strip().splitlines() or ["nothing"])[-1]
            say(f"  The window said: {self.windows[step]}")
            return False
        self.GLib.timeout_add(500, ended)

    def end(self, why: str) -> bool:
        if why:
            say(f"It ends: {why}")
        if self.child and self.child.poll() is None:
            self.child.terminate()
        self.at = -1
        self.steam.stop(self.loop.quit)
        return False


def entries(port: int) -> list[str]:
    """What is in Steam's menu now, by the names of its elements."""
    page = next((p for p in sidemenu.pages(port) if p["title"].startswith("QuickAccess")), None)
    if not page:
        return []
    connection = sidemenu.WebSocket(port, page["id"])
    try:
        connection.send(json.dumps({"id": 1, "method": "Runtime.evaluate", "params": {"returnByValue": True, "expression":
                        "[...document.querySelectorAll('[role=tab]')].filter((e) => e.style.display !== 'none').map((e) => e.id.replace('quickaccess_tab_', '').slice(0, 20))"}}))
        while True:
            for text in connection.read():
                if (message := json.loads(text)).get("id") == 1:
                    return list(map(str, message["result"]["result"]["value"]))
    finally:
        connection.close()


def main() -> int:
    this = argparse.ArgumentParser(allow_abbrev=False, description=__doc__.split("\n")[0])
    this.add_argument("--port", type=int, default=sidemenu.PORT, help=argparse.SUPPRESS)
    this.add_argument("--step", type=int, default=STEP, help="seconds for each step (%(default)s)")
    this.add_argument("--wait", type=int, default=900, help="seconds to wait for Game Mode (%(default)s)")
    this.add_argument("--window", action="store_true", help=argparse.SUPPRESS)
    this.add_argument("--as-game", action="store_true", help=argparse.SUPPRESS)
    options = this.parse_args()
    if options.window:
        return window(options.as_game)
    if os.geteuid() == 0:
        print("Run this as yourself, without sudo.", file=sys.stderr)
        return 1
    if subprocess.run(["systemctl", "--user", "is-active", "--quiet", sidemenu.UNIT], check=False).returncode == 0:
        print(f"The side menu of an installed LTFA runs. For this test: systemctl --user stop {sidemenu.UNIT}, and start it again after it.", file=sys.stderr)
        return 1
    from gi.repository import GLib

    who, process = sidemenu.owner(options.port)
    say(f"Steam's folder: {'there' if sidemenu._steam_folder().is_dir() else 'NOT FOUND'}; its switch file: {'there' if sidemenu._switch().exists() else 'missing'}; "
        f"Decky Loader: {'installed' if sidemenu._has_decky() else 'not installed'}; Steam's process by steam.pid: {'found' if sidemenu._steam_runs() else 'not found'}")
    say(f"Port {options.port} belongs to: {who}")
    for p in Path("/proc").iterdir():           # what owner() decides by, also when it says no
        try:
            if p.name.isdecimal() and (p / "comm").read_text().startswith("steamwebhelper") and b"--type=" not in (p / "cmdline").read_bytes():
                say(f"  a main process steamwebhelper, program: {os.readlink(p / 'exe')}, its files can be listed: {bool(os.listdir(p / 'fd'))}")
        except OSError as error:
            say(f"  a process could not be looked at: {type(error).__name__}")
    if who != "steam":
        say("So nothing was sent to it. If Steam runs and its switch file is missing, turn the side menu on in LTFA's setup. "
            "Or create the empty file ~/.steam/steam/.cef-enable-remote-debugging yourself, restart Steam, and delete it after this test.")
        return 1
    try:
        say(f"Steam's pages: {', '.join(sorted(p['title'][:40] for p in sidemenu.pages(options.port)))}")
        before = entries(options.port)
        say(f"The menu's entries before: {' '.join(before) or 'no menu yet'}")
    except (Broken, LookupError, TypeError) as error:
        say(f"Steam's port does not answer as expected: {error}")
        return 1
    live = Live(GLib, options.port, options.step)
    used = time.process_time(), time.monotonic()
    live.run(options.wait)
    say(f"This program used {(time.process_time() - used[0]) / (time.monotonic() - used[1]) * 100:.2f}% of a processor core.")
    try:
        after = entries(options.port)
        say(f"The menu's entries after: {' '.join(after) or 'no menu'}. Ours is {'STILL THERE' if str(998) in after else 'gone'}.")
    except (Broken, LookupError, TypeError) as error:
        say(f"The menu could not be looked at afterwards: {error}")
    say("Look once more: does the menu work as before, with Decky's entry if it is installed?")
    print("\nFor the report:\n" + "\n".join(f"  {name}: {text}" for name, text in [*live.found.items(), *((f"{step}, what reached it", text) for step, text in live.windows.items())]), flush=True)
    return 0 if len(live.found) == len(live.STEPS) - 1 and not any("SKIPPED" in t or "nothing came" in t for t in live.found.values()) else 1


if __name__ == "__main__":
    sys.exit(main())
