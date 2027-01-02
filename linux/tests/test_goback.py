"""The way back as a whole: setup fails, is killed or has no space left, at every step with every kind of changed choice, and then
everything is as it was.

setup.py, localstack.py, collector.py, program.py, dashboards.py and both HTTP clients are the real ones. Stand-ins: systemd, the two
servers and the disk (fake_servers.py), the downloads, PowerShell, the sensors and the part that runs as root. The same with real servers:
the parts "back", "moves", "cut" and "drive" of live_setup.py. What may differ afterwards has to be in the table at the top of setup.py,
and named by setup.

Two rules are checked after every run, whatever it was (assert_rules):
- No account is deleted while the settings on this PC, its collector or a datasource in Grafana still sign in with it.
- Going back needs no new space: it works just as well when not one more file can be written.

Each class takes some seconds and shares nothing with the others, so they can run at the same time:
    for c in $(grep -o "^class [A-Za-z]*" tests/test_goback.py | cut -c7-); do python3 -m unittest tests.test_goback.$c & done; wait
"""
import contextlib
import copy
import errno
import json
import os
import random
import re
import shutil
import socket
import time
import unittest
from collections.abc import Callable
from datetime import UTC, datetime
from pathlib import Path
from unittest import mock

from ltfa import collector, control, dashboards, downloads, localstack, paths, pcidentity, program, rootpart, setup, setup_window, sidemenu, tray
from ltfa import http as web
from ltfa import settings as store
from ltfa.localstack import GRAFANA
from ltfa.settings import EXISTING, LOCAL, Login
from ltfa.setup import Choices, SetupError
from tests.fake_servers import BOARD, SERVER, World, stamp
from tests.test_setup import Home

POSIX = os.name == "posix"
HOST = setup.socket.gethostname()
X_ID = "1f0e6c1a-5a51-4c7e-9a10-3b1f5b0c2d4e"
NOTE, CHOSEN = "setup-undo.json", "setup-chosen.json"
WHAT_WAS_CHOSEN = "what was chosen for this setup"                       # as setup names that file when a first install failed
CUT_OFF = "The last setup was cut off. Run ~/.local/bin/ltfa setup to finish it."
# What is on a PC only while a setup runs, or after one that was cut off.
OF_A_RUN = re.compile(r"ltfa-before|ltfa-servers|setup-undo|localstack-undo|/\.setup-|/\.new-|/\.before-|\.(back|part)$")
# Of these, in the data folders, only the names are compared: they hold what was recorded.
RECORDED = re.compile(r"ltfa/(influxdb|grafana)/(data|meta)[^/]*$")
OLD, NEW = {"influxdb": "1.13.2", "grafana": "13.4.1"}, {"influxdb": "1.13.3", "grafana": "13.5.0"}
FULL = OSError(errno.ENOSPC, os.strerror(errno.ENOSPC))


class Killed(BaseException):
    """The run ends here, without a chance to clean up."""


@unittest.skipUnless(POSIX, "setup needs Linux")
class Back(Home):
    def setUp(self):
        super().setUp()
        self.kind = None
        self.use(mock.patch.dict(os.environ, {"XDG_RUNTIME_DIR": str(self.home / "run")}))
        self.world = world = World()
        self.versions = {"telegraf": "1", "powershell": "7", **OLD}
        for number in ("2.0.0", "2.1.0"):                   # two packages, small ones: they are copied at every run
            tree = self.home.parent / f"package-{number}"
            for name in ("ltfa", "root", "src/scripts"):
                (tree / name).mkdir(parents=True)
                (tree / name / "file").write_text(f"of {number}")
            (tree / "dependencies.json").write_text("{}")
            (tree / "src/VERSION").write_text(number)

        def fetch(name, into, progress=None):
            folder = into / f"{name}-{self.versions[name]}"
            if not folder.exists():
                folder.mkdir(parents=True)
            return folder

        def generate(scan, into, host, kinds, powershell, files, datasource):
            made = {}
            for kind in kinds:
                made[kind] = into / dashboards.FILES[kind]
                made[kind].write_text(json.dumps({"uid": f"{kind}-{host}".lower(), "title": kind, "panels": [datasource, program.version(files), self.content],
                                                  "templating": {"list": [{"name": "host", "type": "constant", "query": host}]}}))
            return dashboards.Made(made, [])
        self.content = "first"

        def root(version: Callable[[], str | None]):
            def act(*_):
                world.root = version()
                return []
            return act
        quick = {name: getattr(pcidentity, name) for name in ("ensure_key", "read_database")}         # they pause for seconds
        for what, changes in ((web, {"send": world.send}), (program, {"HERE": self.home.parent / "package-2.0.0"}),
                              (collector, {"systemctl": world.systemctl, "hardware": lambda: ("CPU", "GPU"), "wait_for_services": lambda: [],
                                           "missing": lambda services: [], "scan": lambda into, tree: into.write_text('{"readings": [{"reading": "cpu_total_usage"}]}')}),
                              (control, {"_reload_bus": lambda: None}), (tray, {"_has_panel": lambda: False}),
                              (localstack, {"_systemctl": world.systemctl, "_ask_influxdb": world.ask_influxdb, "_check_system": lambda: None, "_apart": lambda pid: True,
                                            "_listeners": lambda ipv4=False: {}, "_healthy": lambda url: GRAFANA in world.active, "_sockets": lambda pid: set(),
                                            "_listening": lambda pid: set(range(3000, 3100)), "_new_token": lambda url, password: "token",
                                            "_grafana_up": lambda: world.grafana() if GRAFANA in world.active else None}),
                              (downloads, {"fetch": fetch, "pins": lambda: {n: downloads.Pin(n, v, "", "", 1, "", "bin/" + n) for n, v in self.versions.items()}}),
                              (dashboards, {"generate": generate}), (setup, {"ARRIVE": 2}),
                              (pcidentity, {n: lambda *a, real=real: real(*a, pause=lambda s: None) for n, real in quick.items()}),
                              (rootpart, {"installed_version": lambda: world.root, "install_root_part": root(program.version), "update_root_part": root(program.version),
                                          "remove_root_part": root(lambda: None), "has_password": lambda: True,
                                          "service_states": lambda: {s: "active" for s in rootpart.SERVICES}})):
            self.use(mock.patch.multiple(what, **changes))
        self.use(mock.patch.object(collector.time, "sleep", lambda s: None))
        self.use(mock.patch.object(os, "fsync", lambda handle: None))
        monotonic = iter(range(10**9))
        self.use(mock.patch.object(collector.time, "monotonic", lambda: next(monotonic) / 10))

    def use_version(self, number: str) -> None:
        """From here on setup is the one of this package, with the servers that are pinned in it."""
        program.HERE = self.home.parent / f"package-{number}"
        self.versions |= NEW if number == "2.1.0" else OLD

    # ------------------------------------------------------------------ what there is

    def files(self) -> dict[str, str]:
        """Every file by its path, without the programs in tools/. Of what was recorded only the names."""
        found, top = {}, str(self.home)
        for folder, folders, names in os.walk(top):
            inside = folder[len(top) + 1:]
            if inside.endswith("ltfa/tools"):
                folders.clear()
                continue
            for name in [n for n in folders if os.path.islink(f"{folder}/{n}") or RECORDED.search(f"{inside}/{n}")]:
                found[f"{inside}/{name}"] = os.readlink(f"{folder}/{name}") if os.path.islink(f"{folder}/{name}") else "recorded"
                folders.remove(name)
            for name in names:
                path = f"{folder}/{name}"
                if os.path.islink(path):
                    found[f"{inside}/{name}"] = os.readlink(path)
                elif not name.endswith(".lock"):
                    with open(path, encoding="utf-8", errors="replace") as file:
                        found[f"{inside}/{name}"] = file.read()
        return found

    def picture(self) -> dict[str, object]:
        """Everything that setup can change, but for the recorded values and when a registration was written."""
        servers = {"this PC": (self.world.here, self.world.board), "elsewhere": (self.world.influx[SERVER], self.world.boards[BOARD])}
        files = self.files()
        found = {"files": files, "modes": {n: (self.home / n).stat().st_mode & 0o777 for n in files if "secret" in n or n.endswith(CHOSEN)},
                 "runs": {u for u in self.world.active}, "starts": {u for u, state in self.world.enabled.items() if state == "enabled"},
                 "services": self.world.root, "status": store.load_settings() and setup.status()["state"]}
        if GRAFANA not in self.world.active:                # it reads the file that localstack wrote, which is in files, at its next start
            self.world.board.datasources.pop("PC Metrics", None)
        for name, (influx, board) in servers.items():
            found |= {f"{name}: accounts": copy.deepcopy(influx.users), f"{name}: rights": dict(influx.grants), f"{name}: history": dict(influx.databases),
                      f"{name}: datasources": copy.deepcopy(board.datasources), f"{name}: folders": dict(board.folders),
                      f"{name}: dashboards": {uid: ({k: v for k, v in versions[-1]["dashboard"].items() if k != "version"}, versions[-1]["meta"])
                                              for uid, versions in board.dashboards.items()},
                      f"{name}: PCs": {db: {(p.name, p.id, p.mark, p.model, p.current) for p in pcidentity.known_pcs(
                          pcidentity.Database(True, tuple(x for x in points if x["_"] == "wtf_pc")), datetime.now(UTC))} for db, points in influx.points.items()}}
        return found

    def assert_same(self, before: dict, after: dict, left: str) -> None:
        """Nothing differs but what setup named, by the words of the table in setup.py."""
        for what, was in before.items():
            now = after[what]
            if was == now:
                continue
            if what == "services" and "system services" in left:
                continue
            new = {k: v for k, v in now.items() if was.get(k, None) != v} if isinstance(now, dict) else now - was if isinstance(now, set) else now
            gone = {k: v for k, v in was.items() if k not in now} if isinstance(was, dict) else was - now if isinstance(was, set) else was
            self.assertFalse(gone, f"{what}: gone")
            if what.endswith("history") and "the new length of history" in left:
                continue
            if what.endswith(("history", "PCs", "rights")):           # of databases that are new, or names
                for key, value in new.items():
                    database = key[1] if what.endswith("rights") else key
                    if what.endswith("rights") and f"the InfluxDB account {key[0]}" in left or what.endswith("PCs") and f"this PC's registration in the database {key}" in left:
                        continue
                    if f"the new database {database}" in left or "what InfluxDB and Grafana on this PC keep" in left and what.startswith("this PC"):
                        continue
                    if what.endswith("PCs"):
                        self.assertLessEqual(was[key], value, f"{what}: {key}")           # the PCs of before still count
                    names = {p[0] for p in value - was[key]} if what.endswith("PCs") else set()
                    self.assertTrue(names and all(f"the name {n} in the database {database}" in left for n in names), f"{what}: {key} {value} against {was.get(key)}")
                continue
            if what.endswith(("folders", "dashboards")) and "the new dashboards and folders in Grafana" in left:
                continue                                    # Grafana did not answer
            if what.endswith("folders"):
                self.assertTrue(all(f"the folder {title} in Grafana" in left for title in new.values()), (new, left))
                continue
            if what.endswith("dashboards"):
                new = {k: v for k, v in new.items() if f"the new dashboard {k} in Grafana" not in left}
            if what.endswith(("accounts", "datasources")) and what.startswith("elsewhere"):
                named = "the InfluxDB account {}" if what.endswith("accounts") else "the datasource {} in Grafana"
                new = {k: v for k, v in new.items() if k in was or named.format(k) not in left}
            if what.startswith("this PC") and "what InfluxDB and Grafana on this PC keep" in left:
                continue
            if what in ("files", "modes"):
                new = {n: v for n, v in new.items() if not (n.endswith("ltfa/pc.json") and n not in was and "the name " in left)
                       and not ("what InfluxDB and Grafana" in left and re.search("ltfa/(influxdb|grafana)", n))
                       and not (n.endswith(".newer") and "what the newer version had made of its data" in left)
                       and not ("newer than before" in left and re.search(r"(state\.json|user/ltfa-(influxdb|grafana)\.service)$", n))
                       and not (n.endswith(f"ltfa/{CHOSEN}") and WHAT_WAS_CHOSEN in left)}
            self.assertFalse({k: (was.get(k), v) for k, v in new.items()} if isinstance(new, dict) else new, f"{what}: new or other")

    def assert_rules(self, ended: bool = True) -> None:
        """What holds after every run, and ended: one that was not cut off."""
        world, used = self.world, []
        settings, secrets = store.load_settings(), store.load_secrets()
        if settings and settings.influx_url:
            accounts = world.influx[SERVER].users if settings.influx_url == SERVER else world.here.users
            used += [(accounts, login.user, login.password, "the settings") for login in (secrets.influx_write, secrets.influx_read) if login]
            self.assertLessEqual({*settings.accounts}, accounts.keys(), "the settings name an account that is gone")
        if collector.UNIT in world.active:
            conf, user, password = world.sender
            used.append((world.influx[SERVER].users if conf["outputs"]["influxdb"][0]["urls"] == [SERVER] else world.here.users, user, password, "the collector"))
        for board in (world.board, *world.boards.values()):
            used += [(world.influx[SERVER].users if d["url"] == SERVER else world.here.users, d["user"], d["secureJsonData"]["password"], f"the datasource {d['name']}")
                     for d in board.datasources.values()]
        for accounts, user, password, where in used:
            self.assertEqual(accounts.get(user, ["gone"])[0], password, f"{where} cannot sign in as {user}")
        chosen = paths.data_dir() / CHOSEN
        if chosen.exists():
            self.assertEqual(chosen.stat().st_mode & 0o777, 0o600)
        if ended:
            self.assertFalse([n for n in self.files() if OF_A_RUN.search(n)], "left behind by setup")
            self.assertFalse(settings and chosen.exists(), "an install that works needs no file with what was chosen for it")

    # ------------------------------------------------------------------ installs, and choices that change them

    def elsewhere(self, **more) -> dict:
        return dict(influx_url=SERVER, grafana_url=BOARD, grafana=Login(token="g"), influx_admin=Login("root", "r00t")) | more

    def other_pc(self) -> None:
        """A PC called server, off since yesterday, in every database there is."""
        for influx in (self.world.here, self.world.influx[SERVER]):
            for database in influx.databases:
                influx.points[database].append({"_": "wtf_pc", "host": "server", "time": stamp(time.time() - 86400), "id": X_ID, "platform": "linux",
                                                "os_name": "server", "hardware": "ab" * 32, "model": "Other; Other", "version": "1.9.0"})
                influx.values[database].append(("server", time.time() - 86400))

    def install(self, mode: str, paused: bool = False) -> None:
        setup.run(Choices(**(self.elsewhere() if mode == EXISTING else dict(mode=LOCAL, days=0))))
        self.other_pc()
        if paused:
            setup.pause()
        for influx in (self.world.here, self.world.influx[SERVER]):
            influx.shortened.clear()

    def changes(self, mode: str) -> dict[str, dict]:
        """Every kind of choice that an install can be changed with."""
        drive = self.home.parent / "drive"
        drive.mkdir(exist_ok=True)
        both = {"none": {}, "another PC": dict(continue_pc="server"), "a new name": dict(pc_name="new-name"), "dashboards": dict(dashboards=("Phone", "AllPCs")),
                "without the system services": dict(system_services=False)}
        if mode == LOCAL:
            return both | {"shorter": dict(days=1), "shared": dict(lan=True), "a new database": dict(database="games"),
                           "other servers": self.elsewhere(), "all": dict(days=1, lan=True, database="games", pc_name="new-name", dashboards=("Full",))}
        return both | {"a new database": self.elsewhere(database="games"), "this PC": dict(mode=LOCAL), "a drive": dict(mode=LOCAL, data_folder=drive),
                       "its own sign-in": dict(influx_read=Login("root", "r00t")),
                       "all": self.elsewhere(database="games", continue_pc="", pc_name="new-name", dashboards=("Full", "Case"), days=5)}

    def as_new(self, mode: str, paused: bool = False) -> None:
        """Another PC, as it is after an install, with other servers. Of the same kind as the last one it is a copy of that."""
        kept = self.home.parent / "kept"
        if self.kind != (mode, paused):
            self.doCleanups()
            self.setUp()
            if mode:
                self.install(mode, paused)
            self.kind, kept, self.world_then = (mode, paused), self.home.parent / "kept", copy.deepcopy(self.world)
            shutil.copytree(self.home, kept, symlinks=True)
        else:
            for folder in (self.home, self.home.parent / "drive"):
                shutil.rmtree(folder, ignore_errors=True)
            shutil.copytree(kept, self.home, symlinks=True)
            self.world.__dict__ = copy.deepcopy(self.world_then).__dict__
            localstack._undoable = False
        self.use_version("2.0.0")
        self.content = "second"                             # the next dashboards differ

    # ------------------------------------------------------------------ a run that does not get through

    def cut_off(self, run: Callable[[], object]) -> None:
        """This run is killed by whatever raises Killed in it, and the next one is a process of its own."""
        with mock.patch.object(setup._Run, "_failed", lambda run, e: (_ for _ in ()).throw(e)), self.assertRaises(Killed):
            run()
        localstack._undoable = False
        self.assert_rules(ended=False)

    def fails(self, step: str, choices: dict, error: BaseException, half: bool = False) -> str:
        """What setup names as still there when this step fails after its work. FULL: because the disk is full from then on.
        half: going back does not get through either."""
        real, said = getattr(setup._Run, "_" + step), []

        def worse(run):
            with contextlib.suppress(setup._Skip):
                real(run)
            if error is FULL:
                self.world.disk.fill()
                with open(self.home / "one more", "w"):
                    pass
            raise error
        with mock.patch.object(setup._Run, "_" + step, worse):
            if isinstance(error, Killed):
                self.cut_off(lambda: setup.run(Choices(**choices), said.append))
                return ""
            with self.world.disk.watched() if error is FULL else contextlib.nullcontext(), self.assertRaises((SetupError, type(error))) as caught:
                setup.run(Choices(**choices), said.append)
        self.world.disk.empty()
        if error is FULL:
            self.assertRegex(str(caught.exception), "The disk is full. Free some space and run this again")
        self.assertEqual("failed too" in str(caught.exception), half, caught.exception)
        return said[-1].detail if said and said[-1].state == "undone" else ""

    def works_again(self, choices: dict) -> str:
        """The same setup once more: nothing that is still there is in its way. Returns its notes."""
        notes = " ".join(setup.run(Choices(**choices)).notes)
        self.assertEqual(setup.status()["state"], "working")
        self.assert_rules()
        return notes


