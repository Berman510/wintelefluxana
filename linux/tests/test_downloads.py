"""Tests of ltfa/downloads.py: no network, made-up archives."""
import errno
import gzip
import hashlib
import io
import json
import os
import subprocess
import sys
import tarfile
import tempfile
import time
import unittest
import urllib.error
import urllib.request
from pathlib import Path
from unittest import mock

from ltfa import downloads

LINUX = Path(__file__).resolve().parent.parent
POSIX = os.name == "posix"


def archive(*members: tuple) -> bytes:
    """(name, content) is a file, (name, None) a folder, (name, type, target) anything else."""
    raw = io.BytesIO()
    with tarfile.open(fileobj=raw, mode="w") as tar:
        for member in members:
            info = tarfile.TarInfo(member[0])
            data = None
            if len(member) == 3:
                info.type, info.linkname = member[1], member[2]
            elif member[1] is None:
                info.type, info.mode = tarfile.DIRTYPE, 0o775
            else:
                data = io.BytesIO(member[1])
                info.size = len(member[1])
                info.mode = 0o4775 if member[0].endswith("tool") else 0o664
            tar.addfile(info, data)
    return gzip.compress(raw.getvalue(), mtime=0)


GOOD = archive(("tool-1.0", None), ("tool-1.0/bin", None), ("tool-1.0/bin/tool", b"#!/bin/sh\n"), ("tool-1.0/notes", b"n"))


def pin_file(folder: Path, data: bytes, **changes) -> Path:
    entry = {"version": "1.0", "url": "https://example.invalid/tool.tar.gz", "sha256": hashlib.sha256(data).hexdigest().upper(),
             "size": len(data), "archive": "tar.gz", "executable": "bin/tool", **changes}
    path = folder / "dependencies.json"
    path.write_text(json.dumps({"schemaVersion": 1, "dependencies": {"tool": entry}}), encoding="utf-8")
    return path


