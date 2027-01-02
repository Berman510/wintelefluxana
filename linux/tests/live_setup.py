#!/usr/bin/env python3
"""Live check of ltfa setup, status, rescan, pause, resume and uninstall, with the real servers, Telegraf, PowerShell and units.

    python3 linux/tests/live_setup.py --programs DIR PART...      (parts: drive, versions, local, existing, failures, cut; each can run beside the others)

Each made-up PC is a new folder in /tmp: home folder, settings, and a user service manager of its own, so nothing of the account
it runs under is touched. Everything is stopped and deleted at the end. Two things are stand-ins: the PC's sensors (a made-up
/sys, tests/fake_system.py) and the part that runs as root (the driver below keeps its version in a file, and this script
publishes its values while the collector runs). Downloads 630 MB when --programs does not have them, and 130 MB for versions. Needs what live_localstack.py needs.
"""
import argparse
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import traceback
from pathlib import Path

LINUX = Path(__file__).resolve().parent.parent
PASSWORD = "made up for a test"


# ---------------------------------------------------------------------- the driver: ltfa with a stand-in for the part that runs as root

def driver(tree: str, arguments: list[str]) -> int:
    """LTFA_LIVE: a folder with root.json (the stand-in's version), LTFA_FAIL: a step that fails after its work, LTFA_HANG: one that stays."""
    sys.path.insert(0, tree)
    from ltfa import cli, rootpart, setup
    kept = Path(os.environ["LTFA_LIVE"]) / "root.json"

    def version() -> str | None:
        return json.loads(kept.read_text()) if kept.exists() else None

    def install(package: Path, sha256: str) -> None:
        import hashlib
        if hashlib.sha256(package.read_bytes()).hexdigest() != sha256:
            raise rootpart.RootPartError("changed", "The package does not match its checksum.")
        with tarfile.open(package) as tar:
            assert all(m.name.split("/")[0] == "root" and (m.isfile() or m.isdir()) for m in tar.getmembers())
            kept.write_text(json.dumps(tar.extractfile("root/VERSION").read().decode().strip()))
        print("(stand-in: password asked)", flush=True)

    def update(number: str) -> None:
        kept.write_text(json.dumps(number))
        print("(stand-in: password asked)", flush=True)

    rootpart.installed_version, rootpart.install_root_part, rootpart.update_root_part = version, install, update
    rootpart.remove_root_part = lambda: kept.unlink(missing_ok=True)
    rootpart.has_password = lambda: not os.environ.get("LTFA_NO_PASSWORD")
    rootpart.service_states = lambda: {s: "active" for s in rootpart.SERVICES} if version() else {}
    for variable, then in (("LTFA_FAIL", lambda step: (_ for _ in ()).throw(setup.SetupError(f"made up: {step} failed."))),
                           ("LTFA_HANG", lambda step: (print(f"hanging in {step}", flush=True), time.sleep(300)))):
        if step := os.environ.get(variable):
            real = getattr(setup._Run, "_" + step)

            def worse(self, real=real, step=step, then=then):
                try:
                    real(self)
                finally:
                    then(step)
            setattr(setup._Run, "_" + step, worse)
    return cli.main(arguments)


if __name__ == "__main__" and sys.argv[1:2] == ["--driver"]:
    sys.dont_write_bytecode = True
    sys.exit(driver(sys.argv[2], sys.argv[3:]))

sys.path.insert(0, str(LINUX))
sys.dont_write_bytecode = True
from ltfa import downloads  # noqa: E402
from ltfa.grafana import Grafana  # noqa: E402
from ltfa.influx import Influx, InfluxError  # noqa: E402
from tests import fake_system  # noqa: E402
from tests import live_localstack as live  # noqa: E402
from tests.live_localstack import check, failed, part  # noqa: E402

PCS: list["MadeUpPc"] = []


PORT_TAKEN = re.compile("Another program (listens on|took) port")


