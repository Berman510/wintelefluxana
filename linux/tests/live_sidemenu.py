#!/usr/bin/env python3
"""Live check of the side menu on a SteamOS PC in Game Mode, with the real Steam, a controller and a game. It takes about 5 minutes.

    python3 linux/tests/live_sidemenu.py                from another PC over SSH (ssh -t, or Ctrl+C does not reach it), while this one is in Game Mode
    systemd-run --user --unit=ltfa-live --collect python3 <full path>/linux/tests/live_sidemenu.py
                                                        or in Desktop Mode, and then switch to Game Mode: it waits for 15 minutes.
                                                        What it found is then shown by: journalctl --user -u ltfa-live -o cat
                                                        Over SSH too, when the connection may not last: its report is kept.

First it says what the check of Steam's port sees, and why when it says no. Then it puts an entry with a heartbeat line into the "..." menu, by
sidemenu.py and sidemenu.js as they are here. Its panel says what to press, and each answer of Steam is written down with the kind of event that
came, so that a press with A is told from a click. Then it opens a window of GTK 3 twice while a game runs, and asks what was to be seen. That
decides whether the settings window can be used in Game Mode. To tell the person with the controller before it begins: "Press the ... button and go
down to the heartbeat line. The page there says what to do."

It works without an install of LTFA, calls none of its services, writes no file, and does not touch Steam's switch file: without the port it only says
so. At the end, also after Ctrl+C, it takes its entry and its window away and looks whether they are gone. What it prints holds no name of this
PC or its account; names of games are not read. The block "For the report" at its end has everything that is worth passing on.
"""
import argparse
import contextlib
import ctypes
import ctypes.util
import json
import os
import re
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
PRESS = 60              # the same for one press with the controller, which may not get there at all
WINDOW = 25             # seconds that the window stays when nobody closes it
TWICE = 1               # seconds in which another press of the same button is not meant for what that button is now


def clean(text: str) -> str:
    """Without the home folder and the name of the account. Steam's container can show a path that begins with that name."""
    import pwd
    for folder in {os.path.realpath(paths.home()), str(paths.home())}:
        text = text.replace(folder, "~")
    return re.sub(rf"(?<![\w.-]){re.escape(pwd.getpwuid(os.getuid()).pw_name)}(?![\w.-])", "<account>", text)


def say(text: str) -> None:
    with contextlib.suppress(OSError):          # nobody reads it any more: the entry is taken out all the same
        print(f"{time.strftime('%H:%M:%S')}  {clean(text)}", flush=True)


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


def window(as_game: bool, stay: int) -> int:
    """Show a window, and print what reached it when it ends, also when it is told to. as_game: marked as a window of the game that is in
    front, which is how gamescope chooses."""
    import gi
    gi.require_version("Gtk", "3.0")
    gi.require_version("GdkX11", "3.0")
    from gi.repository import GdkX11, GLib, Gtk  # noqa: F401 - the second makes get_xid() known
    if not Gtk.init_check()[0]:
        raise OSError("no screen")
    for number in (1, 2, 15):
        GLib.unix_signal_add(GLib.PRIORITY_DEFAULT, number, Gtk.main_quit)
    screen, seen = Screen(), {"in_front": False, "focus": False, "keys": [], "clicks": 0, "gamescope": False, "game": 0, "pressed": []}
    top = Gtk.Window(title="LTFA test", default_width=900, default_height=520, window_position=Gtk.WindowPosition.CENTER)
    box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=16, margin=32)
    top.add(box)
    box.add(Gtk.Label(label=f"LTFA test window\nTry the controller: go to a button and press A.\nThis closes by itself after {stay} seconds."))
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
    GLib.timeout_add_seconds(stay, Gtk.main_quit)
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


NO_WINDOW = "nothing came: no window was opened"
NOTHING_SAID = "the window said nothing"


