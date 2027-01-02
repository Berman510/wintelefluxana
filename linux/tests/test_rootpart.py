"""Tests of ltfa/rootpart.py and of what it installs (linux/root).

The scripts run unchanged, as root of a user namespace (unshare -r) with a mount namespace of its own: /opt, /run and /etc/systemd/system are
empty folders there, and systemctl, curl and pkexec are stand-ins. Nothing of the PC is touched. Where that is not allowed the tests are
skipped, except in CI, where they fail instead.
"""
import contextlib
import functools
import hashlib
import importlib.util
import io
import itertools
import json
import os
import re
import secrets
import shutil
import socket
import stat
import subprocess
import sys
import tarfile
import tempfile
import time
import unittest
import uuid
from pathlib import Path
from unittest import mock

from ltfa import pcidentity, rootpart

LINUX = Path(__file__).resolve().parent.parent
ROOT = LINUX / "root"
INSIDE = "LTFA_TEST_INSIDE"
OPT, UNITS = Path("/opt"), Path("/etc/systemd/system")
FILES = ("install", "update", "ltfa-sensors.sh", "ltfa-frames.py", "ltfa-sensors.service", "ltfa-frames.service")
MARKS = ROOT / "hardware-marks.py"       # in the package, not installed
CASES = json.loads((LINUX / "tests/fixtures/pc-identity.json").read_text("utf-8"))["hardwareMarks"]
KEY_1, KEY_2 = CASES[0]["key"], CASES[3]["key"]
DMI = ("product_uuid", "board_vendor", "board_name", "board_serial")
DIRTY = "TAR_OPTIONS=--checkpoint=1 --checkpoint-action=exec=touch${IFS}/run/owned"


@functools.cache
def _sandbox_problem() -> str | None:
    if sys.platform != "linux":
        return "needs Linux"
    try:
        r = subprocess.run(["unshare", "-rm", "true"], capture_output=True, text=True)
    except OSError as e:
        return f"needs unshare: {e}"
    return None if r.returncode == 0 else f"needs user namespaces: {r.stderr.strip()}"


def sandboxed(test):
    """Run the test again in a process that is root of its own namespaces."""
    @functools.wraps(test)
    def wrapper(self):
        if os.environ.get(INSIDE):
            self.prepare()
            return test(self)
        if problem := _sandbox_problem():
            if os.environ.get("CI") and sys.platform == "linux":
                self.fail(problem)
            self.skipTest(problem)
        env = dict(os.environ, **{INSIDE: "1"})
        r = subprocess.run(["unshare", "-rm", sys.executable, "-B", "-m", "unittest", f"tests.test_rootpart.{type(self).__name__}.{test.__name__}"],
                           cwd=LINUX, env=env, capture_output=True, text=True, timeout=120)
        self.assertEqual(r.returncode, 0, "\n" + r.stderr)
    return wrapper


class Sandbox(unittest.TestCase):
    """Only used inside the namespaces."""

    own_hardware = False

    def prepare(self):
        d = tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        self.dir = Path(d.name)
        for folder in ("/opt", "/run", "/etc/systemd/system"):
            self.mount("-t", "tmpfs", "-o", "mode=755", "tmpfs", folder)
        self.log = Path("/run/calls")
        self.stand_in("/usr/bin/systemctl", 'echo "systemctl $*" >> /run/calls; case "$*" in *is-active*) exit 3;; "$(cat /run/fail 2>/dev/null)") exit 1;; esac')

    def mount(self, *arguments):
        subprocess.run(["mount", *arguments], check=True)
        self.addCleanup(subprocess.run, ["umount", "-l", arguments[-1]], check=True)

    def stand_in(self, program, script):
        """Put a script in the place of a program, for this process and those it starts."""
        path = self.dir / program.replace("/", "_")
        path.write_text("#!/bin/bash\n" + script + "\n")
        path.chmod(0o755)
        self.mount("--bind", str(path), os.path.realpath(program))

    def package(self, version="2.2.0", change=None, name="p.tar.gz"):
        """A package as the release has it: the root part below root/, and more that root must not care about."""
        path = self.dir / name
        with tarfile.open(path, "w:gz") as tar:
            def add(name, data, mode=0o644, **more):
                m = tarfile.TarInfo(name)
                m.size, m.mode, m.uid, m.gid = len(data), mode, 1000, 1000
                for k, v in more.items():
                    setattr(m, k, v)
                tar.addfile(m, io.BytesIO(data))
            add("ltfa/cli.py", b"print()\n")
            for f in FILES:
                add(f"root/{f}", (ROOT / f).read_bytes(), 0o777)
            add(f"root/{MARKS.name}", MARKS.read_bytes())
            if version is not None:
                add("root/VERSION", version.encode() + b"\n")
            if change:
                change(add)
        return path, hashlib.sha256(path.read_bytes()).hexdigest()

    def hardware(self, *texts):
        """This PC's IDs as the kernel gives them, None for a file that is not there."""
        folder = Path("/sys/class/dmi/id")
        if not self.own_hardware:             # a real PC has these files, and only real root may change them
            self.mount("-t", "tmpfs", "tmpfs", "/sys/class")
            folder.mkdir(parents=True)
            self.own_hardware = True
        for name, text in zip(DMI, texts, strict=True):
            (folder / name).unlink(missing_ok=True)
            if text is not None:
                (folder / name).write_bytes(text.encode() + b"\n")
        return folder

    def install(self, version="2.2.0", **more):
        rootpart.install_root_part(*self.package(version, **more))

    def refused(self, reason, call, *arguments):
        with self.assertRaises(rootpart.RootPartError) as e:
            call(*arguments)
        self.assertEqual(e.exception.reason, reason, e.exception)
        return str(e.exception)

    def tree(self, *folders):
        """What is there: path -> mode and owner."""
        found = {}
        for folder in folders or (OPT, UNITS):
            for p in sorted(folder.rglob("*")):
                s = p.lstat()
                self.assertEqual((s.st_uid, s.st_gid), (0, 0), p)
                found[str(p)] = stat.filemode(s.st_mode)
        return found

    def calls(self):
        return self.log.read_text().splitlines() if self.log.exists() else []


INSTALLED = {"/opt/ltfa": "drwxr-xr-x", "/opt/ltfa/VERSION": "-rw-r--r--", "/opt/ltfa/ltfa-frames.py": "-rw-r--r--",
             "/opt/ltfa/ltfa-sensors.sh": "-rwxr-xr-x", "/opt/ltfa/update": "-rwxr-xr-x",
             "/etc/systemd/system/ltfa-frames.service": "-rw-r--r--", "/etc/systemd/system/ltfa-sensors.service": "-rw-r--r--"}


