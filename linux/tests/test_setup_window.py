"""Tests of ltfa/setup_window.py: what the answers mean, setup in its own process, and the window itself.

The window is tested on an X server of its own (Xvfb), never on the screen of the person who runs the tests: LTFA_TEST_DISPLAY names one
that runs already. To look at every page, with made-up names: python3 linux/tests/test_setup_window.py --pictures FOLDER
"""
import contextlib
import importlib.util
import io
import json
import os
import queue
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from dataclasses import asdict, replace
from pathlib import Path
from unittest import mock

if __name__ == "__main__":
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from ltfa import http as web
from ltfa import paths, pcidentity, program, rootpart, setup, setup_window, sidemenu, tray
from ltfa import settings as store
from ltfa.collector import Missing
from ltfa.settings import EXISTING, LOCAL, Login, Pc, Secrets, Settings
from ltfa.setup_window import KEEP, OTHER, OWN, Answers, Install, Page, for_people

SECRET = "made-up-Secret"
SERVERS = Settings("2.2.0", EXISTING, "http://192.0.2.10:8086", 1, "pcmetrics", grafana_url="http://192.0.2.10:3000", dashboards=("Canvas", "Full", "AllPCs"))
REMOTE = Install(SERVERS, Secrets(Login("writer", "saved-w"), Login("reader", "saved-r"), Login(token="saved-g")), "deck-oled", True, "2.2.0")
HERE = Install(Settings("2.2.0", LOCAL, "http://127.0.0.1:8086", 1, days=90, grafana_url="http://127.0.0.1:3000"), Secrets(), "deck-oled", True, "2.2.0")
QUESTION = pcidentity.Question("same-hardware", "This PC is known", "This PC's hardware is in the database as deck-oled. Continuing adds to its history.", (
    pcidentity.Option("deck-oled", "Continue deck-oled", "last seen 3 days ago, AMD Custom APU Example, Linux"),
    pcidentity.Option("living-room", "Continue living-room", "last seen 40 days ago, AMD Custom APU Example, Windows")), "deck-oled", "steamdeck-7f3a")
TAKEN = pcidentity.Question("name-taken", "The name is taken", "Another PC already stores its data as steamdeck. Two PCs with one name would mix their data.",
                            (pcidentity.Option("steamdeck", "Continue steamdeck", "last seen now, AMD Custom APU Example, Linux (still sending)"),), None, "steamdeck-7f3a")
LINUX = os.name == "posix"


def first(**values: object) -> Answers:
    made = Answers()
    for name, value in values.items():
        made.put(name.replace("__", "."), value)
    return made


def existing(**values: object) -> Answers:
    return first(**{"mode": EXISTING, "influx_url": "http://192.0.2.10:8086", "major": 1, "influx_admin__user": "root", "influx_admin__password": SECRET,
                    "grafana_url": "http://192.0.2.10:3000", "grafana__token": "tok"} | values)


