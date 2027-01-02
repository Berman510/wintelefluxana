"""Tests of ltfa/cli.py: arguments, where secrets come from, what is asked, and the exit codes."""
import contextlib
import io
import json
import os
import socket
import subprocess
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock

from ltfa import benchmark, cli, control, export, pcidentity, setup, sidemenu
from ltfa import settings as store
from ltfa.collector import Missing
from ltfa.settings import EXISTING, LOCAL, Login, Settings
from ltfa.setup import Result, SetupError


class Terminal(io.StringIO):
    def isatty(self):
        return True


class Cli(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.folder = Path(temporary.name)
        self.result = Result(Settings(), "deck", "http://127.0.0.1:3000/d/x")
        self.run = mock.Mock(side_effect=lambda *a, **k: self.result)
        for patch in (mock.patch.object(setup, "run", self.run), mock.patch.object(setup, "installed", lambda: True),
                      mock.patch.object(cli.signal, "signal")):
            patch.start()
            self.addCleanup(patch.stop)

    def ltfa(self, *arguments, answers=None, passwords=()):
        """(exit code, output, errors). answers: what someone types; None: nobody is there."""
        out, err = io.StringIO(), io.StringIO()
        typed = iter(answers or ())
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err), \
                mock.patch("sys.stdin", io.StringIO() if answers is None else Terminal()), \
                mock.patch("builtins.input", lambda text: out.write(text + "\n") and next(typed)), \
                mock.patch("getpass.getpass", mock.Mock(side_effect=list(passwords))):
            try:
                code = cli.main([str(a) for a in arguments])
            except SystemExit as end:
                code = end.code
        return code, out.getvalue(), err.getvalue()

    def file(self, text):
        path = self.folder / f"secret{len(list(self.folder.iterdir()))}"
        path.write_text(text, encoding="utf-8", newline="")
        return path

    def chosen(self):
        return self.run.call_args.args[0]

    def test_every_command_has_help_with_its_exit_codes(self):
        for command in ("setup", "status", "rescan", "uninstall", "pause", "resume", "settings", "benchmark", "export",
                        *(f"benchmark {name}" for name in ("start", "stop", "cancel", "finish", "list", "compare", "choose", "send"))):
            code, out, _ = self.ltfa(*command.split(), "--help")
            self.assertEqual(code, 0)
            self.assertIn("exit codes:", out)
        self.assertEqual(self.ltfa()[0], 2)
        self.assertEqual(self.ltfa("explode")[0], 2)

    def test_secrets_come_from_files(self):
        code, out, err = self.ltfa("setup", "--influx-url", "http://db:8086", "--influx-user", "w", "--influx-password-file", self.file(" a b \n"),
                                   "--influx-read-token-file", self.file("t\r\n"), "--grafana-url", "http://db:3000", "--grafana-token-file", self.file("g"))
        self.assertEqual(code, 0, err)
        c = self.chosen()
        self.assertEqual((c.influx_write, c.influx_read, c.grafana), (Login("w", " a b "), Login(token="t"), Login(token="g")))
        self.assertNotIn("a b", out + err)

    def test_or_from_a_prompt(self):
        self.ltfa("setup", "--influx-url", "http://db:8086", "--influx-admin-user", "root", answers=[], passwords=["typed"])
        self.assertEqual(self.chosen().influx_admin, Login("root", "typed"))

    def test_no_option_takes_a_secret(self):
        with contextlib.redirect_stdout(io.StringIO()):
            names = [o for a in cli._parser()._subparsers._group_actions[0].choices["setup"]._actions for o in a.option_strings]
        self.assertFalse([n for n in names if ("password" in n or "token" in n) and not n.endswith("-file")])

    def test_wrong_arguments(self):
        good = self.file("x")
        for arguments in (("--local", "--influx-url", "http://db:8086"), ("--influx-user", "w"), ("--influx-password-file", good),
                          ("--influx-user", "w", "--influx-token-file", good), ("--influx-token-file", self.folder / "none"),
                          ("--influx-token-file", self.file("")), ("--influx-token-file", self.file("a\nb")), ("--pc-name", "a", "--continue-pc", "b")):
            with self.subTest(arguments[0]):
                code, _, err = self.ltfa("setup", *arguments)
                self.assertEqual(code, 2, err)
        self.run.assert_not_called()

    def test_a_first_install_is_asked_about_its_servers(self):
        with mock.patch.object(setup, "installed", lambda: False), mock.patch.object(cli.paths, "telegraf_env", lambda: self.folder / "none"):
            self.ltfa("setup", answers=["", "y"])
            self.assertEqual((self.chosen().mode, self.chosen().lan), (LOCAL, True))
            self.ltfa("setup", answers=["2", "http://db:8086", "", "root", "http://db:3000", ""], passwords=["a", "g"])
            c = self.chosen()
            self.assertEqual((c.mode, c.influx_url, c.influx_admin, c.grafana), (EXISTING, "http://db:8086", Login("root", "a"), Login(token="g")))
            self.run.reset_mock()
            self.ltfa("setup", "--yes", answers=[])
            self.assertEqual(self.chosen(), setup.Choices())
            kept = mock.patch.object(setup, "chosen", lambda: (Settings(), None, {}))
            with kept:                          # one failed, and what was chosen for it holds: Enter must not replace it
                self.ltfa("setup", answers=[])
            self.assertEqual(self.chosen(), setup.Choices())
        self.ltfa("setup", answers=[])          # it is installed: nothing to ask
        self.assertEqual(self.chosen(), setup.Choices())

    def test_which_pc(self):
        question = pcidentity.Question("same-hardware", "Title", "Text", (pcidentity.Option("a", "Continue a", "x"), pcidentity.Option("b", "Continue b", "")),
                                       "b", "deck-2")
        for typed, want in (([""], pcidentity.Answer(continue_pc="b")), (["9", "1"], pcidentity.Answer(continue_pc="a")),
                            (["3", ""], pcidentity.Answer(pc_name="deck-2")), (["3", "mine"], pcidentity.Answer(pc_name="mine"))):
            got = []
            self.run.side_effect = lambda *a, ask: got.append(ask(question)) or self.result
            self.ltfa("setup", answers=typed)
            self.assertEqual(got, [want])

    def test_nobody_is_asked_without_a_terminal(self):
        self.ltfa("setup", "--continue-pc")
        self.assertIsNone(self.run.call_args.kwargs["ask"])
        self.assertTrue(self.chosen().another_pc)

    def test_exit_codes_of_setup(self):
        self.assertEqual(self.ltfa("setup")[0], 0)
        self.result = Result(Settings(), "deck", "", (Missing("drive health", "made up"),))
        code, out, _ = self.ltfa("setup")
        self.assertEqual(code, 3)
        self.assertIn("drive health: made up", out)
        for error, want in ((SetupError("made up"), 1), (KeyboardInterrupt(), 130), (pcidentity.Cancelled("x"), 130), (EOFError(), 130)):
            self.run.side_effect = error
            code, _, err = self.ltfa("setup")
            self.assertEqual(code, want)

    @unittest.skipUnless(os.name == "posix", "closed pipes and signals as Linux has them")
    def test_a_closed_terminal_stops_neither_setup_nor_the_way_back(self):
        """A process of its own, as the output of this one goes to the tests: nobody reads its output, and two signals come."""
        script = """
import os, signal, sys
from ltfa import cli, setup
from ltfa.settings import Settings
def run(choices, report, ask=None):
    for step in setup.STEPS:
        report(setup.Step(step, "x", "running", "half"))
        report(setup.Step(step, "x", "done"))
    if sys.argv[1] == "signals":
        try:
            os.kill(os.getpid(), signal.SIGHUP)
        except KeyboardInterrupt:
            os.kill(os.getpid(), signal.SIGHUP)
            os.kill(os.getpid(), signal.SIGINT)
            report(setup.Step("check", "x", "undone", "back"))
            os.write(3, b"went back")
            raise
    os.write(3, b"ran to its end")
    return setup.Result(Settings(), "deck", "")
setup.run, setup.installed = run, lambda: True
sys.exit(cli.main(["setup"]))
"""
        for what, want, said in (("output", 0, b"ran to its end"), ("signals", 130, b"went back")):
            with self.subTest(what):
                seen, tell = os.pipe()
                nobody, out = os.pipe()
                os.close(nobody)
                done = subprocess.run(["sh", "-c", f'exec "$0" -B -c "$1" {what} 3>&{tell}', sys.executable, script], stdin=subprocess.DEVNULL, stdout=out,
                                      stderr=out, pass_fds=[tell], cwd=Path(cli.__file__).parents[1], timeout=30)
                os.close(tell)
                os.close(out)
                with os.fdopen(seen, "rb") as file:
                    self.assertEqual((file.read(), done.returncode), (said, want))

    def test_status(self):
        got = {"state": "working", "problems": [], "version": "1", "mode": LOCAL, "pc": "deck", "collector": "active", "system_services": {"version": None, "states": {}},
               "influxdb": {"url": "u", "database": "d", "newest_value_seconds": 3, "error": ""}, "grafana": {"url": "g", "shared": False, "error": ""},
               "link": "l", "missing": [{"what": "CPU power", "why": "made up"}]}
        for state, want in (("working", 0), ("problem", 1), ("paused", 3)):
            with mock.patch.object(setup, "status", lambda: {**got, "state": state}):
                code, out, _ = self.ltfa("status")
                self.assertEqual(code, want)
                self.assertIn("CPU power: made up", out)
                code, out, _ = self.ltfa("status", "--json")
                self.assertEqual((code, json.loads(out)["state"]), (want, state))
        with mock.patch.object(setup, "status", lambda: {"state": "not installed", "problems": ["no"]}):
            self.assertEqual(self.ltfa("status")[0], 4)

    def test_recorded_data_is_deleted_only_after_a_yes(self):
        with mock.patch.object(setup, "uninstall", return_value=["a note"]) as uninstall:
            self.assertEqual(self.ltfa("uninstall", "--remove-data")[0], 2)
            self.assertEqual(self.ltfa("uninstall", "--remove-data", answers=[""])[0], 130)
            uninstall.assert_not_called()
            self.assertEqual(self.ltfa("uninstall", "--remove-data", answers=["y"])[0], 0)
            self.assertTrue(uninstall.call_args.args[0])
            code, out, _ = self.ltfa("uninstall")
            self.assertFalse(uninstall.call_args.args[0])
            self.assertIn("a note", out)

    def test_fewer_days_of_what_is_recorded_are_asked_about(self):
        """What is older is deleted for good. Nothing is asked where nothing can be lost."""
        local = Settings(days=30)
        for was, data, arguments, asked in (
                (local, True, ("--days", "7"), True), (local, True, ("--days", "30"), False), (local, True, ("--days", "90"), False), (local, True, ("--days", "0"), False),
                (Settings(days=0), True, ("--days", "90"), True), (Settings(), True, ("--days", "90"), True), (local, True, ("--days", "90", "--database", "games"), True),
                (None, True, ("--days", "7", "--local"), True), (None, False, ("--days", "7", "--local"), False), (local, True, (), False),
                (Settings(mode=EXISTING), True, ("--days", "7"), False), (Settings(mode=EXISTING), True, ("--days", "7", "--local"), True),
                (local, True, ("--days", "7", "--influx-url", "http://db:8086"), False),
                (None, False, ("--days", "7", "--local", "--data-folder", self.old_drive()), True)):        # a new home folder, and the drive of before
            there = self.folder / "data"
            there.mkdir(exist_ok=True) if data else there.exists() and there.rmdir()
            with self.subTest(was=was and (was.mode, was.days), data=data, arguments=arguments), mock.patch.object(cli.store, "load_settings", lambda: was), \
                    mock.patch.object(setup, "installed", lambda: was is not None), mock.patch.object(cli.paths, "influxdb_data_dir", lambda: there), \
                    mock.patch.object(cli.paths, "telegraf_env", lambda: self.folder / "none"):
                self.run.reset_mock()
                code, out, _ = self.ltfa("setup", *arguments, answers=[""])
                self.assertEqual((code, self.run.called), (130, False) if asked else (0, True))
                if asked:
                    self.assertRegex(out, "older than .* days is deleted from this PC for good")
                    self.assertEqual(self.ltfa("setup", *arguments, answers=["y"])[0], 0)
                    self.assertEqual(self.chosen().days, int(arguments[1]))
                self.assertEqual(self.ltfa("setup", "--yes", *arguments, answers=[])[0], 0)          # as it says
        with contextlib.redirect_stdout(io.StringIO()) as said, self.assertRaises(SystemExit):
            cli._parser().parse_args(["setup", "--help"])
        self.assertIn("what is older is deleted", " ".join(said.getvalue().split()))

    def old_drive(self) -> Path:
        (self.folder / "drive/ltfa-influxdb/meta").mkdir(parents=True)
        return self.folder / "drive"

    def test_the_others(self):
        for name, where in (("pause", control), ("resume", setup)):
            with mock.patch.object(where, name) as action:
                self.assertEqual(self.ltfa(name)[0], 0)
                action.assert_called_once()
        with mock.patch.object(setup, "rescan", lambda report: Result(Settings(), "deck", "", (Missing("x", "y"),))):
            self.assertEqual(self.ltfa("rescan")[0], 0)
        with mock.patch.object(setup, "installed", lambda: False):
            for name in ("pause", "resume", "rescan", "export", "benchmark list"):
                self.assertEqual(self.ltfa(*name.split())[0], 4)

    def test_the_tray_icon(self):
        for arguments, want in (((), None), (("--tray",), True), (("--no-tray",), False)):
            self.ltfa("setup", *arguments)
            self.assertIs(self.chosen().tray, want)

    def test_the_side_menu_is_turned_on_after_its_warning(self):
        """Nobody gets it without having read what the open port means, and nobody by pressing Enter."""
        with mock.patch.object(sidemenu, "warning", lambda: "What the port means."), mock.patch.object(sidemenu, "is_on", lambda: on):
            on, asks = False, "Turn the side menu on (y/N)"
            for arguments, answers, want, warned in (((), None, None, False), (("--no-side-menu",), [], False, False), (("--side-menu",), ["y"], True, True),
                                                     (("--side-menu",), [""], False, True), (("--side-menu", "--yes"), [], True, True), (("--side-menu",), None, True, True)):
                with self.subTest(arguments, answers=answers):
                    self.run.reset_mock()
                    code, out, _ = self.ltfa("setup", *arguments, answers=answers)
                    self.assertEqual((code, self.chosen().side_menu, "What the port means." in out, asks in out), (0, want, warned, bool(answers)))
                    if answers:
                        self.assertLess(out.index("What the port means."), out.index(asks))
            on = True
            _, out, _ = self.ltfa("setup", "--side-menu", answers=[])
            self.assertEqual((self.chosen().side_menu, "What the port means." in out), (True, False))

    def test_it_ends_with_the_command_for_later(self):
        with mock.patch.object(cli.paths, "command_name", lambda: "~/the/ltfa"):
            self.assertIn("~/the/ltfa status", self.ltfa("setup")[1].splitlines()[-1])
            with mock.patch.object(setup, "installed", lambda: False):
                self.assertIn("Run ~/the/ltfa setup.", self.ltfa("pause")[2])

    def test_no_pause_during_a_benchmark(self):
        with mock.patch.object(control, "no_pause", lambda _: "Made up."), mock.patch.object(setup, "pause") as pause:
            code, _, err = self.ltfa("pause")
        self.assertEqual((code, err.strip()), (1, "Made up."))
        pause.assert_not_called()

    def test_benchmarks(self):
        with mock.patch.multiple(benchmark, run=mock.Mock(return_value="60 FPS"), stop=mock.Mock(side_effect=[True, True, False]), finish=mock.Mock(return_value="closed"),
                                 choose=mock.Mock(return_value="chosen"), send=mock.Mock(return_value="sent"),
                                 sessions=mock.Mock(return_value=[{"id": "1-a", "status": "completed", "name": "a", "results": {"fps_avg": 59.5}},
                                                                  {"id": "2-b", "status": "aborted", "name": "b"}]),
                                 compare=mock.Mock(return_value={"rows": [dict(metric="fps_avg", baseline=50.0, candidate=60, percent=20.0, verdict="better"),
                                                                          dict(metric="x", baseline=0, candidate=1, percent=None, verdict="")],
                                                                 "config": [dict(label="Driver", old="", new="2")], "warnings": ["made up"]})):
            for line, want in (("start a --game G.exe --seconds 60 --delay 5", "60 FPS"), ("stop", "ends now"), ("cancel", "ends now"), ("finish", "closed"),
                               ("choose 1 G.exe", "chosen"), ("send 1", "sent"), ("list", "1-a  completed    59.5 FPS      a"),
                               ("compare 1 latest", "Driver: unknown -> 2\nNote: made up")):
                with self.subTest(line):
                    code, out, err = self.ltfa("benchmark", *line.split())
                    self.assertEqual((code, err), (0, ""))
                    self.assertIn(want, out)
            self.assertEqual(benchmark.run.call_args.args[0], dict(name="a", game="G.exe", seconds=60, delay=5, gpu=-1, notes=""))
            self.assertEqual([c.args for c in benchmark.stop.call_args_list], [(False,), (True,)])
            self.assertEqual(benchmark.compare.call_args.args, ("1", "latest"))
            self.assertEqual(self.ltfa("benchmark", "stop")[0], 1)
            benchmark.run.side_effect = benchmark.Error("Made up.")
            self.assertEqual(self.ltfa("benchmark", "start", "a")[::2], (1, "\nMade up.\n"))
        self.assertEqual(self.ltfa("benchmark")[0], 2)

    def left_open(self, **more) -> None:
        """A benchmark that has ended, on a PC whose InfluxDB cannot be reached."""
        start = "2026-12-08T20:00:00.000Z"
        benchmark._save({"id": "20261208-200000-gone", "name": "Gone", "notes": "", "host": "deck", "game": "", "gpu": -1, "sensorIntervalSec": 10, "status": "running",
                         "start": start, "boot": benchmark._boot(), "startSent": True, "synced": False} | more)
        benchmark._frames({"id": "20261208-200000-gone"}).touch()

    def test_a_benchmark_that_was_left_open(self):
        """By the command alone, as over SSH: what its messages name closes it, and then a new one can start."""
        ended = {"stopRequestedAt": "2026-12-08T20:00:05.000Z", "stopStatus": "completed", "openBecause": "influxdb"}
        with socket.create_server(("127.0.0.1", 0)) as gone:
            nobody = f"http://127.0.0.1:{gone.getsockname()[1]}"
        with mock.patch.dict(os.environ, {"XDG_DATA_HOME": str(self.folder / "data"), "XDG_CONFIG_HOME": str(self.folder / "config"),
                                          "LTFA_TEST_ROOT": str(self.folder / "root")}):
            store.save_settings(Settings(influx_url=nobody))
            for name, session in (("without InfluxDB", ended), ("by a restart", {})):
                with self.subTest(name):
                    self.left_open(**session)
                    code, out, err = self.ltfa("benchmark", "stop")
                    self.assertEqual((code, out), (1, ""))
                    self.assertIn("Gone", err)
                    for command in ("benchmark finish", "benchmark cancel"):
                        self.assertIn(f"{cli.paths.command_name()} {command}", err)
                    self.assertIn("cancel closes it also without InfluxDB, marked as aborted", err)
                    code, _, err = self.ltfa("benchmark", "finish")
                    self.assertEqual(code, 1)
                    self.assertIn("or cancel it", err)
                    code, out, err = self.ltfa("benchmark", "cancel")
                    self.assertEqual((code, err), (0, ""))
                    self.assertIn("Gone: aborted.", out)
                    self.assertEqual((benchmark.find("latest")["status"], benchmark._open()), ("aborted", None))
            for action in ("stop", "cancel"):
                code, out, err = self.ltfa("benchmark", action)
                self.assertEqual((code, out, err.strip()), (1, "", "No benchmark is running."))

    def test_an_export(self):
        made = mock.Mock(truncated=(), failed=(), text=lambda: "Saved: a file. Made up.")
        with mock.patch.object(export, "run", return_value=made) as run:
            code, out, err = self.ltfa("export")
            self.assertEqual((code, out, err), (0, "Saved: a file. Made up.\n", ""))
            start, end, full, report, _ = run.call_args.args
            self.assertEqual((round(end - start), full), (1800, False))
            self.ltfa("export", "--from", "2 hours ago", "--to", "1 hour ago", "--full")
            self.assertEqual((round(run.call_args.args[1] - run.call_args.args[0]), run.call_args.args[2]), (3600, True))
            for some in ("truncated", "failed"):
                with mock.patch.object(made, some, ("x",)):
                    self.assertEqual(self.ltfa("export")[0], 3)
            self.assertEqual(self.ltfa("export", "--from", "some day")[0], 2)
            run.side_effect = export.Error("Made up.")
            self.assertEqual(self.ltfa("export")[::2], (1, "\nMade up.\n"))

    def test_the_settings_window(self):
        """It opens before the first install too. Where it cannot, one sentence says what to do."""
        window = types.SimpleNamespace(main=lambda: 0)
        with mock.patch.dict(sys.modules, {"ltfa.setup_window": window}), mock.patch.object(sys.modules["ltfa"], "setup_window", window, create=True), \
                mock.patch.object(setup, "installed", lambda: False), mock.patch.object(cli, "_no_window", lambda: ""):
            self.assertEqual(self.ltfa("settings"), (0, "", ""))
        with mock.patch.dict(os.environ, {"DISPLAY": "", "WAYLAND_DISPLAY": ""}):
            for there, instead in ((True, "~/.local/bin/ltfa setup --help"), (False, "sh ltfa-setup in the folder of the package")):
                with mock.patch.object(setup, "installed", lambda: there):
                    self.assertEqual(self.ltfa("settings"), (
                        5, "", f"The settings window cannot open here, as there is no desktop: open it in Desktop Mode, or type {instead}.\n"))
        with mock.patch.dict(os.environ, {"DISPLAY": ":0"}), mock.patch.dict(sys.modules, {"gi": None}):
            code, _, err = self.ltfa("settings")
        self.assertEqual((code, err), (5, "The settings window cannot open here, as GTK 3 for Python is missing: type ~/.local/bin/ltfa setup --help.\n"))


if __name__ == "__main__":
    unittest.main()