class Install(Sandbox):
    @sandboxed
    def test_a_first_install(self):
        os.umask(0)                                       # the caller's: must not decide the modes
        self.assertIsNone(rootpart.installed_version())
        self.install()
        self.assertEqual(self.tree(), INSTALLED)
        self.assertEqual(rootpart.installed_version(), "2.2.0")
        for f in FILES[1:4]:
            self.assertEqual((OPT / "ltfa" / f).read_bytes(), (ROOT / f).read_bytes())
        self.assertEqual(self.calls(), ["systemctl daemon-reload", "systemctl enable ltfa-sensors.service ltfa-frames.service",
                                        "systemctl restart ltfa-sensors.service ltfa-frames.service"])
        self.assertEqual(stat.S_IMODE(os.stat("/run/ltfa-install.lock").st_mode), 0o600)

    @sandboxed
    def test_again_and_over_the_prototype_which_had_no_version(self):
        (OPT / "ltfa").mkdir(mode=0o777)
        (OPT / "ltfa/old-file").write_text("x")
        (UNITS / "ltfa-frames.service").write_text("old")
        self.install()
        self.assertEqual(self.tree(), INSTALLED)
        self.install()
        self.assertEqual(self.tree(), INSTALLED)
        self.install("2.10.0")
        self.assertEqual(rootpart.installed_version(), "2.10.0")

    @sandboxed
    def test_an_older_version_is_refused(self):
        self.install("2.10.0")
        before = self.calls()
        self.refused("newer", rootpart.install_root_part, *self.package("2.9.9"))
        self.assertEqual(rootpart.installed_version(), "2.10.0")
        self.assertEqual(self.calls(), before)
        self.assertEqual(self.tree(), INSTALLED)

    @sandboxed
    def test_a_package_changed_after_the_first_check_is_refused_by_root(self):
        path, sha = self.package()
        other, _ = self.package("6.6.6", name="other.tar.gz")
        # The other program acts in the last moment before root reads: it writes into the open file.
        self.stand_in("/usr/bin/newgrp", f'cat "{other}" > "{path}"; exec "$@"')
        with mock.patch.object(rootpart, "_privileged", lambda: ["/usr/bin/newgrp"]), mock.patch.object(rootpart, "has_password", lambda: True):
            self.refused("changed", rootpart.install_root_part, path, sha)
        self.assertEqual(self.tree(), {})
        self.assertEqual(self.calls(), [])

    @sandboxed
    def test_a_file_put_in_the_packages_place_is_not_read(self):
        path, sha = self.package()
        other, _ = self.package("6.6.6", name="other.tar.gz")
        self.stand_in("/usr/bin/newgrp", f'ln -sf "{other}" "{path}"; exec "$@"')
        with mock.patch.object(rootpart, "_privileged", lambda: ["/usr/bin/newgrp"]), mock.patch.object(rootpart, "has_password", lambda: True):
            rootpart.install_root_part(path, sha)
        self.assertEqual(rootpart.installed_version(), "2.2.0")

    @sandboxed
    def test_the_command_as_root_checks_by_itself_and_takes_any_argument_as_text(self):
        path, sha = self.package()
        for bad in ("", "x", sha.upper(), sha + " ", "*", "$(touch /run/owned)", "'; touch /run/owned; '", sha + "\n" + sha):
            with open(path, "rb") as f:
                r = subprocess.run([*rootpart.SHELL, rootpart.INSTALL, "ltfa", bad], stdin=f, capture_output=True)
            self.assertEqual(r.returncode, 10, (bad, r.stderr))
        self.assertEqual(self.tree(), {})
        self.assertFalse(os.path.exists("/run/owned"))

    @sandboxed
    def test_the_callers_environment_reaches_nothing(self):
        evil = self.dir / "evil"
        evil.mkdir()
        for name in ("tar", "sha256sum", "bash", "systemctl"):
            (evil / name).write_text("#!/bin/sh\ntouch /run/owned\nexit 1\n")
            (evil / name).chmod(0o755)
        (evil / "env.sh").write_text("touch /run/owned\n")
        path, sha = self.package()
        env = {"PATH": f"{evil}:/usr/bin", "BASH_ENV": str(evil / "env.sh"), "ENV": str(evil / "env.sh"), "BASH_FUNC_tar%%": "() { touch /run/owned; }",
               "SHELLOPTS": "xtrace", "IFS": "/", DIRTY.split("=", 1)[0]: DIRTY.split("=", 1)[1]}
        with mock.patch.dict(os.environ, env):
            rootpart.install_root_part(path, sha)
            rootpart.remove_root_part()
        self.assertFalse(os.path.exists("/run/owned"))

    @sandboxed
    def test_links_and_special_files_are_refused(self):
        secret = Path("/run/secret")
        secret.write_text("s")
        kinds = {
            "a link": lambda add: add("root/x", b"", type=tarfile.SYMTYPE, linkname="/run/secret"),
            "a linked folder": lambda add: (add("root/d", b"", type=tarfile.SYMTYPE, linkname="/run"), add("root/d/secret", b"changed")),
            "a hard link": lambda add: add("root/x", b"", type=tarfile.LNKTYPE, linkname="/run/secret"),
            "a pipe": lambda add: add("root/x", b"", type=tarfile.FIFOTYPE),
            "a device": lambda add: add("root/x", b"", type=tarfile.CHRTYPE, devmajor=1, devminor=3),
            "the folder itself": lambda add: add("root", b"", type=tarfile.SYMTYPE, linkname="/run"),
        }
        for kind, change in kinds.items():
            with self.subTest(kind):
                self.refused("changed", rootpart.install_root_part, *self.package(change=change))
                self.assertEqual(self.tree(), {})
                self.assertEqual(secret.read_text(), "s")
        outside = lambda add: add("root/../../../run/escaped", b"x")
        self.refused("failed", rootpart.install_root_part, *self.package(change=outside))
        self.assertFalse(os.path.exists("/run/escaped"))
        self.assertEqual(self.tree(), {})

    @sandboxed
    def test_an_incomplete_package_changes_nothing(self):
        for version in (None, "", "2.2", "2.2.0; x", "02.2.0"):
            with self.subTest(version):
                self.refused("failed", rootpart.install_root_part, *self.package(version))
        empty = self.dir / "empty"
        for data in (b"", b"no archive"):
            empty.write_bytes(data)
            self.refused("failed", rootpart.install_root_part, empty, hashlib.sha256(data).hexdigest())
        self.assertEqual(self.tree(), {})
        self.assertEqual(self.calls(), [])

    @sandboxed
    def test_what_an_interrupted_run_left_is_cleared(self):
        (OPT / ".ltfa-new/root/sub").mkdir(parents=True)
        (OPT / ".ltfa-new/root/install").write_text("touch /run/owned")
        (UNITS / ".ltfa-sensors.service.new").write_text("half")
        self.install()
        self.assertEqual(self.tree(), INSTALLED)
        os.symlink("/run", OPT / ".ltfa-new")
        self.install()
        self.assertEqual(self.tree(), INSTALLED)
        self.assertTrue(self.log.exists())                # /run was not emptied through the link
        self.assertFalse(os.path.exists("/run/package"))  # nor written to

    @sandboxed
    def test_only_one_at_a_time(self):
        package = self.package()
        with open("/run/ltfa-install.lock", "w") as lock:
            subprocess.run(["flock", "-n", str(lock.fileno())], pass_fds=[lock.fileno()], check=True)
            self.refused("busy", rootpart.install_root_part, *package)
            self.refused("busy", rootpart.remove_root_part)
        rootpart.install_root_part(*package)

    @sandboxed
    def test_when_the_services_cannot_be_started_the_old_ones_come_back(self):
        fail = Path("/run/fail")
        for step in ("daemon-reload", "enable ltfa-sensors.service ltfa-frames.service", "restart ltfa-sensors.service ltfa-frames.service"):
            with self.subTest(step):
                fail.write_text(step)
                self.refused("failed", rootpart.install_root_part, *self.package())
                self.assertEqual(self.tree(), {})
                fail.unlink()
                self.install("2.1.0")
                (UNITS / "ltfa-frames.service").write_text("the old one")
                fail.write_text(step)
                self.refused("failed", rootpart.install_root_part, *self.package())
                self.assertEqual(self.tree(), INSTALLED)
                self.assertEqual(rootpart.installed_version(), "2.1.0")
                self.assertEqual((UNITS / "ltfa-frames.service").read_text(), "the old one")
                self.assertEqual(self.calls()[-3:], ["systemctl daemon-reload", "systemctl restart ltfa-sensors.service", "systemctl restart ltfa-frames.service"])
                fail.unlink()
                rootpart.remove_root_part()

    @sandboxed
    def test_when_it_is_ended_halfway_the_old_ones_come_back(self):
        self.install("2.1.0")
        # Ended between the exchange of the files and the start of the services.
        self.stand_in("/usr/bin/systemctl", '[ "$1" != enable ] || kill $PPID')
        self.refused("failed", rootpart.install_root_part, *self.package())
        self.assertEqual(self.tree(), INSTALLED)
        self.assertEqual(rootpart.installed_version(), "2.1.0")

    @sandboxed
    def test_a_full_disk_keeps_the_old_version(self):
        self.mount("-t", "tmpfs", "-o", "size=400k,mode=755", "tmpfs", "/opt")
        self.mount("-t", "tmpfs", "-o", "size=12k,mode=755", "tmpfs", str(UNITS))
        self.install("2.1.0")
        calls = self.calls()
        for where, change in (("/opt", lambda add: add("root/more", os.urandom(1 << 20))), ("/etc", None)):
            with self.subTest(where):
                if where == "/etc":
                    (UNITS / "other").write_bytes(b"x" * 4096)
                self.assertIn("No space left", self.refused("failed", rootpart.install_root_part, *self.package(change=change)))
                (UNITS / "other").unlink(missing_ok=True)
                self.assertEqual(self.tree(), INSTALLED)
                self.assertEqual(rootpart.installed_version(), "2.1.0")
                self.assertEqual(self.calls(), calls)

    @sandboxed
    def test_a_lock_on_a_file_that_was_removed_meanwhile_does_not_count(self):
        """A removal deletes the lock file at its end. Who opened it before that and locks it afterwards would not be alone."""
        self.install("2.1.0")
        package, calls = self.package(), self.calls()
        shutil.copy("/usr/bin/flock", self.dir / "flock")
        for other in ("", "; : >/run/ltfa-install.lock"):  # nobody else so far, or already the next one
            self.stand_in("/usr/bin/flock", f'rm /run/ltfa-install.lock{other}; exec "{self.dir}/flock" "$@"')
            for call, arguments in ((rootpart.install_root_part, package), (rootpart.remove_root_part, ()), (rootpart.update_root_part, ("2.2.0",))):
                with self.subTest(call.__name__, other=other):
                    self.refused("busy", call, *arguments)
                    self.assertEqual((self.tree(), rootpart.installed_version(), self.calls()), (INSTALLED, "2.1.0", calls))
        self.stand_in("/usr/bin/flock", f'exec "{self.dir}/flock" "$@"')
        rootpart.install_root_part(*package)
        self.assertEqual(rootpart.installed_version(), "2.2.0")