class FilledIn(unittest.TestCase):
    """Answers, without a screen."""

    def setUp(self):
        """A PC that never had LTFA, and not the one that the tests run on."""
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        home = mock.patch.dict(os.environ, {"HOME": folder.name, "USERPROFILE": folder.name, "XDG_CONFIG_HOME": "", "XDG_DATA_HOME": "", "XDG_STATE_HOME": ""})
        home.start()
        self.addCleanup(home.stop)

    def test_a_first_install_begins_with_servers_on_this_pc(self):
        a = Answers()
        self.assertEqual(a.pages(), [Page.SERVERS, Page.LOCAL, Page.SERVICES, Page.NAME, Page.OPTIONS, Page.SUMMARY])
        self.assertIsNone(a.first_problem())
        self.assertEqual(a.choices(), setup.Choices(mode=LOCAL, lan=False, dashboards=("Canvas", "Full"), system_services=True, tray=True))
        self.assertEqual((a.get("days"), a.deletes()), ("30", ""))

    def test_how_long_history_is_kept_goes_to_setup_only_when_somebody_changed_it(self):
        """What was recorded here is deleted only by a number that somebody typed, and then the window says so."""
        paths.influxdb_data_dir().mkdir(parents=True)               # what an LTFA recorded that was uninstalled, or had servers of its own before
        unknown = replace(HERE, settings=replace(HERE.settings, days=None))
        for what, made, shown, words in (("a first install", lambda: first(), "", "as it is now"), ("from existing servers", lambda: Answers.of(REMOTE), "", "as it is now"),
                                         ("settings", lambda: Answers.of(HERE), "90", "90 days"), ("settings, not known", lambda: Answers.of(unknown), "", "as it is now"),
                                         ("settings, all of it", lambda: Answers.of(replace(HERE, settings=replace(HERE.settings, days=0))), "0", "forever")):
            with self.subTest(what):
                a = made()
                a.put("mode", LOCAL)
                self.assertEqual((a.get("days"), a.choices().days, a.deletes(), a.problem(Page.LOCAL)), (shown, None, "", None))
                self.assertIn(words, dict(row[:2] for row in a.summary())["Keep data"])
                a.put("days", "x")
                self.assertEqual((a.problem(Page.LOCAL)[0], a.deletes()), ("days", ""))
                a.put("days", " 7 ")
                self.assertEqual(a.choices().days, 7)
                self.assertRegex(a.deletes(), "older than 7 days is deleted .* for good")
                a.put("days", "0")
                self.assertEqual((a.choices().days, a.deletes()), (None if shown == "0" else 0, ""))
                a.put("days", shown)
                self.assertIsNone(a.choices().days)
        self.assertEqual(first().choices().days, None)
        longer = Answers.of(HERE)
        longer.put("days", "91")
        self.assertEqual((longer.choices().days, longer.deletes()), (91, ""))

    def test_a_first_install_over_kept_data_goes_on_with_the_name_it_had(self):
        store.save_pc(Pc("00000000-0000-4000-8000-000000000001", "deck-oled"))
        for a in (first(), existing()):
            self.assertEqual((dict(row[:2] for row in a.summary())["This PC's name"], a.choices().pc_name), ("deck-oled", ""))
        self.assertEqual(Answers.of(HERE).name_now(), "deck-oled")

    def test_another_pc_is_asked_for_only_where_that_is_offered(self):
        """A new database knows no other PC."""
        a = first(mode=EXISTING, naming=OTHER)
        self.assertTrue(a.choices().another_pc)
        a.put("mode", LOCAL)
        self.assertEqual((a.naming, a.choices().another_pc), (KEEP, False))
        a = Answers.of(REMOTE)                                      # from servers to new ones on this PC
        a.put("naming", OTHER)
        a.put("mode", LOCAL)
        self.assertEqual(a.naming, KEEP)
        a = Answers.of(HERE)
        a.put("naming", OTHER)
        self.assertTrue(a.choices().another_pc)
        a = first(mode=EXISTING, naming=OWN, name="deck")
        a.put("mode", LOCAL)
        self.assertEqual(a.choices().pc_name, "deck")

    def test_each_answer_reaches_setup(self):
        a = first(lan=True, days="0", services=False, tray=False, naming=OWN, name=" deck-oled ", dashboards={"Phone", "AllPCs"})
        self.assertEqual(a.choices(), setup.Choices(mode=LOCAL, lan=True, days=0, dashboards=("Phone",), system_services=False, tray=False, pc_name="deck-oled"))

    def test_existing_servers(self):
        a = existing()
        self.assertEqual(a.pages(), [Page.SERVERS, Page.INFLUX, Page.ACCOUNT, Page.GRAFANA, Page.SERVICES, Page.NAME, Page.OPTIONS, Page.SUMMARY])
        self.assertIsNone(a.first_problem())
        self.assertEqual(a.choices(), setup.Choices(
            mode=EXISTING, influx_url="http://192.0.2.10:8086", database="pcmetrics", influx_admin=Login("root", SECRET), grafana_url="http://192.0.2.10:3000",
            grafana=Login(token="tok"), dashboards=("Canvas", "Full", "AllPCs"), system_services=True, tray=True))
        a = existing(admin=False, influx_write__user="w", influx_write__password="1", influx_read__user="r", influx_read__password="2", send=False, naming=OTHER)
        c = a.choices()
        self.assertEqual((c.influx_admin, c.influx_write, c.influx_read, c.grafana_url, c.grafana, c.another_pc),
                         (Login(), Login("w", "1"), Login("r", "2"), "", Login(), True))

    def test_tokens_of_influxdb_2_and_3(self):
        for major, org in ((2, "home"), (3, "")):
            c = existing(major=major, org="home", influx_admin__token=" t ").choices()
            self.assertEqual((c.influx_admin, c.org), (Login(token="t"), org))

    def test_what_is_wrong_is_said_at_its_field(self):
        for page, field, answers in (
                (Page.LOCAL, "days", first(days="a few")), (Page.LOCAL, "days", first(days="-1")), (Page.LOCAL, "days", first(days="")),
                (Page.INFLUX, "influx_url", existing(influx_url="server")), (Page.INFLUX, "influx_url", existing(influx_url=f"http://u:{SECRET}@server:8086")),
                (Page.INFLUX, "database", existing(database=" ")), (Page.ACCOUNT, "influx_admin.user", existing(influx_admin__user="")),
                (Page.ACCOUNT, "influx_admin.password", existing(influx_admin__password="")), (Page.ACCOUNT, "org", existing(major=2)),
                (Page.ACCOUNT, "influx_admin.token", existing(major=3)), (Page.ACCOUNT, "influx_write.token", existing(major=2, org="o", admin=False)),
                (Page.ACCOUNT, "influx_write.user", existing(admin=False, influx_write__password="x")), (Page.ACCOUNT, "influx_url", existing(major=0)),
                (Page.GRAFANA, "grafana_url", existing(grafana_url="")), (Page.GRAFANA, "grafana.token", existing(grafana__token="")),
                (Page.GRAFANA, "grafana.user", existing(by_token=False)), (Page.NAME, "name", first(naming=OWN, name="my deck"))):
            with self.subTest(page=page, field=field):
                found = answers.problem(page)
                self.assertEqual(found[0], field)
                self.assertNotIn(SECRET, found[1])
                self.assertEqual(answers.first_problem(), (page, found))
        self.assertIsNone(existing(admin=False).first_problem())            # an InfluxDB 1.x that asks for no sign-in
        self.assertIsNone(existing(send=False, grafana_url="").first_problem())

    def test_another_address_has_to_be_asked_for_its_version(self):
        a = existing()
        a.put("influx_url", "http://192.0.2.11:8086")
        self.assertEqual(a.first_problem()[0], Page.ACCOUNT)

    def test_an_install_fills_in_its_settings_without_its_passwords(self):
        a = Answers.of(REMOTE)
        self.assertEqual((a.mode, a.influx_url, a.major, a.database, a.grafana_url, a.admin, a.naming), (
            EXISTING, SERVERS.influx_url, 1, "pcmetrics", SERVERS.grafana_url, False, KEEP))
        self.assertEqual(a.typed, {"influx_write.user": "writer", "influx_read.user": "reader", "grafana.user": ""})
        self.assertIsNone(a.first_problem())
        c = a.choices()
        self.assertEqual((c.influx_write, c.influx_read, c.grafana, c.tray, c.pc_name), (Login(), Login(), Login(), None, ""))      # all as it was
        for text in (repr(a), str(a.summary()), repr(REMOTE)):
            self.assertNotIn("saved-", text)

    def test_empty_keeps_a_password_only_for_the_same_server_and_user(self):
        a = Answers.of(REMOTE)
        a.put("influx_write.user", "another")
        self.assertEqual(a.problem(Page.ACCOUNT)[0], "influx_write.password")
        a.put("influx_write.password", "new")
        self.assertEqual(a.choices().influx_write, Login("another", "new"))
        a = Answers.of(REMOTE)
        a.put("influx_write.password", "new")
        self.assertEqual(a.choices().influx_write, Login("writer", "new"))
        a = Answers.of(REMOTE)
        a.put("influx_url", "http://192.0.2.99:8086")
        a.put("major", 1)
        self.assertEqual(a.problem(Page.ACCOUNT)[0], "influx_write.password")
        a = Answers.of(REMOTE)
        a.put("grafana_url", "http://192.0.2.99:3000")
        self.assertEqual(a.problem(Page.GRAFANA)[0], "grafana.token")
        a.put("grafana_url", SERVERS.grafana_url + "/")
        self.assertIsNone(a.problem(Page.GRAFANA))

    def test_what_was_not_changed_stays_as_it_is(self):
        self.assertEqual(Answers.of(HERE).choices(), setup.Choices(mode=LOCAL, lan=False, dashboards=("Canvas", "Full"), system_services=True))
        every = Answers.of(replace(HERE, settings=replace(HERE.settings, dashboards=("Canvas", "Full", "AllPCs"))))        # as ltfa setup allows
        self.assertEqual(every.choices().dashboards, ("Canvas", "Full", "AllPCs"))
        self.assertIn("All PCs", str(every.summary()))
        unknown = Answers.of(replace(HERE, settings=replace(HERE.settings, days=None)))
        self.assertIsNone(unknown.choices().days)
        unknown.put("days", "31")
        self.assertEqual(unknown.choices().days, 31)
        off = Answers.of(replace(HERE, tray=False))
        self.assertIsNone(off.choices().tray)
        off.put("tray", True)
        self.assertTrue(off.choices().tray)

    def test_the_side_menu_is_off_until_somebody_ticks_it(self):
        for a, before in ((first(), False), (existing(), False), (Answers.of(HERE), False), (Answers.of(replace(HERE, side_menu=True)), True)):
            self.assertEqual((a.side_menu, a.choices().side_menu), (before, None))
            self.assertEqual(dict(row[:2] for row in a.summary())["Side menu"], "yes, through Steam's debugging port" if before else "no")
            a.put("side_menu", not before)
            self.assertIs(a.choices().side_menu, not before)

    def test_an_install_says_whether_its_side_menu_is_on(self):
        store.save_settings(HERE.settings)
        self.assertFalse(setup_window.installed().side_menu)
        store.write_file(sidemenu.files()[0], "")
        self.assertTrue(setup_window.installed().side_menu)

    def test_a_first_install_that_failed_is_shown_as_it_was_chosen(self):
        """Only its choices are on this PC. Nothing of an administrator's sign-in is, and no password is filled in."""
        choices = dict(days=0, pc_name="deck-oled", tray=False, side_menu=True, place=[LOCAL, "pcmetrics"])
        setup._keep_chosen(replace(HERE.settings, days=None, dashboards=("Phone",), version="2.2.0"), Secrets(), choices)
        a = Answers.of(setup_window.installed())
        self.assertEqual([a.get(n) for n in ("mode", "days", "tray", "side_menu", "naming")], [LOCAL, "0", False, True, KEEP])
        self.assertEqual((a.name_now(), "Phone" in a.dashboards), ("deck-oled", True))
        got = a.choices()
        self.assertEqual((got.mode, got.days, got.tray, got.side_menu, got.pc_name), (LOCAL, 0, False, True, ""))
        there = Settings("2.2.0", EXISTING, "http://10.0.0.5:8086", 1, grafana_url="http://10.0.0.5:3000")
        setup._keep_chosen(there, Secrets(Login("w", "hidden-word"), Login("r", "hidden-word"), Login(token="hidden-word")),
                           dict(another_pc=True, place=[EXISTING, "pcmetrics"]))
        a = Answers.of(setup_window.installed())
        self.assertEqual((a.mode, a.influx_url, a.naming, a.first_problem()), (EXISTING, there.influx_url, OTHER, None))
        self.assertFalse([n for n in a.typed if not n.endswith(".user")])
        self.assertEqual((a.choices().influx_write, a.choices().another_pc), (Login(), True))
        a.put("naming", KEEP)
        self.assertEqual((a.choices().another_pc, a.choices().pc_name), (False, setup_window.socket.gethostname()))

    def test_a_setting_has_a_way_of_its_own(self):
        a = Answers.of(HERE)
        self.assertEqual(a.way(Page.NAME), [Page.NAME, Page.SUMMARY])
        self.assertEqual(a.way(Page.SERVERS), [Page.SERVERS, Page.SUMMARY])
        a.put("mode", EXISTING)                 # from here to servers: everything about them is asked
        for page in (Page.SERVERS, Page.ACCOUNT):
            self.assertEqual(a.way(page), [Page.SERVERS, Page.INFLUX, Page.ACCOUNT, Page.GRAFANA, Page.SUMMARY])
        self.assertEqual(Answers.of(REMOTE).way(Page.ACCOUNT), [Page.INFLUX, Page.ACCOUNT, Page.SUMMARY])

    def test_the_summary_names_everything_but_no_secret(self):
        a = existing(naming=OWN, name="deck-oled", services=False)
        text = str(a.summary())
        for part in ("192.0.2.10:8086", "version 1.x", "not stored", "token given", "deck-oled", "frame rates of games", "All PCs"):
            self.assertIn(part, text)
        for hidden in (SECRET, "tok'"):
            self.assertNotIn(hidden, text + repr(a))
        a.forget()
        self.assertEqual(a.typed, {"influx_admin.user": "root"})
        self.assertIn("forever", str(first(days="0").summary()))
        self.assertEqual({row[2] for row in Answers.of(REMOTE).summary()} | {Page.SUMMARY}, set(Answers.of(REMOTE).pages()))

    def test_messages_without_the_options_of_the_command(self):
        for said, want in (
                ("It may not write. Give one that can, or an administrator's (--influx-admin-user), with which setup makes what is needed.",
                 "It may not write. Give one that can, or an administrator's, with which setup makes what is needed."),
                ("Another PC stores its data as deck. Give --continue-pc deck if it is this PC, or --pc-name with another.", "Another PC stores its data as deck."),
                ("Give its package: ltfa setup --package FILE, with its .sha256 beside it.",) * 2, ("The disk is full.",) * 2, ("Give --x only",) * 2):
            self.assertEqual(for_people(said), want)

    def test_why_no_other_pc_can_be_continued(self):
        here = pcidentity.Here("steamdeck", pcidentity.new_id())
        for database, want in ((pcidentity.Database(True), "The database knows no other PC"), (pcidentity.Database(), "needs a look at the database, and no sign-in here can")):
            with self.assertRaises(pcidentity.IdentityError) as caught:
                pcidentity.answer(here, database, pick=True, ask=lambda q: None)
            self.assertIn(want, for_people(str(caught.exception)))
            self.assertNotIn("--", for_people(str(caught.exception)))

    def test_choices_survive_the_way_to_the_other_process(self):
        for choices in (setup.Choices(), existing().choices(), setup.Choices(data_folder=Path("x"), package=Path("y"))):
            self.assertEqual(setup_window.unpack(json.loads(json.dumps(setup_window.pack(choices)))), choices)

    def test_every_kind_of_dashboard_has_words(self):
        self.assertEqual(tuple(setup_window.DASHBOARDS), setup.dashboards.KINDS)