class MadeUpPc(live.Manager):
    def __init__(self, work: Path, name: str, programs: Path):
        self.work = work / name
        self.work.mkdir()
        super().__init__(self.work)
        self.unit = f"ltfa-live-{os.getpid()}-{name}"
        self.system = self.work / "system"
        self.system.mkdir()
        fake_system.make(self.system, live=True)
        self.env |= {"LTFA_TEST_ROOT": str(self.system), "LTFA_LIVE": str(self.work), "PATH": "/usr/bin:/bin", "LANG": "C.UTF-8"}
        self.data, self.config = self.home / ".local/share/ltfa", self.home / ".config/ltfa"
        self.tools = self.data / "tools"
        self.tools.mkdir(parents=True)
        for folder in programs.glob("[a-z]*-[0-9]*"):
            subprocess.run(["cp", "-al", folder, self.tools / folder.name], check=True)
        PCS.append(self)

    def start(self) -> None:
        live.UNIT = self.unit
        super().start()
        threading.Thread(target=self.root_part, daemon=True).start()

    def stop(self) -> None:
        live.UNIT = self.unit
        super().stop()

    def root_part(self) -> None:
        """Idle until the collector runs, as the real one."""
        while True:
            time.sleep(1)
            if (self.work / "root.json").exists() and self.active("ltfa-telegraf.service"):
                try:
                    fake_system.services(self.system)
                except OSError:
                    return

    def systemctl(self, *arguments: str) -> str:
        return subprocess.run(["systemctl", "--user", *arguments], env=self.env, capture_output=True, text=True).stdout.strip()

    def active(self, unit: str) -> bool:
        return self.systemctl("is-active", unit) == "active"

    def pid(self, unit: str = "ltfa-telegraf.service") -> str:
        return self.systemctl("show", "--property=MainPID", "--value", unit)

    def begin(self, *arguments: object, tree: Path = LINUX, **env: str) -> subprocess.Popen:
        return subprocess.Popen([sys.executable, "-B", __file__, "--driver", str(tree), *map(str, arguments)], env=self.env | env, text=True,
                                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)

    def ltfa(self, *arguments: object, want: int | None = None, tree: Path = LINUX, **env: str) -> tuple[int, str]:
        began = time.time()
        p = self.begin(*arguments, tree=tree, **env)
        text = p.communicate(timeout=300)[0]
        if want == 0 and PORT_TAKEN.search(text):      # another part of this test, started at the same time
            print("  (the port was taken by another part: again)", flush=True)
            return self.ltfa(*arguments, want=want, tree=tree, **env)
        if want is not None:
            check(f"{self.work.name}: ltfa {' '.join(map(str, arguments))[:70]} ends with {want}", p.returncode == want, f"{time.time() - began:.0f} s")
            if p.returncode != want:
                print(text, flush=True)
        return p.returncode, text

    def json(self, name: str) -> dict:
        path = {"settings": self.config / "settings.json", "secrets": self.config / "secrets.json", "pc": self.data / "pc.json"}[name]
        return json.loads(path.read_text())

    def files(self) -> dict[str, str]:
        """Every file but the unpacked programs, the recorded data and Python's, with its content."""
        found = {}
        for path in self.home.rglob("*"):
            name = str(path.relative_to(self.home))
            if path.is_symlink():
                found[name] = "-> " + os.readlink(path)
            elif path.is_file() and not any(p in name for p in ("/tools/", "ltfa/influxdb/", "ltfa/grafana/", ".lock")):
                found[name] = path.read_text(errors="replace")
        return found


def secret(pc: MadeUpPc, name: str, text: str) -> Path:
    path = pc.work / name
    path.write_text(text + "\n")
    path.chmod(0o600)
    return path


def refused(action) -> bool:
    try:
        action()
    except InfluxError:
        return True
    return False


def another_version(work: Path, number: str) -> Path:
    """The same program as another version, as a package has it."""
    tree = work / f"package-{number}"
    tree.mkdir()
    for name in ("ltfa", "root"):
        shutil.copytree(LINUX / name, tree / name, ignore=shutil.ignore_patterns("__pycache__"))
    shutil.copy(LINUX / "dependencies.json", tree)
    (tree / "src").mkdir()
    shutil.copytree(LINUX.parent / "src/scripts", tree / "src/scripts")
    (tree / "src/VERSION").write_text(number + "\n")
    return tree


def values(pc: MadeUpPc, host: str, seconds: int = 60) -> list[dict]:
    s = pc.json("settings")
    login = pc.json("secrets")["influx_read"]
    return Influx(s["influx_url"], login["user"], login["password"]).query(
        s["database"], f"SELECT last(value) FROM wtf_sensor WHERE host = '{host}' AND time > now() - {seconds}s GROUP BY reading")


# ---------------------------------------------------------------------- the parts