class Fetch(unittest.TestCase):
    def setUp(self):
        d = tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        self.root = Path(d.name)
        self.into = self.root / "tools with spaces"
        self.opened = 0

    def serve(self, data, **pin):
        """The pin describes `data`; what is downloaded is `data` unless `body` says otherwise."""
        body = pin.pop("body", data)

        def open_url(url):
            self.opened += 1
            return io.BytesIO(body)

        for patch in (mock.patch.object(downloads, "PINS_FILE", pin_file(self.root, data, **pin)),
                      mock.patch.object(downloads, "_open", open_url)):
            patch.start()
            self.addCleanup(patch.stop)

    def refused(self, words: str):
        with self.assertRaisesRegex(downloads.DownloadError, words):
            downloads.fetch("tool", self.into)
        self.assertEqual(self.left(), [])

    def left(self) -> list:
        """What is in the tools folder, apart from lock files."""
        if not self.into.exists():
            return []
        return sorted(p.name for p in self.into.iterdir() if not p.name.endswith(".lock"))

    def test_download_check_unpack(self):
        self.serve(GOOD)
        seen = []
        made = downloads.fetch("tool", self.into, lambda done, total: seen.append((done, total)))
        self.assertEqual(made, self.into / "tool-1.0")
        self.assertEqual((made / "bin/tool").read_bytes(), b"#!/bin/sh\n")     # the archive's single top folder is left out
        self.assertEqual(seen[-1], (len(GOOD), len(GOOD)))
        self.assertEqual(self.left(), ["tool-1.0"])

    def test_an_archive_without_a_single_top_folder_is_taken_as_it_is(self):
        self.serve(archive(("bin", None), ("bin/tool", b"x"), ("LICENSE", b"l")))
        made = downloads.fetch("tool", self.into)
        self.assertTrue((made / "bin/tool").is_file() and (made / "LICENSE").is_file())

    @unittest.skipUnless(POSIX, "file modes need Linux")
    def test_executable_bits_stay_and_nothing_else_is_taken_over(self):
        self.serve(GOOD)
        old = os.umask(0o077)
        self.addCleanup(os.umask, old)
        made = downloads.fetch("tool", self.into)
        self.assertEqual((made / "bin/tool").stat().st_mode & 0o7777, 0o755)     # no set-user-ID, no group write
        self.assertEqual((made / "notes").stat().st_mode & 0o7777, 0o644)
        self.assertEqual((made / "bin").stat().st_mode & 0o7777, 0o755)

    def test_a_second_run_finds_it_done(self):
        self.serve(GOOD)
        downloads.fetch("tool", self.into)
        downloads.fetch("tool", self.into)
        self.assertEqual(self.opened, 1)

    def test_a_folder_that_lacks_the_program_or_came_from_another_pin_is_replaced(self):
        self.serve(GOOD)
        made = downloads.fetch("tool", self.into)
        (made / "bin/tool").unlink()
        downloads.fetch("tool", self.into)
        self.assertTrue((made / "bin/tool").is_file())
        (made / downloads.MARKER).write_text("another", encoding="utf-8")
        downloads.fetch("tool", self.into)
        self.assertEqual(self.opened, 3)
        self.assertEqual(self.left(), ["tool-1.0"])

    def test_a_failed_update_leaves_the_old_folder(self):
        self.serve(GOOD)
        made = downloads.fetch("tool", self.into)
        (made / downloads.MARKER).write_text("another", encoding="utf-8")
        with mock.patch.object(downloads, "_open", lambda url: io.BytesIO(b"broken")):
            with self.assertRaises(downloads.DownloadError):
                downloads.fetch("tool", self.into)
        self.assertTrue((made / "bin/tool").is_file())

    def installed(self) -> Path:
        """An install that the next fetch replaces: its marker is of another pin."""
        self.serve(GOOD)
        made = downloads.fetch("tool", self.into)
        (made / downloads.MARKER).write_text("another", encoding="utf-8")
        (made / "old-install").write_bytes(b"")
        return made

    def failing_renames(self, error: BaseException, *calls: int):
        """os.replace raises `error` at these calls of it, counted from 1."""
        real, count = os.replace, []

        def replace(source, target):
            count.append(1)
            if len(count) in calls:
                raise error
            real(source, target)

        return mock.patch.object(downloads.os, "replace", replace)

    def test_a_failure_between_the_two_renames_puts_the_old_folder_back(self):
        made = self.installed()
        for error, raised in ((OSError(errno.EIO, "io"), downloads.DownloadError), (KeyboardInterrupt(), KeyboardInterrupt)):
            with self.subTest(raised.__name__):
                with self.failing_renames(error, 2), self.assertRaises(raised):
                    downloads.fetch("tool", self.into)
                self.assertTrue((made / "old-install").is_file())
                self.assertEqual(self.left(), ["tool-1.0"])

    def test_an_old_folder_that_cannot_be_put_back_is_kept_for_the_next_run(self):
        made = self.installed()
        with self.failing_renames(OSError(errno.EIO, "io"), 2, 3), self.assertRaises(downloads.DownloadError):
            downloads.fetch("tool", self.into)
        with mock.patch.object(downloads, "_open", lambda url: io.BytesIO(b"broken")), \
                self.assertRaises(downloads.DownloadError):
            downloads.fetch("tool", self.into)
        self.assertTrue((made / "old-install").is_file())
        self.assertEqual(self.left(), ["tool-1.0"])

    def test_a_damaged_marker_means_the_folder_is_replaced(self):
        self.serve(GOOD)
        marker = downloads.fetch("tool", self.into) / downloads.MARKER
        marker.write_bytes(b"\xff\xfe\x80")
        downloads.fetch("tool", self.into)
        self.assertEqual(self.opened, 2)
        marker.unlink()
        marker.mkdir()
        downloads.fetch("tool", self.into)
        self.assertEqual(self.opened, 3)
        self.assertTrue(marker.is_file())

    def test_an_empty_program_is_not_done(self):
        self.serve(GOOD)
        program = downloads.fetch("tool", self.into) / "bin/tool"
        program.write_bytes(b"")
        downloads.fetch("tool", self.into)
        self.assertEqual(self.opened, 2)
        self.assertEqual(program.read_bytes(), b"#!/bin/sh\n")

    def test_the_files_are_on_disk_before_the_marker_says_so(self):
        self.serve(GOOD)
        seen, real = [], os.fsync

        def marked() -> bool:
            return any(self.into.rglob(downloads.MARKER))

        def fsync(descriptor):
            seen.append(("fsync", marked()))
            real(descriptor)

        with mock.patch.object(downloads.os, "sync", lambda: seen.append(("sync", marked())), create=True), \
                mock.patch.object(downloads.os, "fsync", fsync):
            downloads.fetch("tool", self.into)
        self.assertEqual(seen, [("sync", False), ("fsync", True)])

    def test_a_damaged_pin_file_and_an_address_that_cannot_be_read(self):
        self.serve(GOOD)
        with mock.patch.object(downloads, "_open", side_effect=ValueError("Invalid IPv6 URL")):
            self.refused("download tool")
        for content in (b"\xff", b"{", b"{}", b"[]", b'{"dependencies": {"tool": {}}}'):
            with self.subTest(content=content):
                (self.root / "dependencies.json").write_bytes(content)
                self.refused("list of downloads")

    def test_wrong_hash(self):
        self.serve(GOOD, body=GOOD[:-1] + bytes([GOOD[-1] ^ 1]))
        self.refused("SHA-256")

    def test_nothing_is_unpacked_before_the_check(self):
        self.serve(GOOD, sha256="0" * 64)
        with mock.patch.object(tarfile, "open", side_effect=AssertionError("unpacked")):
            self.refused("SHA-256")

    def test_short_and_long_download(self):
        self.serve(GOOD, body=GOOD[:20])
        self.refused("incomplete")
        with mock.patch.object(downloads, "_open", lambda url: io.BytesIO(GOOD + b"more")):
            self.refused("larger")

    def test_a_broken_connection_and_a_refused_request(self):
        self.serve(GOOD)
        for error in (ConnectionResetError(), TimeoutError(), urllib.error.URLError("no network"),
                      urllib.error.HTTPError("u", 404, "Not Found", None, None)):
            with mock.patch.object(downloads, "_open", side_effect=error):
                self.refused("download tool")

    def test_not_enough_space_before_the_download(self):
        self.serve(GOOD)
        with mock.patch.object(downloads.shutil, "disk_usage", return_value=mock.Mock(free=10)):
            self.refused("free space")
        self.assertEqual(self.opened, 0)

    def test_the_disk_fills_up_while_unpacking(self):
        self.serve(GOOD)
        with mock.patch.object(downloads.shutil, "copyfileobj", side_effect=OSError(errno.ENOSPC, "full")):
            self.refused("free space")

    def test_only_https(self):
        self.serve(GOOD, url="http://example.invalid/tool.tar.gz")
        self.refused("HTTPS")
        self.assertEqual(self.opened, 0)

    def test_the_request_names_ltfa_not_python(self):          # dl.influxdata.com refuses Python's own name
        with mock.patch.object(urllib.request.OpenerDirector, "open") as opened:
            downloads._open("https://example.invalid/a")
        self.assertEqual(opened.call_args.args[0].get_header("User-agent"), "LTFA")

    def test_a_redirect_to_another_scheme_is_not_followed(self):
        request = urllib.request.Request("https://example.invalid/a")
        handler = downloads._HttpsRedirects()
        with self.assertRaises(downloads.DownloadError):
            handler.redirect_request(request, None, 302, "Found", {}, "http://example.invalid/b")
        self.assertIsNotNone(handler.redirect_request(request, None, 302, "Found", {}, "https://example.invalid/b"))

    def test_members_that_are_refused(self):
        outside = self.root / "outside"
        cases = {
            "..": ("tool-1.0/../../outside", b"x"),
            "absolute": (outside.as_posix(), b"x"),
            "root": ("/outside", b"x"),
            "link out": ("tool-1.0/l", tarfile.SYMTYPE, "../../outside"),
            "absolute link": ("tool-1.0/l", tarfile.SYMTYPE, "/etc"),
            "link inside": ("tool-1.0/l", tarfile.SYMTYPE, "notes"),
            "hard link": ("tool-1.0/l", tarfile.LNKTYPE, "../outside"),
            "fifo": ("tool-1.0/f", tarfile.FIFOTYPE, ""),
            "character device": ("tool-1.0/c", tarfile.CHRTYPE, ""),
            "block device": ("tool-1.0/b", tarfile.BLKTYPE, ""),
        }
        for label, member in cases.items():
            with self.subTest(label):
                data = archive(("tool-1.0/bin/tool", b"x"), member)
                with mock.patch.object(downloads, "PINS_FILE", pin_file(self.root, data)), \
                        mock.patch.object(downloads, "_open", lambda url: io.BytesIO(data)):
                    self.refused("not allowed")
                self.assertFalse(outside.exists())

    def test_the_same_file_twice_and_a_damaged_archive(self):
        for data in (archive(("bin/tool", b"x"), ("bin/tool", b"y")), GOOD[:40], b"not an archive"):
            with mock.patch.object(downloads, "PINS_FILE", pin_file(self.root, data)), \
                    mock.patch.object(downloads, "_open", lambda url: io.BytesIO(data)):
                self.refused("unpack")

    def test_the_program_must_be_there(self):
        self.serve(archive(("tool-1.0/readme", b"x")))
        self.refused("bin/tool")

    def test_an_unknown_name(self):
        self.serve(GOOD)
        with self.assertRaisesRegex(downloads.DownloadError, "nothing"):
            downloads.fetch("nothing", self.into)

    def test_leftovers_of_a_killed_run_are_removed(self):
        self.serve(GOOD)
        (self.into / ".tool.abc.part" / "tree").mkdir(parents=True)
        (self.into / ".tool.abc.part" / "archive").write_bytes(b"half")
        (self.into / ".other.abc.part").mkdir()
        downloads.fetch("tool", self.into)
        self.assertEqual(self.left(), [".other.abc.part", "tool-1.0"])

    def run_child(self, code: str) -> subprocess.Popen:
        """A fetch in another process, with a slow or stuck download that it records in the file `opened`."""
        script = ("import io, sys, time\nfrom pathlib import Path\nfrom ltfa import downloads\n"
                  "root = Path(sys.argv[1])\ndownloads.PINS_FILE = root / 'dependencies.json'\n"
                  "def open_url(url):\n"
                  "    with open(root / 'opened', 'a') as f: f.write('x')\n"
                  f"    {code}\n"
                  "    return io.BytesIO((root / 'body').read_bytes())\n"
                  "downloads._open = open_url\ndownloads.fetch('tool', root / 'tools')\n")
        return subprocess.Popen([sys.executable, "-c", script, str(self.root)], cwd=LINUX)

    def prepare_child(self):
        pin_file(self.root, GOOD)
        (self.root / "body").write_bytes(GOOD)
        self.into = self.root / "tools"

    def wait_for_download(self):
        end = time.monotonic() + 20
        while not (self.root / "opened").exists():
            self.assertLess(time.monotonic(), end, "the other process did not start")
            time.sleep(0.02)

    def test_a_run_killed_between_the_two_renames_loses_nothing(self):
        self.prepare_child()
        self.assertEqual(self.run_child("pass").wait(30), 0)
        made = self.into / "tool-1.0"
        (made / downloads.MARKER).write_text("another", encoding="utf-8")
        (made / "old-install").write_bytes(b"")
        die = ("import os; real = os.replace; seen = []\n"
               "    downloads.os.replace = lambda a, b: os._exit(9) if seen else (seen.append(1), real(a, b))")
        self.assertEqual(self.run_child(die).wait(30), 9)
        self.assertFalse(made.exists())
        broken = "(root / 'body').write_bytes(b'broken')"
        self.assertNotEqual(self.run_child(broken).wait(30), 0)
        self.assertTrue((made / "old-install").is_file())
        self.assertEqual(self.left(), ["tool-1.0"])

    @unittest.skipUnless(POSIX, "file locks need Linux")
    def test_a_killed_run_does_not_block_the_next(self):
        self.prepare_child()
        child = self.run_child("time.sleep(60)")
        self.wait_for_download()
        child.kill()
        child.wait()
        self.assertTrue(self.left())                    # it left its part
        self.assertEqual(self.run_child("pass").wait(30), 0)
        self.assertEqual(self.left(), ["tool-1.0"])

    @unittest.skipUnless(POSIX, "file locks need Linux")
    def test_two_runs_at_once_download_once(self):
        self.prepare_child()
        first = self.run_child("time.sleep(1.5)")
        self.wait_for_download()
        second = self.run_child("pass")
        self.assertEqual((first.wait(30), second.wait(30)), (0, 0))
        self.assertEqual((self.root / "opened").read_text(), "x")
        self.assertEqual(self.left(), ["tool-1.0"])


class Pins(unittest.TestCase):
    def test_the_four_tools(self):
        pins = downloads.pins()
        self.assertEqual({name: pin.version for name, pin in pins.items()},
                         {"telegraf": "1.40.4", "influxdb": "1.13.2", "grafana": "13.4.1", "powershell": "7.7.1"})
        for name, pin in pins.items():
            with self.subTest(name):
                self.assertTrue(pin.url.startswith("https://") and pin.url.endswith(".tar.gz") and pin.version in pin.url)
                self.assertRegex(pin.sha256, "^[0-9a-f]{64}$")
                self.assertGreater(pin.size, 1_000_000)
                self.assertTrue(pin.executable and pin.license and pin.homepage)

    def test_telegraf_is_the_version_windows_has(self):
        windows = json.loads((LINUX.parent / "src/dependencies.json").read_text(encoding="utf-8"))["dependencies"]
        for name in ("telegraf", "influxdb", "grafana"):
            self.assertEqual(downloads.pins()[name].version, windows[name]["version"])


if __name__ == "__main__":
    unittest.main()