STAND_IN = """
import json, os, sys, time
sys.path.insert(0, {linux!r})
from ltfa import pcidentity, setup, setup_window
from ltfa.settings import Settings
Q = pcidentity.Question("choose", "Title", "Text", (pcidentity.Option("a", "Continue a", ""),), None, "b")
def run(choices, report, ask=None):
    try:                                            # before the first report, as in setup: it can be stopped right after that
        report(setup.Step("check", "Check", "done", choices.database))
        if choices.database == "asks":
            got = ask(Q)
            if got is None: raise pcidentity.Cancelled("x")
            return setup.Result(Settings(), got.pc_name or got.continue_pc, "http://127.0.0.1/d")
        if choices.database == "waits":
            time.sleep(60)
        if choices.database == "fails":
            raise setup.SetupError("It is taken.")
        if choices.database == "breaks":
            raise RuntimeError(choices.influx_admin.password)
        if choices.database == "alone":
            for n in range(60):
                time.sleep(0.05)
                report(setup.Step("check", "Check", "running", "x" * 5000))
            return setup.Result(Settings(), "alone", "")
    finally:
        with open({left!r}, "a") as f: f.write(choices.database + chr(10))
        report(setup.Step("check", "Check", "undone", "back"))
    return setup.Result(Settings(), choices.influx_admin.password == {secret!r} and "right" or "wrong", "")
setup.run = run
sys.exit(setup_window._work())
"""


