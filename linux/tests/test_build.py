"""Tests of tools/build_linux.py: what is in the package, that it is always the same, and that it starts from wherever it was extracted."""
import hashlib
import importlib.util
import json
import os
import re
import shlex
import shutil
import signal
import subprocess
import sys
import tarfile
import tempfile
import time
import unittest
from pathlib import Path

from ltfa import program, rootpart

REPO = Path(__file__).resolve().parents[2]
TOOL = REPO / "tools/build_linux.py"
POSIX = os.name == "posix"
NEEDS = TOOL.exists() and (REPO / ".git").exists() or bool(os.environ.get("CI"))        # in CI they fail instead of being skipped
if NEEDS:
    _spec = importlib.util.spec_from_file_location("build_linux", TOOL)
    build_linux = importlib.util.module_from_spec(_spec)
    _spec.loader.exec_module(build_linux)
GIT = ("git", "-c", "user.name=test", "-c", "user.email=test@example.invalid", "-c", "commit.gpgsign=false", "-c", "core.autocrlf=false",
       "-c", "core.safecrlf=false", "-c", "core.hooksPath=", "-c", "init.defaultBranch=main")


def git(repo: Path, *arguments: str) -> None:
    made = {"GIT_AUTHOR_DATE": "2027-01-01T12:00:00Z", "GIT_COMMITTER_DATE": "2027-01-01T12:00:00Z"}
    subprocess.run([*GIT, "-C", str(repo), *arguments], check=True, capture_output=True, env=os.environ | made)


