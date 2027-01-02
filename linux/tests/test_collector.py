"""Tests of ltfa/collector.py and ltfa/collect.py: Telegraf's settings and service, and what is measured on a made-up PC."""
import json
import os
import subprocess
import sys
import tempfile
import tomllib
import unittest
from pathlib import Path
from unittest import mock

from ltfa import collect, collector, paths
from ltfa.collector import CollectorError
from ltfa.settings import Login, Settings
from tests import fake_system

POSIX = os.name == "posix"
PROGRAM = Path(__file__).resolve().parent.parent


class Home(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.home = Path(temporary.name).resolve() / "a player"
        self.home.mkdir()
        self.env = mock.patch.dict(os.environ, {"HOME": str(self.home), "XDG_DATA_HOME": "", "XDG_CONFIG_HOME": "", "XDG_STATE_HOME": "",
                                                "LTFA_TEST_ROOT": ""})
        self.env.start()
        self.addCleanup(self.env.stop)
        self.calls = []
        self.states = {"ActiveState": "active", "UnitFileState": "enabled"}

        def systemctl(*arguments, check=True):
            self.calls.append(arguments)
            return next((v for k, v in self.states.items() if f"--property={k}" in arguments), "")
        patch = mock.patch.object(collector, "systemctl", systemctl)
        patch.start()
        self.addCleanup(patch.stop)

    def configure(self, settings=Settings(influx_url="http://127.0.0.1:8086"), login=Login("collector", "made up"), registration="r\n"):
        return collector.configure(settings, "deck-oled", login, registration, self.home / "tools/telegraf", PROGRAM)

    def conf(self) -> dict:
        return tomllib.loads(paths.telegraf_conf().read_text(encoding="utf-8"))


class Service(Home):
    def test_influxdb_1(self):
        self.assertTrue(self.configure())
        conf = self.conf()
        out = conf["outputs"]["influxdb"][0]
        self.assertEqual((out["urls"], out["database"], out["skip_database_creation"]), (["http://127.0.0.1:8086"], "pcmetrics", True))
        self.assertEqual((out["username"], out["password"]), ("@{ltfa:influx_user}", "@{ltfa:influx_password}"))
        self.assertEqual(conf["agent"]["hostname"], "deck-oled")
        self.assertEqual(conf["inputs"]["execd"][0]["command"], ["/usr/bin/python3", "-I", str(PROGRAM / "ltfa/collect.py"), "run"])
        store = Path(conf["secretstores"]["docker"][0]["path"])
        self.assertEqual({f.name: f.read_text() for f in store.iterdir()}, {"influx_user": "collector", "influx_password": "made up"})

    def test_influxdb_1_without_a_login(self):
        self.configure(login=Login())
        self.assertFalse({"username", "password"} & set(self.conf()["outputs"]["influxdb"][0]))

    def test_influxdb_2_and_3_and_back(self):
        self.configure()
        self.configure(Settings(influx_url="http://db:8086", influx_major=2, org="höme", database="pc"), Login(token="made up too"))
        out = self.conf()["outputs"]["influxdb_v2"][0]
        self.assertEqual((out["token"], out["organization"], out["bucket"]), ("@{ltfa:influx_token}", "höme", "pc"))
        self.assertEqual([f.name for f in collector.secrets_dir().iterdir()], ["influx_token"])

    def test_no_secret_is_in_the_settings_or_the_unit(self):
        self.configure(login=Login("collector", "hidden-word"))
        for path in (paths.telegraf_conf(), paths.user_units_dir() / collector.UNIT, collector.registration_file()):
            self.assertNotIn("hidden-word", path.read_text(encoding="utf-8"))

    @unittest.skipUnless(POSIX, "file modes need Linux")
    def test_modes(self):
        self.configure()
        for path in (*collector.secrets_dir().iterdir(), paths.telegraf_conf(), collector.registration_file()):
            self.assertEqual(path.stat().st_mode & 0o777, 0o600, path)
        for folder in (collector.secrets_dir(), paths.config_dir()):
            self.assertEqual(folder.stat().st_mode & 0o777, 0o700, folder)

    def test_what_telegraf_would_replace_is_refused(self):
        for bad in ("a$b", "@{ltfa:influx_password}", "a\nb"):
            with self.subTest(bad), self.assertRaises(CollectorError):
                self.configure(Settings(influx_url="http://db:8086", database=bad))
        self.assertFalse(paths.telegraf_conf().exists())

    def test_only_a_change_needs_a_restart(self):
        self.configure()
        self.calls.clear()
        self.assertFalse(self.configure())
        self.assertFalse(self.configure(registration="another\n"))       # Telegraf reads that one again by itself
        self.assertEqual(self.calls, [])
        self.assertTrue(self.configure(login=Login("collector", "another")))

    def test_the_unit(self):
        text = collector.unit(Path("/tools/a b/telegraf"))
        self.assertIn(f'ExecStart=/usr/bin/env -i "HOME={Path("/tools/a b")}" PATH=/usr/bin:/bin "', text)
        self.assertIn(f'"{Path("/tools/a b/telegraf")}" --config "', text)
        for line in ("Restart=always", "StartLimitIntervalSec=0", "NoNewPrivileges=yes", "LimitCORE=0", "MemoryMax=300M", "WantedBy=default.target"):
            self.assertIn(line, text.splitlines())

    def test_a_service_that_ends_at_once_is_an_error(self):
        self.states["ActiveState"] = "activating"
        with self.assertRaisesRegex(CollectorError, "journalctl --user -u ltfa-telegraf"):
            collector.start()

    def test_a_pause_outlasts_a_restart(self):
        self.configure()
        self.calls.clear()
        collector.pause()
        self.assertEqual([c[0] for c in self.calls if c[0] != "show"], ["disable", "stop"])
        self.states["UnitFileState"] = "disabled"
        self.assertTrue(collector.paused())
        (paths.user_units_dir() / collector.UNIT).unlink()
        self.assertFalse(collector.paused())

    def test_remove_takes_everything_also_twice(self):
        self.configure()
        self.states["ActiveState"] = "inactive"
        self.assertEqual(collector.remove(), [])
        self.assertEqual([p for p in self.home.rglob("*") if p.is_file()], [])
        self.assertEqual(collector.remove(), [])

    def test_nothing_is_deleted_when_nobody_knows_whether_it_runs(self):
        self.configure()
        self.states["ActiveState"] = ""
        self.assertRegex(collector.remove()[0], "does not answer, so ltfa-telegraf.service may still be running")
        self.assertTrue(paths.telegraf_conf().exists())
        self.calls.clear()
        collector.stop()
        self.assertIn(("stop", collector.UNIT), self.calls)

    def test_the_collector_has_to_be_of_this_home(self):
        self.states["FragmentPath"] = ""
        collector.check_manager()
        self.states["FragmentPath"] = f"{paths.user_units_dir() / collector.UNIT}\n"
        collector.check_manager()
        self.states["FragmentPath"] = f"/home/else/.config/systemd/user/{collector.UNIT}\n"
        with self.assertRaisesRegex(CollectorError, "/home/else/.config/systemd/user/ltfa-telegraf.service.*the same HOME"):
            collector.check_manager()

    def test_nothing_is_deleted_while_it_still_runs(self):
        self.configure()
        self.assertEqual(collector.remove(), ["ltfa-telegraf.service is still running"])
        self.assertTrue(paths.telegraf_conf().exists())

    def test_the_prototypes_settings(self):
        self.assertIsNone(collector.prototype())
        paths.telegraf_env().parent.mkdir(parents=True)
        for text in ("LTFA_INFLUX_URL=http://db:8086\nLTFA_INFLUX_DB=ltfa_dev\nLTFA_INFLUX_USER=u\nLTFA_INFLUX_PASSWORD=p=1 2\n",
                     '# made up\n LTFA_INFLUX_URL="http://db:8086"\nLTFA_INFLUX_DB=\'ltfa_dev\'\nLTFA_INFLUX_USER=u\nLTFA_INFLUX_PASSWORD="p=1 2"'):
            paths.telegraf_env().write_text(text, encoding="utf-8")
            self.assertEqual(collector.prototype(), collector.Prototype("http://db:8086", "ltfa_dev", Login("u", "p=1 2")))
        self.assertNotIn("p=1 2", repr(collector.prototype()))
        paths.telegraf_env().write_text("OTHER=1", encoding="utf-8")
        self.assertIsNone(collector.prototype())


class Lines(unittest.TestCase):
    def test_a_name_cannot_break_a_line(self):
        row = dict(component="other", sensor="other[x]", reading="r", unit="fps", value=1.5, tags={"process": "a b,c=d\ne\\"})
        self.assertEqual(collect.line(row, 7), "wtf_sensor,component=other,process=a\\ b\\,c\\=d_e_,reading=r,sensor=other[x],source=kernel,unit=fps value=1.5 7")


@unittest.skipUnless(POSIX, "the made-up PC needs symbolic links")
class MadeUpPc(Home):
    def setUp(self):
        super().setUp()
        self.addCleanup(collect.use_root, "")
        self.root = self.home / "system"
        self.root.mkdir()
        os.environ["LTFA_TEST_ROOT"] = str(self.root)

    def what(self, services=True):
        return [m.what.split()[0] for m in collector.missing(services)]

    def test_hardware_names(self):
        fake_system.make(self.root)
        self.assertEqual(collector.hardware(), (fake_system.CPU, fake_system.GPU))

    def test_without_the_system_services_everything_they_give_is_named(self):
        fake_system.make(self.root)
        found = collector.missing(False)
        self.assertEqual(self.what(False), ["frame", "CPU", "motherboard", "drive"])
        self.assertEqual({(m.why, m.pending) for m in found}, {(collector.NO_SERVICES, False)})

    def test_with_them_nothing_is_missing_and_old_values_count_as_none(self):
        fake_system.make(self.root)
        fake_system.services(self.root)
        self.assertEqual(self.what(), [])
        fake_system.age(self.root / "run/ltfa/cpu_package_watts", 60)
        fake_system.age(self.root / "run/ltfa-frames/games.json", 60)
        self.assertEqual(self.what(), ["frame", "CPU"])
        self.assertIn("journalctl -u ltfa-sensors", collector.missing(True)[1].why)

    def test_no_amd_graphics_card_and_no_energy_counter(self):
        fake_system.make(self.root, graphics=False)
        (self.root / "sys/class/powercap/intel-rapl:0/name").write_text("core")
        fake_system.services(self.root)
        self.assertEqual(self.what(), ["graphics", "CPU"])
        self.assertFalse(any(m.pending for m in collector.missing(True)))

    def test_the_first_values_are_waited_for(self):
        fake_system.make(self.root)
        ticks = []

        def pause(seconds):
            ticks.append(seconds)
            if len(ticks) == 3:
                fake_system.services(self.root)
        self.assertEqual(collector.wait_for_services(45, pause), [])
        self.assertEqual(len(ticks), 3)

    def test_waiting_ends(self):
        fake_system.make(self.root)
        self.assertEqual(len(collector.wait_for_services(-1, self.fail)), 4)

    def test_a_scan_has_what_the_dashboards_need(self):
        fake_system.make(self.root)
        fake_system.services(self.root)
        out = self.home / "scan file.json"
        with mock.patch.object(collector, "PYTHON", sys.executable):
            collector.scan(out, PROGRAM)
        doc = json.loads(out.read_text(encoding="utf-8"))
        got = {(r["component"], r["reading"]) for r in doc["readings"]}
        self.assertLessEqual({("cpu", "cpu_package_temperature"), ("cpu", "cpu_package_power"), ("gpu", "gpu_power"), ("board", "board_fan_speed"),
                              ("drive", "drive_available_spare"), ("drive", "drive_used_space"), ("system", "system_memory_load")}, got)
        self.assertTrue(doc["processReadings"])
        self.assertNotIn(str(self.root), out.read_text(encoding="utf-8"))

    def test_a_scan_that_finds_nothing_is_an_error(self):
        with mock.patch.object(collector, "PYTHON", sys.executable), self.assertRaisesRegex(CollectorError, "No sensor"):
            collector.scan(self.home / "scan.json", PROGRAM)

    def test_the_collector_answers_each_line_with_one_gather(self):
        fake_system.make(self.root)
        done = subprocess.run([sys.executable, "-I", str(PROGRAM / "ltfa/collect.py"), "run", "--root", str(self.root)], input="\n\n",
                              capture_output=True, text=True, timeout=30)
        health = [line for line in done.stdout.splitlines() if line.startswith("wtf_collector_health,source=kernel ")]
        self.assertEqual((len(health), done.stderr, done.returncode), (2, "", 0))
        self.assertIn('errors=0i', health[0])
        self.assertIn('state="ok"', health[0])


if __name__ == "__main__":
    unittest.main()