def local(work: Path, programs: Path) -> None:
    pc = MadeUpPc(work, "pc", programs)
    pc.start()
    host = os.uname().nodename
    part("A first install with everything on this PC")
    _, text = pc.ltfa("setup", "--local", "--yes", want=0)
    print(text)
    s, secrets, me = pc.json("settings"), pc.json("secrets"), pc.json("pc")
    check("the PC has its system's name", me["name"] == host)
    check("its key for hardware marks is in the database", bool(me["key"]))
    got = values(pc, host)
    check("sensors arrive, also those of the system services", {"cpu_package_power", "board_fan_speed", "gpu_power"} <= {r["reading"] for r in got}, len(got))
    write, read = (Influx(s["influx_url"], secrets[k]["user"], secrets[k]["password"]) for k in ("influx_write", "influx_read"))
    check("the collector's login cannot read", refused(lambda: write.query(s["database"], "SELECT * FROM wtf_sensor LIMIT 1")))
    check("Grafana's login cannot write", refused(lambda: read.write(s["database"], "x y=1")))
    words = [x[k] for x in secrets.values() if isinstance(x, dict) for k in ("password", "token") if x[k]]
    check("no secret was printed", not any(w in text for w in words))
    open_ = [n for n, t in pc.files().items() if any(w in t for w in words) and (pc.home / n).stat().st_mode & 0o077]
    check("files with secrets are private", not open_, open_ or "")
    processes = ""
    for p in (p for n in ("cmdline", "environ") for p in Path("/proc").glob(f"[0-9]*/{n}")):
        try:
            processes += p.read_bytes().decode(errors="replace")
        except OSError:             # another user's, or it has ended
            pass
    check("(the collector's process was looked at)", "ltfa/collect.py" in processes)
    check("no secret is in an argument or the environment of a process", not any(w in processes for w in words))
    board = Grafana(s["grafana_url"], secrets["grafana"]["token"])
    found = {d["uid"] for d in board._api("GET", "api/search?type=dash-db").json()}
    check("Canvas and the full dashboard are in Grafana", len(found) == 2 and s["link"].rpartition("/")[2] in found, found)

    part("The same again")
    before, pids = pc.files(), [pc.pid(u) for u in ("ltfa-telegraf.service", "ltfa-influxdb.service", "ltfa-grafana.service")]
    _, text = pc.ltfa("setup", "--yes", want=0)
    check("nothing was restarted", pids == [pc.pid(u) for u in ("ltfa-telegraf.service", "ltfa-influxdb.service", "ltfa-grafana.service")])
    check("no password was asked for", "password asked" not in text)
    after = pc.files()
    changed = [n for n in before.keys() | after.keys() if before.get(n) != after.get(n)]
    check("the same files, but for this scan's values", not [n for n in changed if "/dashboards/" not in n], changed)

    part("The command that was installed")
    got = subprocess.run([pc.home / ".local/bin/ltfa", "status", "--json"], env=pc.env, cwd=pc.home, capture_output=True, text=True)
    state = json.loads(got.stdout)
    check("status works and is JSON", got.returncode == 0 and state["state"] == "working", state)
    print(subprocess.run([pc.home / ".local/bin/ltfa", "status"], env=pc.env, capture_output=True, text=True).stdout)

    part("Pause and resume")
    pc.ltfa("pause", want=0)
    check("nothing of ours runs", not any(pc.active(u) for u in ("ltfa-telegraf.service", "ltfa-influxdb.service", "ltfa-grafana.service")))
    check("nor starts at the next sign-in", "enabled" not in pc.systemctl("is-enabled", "ltfa-telegraf.service", "ltfa-influxdb.service", "ltfa-grafana.service").split())
    pc.ltfa("status", want=3)
    pc.ltfa("rescan", want=1)
    pc.ltfa("resume", want=0)
    time.sleep(25)
    pc.ltfa("status", want=0)
    pc.ltfa("rescan", want=0)

    part("An upgrade that fails, and one that works")
    was = {n: t for n, t in pc.files().items()}
    newer = another_version(pc.work, "9.9.9")
    _, text = pc.ltfa("setup", "--yes", tree=newer, want=1, LTFA_FAIL="verify")
    now = pc.files()
    check("everything is as it was", now == was, [n for n in was.keys() | now.keys() if was.get(n) != now.get(n)][:9] or "")
    check("and runs", all(pc.active(u) for u in ("ltfa-telegraf.service", "ltfa-influxdb.service", "ltfa-grafana.service")))
    pc.ltfa("setup", "--yes", tree=newer, want=0)
    check("the new version is the only one", [p.name for p in (pc.data / "app").iterdir() if not p.is_symlink()] == ["9.9.9"])
    check("Telegraf runs the new program", "9.9.9" in (pc.config / "telegraf.conf").read_text())
    _, text = pc.ltfa("setup", "--yes", want=1)
    check("the older version does not replace it", "newer" in text, text.strip().splitlines()[-1])
    installed = pc.data / "app/9.9.9"

    part("Uninstall, install again, and uninstall with the data")
    _, text = pc.ltfa("uninstall", tree=installed, want=0)
    left = sorted(pc.files())
    check("only the PC's ID is left beside the data", left == [".local/share/ltfa/pc.json"], left)
    check("no units", not list((pc.home / ".config/systemd/user").rglob("ltfa-*")))
    pc.ltfa("uninstall", want=0)
    time.sleep(3)
    _, text = pc.ltfa("setup", "--local", "--yes", want=0)
    check("the same PC with the same data", pc.json("pc")["id"] == me["id"] and pc.json("pc")["name"] == host and len(values(pc, host, 3600)) > 20)
    (pc.home / ".config/systemd/user/ltfa-telegraf.service").unlink()
    (pc.config / "settings.json").write_text("{")
    shutil.rmtree(pc.tools / "telegraf-1.40.4")
    pc.ltfa("uninstall", "--remove-data", "--yes", want=0)
    usual = {".local", ".local/share", ".local/bin", ".local/state", ".config", ".config/systemd", ".config/systemd/user"}
    left = sorted({str(p.relative_to(pc.home)) for p in pc.home.rglob("*")} - usual)
    check("nothing is left, though parts were gone before", not left, left)