class Remove(Sandbox):
    @sandboxed
    def test_nothing_is_left(self):
        self.install()
        (UNITS / "multi-user.target.wants").mkdir()
        for s in rootpart.SERVICES:
            os.symlink(f"/etc/systemd/system/{s}.service", UNITS / f"multi-user.target.wants/{s}.service")
        for d in ("/run/ltfa", "/run/ltfa-frames/reports"):
            os.makedirs(d)
        self.log.unlink()
        rootpart.remove_root_part()
        self.assertEqual(list(self.tree()), ["/etc/systemd/system/multi-user.target.wants"])
        self.assertEqual({p.name for p in Path("/run").iterdir()} - {"mount"}, {"calls"})          # mount: of the test's own mounts
        self.assertIn("systemctl stop ltfa-sensors.service", self.calls())
        self.assertIn("systemctl stop ltfa-frames.service", self.calls())
        self.assertEqual(self.calls()[-1], "systemctl daemon-reload")

    @sandboxed
    def test_parts_that_are_gone_do_not_stop_it(self):
        self.install()
        (UNITS / "ltfa-sensors.service").unlink()
        (OPT / "ltfa/ltfa-frames.py").unlink()
        Path("/run/fail").write_text("stop ltfa-sensors.service")
        rootpart.remove_root_part()
        self.assertEqual(self.tree(), {})
        rootpart.remove_root_part()

    @sandboxed
    def test_a_service_that_does_not_stop_is_an_error(self):
        self.install()
        self.stand_in("/usr/bin/systemctl", "exit 0")
        self.refused("failed", rootpart.remove_root_part)
        self.assertEqual(self.tree(), INSTALLED)


class Update(Sandbox):
    def prepare(self):
        super().prepare()
        self.site = Path("/run/site")
        self.site.mkdir()
        # Gives the files of a release and keeps the command line.
        self.stand_in("/usr/bin/curl", """echo "curl $*" >> /run/calls; env > /run/curl-env
for a; do [ "$before" = --output ] && out=$a; before=$a; done
cp "/run/site/${a##*/}" "$out" 2>/dev/null && { printf 200; exit; }
[ ! -e /run/offline ] || { printf 000; echo 'curl: (6) Could not resolve host: github.com' >&2; exit 6; }
printf 404; echo 'curl: (22) The requested URL returned error: 404' >&2; exit 22""")
        self.install("2.2.0")
        self.log.unlink()

    def release(self, version, sha=None, **more):
        path, real = self.package(version, **more)
        shutil.copy(path, self.site / "wintelefluxana-linux-x64.tar.gz")
        (self.site / "wintelefluxana-linux-x64.tar.gz.sha256").write_text(f"{sha or real}  wintelefluxana-linux-x64.tar.gz\n")

    @sandboxed
    def test_a_newer_version(self):
        self.release("2.3.0")
        with mock.patch.dict(os.environ, {"CURL_HOME": "/tmp", "https_proxy": "http://127.0.0.1:1", "LD_LIBRARY_PATH": "/tmp"}):
            rootpart.update_root_part("2.3.0")
        self.assertEqual(rootpart.installed_version(), "2.3.0")
        self.assertEqual(self.tree(), INSTALLED)
        got = [c for c in self.calls() if c.startswith("curl")]
        base = "https://github.com/Berman510/wintelefluxana/releases/download/v2.3.0/wintelefluxana-linux-x64.tar.gz"
        self.assertEqual([c.split()[-1] for c in got], [base + ".sha256", base])
        for c in got:
            self.assertTrue(c.startswith("curl -q "), c)
            self.assertIn("--proto =https --proto-redir =https", c)
        names = {l.split("=")[0] for l in Path("/run/curl-env").read_text().splitlines()}
        self.assertLessEqual(names, {"PATH", "LC_ALL", "PWD", "SHLVL", "_", "OLDPWD"})

    @sandboxed
    def test_only_a_version_number_is_taken(self):
        self.release("2.3.0")
        for bad in ("", "latest", "v2.3.0", "2.3", "2.3.0.1", "2.3.0/../../x", "2.3.0 ", "2.3.0\n", "02.3.0", "$(touch /run/owned)", "--help",
                    "9999999.0.0", "https://example.com/p.tar.gz"):
            with self.subTest(bad):
                self.refused("failed", rootpart.update_root_part, bad)
        r = subprocess.run(["/opt/ltfa/update", "2.3.0", "/tmp/package"], capture_output=True)
        self.assertEqual(r.returncode, 15)
        self.assertEqual(self.calls(), [])
        self.assertFalse(os.path.exists("/run/owned"))

    @sandboxed
    def test_an_older_version_is_refused_before_anything_is_downloaded(self):
        self.release("2.1.9")
        self.refused("newer", rootpart.update_root_part, "2.1.9")
        self.assertEqual(self.calls(), [])
        self.assertEqual(self.tree(), INSTALLED)

    @sandboxed
    def test_a_release_that_is_not_what_it_says_is_refused(self):
        link = lambda add: add("root/x", b"", type=tarfile.SYMTYPE, linkname="/run")
        cases = {"another checksum": ("2.3.0", dict(sha="0" * 64)), "no checksum": ("2.3.0", dict(sha="<html>")), "older inside": ("2.1.0", {}),
                 "a link": ("2.3.0", dict(change=link))}
        for name, (version, more) in cases.items():
            with self.subTest(name):
                self.release(version, **more)
                self.refused("changed", rootpart.update_root_part, "2.3.0")
                self.assertEqual(rootpart.installed_version(), "2.2.0")
                self.assertEqual(self.tree(), INSTALLED)

    @sandboxed
    def test_the_same_version_is_repaired(self):
        self.release("2.2.0")
        sensors = OPT / "ltfa/ltfa-sensors.sh"
        sensors.write_text("broken")
        sensors.chmod(0o600)
        rootpart.update_root_part("2.2.0")
        self.assertEqual((self.tree(), rootpart.installed_version()), (INSTALLED, "2.2.0"))
        self.assertEqual(sensors.read_bytes(), (ROOT / "ltfa-sensors.sh").read_bytes())

    @sandboxed
    def test_a_failed_download_changes_nothing(self):
        Path("/run/offline").touch()
        self.assertIn("Could not resolve host", self.refused("download", rootpart.update_root_part, "2.3.0"))
        self.assertEqual(self.tree(), INSTALLED)

    @sandboxed
    def test_a_version_that_is_no_release_needs_its_package(self):
        self.assertIn("--package FILE", self.refused("unpublished", rootpart.update_root_part, "2.3.0"))
        self.assertEqual(self.tree(), INSTALLED)