@unittest.skipUnless(LINUX, "processes and signals as Linux has them")
class ItsOwnProcess(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.left = Path(temporary.name) / "left"
        script = Path(temporary.name) / "worker.py"
        script.write_text(STAND_IN.format(linux=str(Path(__file__).resolve().parent.parent), left=str(self.left), secret=SECRET), encoding="utf-8")
        patch = mock.patch.object(setup_window, "WORKER", (sys.executable, "-IB", str(script)))
        patch.start()
        self.addCleanup(patch.stop)
        self.messages: queue.Queue = queue.Queue()

    def job(self, database: str) -> setup_window.Job:
        job = setup_window.Job({"do": "setup", "choices": setup_window.pack(setup.Choices(database=database, influx_admin=Login("root", SECRET)))}, self.messages.put)
        self.addCleanup(lambda: (job.process.stdin.close(), job.process.stdout.close()))
        self.addCleanup(job.process.wait)
        self.addCleanup(job.process.kill)           # first
        return job

    def until(self, kind: str) -> dict:
        while (message := self.messages.get(timeout=20))["kind"] != kind:
            pass
        return message

    def test_done_and_the_password_is_nowhere_to_be_seen(self):
        import resource
        soft, hard = resource.getrlimit(resource.RLIMIT_CORE)
        self.addCleanup(resource.setrlimit, resource.RLIMIT_CORE, (soft, hard))
        resource.setrlimit(resource.RLIMIT_CORE, (hard, hard))          # where a crash leaves one
        job = self.job("waits")
        self.until("step")
        for name in ("cmdline", "environ"):
            self.assertNotIn(SECRET.encode(), Path(f"/proc/{job.process.pid}/{name}").read_bytes())
        self.assertIn("Max core file size        0", Path(f"/proc/{job.process.pid}/limits").read_text(encoding="ascii"))
        job.stop()
        self.until("end")
        self.job("")
        self.assertEqual(self.until("end") | {"notes": []}, {"kind": "end", "how": "done", "pc": "right", "link": "", "missing": [], "notes": []})

    def test_the_question_is_answered(self):
        job = self.job("asks")
        asked = self.until("ask")
        self.assertEqual((asked["proposed"], asked["options"][0]["name"]), ("b", "a"))
        job.answer({"continue_pc": "a"})
        self.assertEqual(self.until("end")["pc"], "a")

    def test_stopping_goes_back(self):
        for database in ("waits", "asks"):
            job = self.job(database)
            self.until("step")
            job.stop()
            job.stop()                      # a second one does not cut off the way back
            self.assertEqual(self.until("step")["state"], "undone")
            self.assertEqual(self.until("end")["how"], "stopped")
            self.assertIsNotNone(job.process.returncode)            # it is gone by then, and its lock with it

    def test_a_failure_has_its_reason_and_no_secret(self):
        self.job("fails")
        self.assertEqual(self.until("end") | {}, {"kind": "end", "how": "failed", "text": "It is taken."})
        self.job("breaks")
        end = self.until("end")
        self.assertEqual(end["how"], "failed")
        self.assertIn("RuntimeError", end["text"])
        self.assertNotIn(SECRET, str(end))

    def test_one_that_was_killed(self):
        job = self.job("waits")
        self.until("step")
        job.process.kill()
        self.assertEqual(self.until("end")["how"], "lost")

    def test_without_a_window_setup_works_on(self):
        """The pipes close, as when the window crashed."""
        job = self.job("alone")
        self.until("step")
        job.process.stdin.close()
        nowhere = os.open(os.devnull, os.O_RDONLY)
        os.dup2(nowhere, job.process.stdout.fileno())
        os.close(nowhere)
        self.assertEqual(job.process.wait(20), 0)
        self.assertEqual(self.left.read_text(encoding="utf-8"), "alone\n")

    def test_uninstall_and_rescan(self):
        said = []
        for order, patched in (({"do": "uninstall", "data": True}, "uninstall"), ({"do": "rescan"}, "rescan")):
            result = ["a note"] if patched == "uninstall" else setup.Result(Settings(), "deck", "", (Missing("x", "y"),), ("a note",))
            with mock.patch.object(setup, patched, return_value=result) as called, mock.patch("sys.stdin", io.StringIO(json.dumps(order) + "\n")), \
                    mock.patch.object(setup_window.os, "write", lambda _, data: said.append(json.loads(data))), mock.patch.object(setup_window.signal, "signal"), \
                    mock.patch.object(setup_window, "_no_core_dump"):
                self.assertEqual(setup_window._work(), 0)
            self.assertEqual(called.call_args.args[0] if patched == "uninstall" else True, True)
            self.assertEqual((said[-1]["how"], said[-1]["notes"]), ("done", ["a note"]))
        self.assertEqual(said[-1]["missing"], [["x", "y"]])


# ---------------------------------------------------------------------- the window

class Screen:
    """An X server for the tests. Nothing opens on the screen of the person who runs them."""
    process: subprocess.Popen | None = None
    why = ""

    @classmethod
    def start(cls) -> str:
        """Why there is none, '' when there is one."""
        if cls.why or setup_window.Gtk:
            return cls.why
        display = os.environ.get("LTFA_TEST_DISPLAY", "")
        if not LINUX or importlib.util.find_spec("gi") is None:
            cls.why = "needs Linux, GTK 3 and PyGObject (python3-gi)"
        elif not display and not shutil.which("Xvfb"):
            cls.why = "needs Xvfb (xvfb)"
        else:
            for _ in range(0 if display else 10):           # two that start at the same time can choose the same number, and one of them ends
                cls.stop()
                out, into = os.pipe()
                cls.process = subprocess.Popen(["Xvfb", "-displayfd", str(into), "-screen", "0", "1280x800x24"], pass_fds=[into], stderr=subprocess.DEVNULL)
                os.close(into)
                with open(out) as told:
                    number = told.readline()                    # the whole line: it ends when nobody reads its end
                if number.endswith("\n"):
                    display = f":{number.strip()}"
                    break
            os.environ.update(DISPLAY=display, GDK_BACKEND="x11", NO_AT_BRIDGE="1")
            os.environ.pop("WAYLAND_DISPLAY", None)
            cls.why = setup_window._load_gtk() if len(display) > 1 else "Xvfb did not start"
        return cls.why

    @classmethod
    def stop(cls) -> None:
        if cls.process:
            cls.process.terminate()
            cls.process.wait()


def tearDownModule() -> None:
    Screen.stop()


class Desk(contextlib.AbstractContextManager):
    """A made-up PC, and the window on it. was: the LTFA that is there. kept: the name of one that was uninstalled, whose data stayed.
    size: None for the window's own."""

    def __init__(self, was: Install | None = None, *, password: bool | None = True, root: str | None = None, status: dict | None = None, kept: str = "",
                 size: tuple[int, int] | None = (1280, 800)):
        self.was, self.kept, self.size, self.folder = was, kept, size, tempfile.TemporaryDirectory()
        home = {"HOME": self.folder.name, "XDG_CONFIG_HOME": "", "XDG_DATA_HOME": "", "XDG_STATE_HOME": "", "XDG_CURRENT_DESKTOP": "KDE"}
        self.orders: list[dict] = []
        self.status = status or {"state": "working", "problems": []}
        desk = self

        class StandIn:
            def __init__(self, order, post):
                desk.orders.append(json.loads(json.dumps(order)))
                self.answers, self.stopped, desk.job = [], 0, self

            def answer(self, message):
                self.answers.append(message)

            def stop(self):
                self.stopped += 1
        self.patches = [mock.patch.dict(os.environ, home), mock.patch.object(setup_window, "Job", StandIn), mock.patch.object(setup, "status", lambda: self.status),
                        mock.patch.object(setup_window.socket, "gethostname", lambda: "steamdeck"), mock.patch.object(rootpart, "has_password", lambda: password),
                        mock.patch.object(rootpart, "installed_version", lambda: root), mock.patch.object(program, "version", lambda *_: "2.2.0")]

    def __enter__(self):
        for patch in self.patches:
            patch.start()
        if self.was:
            store.save_settings(self.was.settings)
            store.save_secrets(self.was.secrets)
            store.save_pc(Pc("00000000-0000-4000-8000-000000000001", self.was.name))
            if self.was.tray:
                store.write_file(next(f for f in tray.files() if f.parent == paths.autostart_dir()), "")
        if self.kept:
            store.save_pc(Pc("00000000-0000-4000-8000-000000000001", self.kept))
        if self.kept or self.was and self.was.settings.mode == LOCAL:
            paths.influxdb_data_dir().mkdir(parents=True)
        self.closed = []
        self.w = setup_window.Window(lambda: self.closed.append(1))
        self.w.window.move(0, 0)
        if self.size:
            self.w.window.resize(*self.size)
        self.wait()
        self.w.window.get_window().focus(0)
        self.wait()
        return self

    def __exit__(self, *_):
        self.w.job = None
        self.w.close()
        self.wait()
        for patch in reversed(self.patches):
            patch.stop()
        self.folder.cleanup()

    def wait(self, seconds: float = 0.06) -> None:
        end = time.monotonic() + seconds
        while time.monotonic() < end or setup_window.Gtk.events_pending():
            setup_window.Gtk.main_iteration_do(False)
            time.sleep(0.001)

    # ---- what a person sees and does
    def widgets(self, kind: type | None = None, under: object = None) -> list:
        found, more = [], [under or self.w.window]
        while more:
            one = more.pop(0)
            if kind is None or isinstance(one, kind):
                found.append(one)
            if isinstance(one, setup_window.Gtk.Container):
                more = [c for c in one.get_children() if c.get_visible()] + more
        return found

    def text(self) -> str:
        return "\n".join(label.get_text() for label in self.widgets(setup_window.Gtk.Label))

    def title(self) -> str:
        return self.w.heading.get_text()

    def press(self, text: str) -> None:
        for button in self.widgets(setup_window.Gtk.Button, self.w.foot):
            if button.get_label() == text:
                assert button.get_sensitive(), text
                button.clicked()
                self.wait()
                return
        raise AssertionError(f"There is no button {text!r} on the page {self.title()!r}")

    def choose(self, field: str) -> None:
        self.w.fields[field].clicked()
        self.wait()

    def type(self, **values: str) -> None:
        for name, text in values.items():
            self.w.fields[name.replace("__", ".")].set_text(text)

    def key(self, name: str) -> None:
        Gdk = setup_window.Gdk
        event = Gdk.Event.new(Gdk.EventType.KEY_PRESS)
        event.key.window, event.key.keyval = self.w.window.get_window(), getattr(Gdk, f"KEY_{name}")
        event.key.hardware_keycode = Gdk.Keymap.get_for_display(Gdk.Display.get_default()).get_entries_for_keyval(event.key.keyval)[1][0].keycode
        event.set_device(Gdk.Display.get_default().get_default_seat().get_keyboard())
        setup_window.Gtk.main_do_event(event)
        self.wait(0.4 if name in ("Return", "space") else 0.02)         # GTK shows a button pressed for a moment, before it acts

    def hear(self, *messages: dict) -> None:
        for message in messages:
            self.w.heard(message)
        self.wait()


def step(name: str, state: str, detail: str = "", done: int = 0, size: int = 0) -> dict:
    return {"kind": "step", **asdict(setup.Step(name, setup.STEPS[name], state, detail, done, size))}


def asks(question: pcidentity.Question) -> dict:
    return json.loads(json.dumps({"kind": "ask", **asdict(question)}))


def ends(how: str, **more: object) -> dict:
    return {"kind": "end", "how": how, **more}


DONE = ends("done", pc="deck-oled", link="http://127.0.0.1:3000/d/example/canvas", missing=[
    ["frame rates of games", "the system services are not installed"], ["CPU power", "the system services are not installed"]],
    notes=["LTFA is made for SteamOS. On this system some parts may not work.",
           "Grafana's user is admin; its password is in /home/deck/.local/share/ltfa/grafana/secrets/admin-password"])
AT_WORK = [step("check", "done", "52.1 GB free, 2.9 GB needed"), step("download", "done", "Telegraf and PowerShell are in place"), step("program", "done", "version 2.2.0"),
           step("servers", "running", "grafana", 61_000_000, 214_000_000)]
PASSWORD = [step("servers", "done", "InfluxDB at http://127.0.0.1:8086, Grafana at http://127.0.0.1:3000"), step("services", "running", "The system asks for your password now")]
UNDONE = {"kind": "step", "name": "check", "title": "", "state": "undone", "detail": "What was there before is back. Still there: what InfluxDB and Grafana on this PC keep in "
          "/home/deck/.local/share/ltfa, for the next setup.", "done": 0, "size": 0}
BUSY = {"state": "problem", "problems": [setup.RUNNING]}
CUT = {"state": "problem", "problems": [f"The last setup was cut off. Run {paths.command_name()} setup to finish it."]}


def tour() -> list[tuple[str, dict, list]]:
    """Every page: the name of its picture, the PC, and how to get there."""
    def page(name: Page, problem: tuple | None = None, /, **values: object):
        def go(d: Desk) -> None:
            for key, value in values.items():
                d.w.answers.put(key.replace("__", "."), value)
            d.w.show(name, problem)
        return go

    def call(name: str, *arguments: object):
        return lambda d: getattr(d.w, name)(*arguments)

    def run(task: str, *messages: dict, do: str = "setup"):
        return lambda d: (d.w.run(task, {"do": do, "choices": {}}), d.hear(*messages))
    there = dict(mode=EXISTING, influx_url="http://192.0.2.10:8086", grafana_url="http://192.0.2.10:3000", major=1)
    own = there | dict(admin=False, influx_write__user="ltfa_writer", influx_read__user="ltfa_reader")
    first_, remote, here, kept = {}, {"was": REMOTE, "root": "2.2.0"}, {"was": HERE, "root": "2.2.0"}, {"kept": "deck-oled"}
    removing = [{"kind": "step", "name": n, "title": t, "state": s, "detail": "", "done": 0, "size": 0} for n, t, s in (
        ("tray", "Side menu, tray icon and control service", "done"), ("collector", "Collector", "done"), ("services", "System services (asks for your password)", "running"))]
    return [
        ("01-what-to-do", first_, []),
        ("02-on-this-pc", first_, [page(Page.LOCAL)]),
        ("03-influxdb-server", first_, [page(Page.INFLUX, ("influx_url", "Cannot reach InfluxDB at http://192.0.2.10:8086 (Connection refused). Check the address and that it is running."), **there)]),
        ("04-account-administrator", first_, [page(Page.ACCOUNT, **there)]),
        ("05-account-of-its-own", first_, [page(Page.ACCOUNT, **own)]),
        ("06-account-influxdb-2", first_, [page(Page.ACCOUNT, ("influx_admin.token", "Enter the token."), **there | {"major": 2, "org": "home"})]),
        ("07-grafana", first_, [page(Page.GRAFANA, **there)]),
        ("08-system-services", first_, [page(Page.SERVICES)]),
        ("09-system-services-no-password", {"password": False}, [page(Page.SERVICES)]),
        ("10-name", first_, [page(Page.NAME, ("name", "A name has letters, digits, hyphens, dots and underscores only."), naming=OWN, name="my deck")]),
        ("11-options", first_, [page(Page.OPTIONS, **there)]),
        ("12-summary-on-this-pc", first_, [page(Page.SUMMARY, lan=True)]),
        ("13-summary-existing", first_, [page(Page.SUMMARY, **there, influx_admin__user="admin", grafana__token="x")]),
        ("14-at-work", first_, [run("install", *AT_WORK)]),
        ("15-password", first_, [run("install", *AT_WORK, *PASSWORD)]),
        ("16-stop", first_, [run("install", *AT_WORK), call("close")]),
        ("17-question-known", first_, [run("install", asks(QUESTION))]),
        ("18-question-name-taken", first_, [run("install", asks(TAKEN))]),
        ("19-done", first_, [run("install", DONE)]),
        ("20-failed", first_, [run("install", *AT_WORK, UNDONE, ends("failed", text="The disk is full. Free some space and run this again."))]),
        ("21-stopped", first_, [run("install", UNDONE, ends("stopped"))]),
        ("22-installed", here, []),
        ("23-installed-cut-off", here | {"status": CUT}, []),
        ("24-settings-on-this-pc", here, [page(Page.SUMMARY)]),
        ("25-settings-existing", remote, [page(Page.SUMMARY)]),
        ("26-settings-account", remote, [page(Page.ACCOUNT)]),
        ("27-settings-name", remote, [page(Page.NAME)]),
        ("28-settings-other-servers", here, [page(Page.SERVERS, mode=EXISTING)]),
        ("29-repair", here, [call("repair")]),
        ("30-rescan", here, [call("rescan")]),
        ("31-uninstall", here, [call("uninstall"), lambda d: d.choose("data=True")]),
        ("32-uninstall-sure", here, [call("uninstall"), lambda d: d.choose("data=True"), lambda d: d.press("Uninstall...")]),
        ("33-uninstall-at-work", here, [run("uninstall", *removing, do="uninstall")]),
        ("34-uninstalled", here, [run("uninstall", ends("done", notes=["What was recorded stays in /home/deck/.local/share/ltfa."]), do="uninstall")]),
        ("35-on-this-pc-with-data", kept, [page(Page.LOCAL)]),
        ("36-fewer-days", kept, [page(Page.LOCAL, days="7")]),
        ("37-name-from-before", kept, [page(Page.NAME)]),
        ("38-summary-fewer-days", kept, [page(Page.SUMMARY, days="7")]),
        ("39-settings-fewer-days", here, [page(Page.SUMMARY, days="7")]),
        ("40-settings-options", here, [page(Page.OPTIONS, side_menu=True)]),
        ("41-settings-options-all", remote, [page(Page.OPTIONS, side_menu=True)]),
        ("42-summary-side-menu", first_, [page(Page.SUMMARY, side_menu=True)]),
        ("43-installed-setup-at-work", here | {"status": BUSY}, []),
    ]


class Shown(unittest.TestCase):
    def setUp(self):
        if why := Screen.start():
            self.skipTest(why)

    def desk(self, *arguments, **more) -> Desk:
        made = Desk(*arguments, **more)
        made.__enter__()
        self.addCleanup(made.__exit__)
        return made


class OnScreen(Shown):
    def test_a_first_install_from_its_beginning_to_its_end(self):
        d = self.desk()
        self.assertEqual(d.title(), "What do you want to do?")
        for page in (Page.LOCAL, Page.SERVICES, Page.NAME, Page.OPTIONS, Page.SUMMARY):
            d.press("Next >")
            self.assertEqual(d.title(), page.value)
        self.assertEqual(d.orders, [])
        d.press("Install")
        self.assertEqual(setup_window.unpack(d.orders[0]["choices"]), setup.Choices(
            mode=LOCAL, lan=False, dashboards=("Canvas", "Full"), system_services=True, tray=True))
        d.hear(*AT_WORK)
        self.assertIn("Grafana (61 of 214 MB)", d.text())
        d.hear(*PASSWORD)
        self.assertIn("Type your password into the system's window", d.text())
        d.hear(DONE)
        self.assertEqual(d.title(), "LTFA is set up")
        for part in ("records as deck-oled", "http://127.0.0.1:3000/d/example/canvas", "CPU power: the system services", "admin-password"):
            self.assertIn(part, d.text())
        with mock.patch.object(setup_window.Gio.AppInfo, "launch_default_for_uri") as opened:
            d.press("Open the dashboard")
        self.assertEqual(opened.call_args.args[0], DONE["link"])
        d.press("Close")
        self.assertEqual(d.closed, [1])

    def test_existing_servers_are_looked_for(self):
        d = self.desk()
        d.choose(f"mode={EXISTING}")
        d.press("Next >")
        d.press("Next >")
        self.assertIn("Enter a full address", d.text())
        d.type(influx_url="http://192.0.2.10:8086")
        with mock.patch.object(setup_window, "Influx", side_effect=setup.web.ClientError("Cannot reach it.")):
            d.press("Next >")
            d.wait(0.2)
        self.assertEqual(d.title(), "InfluxDB server")
        self.assertIn("Cannot reach it.", d.text())
        with mock.patch.object(setup_window, "Influx", return_value=mock.Mock(major=2)):
            d.press("Next >")
            d.wait(0.2)
        self.assertEqual(d.title(), "Account for InfluxDB")
        d.type(org="home", influx_admin__token=SECRET)
        d.press("Next >")
        d.type(grafana_url="http://192.0.2.10:3000", grafana__token=SECRET)
        for _ in range(4):
            d.press("Next >")
        self.assertEqual(d.title(), "Summary")
        self.assertNotIn(SECRET, d.text())
        d.press("Install")
        self.assertEqual(d.orders[0]["choices"]["influx_admin"]["token"], SECRET)
        d.hear(ends("failed", text="It may not write (--influx-admin-user)."))
        self.assertIn("It may not write.", d.text())
        self.assertNotIn(SECRET, d.text())
        d.press("Try again")                        # with the same answers
        self.assertEqual(d.orders[1], d.orders[0])
        d.hear(ends("failed", text="x"))
        d.press("< Back")                           # or with others: they are still there
        self.assertEqual(d.title(), "Summary")
        d.press("Install")
        d.hear(DONE)
        self.assertNotIn(SECRET, str(vars(d.w)) + str(d.w.answers.typed))

    def test_an_address_that_is_changed_during_the_look_up_is_asked_for_itself(self):
        d = self.desk()
        d.w.answers.put("mode", EXISTING)
        for works in (True, False):
            with self.subTest(works=works):
                d.w.show(Page.INFLUX)
                d.type(influx_url="http://192.0.2.10:8086")
                asked, go_on = [], threading.Event()

                def look(url, **_):
                    asked.append(url)
                    go_on.wait(10)
                    if not works:
                        raise web.ClientError("Cannot reach the old one.")
                    return mock.Mock(major=1)
                with mock.patch.object(setup_window, "Influx", look):
                    d.press("Next >")
                    d.type(influx_url="http://192.0.2.77:8086")
                    go_on.set()
                    d.wait(0.3)
                    self.assertEqual((d.title(), d.w.answers.major, asked), ("InfluxDB server", 0, ["http://192.0.2.10:8086"]))
                    self.assertNotIn("the old one", d.text())
                    self.assertNotIn("Looking for", d.text())
                    self.assertEqual(d.w.fields["influx_url"].get_text(), "http://192.0.2.77:8086")
                    d.press("Next >")
                    d.wait(0.3)
                self.assertEqual(asked[1:], ["http://192.0.2.77:8086"])
                self.assertEqual(d.title(), "Account for InfluxDB" if works else "InfluxDB server")

    def test_an_address_that_cannot_be_read_leaves_the_page_as_it_is(self):
        d = self.desk()
        d.w.answers.put("mode", EXISTING)
        d.w.show(Page.GRAFANA)
        fields = list(d.w.fields)
        for wrong in ("http://[fe80::1:3000", "http://[", "http://a:port"):
            d.type(grafana_url=wrong)
            d.press("Next >")
            self.assertEqual((d.title(), list(d.w.fields)), ("Grafana dashboard", fields))
            self.assertIn("Enter a full address such as http://192.168.1.10:3000.", d.text())
        d.w.show(Page.INFLUX)
        d.type(influx_url="http://[fe80::1:8086")
        d.press("Next >")
        self.assertIn("Enter a full address such as http://192.168.1.10:8086.", d.text())

    def test_the_choice_that_is_shown_is_the_answer(self):
        """Another PC was chosen, and then servers on this PC, where nobody can continue one."""
        d = self.desk()
        d.choose(f"mode={EXISTING}")
        d.w.show(Page.NAME)
        d.choose(f"naming={OTHER}")
        d.w.show(Page.SERVERS)
        d.choose(f"mode={LOCAL}")
        d.w.show(Page.NAME)
        self.assertNotIn(f"naming={OTHER}", d.w.fields)
        self.assertTrue(d.w.fields[f"naming={d.w.answers.naming}"].get_active())
        d.w.show(Page.SUMMARY)
        self.assertNotIn("another PC", d.text())
        d.press("Install")
        self.assertFalse(d.orders[0]["choices"]["another_pc"])
        d.hear(ends("failed", text="The database knows no other PC to continue with --continue-pc."))
        self.assertNotIn("--", d.text())

    def test_what_was_recorded_before_is_kept_unless_fewer_days_are_typed(self):
        for what, pc, go in (("a first install", {"kept": "deck-oled"}, "Install"), ("from existing servers", {"was": REMOTE, "kept": "deck-oled"}, "Apply")):
            with self.subTest(what):
                d = self.desk(**pc)
                d.w.show(Page.SERVERS)
                d.choose(f"mode={LOCAL}")
                d.press("Next >")
                self.assertEqual((d.title(), d.w.fields["days"].get_text()), ("InfluxDB and Grafana on this PC", ""))
                self.assertIn("is still on this PC", d.text())
                while d.title() not in ("Summary", "Settings"):
                    d.press("Next >")
                self.assertIn("as it is now", d.text())
                self.assertNotIn("for good", d.text())
                d.press(go)
                self.assertIsNone(d.orders[0]["choices"]["days"])
                d.hear(ends("failed", text="x"))
                self.assertIsNone(d.w.answers.days)
                d.press("< Back")
                d.w.show(Page.LOCAL)
                d.type(days="7")
                self.assertIn("older than 7 days is deleted from this PC for good", d.text())          # while it is typed
                d.type(days="0")
                self.assertNotIn("for good", d.text())
                d.type(days="7")
                d.w.show(Page.SUMMARY)
                self.assertRegex(d.text(), r"(?s)(Summary|Settings)\nWhat is older than 7 days is deleted from this PC for good.*Keep data")
                d.press(go)
                self.assertEqual(d.orders[1]["choices"]["days"], 7)

    def test_the_name_from_before_is_shown(self):
        d = self.desk(kept="deck-oled")
        d.w.show(Page.NAME)
        self.assertIn("Keep the name deck-oled", d.text())
        self.assertNotIn("steamdeck", d.text())
        d.w.show(Page.SUMMARY)
        self.assertIn("deck-oled", d.text())
        self.assertNotIn("steamdeck", d.text())

    def test_passwords_cannot_be_read_on_the_screen(self):
        d = self.desk(REMOTE)
        for page in (Page.ACCOUNT, Page.GRAFANA):
            d.w.show(page)
            hidden = [n for n, f in d.w.fields.items() if isinstance(f, setup_window.Gtk.Entry) and not f.get_visibility()]
            self.assertEqual(hidden, [n for n in d.w.fields if n.endswith((".password", ".token"))])
            self.assertTrue(hidden)
            for name in hidden:
                self.assertEqual(d.w.fields[name].get_text(), "")
            self.assertIn("leave it empty to keep the saved one", d.text())

    def test_texts_from_elsewhere_are_not_markup(self):
        d = self.desk()
        odd = "<b>a</b> & <span>"
        d.w.run("install", {"do": "setup", "choices": {}})
        q = asks(replace(QUESTION, text=odd, options=(pcidentity.Option("a", f"Continue {odd}", odd),), selected="a"))
        for message in (step("check", "done", odd), q, ends("done", pc=odd, link="", missing=[[odd, odd]], notes=[odd]),):
            d.hear(message)
            self.assertIn(odd, d.text())
            self.assertFalse([x for x in d.widgets(setup_window.Gtk.Label) if x.get_use_markup() or x.get_use_underline()])

    def test_the_question_which_pc_this_is(self):
        d = self.desk()
        d.w.run("install", {"do": "setup", "choices": {}})
        d.hear(asks(QUESTION))
        d.press("Go on")
        self.assertEqual(d.job.answers, [{"continue_pc": "deck-oled"}])
        d.hear({**step("pc", "running"), "detail": "Another PC stores its data as x. Give --pc-name y."}, asks(TAKEN))
        self.assertIn("Another PC stores its data as x.", d.text())
        self.assertNotIn("--pc-name", d.text())
        self.assertEqual(d.w.fields["name"].get_text(), "steamdeck-7f3a")
        d.type(name="my deck")
        d.press("Go on")
        self.assertIn("letters, digits", d.text())
        self.assertEqual(len(d.job.answers), 1)
        d.type(name="deck-2")
        d.press("Go on")
        self.assertEqual(d.job.answers[1], {"pc_name": "deck-2"})
        d.hear(asks(replace(QUESTION, reason="choose", selected=None)))
        d.press("Go on")
        self.assertIn("Choose one of them.", d.text())
        self.assertEqual(len(d.job.answers), 2)
        d.choose("pc=living-room")
        d.press("Go on")
        self.assertEqual(d.job.answers[2], {"continue_pc": "living-room"})

    def test_closing_while_setup_works_asks(self):
        d = self.desk()
        d.w.run("install", {"do": "setup", "choices": {}})
        d.hear(*AT_WORK)
        d.w.window.event(setup_window.Gdk.Event.new(setup_window.Gdk.EventType.DELETE))
        d.wait()
        self.assertIn("Setup is still working. Stop it?", d.text())
        self.assertEqual((d.closed, d.job.stopped), ([], 0))
        self.assertEqual(d.w.window.get_focus().get_label(), "Keep going")
        d.hear(step("servers", "running", "influxdb"), *PASSWORD)          # the question stays
        self.assertIn("Setup is still working. Stop it?", d.text())
        d.press("Keep going")
        self.assertIn("Type your password into the system's window", d.text())
        self.assertNotIn("Stop it?", d.text())
        d.key("Escape")
        d.press("Stop setup")
        self.assertEqual(d.job.stopped, 1)
        self.assertIn("Going back to what was there before", d.text())
        d.w.close()                                 # nothing to ask any more, and it is not left alone
        self.assertEqual(d.closed, [])
        d.hear(UNDONE, ends("stopped"))
        self.assertEqual(d.title(), "Setup was stopped")
        self.assertIn("What was there before is back.", d.text())
        d.w.close()
        self.assertEqual(d.closed, [1])

    def test_setup_that_ended_in_the_middle_says_so(self):
        d = self.desk()
        d.w.run("install", {"do": "setup", "choices": {}})
        d.hear(ends("lost"))
        self.assertEqual(d.title(), "Setup failed")
        self.assertIn("could not put things back", d.text())
        d = self.desk(HERE, status=CUT)
        d.wait(0.2)
        self.assertIn("The last setup was cut off. Repair the install to finish it.", d.text())
        d.press("Next >")                           # which is chosen already
        d.press("Repair")
        self.assertEqual(setup_window.unpack(d.orders[0]["choices"]), setup.Choices())

    def test_a_setup_that_works_on_without_its_window_is_not_repaired(self):
        d = self.desk(HERE, status=BUSY)
        d.wait(0.2)
        self.assertIn("LTFA 2.2.0 is being set up.", d.text())
        self.assertIn("Setup of LTFA is running. Wait until it is done.", d.text())
        self.assertNotRegex(d.text(), "needs attention|last setup")
        self.assertTrue(d.w.fields["do=change"].get_active())

    def test_the_side_menus_warning_is_beside_its_tick(self):
        """It is read before anything is turned on, and the choice reaches setup."""
        d = self.desk()
        d.w.show(Page.OPTIONS)
        d.wait(0.2)
        tick, said = d.w.fields["side_menu"], next(x for x in d.widgets(setup_window.Gtk.Label) if x.get_text() == sidemenu.warning())
        self.assertFalse(tick.get_active())
        (_, top), (_, under) = (x.translate_coordinates(d.w.window, 0, 0) for x in (tick, said))
        self.assertTrue(0 <= under - top - tick.get_allocated_height() <= 20, (top, under))
        d.choose("side_menu")
        d.press("Next >")
        self.assertIn("yes, through Steam's debugging port", d.text())
        d.press("Install")
        self.assertIs(d.orders[0]["choices"]["side_menu"], True)
        self.assertIs(setup_window.unpack(d.orders[0]["choices"]).side_menu, True)

    def test_settings(self):
        d = self.desk(HERE)
        d.press("Next >")
        self.assertEqual(d.title(), "Settings")
        d.choose("row 1")
        self.assertEqual(d.w.fields["days"].get_text(), "90")
        d.type(days="x")
        d.press("OK")
        self.assertIn("Enter a whole number of days", d.text())
        d.type(days="14")
        d.press("OK")
        self.assertIn("14 days", d.text())
        d.press("Apply")
        self.assertEqual(setup_window.unpack(d.orders[0]["choices"]), replace(Answers.of(HERE).choices(), days=14))
        d.hear(DONE)
        self.assertEqual(d.title(), "The settings are applied")

    def test_a_first_install_that_failed_can_be_finished(self):
        """It says so, begins with the repair, and has no hardware to scan again."""
        d = self.desk(status={"state": "not installed", "problems": [f"LTFA is not installed. What was chosen for it is kept. Run {paths.command_name()} setup to finish it."]})
        setup._keep_chosen(replace(HERE.settings, days=None, version="2.2.0"), Secrets(), dict(days=0, tray=False, place=[LOCAL, "pcmetrics"]))
        d.w.start()
        d.wait()
        self.assertIn("LTFA is not installed. What was chosen for it is kept. Repair the install to finish it.", d.text())
        self.assertNotIn("needs attention", d.text())
        self.assertEqual([n for n in d.w.fields if "=" in n], ["do=change", "do=install", "do=uninstall"])
        self.assertTrue(d.w.fields["do=install"].get_active())
        d.press("Next >")
        d.press("Repair")
        self.assertEqual(setup_window.unpack(d.orders[0]["choices"]), setup.Choices())
        d.w.job = None
        d.w.start()
        d.wait()
        d.choose("do=change")
        d.press("Next >")
        self.assertIn("forever", d.text())
        d.press("Apply")
        got = setup_window.unpack(d.orders[1]["choices"])
        self.assertEqual((got.mode, got.days, got.tray), (LOCAL, 0, False))

    def test_from_this_pc_to_servers_nothing_is_left_out(self):
        d = self.desk(HERE)
        d.w.show(Page.SERVERS)
        d.choose(f"mode={EXISTING}")
        self.assertIn("are removed then", d.text())
        d.press("< Back")
        d.press("Apply")
        self.assertEqual((d.title(), d.orders), ("InfluxDB server", []))

    def test_uninstall_asks_once_more(self):
        for data in (False, True):
            d = self.desk(HERE, root="2.2.0")
            d.choose("do=uninstall")
            d.press("Next >")
            d.choose(f"data={data}")
            d.press("Uninstall...")
            self.assertEqual(d.orders, [])
            self.assertIn("Remove LTFA and delete everything that was recorded on this PC?" if data else "Remove LTFA from this PC?", d.text())
            self.assertEqual(d.w.window.get_focus().get_label(), "Keep LTFA")
            d.key("Escape")
            self.assertEqual(d.orders, [])
            d.press("Uninstall...")
            d.press("Delete it all" if data else "Uninstall")
            self.assertEqual(d.orders, [{"do": "uninstall", "data": data}])
            self.assertNotIn("download", d.text())
            d.w.close()                             # half a removal helps nobody: it is not offered
            self.assertNotIn("Stop", d.text())
            self.assertEqual(d.closed, [])
            d.hear(ends("done", notes=["It stays."]))
            self.assertEqual(d.title(), "LTFA is removed")

    def test_damaged_settings_leave_the_uninstall(self):
        d = self.desk(HERE)
        paths.settings_file().write_text("{", encoding="utf-8")
        d.w.start()
        self.assertIn("settings.json cannot be read", d.text())
        self.assertEqual([n for n in d.w.fields if "=" in n], ["do=uninstall"])

    def test_a_late_answer_does_not_change_another_page(self):
        d = self.desk()
        got = []
        d.w.away(lambda: time.sleep(0.1), lambda *_: got.append(1))
        d.w.show(Page.LOCAL)
        d.wait(0.3)
        self.assertEqual(got, [])

    def test_every_page_fits_and_is_reached_with_arrow_keys_alone(self):
        """As with a controller: down leads to every field and every button, and right and left to those beside each other. The one with the
        focus can be seen. Targets are large."""
        Gtk = setup_window.Gtk
        for name, pc, steps in tour():
            with self.subTest(name), Desk(**pc) as d:
                for go in steps:
                    go(d)
                    d.wait()
                self.assertEqual(d.w.window.get_size(), (1280, 800))            # nothing makes it wider than the screen
                targets = [x for x in d.widgets(Gtk.Button) + d.widgets(Gtk.Entry) if x.get_sensitive() and x.is_sensitive()]
                for one in targets:
                    self.assertGreaterEqual(one.get_allocated_height(), 44, one)
                missed = set(targets)
                if not targets:
                    continue
                min(targets, key=lambda x: x.translate_coordinates(d.w.window, 0, 0)[1]).grab_focus()
                for key in ["Right", "Left", "Down"] * (len(targets) + 12) + ["Right"] * 5 + ["Left"] * 5:
                    d.wait(0.01)
                    focus = d.w.window.get_focus()
                    missed.discard(focus)
                    if focus and focus.get_ancestor(Gtk.ScrolledWindow):
                        _, y = focus.translate_coordinates(d.w.scroll, 0, 0)
                        self.assertTrue(-1 <= y <= d.w.scroll.get_allocated_height() - 20, (name, y))
                    d.key(key)
                self.assertEqual([x.get_label() if isinstance(x, Gtk.Button) else x for x in missed], [])

    def test_the_keyboard_alone(self):
        d = self.desk()
        d.key("Down")
        d.key("Return")
        self.assertEqual((d.w.answers.mode, d.title()), (EXISTING, "What do you want to do?"))     # it chooses, and does not go on with another
        d.key("Up")
        d.key("space")
        self.assertEqual(d.w.answers.mode, LOCAL)
        d.press("Next >")
        d.key("Return")                             # in a field: on to the next page
        self.assertEqual(d.title(), "System services")
        d.key("Escape")
        self.assertEqual(d.title(), "InfluxDB and Grafana on this PC")
        d.key("Down")
        d.key("Return")
        self.assertEqual((d.w.answers.lan, d.title()), (True, "InfluxDB and Grafana on this PC"))

    def test_the_focus_can_be_seen(self):
        """On every kind of target, with a ring of its own colour around it."""
        Gdk = setup_window.Gdk

        def ring(d: Desk, one: object) -> tuple[int, int]:
            x, y = one.translate_coordinates(d.w.window, 0, 0)
            box = one.get_allocation()
            shot = Gdk.pixbuf_get_from_window(d.w.window.get_window(), x - 5, y - 5, box.width + 10, box.height + 10)
            data, width = shot.get_pixels(), shot.get_n_channels()
            return sum(data[n:n + 3] == b"\xf0\xa0\x20" for n in range(0, len(data) - 2, width)), box.width * 2
        for was in (None, HERE):                    # the first page, before a key was pressed
            with self.subTest(was), Desk(was) as d:
                d.wait(0.5)
                self.assertGreater(*ring(d, d.w.window.get_focus()))
        for pc, page, name in ((None, Page.SERVERS, f"mode={EXISTING}"), (None, Page.SERVERS, f"mode={LOCAL}"), (None, Page.LOCAL, "days"), (None, Page.LOCAL, "lan"),
                               (HERE, Page.SUMMARY, "row 2")):
            with self.subTest(name), Desk(pc) as d:
                d.w.show(page)
                seen = []
                for one in (d.w.go, d.w.fields[name]):
                    one.grab_focus()
                    d.wait(0.5)
                    seen.append(ring(d, d.w.fields[name]))
                self.assertEqual(seen[0][0], 0)
                self.assertGreater(*seen[1])


class AtItsOwnSize(Shown):
    """As the window opens, without a resize: 980x680, on a screen of 1280x800."""

    def test_no_page_and_no_question_makes_the_window_larger(self):
        """Or the buttons, and the question in their place, would be below the edge of the screen. It would also stay that large."""
        Gtk = setup_window.Gtk

        def look(d: Desk, name: str) -> None:
            d.wait(0.1)
            (width, height), least = d.w.window.get_size(), d.w.window.get_preferred_size()[0]
            self.assertEqual((width, height), (980, 680), name)
            self.assertLessEqual((least.width, least.height), (980, 600), name)
            if "side_menu" in d.w.fields:            # all of it is seen: the side menu's warning is as long as the choice itself
                bar = d.w.scroll.get_vadjustment()
                self.assertLessEqual(bar.get_upper(), bar.get_page_size(), name)
            foot = [d.w.foot, d.w.status, *d.widgets(Gtk.Button, d.w.foot)]
            for one in foot:
                (x, y), box = one.translate_coordinates(d.w.window, 0, 0), one.get_allocation()
                self.assertTrue(x >= 0 and y >= 0 and x + box.width <= width and y + box.height <= height, (name, x, y, box.width, box.height))
        for name, pc, steps in tour():
            with self.subTest(name), Desk(**pc, size=None) as d:
                look(d, "its beginning")
                for go in steps:
                    go(d)
                    look(d, name)
                if d.w.job and not d.w.confirming and d.w.task != "uninstall":          # every page of a setup at work can be closed
                    d.w.close()
                    self.assertIn("Stop it?", d.text())
                    look(d, name + ", stop?")
                    d.press("Stop setup")
                    look(d, name + ", stopping")
                elif d.w.confirming:
                    d.key("Escape")
                    look(d, name + ", no")

    def test_ctrl_c_and_the_end_of_the_session_end_the_window(self):
        """ltfa settings in a terminal, with the handlers of the command around it, and the window alone."""
        linux = str(Path(__file__).resolve().parent.parent)
        script = f"""
import sys
sys.path.insert(0, {linux!r})
from ltfa import cli, setup_window
class Window(setup_window.Window):
    def __init__(self, closed):
        super().__init__(closed)
        setup_window.GLib.idle_add(lambda: print("open", flush=True))
setup_window.Window = Window
sys.exit(cli.main(["settings"]) if sys.argv[1] == "command" else setup_window.main())
"""
        for number, how in ((signal.SIGINT, "command"), (signal.SIGTERM, "command"), (signal.SIGHUP, "command"), (signal.SIGINT, "window")):
            with self.subTest(number, how=how), tempfile.TemporaryDirectory() as home:
                env = os.environ | {"HOME": home, "XDG_CONFIG_HOME": "", "XDG_DATA_HOME": "", "XDG_STATE_HOME": "", "DBUS_SESSION_BUS_ADDRESS": "unix:path=/nowhere"}
                with subprocess.Popen([sys.executable, "-IBc", script, how], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env) as window:
                    try:
                        self.assertEqual(window.stdout.readline(), "open\n")
                        window.send_signal(number)
                        _, said = window.communicate(timeout=20)
                    finally:
                        window.kill()
                self.assertNotIn("Traceback", said)
                self.assertEqual(window.returncode, 0)


class Opening(unittest.TestCase):
    @unittest.skipUnless(LINUX, "needs Linux")
    def test_without_gtk_or_a_screen_it_says_what_to_do(self):
        linux = str(Path(__file__).resolve().parent.parent)
        for code, want in (("sys.modules['gi'] = None", "needs GTK 3"), ("pass", "GTK 3 |There is no screen")):
            script = f"import sys; sys.path.insert(0, {linux!r}); {code}; from ltfa import setup_window; sys.exit(setup_window.main())"
            # Without the names GTK still tries the desktop's usual Wayland socket, and would open a window there.
            env = {k: v for k, v in os.environ.items() if k not in ("DISPLAY", "WAYLAND_DISPLAY")} | {"GDK_BACKEND": "x11"}
            done = subprocess.run([sys.executable, "-IBc", script], capture_output=True, text=True, env=env, timeout=30, check=False)
            self.assertEqual(done.returncode, setup_window.NO_WINDOW)
            self.assertRegex(done.stderr, want)
            self.assertRegex(done.stderr, r'set LTFA up in a terminal instead: /usr/bin/python3 ".*/ltfa/__main__.py" setup')

    @unittest.skipUnless(LINUX, "needs Linux")
    def test_not_as_root(self):
        with mock.patch.object(os, "geteuid", lambda: 0), contextlib.redirect_stderr(io.StringIO()) as said:
            self.assertEqual(setup_window.main(), 1)
        self.assertIn("without sudo", said.getvalue())


def pictures(folder: Path) -> int:
    if why := Screen.start():
        print(why)
        return 1
    Gdk = setup_window.Gdk
    folder.mkdir(parents=True, exist_ok=True)
    for name, pc, steps in tour():
        with Desk(**pc) as d:
            for go in steps:
                go(d)
                d.wait(0.1)
            d.wait(0.3)
            root = Gdk.get_default_root_window()
            Gdk.pixbuf_get_from_window(root, 0, 0, 1280, 800).savev(str(folder / f"{name}.png"), "png", [], [])
            bar = d.w.scroll.get_vadjustment()
            print(name, "scrolls" if bar.get_upper() > bar.get_page_size() + 1 else "")
    return 0


if __name__ == "__main__":
    if sys.argv[1:2] == ["--pictures"]:
        code = pictures(Path(sys.argv[2]))
        Screen.stop()
        sys.exit(code)
    unittest.main()