def existing(work: Path, programs: Path) -> None:
    server, one, two = (MadeUpPc(work, n, programs) for n in ("server", "one", "two"))
    for pc in (server, one, two):
        pc.start()
    host = os.uname().nodename
    part("Servers that are there already (another made-up PC's)")
    server.ltfa("setup", "--local", "--yes", "--pc-name", "server", want=0)
    s = server.json("settings")
    admin = secret(server, "admin", (server.data / "influxdb/secrets/ltfa_admin").read_text().strip())
    token = secret(server, "token", server.json("secrets")["grafana"]["token"])
    root = Influx(s["influx_url"], "ltfa_admin", admin.read_text().strip())
    there = ("--influx-url", s["influx_url"], "--grafana-url", s["grafana_url"], "--grafana-token-file", token, "--yes")

    _, text = one.ltfa("setup", *there, "--database", "games", "--influx-admin-user", "ltfa_admin", "--influx-admin-password-file", admin, want=0)
    print(text)
    check("no server runs here", not list((one.home / ".config/systemd/user").glob("ltfa-influxdb*")))
    check("values arrive", len(values(one, host)) > 20)
    users = {u["user"]: u["admin"] for u in root.query("", "SHOW USERS")}
    mine = [one.json("secrets")[k]["user"] for k in ("influx_write", "influx_read")]
    check("it has two logins of its own, no administrators", len(set(mine)) == 2 and not any(users[m] for m in mine), mine)
    check("the administrator is not stored", not any(admin.read_text().strip() in t for t in one.files().values()))
    board = Grafana(s["grafana_url"], token.read_text().strip())
    names = {d["name"]: d["database"] or d["jsonData"].get("dbName") for d in board._api("GET", "api/datasources").json()}
    check("the other datasource was left alone", names.get("PC Metrics") == "pcmetrics" and names.get("PC Metrics 2") == "games", names)

    part("A second PC of the same name")
    write, read = (secret(two, n, one.json("secrets")[n]["password"]) for n in ("influx_write", "influx_read"))
    logins = ("--influx-user", one.json("secrets")["influx_write"]["user"], "--influx-password-file", write,
              "--influx-read-user", one.json("secrets")["influx_read"]["user"], "--influx-read-password-file", read)
    before = two.files()
    _, text = two.ltfa("setup", *there, *logins, "--database", "games", want=1)
    check("setup stops and says what to do", "--pc-name" in text, " ".join(text.split())[-300:])
    check("and changed nothing", two.files() == before, sorted(two.files()))
    two.ltfa("setup", *there, *logins, "--database", "games", "--pc-name", "deck-two", want=0)
    check("its data has its own name", len(values(two, two.json("pc")["name"])) > 20)
    two.ltfa("setup", "--yes", "--pc-name", host, want=1)
    check("nor can it take the first one's name later", two.json("pc")["name"] != host and two.active("ltfa-telegraf.service"))
    two.ltfa("uninstall", want=0)
    _, text = two.ltfa("setup", *there, *logins, "--database", "games", want=0)
    check("after an uninstall it is known by its ID", two.json("pc")["name"].startswith("deck"), two.json("pc")["name"])

    part("A login that can only write, and Grafana")
    three = MadeUpPc(work, "three", programs)
    three.start()
    only = ("--influx-user", one.json("secrets")["influx_write"]["user"], "--influx-password-file", write, "--database", "games")
    _, text = three.ltfa("setup", *there, *only, want=1)
    check("the other PC's name is found through Grafana", "--pc-name" in text, " ".join(text.split())[-200:])
    _, text = three.ltfa("setup", *there, *only, "--pc-name", "three", want=0)
    check("and the values too", "values of three are in the database" in text and "could not be checked" not in text)
    three.ltfa("status", want=0)
    three.stop()

    part("In place of the prototype")
    two.ltfa("uninstall", "--remove-data", "--yes", want=0)
    root.query("", "CREATE DATABASE ltfa_dev")
    root.create_user("old", PASSWORD, "ltfa_dev", "all")
    (two.config).mkdir(parents=True)
    env = two.config / "telegraf.env"
    env.write_text(f"LTFA_INFLUX_URL={s['influx_url']}\nLTFA_INFLUX_DB=ltfa_dev\nLTFA_INFLUX_USER=old\nLTFA_INFLUX_PASSWORD={PASSWORD}\n")
    (two.config / "telegraf.conf").write_text("# old\n")
    old = [two.data / "ltfa-collect.py", two.data / "telegraf"]
    two.data.mkdir(parents=True, exist_ok=True)
    for path in old:
        path.write_text("old")
    unit = two.home / ".config/systemd/user/ltfa-telegraf.service"
    unit.parent.mkdir(parents=True, exist_ok=True)
    unit.write_text("[Service]\nExecStart=/usr/bin/sleep 9999\n[Install]\nWantedBy=default.target\n")
    two.systemctl("daemon-reload")
    two.systemctl("enable", "--now", "ltfa-telegraf.service")
    root.write("ltfa_dev", f"wtf_sensor,host={host},component=cpu,sensor=s,reading=r,unit=percent,source=kernel value=1 {time.time_ns() - 600 * 10**9}")
    for folder in programs.glob("[a-z]*-[0-9]*"):
        if not (two.tools / folder.name).exists():
            two.tools.mkdir(exist_ok=True)
            subprocess.run(["cp", "-al", folder, two.tools / folder.name], check=True)
    was = two.files()
    two.ltfa("setup", "--yes", want=1, LTFA_FAIL="publish")
    now = two.files()
    now.pop(".local/share/ltfa/pc.json", None)
    check("a failure leaves the prototype running", now == was and two.active("ltfa-telegraf.service"), [n for n in was.keys() | now.keys() if was.get(n) != now.get(n)] or "")
    _, text = two.ltfa("setup", "--yes", want=0)
    check("its settings were taken over", two.json("settings")["database"] == "ltfa_dev" and two.json("secrets")["influx_write"]["user"] == "old")
    check("its history goes on under the same name", two.json("pc")["name"] == host, two.json("pc")["name"])
    check("its files are gone", not any(p.exists() for p in (*old, env)))
    check("the dashboards are files to import", (two.data / "dashboards/dashboard.json").exists() and "Import" in text)

    part("A server that goes away")
    server.ltfa("pause", want=0)
    _, text = one.ltfa("status", want=1)
    print(text)
    _, text = one.ltfa("setup", "--yes", want=1)
    check("setup changes nothing and the collector goes on", one.active("ltfa-telegraf.service"), text.strip().splitlines()[-1])
    _, text = one.ltfa("uninstall", want=0)
    check("uninstall works without it", not list(one.home.rglob("ltfa-*.service")), text.strip().splitlines()[-2:])