class HardwareMarks(Sandbox):
    """What only root can read, and what comes back of it."""
    UUID, SERIAL = CASES[0]["systemUuid"], "EXAMPLE-0001"
    BOARD = ("Example Boards Inc.", "X1-E", SERIAL)
    MARK_1, MARK_2 = CASES[0]["mark"], CASES[3]["mark"]
    BY_BOARD = next(c["mark"] for c in CASES if c["name"].startswith("no usable UUID (all zeros)"))

    def prepare(self):
        super().prepare()
        self.hardware(self.UUID, *self.BOARD)

    def given(self, *keys, **more):
        """The marks of an installation, which has to succeed."""
        shutil.rmtree(OPT / "ltfa", ignore_errors=True)
        got = rootpart.install_root_part(*self.package(**more), keys)
        self.assertEqual((self.tree(), rootpart.installed_version()), (INSTALLED, "2.2.0"))
        return got

    @contextlib.contextmanager
    def messages(self):
        """What the step as root writes to standard error, which can end up in front of people."""
        said, real = [], subprocess.run

        def run(*arguments, **more):
            done = real(*arguments, **more)
            said.append(done.stderr)
            return done
        with mock.patch.object(rootpart.subprocess, "run", run):
            yield said

    @sandboxed
    def test_one_for_each_key(self):
        self.assertEqual(self.given(KEY_1), [self.MARK_1])
        self.assertEqual(self.given(KEY_2, KEY_1, KEY_2), [self.MARK_2, self.MARK_1, self.MARK_2])
        self.assertEqual(self.given(), [])
        many = [hashlib.sha256(str(i).encode()).hexdigest() for i in range(rootpart.KEYS + 1)]
        text = pcidentity.hardware_text(self.UUID, *self.BOARD)
        self.assertEqual(self.given(*many), [pcidentity.hardware_mark(k, text) for k in many[:-1]] + [""])

    @sandboxed
    def test_only_keys_of_the_right_form_reach_root(self):
        bad = ("", "x" * 64, KEY_2.upper(), KEY_2[1:], KEY_2 + "0", KEY_2 + "\n", f"{KEY_2}\n{KEY_2}", " " + KEY_2, "\uff11" * 64, "$(touch /run/owned)")
        self.assertEqual(self.given(*bad), [])
        self.assertEqual(self.given(KEY_1, *bad), [self.MARK_1] + [""] * len(bad))
        self.assertFalse(os.path.exists("/run/owned"))

    @sandboxed
    def test_every_case_of_the_contract_from_the_kernels_files(self):
        for case in CASES:
            with self.subTest(case["name"]):
                self.hardware(case["systemUuid"] or "", *(part or "" for part in case["board"]))
                r = subprocess.run(["/usr/bin/python3", "-I", MARKS], input=f"{case['key']}\n{KEY_2}".encode(), capture_output=True)
                self.assertEqual((r.returncode, r.stderr), (0, b""))
                text = pcidentity.hardware_text(case["systemUuid"] or "", *(part or "" for part in case["board"]))
                self.assertEqual(r.stdout.decode().split(), [case["mark"], pcidentity.hardware_mark(KEY_2, text)] if case["mark"] else [])

    @sandboxed
    def test_the_program_that_runs_as_root_checks_the_keys_by_itself(self):
        for bad in (b"", b"\n", KEY_1[1:].encode(), KEY_1.upper().encode(), f"{KEY_1}\n\n{KEY_2}".encode(), f"{KEY_1}\nx".encode(), bytes(range(256)),
                    (KEY_1 + "\n").encode() * (rootpart.KEYS + 1), b"0" * (1 << 20)):
            r = subprocess.run(["/usr/bin/python3", "-I", MARKS], input=bad, capture_output=True)
            self.assertEqual((r.returncode, r.stdout, r.stderr), (1, b"", b""), bad[:80])

    @sandboxed
    def test_a_pc_without_a_usable_id_has_none(self):
        for ids in ((None,) * 4, ("",) * 4, ("00000000-0000-0000-0000-000000000000", "To be filled by O.E.M.", "", "Default string")):
            with self.subTest(ids):
                self.hardware(*ids)
                self.assertEqual(self.given(KEY_1), [])
        self.hardware(None, *self.BOARD)
        self.assertEqual(self.given(KEY_1), [self.BY_BOARD])

    @sandboxed
    def test_an_id_that_cannot_be_read_is_not_taken_for_a_missing_one(self):
        """The mainboard's mark would say that this is another PC."""
        folder = self.hardware(None, *self.BOARD)
        (folder / "product_uuid").mkdir()
        self.assertEqual(self.given(KEY_1), [])

    @sandboxed
    def test_the_updater_gives_them_too(self):
        path, sha = self.package("2.3.0", name="release")
        Path("/run/release.sha256").write_text(f"{sha}  x\n")
        self.stand_in("/usr/bin/curl", f'for a; do [ "$before" = --output ] && out=$a; before=$a; done; case $out in *.sha256) cat /run/release.sha256;; *) cat "{path}";; esac >"$out"')
        self.install()
        self.assertEqual(rootpart.update_root_part("2.3.0", [KEY_1, KEY_2]), [self.MARK_1, self.MARK_2])
        self.assertEqual(rootpart.installed_version(), "2.3.0")
        self.assertEqual(rootpart.update_root_part("2.3.0"), [])

    @sandboxed
    def test_neither_keys_nor_ids_are_seen_by_anyone_else(self):
        # Just before the marks are made, and just after: what every process shows of itself, and every file that root wrote.
        shutil.copy("/usr/bin/timeout", self.dir / "timeout")
        look = "cat /proc/[0-9]*/cmdline /proc/[0-9]*/environ >>/run/seen 2>/dev/null; cat $(find /opt /etc/systemd/system /run/ltfa* -type f) >>/run/seen"
        self.stand_in("/usr/bin/timeout", f'{look}; "{self.dir}/timeout" "$@"; r=$?; {look}; exit $r')
        # Of this run only: other tests can be running on this PC.
        ids, keys = [str(uuid.uuid4()), "Example Boards Inc.", "X1-E", secrets.token_hex(8)], [secrets.token_hex(32), secrets.token_hex(32)]
        self.hardware(*ids)
        marks = [pcidentity.hardware_mark(k, pcidentity.hardware_text(*ids)) for k in keys]
        secret = [s.encode() for s in (*keys, *marks, ids[0], ids[0].upper(), ids[3], ids[3].upper())]
        with self.messages() as said:
            self.assertEqual(self.given(*keys), marks)
        seen = Path("/run/seen").read_bytes()
        self.assertIn(rootpart.INSTALL.encode(), seen)     # it did look
        self.assertIn(MARKS.name.encode(), seen)
        for s in secret:
            self.assertNotIn(s, seen)
        self.assertEqual(said, [b""])

    @sandboxed
    def test_a_failure_does_not_fail_the_installation_and_tells_nothing(self):
        scripts = {"it ends with an error": f"raise SystemExit('{self.SERIAL}')", "it is no program": "(", "too few": f"print('{self.MARK_1}')",
                   "too many": f"print('{self.MARK_1}\\n' * 3)", "no marks": "print('x\\ny')", "no text": "import os; os.write(1, bytes(range(256)))",
                   "killed": "import os; os.kill(os.getpid(), 9)", "it stays": "import time; time.sleep(60)"}
        for name, script in scripts.items():
            with self.subTest(name):
                began = time.monotonic()
                with self.messages() as said:
                    self.assertEqual(self.given(KEY_1, KEY_2, change=lambda add: add(f"root/{MARKS.name}", script.encode())), [])
                self.assertLess(time.monotonic() - began, 20)
                self.assertNotIn(self.SERIAL.encode(), said[0])
        self.stand_in("/usr/bin/timeout", "exit 127")
        self.assertEqual(self.given(KEY_1), [])

    @sandboxed
    def test_what_other_programs_write_does_not_get_between_them(self):
        self.stand_in("/usr/bin/systemctl", 'echo "Created symlink."')
        self.assertEqual(self.given(KEY_1, KEY_2), [self.MARK_1, self.MARK_2])

    @sandboxed
    def test_a_failed_installation_is_told_as_without_keys(self):
        path, sha = self.package()
        self.stand_in("/usr/bin/newgrp", f'echo more >> "{path}"; exec "$@"')
        with mock.patch.object(rootpart, "_privileged", lambda: ["/usr/bin/newgrp"]), mock.patch.object(rootpart, "has_password", lambda: True):
            self.refused("changed", rootpart.install_root_part, path, sha, [KEY_1])
        self.assertEqual(self.tree(), {})
        Path("/run/fail").write_text("daemon-reload")
        self.refused("failed", rootpart.install_root_part, *self.package(), [KEY_1])
        self.assertEqual(self.tree(), {})

    @sandboxed
    def test_a_terminal_a_file_or_nothing_as_standard_output_is_neither_read_nor_written(self):
        import pty
        path, sha = self.package()
        master, terminal = pty.openpty()
        os.write(master, KEY_1.encode() + b"\n")
        r, w = os.pipe()
        with open("/run/file", "w+b") as file:
            for out in (terminal, w, file, None):
                with self.subTest(out), open(path, "rb") as f:
                    began = time.monotonic()
                    close = (lambda: os.close(1)) if out is None else None
                    self.assertEqual(subprocess.run([*rootpart.SHELL, rootpart.INSTALL, "ltfa", sha], stdin=f, stdout=out, preexec_fn=close).returncode, 0)
                    self.assertLess(time.monotonic() - began, 8)
            self.assertEqual(file.read(), b"")
        os.close(w)
        self.assertEqual(os.read(r, 100), b"")
        for fd in (r, master, terminal):
            os.close(fd)

    @sandboxed
    def test_when_the_program_that_asked_is_gone_the_installation_is_complete(self):
        path, sha = self.package()
        ours, roots = socket.socketpair()
        ours.sendall(KEY_1.encode())
        ours.close()
        with open(path, "rb") as f, roots:
            self.assertEqual(subprocess.run([*rootpart.SHELL, rootpart.INSTALL, "ltfa", sha], stdin=f, stdout=roots).returncode, 0)
        self.assertEqual(self.tree(), INSTALLED)


