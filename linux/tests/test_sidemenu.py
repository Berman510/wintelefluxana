"""Tests of ltfa/sidemenu.py and sidemenu.js: what the panel says and does, the files, whose port it is, what comes back over it, and the
entry in a stand-in for Steam's interface.

The stand-in is a real Chromium with the real debugging protocol, whose program is called and placed as Steam's, and a page with the real React
(fixtures/sidemenu-page.js) at the address Steam uses. The service runs beside it in a process of its own, which this file is too (--service),
with the control service of test_control.py on a session bus of its own. That needs Linux, dbus-daemon, PyGObject and openssl, and:
  LTFA_TEST_BROWSER  the program of a Chrome or Chromium; it is copied with its folder, runs without a screen and with a new profile
  LTFA_TEST_REACT    a folder with the packages of fixtures/sidemenu-react.json
"""
import base64
import contextlib
import errno
import hashlib
import http.server
import json
import os
import shutil
import signal
import socket
import ssl
import struct
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from unittest import mock

if __name__ == "__main__":
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from ltfa import collector, control, paths, sidemenu
from ltfa.sidemenu import Broken, Picks, WebSocket, panel
from tests import live_sidemenu
from tests.test_control import HAS_BUS, WHY, Bus, GLib, Gio, got
from tests.test_tray import STATES, benchmarks, state

FIXTURES = Path(__file__).with_name("fixtures")
BROWSER, REACT = os.environ.get("LTFA_TEST_BROWSER", ""), os.environ.get("LTFA_TEST_REACT", "")
HAS_BROWSER = HAS_BUS and bool(BROWSER and REACT) and shutil.which("openssl") is not None
WHY_BROWSER = f"{WHY}, openssl, and a browser and React in LTFA_TEST_BROWSER and LTFA_TEST_REACT"
SECOND = float(os.environ.get("LTFA_TEST_SECOND", "1"))


def free_port() -> int:
    with socket.socket() as one:
        one.bind(("127.0.0.1", 0))
        return one.getsockname()[1]


def until(what, seconds=15, says="it did not happen"):
    end = time.monotonic() + seconds
    while True:
        found = what()
        if found:
            return found
        if time.monotonic() > end:
            raise AssertionError(says() if callable(says) else says)
        time.sleep(0.02)


# ---------------------------------------------------------------------- the stand-in for Steam

def interface() -> bytes:
    """The page: React as npm has it, and sidemenu-page.js."""
    pins = json.loads((FIXTURES / "sidemenu-react.json").read_text(encoding="utf-8"))
    for name, want in pins["files"].items():
        found = base64.b64encode(hashlib.sha512((Path(REACT) / name).read_bytes()).digest()).decode()
        if f"sha512-{found}" != want:
            raise ValueError(f"{name} is not the pinned one")
    text = 'const made = {}, parts = {}; function load(n) { if (!made[n]) { made[n] = { exports: {} }; parts[n](made[n], made[n].exports, load); } return made[n].exports; }\n'
    for name, (package, path) in pins["modules"].items():
        with tarfile.open(Path(REACT) / package) as tar:
            text += f"parts[{json.dumps(name)}] = (module, exports, require) => {{\n{tar.extractfile(path).read().decode()}\n}};\n"
    text += (FIXTURES / "sidemenu-page.js").read_text(encoding="utf-8")
    return f"<!DOCTYPE html><meta charset=utf-8><title>SharedJSContext</title><div id=root></div><script>\n{text}\n</script>".encode()


class FakeSteam:
    """A browser that looks to the service like Steam's: its program, its switch, its port, its page."""

    def __init__(self, home: Path, port: int, query: str = ""):
        self.home, self.port, self.query, self.process = home, port, query, None
        self.pages: list[Page] = []
        self.place = home / ".local/share/Steam"
        folder = self.place / "ubuntu12_64"
        if not folder.exists():
            shutil.copytree(Path(BROWSER).resolve().parent, folder, symlinks=True, ignore=shutil.ignore_patterns("default_apps", "WidevineCdm", "MEIPreload"))
            (folder / Path(BROWSER).resolve().name).rename(folder / "steamwebhelper")
            (home / ".steam").mkdir()
            (home / ".steam/steam").symlink_to(self.place)
        self.program = folder / "steamwebhelper"
        page = interface()

        class Answer(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                there = self.path.startswith("/routes/")
                self.send_response(200 if there else 404)
                self.send_header("Content-Type", "text/html")
                self.send_header("Content-Length", str(len(page) if there else 0))
                self.end_headers()
                if there:
                    self.wfile.write(page)

            def log_message(self, *_):
                pass
        key = home / "key.pem"
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-subj", "/CN=steamloopback.host", "-keyout", key, "-out", home / "cert.pem"],
                       check=True, capture_output=True)
        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Answer)
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(home / "cert.pem", key)
        self.server.socket = context.wrap_socket(self.server.socket, server_side=True)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def start(self, query: str | None = None) -> "FakeSteam":
        self.stop()                                             # one that a test which failed has left
        self.query = self.query if query is None else query
        env = {k: v for k, v in os.environ.items() if k not in ("DISPLAY", "WAYLAND_DISPLAY", "DBUS_SESSION_BUS_ADDRESS")} | {"HOME": str(self.home)}
        self.journal = open(self.home / "browser", "ab")
        self.process = subprocess.Popen(
            [self.program, "--headless=new", "--no-sandbox", "--disable-gpu", "--disable-dev-shm-usage", "--no-first-run", "--no-proxy-server", "--disable-popup-blocking",
             "--disable-background-networking", "--disable-component-update", "--disable-sync", "--ignore-certificate-errors", "--window-size=420,760", f"--user-data-dir={self.home}/profile",
             f"--remote-debugging-port={self.port}", f"--host-resolver-rules=MAP steamloopback.host:443 127.0.0.1:{self.server.server_port}",
             f"https://steamloopback.host/routes/apprunning?{self.query}"], env=env, stdout=self.journal, stderr=self.journal, stdin=subprocess.DEVNULL, start_new_session=True)
        until(lambda: self.find("SharedJSContext"), 30, "the browser did not start")
        self.page = self.connect(self.find("SharedJSContext"))
        until(lambda: self.page.ask("typeof standIn") == "object", 15, "the page did not start")
        return self

    def find(self, title: str) -> str:
        try:
            return next((p["id"] for p in sidemenu.pages(self.port) if p["title"] == title), "")
        except Broken:
            return ""

    def stop(self) -> None:
        if self.process:
            os.killpg(self.process.pid, signal.SIGKILL)
            self.process.wait(10)
            self.journal.close()
            while self.pages:
                self.pages.pop().socket.close()
            self.process = None

    def close(self) -> None:
        self.stop()
        self.server.shutdown()
        self.server.server_close()

    def ask(self, script: str):
        return self.page.ask(script)

    def menu(self, number: int = 2) -> "Page":
        """The window of the menu."""
        return self.connect(until(lambda: self.find(f"QuickAccess_uid{number}"), 10, "no window of the menu"))

    def connect(self, page: str) -> "Page":
        self.pages.append(Page(self.port, page))
        return self.pages[-1]


class Page:
    """The tests' own connection to a page."""

    def __init__(self, port: int, page: str):
        self.socket, self.number = WebSocket(port, page), 0

    def call(self, method: str, **values):
        self.number += 1
        self.socket.send(json.dumps({"id": self.number, "method": method, "params": values}))
        while True:
            for text in self.socket.read():
                message = json.loads(text)
                if message.get("id") == self.number:
                    if "error" in message:
                        raise AssertionError(message["error"])
                    return message["result"]

    def ask(self, script: str):
        result = self.call("Runtime.evaluate", expression=script, returnByValue=True, awaitPromise=True)
        if "exceptionDetails" in result:
            raise AssertionError(result["exceptionDetails"].get("exception", {}).get("description"))
        return result["result"].get("value")

    def picture(self, file: Path) -> None:
        file.write_bytes(base64.b64decode(self.call("Page.captureScreenshot", format="png")["data"]))