STEPS = ("check", "download", "program", "servers", "services", "pc", "collector", "scan", "dashboards", "publish", "verify")


def failures(work: Path, programs: Path) -> None:
    server, pc, alone = (MadeUpPc(work, n, programs) for n in ("server", "pc", "alone"))
    for one in (server, pc, alone):
        one.start()
    server.ltfa("setup", "--local", "--yes", "--pc-name", "server", want=0)
    s = server.json("settings")
    admin = secret(server, "admin", (server.data / "influxdb/secrets/ltfa_admin").read_text().strip())
    token = secret(server, "token", server.json("secrets")["grafana"]["token"])
    there = ("--influx-url", s["influx_url"], "--grafana-url", s["grafana_url"], "--grafana-token-file", token, "--yes",
             "--influx-admin-user", "ltfa_admin", "--influx-admin-password-file", admin)
    root = Influx(s["influx_url"], "ltfa_admin", admin.read_text().strip())
    users = len(root.query("", "SHOW USERS"))
    part("Each step failing, in a first install with existing servers")
    for step in STEPS:
        code, text = pc.ltfa("setup", *there, LTFA_FAIL=step)
        left = {n for n in pc.files() if not n.endswith("pc.json")}
        check(f"{step}: undone", code == 1 and not left and not pc.active("ltfa-telegraf.service") and f"made up: {step} failed." in text
              and len(root.query("", "SHOW USERS")) == users, left or text.strip().splitlines()[-1][:110])
    part("A wrong password, no root part, and a wrong checksum")
    wrong = secret(pc, "wrong", "not this one")
    _, text = pc.ltfa("setup", *there[:-1], wrong, want=1)
    check("a wrong password is found before anything is changed", "undone" not in text and not (set(pc.files()) - {".local/share/ltfa/pc.json"}), text.strip().splitlines()[-1][:160])
    (pc.work / "root.json").unlink(missing_ok=True)
    shutil.rmtree(pc.system / "run", ignore_errors=True)        # as the real removal does
    package = pc.work / "package.tar.gz"
    package.write_bytes(b"something else")
    Path(f"{package}.sha256").write_text("0" * 64 + "  package.tar.gz\n")
    _, text = pc.ltfa("setup", *there, "--package", package, want=1)
    check("a package that was changed stops it", "checksum" in text)
    _, text = pc.ltfa("setup", *there, want=3, LTFA_NO_PASSWORD="1")
    check("without a password the rest works", "passwd" in text and "frame rates of games" in text)
    print(text)
    _, text = pc.ltfa("setup", "--yes", want=0)
    check("and the system services can be added later", (pc.work / "root.json").exists())
    part("The local servers taken back")
    for step in ("servers", "verify"):
        code, text = alone.ltfa("setup", "--local", "--yes", LTFA_FAIL=step)
        left = {n for n in alone.files() if not n.endswith("pc.json")}
        check(f"{step}: undone", code == 1 and not left and not any(alone.active(u) for u in ("ltfa-telegraf.service", "ltfa-influxdb.service", "ltfa-grafana.service")), left or "")
    alone.ltfa("setup", "--local", "--yes", want=0)