class Interrupted(Sandbox):
    """Signals at every moment of a run: each program that the scripts start stands for two, just before it and just after it."""

    PROGRAMS = ("head", "sha256sum", "tar", "mkdir", "install", "cp", "sync", "mv", "rm", "cat", "systemctl", "curl", "timeout")

    def prepare(self):
        super().prepare()
        self.site = Path("/run/site")
        self.site.mkdir()
        self.stand_in("/usr/bin/curl", 'for a; do [ "$before" = --output ] && out=$a; before=$a; done; cp "/run/site/${a##*/}" "$out"')
        (self.dir / "real").mkdir()
        self.packages = {v: self.package(v, name=v, change=functools.partial(self.marked, v)) for v in ("2.1.0", "2.2.0")}
        name = "wintelefluxana-linux-x64.tar.gz"
        path, sha = self.packages["2.2.0"]
        shutil.copy(path, self.site / name)
        (self.site / (name + ".sha256")).write_text(f"{sha}  {name}\n")

    @staticmethod
    def marked(version, add):
        """Each file says of which version it is, so that a mixture of two is noticed."""
        for f in FILES[1:]:
            add(f"root/{f}", (ROOT / f).read_bytes() + f"# {version}\n".encode(), 0o755)

    def signals_at_programs(self):
        """From now on every program of the scripts looks into /run/plan for its turn: number, before or after, signal, whom, once or on."""
        for name in self.PROGRAMS:
            path = f"/usr/bin/{name}"
            shutil.copy(path, self.dir / "real" / name)
            self.stand_in(path, f"""read -r at when signal whom times </run/plan; read -r n </run/n; echo $((++n)) >/run/n
case $whom in group) whom=0;; parent) whom=$PPID;; first) read -r _ _ _ _ whom _ </proc/$$/stat;; esac
hit() {{ [ "$when" = "$1" ] && {{ [ $n = "$at" ] || {{ [ "$times" = on ] && [ $n -gt "$at" ]; }}; }} && : >/run/hit && kill -"$signal" "$whom"; }}
hit before
"{self.dir}/real/{name}" "$@"; r=$?
hit after
exit $r""")

    def state(self):
        """The version that is installed in full, or None for nothing at all. Anything in between fails."""
        found = self.tree()
        if not found:
            return None
        self.assertEqual(found, INSTALLED)
        version = rootpart.installed_version()
        for f in FILES[1:4]:
            self.assertTrue((OPT / "ltfa" / f).read_bytes().endswith(f"# {version}\n".encode()), f)
        for f in FILES[4:]:
            self.assertTrue((UNITS / f).read_bytes().endswith(f"# {version}\n".encode()), f)
        return version

    def start(self, command, **more):
        package = self.packages["2.2.0"]
        if command == "update":
            return subprocess.Popen(["/opt/ltfa/update", "2.2.0"], stdin=subprocess.DEVNULL, stderr=subprocess.PIPE, start_new_session=True, **more)
        if command == "remove":
            return subprocess.Popen([*rootpart.SHELL, rootpart.REMOVE, "ltfa"], stdin=subprocess.DEVNULL, stderr=subprocess.PIPE, start_new_session=True)
        if command == "python":
            code = f"from pathlib import Path; from ltfa import rootpart; rootpart.install_root_part(Path({str(package[0])!r}), {package[1]!r})"
            return subprocess.Popen([sys.executable, "-B", "-c", code], cwd=LINUX, stdin=subprocess.DEVNULL, stderr=subprocess.PIPE, start_new_session=True)
        if command == "python with keys":
            code = f"from pathlib import Path; from ltfa import rootpart; rootpart.install_root_part(Path({str(package[0])!r}), {package[1]!r}, [{KEY_1!r}])"
            return subprocess.Popen([sys.executable, "-B", "-c", code], cwd=LINUX, stdin=subprocess.DEVNULL, stderr=subprocess.PIPE, start_new_session=True)
        if command == "install with keys":
            ours, roots = socket.socketpair()
            ours.sendall(KEY_1.encode())
            ours.shutdown(socket.SHUT_WR)
            self.addCleanup(ours.close)
            with roots:
                return self.start("install", stdout=roots, **more)
        with open(package[0], "rb") as f:
            return subprocess.Popen([*rootpart.SHELL, rootpart.INSTALL, "ltfa", package[1]], stdin=f, stderr=subprocess.PIPE, start_new_session=True, **more)

    def begin_with(self, before, cut=False):
        """What every run of the test starts from. cut: the power went off between the two renames of an upgrade."""
        if before:
            rootpart.install_root_part(*self.packages[before])
        if cut:
            (OPT / ".ltfa-new/old").mkdir(parents=True)
            (OPT / ".ltfa-new").chmod(0o700)
            (OPT / "ltfa").rename(OPT / ".ltfa-new/old/ltfa")
        for folder, name in ((OPT, "opt"), (UNITS, "units")):
            shutil.copytree(folder, self.dir / "saved" / name)

    def back_to_the_start(self):
        for folder, name in ((OPT, "opt"), (UNITS, "units")):
            for p in folder.iterdir():
                shutil.rmtree(p) if p.is_dir() and not p.is_symlink() else p.unlink()
            shutil.copytree(self.dir / "saved" / name, folder, dirs_exist_ok=True)
        self.log.unlink(missing_ok=True)
        Path("/run/hit").unlink(missing_ok=True)

    def every_moment(self, command, before, signal, whom="group", times="once", sides=("before", "after"), check=None, cut=False):
        """Run the command once for each moment, from the same start, and check what is there when all of it has ended."""
        self.begin_with(before, cut)
        self.signals_at_programs()
        plan, count, hit, results = Path("/run/plan"), Path("/run/n"), Path("/run/hit"), []
        for side in sides:
            at = 0
            while True:
                at += 1
                self.back_to_the_start()
                Path("/run/plan.hit").write_text(f"{at}\n")
                plan.write_text(f"{at} {side} {signal} {whom} {times}\n")
                count.write_text("0\n")
                with self.subTest(command=command, signal=signal, whom=whom, times=times, at=at, side=side):
                    p = self.start(command)
                    said = p.communicate(timeout=30)[1].decode()
                    if command == "python" and signal == "INT" and times == "once":      # it came back only when all was over
                        subprocess.run(["flock", "-n", "/run/ltfa-install.lock", "true"], check=True)
                    subprocess.run(["flock", "-w", "20", "/run/ltfa-install.lock", "true"], check=True)
                    plan.write_text("0 - - - -\n")
                    (check or self.settled)(before, p.returncode, said)
                    results.append(p.returncode)
                if not hit.exists():                      # the run had fewer programs
                    self.assertEqual(results[-1:], [0])
                    break
            self.assertGreater(at, 10 if command != "remove" else 5)
        return results

    def settled(self, before, code, said):
        """Either the new version or what was there before, and the answer says which."""
        if "KeyboardInterrupt" in said and Path("/run/plan.hit").read_text() == Path("/run/n").read_text() and self.state() == "2.2.0":
            return                                        # Ctrl-C while the finished installation cleared up: nothing to take back
        self.assertEqual(self.state(), "2.2.0" if code == 0 else before, (code, said))
        calls = [c for c in self.calls() if c.startswith("systemctl")]
        if code and before and calls:                     # the old services run again
            self.assertEqual(calls[-2:], ["systemctl restart ltfa-sensors.service", "systemctl restart ltfa-frames.service"])

    @sandboxed
    def test_an_upgrade_when_the_terminal_is_closed(self):
        self.assertGreater(len([c for c in self.every_moment("install", "2.1.0", "HUP") if c]), 20)

    @sandboxed
    def test_an_upgrade_that_is_ended(self):
        self.every_moment("install", "2.1.0", "TERM")

    @sandboxed
    def test_an_upgrade_with_ctrl_c(self):
        self.every_moment("install", "2.1.0", "INT")

    @sandboxed
    def test_an_upgrade_with_ctrl_backslash(self):
        self.every_moment("install", "2.1.0", "QUIT", sides=("after",))

    @sandboxed
    def test_a_first_install_when_the_terminal_is_closed(self):
        self.every_moment("install", None, "HUP")

    @sandboxed
    def test_a_first_install_that_is_ended(self):
        self.every_moment("install", None, "TERM")

    @sandboxed
    def test_signals_that_do_not_stop_coming(self):
        self.every_moment("install", "2.1.0", "HUP", times="on")

    @sandboxed
    def test_signals_that_do_not_stop_coming_at_a_first_install(self):
        self.every_moment("install", None, "TERM", times="on", sides=("after",))

    @sandboxed
    def test_a_signal_to_only_one_of_the_shells(self):
        self.every_moment("install", "2.1.0", "TERM", whom="parent")

    def only_the_first_shell(self, command):
        """It waits for the installation and answers as that ended. pkexec is sent such a signal when the program that asked is gone."""
        results = self.every_moment(command, "2.1.0", "TERM", whom="first")
        self.assertIn(0, results[:-1])                    # a late one changes nothing
        self.assertGreater(len(results) - results.count(0), 8)

    @sandboxed
    def test_a_signal_to_only_the_first_shell(self):
        self.only_the_first_shell("install")

    @sandboxed
    def test_a_signal_to_only_the_updaters_shell(self):
        self.only_the_first_shell("update")

    @sandboxed
    def test_ended_before_the_exchange_no_service_is_touched(self):
        self.install("2.1.0")
        calls = self.calls()
        self.stand_in("/usr/bin/sync", "kill $PPID")
        self.refused("failed", rootpart.install_root_part, *self.package())
        self.assertEqual(self.calls(), calls)
        self.assertEqual((self.tree(), rootpart.installed_version()), (INSTALLED, "2.1.0"))

    @sandboxed
    def test_the_updater_when_the_terminal_is_closed(self):
        self.every_moment("update", "2.1.0", "HUP")

    @sandboxed
    def test_the_updater_when_it_is_ended(self):
        self.every_moment("update", "2.1.0", "TERM", sides=("after",))

    @sandboxed
    def test_ctrl_c_in_the_program_that_asked_for_an_upgrade(self):
        self.every_moment("python", "2.1.0", "INT")

    @sandboxed
    def test_ctrl_c_in_the_program_that_asked_for_a_first_install(self):
        self.every_moment("python", None, "INT", sides=("after",))

    @sandboxed
    def test_a_signal_while_the_hardware_marks_are_made_changes_nothing(self):
        self.hardware(*CASES[0]["board"], "EXAMPLE-0001")
        self.assertEqual(self.every_moment("install with keys", "2.1.0", "TERM")[-3:-1], [0, 0])       # timeout, and rm after it

    @sandboxed
    def test_ctrl_c_in_the_program_that_asked_while_the_hardware_marks_are_made(self):
        self.hardware(*CASES[0]["board"], "EXAMPLE-0001")
        runs = []

        def check(before, code, said):
            runs.append((*(int(Path(p).read_text()) for p in ("/run/plan.hit", "/run/n")), code, self.state()))
        self.every_moment("python with keys", "2.1.0", "INT", check=check)
        programs = runs[-1][1]                            # of a run that nothing ended: timeout and rm are its last two
        for at, _, code, state in runs:
            self.assertEqual(state, "2.2.0" if at >= programs - 1 else "2.1.0", (at, programs))
            self.assertEqual(code == 0, at > programs, (at, programs))
        self.assertEqual(len(runs), 2 * (programs + 1))

    @sandboxed
    def test_the_program_that_asked_is_gone_with_its_terminal(self):
        def check(before, code, said):                    # its own end says nothing of the installation
            self.assertIn(self.state(), ("2.1.0", "2.2.0"))
        self.every_moment("python", "2.1.0", "HUP", sides=("after",), check=check)

    @sandboxed
    def test_the_program_that_asked_and_an_impatient_person(self):
        def check(before, code, said):
            self.assertIn(self.state(), ("2.1.0", "2.2.0"))
        self.every_moment("python", "2.1.0", "INT", times="on", sides=("after",), check=check)

    @sandboxed
    def test_a_removal_goes_on_to_its_end(self):
        def check(before, code, said):
            self.assertEqual((code, self.tree()), (0, {}), said)
        self.every_moment("remove", "2.1.0", "HUP", check=check)

    @sandboxed
    def test_after_a_power_cut_a_failing_run_does_not_lose_the_old_version(self):
        broken = self.package("2.1", name="broken")
        def check(before, code, said):
            shutil.rmtree(OPT / ".ltfa-new/root", ignore_errors=True)
            self.refused("failed", rootpart.install_root_part, *broken)
            self.assertIn(rootpart.installed_version(), ("2.1.0", "2.2.0"))
            rootpart.install_root_part(*self.packages["2.2.0"])
            self.assertEqual(self.state(), "2.2.0")
        self.every_moment("install", "2.1.0", "KILL", check=check)

    @sandboxed
    def test_after_a_power_cut_a_signal_does_not_lose_the_old_version(self):
        self.every_moment("install", "2.1.0", "HUP", cut=True)

    @sandboxed
    def test_after_a_power_cut_signals_that_do_not_stop_coming_do_not_lose_the_old_version(self):
        self.every_moment("install", "2.1.0", "TERM", times="on", sides=("before",), cut=True)

    @sandboxed
    def test_when_the_old_version_cannot_be_put_back_it_is_not_deleted(self):
        self.begin_with("2.1.0", cut=True)
        shutil.copy("/usr/bin/mv", self.dir / "real/mv")
        self.stand_in("/usr/bin/mv", "exit 1")
        self.refused("failed", rootpart.install_root_part, *self.packages["2.2.0"])
        self.assertEqual((OPT / ".ltfa-new/old/ltfa/VERSION").read_text(), "2.1.0\n")
        self.stand_in("/usr/bin/mv", f'exec "{self.dir}/real/mv" "$@"')
        rootpart.install_root_part(*self.packages["2.2.0"])
        self.assertEqual(self.state(), "2.2.0")

    @sandboxed
    def test_when_only_the_installing_script_is_killed_the_old_version_comes_back(self):
        """Between its two renames, when /opt/ltfa is missing. Nothing in that script can answer SIGKILL: the shell that waits for it does."""
        self.begin_with("2.1.0")
        shutil.copy("/usr/bin/mv", self.dir / "real/mv")
        self.stand_in("/usr/bin/mv", f'"{self.dir}/real/mv" "$@" || exit; [ "$2" != /opt/ltfa ] || kill -KILL $PPID')
        for command in ("install", "update"):
            with self.subTest(command):
                self.back_to_the_start()
                p = self.start(command)
                said = p.communicate(timeout=30)[1]
                self.assertEqual(p.returncode, 128 + 9, said)
                for s in rootpart.SERVICES:               # written beside their places, and used or removed by the next run
                    (UNITS / f".{s}.service.new").unlink()
                self.assertEqual(self.state(), "2.1.0")

    def between_all_commands(self, script, argument, before, more):
        """Signals to the first shell just before the commands of its own, also those of its traps: one, and as many more after it."""
        at = 0
        while True:
            at += 1
            self.back_to_the_start()
            # Bash runs the DEBUG trap before each command. The script itself is unchanged.
            spy = f"""set -T; n_=0; trap '(( ++n_ < {at} || n_ > {at + more} )) || {{ : >/run/hit; kill -HUP $$; kill -TERM $$; }}' DEBUG\n"""
            with self.subTest(at=at, more=more), open(self.packages["2.2.0"][0], "rb") as f:
                r = subprocess.run([*rootpart.SHELL, spy + script, "ltfa", argument], stdin=f, capture_output=True, timeout=30)
                self.assertEqual(self.state(), "2.2.0" if r.returncode == 0 else before, (r.returncode, r.stderr))
            if not os.path.exists("/run/hit"):
                break
        self.assertGreater(at, 15)

    @sandboxed
    def test_signals_between_the_commands_of_an_installation_leave_nothing_behind(self):
        self.begin_with("2.1.0")
        for more in (0, 1, 10**6):
            self.between_all_commands(rootpart.INSTALL, self.packages["2.2.0"][1], "2.1.0", more)

    @sandboxed
    def test_signals_between_the_commands_of_a_refused_installation_leave_nothing_behind(self):
        self.begin_with(None)
        for more in (0, 1, 10**6):
            self.between_all_commands(rootpart.INSTALL, "0" * 64, None, more)

    @sandboxed
    def test_signals_between_the_commands_of_the_updater_leave_nothing_behind(self):
        self.begin_with("2.1.0")
        for more in (0, 1, 10**6):
            self.between_all_commands((ROOT / "update").read_text("utf-8"), "2.2.0", "2.1.0", more)

    def nobody_listens(self, command):
        """Run with standard error a pipe whose reader is gone."""
        r, w = os.pipe()
        os.close(r)
        try:
            with open(self.packages["2.2.0"][0], "rb") as f:
                return subprocess.run(command, stdin=f, stderr=w, timeout=30).returncode
        finally:
            os.close(w)

    @sandboxed
    def test_a_failing_step_is_undone_also_when_nobody_reads_the_messages(self):
        command = [*rootpart.SHELL, rootpart.INSTALL, "ltfa", self.packages["2.2.0"][1]]
        for before in (None, "2.1.0"):
            for step in ("daemon-reload", "enable ltfa-sensors.service ltfa-frames.service", "restart ltfa-sensors.service ltfa-frames.service"):
                for updater in (False, True) if before else (False,):
                    with self.subTest(before=before, step=step, updater=updater):
                        rootpart.remove_root_part()
                        if before:
                            rootpart.install_root_part(*self.packages[before])
                        Path("/run/fail").write_text(step)
                        code = self.nobody_listens(["/opt/ltfa/update", "2.2.0"] if updater else command)
                        Path("/run/fail").unlink()
                        self.assertEqual(code, 1)
                        self.assertEqual(self.state(), before)

    @sandboxed
    def test_what_is_refused_is_refused_also_when_nobody_reads_the_messages(self):
        path, sha = self.package(change=lambda add: add("root/x", b"", type=tarfile.SYMTYPE, linkname="/run"))
        self.packages["2.2.0"] = path, sha
        self.assertEqual(self.nobody_listens([*rootpart.SHELL, rootpart.INSTALL, "ltfa", sha]), 13)
        self.assertEqual(self.tree(), {})
        rootpart.install_root_part(*self.packages["2.1.0"])
        name = "wintelefluxana-linux-x64.tar.gz"
        shutil.copy(path, self.site / name)
        (self.site / (name + ".sha256")).write_text(f"{sha}  {name}\n")
        self.assertNotEqual(self.nobody_listens(["/opt/ltfa/update", "2.2.0"]), 0)
        self.assertEqual(self.state(), "2.1.0")
        self.packages["2.0.0"] = self.package("2.0.0")
        self.packages["2.2.0"] = self.packages["2.0.0"]
        self.assertEqual(self.nobody_listens([*rootpart.SHELL, rootpart.INSTALL, "ltfa", self.packages["2.0.0"][1]]), 11)
        self.assertEqual(self.state(), "2.1.0")