class Panel(unittest.TestCase):
    """What is on the panel for each state of an install, and what its buttons do."""

    def see(self, status, live=None, **more):
        view, does = panel(status, live or {}, now=1272, **more)
        json.dumps(view)
        buttons = [b for b in view["buttons"] if "id" in b]
        ids = [b["id"] for b in buttons]
        self.assertEqual(len(ids), len(set(ids)))
        self.assertEqual(len(view["buttons"]), len({b["place"] for b in view["buttons"]}))
        self.assertEqual({b["id"] for b in buttons if not b["off"]}, set(does))
        for name in ids:
            self.assertRegex(name, r"^[a-z0-9-]{1,30}$")
            self.assertNotEqual(name, "back")
        return view, does

    def texts(self, status, **more):
        return [f"[{b['text']}]" if b["off"] else b["text"] for b in self.see(status, **more)[0]["buttons"]]

    def test_every_state_of_the_tray(self):
        for name, s in STATES.items():
            for section in ("", "benchmark", "programs", "export", "rescan"):
                with self.subTest(f"{name}, {section}"):
                    view, does = self.see(s["status"], error=s.get("error", ""), picks=Picks(section))
                    self.assertNotIn("192.0.2.7", json.dumps(view))
                    for do in does.values():
                        self.assertNotIn("Links", do)

    def test_everything_there_is(self):
        self.assertEqual(self.texts(STATES["working, everything there is"]["status"]),
                         ["Pause collection", "Start benchmark...", "Export diagnostics", "Rescan hardware...", "Update available: 2.3.0..."])
        view, _ = self.see(STATES["working, everything there is"]["status"], {"game": "Game", "fps": 99.6, "fps_1_low": 61.2, "cpu_temperature": 60.1, "cpu_power": 45.0,
                                                                            "gpu_temperature": 50, "gpu_hot_spot": 61, "gpu_power": 200, "gpu_usage": 98})
        self.assertEqual((view["head"], view["values"][:2], len(view["values"])), ("Game", [["FPS", "100"], ["1% low", "61"]], 8))
        self.assertIn({"text": "Not measured: CPU power - the system services are not installed", "dot": ""}, view["lines"])
        self.assertIn("Desktop Mode", view["foot"])

    def test_values_that_are_not_there(self):
        self.assertEqual(self.see(state())[0]["values"], [])
        self.assertEqual(self.see(state(), {"game": ""})[0]["head"], "No game is running")
        self.assertEqual(self.see(state())[0]["head"], "")

    def test_a_button_is_called_by_what_it_does(self):
        """Steam's page shows an old list for a moment: a press then must not do the opposite of what stood there."""
        self.assertEqual(self.see(state())[1]["pause"], ("call", "Pause", "", ()))
        paused = self.see(STATES["paused"]["status"])
        self.assertEqual(paused[1]["resume"], ("call", "Resume", "", ()))
        self.assertNotIn("pause", paused[1])
        self.assertEqual(self.see(STATES["benchmark runs"]["status"])[1]["stop"], ("call", "StopBenchmark", "(b)", (False,)))
        self.assertEqual(self.see(STATES["benchmark runs"]["status"])[1]["cancel"], ("call", "StopBenchmark", "(b)", (True,)))
        self.assertEqual(self.see(STATES["benchmark cut short by a restart"]["status"])[1]["finish"], ("call", "StopBenchmark", "(b)", (False,)))
        self.assertEqual({b["place"] for name in ("benchmark runs", "working, everything there is", "paused") for b in self.see(STATES[name]["status"])[0]["buttons"]
                          if "enchmark" in b["text"] and "Cancel" not in b["text"]}, {"benchmark"}, "and it keeps its place on the screen")

    def test_what_a_benchmark_is_started_with(self):
        status, picks, seen = state(benchmarks=benchmarks()), Picks("benchmark"), set()
        self.assertEqual(self.see(status, picks=picks)[1]["start"], ("call", "StartBenchmark", "(ssuus)", ("Benchmark", "", 120, 10, "")))
        for name in ("game", *["length"] * 6, *["delay"] * 4):
            picks = self.see(status, picks=picks)[1][name][1]
            seen.add(self.see(status, picks=picks)[1]["start"][3])
        self.assertEqual(picks, Picks("benchmark", "Game"), "once around")
        self.assertEqual({v[0:2] for v in seen}, {("Game", "Game")})
        self.assertEqual(({v[2] for v in seen}, {v[3] for v in seen}), ({0, 60, 120, 180, 300, 600}, {0, 10, 30, 60}))
        for name, game, seconds, delay, notes in seen:
            control.benchmark_request(name, game, seconds, delay, notes)
        gone = state(benchmarks=benchmarks() | {"games": []})
        self.assertEqual(self.see(gone, picks=picks)[1]["start"][3][:2], ("Benchmark", ""), "the chosen game has ended")

    def test_one_that_was_cut_short_before_its_start_can_only_be_removed(self):
        runs = STATES["benchmark cut short by a restart"]["status"]["benchmarks"]["running"] | {"open_because": "not begun"}
        view, does = self.see(state(benchmarks=benchmarks() | {"running": runs}))
        self.assertNotIn("finish", does)
        self.assertEqual(does["cancel"], ("call", "StopBenchmark", "(b)", (True,)))
        self.assertIn("nothing was recorded", next(b["text"] for b in view["buttons"] if b.get("id") == "cancel"))

    def test_the_game_of_the_last_one(self):
        _, does = self.see(STATES["two programs drew in the last one"]["status"], picks=Picks("programs"))
        self.assertNotIn("program-0", does, "that is the one it has")
        self.assertEqual(does["program-1"], ("call", "ChooseGame", "(ss)", ("1", "Launcher")))

    def test_what_an_export_is_said_to_be(self):
        """The same as in the tray: the names of games stay in it, and no check finds every name. In Game Mode nothing else is read before it is shared."""
        view, _ = self.see(state(exports=True), picks=Picks("export"))
        text = next(b["text"] for b in view["buttons"] if b["place"] == "about-export")
        for said in ("the names of games", "where the check finds them", "Look through it before you publish it", "not uploaded"):
            self.assertIn(said, text)
        self.assertNotIn("no names", text)

    def test_the_last_result(self):
        for good, text, shown in ((True, "Exported.", "Exported."), (False, "No.", "Nothing was exported: No."), (True, "", None)):
            for at, there in ((1000, True), (600, False), (2000, False)):
                notes = self.see(state(exports=True, result={"action": "export", "good": good, "text": text, "at": at}))[0]["notes"]
                self.assertEqual(notes, [{"text": shown, "bad": not good}] if shown and there else [])
        self.assertEqual(self.see(state(), said=(False, "Refused."))[0]["notes"], [{"text": "Refused.", "bad": True}])

    def test_an_update_is_installed_in_desktop_mode(self):
        answer = {"state": "available", "installed": "2.2.0", "latest": "2.3.0", "problem": "", "for_linux": True}
        good, text = sidemenu._update_text(answer)
        self.assertTrue(good)
        self.assertIn("2.3.0", text)
        self.assertIn("Desktop Mode", text)
        self.assertEqual(sidemenu._update_text(answer | {"state": "failed", "problem": "Cannot reach GitHub."}), (False, "Could not check for updates. Cannot reach GitHub."))
        self.assertTrue(sidemenu._update_text(answer | {"state": "current"})[0])


def manage(home: Path, action: str) -> None:
    """What systemctl does to the service: its link, and the file runs while it runs."""
    link, runs = sidemenu.files()[1], home / "runs"
    if action == "enable":
        link.parent.mkdir(exist_ok=True)
        link.touch()
    elif action == "restart":
        runs.touch()
    elif action in ("disable", "stop"):
        (link if action == "disable" else runs).unlink(missing_ok=True)


class Home(unittest.TestCase):
    """An account with Steam, whose service manager only writes down what it is told."""

    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.home = Path(temporary.name).resolve()
        self.calls, self.fails, self.out = [], "", True
        for patch in (mock.patch.dict(os.environ, {"HOME": str(self.home), "XDG_DATA_HOME": "", "XDG_CONFIG_HOME": "", "XDG_STATE_HOME": "", "LTFA_TEST_ROOT": ""}),
                      mock.patch.object(collector, "systemctl", self.systemctl), mock.patch.object(sidemenu, "DECKY_UNIT", self.home / "plugin_loader.service"),
                      mock.patch.object(sidemenu, "take_out", lambda: self.out)):
            patch.start()
            self.addCleanup(patch.stop)
        self.steam = self.home / ".steam/steam"
        self.steam.mkdir(parents=True)
        self.switch, self.said = self.steam / ".cef-enable-remote-debugging", []

    def systemctl(self, *arguments, check=True):
        self.calls.append(arguments[0])
        if arguments[0] == self.fails and check:
            raise collector.CollectorError("made up")
        manage(self.home, arguments[0])
        return ""

    def off(self):
        self.said.clear()
        self.assertEqual(sidemenu.remove(self.said.append), [])

    def left(self):
        return sorted(p.relative_to(self.home).as_posix() for p in self.home.rglob("*") if p.is_file())


class Files(Home):
    """Turning it on and off, Steam's switch, and what others get to know."""

    def test_on_and_off_leaves_nothing(self):
        self.assertEqual(sidemenu.state()["state"], "off")
        self.assertIn("Restart Steam once", sidemenu.install(True))
        self.assertEqual([p.name for p in self.steam.iterdir()], [".cef-enable-remote-debugging"])
        self.assertEqual(self.calls, ["daemon-reload", "reset-failed", "enable", "restart"])
        self.assertEqual(sidemenu.state(), {"state": "waiting", "text": "starting", "at": 0})
        self.assertIn('ltfa/sidemenu.py"', sidemenu.files()[0].read_text())
        self.off()
        self.assertEqual((self.left(), self.said), ([], ["Steam's debugging port closes at Steam's next start."]))
        self.assertFalse((self.home / ".local/state/ltfa").exists())

    def test_it_is_off_until_it_is_turned_on(self):
        self.assertEqual(sidemenu.install(), "")
        self.assertEqual((self.left(), self.calls), ([], []))
        self.off()

    def test_a_newer_version_leaves_it_on(self):
        sidemenu.install(True)
        sidemenu._remember("ready", "in Steam's quick access menu")
        sidemenu.files()[0].write_text("old")
        self.calls.clear()
        self.assertEqual(sidemenu.install(), "")
        self.assertEqual(sidemenu.files()[0].read_text(), sidemenu.unit())
        self.assertEqual(self.calls, ["daemon-reload", "reset-failed", "try-restart"])
        sidemenu.install(True)
        self.off()
        self.assertEqual(self.left(), [], "it still knows that the switch is ours")

    def test_a_switch_that_was_there_stays(self):
        self.switch.touch()
        self.assertNotIn("Restart Steam once.", sidemenu.install(True))
        self.off()
        self.assertEqual(self.left(), [".steam/steam/.cef-enable-remote-debugging"])
        self.assertIn("not made by LTFA", self.said[0])

    def test_our_switch_stays_while_decky_is_there(self):
        for place in ("plugin_loader.service", "homebrew/services/PluginLoader"):
            sidemenu.install(True)
            decky = self.home / place
            decky.parent.mkdir(parents=True, exist_ok=True)
            decky.touch()
            self.assertIn("Decky Loader uses it", sidemenu.warning())
            self.off()
            self.assertTrue(self.switch.exists())
            self.assertIn("Decky Loader uses it", self.said[0])
            decky.unlink()
            self.switch.unlink()
            self.assertNotIn("Decky", sidemenu.warning())

    def test_a_switch_that_somebody_made_anew_is_not_ours(self):
        sidemenu.install(True)
        os.utime(self.switch, (1, 1))               # Decky's installer touches it
        self.off()
        self.assertTrue(self.switch.exists())
        self.switch.unlink()
        sidemenu.install(True)
        self.switch.unlink()                        # Decky's uninstaller deletes it
        self.off()
        self.assertEqual((self.left(), self.said), ([], []))

    def test_what_fails_leaves_it_off(self):
        for self.fails in ("daemon-reload", "enable", "restart"):
            with self.assertRaises(collector.CollectorError):
                sidemenu.install(True)
            self.assertEqual(self.left(), [], self.fails)
        self.steam.rmdir()
        with self.assertRaises(sidemenu.SideMenuError) as raised:
            sidemenu.install(True)
        self.assertIn("Start Steam once", str(raised.exception))
        self.assertEqual(self.left(), [])

    def test_our_switch_is_not_forgotten_while_decky_keeps_it(self):
        sidemenu.install(True)
        decky = self.home / "plugin_loader.service"
        decky.touch()
        self.off()
        self.assertEqual(sidemenu.state()["state"], "off", "the port is Decky's now, and that was said")
        self.assertEqual(sidemenu.install(), "")
        decky.unlink()                              # by hand: its uninstaller would have deleted the switch
        self.assertIn("still open", sidemenu.state()["text"])
        self.assertIn("closes at Steam's next start", sidemenu.install(), "the next run of setup")
        self.assertEqual((self.left(), sidemenu.state()["state"]), ([], "off"))

    def test_a_switch_that_cannot_be_deleted_is_named_until_it_is_gone(self):
        sidemenu.install(True)
        real = Path.unlink

        def stuck(path, *more, **how):
            if path == self.switch:
                raise PermissionError(errno.EACCES, "Permission denied")
            real(path, *more, **how)
        with mock.patch.object(Path, "unlink", stuck):
            for _ in range(2):
                self.assertEqual(sidemenu.remove(self.said.append), [f"{self.switch} (Permission denied)"])
                self.assertFalse(sidemenu.is_on())
                self.assertEqual(sidemenu.state()["state"], "blocked", "one that the tray shows")
                self.assertIn("still open", sidemenu.state()["text"])
            with self.assertRaises(sidemenu.SideMenuError) as raised:
                sidemenu.install()
            self.assertIn(str(self.switch), str(raised.exception))
            self.fails = "enable"
            with self.assertRaises(sidemenu.SideMenuError) as raised:
                sidemenu.install(True)
            self.assertIn("made up", str(raised.exception))
            self.assertIn(str(self.switch), str(raised.exception))
        self.assertEqual(self.said, [])
        self.off()
        self.assertEqual((self.left(), self.said), ([], ["Steam's debugging port closes at Steam's next start."]))

    def test_our_switch_is_found_without_steams_link(self):
        """People delete ~/.steam when Steam makes trouble. Steam makes it anew when it starts, and would find the switch."""
        real = self.home / ".local/share/Steam"
        real.parent.mkdir(parents=True)
        self.steam.rename(real)
        other = self.home / "elsewhere"
        other.mkdir()
        for then in ("deleted", "another", "moved"):
            with self.subTest(then):
                self.steam.unlink(missing_ok=True)
                self.steam.symlink_to(real)
                sidemenu.install(True)
                self.steam.unlink()
                if then == "another":
                    self.steam.symlink_to(other)
                elif then == "moved":                   # Steam's folder itself, with the switch in it
                    real.rename(self.home / "new")
                    self.steam.symlink_to(self.home / "new")
                self.assertEqual(sidemenu.remove(self.said.append), [])
                self.assertEqual((self.left(), self.said), ([], ["Steam's debugging port closes at Steam's next start."]))
                self.said.clear()
        self.steam.unlink()
        self.steam.symlink_to(other)
        sidemenu.install(True)
        self.steam.unlink()
        self.steam.symlink_to(self.home / "new")
        sidemenu.install(True)
        self.assertEqual(list(other.iterdir()), [], "one that is no longer looked for is not forgotten")
        self.off()
        self.assertEqual(self.left(), [])

    def test_somebody_else_makes_the_switch_at_the_same_moment(self):
        real = sidemenu.write_file

        def slow(path, *more):
            if path == sidemenu._made_file():
                self.switch.write_text("theirs")
            return real(path, *more)
        with mock.patch.object(sidemenu, "write_file", slow):
            self.assertNotIn("Restart Steam once.", sidemenu.install(True))
        self.off()
        self.assertEqual(self.left(), [".steam/steam/.cef-enable-remote-debugging"])
        self.assertIn("not made by LTFA", self.said[0])

    def test_an_entry_that_could_not_be_taken_out_is_named(self):
        sidemenu.install(True)
        self.out = False
        self.off()
        self.assertIn("If LTFA is still in the quick access menu, restart Steam once.", self.said)
        self.off()
        self.assertEqual(self.said, [], "it was off already")

    def test_what_others_get_to_know(self):
        sidemenu.install(True)
        sidemenu._remember("ready", "in Steam's quick access menu")
        first = sidemenu.state()
        self.assertEqual((first["state"], first["text"]), ("ready", "in Steam's quick access menu"))
        sidemenu._remember("unsupported", "not supported by this Steam version")
        sidemenu._remember("waiting", "it is in Game Mode only")
        self.assertEqual(sidemenu.state()["state"], "unsupported", "Desktop Mode is where the tray shows it")
        sidemenu._remember("ready", "in Steam's quick access menu")
        sidemenu._remember("waiting", "it is in Game Mode only")
        self.assertEqual(sidemenu.state()["state"], "waiting")
        for text in ("", "[]", "{", '{"state": "odd", "text": "x", "at": 1}', '{"state": "ready", "text": 1, "at": 1}'):
            sidemenu._state_file().write_text(text)
            self.assertEqual(sidemenu.state()["text"], "starting", text)
        sidemenu.install(True)
        self.off()
        self.assertEqual((self.left(), sidemenu.state()["state"]), ([], "off"))

    def test_the_warning_says_what_it_means(self):
        for text in ("debugging port", "any program on this PC", "control Steam's interface", "act in Steam as you", "turn the side menu off and restart Steam"):
            self.assertIn(text, sidemenu.warning())