class Cases(Back):
    """What the classes below try with one kind of install each."""

    def check_failures(self, mode: str, names: list[str] | None = None, paused: bool = False) -> None:
        for name in names or self.changes(mode):
            for step in setup.STEPS:
                for error in (SetupError("made up"), FULL, *([KeyboardInterrupt()] if step in ("servers", "collector", "commit") else [])):
                    with self.subTest(mode, change=name, step=step, error=error, paused=paused):
                        self.as_new(mode, paused)
                        choices, before = self.changes(mode)[name], self.picture()
                        left = self.fails(step, choices, error)
                        self.assert_same(before, self.picture(), left)
                        self.assert_rules()
                        for influx in (self.world.here, self.world.influx[SERVER]):
                            self.assertFalse(influx.shortened if step != "commit" else [], "the history was shortened")
                        self.works_again(choices)

    def check_killed(self, mode: str, names: list[str] | None = None, paused: bool = False) -> None:
        """Killed at a step, and then a later setup without choices fails: early, late, and when the disk is full by then."""
        for name in names or self.changes(mode):
            for step in setup.STEPS:
                if step == "check":
                    continue                                # nothing is changed by it
                for then, error in (("download", FULL), ("verify", SetupError("made up"))) if name in ("none", "all", "other servers", "this PC") else (("verify", FULL),):
                    with self.subTest(mode, change=name, killed=step, then=then, error=error, paused=paused):
                        self.as_new(mode, paused)
                        choices, before = self.changes(mode)[name], self.picture()
                        self.fails(step, choices, Killed())
                        self.assertEqual(setup.status()["problems"][:1], [CUT_OFF])
                        killed = self.picture()
                        # Values that arrived in time, or after it: see _has_recorded. Otherwise it goes back to before the first.
                        works = step in ("verify", "publish", "commit")
                        again = {k: v for k, v in choices.items() if k in ("influx_admin", "data_folder")}      # neither is stored
                        left = self.fails(then, again, error)
                        now = self.picture()
                        if works:                           # status goes on saying so
                            self.assertTrue((paths.data_dir() / NOTE).exists())
                            for one in (killed, now):
                                for what in ("files", "modes"):
                                    one[what] = {n: v for n, v in one[what].items() if not OF_A_RUN.search(n) and not n.endswith(".newer")}
                            self.assert_same({**killed, "services": "2.0.0"}, now, left)
                        else:
                            self.assert_same(before, now, left)
                        self.assert_rules(ended=not works)
                        notes = self.works_again(choices)
                        unused = {u for u in self.world.influx[SERVER].users if u.startswith("ltfa_")} - {*store.load_settings().accounts}
                        self.assertFalse({u for u in unused if u not in notes + left}, "accounts left behind without a word")


class OwnServersFail(Cases):
    def test_an_install_with_its_own_servers_is_as_it_was(self):
        self.check_failures(LOCAL)


class OtherServersFail(Cases):
    def test_an_install_with_other_servers_is_as_it_was(self):
        self.check_failures(EXISTING)


class PausedFail(Cases):
    def test_a_paused_install_is_as_it_was(self):
        self.check_failures(LOCAL, ["none", "all", "other servers"], paused=True)
        self.check_failures(EXISTING, ["none", "all", "this PC"], paused=True)


class OwnServersKilled(Cases):
    def test_an_install_with_its_own_servers_is_as_it_was(self):
        self.check_killed(LOCAL)


class OtherServersKilled(Cases):
    def test_an_install_with_other_servers_is_as_it_was(self):
        self.check_killed(EXISTING)


class PausedKilled(Cases):
    def test_a_paused_install_is_as_it_was(self):
        self.check_killed(LOCAL, ["none", "all"], paused=True)
        self.check_killed(EXISTING, ["this PC"], paused=True)


class Upgrades(Back):
    """To a version with other servers pinned in it. An older Grafana cannot use the data of a newer one."""

    KINDS = ((LOCAL, "none"), (LOCAL, "all"), (LOCAL, "other servers"), (EXISTING, "none"), (EXISTING, "this PC"))

    def installed(self) -> None:
        """The command on this PC is used: the version that it starts."""
        self.use_version(program.current())

    def test_one_that_fails_leaves_the_old_version_and_its_servers(self):
        for mode, name in self.KINDS:
            for step in setup.STEPS:
                for error in (SetupError("made up"), FULL):
                    with self.subTest(mode, change=name, step=step, error=error):
                        self.as_new(mode)
                        choices, before = self.changes(mode)[name], self.picture()
                        self.use_version("2.1.0")
                        left = self.fails(step, choices, error)
                        self.assert_same(before, self.picture(), left)
                        self.assertNotIn("newer than before", left)
                        self.assert_rules()
                        self.installed()
                        self.works_again({})                # the old version can still repair and change everything
                        self.use_version("2.1.0")
                        self.works_again(choices)

    def test_one_that_was_killed_and_then_fails(self):
        for mode, name in self.KINDS:
            for step in list(setup.STEPS)[1:-3]:            # from verify on it works, and counts
                for then, error in (("download", SetupError("made up")), ("verify", FULL)):
                    with self.subTest(mode, change=name, killed=step, then=then, error=error):
                        self.as_new(mode)
                        choices, before = self.changes(mode)[name], self.picture()
                        self.use_version("2.1.0")
                        self.fails(step, choices, Killed())
                        # Only servers that ran as the newer version stay one, as people may have used them, and that is said.
                        newer = mode == LOCAL and name != "other servers" and step not in ("download", "program")
                        admin = {k: v for k, v in choices.items() if k == "influx_admin"}
                        half = newer and name == "all" and error is FULL
                        left = self.fails(then, admin, error, half)
                        if half:                            # the one exception: their settings from before have to be written for the newer ones
                            self.assert_rules(ended=False)
                            self.assertEqual(setup.status()["problems"], [CUT_OFF])
                            left = self.fails("download", admin, SetupError("made up"))             # now there is space
                        self.assert_same(before, self.picture(), left)
                        self.assert_rules()
                        self.assertEqual("newer than before" in left, newer, left)
                        self.installed()
                        if newer:
                            with self.assertRaisesRegex(SetupError, "Install a newer LTFA"):
                                setup.run(Choices())
                            self.assert_same(before, self.picture(), left)
                        else:
                            self.works_again({})
                        self.use_version("2.1.0")
                        self.works_again(choices)

    def test_status_gives_advice_that_works_after_one_that_was_killed(self):
        """It says: run ltfa setup. That is the installed command, which is the old one until the new one is in its place."""
        for mode, name in self.KINDS:
            for step in list(setup.STEPS)[1:]:
                with self.subTest(mode, change=name, killed=step):
                    self.as_new(mode)
                    self.use_version("2.1.0")
                    self.fails(step, self.changes(mode)[name], Killed())
                    self.installed()
                    self.assertEqual(program.version(), "2.0.0" if step == "download" else "2.1.0")
                    got = setup.status()
                    self.assertEqual((got["version"], got["problems"][0]), (program.version(), CUT_OFF))
                    self.works_again(dict(influx_admin=Login("root", "r00t")) if name == "other servers" else {})     # it asks for that
                    self.assertEqual(setup.status()["version"], program.version())