def cut(work: Path, programs: Path) -> None:
    pc, other = MadeUpPc(work, "pc", programs), MadeUpPc(work, "other", programs)
    pc.start(), other.start()

    def hanging(pc: MadeUpPc, step: str) -> subprocess.Popen:
        """A setup that got as far as the end of this step, and stays there."""
        while True:
            p, text = pc.begin("setup", "--local", "--yes", LTFA_HANG=step), ""
            for line in p.stdout:
                text += line
                if f"hanging in {step}" in line:
                    return p
            p.wait()
            if not PORT_TAKEN.search(text):
                raise RuntimeError(f"Setup ended before it was at {step}: {text}")
            print("  (the port was taken by another part: again)", flush=True)

    part("Killed in the middle, and run again")
    for step in ("program", "servers", "collector"):
        p = hanging(pc, step)
        p.kill()
        p.wait()
        code, text = pc.ltfa("status")
        check(f"{step}: status says so", code == 1 and "cut off" in text, text.strip().splitlines()[0])
    code, text = pc.ltfa("setup", "--local", "--yes", LTFA_FAIL="pc")
    left = {n for n in pc.files() if not n.endswith("pc.json")}
    check("a failure after that still goes back to before the first", code == 1 and not left, left or "")
    p = hanging(pc, "scan")
    p.kill()
    p.wait()
    pc.ltfa("setup", "--yes", want=0)
    check("and the next run finishes", not (pc.data / "setup-undo.json").exists() and not list(pc.data.glob(".setup-*")))
    pc.ltfa("status", want=0)

    part("Ctrl+C, and a closed terminal")
    for number in (signal.SIGINT, signal.SIGHUP):
        p = hanging(other, "collector")
        busy = other.ltfa("setup", "--local", "--yes")
        check("a second setup at the same time is refused", busy[0] == 1 and "Another setup" in busy[1])
        p.send_signal(number)
        text = p.communicate(timeout=60)[0]
        left = {n for n in other.files() if not n.endswith("pc.json")}
        check(f"{number.name}: undone", p.returncode == 130 and not left and not other.active("ltfa-grafana.service"), left or text.strip().splitlines()[-1])