def one_step(what: str, how: str, number: int) -> int:
    """The process of EveryStep: turn it on or off, and at this step of it end, fail once, or fail from then on. Says how many steps there were."""
    home, seen, answer = os.environ["HOME"], [], {"problem": "", "left": [], "said": []}

    def hook(event, values):
        if not armed or event not in ("open", "os.link", "os.remove", "os.rename", "os.mkdir", "os.rmdir", "os.chmod", "ltfa.systemctl"):
            return
        if event != "ltfa.systemctl" and not any(str(v).startswith(home) for v in values):
            return
        seen.append(event)
        if how == "kill" and len(seen) == number:
            os._exit(9)
        if how == "fail" and len(seen) == number or how == "fails" and len(seen) >= number:
            raise OSError(errno.ENOSPC, "No space left on device")

    def systemctl(*arguments, check=True):
        nonlocal armed
        try:
            sys.audit("ltfa.systemctl")
        except OSError:
            if check:
                raise collector.CollectorError("made up") from None
            return ""
        was, armed = armed, False
        manage(Path(home), arguments[0])
        armed = was
        return ""
    armed = False
    sys.addaudithook(hook)
    with mock.patch.object(collector, "systemctl", systemctl), mock.patch.object(sidemenu, "take_out", lambda: True), \
            mock.patch.object(sidemenu, "DECKY_UNIT", Path(home) / "plugin_loader.service"):
        if what == "off":
            sidemenu.install(True)
            sidemenu._remember("ready", "in Steam's quick access menu")
        armed = True
        try:
            if what == "on":
                sidemenu.install(True)
            else:
                answer["left"] = sidemenu.remove(answer["said"].append)
        except Exception as error:
            answer["problem"] = f"{type(error).__name__}: {error}"
        armed = False
    print(json.dumps(answer | {"steps": len(seen)}))
    return 0


class EveryStep(Home):
    """A switch file that we made is never forgotten, and never left without saying so: with an end and a failure at every step."""

    def left(self):                                 # an end in the middle of write_file() leaves its new file, which nobody reads
        return [name for name in super().left() if not name.rpartition("/")[2].startswith((".sidemenu-switch.json.", ".sidemenu.json.", f".{sidemenu.UNIT}."))]

    def run_one(self, home, what, how, number, theirs):
        switch = home / ".steam/steam/.cef-enable-remote-debugging"
        switch.parent.mkdir(parents=True)
        if theirs:
            switch.write_text("theirs")
        done = subprocess.run([sys.executable, "-B", __file__, "--step", what, how, str(number)], env=os.environ | {"HOME": str(home)}, capture_output=True, text=True, timeout=60)
        self.assertIn(done.returncode, (0, 9) if how == "kill" else (0,), done.stderr)
        return json.loads(done.stdout) if done.stdout else None

    def every(self, what, check, theirs=False):
        """Each way to go wrong at each step, then check(how, what the process said), and then all that a person can do next: turn it off or on,
        or run setup again with the tick as it is."""
        steps = self.run_one(self.home / "count", what, "count", 0, theirs)["steps"]
        self.assertGreater(steps, 8)
        ways = [(how, number, then) for how in ("kill", "fail", "fails") for number in range(1, steps + 1) for then in ("off", "on", "as it is")]
        homes = [self.home / f"{how}-{number}-{then}" for how, number, then in ways]
        with ThreadPoolExecutor(os.cpu_count()) as pool:
            answers = list(pool.map(lambda home, way: self.run_one(home, what, way[0], way[1], theirs), homes, ways))
        for home, (how, number, then), answer in zip(homes, ways, answers):
            with self.subTest(f"{what}, {how} at step {number}, then {then}"), mock.patch.dict(os.environ, {"HOME": str(home)}):
                self.home, self.switch = home, home / ".steam/steam/.cef-enable-remote-debugging"
                self.calls.clear()
                check(how, answer)
                runs, link = home / "runs", sidemenu.files()[1]
                if sidemenu.state()["state"] == "ready":
                    self.assertTrue(runs.exists(), "nothing is ready without its service")
                if then == "as it is":
                    sidemenu.install()
                    if sidemenu.is_on():
                        self.assertTrue(link.exists() and runs.exists(), "on, with its service")
                    else:
                        self.assertFalse(link.exists() or self.switch.exists() and not theirs, "off, and nothing is left")
                if then == "on":
                    sidemenu.install(True)
                    self.assertTrue(sidemenu.is_on() and self.switch.exists())
                    self.assertEqual(self.calls[-2:], ["enable", "restart"])
                there, known = self.switch.exists(), sidemenu.is_on() or sidemenu._made_file().exists()
                self.off()
                self.assertEqual(self.left(), [".steam/steam/.cef-enable-remote-debugging"] if theirs else [])
                if theirs:
                    self.assertEqual(self.switch.read_text(), "theirs")
                    self.assertEqual(["not made by LTFA" in text for text in self.said], [True] if known else [])
                elif there:
                    self.assertEqual(self.said, ["Steam's debugging port closes at Steam's next start."])

    def says(self):
        """Whether a person who looks now gets to know that the port is open."""
        return sidemenu.is_on() or (sidemenu.state()["state"] == "blocked" and "still open" in sidemenu.state()["text"])

    def test_turning_it_on(self):
        def check(how, answer):
            if self.switch.exists():
                self.assertTrue(self.says())
            if how == "fail" and answer["problem"]:
                self.assertEqual(self.left(), [], "off as before")
            elif answer and not answer["problem"]:
                self.assertTrue(sidemenu.is_on() and self.switch.exists())
        self.every("on", check)

    def test_turning_it_off(self):
        def check(how, answer):
            if self.switch.exists():
                self.assertTrue(self.says())
                if answer:
                    self.assertTrue(answer["left"])
            elif answer:
                self.assertEqual(answer["said"], ["Steam's debugging port closes at Steam's next start."])
        self.every("off", check)

    def test_the_switch_of_somebody_else(self):
        def check(how, answer):
            self.assertEqual(self.switch.read_text(), "theirs")
            self.assertNotIn("still open", sidemenu.state()["text"])
        self.every("on", check, theirs=True)
        self.every("off", check, theirs=True)


class Port:
    """A server that answers as it is told: http, a function that gets the connection and the head of each request."""

    def __init__(self, test, answer):
        self.server = socket.create_server(("127.0.0.1", 0))
        self.port, self.answer, self.open = self.server.getsockname()[1], answer, []
        test.addCleanup(self.close)
        threading.Thread(target=self.serve, daemon=True).start()

    def serve(self):
        while True:
            try:
                connection, _ = self.server.accept()
            except OSError:
                return
            self.open.append(connection)
            threading.Thread(target=self.one, args=(connection,), daemon=True).start()

    def one(self, connection):
        head = b""
        try:
            while b"\r\n\r\n" not in head:
                if not (data := connection.recv(4096)):
                    return
                head += data
            self.answer(connection, head.decode())
        except OSError:
            pass

    def close(self):
        self.server.close()
        for one in self.open:
            one.close()


def listing(body: str, more: str = "") -> bytes:
    return f"HTTP/1.1 200 OK\r\nContent-Length: {len(body.encode())}\r\n{more}\r\n{body}".encode()


def welcome(head: str) -> bytes:
    key = next(line.split(": ")[1] for line in head.split("\r\n") if line.lower().startswith("sec-websocket-key"))
    accept = base64.b64encode(hashlib.sha1(f"{key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11".encode()).digest()).decode()
    return f"HTTP/1.1 101 WebSocket Protocol Handshake\r\nUpgrade: WebSocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {accept}\r\n\r\n".encode()


def frame(data, kind: int = 1, last: bool = True, size: int | None = None) -> bytes:
    data = data.encode() if isinstance(data, str) else data
    size = len(data) if size is None else size
    length = bytes([size]) if size < 126 else b"\x7e" + struct.pack(">H", size) if size < 65536 else b"\x7f" + struct.pack(">Q", size)
    return bytes([(0x80 if last else 0) | kind]) + length + data