class Sensors(Sandbox):
    """ltfa-sensors.sh with made-up hardware."""

    def prepare(self):
        super().prepare()
        for folder in ("/sys/fs/cgroup", "/sys/class"):
            self.mount("-t", "tmpfs", "tmpfs", folder)
        devices = self.dir / "dev"            # without the real drives
        devices.mkdir()
        (devices / "null").touch()
        (devices / "fd").symlink_to("/proc/self/fd")
        self.mount("--bind", "/dev/null", str(devices / "null"))
        self.mount("--rbind", str(devices), "/dev")
        self.stand_in("/usr/bin/sleep", 'echo "sleep $*" >> /run/calls; read -rt 0.02 <> <(:) || :')
        self.stand_in("/usr/sbin/modprobe", 'echo "modprobe $*" >> /run/calls')
        self.rapl = Path("/sys/class/powercap/intel-rapl:0")
        self.rapl.mkdir(parents=True)
        (self.rapl / "name").write_text("package-0\n")
        (self.rapl / "energy_uj").write_text("1000\n")
        self.events = Path("/sys/fs/cgroup/user.slice/user-1000.slice/user@1000.service/app.slice/ltfa-telegraf.service/cgroup.events")
        os.mkdir("/run/ltfa")

    def start(self):
        p = subprocess.Popen([ROOT / "ltfa-sensors.sh"] if os.access(ROOT / "ltfa-sensors.sh", os.X_OK) else ["/usr/bin/bash", ROOT / "ltfa-sensors.sh"],
                             env={"RUNTIME_DIRECTORY": "/run/ltfa", "PATH": "/nowhere"}, stderr=subprocess.PIPE)
        self.addCleanup(p.stderr.close)
        self.addCleanup(p.wait)
        self.addCleanup(p.kill)
        self.process = p

    def wait(self, condition):
        end = time.monotonic() + 10
        while not condition():
            self.assertLess(time.monotonic(), end, self.calls()[-5:])
            time.sleep(0.01)

    def rounds(self, n):
        have = len(self.calls())
        self.wait(lambda: len(self.calls()) >= have + n)

    @sandboxed
    def test_it_works_only_while_the_collector_runs(self):
        watts = Path("/run/ltfa/cpu_package_watts")
        self.start()
        self.rounds(5)
        self.events.parent.mkdir(parents=True)
        self.events.write_text("populated 0\nfrozen 0\n")
        self.rounds(5)
        self.assertEqual(set(self.calls()), {"sleep 5"})
        self.assertEqual(os.listdir("/run/ltfa"), [])
        self.events.write_text("populated 1\nfrozen 0\n")
        self.wait(watts.exists)
        self.assertRegex(watts.read_text(), r"^\d+\.\d{3}\n$")
        self.assertEqual([c for c in self.calls() if c.startswith("modprobe")], ["modprobe -q nct6775"])
        shutil.rmtree(self.events.parent)                 # stopped
        self.wait(lambda: self.calls()[-1] == "sleep 5")
        watts.unlink()
        self.rounds(5)
        self.assertFalse(watts.exists())
        self.assertEqual(len([c for c in self.calls() if c.startswith("modprobe")]), 1)
        self.process.kill()
        self.assertEqual(self.process.stderr.read(), b"")

    def watts(self, *readings):
        """What is published after each reading: (seconds since the last one, sleep of the PC included; joules the counter has gone up)."""
        uptime, plan, results = self.dir / "uptime", Path("/run/plan"), Path("/run/results")
        now, energy, lines = 5000.0, 7_000_000, []
        for seconds, joules in readings:
            now, energy = now + seconds, energy + round(joules * 1e6)
            lines.append(f"{now:.2f} {energy}\n")
        plan.write_text("".join(lines[1:]))
        uptime.write_text(lines[0].split()[0] + " 1.00\n")
        (self.rapl / "energy_uj").write_text(lines[0].split()[1] + "\n")
        results.write_text("")
        self.mount("--bind", str(uptime), "/proc/uptime")
        # In the place of the 10 seconds: notes what there is, and goes on to the next reading. At the end it only waits.
        self.stand_in("/usr/bin/sleep", f"""cd /run/ltfa; [ ! -e /run/done ] || {{ read -rt 0.1 <> <(:); exit; }}
{{ cat cpu_package_watts 2>/dev/null || echo none; }} >>/run/results; rm -f cpu_package_watts
if read -r up uj </run/plan; then sed -i 1d /run/plan; echo "$up 1.00" >"{uptime}"; echo "$uj" >"{self.rapl}/energy_uj"; else : >/run/done; fi""")
        self.events.parent.mkdir(parents=True)
        self.events.write_text("populated 1\n")
        self.start()
        self.wait(Path("/run/done").exists)
        self.process.kill()
        self.assertEqual(self.process.stderr.read(), b"")
        return results.read_text().split()

    @sandboxed
    def test_cpu_power_is_the_energy_by_the_time_since_the_last_reading(self):
        self.assertEqual(self.watts((0, 0), (10, 1000), (10.01, 500.5), (10.5, 2100), (12, 600)), ["none", "100.000", "50.000", "200.000", "50.000"])

    @sandboxed
    def test_no_cpu_power_for_a_time_in_which_the_pc_slept(self):
        for_an_hour, for_10_seconds = (3612, 1010), (20.3, 1000)
        self.assertEqual(self.watts((0, 0), (10, 1000), for_an_hour, (10, 800), for_10_seconds, (10, 700), (10, 600)),
                         ["none", "100.000", "none", "80.000", "none", "70.000", "60.000"])

    @sandboxed
    def test_no_cpu_power_when_the_counter_began_again(self):
        self.assertEqual(self.watts((0, 0), (10, 1000), (10, -900), (10, 800), (8000, -850), (10, 700)),
                         ["none", "100.000", "none", "80.000", "none", "70.000"])