# Other InfluxDB versions, with their published SHA-256: in the notes of the GitHub release, and the .sha256 file beside the download.
OTHERS = {"influxdb2": ("2.8.0", "https://dl.influxdata.com/influxdb/releases/v2.8.0/influxdb2-2.8.0_linux_amd64.tar.gz",
                        "df28cb9d3cb47732908604d963b20271a3fb0e83f418976cc482f991e328957d"),
          "influxdb3": ("3.8.0", "https://dl.influxdata.com/influxdb/releases/influxdb3-core-3.8.0_linux_amd64.tar.gz",
                        "f8a5100196392be9269178414429c512ff737a7c0b5b762ccbf5ee318650c1a5")}


def unpacked(name: str, programs: Path) -> Path:
    import hashlib
    version, url, sha256 = OTHERS[name]
    folder = programs.parent / f"others/{name}-{version}"
    if not folder.exists():
        package = programs.parent / f"{name}.tar.gz"
        with downloads._open(url) as answer, open(package, "wb") as file:
            shutil.copyfileobj(answer, file)
        if hashlib.sha256(package.read_bytes()).hexdigest() != sha256:
            raise SystemExit(f"{name} does not match its checksum")
        with tarfile.open(package) as tar:
            tar.extractall(folder, filter="data")
        package.unlink()
    return next(p for p in folder.rglob({"influxdb2": "influxd", "influxdb3": "influxdb3"}[name]) if p.is_file())


def versions(work: Path, programs: Path) -> None:
    import urllib.request
    server = MadeUpPc(work, "server", programs)
    server.start()
    server.ltfa("setup", "--local", "--yes", "--pc-name", "server", want=0)
    grafana, token = server.json("settings")["grafana_url"], secret(server, "token", server.json("secrets")["grafana"]["token"])
    host = os.uname().nodename

    def post(url: str, body: dict | None = None) -> dict:
        with urllib.request.urlopen(urllib.request.Request(url, json.dumps(body or {}).encode(), {"Content-Type": "application/json"}), timeout=10) as answer:
            return json.load(answer)

    for major, name in ((2, "influxdb2"), (3, "influxdb3")):
        part(f"InfluxDB {OTHERS[name][0]}")
        port, folder = 28086 + major, work / name
        folder.mkdir()
        url = f"http://127.0.0.1:{port}"
        command = [unpacked(name, programs), *(
            ("run", "--http-bind-address", f"127.0.0.1:{port}", "--bolt-path", folder / "bolt", "--engine-path", folder / "engine",
             "--sqlite-path", folder / "sqlite", "--reporting-disabled") if major == 2 else
            ("serve", "--node-id", "n", "--object-store", "file", "--data-dir", folder, "--http-bind", f"127.0.0.1:{port}", "--disable-telemetry-upload"))]
        process = subprocess.Popen(list(map(str, command)), stdout=open(work / f"{name}.log", "w"), stderr=subprocess.STDOUT, env={"HOME": str(folder), "PATH": "/usr/bin:/bin"})
        try:
            for _ in range(60):
                try:
                    made = post(f"{url}/api/v2/setup", {"username": "root", "password": PASSWORD, "org": "home", "bucket": "first"})["auth"]["token"] \
                        if major == 2 else post(f"{url}/api/v3/configure/token/admin")["token"]
                    break
                except OSError:
                    time.sleep(0.5)
            admin = secret(server, f"admin{major}", made)
            pc = MadeUpPc(work, f"pc{major}", programs)
            pc.start()
            there = ("--influx-url", url, "--influx-admin-token-file", admin, "--grafana-url", grafana, "--grafana-token-file", token,
                     "--database", f"games{major}", *(("--org", "home") if major == 2 else ()), "--yes")
            _, text = pc.ltfa("setup", *there, want=0)
            print(text)
            secrets, s = pc.json("secrets"), pc.json("settings")
            check("it is known as that version", s["influx_major"] == major)
            rows = Influx(url, token=secrets["influx_read"]["token"], org=s["org"], major=major).query(
                s["database"], f"SELECT last(readings) FROM wtf_collector_health WHERE host = '{host}' AND time > now() - 1h")
            check("values arrive", rows, rows)
            check("the PC is registered", pc.json("pc")["key"] != "")
            if major == 2:
                write = Influx(url, token=secrets["influx_write"]["token"], org="home", major=2)
                check("and setup does not say that it can", "can also read" not in text)
                blind = MadeUpPc(work, "blind", programs)
                blind.start()
                _, said = blind.ltfa("setup", "--influx-url", url, "--org", "home", "--database", s["database"], "--yes", "--influx-token-file",
                                     secret(blind, "write", secrets["influx_write"]["token"]), want=0)
                check("with a token that can only write, setup says that it could not look for PCs of this name", "could not be checked" in said, said[-400:])
                blind.stop()
                check("the collector's token cannot read", refused(lambda: write.query(s["database"], "SELECT * FROM wtf_sensor LIMIT 1")))
                check("Grafana's token cannot write", refused(lambda: Influx(url, token=secrets["influx_read"]["token"], org="home", major=2).write(s["database"], "x y=1")))
            check("the administrator's token is not stored", not any(made in t for t in pc.files().values()))
            kept = pc.json("secrets")
            pc.ltfa("setup", "--yes", want=0)
            check("a second run keeps the tokens", pc.json("secrets") == kept)
            pc.ltfa("status", want=0)
            pc.ltfa("uninstall", want=0)
            _, text = pc.ltfa("setup", *there, want=0)
            check("it finds itself again", pc.json("pc")["name"] == host)
        finally:
            process.terminate()
            process.wait(30)