PAGE = {"id": "ABC-1", "type": "page", "title": "SharedJSContext", "url": "https://steamloopback.host/routes/x"}


class Protocol(unittest.TestCase):
    """HTTP and WebSocket against a server that is broken or means harm."""

    def setUp(self):
        patch = mock.patch.object(sidemenu, "PATIENCE", 1)
        patch.start()
        self.addCleanup(patch.stop)

    def socket(self, *parts, pause=0.0):
        """A WebSocket whose server sends these after the welcome, and what it got is in self.heard."""
        self.heard = bytearray()

        def answer(connection, head):
            connection.sendall(welcome(head) + (parts[0] if parts and not pause else b""))
            for part in parts if pause else parts[1:]:
                time.sleep(pause)
                connection.sendall(part)
            while data := connection.recv(4096):
                self.heard += data
        one = WebSocket(Port(self, answer).port, "ABC-1")
        self.addCleanup(one.close)
        return one

    def read(self, one, count=1):
        found = list(one._messages())
        while len(found) < count:
            found += one.read()
        return found

    def test_pages(self):
        odd = [PAGE, 1, {"type": "page"}, PAGE | {"id": "../x"}, PAGE | {"id": "a b"}, PAGE | {"type": "iframe"}, PAGE | {"title": None}]
        heads = []
        port = Port(self, lambda c, head: (heads.append(head), c.sendall(listing(json.dumps(odd))))).port
        self.assertEqual(sidemenu.pages(port), [{k: PAGE[k] for k in ("id", "title", "url")}])
        self.assertTrue(heads[0].startswith(f"GET /json HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n"))
        self.assertNotIn("Origin", heads[0])
        self.assertEqual(sidemenu.pages(Port(self, lambda c, head: c.sendall(listing('{"a": 1}'))).port), [])

    def test_answers_that_are_none(self):
        for name, data in {"nothing": b"", "no HTTP": b"SSH-2.0-x\r\n\r\n", "no length": b"HTTP/1.1 200 OK\r\n\r\n[]", "an error": b"HTTP/1.1 500 X\r\nContent-Length: 2\r\n\r\n[]",
                           "elsewhere": b"HTTP/1.1 302 Found\r\nLocation: http://192.0.2.1/\r\nContent-Length: 0\r\n\r\n", "no JSON": listing("<html>"), "deep": listing("[" * 100000),
                           "a length that lies": b"HTTP/1.1 200 OK\r\nContent-Length: 50\r\n\r\n[]", "much too long": b"HTTP/1.1 200 OK\r\nContent-Length: 999999999\r\n\r\n",
                           "minus": b"HTTP/1.1 200 OK\r\nContent-Length: -1\r\n\r\n", "an endless head": b"HTTP/1.1 200 OK\r\n" + b"X: y\r\n" * 9000}.items():
            with self.subTest(name):
                began = time.monotonic()
                with self.assertRaises(Broken):
                    sidemenu.pages(Port(self, lambda c, head, data=data: (c.sendall(data), c.shutdown(socket.SHUT_WR))).port)
                self.assertLess(time.monotonic() - began, 3)

    def test_one_that_is_slow_is_given_up(self):
        def drip(connection, head):
            for _ in range(100):
                connection.sendall(b"H")
                time.sleep(0.1)
        began = time.monotonic()
        for answer in (drip, lambda c, head: time.sleep(5)):
            with self.assertRaises(Broken):
                sidemenu.pages(Port(self, answer).port)
        self.assertLess(time.monotonic() - began, 4, "the time is for all of it")
        with self.assertRaises(Broken):
            sidemenu.pages(free_port())

    def test_a_welcome_that_is_none(self):
        for change in (lambda w: w.replace(b"Accept: ", b"Accept: x"), lambda w: w.replace(b"101", b"200"), lambda w: w.replace(b"Upgrade: WebSocket", b"Upgrade: h2c"),
                       lambda w: b"HTTP/1.1 403 Forbidden\r\n\r\n"):
            with self.assertRaises(Broken):
                WebSocket(Port(self, lambda c, head, change=change: c.sendall(change(welcome(head)))).port, "ABC-1")

    def test_messages_of_every_size_and_in_pieces(self):
        for size in (0, 1, 125, 126, 65535, 65536, 300000):
            text = "\u00fc" * (size // 2) + "x" * (size % 2)
            self.assertEqual(self.read(self.socket(frame(text))), [text])
        whole = frame("one") + frame("tw", last=False) + frame("ping", 9) + frame("o", 0) + frame("three")
        self.assertEqual(self.read(self.socket(whole), 3), ["one", "two", "three"])
        drops = [whole[n:n + 1] for n in range(len(whole))]
        self.assertEqual(self.read(self.socket(*drops, pause=0.002), 3), ["one", "two", "three"])
        half = "\u00fc".encode()
        self.assertEqual(self.read(self.socket(frame(half[:1], last=False) + frame(half[1:], 0))), ["\u00fc"], "a letter in two frames")

    def test_what_we_send(self):
        for size in (0, 5, 125, 126, 65535, 65536):
            one, text = self.socket(frame("hi")), "y" * size
            one.send(text)
            want = 6 + size + (0 if size < 126 else 2 if size < 65536 else 8)
            until(lambda: len(self.heard) >= want)
            got_, begin = bytes(self.heard), want - size - 4
            self.assertEqual((len(got_), got_[0], got_[1] & 0x80), (want, 0x81, 0x80))
            mask = got_[begin:begin + 4]
            self.assertEqual(bytes(b ^ mask[n % 4] for n, b in enumerate(got_[begin + 4:])).decode(), text)

    def test_a_ping_is_answered(self):
        self.read(self.socket(frame("are you there", 9) + frame("x")))
        until(lambda: len(self.heard) >= 19)
        self.assertEqual(self.heard[0], 0x8a)

    def test_frames_that_are_not_allowed(self):
        for name, data in {"masked": b"\x81\x81abcdx", "an extension": b"\xc1\x01x", "binary": frame("x", 2), "unknown": frame("x", 3), "a rest without a beginning": frame("x", 0),
                           "two beginnings": frame("x", last=False) + frame("y"), "a long ping": frame("x" * 126, 9), "a ping in pieces": frame("x", 9, False), "no text": frame(b"\xff\xfe"),
                           "much too long": frame("x", size=1 << 40), "longer than anything": frame("x", size=(1 << 64) - 1), "the end": frame(b"\x03\xe8", 8),
                           "endless pieces": frame(b"x" * (1 << 20), last=False) + frame(b"x" * (1 << 20), 0, False) * 4}.items():
            with self.subTest(name):
                one = self.socket(data)
                with self.assertRaises(Broken) as caught:
                    for _ in range(200):
                        self.read(one)
                self.assertNotIn("no answer", str(caught.exception), "it is refused at once, and not waited for")
                self.assertLess(len(one._data), 6 << 20)


@unittest.skipUnless(os.name == "posix", "needs Linux")
class Owner(unittest.TestCase):
    """Whose port it is, with real processes."""

    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.home = Path(temporary.name).resolve()
        patch = mock.patch.dict(os.environ, {"HOME": str(self.home)})
        patch.start()
        self.addCleanup(patch.stop)
        self.steam = self.home / ".local/share/Steam"
        (self.steam / "ubuntu12_64").mkdir(parents=True)
        (self.home / ".steam").mkdir()
        (self.home / ".steam/steam").symlink_to(self.steam)

    def listen(self, program: Path, address="127.0.0.1", accept=False) -> int:
        program.parent.mkdir(parents=True, exist_ok=True)
        if not program.exists():
            shutil.copy(os.path.realpath(sys.executable), program)
        text = f"import socket, time; s = socket.create_server(({address!r}, 0)); print(s.getsockname()[1], flush=True)\n"
        text += "k = []\nwhile True: k.append(s.accept())" if accept else "time.sleep(60)"
        process = subprocess.Popen([program, "-c", text], stdout=subprocess.PIPE, text=True, env={"PYTHONHOME": sys.base_prefix, "LD_LIBRARY_PATH": os.environ.get("LD_LIBRARY_PATH", "")})
        self.addCleanup(lambda: (process.kill(), process.wait(10), process.stdout.close()))
        return int(process.stdout.readline())

    def test_steam(self):
        port = self.listen(self.steam / "ubuntu12_64/steamwebhelper", accept=True)
        who, process = sidemenu.owner(port)
        self.assertEqual(who, "steam")
        with socket.create_connection(("127.0.0.1", port)) as one:
            until(lambda: sidemenu._speaks_to(one, process))
            self.assertFalse(sidemenu._speaks_to(one, Path("/proc/self")))

    def test_others(self):
        self.assertEqual(sidemenu.owner(free_port()), ("nobody", None))
        for program in (self.home / "elsewhere/steamwebhelper", self.steam / "ubuntu12_64/other", self.home / ".local/share/Steam-not/steamwebhelper"):
            self.assertEqual(sidemenu.owner(self.listen(program)), ("other", None), program)
        with socket.create_server(("127.0.0.1", 0)) as own:
            port = own.getsockname()[1]
            self.assertEqual(sidemenu.owner(port)[0], "other")
            with mock.patch.object(os, "getuid", lambda: 4321):
                self.assertEqual(sidemenu.owner(port)[0], "account")

    def test_one_who_listens_for_ipv6_has_the_port_for_ipv4_too(self):
        for address, both, want in (("::", True, "other"), ("::ffff:127.0.0.1", True, "other"), ("::ffff:0.0.0.0", True, "other"), ("::", False, "nobody"), ("::1", False, "nobody")):
            port = free_port()                      # one that nobody has for IPv4
            with self.subTest(address, both=both), socket.create_server((address, port), family=socket.AF_INET6, dualstack_ipv6=both):
                self.assertEqual(sidemenu.owner(port), (want, None))
                with mock.patch.object(os, "getuid", lambda: 4321):
                    self.assertEqual(sidemenu.owner(port)[0], "account" if both else "nobody")
                if not both:                        # Steam can have its port beside that one
                    with socket.create_server(("127.0.0.1", port)):
                        self.assertEqual(sidemenu.owner(port)[0], "other")
        (self.home / "net").mkdir()
        (self.home / "net/tcp").write_text("one line\n")
        with mock.patch.object(sidemenu, "PROC", self.home):
            self.assertEqual(sidemenu.owner(8080), ("nobody", None), "a PC without IPv6")

    def test_what_cannot_be_known_counts_as_no(self):
        port = self.listen(self.steam / "ubuntu12_64/steamwebhelper")
        with mock.patch.object(os, "scandir", side_effect=PermissionError):
            self.assertEqual(sidemenu.owner(port), ("other", None))
        real = os.readlink

        def hidden(path, *more, **how):
            if str(path).startswith("/proc/"):
                raise PermissionError
            return real(path, *more, **how)
        with mock.patch.object(os, "readlink", hidden):
            self.assertEqual(sidemenu.owner(port), ("other", None))
        # Path.iterdir() has the one in older versions of Python, and the other in newer ones.
        with mock.patch.object(os, "scandir", side_effect=PermissionError), mock.patch.object(os, "listdir", side_effect=PermissionError):
            self.assertEqual(sidemenu.owner(port), ("other", None), "the list of processes")


@unittest.skipUnless(HAS_BUS, WHY)
class Answers(unittest.TestCase):
    """The connection to Steam's page when what comes from there is broken or means harm. Only the check of the port's owner is left out."""

    def setUp(self):
        self.told, self.heard, self.asked = [], [], []
        for patch in (mock.patch.multiple(sidemenu, WAIT=0.2, CHECK=0.5, SOON=0.1, SETTLE=0.4, ANSWER=1, PATIENCE=1),
                      mock.patch.object(sidemenu, "owner", lambda port: ("steam", Path("/proc/self"))), mock.patch.object(sidemenu, "_speaks_to", lambda *_: True),
                      mock.patch.object(sys, "stderr", open(os.devnull, "w"))):
            patch.start()
            self.addCleanup(patch.stop)
        self.addCleanup(sys.stderr.close)
        self.answers = {"Runtime.evaluate": {"result": {"type": "object", "objectId": "1"}}, "Runtime.addBinding": {}, "Runtime.removeBinding": {},
                        "look": {"state": "in", "game_mode": True}, "show": True, "remove": True}
        self.extra = {}                         # what comes after the answer to a method
        self.last = None
        self.addCleanup(self.finish)

    def answer(self, connection, head):
        if head.startswith("GET /json"):
            connection.sendall(listing(json.dumps([PAGE])))
            return
        connection.sendall(welcome(head))
        data = b""
        while True:
            while len(data) < 2 or len(data) < self.size(data):
                if not (got_ := connection.recv(65536)):
                    return
                data += got_
            size, begin = self.size(data), self.begin(data)
            mask, body, data = data[begin - 4:begin], data[begin:size], data[size:]
            if (text := bytes(b ^ mask[n % 4] for n, b in enumerate(body)))[:1] != b"{":
                continue
            message = json.loads(text)
            name = message["method"]
            if name == "Runtime.callFunctionOn":
                name = next(n for n in ("look", "show", "remove") if f"this.{n}(" in message["params"]["functionDeclaration"])
                self.asked.append((name, message["params"]["arguments"]))
                result = {"result": {"type": "object", "value": self.answers[name]}}
            else:
                self.asked.append((name, None))
                result = self.answers[name]
            if result is not None:
                connection.sendall(result if isinstance(result, bytes) else frame(json.dumps({"id": message["id"], "result": result})))
            if more := self.extra.pop(name, None):
                one = self.last                 # after the answer was read: what cannot be read takes the whole piece along
                until(lambda: not one or message["id"] not in one.asked)
                for one in more:
                    connection.sendall(one)

    @staticmethod
    def begin(data):
        return 6 + {126: 2, 127: 8}.get(data[1] & 0x7f, 0)

    def size(self, data):
        short = data[1] & 0x7f
        if len(data) < self.begin(data):
            return 1 << 40
        return self.begin(data) + (short if short < 126 else int.from_bytes(data[2:self.begin(data) - 4], "big"))

    def steam(self):
        self.finish()
        self.last = sidemenu.Steam(GLib, lambda *what: self.heard.append(what), self.tell, Port(self, self.answer).port)
        self.last.start()
        return self.last

    def finish(self):
        """The one before asks and tells nothing any more."""
        if one := self.last:
            one.ending, self.last = True, None
            one._lost("the test is over")
            if one.timer:
                GLib.source_remove(one.timer)

    def tell(self, *what):
        if self.told[-1:] != [what]:            # each look says it again
            self.told.append(what)

    def turn(self, what, seconds=8):
        end = time.monotonic() + seconds
        while not what():
            self.assertLess(time.monotonic(), end, f"{self.told} {self.heard} {self.asked}")
            GLib.MainContext.default().iteration(False)
            time.sleep(0.002)

    def rest(self, seconds=0.3):
        end = time.monotonic() + seconds
        self.turn(lambda: time.monotonic() > end)

    def says(self, *payloads):
        return [frame(json.dumps({"method": "Runtime.bindingCalled", "params": {"name": "ltfaSidemenu", "payload": p if isinstance(p, str) else json.dumps(p)}})) for p in payloads]

    def test_presses_are_checked(self):
        deep = "[" * 200
        self.extra["look"] = self.says({"do": "open"}, {"do": "press", "id": "pause"}, {"do": "press", "id": "Pause; rm"}, {"do": "press", "id": ["pause"]}, {"do": "press"},
                                       {"do": "press", "id": "x" * 31}, {"do": "run", "id": "pause"}, "", "1", "null", "nonsense", deep, {"do": "press", "id": "pause", "more": "x" * 400},
                                       {"do": {"a": 1}}, {"do": "close"}) + [
            frame(json.dumps({"method": "Runtime.bindingCalled", "params": {"name": "other", "payload": '{"do": "open"}'}})), frame(json.dumps({"method": "Runtime.bindingCalled", "params": 1})),
            frame(json.dumps({"method": "Runtime.bindingCalled", "params": {"name": "ltfaSidemenu", "payload": {"do": "open"}}})), frame(json.dumps({"id": 77, "result": {}})),
            frame(json.dumps({"id": True})), frame(json.dumps({"id": [1]}))]
        one = self.steam()
        self.turn(lambda: self.told == [("ready", "in Steam's quick access menu")])
        self.rest()
        self.assertEqual(self.heard, [("open", ""), ("press", "pause"), ("close", "")])
        self.assertTrue(one.connection)

    def test_too_many_messages_end_the_connection(self):
        self.extra["look"] = self.says(*[{"do": "press", "id": "pause"}] * 500)
        one = self.steam()
        self.turn(lambda: any(t[0] == "waiting" for t in self.told))
        self.assertIsNone(one.connection)
        self.assertLessEqual(self.heard.count(("press", "pause")), 60)

    def test_what_cannot_be_used_ends_the_connection(self):
        for bad in (frame("no JSON"), frame("[1]"), frame("[" * 100000), frame(b"\xff"), b"\xff\xff" + b"\xff" * 20, frame("", 8)):
            self.told.clear()
            self.answers["look"], self.extra["look"] = {"state": "in"}, [bad]
            self.steam()
            self.turn(lambda: [t[0] for t in self.told][:3] == ["ready", "waiting", "ready"])      # and it comes back

    def test_without_an_answer_it_is_given_up(self):
        for silent in ("Runtime.evaluate", "Runtime.addBinding"):
            kept, self.answers[silent] = self.answers[silent], None
            self.told.clear()
            self.steam()
            self.turn(lambda: ("waiting", "Steam is not running") in self.told)
            self.answers[silent] = kept
            self.turn(lambda: self.told[-1][0] == "ready")

    def test_answers_of_another_shape(self):
        for name, bad in (("Runtime.evaluate", {"result": 1}), ("Runtime.evaluate", {"result": {"objectId": 5}}), ("Runtime.evaluate", {"exceptionDetails": {}, "result": {"objectId": "1"}}),
                          ("look", None), ("look", [1]), ("look", "in"), ("look", {"state": {"in": 1}, "game_mode": True})):
            kept, self.answers[name] = self.answers[name], bad
            self.told.clear()
            one = self.steam()
            self.turn(lambda: "look" in [n for n, _ in self.asked] or self.told)
            self.rest(1)
            self.assertNotIn("ready", [t[0] for t in self.told], bad)
            self.assertTrue(one.connection, bad)
            self.answers[name] = kept

    def test_not_supported_only_after_a_while_in_game_mode(self):
        self.answers["look"] = {"state": "none", "game_mode": False}
        limit = mock.patch.object(sidemenu, "SETTLE", 1)
        limit.start()
        self.addCleanup(limit.stop)
        self.steam()
        self.rest(1.5)
        self.assertEqual({t[0] for t in self.told}, {"waiting"}, "Desktop Mode")
        self.answers["look"] = {"state": "unfit", "why": "no bar of icons", "game_mode": True}
        began = time.monotonic()
        self.turn(lambda: self.told[-1] == ("unsupported", "not supported by this Steam version"))
        self.assertGreater(time.monotonic() - began, 0.5)       # from the last look in Desktop Mode, which is less than WAIT and its answer ago
        self.answers["look"] = {"state": "in"}
        self.turn(lambda: self.told[-1][0] == "ready")

    def test_values_are_never_part_of_a_program(self):
        one, seen = self.steam(), []
        self.turn(lambda: self.told)
        evil = {"head": "');alert(1);//\u2028`${1}", "__proto__": {"x": 1}}
        one.show(evil, seen.append)
        self.turn(lambda: seen)
        self.assertEqual((seen, self.asked[-1]), ([True], ("show", [{"value": evil}])))

    def test_the_end(self):
        one, done = self.steam(), []
        self.turn(lambda: self.told)
        one.stop(lambda: done.append(1))
        self.turn(lambda: done)
        self.assertEqual([n for n, _ in self.asked][-2:], ["remove", "Runtime.removeBinding"])
        self.answers["remove"] = None
        silent = self.steam()
        self.told.clear()
        self.turn(lambda: self.told)
        done.clear()
        self.answers["Runtime.removeBinding"] = None
        began = time.monotonic()
        silent.stop(lambda: done.append(1))
        self.turn(lambda: done)
        self.assertLess(time.monotonic() - began, 4)

    def test_why_it_waits(self):
        for who, switch, runs, want in (("account", True, True, "blocked"), ("other", True, True, "blocked"), ("nobody", True, False, "waiting"), ("nobody", True, True, "restart"),
                                        ("nobody", False, True, "restart")):
            with mock.patch.object(sidemenu, "owner", lambda port, who=who: (who, None)), mock.patch.object(sidemenu, "_steam_runs", lambda runs=runs: runs), \
                    mock.patch.object(sidemenu, "_switch", lambda switch=switch: Path("/proc/self" if switch else "/nowhere")):
                self.told.clear()
                self.steam()
                self.turn(lambda: self.told and self.told[-1][0] == want)
                if want == "restart":
                    self.assertEqual(self.told[0], ("waiting", "Steam is starting"))
                    self.assertIn("restart Steam once" if switch else "off and on again", self.told[-1][1])
                self.finish()
        self.assertEqual(self.asked, [], "nothing was sent to anybody")

    def test_another_end_of_the_connection_gets_nothing(self):
        with mock.patch.object(sidemenu, "_speaks_to", lambda *_: False):
            self.steam()
            self.turn(lambda: self.told)
            self.rest()
        self.assertEqual((self.told[0][0], self.asked), ("blocked", []))


@unittest.skipUnless(HAS_BROWSER, WHY_BROWSER)
class InSteam(unittest.TestCase):
    """The service, the real script, the real protocol and the real React."""

    def setUp(self):
        self.bus = Bus(self, modules=True)
        self.home = self.bus.folder
        self.port = free_port()
        self.steam = FakeSteam(self.home, self.port)
        self.addCleanup(self.steam.close)
        self.service = None
        self.answer = 10                                        # seconds that the service waits for one

    def serve(self):
        self.journal = open(self.home / "sidemenu-journal", "ab")
        self.service = subprocess.Popen([sys.executable, "-B", __file__, "--service", str(self.port)], env=self.bus.env | {"LTFA_TEST_SECOND": str(SECOND), "LTFA_TEST_ANSWER": str(self.answer)},
                                        stdout=self.journal, stderr=self.journal)
        self.addCleanup(self.end)

    def end(self, number=signal.SIGTERM):
        if self.service:
            self.service.send_signal(number)
            self.assertIn(self.service.wait(10), (0, -number))
            self.service = None
            self.journal.close()

    def said(self):
        return (self.home / "sidemenu-journal").read_text()

    def forget(self):
        with mock.patch.dict(os.environ, self.bus.env):
            sidemenu._state_file().unlink()

    def state(self):
        return self.told().get("state")

    def told(self):
        with mock.patch.dict(os.environ, self.bus.env):
            return sidemenu._read(sidemenu._state_file())

    def ready(self, query="", decky=False, state="ready"):
        """Game Mode with the entry in it, and our tab open."""
        s = self.steam.start(query)
        s.ask("standIn.gameMode()")
        until(lambda: s.ask("standIn.bars"))
        if decky:
            s.ask("standIn.decky()")
        self.serve()
        until(lambda: self.state() == state, says=self.said)
        return s

    def opened(self, query="", state="ready"):
        s = self.ready(query, state=state)
        s.ask("standIn.open()")
        s.ask("standIn.choose(998)")
        self.shows("Collector: healthy - running")
        return s

    def shows(self, *texts, seconds=15):
        def there():
            shown = self.steam.ask("standIn.shown()")
            return all(text in shown for text in texts)
        until(there, seconds, lambda: f"{texts} not in {self.steam.ask('[standIn.shown(), standIn.entries(), standIn.errors]')}\n{self.said()}")

    def press(self, *buttons):
        """On the controller. Returns what has the focus then."""
        for button in buttons:
            at = self.steam.ask(f"standIn.controller.press({json.dumps(button)})")
        return at

    def go_to(self, text):
        self.press("right")
        for _ in range(20):
            if text in self.steam.ask("standIn.controller.at?.textContent ?? ''"):
                return
            self.press("down")
        raise AssertionError(f"{text}: a controller does not get there; {self.steam.ask('standIn.shown()')}")

    def choose(self, text):
        until(lambda: text in self.steam.ask("standIn.shown()"), says=lambda: f"no {text} in {self.steam.ask('standIn.shown()')}")
        self.go_to(text)
        self.press("A")

    def reopened(self):
        """Close the menu and open it again, as people do. Whether our entry is in it."""
        self.steam.ask("standIn.close()")
        time.sleep(0.3)
        self.steam.ask("standIn.open()")
        return self.count() == 1

    def count(self):
        """How many of the entries are ours."""
        return sum(e.startswith("998") for e in self.steam.ask("standIn.entries()"))

    def watch(self):
        """Every call that the control service gets from now on."""
        file = self.home / "monitor"
        with open(file, "wb") as out:
            watcher = subprocess.Popen(["dbus-monitor", "--address", self.bus.env["DBUS_SESSION_BUS_ADDRESS"],
                                        f"type='method_call',interface='{sidemenu.CONTROL}'"], stdout=out, stderr=out)
        self.addCleanup(lambda: (watcher.kill(), watcher.wait(10)))
        until(lambda: file.stat().st_size)
        return lambda: [line.rsplit("member=", 1)[1] for line in file.read_text().splitlines() if "member=" in line and sidemenu.CONTROL in line]


class Menu(InSteam):
    """What a person sees and does."""

    def test_the_entry_beside_deckys_and_the_values(self):
        s = self.ready(decky=True)
        self.assertEqual(s.ask("standIn.entries()"), [], "the menu is closed")
        s.ask("standIn.open()")
        entries = s.ask("standIn.entries()")
        self.assertEqual((entries[:7], sorted(entries[7:])), (["1", "0", "3", "4*", "5", "7", "6"], ["998", "999"]))
        for key in ("999", "5", "998", "4", "998"):
            s.ask(f"standIn.choose({key})")
            self.assertIn(f"{key}*", s.ask("standIn.entries()"))
        self.shows("Game", "100\nFPS", "55 °C\nGPU", "InfluxDB: healthy - writing", "Pause collection", "Start benchmark...", "Export diagnostics", "Check for updates")
        self.assertEqual(s.ask("standIn.errors"), [])
        menu = s.menu()
        if pictures := os.environ.get("LTFA_TEST_PICTURES"):
            menu.picture(Path(pictures) / "menu.png")
        self.assertEqual(menu.ask("document.querySelectorAll('.ltfa').length"), 1)

    def test_nothing_is_asked_while_it_is_closed_or_another_tab_is_open(self, query=""):
        calls = self.watch()
        s = self.ready(query)
        s.ask("standIn.open()")
        time.sleep(3 * SECOND)
        self.assertEqual(calls(), [])
        s.ask("standIn.choose(998)")
        until(lambda: calls().count("Live") >= 2)
        for leave, back in (("standIn.close()", "standIn.open()"), ("standIn.choose(5)", "standIn.choose(998)")):
            s.ask(leave)
            time.sleep(0.5)
            before = calls()
            time.sleep(3 * SECOND)
            self.assertEqual(calls(), before)
            self.assertIn("Live", before)
            s.ask(back)
            until(lambda: len(calls()) >= len(before) + 2)
        self.assertEqual(set(calls()), {"Status", "Live"})

    def test_that_also_without_steam_saying_whether_the_menu_is_open(self):
        self.test_nothing_is_asked_while_it_is_closed_or_another_tab_is_open("noprop")

    def test_a_controller(self):
        s = self.ready()
        s.ask("standIn.open()")
        self.press("left", *["down"] * 7)
        self.assertIn("998*", s.ask("standIn.entries()"), "Steam opens a tab when it gets the focus")
        self.shows("Pause collection", "Collector: healthy")        # with the state: a button that is then on is drawn anew, without the stand-in's mark of the focus
        self.assertEqual(self.press("right"), "Pause collection")
        if pictures := os.environ.get("LTFA_TEST_PICTURES"):
            s.menu().picture(Path(pictures) / "controller.png")
        self.assertEqual(s.menu().ask("getComputedStyle(document.querySelector('.ltfa-focus')).backgroundColor"), "rgb(255, 255, 255)")
        self.press("A")
        self.shows("Collector: paused", "Resume collection", "Start benchmark... (resume collection first)")
        self.assertEqual(s.ask("standIn.controller.at.isConnected"), True, "the focus stays")
        self.choose("Resume collection")
        self.shows("Collector: healthy")
        self.choose("Rescan hardware...")
        self.shows("Rescan now", "Scans this PC's hardware again")
        self.press("B")
        until(lambda: "Rescan now" not in s.ask("standIn.shown()"))
        s.ask("window.heard = 0; standIn.menu.document.addEventListener('vgp_oncancel', () => { window.heard += 1; })")
        self.press("B")
        self.assertEqual(s.ask("window.heard"), 1, "with nothing unfolded B is Steam's, which closes the menu")
        self.choose("Rescan hardware...")
        self.choose("Rescan now")
        self.shows("The hardware was read again")

    def test_a_benchmark_and_an_export(self):
        calls = self.watch()
        s = self.opened()
        self.choose("Start benchmark...")
        self.shows("Game: detect automatically", "Length: 2 minutes", "Begins: in 10 seconds")
        self.choose("Game: detect")
        self.shows("Game: Game")
        self.choose("Begins: in 10 seconds")
        for now in ("in 30 seconds", "in a minute"):
            self.choose(f"Begins: {now}")
        self.shows("Begins: at once")
        if pictures := os.environ.get("LTFA_TEST_PICTURES"):
            s.menu().picture(Path(pictures) / "benchmark.png")
        self.choose("Start")                        # the first one with it in its text is the one that unfolds
        until(lambda: "Begins" not in s.ask("standIn.shown()"))
        self.choose("Start benchmark...")
        self.go_to("Begins")
        self.press("down", "A")
        self.shows("Stop benchmark: Game", "Cancel benchmark")
        self.choose("Stop benchmark")
        self.shows("completed: Game - 100 fps average", "Change the game of the last benchmark...")
        self.choose("Change the game")
        self.choose("Launcher: 30 FPS")
        self.shows("completed: 1 - 30 fps average (Launcher)")
        self.choose("Export diagnostics")
        self.shows("Look through it before you publish it", "Last 24 hours")
        if pictures := os.environ.get("LTFA_TEST_PICTURES"):
            s.menu().picture(Path(pictures) / "export.png")
        self.choose("Last hour")
        self.shows("3600-shareable.zip")
        self.choose("Check for updates")
        self.shows("Cannot reach GitHub")
        self.assertEqual(set(calls()) - {"Status", "Live"}, {"StartBenchmark", "StopBenchmark", "ChooseGame", "Export", "CheckForUpdates"})

    def test_actions_are_limited_in_number_and_presses_are_not_taken_on_trust(self):
        calls = self.watch()
        s = self.opened()
        for name in ("resume", "start", "export-1800", "nothing", "__init__"):       # nothing that is on the panel now
            s.ask(f"ltfaSidemenu(JSON.stringify({{do: 'press', id: '{name}'}}))")
        for _ in range(20):
            s.ask("ltfaSidemenu(JSON.stringify({do: 'press', id: 'update'}))")
            time.sleep(0.2)
        self.shows("That was a lot at once")
        self.assertEqual(set(calls()), {"Status", "Live", "CheckForUpdates"})
        self.assertLessEqual(calls().count("CheckForUpdates"), 12)

    def test_names_are_text(self):
        evil = "<img src=x onerror=alert(1)>'\"`${1}\u2028</script>"
        status = got()
        status["missing"] = [{"what": evil, "why": "__proto__"}]
        self.bus.set_status(status)
        s = self.opened()
        self.shows("<img src=x onerror=alert(1)>'\"`${1}", "__proto__")
        self.assertEqual(s.menu().ask("document.querySelectorAll('.ltfa img, .ltfa script').length"), 0)


class Changes(InSteam):
    """Steam ends, starts, and builds its interface anew."""

    def test_the_list_is_made_anew(self):
        s = self.opened()
        for _ in range(3):
            s.ask("standIn.otherTabs()")
            self.assertIn("998*", s.ask("standIn.entries()"), "it stays, and stays open")
        self.shows("Collector: healthy")
        self.assertEqual(self.count(), 1)

    def test_the_menu_is_built_anew(self):
        s = self.opened()
        for number in (3, 4):
            s.ask("standIn.gameMode()")
            s.menu(number)
            until(self.reopened, says=self.said)
            self.shows("Collector: healthy")

    def test_the_page_is_loaded_anew(self):
        s = self.opened()
        old = s.ask("window.old = 1; location.reload()")
        until(lambda: s.ask("typeof standIn === 'object' && !window.old"))
        self.assertIsNone(old)
        s.ask("standIn.gameMode()")
        until(self.reopened, says=lambda: f"{s.ask('[standIn.entries(), standIn.errors, standIn.untouched(), standIn.bars]')} {self.state()} {self.said()}")
        s.ask("standIn.choose(998)")
        self.shows("Collector: healthy")

    def test_steam_ends_and_comes_back(self):
        self.opened()
        self.steam.stop()
        until(lambda: self.state() == "waiting", says=self.said)
        s = self.steam.start()
        time.sleep(3 * SECOND)
        self.assertEqual(self.state(), "waiting", "Steam is there, in Desktop Mode")
        s.ask("standIn.gameMode()")
        until(lambda: self.state() == "ready", says=self.said)
        s.ask("standIn.choose(998)")
        self.shows("Collector: healthy")
        s.ask("standIn.desktopMode()")
        until(lambda: self.state() == "waiting", says=self.said)

    def test_the_service_ends_and_takes_its_entry_along(self):
        s = self.opened()
        s.ask("window.types = 1")
        self.end()
        self.assertEqual(self.count(), 0)
        self.assertEqual(s.ask("standIn.shown()").split("\n")[0], "Quick Settings", "the menu goes on with Steam's own")
        self.assertTrue(s.ask("standIn.untouched()"))
        s.ask("standIn.otherTabs()")
        s.ask("standIn.choose(5)")
        self.assertEqual(self.count(), 0)
        self.assertEqual(s.ask("standIn.errors"), [])
        self.serve()
        until(self.reopened, says=self.said)

    def test_the_service_ends_while_the_menu_is_closed(self):
        s = self.ready()
        self.end()
        s.ask("standIn.open()")
        self.assertEqual(self.count(), 0)
        self.assertTrue(s.ask("standIn.untouched()"))

    def test_the_service_starts_again_while_another_tab_is_open(self):
        s = self.ready()
        s.ask("standIn.open()")
        self.assertEqual(s.ask("standIn.entries()"), ["1", "0", "3", "4*", "5", "7", "6", "998"])
        self.end()
        self.assertEqual(self.count(), 0, "gone at once, although Steam has no reason to draw its menu")
        self.forget()
        self.serve()
        until(lambda: self.state() == "ready", says=self.said)      # before the menu is drawn without our entry
        until(self.reopened, says=self.said)

    def test_the_service_is_killed(self):
        s = self.opened()
        self.end(signal.SIGKILL)
        self.go_to("Pause collection")
        self.press("A")
        self.shows("LTFA's side menu service does not answer")
        self.assertEqual(s.ask("standIn.errors"), [])
        self.forget()
        self.serve()
        until(lambda: self.state() == "ready", says=self.said)
        until(self.reopened, says=self.said)
        s.ask("standIn.choose(998)")
        self.shows("Collector: healthy")
        self.assertEqual(self.count(), 1)
        self.assertEqual(s.menu().ask("document.querySelectorAll('.ltfa').length"), 1)

    def test_the_service_ends_while_it_has_no_connection(self):
        """Turning it off takes the entry away, whatever the service was waiting for."""
        self.answer = 2
        s = self.ready()
        s.ask("standIn.open()")

        def busy():
            s.ask("ltfaSidemenu(JSON.stringify({ do: 'look' }))")
            s.page.socket.send(json.dumps({"id": 0, "method": "Runtime.evaluate", "params": {"expression": "{ const end = Date.now() + 5000; while (Date.now() < end); }"}}))
            until(lambda: "no answer in time" in self.said(), says=self.said)

        def broken():
            s.ask("window[Symbol.for('ltfa.sidemenu')].look = () => { window.threw = 1; throw new Error('made up'); }")
            until(lambda: s.ask("window.threw"))

        def flooded():
            s.ask("for (let n = 0; n < 70; n += 1) ltfaSidemenu('{}')")
            until(lambda: "too many messages" in self.said(), says=self.said)
        for what in (flooded, busy, broken):
            with self.subTest(what.__name__):
                until(self.reopened, says=self.said)
                what()
                self.end()
                self.assertEqual(self.count(), 0)
                self.assertTrue(s.ask("standIn.untouched()"))
                self.assertFalse(self.reopened())
                self.forget()
                self.serve()
                until(lambda: self.state() == "ready", says=self.said)

    def test_the_entry_of_a_service_that_was_killed_is_taken_out(self):
        s = self.opened()
        self.end(signal.SIGKILL)
        self.assertEqual(self.count(), 1)
        with mock.patch.dict(os.environ, self.bus.env):
            self.assertTrue(sidemenu.take_out(self.port))
            self.assertEqual(self.count(), 0)
            self.assertTrue(s.ask("standIn.untouched()"))
            self.assertTrue(sidemenu.take_out(self.port), "nothing of ours is in it")
            s.page.socket.send(json.dumps({"id": 0, "method": "Runtime.evaluate", "params": {"expression": "{ const end = Date.now() + 5000; while (Date.now() < end); }"}}))
            began = time.monotonic()
            self.assertFalse(sidemenu.take_out(self.port), "not known")
            self.assertLess(time.monotonic() - began, 4)
            self.assertTrue(sidemenu.take_out(free_port()), "no Steam")
            with mock.patch.object(sidemenu, "_speaks_to", lambda *_: False):
                self.assertFalse(sidemenu.take_out(self.port))

    def test_the_script_fails_once(self):
        """The service makes a new one, and hears of a press again."""
        s = self.ready()
        s.ask("standIn.open()")
        for what in ("{ const ours = window[Symbol.for('ltfa.sidemenu')], look = ours.look; ours.look = () => { ours.look = look; window.threw = 1; throw new Error('made up'); }; }",
                     "delete window.ltfaSidemenu; window.threw = 1"):
            s.ask("window.threw = 0; standIn.choose(4)")
            s.ask(what)
            until(lambda: s.ask("window.threw"))
            until(lambda: s.ask("typeof window.ltfaSidemenu === 'function'"), says=self.said)
            until(self.reopened, says=self.said)
            s.ask("standIn.choose(998)")
            self.shows("Collector: healthy")
            self.choose("Rescan hardware...")
            self.shows("Rescan now")
            self.press("B")
            self.assertEqual(s.ask("standIn.errors"), [])
        self.assertEqual(self.state(), "ready")

    def test_two_services(self):
        self.ready()
        second = subprocess.run([sys.executable, "-B", __file__, "--service", str(self.port)], env=self.bus.env, capture_output=True, text=True, timeout=20)
        self.assertIn("runs already", second.stderr)


class OtherSteams(InSteam):
    """Steam changed. What does not fit is left alone, and its menu works in any case."""

    def unsupported(self, query):
        s = self.steam.start(query)
        s.ask("standIn.gameMode()")
        s.ask("standIn.open()")
        self.serve()
        # Steam draws it only when something in it changes, and the entry may be put in after that
        until(lambda: self.reopened() is not None and self.state() == "unsupported", says=lambda: f"{s.ask('[standIn.entries(), standIn.errors, standIn.untouched()]')} {self.state()} {self.said()}")
        return s

    def test_nothing_is_changed_when_it_does_not_fit(self):
        for query in ("renamed", "other"):
            with self.subTest(query):
                s = self.unsupported(query)
                self.assertTrue(s.ask("standIn.untouched()"))
                self.assertEqual(s.ask("standIn.errors"), [])
                self.steam.stop()
                time.sleep(2 * SECOND)
                self.assertEqual(self.state(), "unsupported", "the tray reads it in Desktop Mode")
                self.end()
                self.forget()

    def test_a_menu_that_cannot_draw_our_tab(self):
        s = self.unsupported("strict")
        self.assertEqual(s.ask("standIn.errors"), [], "Steam's own error page never came")
        for key in (4, 5):
            s.ask(f"standIn.choose({key})")
            self.assertEqual(s.ask("standIn.entries()"), [f"{k}{'*' if k == key else ''}" for k in (1, 0, 3, 4, 5, 7, 6)])
        self.assertIn("Performance, first", s.ask("standIn.shown()"))

    def test_without_what_is_only_nice_to_have(self):
        for query in ("nostore", "frozen", "plain", "picky", "pickier", "late"):
            with self.subTest(query):
                s = self.opened(query, "unsupported" if query == "plain" else "ready")
                self.assertEqual(s.ask("standIn.errors"), [])
                self.assertEqual(s.menu().ask("document.querySelectorAll('button.ltfa-button').length > 0"), query in ("plain", "picky", "pickier"))
                s.menu().ask("[...document.querySelectorAll('.ltfa-button')].find((e) => e.textContent.startsWith('Rescan')).click()")
                self.shows("Rescan now")
                s.ask("standIn.otherTabs()")
                s.ask("standIn.choose(5)")                          # without the store nobody knows which tab was open before
                s.ask("standIn.choose(998)")
                self.shows("Collector: healthy")
                self.end()
                self.steam.stop()
                self.forget()

    def test_buttons_that_the_controller_does_not_reach_are_named(self):
        for query in ("plain", "picky", "pickier", ""):
            with self.subTest(query):
                s = self.opened(query, "unsupported" if query == "plain" else "ready")
                places = [self.press("right"), *(self.press("down") for _ in range(6))]
                reached = any("Pause collection" in place for place in places)
                self.assertEqual(reached, not query, places)
                if reached:
                    time.sleep(3 * SECOND)
                    self.assertEqual(self.state(), "ready")
                    self.assertNotIn("does not reach", s.ask("standIn.shown()"))
                else:
                    until(lambda: self.told().get("text") == sidemenu.NO_CONTROLLER, says=self.said)
                    self.assertEqual(self.state(), "unsupported", "one that the tray shows")
                    s.ask("standIn.choose(998)")
                    self.shows("The controller does not reach its buttons in this Steam version; touch and a mouse do.")
                self.end()
                self.steam.stop()
                self.forget()

    def test_a_menu_that_fails_once_our_tab_is_open(self):
        for query in ("shy", "shypage", "shy&frozen", "shypage&nostore", "shypage&picky"):
            with self.subTest(query):
                s = self.ready(query)
                s.ask("standIn.open()")
                for _ in range(4):
                    s.ask("standIn.choose(998)")
                    time.sleep(0.2)
                    self.assertEqual(s.ask("standIn.errors"), [], "Steam's own error page never came")
                    self.assertIn(", first", s.ask("standIn.shown()"), "a page of Steam's own is open")
                    s.ask("standIn.choose(5)")                      # without the store nobody can tell Steam that ours is not open
                until(lambda: self.state() == "unsupported", says=self.said)
                self.assertEqual(self.count(), 0, "it is given up")
                for key in (4, 5):
                    s.ask(f"standIn.choose({key})")
                    self.assertEqual(s.ask("standIn.entries()"), [f"{k}{'*' if k == key else ''}" for k in (1, 0, 3, 4, 5, 7, 6)])
                self.end()
                self.steam.stop()
                self.forget()


class LiveSteps(unittest.TestCase):
    """What live_sidemenu.py does with what comes at a bad moment. By a clock of its own, and without Steam."""

    def setUp(self):
        self.now = 100.0
        self.signals = []
        glib = mock.Mock(unix_signal_add=lambda _, number, what: self.signals.append(what))
        for patch in (mock.patch.object(live_sidemenu, "Steam", lambda *_: mock.Mock(ending=False, kind="vgp_onok", looked={})),
                      mock.patch.object(live_sidemenu.time, "monotonic", lambda: self.now), mock.patch.object(live_sidemenu, "say")):
            patch.start()
            self.addCleanup(patch.stop)
        self.live = live_sidemenu.Live(glib, 1, 300, 25)
        self.live.open_window = self.opened = mock.Mock()

    def test_a_button_that_is_pressed_twice(self):
        """The second press is meant for the button before, which had the same place."""
        self.live.at = [name for name, *_ in self.live.STEPS].index("game")
        self.live.heard("press", "game")
        self.now += 0.5
        self.live.heard("press", "open")
        self.opened.assert_not_called()
        self.now += 1.5
        self.live.heard("press", "open")
        self.opened.assert_called_once_with("window")

    def test_a_button_that_is_pressed_again_and_again(self):
        """Nobody gets stuck: what does not count does not begin the second anew."""
        self.live.at = [name for name, *_ in self.live.STEPS].index("game")
        self.live.heard("press", "game")
        for _ in range(3):
            self.now += 0.4
            self.live.heard("press", "open")
        self.opened.assert_called_once_with("window")

    def test_somebody_quick_who_did_something_else_in_between(self):
        """Then the next press is not the second half of the one before."""
        self.live.at = [name for name, *_ in self.live.STEPS].index("B")
        for what, name in (("press", "here"), ("press", "back"), ("close", ""), ("open", ""), ("press", "game")):
            self.now += 0.1
            self.live.heard(what, name)
        self.assertEqual(self.live.STEPS[self.live.at][0], "window")

    def test_ctrl_c_twice(self):
        """The handler stays: without one, the second ends the program before the entry is taken out."""
        steam = self.live.steam
        steam.stop.side_effect = lambda then: setattr(steam, "ending", True)
        self.live.run(9)
        self.assertEqual([handler() for handler in self.signals * 2], [True] * 6)
        steam.stop.assert_called_once()


class LiveCheck(InSteam):
    """live_sidemenu.py, which a person plays once on a real SteamOS PC: whoever that is, its report has every step and both windows."""

    @classmethod
    def setUpClass(cls):
        super().setUpClass()
        cls.display = os.environ.get("LTFA_TEST_DISPLAY", "")
        if not cls.display and not shutil.which("Xvfb"):
            raise unittest.SkipTest("needs Xvfb (xvfb)")
        for _ in range(0 if cls.display else 10):               # two that start at the same time can choose the same number, and one of them ends
            out, into = os.pipe()
            process = subprocess.Popen(["Xvfb", "-displayfd", str(into), "-screen", "0", "1280x800x24"], pass_fds=[into], stderr=subprocess.DEVNULL)
            cls.addClassCleanup(lambda one=process: (one.terminate(), one.wait(10)))
            os.close(into)
            with open(out) as told:
                number = told.readline()                        # the whole line: it ends when nobody reads its end
            if number.endswith("\n"):
                cls.display = f":{number.strip()}"
                break

    def setUp(self):
        super().setUp()
        screen = subprocess.Popen(["sleep", "300"], env={"PATH": "/usr/bin:/bin", "DISPLAY": self.display})       # Steam's own process, which knows the screen
        self.addCleanup(lambda: (screen.kill(), screen.wait(10)))
        (self.home / ".steam/steam.pid").write_text(str(screen.pid))
        self.steam.start().ask("standIn.gameMode()")
        until(lambda: self.steam.ask("standIn.bars"))

    def begin(self, *options, into=None):
        """Start it as over SSH: without a screen. into: what gets its output, instead of a file."""
        self.out = self.home / "live"
        self.out.touch()
        env = {k: v for k, v in (os.environ | self.bus.env).items() if k not in ("DISPLAY", "WAYLAND_DISPLAY")}
        with into or open(self.out, "wb") as out:
            self.live = subprocess.Popen([sys.executable, "-B", Path(__file__).with_name("live_sidemenu.py"), "--port", str(self.port), *map(str, options)], env=env,
                                         stdin=subprocess.DEVNULL, stdout=out, stderr=out)
        self.addCleanup(lambda: (self.live.kill(), self.live.wait(10)))
        until(lambda: self.count() == 1 or self.steam.ask("standIn.open(); standIn.otherTabs()"), 20, self.out.read_text)
        self.steam.ask("standIn.choose(998)")

    def said(self):
        return self.out.read_text()

    def report(self, code, ours="gone"):
        """Its lines, by their names."""
        self.assertEqual(self.live.wait(30), code, self.out.read_text())
        said, _, text = self.out.read_text().partition("\nFor the report:\n")
        self.assertNotIn("Traceback", said)
        found = dict(line.strip().split(": ", 1) for line in text.splitlines())
        self.assertRegex(found["our entry afterwards"], f"^{ours}")
        return found

    def asked(self, text):
        self.shows(text, seconds=20)

    def leave(self):
        self.steam.ask("standIn.close()")
        self.steam.ask("standIn.open()")

    def window(self):
        """Its process, once it can be told to end."""
        for p in Path("/proc").iterdir():
            with contextlib.suppress(OSError):
                if p.name.isdecimal() and b"\0--window\0" in (p / "cmdline").read_bytes() and f"\nPPid:\t{self.live.pid}\n" in (told := (p / "status").read_text()):
                    return p if int(told.partition("SigCgt:")[2].split()[0], 16) & 1 << signal.SIGTERM - 1 else None
        return None

    def first_steps(self):
        """Up to the game, by somebody who presses everything at once, and A twice."""
        self.asked("1. Go right")
        self.press("right", "down", "A", "A")
        self.asked("2. Press B")
        self.press("B")
        self.asked("3. Go to another tab")
        self.steam.ask("standIn.choose(5)")
        self.steam.ask("standIn.choose(998)")
        self.asked("4. Start a game")
        self.press("right", "A", "A")
        self.asked("5. Press the button")

    STEPS = ("open", "A", "B", "leave", "return", "game", "window", "window seen", "second", "second seen")

    def test_somebody_who_cannot_wait(self):
        self.begin()
        self.first_steps()
        time.sleep(1)
        for asked, answer in (("6. Did the window come?", "Yes, and the"), ("8. Did it come this time?", "Yes, but not")):
            self.choose("Open the window")
            until(self.window, 20, self.out.read_text)
            self.leave()
            self.asked(asked)
            self.choose(answer)
        self.asked("Done, thank you!")
        found = self.report(0)
        self.assertEqual([name for name in found if name in self.STEPS], list(self.STEPS))
        self.assertEqual([found[name] for name in ("A", "B", "game")], ["'second' by the controller's A", "'back' by the controller's B", "'game' by the controller's A"])
        self.assertEqual([found[f"{name} seen"] for name in ("window", "second")], ["'yes-moved' by the controller's A", "'yes' by the controller's A"])
        for name in ("window", "second"):
            self.assertIn("clicks", json.loads(found[f"{name}, what reached it"]))

    def test_somebody_who_is_faster_than_the_window(self):
        """What is not known is named, and the check has not passed."""
        self.begin()
        self.first_steps()
        time.sleep(1)
        for asked in ("6. Did the window come?", "8. Did it come this time?"):
            self.choose("Open the window")
            self.asked(asked)
            self.choose("No")
        found = self.report(1)
        for name in ("window", "second"):
            self.assertIn("the window said nothing", found[f"{name}, what reached it"])

    def test_somebody_who_takes_their_time(self):
        """Each window has closed by itself long before the answer."""
        self.begin("--stay", 2)
        self.asked("1. Go right")
        self.press("right", "down")
        time.sleep(3)
        self.press("A")
        time.sleep(3)
        self.press("B")
        self.asked("3. Go to another tab")
        self.steam.ask("standIn.choose(5)")
        time.sleep(3)
        self.steam.ask("standIn.choose(998)")
        self.choose("I am in the game")
        for answer in ("Yes, but not", "Yes, and the"):
            time.sleep(2)
            self.choose("Open the window")
            until(self.window, 20, self.out.read_text)
            until(lambda: not self.window(), 20, self.out.read_text)
            time.sleep(2)
            self.choose(answer)
        found = self.report(0)
        for name in ("window", "second"):
            self.assertIn("clicks", json.loads(found[f"{name}, what reached it"]))

    def test_somebody_who_does_nothing(self):
        """Each step ends by itself. Nobody is asked about a window that was not opened, and every step is in the report."""
        self.begin("--step", 2)
        self.asked("1. Go right")
        asked = set()
        while self.live.poll() is None:
            with contextlib.suppress(Broken):
                asked.add(self.steam.ask("standIn.shown()"))
            time.sleep(0.2)
        found = self.report(1)
        self.assertEqual([name for name in found if name in self.STEPS], list(self.STEPS))
        self.assertNotRegex("".join(asked), "Did the window come|Did it come this time")
        for name in ("A", "B", "leave", "return", "game", "window", "second"):
            self.assertEqual(found[name], "nothing came in time")
        for name in ("window", "second"):
            self.assertEqual([found[f"{name} seen"], found[f"{name}, what reached it"]], ["nothing came: no window was opened"] * 2)

    def test_the_end_by_hand_in_the_middle(self):
        """Ctrl+C, and again by somebody who cannot wait: the entry and the window are gone, and what was found until then is in the report."""
        self.begin()
        self.first_steps()
        time.sleep(1)
        self.choose("Open the window")
        until(self.window, 20, self.out.read_text)
        while self.live.poll() is None:                 # to its very end
            self.live.send_signal(signal.SIGINT)
            time.sleep(0.01)
        found = self.report(1)
        self.assertEqual([name for name in found if name in self.STEPS], list(self.STEPS))
        self.assertEqual(found["second"], "nothing came: it ended before that")
        self.assertIn("clicks", json.loads(found["window, what reached it"]))
        self.assertEqual(self.count(), 0)

    def test_a_menu_that_cannot_be_looked_at_afterwards(self):
        """All was answered, and still nobody knows whether Steam is as it was: that is no pass."""
        code = ("import sys; sys.path.insert(0, sys.argv.pop(1)); import live_sidemenu as live\n"
                "def entries(port, real=live.entries, asked=[]):\n"
                "    asked.append(port)\n"
                "    if len(asked) > 1: raise live.Broken('made up')\n"
                "    return real(port)\n"
                "live.entries = entries; sys.exit(live.main())")
        real = subprocess.Popen
        with mock.patch.object(subprocess, "Popen", lambda c, **k: real([c[0], "-B", "-c", code, str(Path(__file__).parent), *c[3:]], **k)):
            self.begin("--step", 2)
        self.report(1, "NOT KNOWN: made up")

    def test_a_connection_that_breaks(self):
        """Nobody reads what it says any more, and the closed terminal says so twice: the entry is taken out all the same."""
        seen, into = os.pipe()
        self.begin(into=open(into, "wb"))
        self.asked("1. Go right")
        os.close(seen)
        for _ in range(2):
            self.live.send_signal(signal.SIGHUP)
        self.live.wait(20)
        self.assertEqual(self.count(), 0)
        self.assertTrue(self.steam.ask("standIn.untouched()"))


def service(port: int) -> int:
    """The process of InSteam."""
    with mock.patch.multiple(sidemenu, WAIT=0.5 * SECOND, CHECK=2 * SECOND, SOON=0.3 * SECOND, SETTLE=2 * SECOND, ANSWER=int(os.environ.get("LTFA_TEST_ANSWER", "10"))):
        return sidemenu.Service(Gio, GLib, port).run()


if __name__ == "__main__":
    if sys.argv[1:2] == ["--service"]:
        sys.exit(service(int(sys.argv[2])))
    if sys.argv[1:2] == ["--step"]:
        sys.exit(one_step(sys.argv[2], sys.argv[3], int(sys.argv[4])))
    unittest.main()