class OtherChoices(Back):
    """A run that was killed is finished with other choices than it had."""

    def finished(self, first: dict, then: dict) -> None:
        for step in list(setup.STEPS)[1:]:
            with self.subTest(killed=step):
                self.as_new(EXISTING)
                old = {*store.load_settings().accounts}
                self.fails(step, first, Killed())
                notes = self.works_again(then)              # and every datasource still has its account: assert_rules
                s = store.load_settings()
                unused = {u for u in self.world.influx[SERVER].users if u.startswith("ltfa_")} - {*s.accounts}
                self.assertFalse({u for u in unused if u not in notes}, "accounts left behind without a word")
                for d in self.world.boards[BOARD].datasources.values():
                    # Once the killed run worked, its datasource is that of an install before this one, as PC Metrics is.
                    if d["name"] not in ("PC Metrics", s.datasource) and step not in ("verify", "publish", "commit"):
                        self.assertIn(d["name"], notes)
                # What the killed run made only for this PC is gone again.
                if "influx_admin" in then and step not in ("verify", "publish", "commit"):
                    self.assertFalse([u for u in unused - old if u.endswith("_write")])
                # Another PC can use the database of the killed run.
                for database in {d["jsonData"]["dbName"] for d in self.world.boards[BOARD].datasources.values()}:
                    self.uses(database)
                said = " ".join(setup.uninstall())
                reads = {d["user"] for d in self.world.boards[BOARD].datasources.values() if d["uid"] == s.datasource_uid} - {"root"}
                self.assertFalse({u for u in reads if u not in said}, "the account that Grafana goes on reading with")

    def uses(self, database: str) -> None:
        """A setup of another PC asks Grafana for this database."""
        client = setup.Grafana(BOARD, "g")
        uid = client.ensure_datasource(SERVER, database, 1)
        ask = setup._through_grafana(client, Login(token="g"), setup.Settings(influx_url=SERVER, database=database, datasource_uid=uid))
        self.assertTrue(setup._answers(ask, 1), f"no PC can read {database}")

    def test_with_a_sign_in_of_ones_own_for_reading(self):
        self.finished(self.elsewhere(database="games"), self.elsewhere(database="games", influx_read=Login("root", "r00t")))

    def test_with_another_database(self):
        self.finished(self.elsewhere(database="games"), self.elsewhere(database="second"))

    def test_with_the_database_from_before(self):
        self.finished(self.elsewhere(database="games"), self.elsewhere(database="pcmetrics"))

    def test_without_grafana(self):
        self.finished(self.elsewhere(database="games"), self.elsewhere(database="second", grafana_url=""))

    def test_with_servers_on_this_pc(self):
        self.finished(self.elsewhere(database="games"), dict(mode=LOCAL))

    def test_killed_twice(self):
        for step in ("servers", "collector", "publish"):
            with self.subTest(killed=step):
                self.as_new(EXISTING)
                self.fails(step, self.elsewhere(database="games"), Killed())
                self.fails(step, self.elsewhere(database="second"), Killed())
                notes = self.works_again(self.elsewhere(database="third"))
                unused = {u for u in self.world.influx[SERVER].users if u.startswith("ltfa_")} - {*store.load_settings().accounts}
                self.assertFalse({u for u in unused if u not in notes}, "accounts left behind without a word")

    def test_an_uninstall_names_everything_that_stays(self):
        """Also the accounts of the install from before the killed run, which only its note knows."""
        for mode, name in ((EXISTING, "a new database"), (EXISTING, "this PC"), (LOCAL, "other servers")):
            for step in list(setup.STEPS)[1:]:
                with self.subTest(mode, change=name, killed=step):
                    self.as_new(mode)
                    self.fails(step, self.changes(mode)[name], Killed())
                    notes = " ".join(setup.uninstall())
                    self.assertFalse({u for u in self.world.influx[SERVER].users if u.startswith("ltfa_") and u not in notes}, notes)
                    self.assertFalse({d for d in self.world.boards[BOARD].datasources if d not in notes and d != "PC Metrics"}, notes)
                    self.assertFalse([n for n in self.files() if OF_A_RUN.search(n)], "left behind")


class AnyRequest(Back):
    def test_any_request_can_fail(self):
        """To a server or to systemd, in the middle of a step. Either setup copes with it, or everything is as it was."""
        for mode, name, paused, every in ((EXISTING, "all", False, 1), (LOCAL, "all", False, 3), (EXISTING, "this PC", False, 4), (LOCAL, "other servers", True, 4)):
            self.as_new(mode, paused)
            begun = self.world.asked
            setup.run(Choices(**self.changes(mode)[name]))
            failed = 0
            for number in range(1, self.world.asked - begun + 1, every):
                with self.subTest(mode, change=name, request=number, paused=paused):
                    self.as_new(mode, paused)
                    choices, before, said = self.changes(mode)[name], self.picture(), []
                    self.world.asked, self.world.fail_at = 0, number
                    try:
                        setup.run(Choices(**choices), said.append)
                    except SetupError as error:
                        self.world.fail_at, failed = 0, failed + 1
                        self.assertNotIn("Going back to what was there failed", str(error))
                        self.assert_same(before, self.picture(), said[-1].detail)
                        self.assert_rules()
                    self.world.fail_at = 0
                    self.works_again(choices)
            self.assertGreater(failed, 10)

    def test_grafana_alone_goes_away(self):
        """Its datasource stays, and so the account that it reads with. Both are named, and not in the way of the same setup."""
        for name in ("a new database", "all"):
            for step in ("servers", "collector", "publish"):
                with self.subTest(change=name, step=step):
                    self.as_new(EXISTING)
                    choices, before, board = self.changes(EXISTING)[name], self.picture(), self.world.boards[BOARD]
                    real = setup._Run._failed

                    def gone(run, error):
                        board.down = True
                        real(run, error)
                    with mock.patch.object(setup._Run, "_failed", gone):
                        left = self.fails(step, choices, SetupError("made up"))
                    board.down = False
                    reads = board.datasources["PC Metrics 2"]["user"]
                    self.assertIn(reads, self.world.influx[SERVER].users)
                    for named in ("the datasource PC Metrics 2 in Grafana", f"the InfluxDB account {reads}"):
                        self.assertIn(named, left)
                    self.assertEqual("the new dashboards and folders in Grafana" in left, step == "publish")
                    self.assert_same(before, self.picture(), left)
                    self.assert_rules()
                    self.works_again(choices)