def drive(work: Path, programs: Path) -> None:
    pc = MadeUpPc(work, "pc", programs)
    pc.start()
    part("The database on another drive")
    folder = pc.work / "a drive"
    folder.mkdir()
    pc.ltfa("setup", "--local", "--data-folder", folder, "--yes", want=0)
    check("it is there", (folder / "ltfa-influxdb/meta").is_dir() and (pc.data / "influxdb").is_symlink())
    pc.ltfa("setup", "--yes", want=0)
    pc.ltfa("uninstall", want=0)
    check("it stays at an uninstall", (folder / "ltfa-influxdb/meta").is_dir())
    pc.ltfa("setup", "--local", "--yes", want=0)
    check("and is used again", (pc.data / "influxdb").resolve() == folder / "ltfa-influxdb" and len(values(pc, os.uname().nodename, 3600)) > 20)
    pc.ltfa("uninstall", "--remove-data", "--yes", want=0)
    check("until the data goes too", not list(folder.iterdir()), [str(p.relative_to(folder)) for p in folder.rglob("*")][:20])


PARTS = {"drive": drive, "versions": versions, "local": local, "existing": existing, "failures": failures, "cut": cut}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--programs", type=Path, help="keep the unpacked downloads here (on the same disk as /tmp)")
    parser.add_argument("parts", nargs="+", choices=PARTS)
    options = parser.parse_args()
    began, work = time.time(), Path(tempfile.mkdtemp(prefix="ltfa-setup-"))
    programs = (options.programs or work / "programs").resolve()

    def interrupted(number: int, frame: object) -> None:
        raise KeyboardInterrupt
    for number in (signal.SIGTERM, signal.SIGHUP):          # everything is stopped then too
        signal.signal(number, interrupted)
    try:
        for name in downloads.pins():
            downloads.fetch(name, programs)
        for name in options.parts:
            (work / name).mkdir()
            PARTS[name](work / name, programs)
    except Exception:
        traceback.print_exc()
        failed.append("stopped by an error")
    finally:
        for pc in PCS:
            pc.stop()
        subprocess.run(["chmod", "-R", "u+rwx", str(work)], capture_output=True)
        shutil.rmtree(work, ignore_errors=True)
        if work.exists():
            failed.append(f"{work} is still there")
    print(f"\n{'FAILED: ' + '; '.join(failed) if failed else 'All checks passed'} ({time.time() - began:.0f} s)")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