class Answers(unittest.TestCase):
    """What the person is told. No root, no services."""

    def run_as_root(self, code=0, stderr=b"", password=True):
        done = subprocess.CompletedProcess([], code, stderr=stderr)
        with mock.patch.object(rootpart, "_privileged", lambda: [rootpart.PKEXEC]), mock.patch.object(rootpart, "has_password", lambda: password), \
                mock.patch.object(rootpart.subprocess, "run", return_value=done) as run:
            try:
                rootpart.remove_root_part()
            except rootpart.RootPartError as e:
                return e, run
        return None, run

    def test_each_way_to_fail_has_its_reason(self):
        for code, reason in ((126, "cancelled"), (127, "refused"), (10, "changed"), (11, "newer"), (12, "busy"), (13, "changed"), (1, "failed"), (-15, "failed")):
            e, _ = self.run_as_root(code, b"detail\n")
            self.assertEqual(e.reason, reason)
            self.assertTrue(str(e))
        self.assertIn("detail", str(self.run_as_root(1, b"detail\n")[0]))

    def test_without_a_password_nobody_is_asked_for_one(self):
        e, run = self.run_as_root(password=False)
        self.assertEqual(e.reason, "no_password")
        self.assertIn("passwd", str(e))
        run.assert_not_called()

    def test_when_it_is_not_known_the_system_asks(self):
        e, run = self.run_as_root(password=None)
        self.assertIsNone(e)
        command = run.call_args.args[0]
        self.assertEqual(command, ["/usr/bin/pkexec", "/usr/bin/env", "-i", "PATH=/usr/bin:/usr/sbin", "LC_ALL=C", "/usr/bin/bash", "-pc", rootpart.REMOVE, "ltfa"])

    def test_a_broken_download_is_noticed_before_the_password_is_asked_for(self):
        with tempfile.TemporaryDirectory() as d, mock.patch.object(rootpart, "_as_root") as step:
            package = Path(d) / "p.tar.gz"
            package.write_bytes(b"half")
            for sha, reason in (("0" * 64, "changed"), ("", "changed"), ("x" * 64, "changed")):
                with self.assertRaises(rootpart.RootPartError) as e:
                    rootpart.install_root_part(package, sha)
                self.assertEqual(e.exception.reason, reason)
            with self.assertRaises(rootpart.RootPartError) as e:
                rootpart.install_root_part(package.with_name("none"), "0" * 64)
            self.assertEqual(e.exception.reason, "failed")
            step.assert_not_called()
            rootpart.install_root_part(package, hashlib.sha256(b"half").hexdigest().upper() + "\n")
            step.assert_called_once()

    @unittest.skipUnless(sys.platform == "linux", "needs Linux")
    def test_the_password_state(self):
        import pwd
        me = pwd.getpwuid(os.getuid()).pw_name
        for said, want in ((f"{me} P 2027-01-01 0 99999 7 -1", True), (f"{me} NP 2027-01-01 0 99999 7 -1", False), (f"{me} L 2027-01-01 0 99999 7 -1", False),
                           ("", None), ("passwd: You may not view", None), (f"{me} ? x", None)):
            with mock.patch.object(rootpart.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, stdout=said)):
                self.assertIs(rootpart.has_password(), want, said)
        with mock.patch.object(rootpart.subprocess, "run", side_effect=FileNotFoundError):
            self.assertIsNone(rootpart.has_password())

    def test_the_state_of_the_services(self):
        with mock.patch.object(rootpart.subprocess, "run", return_value=subprocess.CompletedProcess([], 3, stdout="active\nfailed\n")):
            self.assertEqual(rootpart.service_states(), {"ltfa-sensors": "active", "ltfa-frames": "failed"})


