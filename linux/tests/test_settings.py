"""Tests of ltfa/settings.py."""
import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from ltfa import paths, settings
from ltfa.settings import Login, Pc, Secrets, Settings, SettingsError

POSIX = os.name == "posix"


class SettingsFiles(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        patch = mock.patch.dict(os.environ, {"HOME": str(Path(temporary.name) / "a player"), "XDG_DATA_HOME": "",
                                             "XDG_CONFIG_HOME": "", "XDG_STATE_HOME": ""})
        patch.start()
        self.addCleanup(patch.stop)

    def test_nothing_is_there_at_first(self):
        self.assertIsNone(settings.load_settings())
        self.assertIsNone(settings.load_pc())
        self.assertEqual(settings.load_secrets(), Secrets())
        self.assertFalse(settings.load_secrets().grafana)

    def test_what_was_saved_comes_back(self):
        kept = Settings(version="2.2.0", mode=settings.EXISTING, influx_url="http://db:8086", influx_major=2, org="höme", days=0,
                        dashboards=("Canvas", "AllPCs"), lan=True, link="http://g/d/x", accounts=("ltfa_1_write", "ltfa_1_read"))
        secret = Secrets(Login("telegraf", "pa'ss\"wörd\\"), Login(token="made-up"), Login(token="also made-up"))
        pc = Pc("1f0e6c1a-5a51-4c7e-9a10-3b1f5b0c2d4e", "deck-oled", "a" * 64, "b" * 64, 1234567890123456789)
        settings.save_settings(kept)
        settings.save_secrets(secret)
        settings.save_pc(pc)
        self.assertEqual((settings.load_settings(), settings.load_secrets(), settings.load_pc()), (kept, secret, pc))

    def test_no_secret_in_the_settings_or_in_a_repr(self):
        self.assertFalse({f for f in Settings.__dataclass_fields__} & {"password", "token", "influx_write", "key", "mark"})
        shown = repr(Secrets(Login("u", "hidden-word"), Login(token="hidden-word"))) + repr(Pc("i", "n", "hidden-word", "hidden-word"))
        self.assertNotIn("hidden-word", shown)

    @unittest.skipUnless(POSIX, "file modes need Linux")
    def test_modes(self):
        settings.save_settings(Settings())
        settings.save_secrets(Secrets())
        settings.save_pc(Pc("i", "n"))
        for path in (paths.settings_file(), paths.secrets_file(), settings.pc_file()):
            self.assertEqual(path.stat().st_mode & 0o777, 0o600, path)
        self.assertEqual(paths.config_dir().stat().st_mode & 0o777, 0o700)
        paths.secrets_file().chmod(0o644)
        settings.save_secrets(Secrets())              # nothing new to write, but closed again
        self.assertEqual(paths.secrets_file().stat().st_mode & 0o777, 0o600)

    def test_what_is_left_of_writing_a_file(self):
        """Exactly what write_file makes, and nothing of a similar name."""
        file = paths.secrets_file()
        left = []
        with mock.patch.object(settings.os, "replace", side_effect=SystemExit), mock.patch.object(settings.os, "unlink", lambda path: left.append(Path(path))):
            self.assertRaises(SystemExit, settings.write_file, file, "half of it")
        self.assertEqual([p.parent for p in left], [file.parent])
        for name in (".secrets.json.swp", ".secrets.json.ABCDEFGH", ".secrets.json.abcdefghi", "secrets.json.abcdefgh", ".secretsxjson.abcdefgh", "secrets.json"):
            (file.parent / name).write_text("another's")
        (file.parent / ".secrets.json.12345678").mkdir()
        self.assertEqual(settings.drafts([file, file.parent / "not there/file"]), left)
        if POSIX:
            (file.parent / ".secrets.json.abcdefgh").symlink_to(file)
            self.assertEqual(settings.drafts([file]), left)

    def test_damaged_and_newer_files_are_named_and_not_guessed(self):
        file = paths.settings_file()
        file.parent.mkdir(parents=True)
        for text in ("{", "[]", "{}", '{"schema": 1, "dashboards": "Canvas"}', '{"schema": 1, "mode": "other"}',
                     '{"schema": 1, "influx_url": 5}', '{"schema": 1, "lan": "yes"}', '{"schema": 1, "days": "30"}'):
            file.write_text(text, encoding="utf-8")
            with self.subTest(text), self.assertRaisesRegex(SettingsError, "settings.json"):
                settings.load_settings()
        file.write_text('{"schema": 99}', encoding="utf-8")
        self.assertRaisesRegex(SettingsError, "newer", settings.load_settings)
        for text in ('{"schema": 1, "grafana": "x"}', '{"schema": 1, "grafana": null}'):
            paths.secrets_file().write_text(text, encoding="utf-8")
            with self.subTest(text), self.assertRaisesRegex(SettingsError, "secrets.json"):
                settings.load_secrets()

    def test_unknown_values_of_the_same_schema_are_left_out(self):
        paths.settings_file().parent.mkdir(parents=True)
        paths.settings_file().write_text('{"schema": 1, "database": "pc", "later": 1}', encoding="utf-8")
        self.assertEqual(settings.load_settings(), Settings(database="pc"))

    def test_a_damaged_identity_counts_as_none(self):
        settings.pc_file().parent.mkdir(parents=True)
        for text in ("{", '{"schema": 1}', '{"schema": 1, "id": 5, "name": "x"}', '{"schema": 1, "id": "", "name": ""}',
                     json.dumps({"schema": 1, "id": "i", "name": "n", "created": "x"})):
            settings.pc_file().write_text(text, encoding="utf-8")
            self.assertIsNone(settings.load_pc(), text)

    def test_a_file_is_replaced_as_a_whole_or_not_at_all(self):
        path = paths.data_dir() / "x"
        self.assertTrue(settings.write_file(path, "one"))
        self.assertFalse(settings.write_file(path, "one"))
        with mock.patch.object(settings.os, "replace", side_effect=OSError("full")), self.assertRaises(OSError):
            settings.write_file(path, "two")
        self.assertEqual(path.read_text(), "one")
        self.assertEqual([p.name for p in path.parent.iterdir()], ["x"])

    def test_a_kept_file_is_put_back_without_writing(self):
        path, new = paths.data_dir() / "x", paths.data_dir() / "new"
        settings.write_file(path, "one", 0o644)
        was, none = settings.keep(path, "test"), settings.keep(new, "test")
        mode = path.stat().st_mode
        settings.write_file(path, "two", 0o600)
        settings.write_file(new, "two")
        with mock.patch.object(settings, "write_file", side_effect=AssertionError("a full disk")):
            for _ in range(2):                              # cut off, and once more
                settings.put_back(path, was, "test")
                settings.put_back(new, none, "test")
                self.assertEqual((path.read_text(), path.stat().st_mode, [p.name for p in path.parent.iterdir()]), ("one", mode, ["x"]))

    def test_a_copy_that_is_gone_or_another_is_not_used(self):
        path = paths.data_dir() / "x"
        for other in (None, "three"):
            settings.write_file(path, "one")
            was = settings.keep(path, "test")
            settings.write_file(path, "two")
            if other:
                settings.kept(path, "test").write_text(other)
            else:
                settings.kept(path, "test").unlink()
            settings.put_back(path, was, "test")
            self.assertEqual(path.read_text(), "one")


if __name__ == "__main__":
    unittest.main()