class NoSpace(Back):
    """A disk that is full from any moment on, as by a game that downloads meanwhile."""

    def check(self, mode: str, name: str, every: int, newer: bool = False) -> None:
        self.as_new(mode)
        if newer:
            self.use_version("2.1.0")
        with self.world.disk.watched():
            setup.run(Choices(**self.changes(mode)[name]))
        writes, failed = self.world.disk.writes, 0
        for number in range(1, writes + 1, every):
            with self.subTest(mode, change=name, full_at=number, of=writes, newer=newer):
                self.as_new(mode)
                choices, before, said, error = self.changes(mode)[name], self.picture(), [], None
                if newer:
                    self.use_version("2.1.0")
                self.world.disk.full_at = number
                with self.world.disk.watched():
                    try:
                        setup.run(Choices(**choices), said.append)
                    except SetupError as caught:
                        error = str(caught)
                self.world.disk.empty()
                if error:
                    failed += 1
                    self.assertNotIn("failed too", error)
                    self.assertEqual(error, "The disk is full. Free some space and run this again.")       # also when a server said something else
                    self.assert_same(before, self.picture(), said[-1].detail if said and said[-1].state == "undone" else "")
                    self.assert_rules()
                self.assertEqual(setup.status()["state"], "working")
                self.works_again(choices)
        self.assertGreater(failed, writes // every // 2)

    def test_at_any_moment_with_other_servers(self):
        self.check(EXISTING, "all", 1)

    def test_at_any_moment_with_its_own_servers(self):
        self.check(LOCAL, "all", 2)

    def test_at_any_moment_of_an_upgrade(self):
        self.check(LOCAL, "none", 2, newer=True)

    def test_at_any_moment_of_a_move(self):
        self.check(EXISTING, "this PC", 3)
        self.check(LOCAL, "other servers", 3)


class CutOffGoingBack(Back):
    """Killed while it goes back, at any moment of that: the next run goes on going back."""

    def check(self, mode: str, name: str, every: int, newer: bool = False) -> None:
        number, more = 1, True
        while more:
            with self.subTest(mode, change=name, moment=number, newer=newer):
                self.as_new(mode)
                choices, before, said = self.changes(mode)[name], self.picture(), []
                if newer:
                    self.use_version("2.1.0")
                count, real = [0], {n: getattr(os, n) for n in ("replace", "unlink")} | {"failed": setup._Run._failed, "systemctl": collector.systemctl}

                def moment() -> None:
                    count[0] += 1
                    if count[0] == number:
                        raise Killed

                def counted(act: Callable) -> Callable:
                    return lambda *a, **k: (moment(), act(*a, **k))[1]

                def failed(run, error):
                    with mock.patch.object(os, "replace", counted(real["replace"])), mock.patch.object(os, "unlink", counted(real["unlink"])), \
                            mock.patch.object(collector, "systemctl", counted(real["systemctl"])), mock.patch.object(localstack, "_systemctl", counted(real["systemctl"])):
                        real["failed"](run, error)
                with mock.patch.object(setup._Run, "_commit", mock.Mock(side_effect=SetupError("made up"))), mock.patch.object(setup._Run, "_failed", failed):
                    try:
                        setup.run(Choices(**choices), said.append)
                    except Killed:
                        pass
                    except SetupError:
                        more = False                        # it got to its end before this moment
                localstack._undoable = False
                self.assert_rules(ended=False)
                if number == 1:                             # not begun yet, and values have arrived: that install works, and stays
                    self.assertTrue((paths.data_dir() / NOTE).exists())
                elif more:
                    left = said[-1].detail if said[-1].state == "undone" else ""          # it was done but for clearing up
                    left += self.fails("download", {k: v for k, v in choices.items() if k == "influx_admin"}, SetupError("made up"))
                    if (paths.data_dir() / NOTE).exists():
                        self.fail("it did not go on going back")
                    self.assert_same(before, self.picture(), left)
                    self.assert_rules()
                    self.works_again(choices)
            number += every
        self.assertGreater(number, 20)

    def test_with_its_own_servers(self):
        self.check(LOCAL, "all", 2)

    def test_with_other_servers(self):
        self.check(EXISTING, "all", 1)

    def test_an_upgrade(self):
        self.check(LOCAL, "none", 2, newer=True)


class FirstInstall(Back):
    CHOICES = ((LOCAL, {}), (EXISTING, dict(database="games")))

    def first(self, mode: str, more: dict) -> dict:
        self.as_new("")
        return self.elsewhere(**more) if mode == EXISTING else {}

    def test_one_that_fails_leaves_only_what_it_names(self):
        for mode, more in self.CHOICES:
            for step in setup.STEPS:
                for error in (SetupError("made up"), FULL):
                    with self.subTest(mode, step=step, error=error):
                        choices, before = self.first(mode, more), self.picture()
                        left = self.fails(step, choices, error)
                        self.assert_same(before, self.picture(), left)
                        self.assert_rules()
                        self.works_again(choices)

    def test_one_that_was_killed_and_then_fails(self):
        for mode, more in self.CHOICES:
            for step in list(setup.STEPS)[1:-3]:
                for then, error in (("download", SetupError("made up")), ("verify", FULL)):
                    with self.subTest(mode, killed=step, then=then, error=error):
                        choices, before = self.first(mode, more), self.picture()
                        self.fails(step, choices, Killed())
                        left = self.fails(then, {k: v for k, v in choices.items() if k == "influx_admin"}, error)
                        self.assert_same(before, self.picture(), left)      # also the system services, which the first run installed
                        self.assert_rules()
                        self.works_again(choices)


class Single(Back):
    """Cases of their own."""

    def test_what_a_killed_run_made_elsewhere_is_named_without_an_administrator(self):
        """A later setup has no right to delete the accounts, and names them. With an administrator the next one does it."""
        for name in ("a new database", "all"):
            for step in ("servers", "collector", "dashboards"):
                with self.subTest(change=name, killed=step):
                    self.as_new(EXISTING)
                    choices, before = self.changes(EXISTING)[name], self.picture()
                    self.fails(step, choices, Killed())
                    left = self.fails("verify", {}, SetupError("made up"))
                    self.assertIn("the InfluxDB account ltfa_", left)
                    self.assert_same(before, self.picture(), left)
                    self.assertEqual(setup.status()["state"], "working")

    def test_a_full_disk_is_named_whoever_finds_it(self):
        """The program that reads the sensors, PowerShell and the servers tell it in words of their own."""
        self.install(LOCAL)
        before = self.picture()

        def scan(into, tree):
            self.world.disk.fill()
            raise collector.CollectorError("No sensor of this PC could be read. ^^^^^ File x.py, line 364, in scan json.dump(doc, file)")
        with mock.patch.object(collector, "scan", scan), self.world.disk.watched(), \
                self.assertRaisesRegex(SetupError, "^The disk is full. Free some space and run this again.$"):
            setup.run(Choices())
        self.world.disk.empty()
        self.assert_same(before, self.picture(), "")
        self.assert_rules()

    def test_servers_that_cannot_go_back_keep_their_own_note(self):
        """With it goes the copy of Grafana's data from before the upgrade."""
        self.install(LOCAL)
        before = self.picture()
        self.use_version("2.1.0")
        self.fails("program", {}, Killed())
        data = paths.data_dir()
        store.write_file(data / NOTE, json.dumps({**json.loads((data / NOTE).read_text()), "servers": True}))      # killed as it began with them
        with mock.patch.object(localstack, "_restore", side_effect=localstack.StackError("made up")):
            self.fails("verify", {}, SetupError("made up"), half=True)
        self.assertTrue((paths.grafana_data_dir() / "data.back").exists())
        localstack._undoable = False
        self.world.active.discard(GRAFANA)                  # once it ran, people may have used it, and it stays as it is
        left = self.fails("download", {}, SetupError("made up"))
        self.assert_same(before, self.picture(), left)
        self.assertNotIn("newer than before", left)
        self.assert_rules()

    def test_a_value_of_a_clock_that_was_ahead_stops_nothing(self):
        """Stored months from now, it would be the newest for months."""
        for mode in (LOCAL, EXISTING):
            with self.subTest(mode):
                self.as_new(mode)
                influx = self.world.here if mode == LOCAL else self.world.influx[SERVER]
                influx.values["pcmetrics"].append((HOST, time.time() + 90 * 86400))
                self.assertEqual(setup.status()["state"], "working")
                setup.run(Choices())
                self.assertEqual(setup.status()["state"], "working")
                self.world.sends = False
                influx.values["pcmetrics"] = [(HOST, time.time() - 500), (HOST, time.time() + 90 * 86400)]
                with self.assertRaisesRegex(SetupError, "No value of this PC arrived"):
                    setup.run(Choices())
                self.assertRegex(" ".join(setup.status()["problems"]), "50[0-9] seconds old")

    def test_a_drive_that_is_away_is_not_taken_for_deleted_data(self):
        drive = self.home.parent / "drive"
        drive.mkdir()
        setup.run(Choices(mode=LOCAL, data_folder=drive))
        drive.rename(self.home.parent / "away")
        before = self.picture()
        with self.assertRaisesRegex(SetupError, "drive/ltfa-influxdb, which is not there now.*Nothing was deleted"):
            setup.uninstall(remove_data=True)
        self.assert_same(before, self.picture(), "")
        self.assertIn(f"and {drive}/ltfa-influxdb. To delete it too", " ".join(setup.uninstall()))

    def test_a_shorter_history_comes_after_everything_else(self):
        self.install(LOCAL)
        setup.run(Choices(days=1))
        self.assertEqual((self.world.here.databases, self.world.here.shortened), ({"pcmetrics": "24h0m0s"}, ["pcmetrics"]))
        setup.run(Choices(days=0))
        self.world.sends, self.world.here.shortened = False, []
        with self.assertRaises(SetupError):
            setup.run(Choices(days=1))
        self.assertEqual((self.world.here.databases, self.world.here.shortened), ({"pcmetrics": "0s"}, []))

    def test_an_uninstall_names_the_accounts_that_stay(self):
        self.install(EXISTING)
        made = {u for u in self.world.influx[SERVER].users if u.startswith("ltfa_")}
        self.assertEqual(len(made), 2)
        notes = " ".join(setup.uninstall())
        for name in made:
            self.assertIn(name, notes)
        self.as_new(EXISTING)
        old = {u for u in self.world.influx[SERVER].users if u.startswith("ltfa_")}
        notes = " ".join(setup.run(Choices(**self.elsewhere(database="games"))).notes)         # and one that moves on those of before
        for name in old:
            self.assertIn(name, notes)

    def test_as_root_nothing_is_made(self):
        """With sudo -E the home folder is the user's: a lock file of root's in it would stop every later setup."""
        with mock.patch.object(os, "geteuid", lambda: 0):
            for action in (lambda: setup.run(Choices()), setup.rescan, setup.pause, setup.resume):
                with self.assertRaisesRegex(SetupError, "without sudo"):
                    action()
        self.assertEqual(os.listdir(self.home), [])


class OwnAddresses(Back):
    """An address given as an existing server leads to LTFA's own on this PC, which a setup with existing servers removes."""

    def test_it_is_refused_however_it_is_written(self):
        self.install(LOCAL)
        before, (influx, board) = self.picture(), (localstack._read_state(name)["port"] for name in ("influxdb", "grafana"))
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as one:       # which address this PC has to others; nothing is sent
            try:
                one.connect(("192.0.2.1", 9))
                own = one.getsockname()[0]
            except OSError:
                own = "127.0.0.1"
        hosts = ["localhost", "LocalHost", "127.0.0.1", HOST, own]
        with contextlib.suppress(OSError), socket.socket(socket.AF_INET6, socket.SOCK_STREAM) as one:
            one.bind(("::1", 0))
            hosts.append("[::1]")
        for host in hosts:
            for what, choices in (("InfluxDB at", dict(influx_url=f"http://{host}:{influx}")), ("Grafana at", dict(grafana_url=f"http://{host}:{board}/")),
                                  ("InfluxDB at .* and Grafana at", dict(influx_url=f"http://{host}:{influx}/", grafana_url=f"http://{host}:{board}"))):
                for more in (self.elsewhere(), {}):         # the other one is elsewhere, and nothing else was given
                    with self.subTest(host=host, what=what, more=bool(more)), \
                            self.assertRaisesRegex(SetupError, f"^{what} .* LTFA's own on this PC.*ltfa setup --local.*Nothing was changed"):
                        setup.run(Choices(**more | choices))
                    self.assertEqual(self.picture(), before)
        setup.run(Choices(mode=LOCAL))                      # as it says
        self.assert_same(before, self.picture(), "")
        self.assertEqual(setup.status()["state"], "working")

    def test_others_are_not(self):
        """Another server on this PC, one on another PC with the same port, and any once LTFA's own are gone."""
        self.install(LOCAL)
        port = localstack._read_state("influxdb")["port"]
        for url in (f"http://127.0.0.1:{port + 20}", f"http://192.0.2.1:{port}", f"http://nobody.invalid:{port}", SERVER, "http://localhost"):
            self.assertEqual(localstack.served_at(url), "", url)
        self.assertEqual(localstack.served_at(f"http://localhost:{port}"), "InfluxDB")
        setup.run(Choices(**self.elsewhere()))
        self.assertEqual(localstack.served_at(f"http://localhost:{port}"), "")


class RecordedValuesStay(Back):
    """Nothing that was recorded on this PC is deleted, and its history is not shortened, unless this very setup was told to."""

    def kept(self, days: str, database: str = "pcmetrics") -> None:
        self.assertEqual((self.world.here.databases[database], self.world.here.shortened), (days, []))
        now = store.load_settings()
        if now and now.mode == LOCAL and now.database == database:
            self.assertEqual(now.days, int(days.split("h")[0].rstrip("s")) // 24, "the settings say something else")
        self.assertIn(("server", self.then), self.world.here.values[database])

    def begin(self, **choices: object) -> None:
        setup.run(Choices(mode=LOCAL, **choices))
        self.then = time.time() - 400 * 86400
        for values in self.world.here.values.values():
            values.append(("server", self.then))
        self.world.here.shortened.clear()

    def test_installed_again_repaired_and_changed(self):
        self.begin(days=0)
        for choices in ({}, dict(lan=True), dict(mode=LOCAL, dashboards=("Full",)), dict(pc_name="other")):
            setup.run(Choices(**choices))
            self.kept("0s")
        for choices in ({}, dict(mode=LOCAL, lan=False)):
            setup.uninstall()
            setup.run(Choices(**choices))
            self.kept("0s")

    def test_to_existing_servers_and_back(self):
        self.begin(days=0)
        setup.run(Choices(**self.elsewhere(days=5)))
        self.kept("0s")
        setup.run(Choices(mode=LOCAL))
        self.kept("0s")
        setup.uninstall()
        setup.run(Choices(**self.elsewhere()))
        setup.run(Choices(mode=LOCAL))
        self.kept("0s")

    def test_another_database_has_a_length_of_its_own(self):
        self.begin(days=0)
        setup.run(Choices(database="games", days=7))
        self.kept("0s")
        for database, days in (("pcmetrics", "0s"), ("games", "168h0m0s"), ("pcmetrics", "0s")):
            setup.run(Choices(database=database))
            self.assertEqual((self.world.here.databases[database], self.world.here.shortened), (days, []))
        self.kept("0s")

    def test_a_length_that_was_set_by_hand_stays(self):
        self.begin()
        self.world.here.databases["pcmetrics"] = "0s"
        setup.run(Choices())
        self.kept("0s")

    def test_a_number_of_a_run_that_was_cut_off_or_failed_counts_no_more(self):
        """What somebody does next says nothing about it: a repair, for instance."""
        for step in list(setup.STEPS)[1:-1]:
            for after in (Killed(), SetupError("made up")):
                with self.subTest(step, after=type(after).__name__):
                    self.as_new("")
                    self.begin(days=0)
                    self.fails(step, dict(days=1), after)
                    self.kept("0s")
                    setup.run(Choices())
                    self.kept("0s")

    def test_the_number_that_was_chosen_counts(self):
        self.begin(days=0)
        setup.run(Choices(days=7))
        self.assertEqual((self.world.here.databases, self.world.here.shortened, store.load_settings().days), ({"pcmetrics": "168h0m0s"}, ["pcmetrics"], 7))
        setup.uninstall()
        setup.run(Choices(days=90))
        self.assertEqual((self.world.here.databases, store.load_settings().days), ({"pcmetrics": "2160h0m0s"}, 90))

    def test_when_fewer_days_delete_something(self):
        """What a page, and the command, has to say before."""
        was = setup.Settings(days=30)
        self.assertEqual(setup.deletes_older(Choices(days=7), was), "")     # nothing was recorded here
        paths.influxdb_data_dir().mkdir(parents=True)
        for days, then, want in ((7, was, True), (30, was, False), (31, was, False), (0, was, False), (7, None, True), (0, None, False), (500, None, True),
                                 (500, setup.Settings(days=0), True), (500, setup.Settings(), True), (7, setup.Settings(mode=EXISTING, days=5), True)):
            self.assertEqual(bool(setup.deletes_older(Choices(mode=LOCAL, days=days), then)), want, (days, then))
        self.assertTrue(setup.deletes_older(Choices(days=90, database="games"), was))       # whose length is not in the settings
        self.assertEqual(setup.deletes_older(Choices(), None), "")

    def test_data_on_a_drive_that_this_home_folder_does_not_know_yet_counts_too(self):
        """The system was reset, and somebody installs again with the drive that holds the old database."""
        self.as_new("")
        drive = self.home.parent / "drive"
        drive.mkdir()
        chosen = dict(mode=LOCAL, data_folder=drive, days=7)
        self.assertEqual(setup.deletes_older(Choices(**chosen), None), "")
        (drive / "ltfa-influxdb").mkdir()
        self.assertEqual(setup.deletes_older(Choices(**chosen), None), "")              # of a setup that was cut off: nothing is in it
        (drive / "ltfa-influxdb/meta").mkdir()
        self.assertIn("older than 7 days is deleted", setup.deletes_older(Choices(**chosen), None))
        for harmless in (chosen | dict(days=0), chosen | dict(days=None), chosen | dict(data_folder=self.home)):
            self.assertEqual(setup.deletes_older(Choices(**harmless), None), "")
        with mock.patch.object(Path, "iterdir", side_effect=PermissionError):           # what nobody can look at may be recorded data
            self.assertTrue(setup.deletes_older(Choices(**chosen), None))
        self.fails("download", chosen | dict(days=None), Killed())                      # the next setup goes on with that drive
        self.assertTrue(setup.deletes_older(Choices(days=7), store.load_settings()))

    def test_data_on_the_drive_of_an_install_that_failed_counts_too(self):
        self.as_new("")
        drive = self.home.parent / "drive"
        (drive / "ltfa-influxdb/meta").mkdir(parents=True)
        self.fails("program", dict(mode=LOCAL, data_folder=drive), SetupError("made up"))
        self.assertTrue(setup.deletes_older(Choices(days=7), store.load_settings()))


class CutOffFirstInstall(Back):
    """What was chosen for a first install that is cut off counts when it is finished, as far as nothing else is chosen then."""
    BEFORE_ITS_DATABASE = ("download", "program")

    def began(self, step: str, **choices: object) -> None:
        self.as_new("")
        self.fails(step, dict(mode=LOCAL, **choices), Killed())

    def test_the_days_of_history(self):
        for step in (*self.BEFORE_ITS_DATABASE, "servers", "pc", "collector"):
            for chosen, now, want in ((0, None, "0s"), (400, None, "9600h0m0s"), (None, None, "720h0m0s"), (0, 7, "168h0m0s"), (7, 0, "0s")):
                with self.subTest(step, chosen=chosen, now=now):
                    self.began(step, days=chosen)
                    self.assertEqual(setup.status()["problems"][:1], [CUT_OFF])
                    setup.run(Choices(days=now))
                    self.assertEqual((self.world.here.databases, store.load_settings().days), ({"pcmetrics": want}, int(want.split("h")[0].rstrip("s")) // 24))
                    if now is None:
                        self.assertEqual(self.world.here.shortened, [], "it was made with another length first")

    def test_status_names_no_address_that_is_missing(self):
        self.began("download")
        got = setup.status()
        self.assertEqual((got["influxdb"]["error"], got["problems"]), ("not set up yet", [CUT_OFF, "The collector is not running. To see why: journalctl --user -u ltfa-telegraf"]))

    def test_cut_off_again_and_again(self):
        self.began("download", days=0)
        self.fails("program", {}, Killed())
        self.fails("download", dict(lan=True), Killed())
        setup.run(Choices())
        self.assertEqual((self.world.here.databases, store.load_settings().lan), ({"pcmetrics": "0s"}, True))

    def test_the_length_belongs_to_its_database(self):
        """Also of a new one beside one that is there, which keeps its own."""
        setup.run(Choices(mode=LOCAL, days=90))
        self.fails("download", dict(database="games", days=0), Killed())
        setup.run(Choices())
        self.assertEqual(self.world.here.databases, {"pcmetrics": "2160h0m0s", "games": "0s"})
        self.began("download", days=0)
        setup.run(Choices(database="games"))
        self.assertEqual(self.world.here.databases, {"games": "720h0m0s"})

    def test_the_folder_for_the_data(self):
        """Or the database would be in the home folder, and nothing moves it later."""
        self.as_new("")
        drive, other = self.home.parent / "drive", self.home.parent / "other"
        for step in (*self.BEFORE_ITS_DATABASE, "servers"):
            with self.subTest(step):
                for folder in (drive, other):
                    shutil.rmtree(folder, ignore_errors=True)
                self.as_new("")
                drive.mkdir()
                self.fails(step, dict(mode=LOCAL, data_folder=drive), Killed())
                setup.run(Choices())
                self.assertEqual(paths.influxdb_data_dir().resolve(), drive.resolve() / "ltfa-influxdb")
                self.works_again({})
        self.as_new("")
        drive.mkdir(exist_ok=True)
        other.mkdir()
        self.fails("download", dict(mode=LOCAL, data_folder=drive), Killed())
        setup.run(Choices(data_folder=other))                                           # another choice counts
        self.assertEqual(paths.influxdb_data_dir().resolve(), other.resolve() / "ltfa-influxdb")

    def test_a_drive_that_is_away_by_then_is_named(self):
        self.as_new("")
        before, drive = self.picture(), self.home.parent / "drive"
        drive.mkdir()
        self.fails("download", dict(mode=LOCAL, data_folder=drive), Killed())
        drive.rmdir()
        with self.assertRaisesRegex(SetupError, "drive, is not there") as caught:
            setup.run(Choices())
        self.assert_same(before, self.picture(), " ".join(caught.exception.left))
        self.assert_rules()

    def test_the_name_and_what_starts_with_the_desktop(self):
        for step in (*self.BEFORE_ITS_DATABASE, "servers"):
            with self.subTest(step):
                self.began(step, pc_name="deck-oled", tray=False)
                self.assertEqual(setup.run(Choices()).pc, "deck-oled")
                self.assertFalse(tray._autostart().exists())
        self.began("publish", tray=False)                                               # it worked by then
        self.fails("verify", dict(tray=True), SetupError("made up"))                    # which does not count either
        setup.run(Choices())
        self.assertFalse(tray._autostart().exists())
        self.began("download", pc_name="deck-oled")
        self.assertEqual(setup.run(Choices(pc_name="other")).pc, "other")
        self.as_new(EXISTING)
        self.fails("download", dict(continue_pc="server"), Killed())
        self.assertEqual((setup.run(Choices()).pc, store.load_pc().id), ("server", X_ID))

    def test_on_servers_that_are_there_the_choices_for_this_pc_do_not_count(self):
        self.as_new("")
        drive = self.home.parent / "drive"
        drive.mkdir()
        self.fails("download", dict(mode=LOCAL, days=5, data_folder=drive), Killed())
        setup.run(Choices(**self.elsewhere(database="games")))
        self.assertEqual(self.world.influx[SERVER].databases["games"], "0s")
        self.assertEqual(list(drive.iterdir()), [])

    def test_the_window_shows_what_will_count(self):
        """Its summary is what somebody agreed to, and not what an install had that was never finished."""
        for chosen, want in (({}, ("30", HOST, True, False)), (dict(days=7, pc_name="deck-oled", tray=False, side_menu=True), ("7", "deck-oled", False, True))):
            for step in (*self.BEFORE_ITS_DATABASE, "servers", "verify"):
                for other in ({}, dict(side_menu=not want[3], tray=not want[2], days="90")):
                    with self.subTest(step, chosen=chosen, other=other):
                        self.as_new("")
                        (self.home / ".steam/steam").mkdir(parents=True, exist_ok=True)
                        self.fails(step, dict(mode=LOCAL, **chosen), Killed())
                        a = setup_window.Answers.of(setup_window.installed())
                        self.assertEqual((a.get("days"), a.name_now(), a.tray, a.side_menu), want)
                        for name, value in other.items():
                            a.put(name, value)
                        shown = a.get("days"), a.name_now(), a.tray, a.side_menu
                        pc = setup.run(a.choices()).pc
                        self.assertEqual((str(store.load_settings().days), pc, tray._autostart().exists(), sidemenu.is_on()), shown)

    def test_the_window_shows_what_is_when_days_of_a_database_that_is_there_were_not_applied(self):
        setup.run(Choices(mode=LOCAL, days=90))
        self.fails("download", dict(days=7), Killed())
        a = setup_window.Answers.of(setup_window.installed())
        self.assertEqual(a.get("days"), "90")
        setup.run(a.choices())
        self.assertEqual(self.world.here.databases, {"pcmetrics": "2160h0m0s"})

    def test_after_it_has_worked_or_was_removed_nothing_of_it_is_left(self):
        for end in (lambda: setup.run(Choices(days=90)), lambda: None):
            self.as_new("")
            self.fails("program", dict(mode=LOCAL, days=0, pc_name="deck-oled"), SetupError("made up"))
            self.assertTrue((paths.data_dir() / CHOSEN).exists())
            end()
            self.assertEqual((paths.data_dir() / CHOSEN).exists(), not setup.installed())
            setup.uninstall(remove_data=True)
            self.assertEqual(self.files(), {})
            here = self.world.here
            for what in (here.users, here.grants, here.databases, here.points, here.values):        # its data folder is gone
                what.clear()
            self.assertEqual(setup.run(Choices()).pc, HOST)
            self.assertEqual(self.world.here.databases, {"pcmetrics": "720h0m0s"})


class ChosenForAFirstInstall(Back):
    """It holds until an install has worked with it or something else is chosen: in a terminal and in the window, through any number of
    runs that are cut off or fail, and for both kinds of servers."""
    HERE = dict(lan=True, days=0, pc_name="deck-oled", system_services=False, tray=False, side_menu=True, dashboards=("Phone", "AllPCs"))

    def new(self) -> Path:
        self.as_new("")
        drive = self.home.parent / "drive"
        drive.mkdir(exist_ok=True)
        (self.home / ".steam/steam").mkdir(parents=True, exist_ok=True)
        return drive

    def window(self, **put: object) -> Choices:
        """What the window sends when it is opened now, these are changed in it, and the settings are applied."""
        a = setup_window.Answers.of(setup_window.installed())
        for name, value in put.items():
            a.put(name.replace("__", "."), value)
        return a.choices()

    def result(self) -> dict:
        """What the install that works now is like, in the words of the choices."""
        s = store.load_settings()
        found = dict(mode=s.mode, database=s.database, pc_name=store.load_pc().name, system_services=s.system_services, tray=tray._autostart().exists(),
                     side_menu=sidemenu.is_on(), dashboards=s.dashboards)
        if s.mode == EXISTING:
            return found | dict(influx_url=s.influx_url, grafana_url=s.grafana_url)
        days = self.world.here.databases[s.database]
        self.assertEqual(int(days.split("h")[0].rstrip("s")) // 24, s.days)
        folder = paths.influxdb_data_dir()
        return found | dict(lan=s.lan, days=s.days, data_folder=folder.resolve().parent if folder.is_symlink() else None)

    def assert_chosen(self, chosen: dict) -> None:
        got = self.result()
        self.assertEqual({name: got[name] for name in chosen}, chosen)
        self.assert_rules()
        self.assertEqual(setup.status()["problems"], [])

    def once_more(self, step: str, error: BaseException, order: dict, chosen: dict) -> None:
        """An order that fails, and then the same again, as "Try again" in the window does."""
        if step == "check":
            with mock.patch.object(setup._Run, "_check", side_effect=error), self.assertRaises(SetupError):
                setup.run(Choices(**order))
        else:
            self.fails(step, order, error)
        setup.run(Choices(**order))
        self.assert_chosen(chosen)

    def check_here(self, first: tuple[str, ...], steps: list[str]) -> None:
        for begun in first:
            for step in steps:
                for how, error in (("repair", SetupError("made up")), ("change", SetupError("made up")), ("repair", FULL)):
                    with self.subTest(cut_off=begun, fails=step, order=how, error=error):
                        chosen = dict(self.HERE, mode=LOCAL, data_folder=self.new())
                        self.fails(begun, chosen, Killed())
                        order = {} if how == "repair" else vars(self.window())
                        if (step, error) != ("check", FULL):
                            self.once_more(step, error, order, chosen)

    def test_cut_off_early_then_a_failure_in_each_step(self):
        self.check_here(("download", "program"), list(setup.STEPS))

    def test_cut_off_later_then_a_failure_in_each_step(self):
        self.check_here(("servers", "collector"), list(setup.STEPS))

    def test_a_failure_alone(self):
        for step in list(setup.STEPS)[1:]:
            for error in (SetupError("made up"), FULL, KeyboardInterrupt()):
                for how in ("repair", "change"):
                    with self.subTest(step, order=how, error=type(error).__name__):
                        chosen = dict(self.HERE, mode=LOCAL, data_folder=self.new())
                        self.assertIn(WHAT_WAS_CHOSEN, self.fails(step, chosen, error))
                        self.assertEqual(setup.status()["state"], "not installed")
                        self.assertIn("What was chosen for it is kept. Run ~/.local/bin/ltfa setup to finish it.", setup.status()["problems"][0])
                        setup.run(Choices() if how == "repair" else self.window())
                        self.assert_chosen(chosen)

    def test_what_the_checks_refuse_is_not_kept(self):
        """Nothing was changed, and that is what it says. What was chosen before counts on."""
        self.new()
        with self.assertRaisesRegex(SetupError, "may not write"):
            setup.run(Choices(influx_url=SERVER, influx_write=Login("nobody", "wrong-word")))
        self.assertEqual(self.files(), {})
        self.fails("program", dict(mode=LOCAL, days=0), SetupError("made up"))
        before = self.files()
        with self.assertRaisesRegex(SetupError, "may not write"):
            setup.run(Choices(influx_url=SERVER, influx_write=Login("nobody", "wrong-word")))
        self.assertEqual(self.files(), before)
        setup.run(Choices())
        self.assert_chosen(dict(mode=LOCAL, days=0))

    def test_any_number_of_runs_with_changing_choices(self):
        """Made-up people: each run is cut off or fails somewhere, in a terminal or in the window, and the last one goes through."""
        pool = dict(lan=(True, False), days=(0, 7, 90), pc_name=("deck-oled", "couch"), system_services=(True, False), tray=(True, False), side_menu=(True, False),
                    dashboards=(("Phone",), ("Canvas", "Full")))
        in_window = dict(days=("days", str), pc_name=("name", str), system_services=("services", bool), dashboards=("dashboards", set))
        for number in range(150):
            chance = random.Random(number)
            drive, story = self.new(), []
            chosen = dict(mode=LOCAL, lan=False, days=30, pc_name=HOST, system_services=True, tray=True, side_menu=False, dashboards=("Canvas", "Full"), data_folder=None)
            with self.subTest(number, story=story):
                for run in range(chance.randint(2, 5)):
                    given = {name: chance.choice(pool[name]) for name in chance.sample(sorted(pool), chance.randint(0, 3))}
                    chosen |= given
                    if run == 0:
                        given = given | dict(mode=LOCAL) | (dict(data_folder=drive) if chance.random() < 0.5 else {})
                        chosen |= given
                    if run and chance.random() < 0.5:
                        put = {in_window.get(name, (name, bool))[0]: in_window.get(name, (name, bool))[1](value) for name, value in given.items()}
                        given = vars(self.window(**put, **(dict(naming=setup_window.OWN) if "name" in put else {})))
                        story.append(("window", put))
                    else:
                        story.append(given)
                    step = chance.choice(list(setup.STEPS)[1:-3])
                    error = chance.choice((Killed(), SetupError("made up"), FULL, KeyboardInterrupt()))
                    story.append((step, type(error).__name__))
                    self.fails(step, given, error)
                setup.run(Choices() if chance.random() < 0.5 else self.window())
                self.assert_chosen(chosen)

    def test_in_the_same_window(self):
        """Its first install fails, one goes back in it and chooses otherwise, also what it had shown at first."""
        self.new()
        a = setup_window.Answers(days="0", tray=False, side_menu=True, naming=setup_window.OWN, name="deck-oled", lan=True)
        self.fails("servers", vars(a.choices()), SetupError("made up"))
        self.assertEqual(a.deletes(), "")
        for name, value in dict(days="30", tray=True, side_menu=False, naming=setup_window.KEEP, lan=False).items():
            a.put(name, value)
        setup.run(a.choices())
        self.assert_chosen(dict(mode=LOCAL, lan=False, days=30, pc_name=HOST, tray=True, side_menu=False))
        # The same in the settings of a setup that was cut off.
        self.new()
        self.fails("download", dict(self.HERE, mode=LOCAL), Killed())
        a = setup_window.Answers.of(setup_window.installed())
        shown = dict(days="0", tray=False, side_menu=True, naming=setup_window.KEEP, lan=True)
        self.assertEqual({name: a.get(name) for name in shown}, shown)
        for name, value in dict(days="7", tray=True, side_menu=False, naming=setup_window.OWN, name="couch", lan=False).items():
            a.put(name, value)
        self.fails("program", vars(a.choices()), SetupError("made up"))
        for name, value in shown.items():
            a.put(name, value)
        setup.run(a.choices())
        self.assert_chosen(dict(self.HERE, mode=LOCAL))

    def test_the_saved_sign_in_is_chosen_again_in_the_same_window(self):
        """An empty password stands for the one that was saved when the window opened, not for one that was typed there and failed."""
        self.new()
        self.fails("download", self.other_servers("own"), Killed())
        self.world.influx[SERVER].users["other"] = ["other-word", True]
        a = setup_window.Answers.of(setup_window.installed())
        a.put("influx_write.user", "other")
        a.put("influx_write.password", "other-word")
        self.fails("program", vars(a.choices()), SetupError("made up"))
        self.assertEqual(setup.chosen()[1].influx_write.user, "other")
        a.put("influx_write.user", "own")
        a.put("influx_write.password", "")
        setup.run(a.choices())
        self.assertEqual(store.load_secrets().influx_write, Login("own", "own-word"))

    def test_other_servers_are_chosen_then_and_nothing_else(self):
        """Dashboards, system services, tray icon and side menu hold for those too."""
        for error in (Killed(), SetupError("made up")):
            for first in (LOCAL, EXISTING):
                with self.subTest(first, error=type(error).__name__):
                    self.new()
                    both = dict(dashboards=("Phone",), system_services=False, tray=False, side_menu=True, pc_name="deck-oled")
                    places = {LOCAL: dict(mode=LOCAL), EXISTING: self.elsewhere()}
                    self.fails("program", places.pop(first) | both, error)
                    self.fails("download", {}, SetupError("made up"))
                    (then, place), = places.items()
                    setup.run(Choices(**place))
                    self.assert_chosen(both | dict(mode=then))

    def test_over_what_was_recorded_before_only_a_longer_history_counts_by_itself(self):
        """A shorter one deletes: the window shows it, with what it deletes, and a repair leaves it out."""
        for chosen, repaired in ((0, 0), (90, 90), (7, 30)):
            for how in ("repair", "change"):
                with self.subTest(chosen, order=how):
                    self.new()
                    setup.run(Choices(mode=LOCAL))
                    setup.uninstall()
                    self.world.here.shortened.clear()
                    self.fails("download", dict(mode=LOCAL, days=chosen), Killed())
                    self.fails("download", {}, SetupError("made up"))
                    a = setup_window.Answers.of(setup_window.installed())
                    self.assertEqual((a.get("days"), bool(a.deletes())), (str(chosen), chosen != 0))
                    setup.run(Choices() if how == "repair" else a.choices())
                    self.assert_chosen(dict(days=repaired if how == "repair" else chosen))

    def test_a_longer_history_on_the_chosen_drive_is_not_shortened_without_a_word(self):
        """Of an install before the system was reset: this home folder does not know it."""
        for how in ("repair", "change"):
            with self.subTest(how):
                drive = self.new()
                setup.run(Choices(mode=LOCAL, days=0, data_folder=drive))
                setup.uninstall()
                paths.influxdb_data_dir().unlink()
                self.world.here.shortened.clear()
                self.fails("download", dict(mode=LOCAL, days=7, data_folder=drive), Killed())
                a = setup_window.Answers.of(setup_window.installed())
                self.assertEqual(a.get("days"), "7")
                self.assertIn("older than 7 days is deleted", a.deletes())
                setup.run(Choices() if how == "repair" else a.choices())
                self.assertEqual(self.world.here.shortened, [] if how == "repair" else ["pcmetrics"])
                self.assert_chosen(dict(days=0 if how == "repair" else 7, data_folder=drive))

    def test_killed_at_any_moment_of_the_first_one(self):
        """As it writes its first files, too: either nothing was begun, or the next setup knows everything that was chosen."""
        for mode in (LOCAL, EXISTING):
            begun, more = 0, True
            for number in range(1, 200):
                if not more:
                    break
                with self.subTest(mode, moment=number):
                    drive = self.new()
                    chosen = dict(self.HERE, mode=LOCAL, data_folder=drive) if mode == LOCAL else self.other_servers("own")
                    count, real = [0], os.replace

                    def moment(source, target):
                        count[0] += 1
                        if count[0] == number:
                            raise Killed
                        real(source, target)
                    with mock.patch.object(os, "replace", moment):
                        try:
                            with mock.patch.object(setup._Run, "_failed", lambda run, e: (_ for _ in ()).throw(e)):
                                setup.run(Choices(**chosen))
                            more = False
                        except Killed:
                            localstack._undoable = False
                    if (paths.data_dir() / CHOSEN).exists() or setup.installed():
                        begun += 1
                        setup.run(Choices())
                        self.assert_chosen(chosen if mode == LOCAL else dict(mode=EXISTING, influx_url=SERVER, pc_name="deck-oled", dashboards=("Phone",), tray=False))
                    else:
                        self.assertEqual({n for n in self.files() if "ltfa-" not in n and not n.startswith(".local/share/ltfa/.setup-chosen.json.")}, set())
            self.assertFalse(more)
            self.assertGreater(begun, 10)

    def other_servers(self, sign: str) -> dict:
        """Existing servers, with a sign-in of ones own or an administrator's."""
        influx = self.world.influx[SERVER]
        influx.users["own"] = ["own-word", True]
        if sign == "own":                       # it only has to be there: nobody makes it without an administrator
            influx.databases["pcmetrics"], influx.points["pcmetrics"], influx.values["pcmetrics"] = "0s", [], []
        mine = dict(influx_write=Login("own", "own-word"), influx_read=Login("own", "own-word"), influx_admin=Login()) if sign == "own" else {}
        return self.elsewhere(**mine, pc_name="deck-oled", system_services=False, tray=False, side_menu=True, dashboards=("Phone",))

    def test_existing_servers(self):
        """Never others instead. Accounts that the cut-off run made are used again, or asked for again when an administrator's run deleted them."""
        for begun in ("download", "servers", "collector"):
            for step in setup.STEPS:
                for sign in ("own", "administrator"):
                    for how in ("repair", "change"):
                        with self.subTest(cut_off=begun, fails=step, sign_in=sign, order=how):
                            self.new()
                            given = self.other_servers(sign)
                            chosen = {k: v for k, v in given.items() if k not in ("influx_admin", "influx_write", "influx_read", "grafana")} | dict(mode=EXISTING)
                            self.fails(begun, given, Killed())
                            order = {} if how == "repair" else vars(self.window())
                            if sign == "administrator" and begun == "download":         # it is not stored, and no account was made yet
                                with self.assertRaisesRegex(SetupError, "Give one that can, or an administrator's"):
                                    setup.run(Choices(**order))
                                order |= dict(influx_admin=given["influx_admin"])
                            self.once_more(step, SetupError("made up"), order, chosen)

    def test_existing_servers_after_a_failure_alone(self):
        for step in list(setup.STEPS)[1:]:
            for sign in ("own", "administrator"):
                with self.subTest(step, sign_in=sign):
                    self.new()
                    given = self.other_servers(sign)
                    chosen = {k: v for k, v in given.items() if k not in ("influx_admin", "influx_write", "influx_read", "grafana")} | dict(mode=EXISTING)
                    self.fails(step, given, SetupError("made up"))
                    if sign == "administrator":
                        self.assertFalse([u for u in self.world.influx[SERVER].users if u.startswith("ltfa_")])
                        self.assertNotIn("ltfa_", self.files()[f".local/share/ltfa/{CHOSEN}"], "an account that is deleted")
                        with self.assertRaisesRegex(SetupError, "Give one that can, or an administrator's"):
                            setup.run(Choices())
                    setup.run(Choices(**(dict(influx_admin=given["influx_admin"]) if sign == "administrator" else {})))
                    self.assert_chosen(chosen)

    def test_an_account_that_could_not_be_deleted_is_not_forgotten(self):
        """A later setup uses it, deletes it or names it."""
        self.new()
        self.fails("servers", self.elsewhere(), Killed())
        made = {u for u in self.world.influx[SERVER].users if u.startswith("ltfa_")}
        self.fails("verify", {}, SetupError("made up"))                                 # without an administrator
        self.fails("verify", {}, SetupError("made up"))
        self.assertEqual(made, {u for u in self.world.influx[SERVER].users if u.startswith("ltfa_")})
        notes = " ".join(setup.uninstall())
        self.assertFalse({u for u in made if u not in notes})
        self.new()
        self.fails("servers", self.elsewhere(), Killed())
        made = {u for u in self.world.influx[SERVER].users if u.startswith("ltfa_")}
        self.fails("verify", {}, SetupError("made up"))
        notes = self.works_again(self.elsewhere(influx_write=Login("root", "r00t")))
        left = {u for u in self.world.influx[SERVER].users if u.startswith("ltfa_")} - {*store.load_settings().accounts}
        self.assertFalse({u for u in left if u not in notes})
        self.assertFalse({u for u in left if u.endswith("_write")})

    def test_sign_ins_are_kept_for_the_user_alone_and_only_until_it_works(self):
        for end in ("works", "uninstalled", "chosen otherwise"):
            for begun, error in (("program", Killed()), ("program", SetupError("made up")), ("verify", SetupError("made up"))):
                with self.subTest(end, begun=begun, error=type(error).__name__):
                    self.new()
                    given = self.other_servers("own") | dict(grafana=Login(token="board-word"))
                    self.fails(begun, given, error)
                    self.fails("download", {}, SetupError("made up"))

                    def holding() -> set[str]:
                        return {n for n, text in self.files().items() if "own-word" in text or "board-word" in text}
                    self.assertEqual(holding(), {f".local/share/ltfa/{CHOSEN}"})
                    self.assertEqual((paths.data_dir() / CHOSEN).stat().st_mode & 0o777, 0o600)
                    if end == "uninstalled":
                        setup.uninstall()
                        self.assertEqual(holding(), set())
                        continue
                    setup.run(Choices(**(dict(mode=LOCAL) if end == "chosen otherwise" else {})))
                    self.assertFalse((paths.data_dir() / CHOSEN).exists())
                    self.assertEqual(holding(), set() if end == "chosen otherwise" else {".config/ltfa/secrets.json", ".config/ltfa/telegraf-secrets/influx_password"})
                    self.assertFalse([n for n, mode in self.picture()["modes"].items() if mode & 0o077])
        # An administrator's is in no file.
        self.new()
        self.fails("program", self.elsewhere(), SetupError("made up"))
        self.assertNotIn("r00t", "".join(self.files().values()))

    def test_to_continue_another_pc(self):
        """What was answered to the question counts as chosen, and one that was not asked yet is asked."""
        ask = mock.Mock(return_value=pcidentity.Answer(continue_pc="server"))
        for step, asked in (("download", 1), ("servers", 1), ("collector", 0)):
            for error in (Killed(), SetupError("made up")):
                for how in ("repair", "change"):
                    with self.subTest(step, error=type(error).__name__, order=how):
                        self.new()
                        influx = self.world.influx[SERVER]
                        influx.databases["pcmetrics"], influx.points["pcmetrics"], influx.values["pcmetrics"] = "0s", [], []
                        self.other_pc()
                        real = setup.run
                        with mock.patch.object(setup, "run", lambda choices, *more: real(choices, *more, ask=ask)):
                            self.fails(step, self.elsewhere(another_pc=True, influx_admin=Login(), influx_write=Login("root", "r00t"), influx_read=Login("root", "r00t")), error)
                            ask.reset_mock()
                            order = Choices() if how == "repair" else self.window()
                            self.assertEqual(setup.run(order).pc, "server")
                        self.assertEqual((ask.call_count, store.load_pc().id), (asked, X_ID))

    def test_one_that_was_killed_after_it_worked_is_finished_as_chosen(self):
        for what, place, name in (("the note is gone", localstack, "finish"), ("before the tray", control, "install"), ("before the side menu", sidemenu, "install")):
            for how in ("repair", "change"):
                with self.subTest(what, order=how):
                    chosen = dict(self.HERE, mode=LOCAL, data_folder=self.new())
                    with mock.patch.object(place, name, side_effect=Killed):
                        self.cut_off(lambda: setup.run(Choices(**chosen)))
                    setup.run(Choices() if how == "repair" else self.window())
                    self.assert_chosen(chosen)

    def test_a_change_that_fails_then_leaves_what_was_chosen_first(self):
        """The install works by then, so the change is one of an install: it is gone when it fails."""
        for place, name in ((localstack, "finish"), (control, "install")):
            for given in (dict(tray=True, side_menu=False, days=90, dashboards=("Canvas",)), self.elsewhere(tray=True, side_menu=False, dashboards=("Canvas",))):
                with self.subTest(name, given=given):
                    chosen = dict(self.HERE, mode=LOCAL, data_folder=self.new())
                    with mock.patch.object(place, name, side_effect=Killed):
                        self.cut_off(lambda: setup.run(Choices(**chosen)))
                    self.fails("verify", given, SetupError("made up"))
                    self.assertNotIn("r00t", "".join(self.files().values()))
                    setup.run(Choices())
                    self.assert_chosen(chosen)


class CutOffWhileWriting(Back):
    """A file is written beside itself and then renamed: what a run that was cut off in between leaves is deleted by the next."""

    def leave(self, *files: Path) -> list[Path]:
        made = [f.with_name(f".{f.name}.{end}") for f, end in zip(files, ("u2oaipvx", "vnw7dt7q", "a_b_c_d1", "00000000") * len(files))]
        for path in made:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("half of it")
        return made

    def written(self) -> list[Path]:
        """Every file that setup writes so, in every folder it writes to."""
        copies = [f(path) for path in (paths.secrets_file(), paths.command()) for f in (lambda p: p, lambda p: store.kept(p, setup.BY))]
        return [*copies, paths.settings_file(), paths.data_dir() / NOTE, paths.data_dir() / "setup-undo.sent", paths.data_dir() / CHOSEN, *collector.files(),
                *control.files(), *tray.files(), sidemenu.files()[0], *localstack.files(), store.kept(paths.grafana_conf(), localstack.NOTED),
                paths.influxdb_data_dir() / "state.json", paths.influxdb_data_dir() / "secrets/ltfa_admin", paths.grafana_data_dir() / "secrets/token"]

    def test_the_next_setup_deletes_it(self):
        for mode in (LOCAL, EXISTING):
            with self.subTest(mode):
                self.as_new(mode)
                left = self.leave(*self.written())
                setup.run(Choices())
                self.assertEqual([str(p) for p in left if p.exists() and (mode == LOCAL or "/grafana/" not in str(p) and "/influxdb/" not in str(p))], [])

    def test_an_uninstall_deletes_it(self):
        for data in (False, True):
            with self.subTest(data=data):
                self.as_new(LOCAL)
                left = self.leave(*self.written())
                setup.uninstall(remove_data=data)
                self.assertEqual([str(p) for p in left if p.exists()], [])
                self.assertFalse(paths.config_dir().exists())
                if data:
                    self.assertEqual(self.files(), {})

    def test_sign_ins_of_a_run_that_was_killed_as_it_wrote_them(self):
        for end in ("setup", "uninstall"):
            with self.subTest(end):
                self.as_new(EXISTING)
                real = os.replace

                def killed(source, target):
                    if str(target).endswith("/secrets.json"):
                        raise Killed
                    real(source, target)
                with mock.patch.object(os, "replace", killed), mock.patch.object(os, "unlink", lambda *a, **k: None):
                    self.cut_off(lambda: setup.run(Choices(influx_write=Login("root", "r00t"))))
                self.assertTrue([n for n, text in self.files().items() if "r00t" in text])
                if end == "setup":
                    setup.run(Choices(influx_admin=Login("root", "r00t"), influx_read=Login("root", "r00t")))
                setup.uninstall()
                self.assertEqual([n for n, text in self.files().items() if "r00t" in text], [])
                self.assertFalse(paths.config_dir().exists())

    def test_what_is_not_of_setup_stays(self):
        self.as_new(LOCAL)
        config, units = paths.config_dir(), paths.user_units_dir()
        others = [config / ".secrets.json.swp", config / ".secrets.json.original1", config / "secrets.json.abcdefgh", config / ".secrets.json.ABCDEFGH",
                  config / ".notes.abcdefgh", units / ".other.service.abcdefgh"]
        for path in others:
            path.write_text("mine")
        (config / ".settings.json.abcdefgh").mkdir()                                    # no file that setup wrote
        setup.run(Choices())
        setup.uninstall()
        self.assertEqual([p.name for p in others if not p.exists()], [])
        self.assertTrue((config / ".settings.json.abcdefgh").is_dir())


class TheNameStays(Back):
    def test_an_id_that_the_database_does_not_know_keeps_its_name(self):
        """After an uninstall, with a new database: the name that was chosen is this PC's, and not the system's."""
        setup.run(Choices(mode=LOCAL, pc_name="deck-oled"))
        was = store.load_pc()
        setup.uninstall()
        self.assertEqual(setup.run(Choices(**self.elsewhere())).pc, "deck-oled")
        self.assertEqual((store.load_pc().id, store.load_pc().name), (was.id, "deck-oled"))
        setup.uninstall()
        self.assertEqual(setup.run(Choices(mode=LOCAL)).pc, "deck-oled")
        setup.uninstall()
        self.assertEqual(setup.run(Choices(mode=LOCAL, pc_name=HOST)).pc, HOST)         # as it says: another name


class SideMenu(Back):
    """Its entry, and Steam's switch file, with which Steam opens its debugging port: only as somebody chose it."""

    def steam(self) -> Path:
        folder = self.home / ".steam/steam"
        folder.mkdir(parents=True, exist_ok=True)
        return folder / ".cef-enable-remote-debugging"

    def test_it_is_turned_on_and_off_only_when_asked_for(self):
        switch = self.steam()
        for asked, on in ((None, False), (False, False), (True, True), (None, True), (True, True), (False, False), (None, False)):
            with self.subTest(asked=asked, on=on):
                setup.run(Choices(side_menu=asked))
                self.assertEqual((sidemenu.is_on(), switch.exists(), sidemenu.UNIT in self.world.active), (on, on, on))
        notes = setup.run(Choices(side_menu=True)).notes
        self.assertIn("Restart Steam once", " ".join(notes))
        self.assertIn("debugging port closes at Steam's next start", " ".join(setup.run(Choices(side_menu=False)).notes))

    def test_a_switch_that_was_there_stays(self):
        self.steam().touch()
        setup.run(Choices(side_menu=True))
        self.assertIn("was not made by LTFA", " ".join(setup.run(Choices(side_menu=False)).notes))
        self.assertTrue(self.steam().exists())

    def test_a_setup_that_fails_changes_nothing_of_it(self):
        """Turning it on, off, and an upgrade while it is on, which runs again with the old program."""
        for there, choice, upgrade in ((False, True, False), (True, False, False), (True, None, True)):
            self.as_new(LOCAL)
            for step in setup.STEPS:
                with self.subTest(there=there, choice=choice, step=step):
                    self.as_new(LOCAL)
                    switch = self.steam()
                    setup.run(Choices(side_menu=there))
                    before = self.picture()
                    self.use_version("2.1.0" if upgrade else "2.0.0")
                    self.world.restarts.clear()
                    self.assert_same(before, self.picture(), self.fails(step, dict(side_menu=choice), SetupError("made up")))
                    self.assertEqual((sidemenu.is_on(), switch.exists()), (there, there))
                    if upgrade:
                        self.assertEqual(sidemenu.UNIT in self.world.restarts, step not in ("check", "download"))

    def test_a_run_that_was_cut_off_is_finished_as_chosen(self):
        for there in (True, False):
            for step in ("download", "servers", "publish"):
                with self.subTest(step, there=there):
                    self.as_new(LOCAL)
                    switch = self.steam()
                    setup.run(Choices(side_menu=there))
                    self.fails(step, dict(side_menu=not there), Killed())
                    self.assertEqual((sidemenu.is_on(), switch.exists()), (there, there))
                    setup.run(Choices())
                    self.assertEqual((sidemenu.is_on(), switch.exists()), (not there, not there))

    def test_an_upgrade_has_the_new_program(self):
        self.steam()
        setup.run(Choices(mode=LOCAL, side_menu=True))
        self.world.restarts.clear()
        self.use_version("2.1.0")
        setup.run(Choices())
        self.assertIn(sidemenu.UNIT, self.world.restarts)
        self.assertTrue(sidemenu.is_on())

    def test_turning_it_on_that_fails_leaves_it_off_and_names_why(self):
        said = []
        for what, patch in (("no Steam", contextlib.nullcontext()),
                            ("the service", mock.patch.object(collector, "systemctl", self.refusing("enable"))),
                            ("its file", mock.patch.object(sidemenu, "write_file", mock.Mock(side_effect=FULL)))):
            with self.subTest(what), patch:
                notes = [n for n in setup.run(Choices(side_menu=True)).notes if "side menu" in n.lower()]
                self.assertRegex(notes[0], "^The side menu could not be set up, and everything else works. To try it again, run ~/.local/bin/ltfa setup --side-menu. The reason: ")
                said.append(notes[0].partition("The reason: ")[2])
            self.assertFalse(sidemenu.is_on() or (self.home / ".steam/steam/.cef-enable-remote-debugging").exists(), what)
            self.assertEqual(setup.status()["state"], "working")
            self.steam()
        self.assertEqual(said, ["Steam's folder was not found in this account. Start Steam once, then turn the side menu on.", "Made up.", store.DISK_FULL])
        setup.run(Choices(side_menu=True))
        self.assertTrue(sidemenu.is_on() and self.steam().exists())

    def refusing(self, verb: str) -> Callable:
        real = collector.systemctl

        def systemctl(*arguments, check=True):
            if arguments[0] == verb and arguments[-1] == sidemenu.UNIT and check:
                raise collector.CollectorError("Made up.")
            return real(*arguments, check=check)
        return systemctl

    def stuck(self) -> object:
        """Steam's switch file cannot be deleted for now."""
        real = Path.unlink

        def unlink(path, missing_ok=False):
            if path.name == ".cef-enable-remote-debugging":
                raise PermissionError(errno.EACCES, "Permission denied", str(path))
            return real(path, missing_ok=missing_ok)
        return mock.patch.object(Path, "unlink", unlink)

    def test_a_switch_that_cannot_be_deleted_is_named_and_deleted_the_next_time(self):
        """Or Steam's port would stay open without a word."""
        for what in ("turned off", "uninstalled"):
            with self.subTest(what):
                self.as_new(LOCAL)
                switch = self.steam()
                setup.run(Choices(side_menu=True))
                if what == "turned off":
                    with self.stuck():
                        notes = " ".join(setup.run(Choices(side_menu=False)).notes)
                    self.assertRegex(notes, r"side menu could not be removed, .* setup --no-side-menu. The reason: .*cef-enable-remote-debugging \(Permission denied")
                    self.assertTrue(switch.exists())
                    setup.run(Choices(side_menu=False))
                else:
                    with self.stuck(), self.assertRaisesRegex(SetupError, "cef-enable-remote-debugging.*uninstall again"):
                        setup.uninstall()
                    self.assertTrue(switch.exists())
                    setup.uninstall()
                self.assertFalse(switch.exists())

    def test_an_uninstall_takes_it_along_and_says_what_becomes_of_the_port(self):
        switch = self.steam()
        setup.run(Choices(side_menu=True))
        self.assertIn("debugging port closes at Steam's next start", " ".join(setup.uninstall()))
        self.assertFalse(switch.exists() or [f for f in sidemenu.files() if f.exists()] or paths.state_dir().exists())
        switch.touch()
        setup.run(Choices(side_menu=True))
        with mock.patch.object(tray, "remove", return_value=["a file (made up)"]), self.assertRaisesRegex(SetupError, "a file .*stays open: its switch file was not made by LTFA"):
            setup.uninstall()                       # also when something else is in the way
        self.assertTrue(switch.exists())


class TrayAndControl(Back):
    UNITS = (control.UNIT, tray.UNIT)

    def run_both(self) -> None:
        self.world.active |= {*self.UNITS}
        self.world.restarts.clear()

    def test_a_failed_upgrade_leaves_the_old_ones_running(self):
        """With the old program: one that was started meanwhile has the new files."""
        for mode in (LOCAL, EXISTING):
            for step in setup.STEPS:
                for error in (SetupError("made up"), FULL):
                    with self.subTest(mode, step=step, error=error):
                        self.as_new(mode)
                        self.run_both()
                        before = self.picture()
                        self.assertLessEqual({str(f.relative_to(self.home)) for f in (*control.files(), *tray.files())}, before["files"].keys())
                        self.use_version("2.1.0")
                        self.assert_same(before, self.picture(), self.fails(step, {}, error))
                        self.assertEqual([u for u in self.world.restarts if u in self.UNITS], [] if step in ("check", "download") else [*self.UNITS])

    def test_an_upgrade_restarts_them(self):
        self.as_new(LOCAL)
        self.run_both()
        self.use_version("2.1.0")
        setup.run(Choices())
        self.assertEqual([u for u in self.world.restarts if u in self.UNITS], [*self.UNITS])

    def test_one_that_was_killed_after_it_worked(self):
        """Nobody goes back any more, and the next run sets them up again."""
        for part in (control, tray):
            with self.subTest(part.UNIT):
                self.as_new("")
                with mock.patch.object(part, "install", side_effect=Killed):
                    self.cut_off(lambda: setup.run(Choices()))
                self.works_again({})
                self.assertTrue(all(f.exists() for f in (*control.files(), *tray.files())))

    def test_a_failed_first_install_leaves_none(self):
        for step in setup.STEPS:
            with self.subTest(step):
                self.as_new("")
                self.fails(step, {}, SetupError("made up"))
                self.assertFalse([f for f in (*control.files(), *tray.files()) if f.exists()])

    def test_their_failure_is_named_and_fails_nothing(self):
        for part, words, error in ((control, "The control service, which the tray icon and the side menu use,", collector.CollectorError("Made up.")),
                                   (tray, "The tray icon", OSError(errno.EACCES, "Permission denied", "a file"))):
            with self.subTest(words):
                self.as_new("")
                with mock.patch.object(part, "install", side_effect=error):
                    notes = setup.run(Choices()).notes
                found = [n for n in notes if n.startswith(f"{words} could not be set up, and everything else works.")]
                self.assertEqual(len(found), 1, notes)
                self.assertRegex(found[0], "run ~/.local/bin/ltfa setup. The reason: (Made up.|Permission denied: a file)$")
                self.assertEqual(setup.status()["state"], "working")

    def test_the_icon_is_shown_as_chosen(self):
        icon = tray._autostart()
        for choice, shown in ((None, True), (False, False), (None, False), (True, True), (None, True)):
            setup.run(Choices(tray=choice))
            self.assertEqual(icon.exists(), shown, choice)


class WithoutTheRootPart(Back):
    """--no-system-services on a PC that has them."""

    def test_they_are_removed_once_everything_works(self):
        for mode in (LOCAL, EXISTING):
            with self.subTest(mode):
                self.as_new(mode)
                seen, steps, real = [], [], rootpart.remove_root_part

                def remove():
                    seen.append((steps[-2].state, steps[-2].name, (paths.data_dir() / NOTE).exists()))
                    real()
                with mock.patch.object(rootpart, "remove_root_part", remove):
                    notes = setup.run(Choices(system_services=False), steps.append).notes
                self.assertEqual(seen, [("done", "commit", False)])
                self.assertIsNone(self.world.root)
                self.assertEqual((steps[-1].state, steps[-1].detail), ("done", "the system services are removed"))
                self.assertFalse([n for n in notes if "system services" in n])
                self.assertFalse(store.load_settings().system_services)
                with mock.patch.object(rootpart, "remove_root_part", side_effect=AssertionError("asked again")):
                    setup.run(Choices())
                self.works_again({})

    def test_the_prototypes_which_have_no_version_are_removed_too(self):
        self.as_new(LOCAL)
        self.world.root = None
        with mock.patch.object(rootpart, "is_there", lambda: True), mock.patch.object(rootpart, "remove_root_part", return_value=[]) as remove:
            setup.run(Choices(system_services=False))
        remove.assert_called_once()

    def test_no_dashboard_shows_what_they_measured(self):
        self.as_new(LOCAL)
        found, real = [], dashboards.generate

        def generate(scan, *more):
            found.append([r["reading"] for r in json.loads(scan.read_text())["readings"]])
            return real(scan, *more)
        both = json.dumps({"readings": [{"reading": "cpu_total_usage"}, {"reading": "cpu_package_power"}], "processReadings": [{"reading": "x"}]})
        with mock.patch.object(dashboards, "generate", generate), mock.patch.object(collector, "scan", lambda into, tree: into.write_text(both)):
            setup.run(Choices())
            setup.run(Choices(system_services=False))
        self.assertEqual(found, [["cpu_total_usage", "cpu_package_power"], ["cpu_total_usage"]])

    def test_without_the_password_they_stay_and_it_says_so(self):
        for reason in ("cancelled", "refused", "failed"):
            with self.subTest(reason):
                self.as_new(LOCAL)
                with mock.patch.object(rootpart, "remove_root_part", side_effect=rootpart.RootPartError(reason, "Made up.\nmore")):
                    notes = setup.run(Choices(system_services=False)).notes
                self.assertIn("The system services are still there and run: Made up. To remove them, run ~/.local/bin/ltfa setup --no-system-services again.", notes)
                self.assertEqual((self.world.root, setup.status()["state"]), ("2.0.0", "working"))
                setup.run(Choices(system_services=False))
                self.assertIsNone(self.world.root)


class LostSettings(Back):
    def test_an_install_without_its_settings_file_keeps_its_name_and_id(self):
        """It is not the prototype, which had Telegraf's settings too, but never registered a PC."""
        for mode, prototype in ((LOCAL, False), (EXISTING, False), (EXISTING, True)):
            with self.subTest(mode, prototype=prototype):
                self.as_new(mode)
                choices = self.elsewhere() if mode == EXISTING else {}
                setup.run(Choices(pc_name="my-own-name", **choices))
                was = store.load_pc()
                paths.settings_file().unlink()
                if prototype:                               # its file stays when its data went to another server
                    store.write_file(paths.telegraf_env(), f"LTFA_INFLUX_URL={SERVER}\n")
                self.assertEqual(setup.run(Choices(**choices)).pc, "my-own-name")
                self.assertEqual((store.load_pc().id, store.load_pc().name), (was.id, "my-own-name"))


if __name__ == "__main__":
    unittest.main()