class TheRulesForMarks(unittest.TestCase):
    """root/hardware-marks.py has its own copy of them: root does not run what the user's programs can change."""

    def setUp(self):
        spec = importlib.util.spec_from_file_location("hardware_marks", MARKS)
        self.root = importlib.util.module_from_spec(spec)
        with mock.patch.object(sys, "dont_write_bytecode", True):
            spec.loader.exec_module(self.root)

    def test_every_case_of_the_contract(self):
        self.assertGreater(len(CASES), 40)
        for case in CASES:
            with self.subTest(case["name"]):
                ids = (case["systemUuid"] or "", *(part or "" for part in case["board"]))
                self.assertEqual(self.root.message(*ids), case["message"] or "")
                self.assertEqual(self.root.message(*ids), pcidentity.hardware_text(*ids))

    def test_it_answers_as_pcidentity_does_also_beyond_the_cases(self):
        systems = ["", "x", *{c["systemUuid"] or "" for c in CASES}, *pcidentity._PLACEHOLDERS, "aa" * 4 + "-aaaa-aaaa-aaaa-" + "aa" * 6, "\u0130" * 36,
                 "4C4C4544-0051-3610-8052-B4C04F4D3132\n", "4c4c4544005136108052b4c04f4d3132", "\v4c4c4544-0051-3610-8052-b4c04f4d3132"]
        serials = ["", *{c["board"][2] or "" for c in CASES}, "System Board Serial Number", "chassis serial number", "Not Set", "2345", "9012", "0123-4567",
                   "aaaa", "\u00df\u00e9ab1", "ab\u00a0c1", "OEM1", "a\x1cbcd", "\ufb01ab12", "N\u0131ne", "none\n", "\ufffd123"]
        boards = [("", ""), ("Stra\u00dfe \u00e9", " x1\v\f e\n"), ("\u0131\u017f", "\u2003a")]
        n = 0
        for system, serial, board in itertools.product(systems, serials, boards):
            n += 1
            self.assertEqual(self.root.message(system, *board, serial), pcidentity.hardware_text(system, *board, serial), ascii((system, board, serial)))
        self.assertGreater(n, 1000)

    def test_as_many_keys_as_are_sent(self):
        self.assertEqual(self.root.KEYS, rootpart.KEYS)


class Scripts(unittest.TestCase):
    def test_only_ltfas_own_folders_are_named(self):
        """The paths in the commands are those of paths.py, written out because root must not take them from anywhere."""
        for text in (rootpart.INSTALL, rootpart.REMOVE, (ROOT / "install").read_text("utf-8"), (ROOT / "update").read_text("utf-8")):
            for path in re.findall(r"/(?:opt|etc|run)/[\w./-]+", text):
                self.assertTrue(path.startswith(("/opt/ltfa", "/opt/.ltfa-new", "/run/ltfa", "/etc/systemd/system")), path)

    def test_files_have_unix_line_ends(self):
        for f in (*FILES, MARKS.name):
            self.assertNotIn(b"\r", (ROOT / f).read_bytes(), f)

    @unittest.skipUnless(shutil.which("shellcheck"), "needs shellcheck")
    def test_shellcheck(self):
        with tempfile.TemporaryDirectory() as d:
            for name, text in (("install", rootpart.INSTALL), ("remove", rootpart.REMOVE)):
                Path(d, name).write_text("#!/bin/bash\n" + text + "\n", encoding="utf-8")
            r = subprocess.run(["shellcheck", ROOT / "install", ROOT / "update", ROOT / "ltfa-sensors.sh", Path(d, "install"), Path(d, "remove")],
                               capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stdout)


if __name__ == "__main__":
    unittest.main()