class Live:
    """Each step: its name, what the panel says, its buttons, and what has to come: 'open', 'close', or 'press' of a button. The last button
    has the same place in each step, as in panel() of sidemenu.py: it keeps the focus. Not in the questions: nobody answers one by pressing twice."""
    SEEN = {"yes-moved": "Yes, and the controller worked", "yes": "Yes, but not the controller", "no": "No"}
    STEPS = (
        ("open", "", {}, ("open", "")),
        ("A", "1. Go right, then down to \"Press me\". Press A. If you cannot get there, wait a minute.", {"first": "Not me", "second": "Press me"}, ("press", "second")),
        ("B", "2. Press B. This menu should stay open.", {"here": "Stay here and press B"}, ("press", "back")),
        ("leave", "3. Go to another tab, then come back here.", {"left": "Now go left, to another tab"}, ("close", "")),
        ("return", "", {}, ("open", "")),
        ("game", "4. Start a game. In the game, open this page again and press the button.", {"game": "I am in the game"}, ("press", "game")),
        ("window", "5. Press the button and close this menu. Does a window come? Try the controller in it, then come back here.",
         {"open": "Open the window"}, ("press", "open")),
        ("window seen", "6. Did the window come?", SEEN, None),
        ("second", "7. Once more, with another kind of window.", {"open": "Open the window"}, ("press", "open")),
        ("second seen", "8. Did it come this time?", SEEN, None),
        ("thanks", "Done, thank you! This page goes away by itself.", {}, None),
    )

    def __init__(self, GLib, port: int, step: int, stay: int):
        self.GLib, self.loop, self.limit, self.stay = GLib, GLib.MainLoop(), step, stay
        self.steam = Steam(GLib, self.heard, lambda state, text: say(f"Side menu: {state} ({text})"), port)
        self.at, self.found, self.timer, self.child = -1, {}, 0, None
        self.on_screen = False                          # our page
        self.pressed = "", 0.0                          # the place of the last button that was pressed, and when
        self.windows: dict[str, str] = {}               # what each window that was opened said of itself

    def run(self, wait: int) -> None:
        def by_hand() -> bool:                          # again and again, by somebody who cannot wait: it ends once, and in order
            self.end("stopped by hand")
            return True
        for number in (1, 2, 15):
            self.GLib.unix_signal_add(self.GLib.PRIORITY_DEFAULT, number, by_hand)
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
        if self.on_screen:                              # somebody was faster than we
            self.heard("open", "")
        return False

    def next(self) -> None:
        if self.STEPS[self.at][0].endswith(" seen"):
            self.close_window()
        self.at += 1
        if self.timer:
            self.GLib.source_remove(self.timer)
        name = self.STEPS[self.at][0]
        # A game can take minutes to start.
        limit = {"A": min(self.limit, PRESS), "B": min(self.limit, PRESS), "game": 3 * self.limit}.get(name, self.limit)
        self.timer = self.GLib.timeout_add_seconds(8, self.end, "") if name == "thanks" else self.GLib.timeout_add_seconds(limit, self.late)
        if name.endswith(" seen") and name.removesuffix(" seen") not in self.windows:
            self.note(NO_WINDOW)
            self.next()
        else:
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
        listed = [{"id": id_, "place": self.place(id_), "text": label, "off": False, "in": False} for id_, label in buttons.items()]
        listed += [{"id": "skip", "place": "skip", "text": "That does not work", "off": False, "in": False}] if text and name != "thanks" else []
        self.steam.show({"head": text or "LTFA test", "values": [["now", time.strftime("%H:%M:%S")]], "notes": [], "lines": [], "buttons": listed,
                         "back": name == "B", "foot": "The clock above has to run."}, lambda seen: None)

    def place(self, id_: str) -> str:
        buttons = self.STEPS[self.at][2]
        return "main" if buttons and buttons is not self.SEEN and id_ == list(buttons)[-1] else id_

    def tick(self) -> bool:
        if 0 <= self.at:
            self.show()
        return True

    def heard(self, what: str, name: str) -> None:
        if what in ("open", "close"):
            self.on_screen = what == "open"
        if not 0 <= self.at < len(self.STEPS) - 1:
            return
        before, self.pressed = self.pressed, (self.place(name), time.monotonic()) if what == "press" and name != "back" else ("", 0.0)
        if self.pressed[0] and self.pressed[0] == before[0] and self.pressed[1] - before[1] < TWICE:
            self.pressed = before
            say(f"  (press {name}, twice at once: the second does not count)")
            return
        by = {"vgp_onok": "the controller's A", "vgp_oncancel": "the controller's B", "click": "a click"}.get(self.steam.kind, f"'{self.steam.kind}'")
        step, _, buttons, wanted = self.STEPS[self.at]
        if name == "skip":
            self.note(f"SKIPPED by the person, by {by}")
        elif (what, name) == wanted or wanted is None and name in buttons:
            self.note({"open": "our page is on the screen", "close": "our page left the screen"}.get(what, f"'{name}' by {by}"))
            if name == "open":
                self.open_window(step)
        elif (step, what) == ("B", "close"):
            self.note("NO: the menu closed")
        else:
            if what == "press" or step in ("A", "B"):
                say(f"  ({what} {name}{f' by {by}' if what == 'press' else ''}, which is not what this step waits for)")
            if what == "open":
                self.show()
            return
        self.next()

    def open_window(self, step: str) -> None:
        env = {k: v for k, v in os.environ.items() if k != "WAYLAND_DISPLAY"} | {"GDK_BACKEND": "x11"} | steams_screen()
        self.child = subprocess.Popen([sys.executable, "-B", __file__, "--window", "--stay", str(self.stay), *(["--as-game"] if step == "second" else [])], env=env,
                                      stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        self.windows[step] = ""

        def ended() -> bool:
            if self.child and self.child.poll() is not None:
                self.close_window()
            return self.child is not None
        self.GLib.timeout_add(500, ended)

    def close_window(self) -> None:
        """When there is one, and read what it says of itself as it ends."""
        if not self.child:
            return
        child, self.child = self.child, None
        child.terminate()
        try:
            out, problem = child.communicate(timeout=3)
        except subprocess.TimeoutExpired:
            child.kill()
            out, problem = child.communicate()
        step = list(self.windows)[-1]
        self.windows[step] = out.strip() or f"{NOTHING_SAID}: {(problem.strip().splitlines() or ['it was closed before it was there'])[-1]}"
        say(f"  What reached the window: {self.windows[step]}")

    def end(self, why: str) -> bool:
        if self.steam.ending:
            return False
        if why:
            say(f"It ends: {why}")
        self.close_window()
        self.found["controller"] = ("Steam's component was NOT FOUND or did not take our buttons: a controller cannot reach them" if self.steam.without_controller()
                                    else "Steam's component has our buttons" if self.steam.looked.get("state") == "in" else "not known")
        self.at = -1
        self.steam.stop(self.loop.quit)
        return False

    def report(self) -> dict[str, str]:
        """Every step and both windows, also those that it did not come to."""
        lines = {}
        for name, _, buttons, _ in self.STEPS[:-1]:
            lines[name] = self.found.get(name, "nothing came: it ended before that")
            if "open" in buttons:
                lines[f"{name}, what reached it"] = self.windows.get(name, NO_WINDOW)
        return lines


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


def address(written: str) -> str:
    """Where a listener listens, without the address when it is one of this PC's network."""
    own, every = sidemenu.FOR_BOTH[2], sidemenu.FOR_BOTH[:2]
    return {sidemenu.LOCAL: "127.0.0.1", sidemenu.ALL: "every address", own: "127.0.0.1, by IPv6", every[0]: "every address, by IPv6", every[1]: "every address, by IPv6",
            sidemenu._written(bytes(15) + b"\1"): "::1"}.get(written, "another address")


def port_check(port: int) -> dict[str, str]:
    """What owner() decides by, and why it says no. For the report."""
    found, numbers = {}, []
    for table in ("tcp", "tcp6"):
        try:
            there = [(s[0].split(":")[0], s[3], s[4]) for s in sidemenu._sockets(table) if s[2] == sidemenu.LISTENS and s[0].endswith(f":{port:04X}")]
        except OSError as error:
            found[f"port, {table}"] = f"cannot be read: {type(error).__name__}"
            continue
        found[f"port, {table}"] = "; ".join(f"{address(a)}, {'this account' if account == os.getuid() else 'ANOTHER ACCOUNT'}" for a, account, _ in there) or "nobody listens"
        if table == "tcp":
            numbers = [number for _, _, number in there]
    folders = [os.path.realpath(folder) for folder in (sidemenu._steam_folder(), paths.home() / ".local/share/Steam")]
    count = 0
    for p in Path("/proc").iterdir():
        try:
            if not p.name.isdecimal() or not (p / "comm").read_text().startswith("steamwebhelper") or b"--type=" in (p / "cmdline").read_bytes():
                continue
            count += 1
            what = [f"called {(p / 'comm').read_text().strip()}", "this account" if p.stat().st_uid == os.getuid() else "ANOTHER ACCOUNT"]
            try:
                program = os.readlink(p / "exe")
                what.append(f"program {program}, {'in' if program.startswith(tuple(f'{f}/' for f in folders)) else 'NOT IN'} Steam's folder")
                what.append("the same file as there" if any(os.path.samefile(p / "exe", file) for f in folders for file in Path(f).glob("ubuntu12_*/steamwebhelper")) else "NOT A FILE THERE")
            except OSError as error:
                what.append(f"program CANNOT BE READ: {type(error).__name__}")
            try:
                os.listdir(p / "fd")
                what.append("has the port" if numbers and all(sidemenu._has(p, n) for n in numbers) else "DOES NOT HAVE THE PORT")
            except OSError as error:
                what.append(f"open files CANNOT BE LISTED: {type(error).__name__}")
            found[f"Steam's process {count}"] = "; ".join(what)
        except OSError:                             # it has ended
            continue
    return found if count else found | {"Steam's process": "NO PROCESS steamwebhelper"}


def main() -> int:
    this = argparse.ArgumentParser(allow_abbrev=False, description=__doc__.split("\n")[0])
    this.add_argument("--port", type=int, default=sidemenu.PORT, help=argparse.SUPPRESS)
    this.add_argument("--step", type=int, default=STEP, help="seconds for each step (%(default)s)")
    this.add_argument("--wait", type=int, default=900, help="seconds to wait for Game Mode (%(default)s)")
    this.add_argument("--stay", type=int, default=WINDOW, help="seconds that each window stays (%(default)s)")
    this.add_argument("--window", action="store_true", help=argparse.SUPPRESS)
    this.add_argument("--as-game", action="store_true", help=argparse.SUPPRESS)
    options = this.parse_args()
    if options.window:
        return window(options.as_game, options.stay)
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
    port = {"port belongs to": who} | port_check(options.port)
    for name, text in port.items():
        say(f"  {name}: {text}")
    if who != "steam":
        say("So nothing was sent to it. If Steam runs and its switch file is missing, turn the side menu on in LTFA's setup. "
            "Or create the empty file ~/.steam/steam/.cef-enable-remote-debugging yourself, restart Steam, and delete it after this test.")
        return 1
    try:
        say(f"Steam's pages: {', '.join(sorted(p['title'][:40] if re.fullmatch(r'[A-Za-z]+(_uid[0-9]+)?', p['title']) else 'another' for p in sidemenu.pages(options.port)))}")
        with contextlib.closing(sidemenu.WebSocket(options.port, sidemenu._shared_page(options.port))) as connection:
            port["other end of our connection"] = "Steam's" if sidemenu._speaks_to(connection.socket, process) else "NOT KNOWN AS STEAM'S"
        say(f"  other end of our connection: {port['other end of our connection']}")
        before = entries(options.port)
        say(f"The menu's entries before: {' '.join(before) or 'no menu yet'}")
    except (Broken, LookupError, TypeError) as error:
        say(f"Steam's port does not answer as expected: {error}")
        return 1
    live = Live(GLib, options.port, options.step, options.stay)
    used = time.process_time(), time.monotonic()
    live.run(options.wait)
    signal.signal(signal.SIGINT, signal.SIG_IGN)        # the entry is gone, and the report comes at once: Python's own end must not be cut off by it
    say(f"This program used {(time.process_time() - used[0]) / (time.monotonic() - used[1]) * 100:.2f}% of a processor core.")
    try:
        after = entries(options.port)
        ours = "STILL THERE" if str(998) in after else "gone" if after else "NOT KNOWN: no menu to look at"
        say(f"The menu's entries after: {' '.join(after) or 'no menu'}. Ours is {ours}.")
    except (Broken, LookupError, TypeError, ValueError) as error:
        ours = f"NOT KNOWN: {error}"
        say(f"The menu could not be looked at afterwards: {error}")
    say("Look once more: does the menu work as before, with Decky's entry if it is installed?")
    steps = live.report()
    with contextlib.suppress(OSError):
        print("\nFor the report:\n" + "\n".join(f"  {name}: {clean(text)}" for name, text in (port | steps | {"controller": live.found["controller"], "our entry afterwards": ours}).items()), flush=True)
    return 1 if ours != "gone" or live.steam.without_controller() or any(bad in text for text in steps.values() for bad in ("SKIPPED", "nothing came", "NO: ", NOTHING_SAID)) else 0


if __name__ == "__main__":
    sys.exit(main())
