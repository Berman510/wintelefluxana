"""Tests of ltfa/paths.py."""
import os
import stat
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from ltfa import paths

XDG = ("XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME")


class Paths(unittest.TestCase):
    def setUp(self):
        d = tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        self.home = Path(d.name) / "a home with spaces"
        env = mock.patch.dict(os.environ, {"HOME": str(self.home)})
        env.start()
        self.addCleanup(env.stop)
        for name in XDG:
            os.environ.pop(name, None)

    def test_the_paths_of_the_plan(self):
        h = self.home
        share, config = h / ".local/share/ltfa", h / ".config/ltfa"
        expected = {
            paths.home(): h,
            paths.data_dir(): share,
            paths.app_root(): share / "app",
            paths.app_dir("1.2.3"): share / "app/1.2.3",
            paths.current_link(): share / "app/current",
            paths.tools_dir(): share / "tools",
            paths.influxdb_data_dir(): share / "influxdb",
            paths.grafana_data_dir(): share / "grafana",
            paths.config_dir(): config,
            paths.settings_file(): config / "settings.json",
            paths.secrets_file(): config / "secrets.json",
            paths.telegraf_conf(): config / "telegraf.conf",
            paths.telegraf_env(): config / "telegraf.env",
            paths.influxdb_conf(): config / "influxdb.conf",
            paths.grafana_conf(): config / "grafana.ini",
            paths.state_dir(): h / ".local/state/ltfa",
            paths.command(): h / ".local/bin/ltfa",
            paths.user_units_dir(): h / ".config/systemd/user",
            paths.applications_dir(): h / ".local/share/applications",
            paths.autostart_dir(): h / ".config/autostart",
        }
        for got, want in expected.items():
            self.assertEqual(got, want)

    def test_the_parts_outside_the_home_folder_do_not_depend_on_it(self):
        self.assertEqual(paths.ROOT_DIR.as_posix(), "/opt/ltfa")
        self.assertEqual(paths.ROOT_UPDATE.as_posix(), "/opt/ltfa/update")
        self.assertEqual(paths.SYSTEM_UNITS_DIR.as_posix(), "/etc/systemd/system")
        self.assertEqual(paths.SENSORS_RUN_DIR.as_posix(), "/run/ltfa")
        self.assertEqual(paths.FRAMES_RUN_DIR.as_posix(), "/run/ltfa-frames")
        self.assertEqual(paths.GAMES_FILE.as_posix(), "/run/ltfa-frames/games.json")

    def test_the_xdg_variables_are_read_at_each_call(self):
        other = self.home.parent / "x"
        with mock.patch.dict(os.environ, {name: str(other / name) for name in XDG}):
            self.assertEqual(paths.settings_file(), other / "XDG_CONFIG_HOME/ltfa/settings.json")
            self.assertEqual(paths.tools_dir(), other / "XDG_DATA_HOME/ltfa/tools")
            self.assertEqual(paths.state_dir(), other / "XDG_STATE_HOME/ltfa")
            self.assertEqual(paths.command(), self.home / ".local/bin/ltfa")
        self.assertEqual(paths.config_dir(), self.home / ".config/ltfa")

    def test_an_empty_or_relative_xdg_value_is_ignored(self):
        for value in ("", "relative/folder"):
            with mock.patch.dict(os.environ, {"XDG_CONFIG_HOME": value}):
                self.assertEqual(paths.config_dir(), self.home / ".config/ltfa")

    def test_private_dir_makes_the_folder_and_returns_it(self):
        made = paths.private_dir(paths.config_dir())
        self.assertEqual(made, paths.config_dir())
        self.assertTrue(made.is_dir())
        paths.private_dir(made)                                   # again

    @unittest.skipUnless(os.name == "posix", "file modes need Linux")
    def test_private_dir_is_for_the_owner_only_also_when_it_was_there(self):
        old = os.umask(0)
        self.addCleanup(os.umask, old)
        folder = paths.config_dir()
        paths.private_dir(folder)
        self.assertEqual(stat.S_IMODE(folder.stat().st_mode), 0o700)
        folder.chmod(0o755)
        paths.private_dir(folder)
        self.assertEqual(stat.S_IMODE(folder.stat().st_mode), 0o700)


if __name__ == "__main__":
    unittest.main()