@unittest.skipUnless(NEEDS, "needs the whole repository, with git")
class Case(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.dir = Path(temporary.name).resolve()

    def repository(self, name="repo", change=lambda data: data):
        """A new repository with the files this package is made of, and one commit."""
        repo = self.dir / name
        for path in [*build_linux._choose(REPO), "linux/PLAN.md", "linux/tests/test_build.py", "src/install.ps1"]:
            (repo / path).parent.mkdir(parents=True, exist_ok=True)
            (repo / path).write_bytes(change((REPO / path).read_bytes().replace(b"\r\n", b"\n")))
        git(self.dir, "init", "-q", str(repo))
        git(repo, "add", "-A")
        git(repo, "commit", "-q", "-m", "a commit")
        return repo

    def refused(self, repo, *words):
        with self.assertRaises(build_linux.BuildError) as caught:
            build_linux.build(self.dir / "out", repo)
        for word in words:
            self.assertIn(word, str(caught.exception))
        self.assertFalse((self.dir / "out").exists(), "something was written")

    def add(self, repo, path, text="x\n"):
        (repo / path).parent.mkdir(parents=True, exist_ok=True)
        (repo / path).write_bytes(text.encode() if isinstance(text, str) else text)
        git(repo, "add", "-A")


class Contents(Case):
    def setUp(self):
        super().setUp()
        self.package = build_linux.build(self.dir)
        with tarfile.open(self.package) as tar:
            self.members = tar.getmembers()
            self.files = {m.name: tar.extractfile(m).read() for m in self.members if m.isfile()}

    def test_what_setup_reads_is_there(self):
        top = {name.split("/")[0] for name in self.files}
        self.assertEqual(top, {*program.PARTS, *program.ALSO, "README.txt", "ltfa-setup", "LTFA Setup.desktop"})
        version = (REPO / "src/VERSION").read_text("utf-8").strip().encode() + b"\n"
        self.assertEqual((self.files["src/VERSION"], self.files["root/VERSION"]), (version, version))
        modules = {f"ltfa/{p.name}" for p in (REPO / "linux/ltfa").glob("*.py")}
        self.assertEqual({n for n in self.files if n.startswith("ltfa/")}, modules | {"ltfa/dashboards.ps1", "ltfa/sidemenu.js"})

    def test_what_roots_step_installs_is_there(self):
        named = set(re.findall(r'"\$from/([\w.-]+)"', self.files["root/install"].decode())) | {f"{s}.service" for s in rootpart.SERVICES}
        self.assertGreater(len(named), 4)
        self.assertLessEqual({f"root/{n}" for n in named}, self.files.keys())

    def test_nothing_else_is_there(self):
        for name in self.files:
            self.assertRegex(name, r"^((ltfa|root|src)/.+|[^/]+)$")
            self.assertNotRegex(name, r"(?i)test|fixture|\.(md|json)$(?<!NOTICES\.md)(?<!dependencies\.json)|\.(exe|dll|pyc|cs|star)$|/\.|^\.")
        scripts = {n.rpartition("/")[2] for n in self.files if re.fullmatch(r"src/scripts/[^/]+", n)}
        self.assertEqual(scripts, set(build_linux.GENERATOR))

    def test_the_readme_claims_no_test_that_was_not_made(self):
        """This package has not been tried on SteamOS yet."""
        text = self.files["README.txt"].decode()
        self.assertIn("Made for SteamOS with AMD graphics.", text)
        self.assertNotRegex(text, "(?i)tested")

    def test_modes_owners_and_times(self):
        for m in self.members:
            self.assertTrue(m.isfile() or m.isdir(), m.name)
            self.assertEqual(m.mode, 0o755 if m.isdir() or m.name in ("ltfa-setup", "LTFA Setup.desktop") else 0o644, m.name)
            self.assertEqual((m.uid, m.gid, m.uname, m.gname, m.mtime), (0, 0, "", "", build_linux.TIME), m.name)
        names = [m.name for m in self.members]
        self.assertEqual(len(names), len(set(names)))
        for name in names:      # a folder comes before what is in it, or its mode would be a guess
            if "/" in name:
                self.assertIn(name.rpartition("/")[0], names[:names.index(name)])

    def test_line_endings_are_those_of_linux(self):
        for name, data in self.files.items():
            self.assertNotIn(b"\r", data, name)

    def test_no_private_details(self):
        for name, data in self.files.items():
            text = data.decode("utf-8")
            for found in re.findall(r"(?<![\d.])(?:10|172\.(?:1[6-9]|2\d|3[01])|192\.168)(?:\.\d{1,3}){2,3}(?![\d.])", text):
                self.assertRegex(found, r"^192\.168\.1\.\d+$", name)        # made-up ones in the help of WTFA's scripts
            for found in re.findall(r"[\w.%+-]+@[\w-]+\.[A-Za-z]{2,}", text):
                self.assertRegex(found, r"@example\.(com|org|net)$|\.(service|socket|target)$", name)
            self.assertNotRegex(text, r"(?i)[a-z]:\\users\\(?!public|default|<|\$|%)\w|/home/(?!deck\b|user\b)[a-z]|BEGIN [A-Z ]*PRIVATE KEY", name)

    def test_the_root_step_takes_it(self):
        """What the fixed command of rootpart.py and root/update ask tar for."""
        if not shutil.which("tar") or not POSIX:
            self.skipTest("needs tar of Linux")
        listed = subprocess.run(["tar", "-tvzf", self.package, "root"], check=True, capture_output=True, text=True).stdout.splitlines()
        self.assertGreater(len(listed), 6)
        self.assertEqual([line for line in listed if line[0] not in "-d"], [])
        subprocess.run(["tar", "-xzf", self.package, "-C", self.dir, "--no-same-owner", "--no-same-permissions", "root"], check=True)
        self.assertEqual((self.dir / "root/VERSION").read_text().strip(), program.version())

    def test_checksum_as_sha256sum_writes_it(self):
        name = "wintelefluxana-linux-x64.tar.gz"
        self.assertEqual(self.package.name, name)
        digest = hashlib.sha256(self.package.read_bytes()).hexdigest()
        self.assertEqual((self.dir / f"{name}.sha256").read_bytes(), f"{digest}  {name}\n".encode())
        if shutil.which("sha256sum"):
            subprocess.run(["sha256sum", "--check", "--strict", f"{name}.sha256"], cwd=self.dir, check=True, capture_output=True)

    def test_sbom_and_notices_name_every_download(self):
        pins = json.loads((REPO / "linux/dependencies.json").read_text("utf-8"))["dependencies"]
        sbom = json.loads((self.dir / "wintelefluxana-linux-x64.sbom.cdx.json").read_text("utf-8"))
        self.assertEqual((sbom["bomFormat"], sbom["specVersion"]), ("CycloneDX", "1.5"))
        self.assertEqual(sbom["metadata"]["component"]["hashes"][0]["content"], hashlib.sha256(self.package.read_bytes()).hexdigest())
        got = {c["name"]: (c["version"], c["hashes"][0]["content"], c["licenses"][0]["expression"], c["scope"]) for c in sbom["components"]}
        self.assertEqual(got, {n: (p["version"], p["sha256"].lower(), p["license"], "required" if n in ("telegraf", "powershell") else "optional")
                               for n, p in pins.items()})
        notices = self.files["THIRD-PARTY-NOTICES.md"].decode()
        for name, pin in pins.items():
            self.assertIn(f"| {name} | {pin['version']} | {pin['license']} | {pin['homepage']} |", notices)


class Same(Case):
    def test_twice_and_from_a_checkout_with_windows_line_endings(self):
        linux, windows = self.repository("linux"), self.repository("windows", lambda data: data.replace(b"\n", b"\r\n"))
        self.assertIn(b"\r\n", (windows / "linux/root/install").read_bytes())
        for out, repo in (("one", linux), ("two", linux), ("three", windows)):
            build_linux.build(self.dir / out, repo)
        names = sorted(p.name for p in (self.dir / "one").iterdir())
        self.assertEqual(len(names), 3)
        for name in names:
            self.assertEqual((self.dir / "one" / name).read_bytes(), (self.dir / "two" / name).read_bytes(), name)
        for name in names[1:]:      # the SBOM names the commit, and these are two
            self.assertEqual((self.dir / "one" / name).read_bytes(), (self.dir / "three" / name).read_bytes(), name)

    def test_another_commit_with_the_same_files(self):
        repo = self.repository()
        build_linux.build(self.dir / "one", repo)
        git(repo, "commit", "-q", "--allow-empty", "-m", "another")
        build_linux.build(self.dir / "two", repo)
        self.assertEqual(*((self.dir / out / build_linux.PACKAGE).read_bytes() for out in ("one", "two")))
        self.assertNotEqual(*((self.dir / out / build_linux.SBOM).read_bytes() for out in ("one", "two")))

    def test_the_archive_does_not_depend_on_pythons_tarfile_or_zlib(self):
        files = {"a/b/c.txt": (b"text\n" * 30000, 0o644), "d e": (b"", 0o755), "full": (b"x" * 512, 0o644)}
        digest = hashlib.sha256(build_linux.gzip(build_linux.tar(files))).hexdigest()
        self.assertEqual(digest, "e96ca982645f2b40e0bab618d28620f123456942a5a66a6c6ff4e29ed32c3343")
        (self.dir / "x.tar.gz").write_bytes(build_linux.gzip(build_linux.tar(files)))
        with tarfile.open(self.dir / "x.tar.gz") as tar:
            self.assertEqual({m.name: (tar.extractfile(m).read(), m.mode) for m in tar.getmembers() if m.isfile()}, files)
            self.assertEqual([m.name for m in tar.getmembers() if m.isdir()], ["a", "a/b"])


class Refused(Case):
    def test_a_file_nobody_decided_about(self):
        for path in ("linux/notes.txt", "linux/ltfa/key.pem", "linux/ltfa/sub/module.py", "linux/root/extra.sh", "src/scripts/canvas/readme.txt"):
            with self.subTest(path):
                repo = self.repository(path.replace("/", "-"))
                self.add(repo, path)
                self.refused(repo, path)

    def test_a_missing_file(self):
        for path in ("linux/root/install", "src/scripts/CanvasKit.psm1"):
            with self.subTest(path):
                repo = self.repository(Path(path).name)
                (repo / path).unlink()
                self.refused(repo, path)                                # tracked, and not in the folder
                git(repo, "add", "-A")
                self.refused(repo, path.removeprefix("linux/"))         # not tracked any more

    def test_a_script_of_the_generator_that_is_not_in_the_list(self):
        repo = self.repository()
        kit = repo / "src/scripts/CanvasKit.psm1"
        kit.write_bytes(b"Import-Module (Join-Path $PSScriptRoot 'NewKit.psm1') -Force\n" + kit.read_bytes())
        self.refused(repo, "CanvasKit.psm1", "NewKit.psm1")

    def test_what_is_not_text(self):
        for name, data in (("zero", b"a\0b"), ("latin", b"\xe9\n"), ("old-mac", b"a\rb\n")):
            with self.subTest(name):
                repo = self.repository(name)
                (repo / "linux/ltfa/cli.py").write_bytes(data)
                self.refused(repo, "linux/ltfa/cli.py")

    def test_a_link(self):
        repo = self.repository()
        target = subprocess.run([*GIT, "-C", repo, "hash-object", "-w", "--stdin"], input=b"/etc/passwd", capture_output=True, check=True).stdout.decode().strip()
        git(repo, "update-index", "--cacheinfo", f"120000,{target},linux/ltfa/cli.py")
        self.refused(repo, "linux/ltfa/cli.py")

    def test_a_version_that_is_none(self):
        repo = self.repository()
        (repo / "src/VERSION").write_text("2.1\n")
        self.refused(repo, "src/VERSION")

    def test_windows_files_and_files_that_are_not_tracked_stay_out(self):
        repo = self.repository()
        self.add(repo, "src/scripts/Something.psm1")
        self.add(repo, "src/app/Program.cs")
        (repo / "linux/ltfa/draft.py").write_text("x = 1\n")
        files = build_linux.collect(repo)
        self.assertFalse([n for n in files if re.search(r"Something|Program|draft|install\.ps1", n)])


def exec_of(desktop: str, file: str) -> list[str]:
    """The command of a .desktop file by the Desktop Entry Specification: first the escapes of a value, then the quotes, then %k."""
    value = re.search(r"^Exec=(.*)$", desktop, re.M)[1]
    value = re.sub(r"\\(.)", lambda m: {"s": " ", "n": "\n", "t": "\t", "r": "\r", "\\": "\\"}[m[1]], value)
    words = re.findall(r'"((?:\\["`$\\]|[^"`$\\])*)"|([^\s"\'\\<>~|&;$*?#()`]+)', value)
    rebuilt = re.sub(r"\s+", " ", " ".join(f'"{quoted}"' if quoted else bare for quoted, bare in words))
    assert rebuilt == re.sub(r"\s+", " ", value), f"not quoted by the rules: {value}"
    return [file if bare == "%k" else bare or re.sub(r'\\(["`$\\])', r"\1", quoted) for quoted, bare in words]


STUB = """import os, signal, sys, time
def stop(number, frame): raise KeyboardInterrupt
signal.signal(signal.SIGINT, stop)
if sys.argv[1:] == ["settings"] and "NO_WINDOW" in os.environ: sys.exit(5)
print("setup got", sys.argv[1:], sys.flags.isolated, sys.dont_write_bytecode, flush=True)
if "--wait" in sys.argv:
    try: time.sleep(60)
    except KeyboardInterrupt: print("Cancelled.", flush=True); sys.exit(130)
sys.exit(3)
"""


@unittest.skipUnless(POSIX, "the package starts on Linux")
class Start(Case):
    """From a folder with a name nobody would test with."""
    NO_WINDOW = "No settings window can open here, as GTK 3 for Python is missing or the desktop does not answer: answer the questions below.\n"

    def setUp(self):
        super().setUp()
        self.folder = self.dir / "it's a \"new\" $(folder) of 100% ünïcode"
        self.folder.mkdir()
        subprocess.run(["tar", "-xzf", build_linux.build(self.dir / "out"), "-C", self.folder], check=True)
        self.main = self.folder / "ltfa/__main__.py"
        self.real = self.main.read_text()
        self.main.write_text(STUB)
        self.desktop = self.folder / "LTFA Setup.desktop"
        self.env = {k: v for k, v in os.environ.items() if k not in ("DISPLAY", "WAYLAND_DISPLAY")}
        self.tools = self.dir / "tools"                     # a terminal window: it shows its arguments, and runs what it got
        self.tools.mkdir()
        (self.tools / "konsole").write_text('#!/bin/sh\nprintf "konsole %s\\n" "$@"\nshift\nexec "$@"\n')
        (self.tools / "konsole").chmod(0o755)
        self.in_a_desktop = {"PATH": f"{self.tools}:{os.environ['PATH']}", "DISPLAY": ":0"}

    def start(self, command, text="\n", **more):
        return subprocess.run(command, input=text, capture_output=True, text=True, cwd="/", timeout=30, env=self.env | more)

    def test_the_program_from_a_terminal(self):
        done = self.start([self.folder / "ltfa-setup", "--local", "a b"])
        self.assertEqual((done.returncode, done.stdout, done.stderr), (3, "setup got ['setup', '--local', 'a b'] 1 True\n", ""))
        (self.dir / "link").symlink_to(self.folder / "ltfa-setup")
        self.assertEqual(self.start([self.dir / "link"]).stdout, "setup got ['setup'] 1 True\n")

    def test_the_real_program_answers_and_leaves_nothing(self):
        self.main.write_text(self.real)
        before = sorted(self.folder.rglob("*"))
        done = self.start([self.folder / "ltfa-setup", "--help"])
        self.assertEqual((done.returncode, done.stderr), (0, ""))
        self.assertIn("usage: ltfa setup", done.stdout)
        self.assertEqual(sorted(self.folder.rglob("*")), before)

    def test_a_double_click_on_the_desktop_file(self):
        command = exec_of(self.desktop.read_text(), str(self.desktop))
        self.assertEqual((command[:2], len(command)), (["/bin/sh", "-c"], 5))
        for right_to_run in (True, False):
            if not right_to_run:
                (self.folder / "ltfa-setup").chmod(0o644)
            done = self.start(command, **self.in_a_desktop)
            self.assertEqual((done.returncode, done.stderr), (3, ""))
            self.assertEqual(done.stdout, "setup got ['settings'] 1 True\n")
        # A desktop that gives the whole line to a shell, as KDE may, gets the same.
        line = re.sub(r"\\\\", r"\\", re.search(r"^Exec=(.*)$", self.desktop.read_text(), re.M)[1]).replace("%k", shlex.quote(str(self.desktop)))
        self.assertEqual(self.start(["/bin/sh", "-c", line], **self.in_a_desktop).stdout, done.stdout)

    def test_where_no_window_can_open_a_terminal_asks(self):
        script = self.folder / "ltfa-setup"
        done = self.start(exec_of(self.desktop.read_text(), str(self.desktop)), **self.in_a_desktop, NO_WINDOW="1")
        self.assertEqual(done.stdout, f"konsole -e\nkonsole /bin/sh\nkonsole {script}\nkonsole --window\n{self.NO_WINDOW}"
                                      "setup got ['setup'] 1 True\n\nPress Enter to close this window. ")
        self.assertEqual(done.returncode, 3)
        (self.tools / "konsole").unlink()
        done = self.start([script], DISPLAY=":0", PATH=f"{self.tools}:/usr/bin:/bin", NO_WINDOW="1")
        if not shutil.which("konsole"):
            self.assertEqual((done.returncode, done.stdout, done.stderr), (5, "", "Open a terminal in this folder and type: sh ltfa-setup\n"))

    def test_the_desktop_file_outside_its_folder(self):
        alone = self.dir / "LTFA Setup.desktop"
        shutil.copy(self.desktop, alone)
        for where in (str(alone), ""):
            done = self.start(exec_of(alone.read_text(), where), **self.in_a_desktop)
            self.assertIn("Extract the whole package first", done.stdout)
            self.assertNotIn("setup got", done.stdout)

    def test_the_desktop_file_by_its_rules(self):
        lines = self.desktop.read_text().splitlines()
        self.assertEqual(lines[0], "[Desktop Entry]")
        entry = dict(line.split("=", 1) for line in lines[1:])
        self.assertEqual((entry["Type"], entry["Terminal"], entry["Name"]), ("Application", "false", "LTFA Setup"))
        if shutil.which("desktop-file-validate"):
            subprocess.run(["desktop-file-validate", self.desktop], check=True)

    def test_a_double_click_on_the_program_opens_the_window(self):
        program_, path = self.folder / "ltfa-setup", self.in_a_desktop["PATH"]
        self.assertEqual(self.start([program_], **self.in_a_desktop).stdout, "setup got ['settings'] 1 True\n")
        for arguments, more in ((["--yes"], {"DISPLAY": ":0"}), ([], {})):          # a script, and no desktop
            self.assertIn("setup got ['setup'", self.start([program_, *arguments], PATH=path, **more).stdout)
        outer, terminal = os.openpty()
        self.addCleanup(os.close, outer)
        self.addCleanup(os.close, terminal)
        done = subprocess.run([program_], stdin=terminal, capture_output=True, text=True, env=self.env | {"PATH": path, "DISPLAY": ":0"}, timeout=30)
        self.assertIn("setup got ['setup']", done.stdout)   # there is a terminal already

    def test_ctrl_c_ends_setup_and_the_result_stays_readable(self):
        p = subprocess.Popen(["/bin/sh", self.folder / "ltfa-setup", "--window", "--wait"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True,
                             start_new_session=True, env=self.env)
        self.addCleanup(p.stdout.close)
        self.assertIn("setup got", p.stdout.readline())
        os.killpg(p.pid, signal.SIGINT)
        self.assertEqual(p.stdout.readline(), "Cancelled.\n")
        time.sleep(0.3)
        self.assertIsNone(p.poll(), "the window closed")
        p.stdin.write("\n")
        p.stdin.close()
        self.assertEqual(p.wait(10), 130)

    def test_what_is_wrong_is_said(self):
        shutil.rmtree(self.folder / "ltfa")
        done = self.start([self.folder / "ltfa-setup"])
        self.assertEqual(done.returncode, 1)
        self.assertIn("Extract the whole package", done.stderr)
        done = self.start([self.folder / "ltfa-setup"], **self.in_a_desktop)
        self.assertIn("Extract the whole package", done.stderr)         # in a terminal window, which waits
        self.assertTrue(done.stdout.endswith("konsole --window\n\nPress Enter to close this window. "), done.stdout)

    def test_the_package_installs_itself(self):
        """program.install() from the extracted folder, without the repository beside it."""
        self.main.write_text(self.real)
        home = self.dir / "home of a player"
        home.mkdir()
        code = ("import sys; sys.path.insert(0, sys.argv[1]); from pathlib import Path; from ltfa import program\n"
                "print(program.install()[1], program.version(), program.root_package(Path(sys.argv[2]))[1])")
        env = {"HOME": str(home), "PATH": "/usr/bin:/bin", "LC_ALL": "C.UTF-8"}
        got = subprocess.run([sys.executable, "-IBc", code, self.folder, self.dir], env=env, capture_output=True, text=True)
        self.assertEqual(got.stderr, "")
        self.assertEqual(got.stdout.split()[:2], ["True", program.version()])
        app = home / ".local/share/ltfa/app" / program.version()
        self.assertEqual({p.name for p in app.iterdir()}, {*program.PARTS, *program.ALSO})
        installed = subprocess.run([sys.executable, "-IBc", code, app, self.dir], env=env, capture_output=True, text=True).stdout.split()
        self.assertEqual(installed, ["False", *got.stdout.split()[1:]])
        with tarfile.open(self.dir / "root.tar.gz") as tar:
            self.assertEqual({m.name for m in tar.getmembers()}, {"root", *(f"root/{p.name}" for p in (self.folder / "root").iterdir())})

    @unittest.skipUnless(shutil.which("shellcheck"), "needs shellcheck")
    def test_shellcheck(self):
        inner = self.dir / "inner.sh"
        inner.write_text(f"#!/bin/sh\n{exec_of(self.desktop.read_text(), 'x')[2]}\n")
        scripts = [p for p in self.folder.rglob("*") if p.is_file() and re.match(rb"#!.*\b(ba)?sh\b", p.read_bytes())]
        self.assertLessEqual({"ltfa-setup", "install", "update", "ltfa-sensors.sh"}, {p.name for p in scripts})
        done = subprocess.run(["shellcheck", *scripts, inner], capture_output=True, text=True)
        self.assertEqual(done.stdout + done.stderr, "")


if __name__ == "__main__":
    unittest.main()
