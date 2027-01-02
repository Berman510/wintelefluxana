#!/usr/bin/env python3
"""Live check of ltfa setup, status, rescan, pause, resume and uninstall, with the real servers, Telegraf, PowerShell and units.

    python3 linux/tests/live_setup.py --programs DIR PART...      (parts: drive, versions, local, existing, failures, back, moves, cut; each can run beside the others)

Each made-up PC is a new folder in /tmp: home folder, settings, and a user service manager of its own, so nothing of the account
it runs under is touched. Everything is stopped and deleted at the end. Two things are stand-ins: the PC's sensors (a made-up
/sys, tests/fake_system.py) and the part that runs as root (the driver below keeps its version in a file, and this script
publishes its values while the collector runs). Downloads 630 MB when --programs does not have them, and 130 MB for versions. Needs what live_localstack.py needs.
"""
import argparse
import contextlib
import json
import os
import pty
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
    """LTFA_LIVE: a folder with root.json (the stand-in's version), LTFA_FAIL: a step that fails after its work, LTFA_HANG: one that stays,
    LTFA_FULL: one after which the disk is full."""
    sys.path.insert(0, tree)
    import hashlib

    from ltfa import cli, paths, rootpart, setup
    kept = Path(os.environ["LTFA_LIVE"]) / "root.json"

    def version() -> str | None:
        return json.loads(kept.read_text()) if kept.exists() else None

    def marks(keys: list[str]) -> list[str]:
        return [hashlib.sha256(f"made up {key}".encode()).hexdigest() for key in keys]

    def install(package: Path, sha256: str, keys: list[str] = ()) -> list[str]:
        if hashlib.sha256(package.read_bytes()).hexdigest() != sha256:
            raise rootpart.RootPartError("changed", "The package does not match its checksum.")
        with tarfile.open(package) as tar:
            assert all(m.name.split("/")[0] == "root" and (m.isfile() or m.isdir()) for m in tar.getmembers())
            kept.write_text(json.dumps(tar.extractfile("root/VERSION").read().decode().strip()))
        print("(stand-in: password asked)", flush=True)
        return marks(keys)

    def update(number: str, keys: list[str] = ()) -> list[str]:
        kept.write_text(json.dumps(number))
        print("(stand-in: password asked)", flush=True)
        return marks(keys)

    def remove() -> None:
        kept.unlink(missing_ok=True)
        for name in ("ltfa", "ltfa-frames"):            # as the real one
            shutil.rmtree(Path(os.environ["LTFA_TEST_ROOT"]) / "run" / name, ignore_errors=True)

    def fill(step: str) -> None:
        with open(paths.home() / "a game", "wb", buffering=0) as file:
            for size in (1 << 20, 4096, 1):
                with contextlib.suppress(OSError):
                    while True:
                        file.write(bytes(size))

    rootpart.installed_version, rootpart.install_root_part, rootpart.update_root_part = version, install, update
    rootpart.remove_root_part = remove
    rootpart.has_password = lambda: not os.environ.get("LTFA_NO_PASSWORD")
    rootpart.service_states = lambda: {s: "active" for s in rootpart.SERVICES} if version() else {}
    for variable, then in (("LTFA_FAIL", lambda step: (_ for _ in ()).throw(setup.SetupError(f"made up: {step} failed."))),
                           ("LTFA_FULL", fill), ("LTFA_HANG", lambda step: (print(f"hanging in {step}", flush=True), time.sleep(300)))):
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
from ltfa import downloads, setup  # noqa: E402
from ltfa.grafana import Grafana  # noqa: E402
from ltfa.influx import Influx, InfluxError  # noqa: E402
from tests import fake_system  # noqa: E402
from tests import live_localstack as live  # noqa: E402
from tests.live_localstack import check, failed, part  # noqa: E402

PCS: list["MadeUpPc"] = []


CONTROL = "io.github.berman510.Ltfa1"
OURS = ("ltfa-telegraf.service", "ltfa-influxdb.service", "ltfa-grafana.service")
PORT_TAKEN = re.compile("Another program (listens on|took) port")


def small_disk(size: str, home: Path, tools: Path) -> list[str]:
    """A command that runs another with a disk of this size as its home folder, but for the unpacked programs. Namespaces, so no root: the
    first has the right to mount, and in the second the user is who they were, as setup refuses root."""
    return ["/usr/bin/unshare", "--user", "--map-root-user", "--mount", "/bin/bash", "-ec", 'mount -t tmpfs -o size=$1,mode=700 tmpfs "$2"; '
            'mkdir -p "$2/.local/share/ltfa/tools"; mount --bind "$3" "$2/.local/share/ltfa/tools"; user=$4 group=$5; shift 5; '
            'exec unshare --user --mount --map-user=$user --map-group=$group -- "$@"', "small", size, str(home), str(tools), str(os.getuid()), str(os.getgid())]


class MadeUpPc(live.Manager):
    def __init__(self, work: Path, name: str, programs: Path, disk: str = ""):
        self.work = work / name
        self.work.mkdir()
        super().__init__(self.work)
        self.unit = f"ltfa-live-{os.getpid()}-{name}"
        self.system = self.work / "system"
        self.system.mkdir()
        fake_system.make(self.system, live=True)
        self.env |= {"LTFA_TEST_ROOT": str(self.system), "LTFA_LIVE": str(self.work), "PATH": "/usr/bin:/bin", "LANG": "C.UTF-8"}
        self.data, self.config = self.home / ".local/share/ltfa", self.home / ".config/ltfa"
        self.tools = self.work / "tools" if disk else self.data / "tools"
        self.tools.mkdir(parents=True)
        self.inside: list[str] = []         # a command that runs another where the small disk is
        if disk:
            self.around = small_disk(disk, self.home, self.tools)
        for folder in programs.glob("[a-z]*-[0-9]*"):
            subprocess.run(["cp", "-al", folder, self.tools / folder.name], check=True)
        PCS.append(self)

    def start(self) -> None:
        live.UNIT = self.unit
        super().start()
        if self.around:
            pid = subprocess.run(["systemctl", "--user", "show", "--property=MainPID", "--value", self.unit], env=self.outer, check=True,
                                 capture_output=True, text=True).stdout.strip()
            self.inside = ["/usr/bin/nsenter", f"--target={pid}", "--user", "--mount", "--preserve-credentials"]
            self.home = Path(f"/proc/{pid}/root{self.home}")        # from outside
            self.data, self.config = self.home / ".local/share/ltfa", self.home / ".config/ltfa"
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
        return subprocess.Popen([*self.inside, sys.executable, "-B", __file__, "--driver", str(tree), *map(str, arguments)], env=self.env | env, text=True,
                                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)

    def ltfa(self, *arguments: object, want: int | None = None, tree: Path = LINUX, **env: str) -> tuple[int, str]:
        began = time.time()
        p = self.begin(*arguments, tree=tree, **env)
        text = p.communicate(timeout=300)[0]
        if want in (0, 3) and PORT_TAKEN.search(text):      # another part of this test, started at the same time
            print("  (the port was taken by another part: again)", flush=True)
            return self.ltfa(*arguments, want=want, tree=tree, **env)
        if want is not None:
            check(f"{self.work.name}: ltfa {' '.join(map(str, arguments))[:70]} ends with {want}", p.returncode == want, f"{time.time() - began:.0f} s")
            if p.returncode != want:
                print(text, flush=True)
        return p.returncode, text

    def command(self, *arguments: str) -> tuple[int, str]:
        """The command as it was installed."""
        done = subprocess.run([self.home / ".local/bin/ltfa", *arguments], env=self.env, cwd=self.home, capture_output=True, text=True, timeout=120)
        return done.returncode, done.stdout + done.stderr

    def control(self, method: str) -> dict | None:
        """Call the control service, as the tray icon does. The bus starts it."""
        done = subprocess.run(["busctl", "--user", "--json=short", "--timeout=60", "call", CONTROL, "/" + CONTROL.replace(".", "/"), CONTROL, method],
                              env=self.env, capture_output=True, text=True)
        if done.returncode:
            check(f"the control service answers {method}", False, done.stderr.strip())
            return None
        return json.loads(json.loads(done.stdout)["data"][0]) if done.stdout.strip() else None

    def controlled(self, action: str) -> bool:
        """An action of the control service, until it has ended."""
        self.control(action)
        for _ in range(120):
            time.sleep(1)
            state = self.control("Status") or {}
            if action.lower() not in state.get("actions", {"": ""}) and (state.get("result") or {}).get("action") == action.lower():
                check(f"{action} through the control service works", state["result"]["good"], state["result"]["text"])
                return state["result"]["good"]
        check(f"{action} through the control service ends", False)
        return False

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


def remains(pc: MadeUpPc) -> set[str]:
    """What a first install that failed left, without the PC's ID and the private file with what was chosen for it."""
    chosen = pc.data / "setup-chosen.json"
    private = not chosen.exists() or chosen.stat().st_mode & 0o777 == 0o600
    return {n for n in pc.files() if not n.endswith("pc.json") and not (private and n.endswith("ltfa/setup-chosen.json"))}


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
    pc.systemctl("start", "dbus.socket")            # a session bus of its own; the other parts have none
    host = os.uname().nodename
    part("A first install with everything on this PC")
    _, text = pc.ltfa("setup", "--local", "--yes", want=0)
    print(text)
    s, secrets, me = pc.json("settings"), pc.json("secrets"), pc.json("pc")
    check("the PC has its system's name", me["name"] == host)
    check("its key for hardware marks is in the database", bool(me["key"]))
    check("and its mark under that key, which root made, with the registration", len(me["mark"]) == 64 and [r["hardware"] for r in Influx(
        s["influx_url"], secrets["influx_read"]["user"], secrets["influx_read"]["password"]).query(s["database"], "SELECT last(hardware) AS hardware FROM wtf_pc")] == [me["mark"]])
    for _ in range(30):                             # setup waits for the first values, which can be from before the system services' first ones
        got = values(pc, host)
        if arrived := {"cpu_package_power", "board_fan_speed", "gpu_power"} <= {r["reading"] for r in got}:
            break
        time.sleep(1)
    check("sensors arrive, also those of the system services", arrived, len(got))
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

    part("The control service, which the bus starts when it is called")
    check("it did not run before", not pc.active("ltfa-control.service"))
    state = pc.control("Status") or {}
    check("it answers with the state", state.get("installed") is True and state.get("pc") == host and state.get("overall") == "healthy", state)
    check("and runs the installed program", "ltfa/app/current/ltfa/control.py" in pc.systemctl("show", "--property=ExecStart", "ltfa-control.service"))
    pc.controlled("Pause")
    check("nothing of ours records", not any(pc.active(u) for u in OURS))
    pc.controlled("Resume")
    check("all of it runs again", all(pc.active(u) for u in OURS))
    before = (pc.data / "dashboards").stat().st_ino
    pc.controlled("Rescan")
    check("the dashboards are new", (pc.data / "dashboards").stat().st_ino != before)

    part("An export, and a benchmark that a setup does not cut off")
    token = secret(pc, "token", "made up")
    code, text = pc.command("export", "--from", "20 minutes ago")
    made = [str(p) for p in (pc.data / "exports").glob("*.zip")]
    check("ltfa export saves a file and names it", code == 0 and len(made) == 1 and made[0] in text, text)
    runs = subprocess.Popen([pc.home / ".local/bin/ltfa", "benchmark", "start", "a run"], env=pc.env, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    time.sleep(6)
    _, text = pc.ltfa("setup", "--yes", want=1)
    check("setup says why and how to go on", "'a run' is running" in text and "benchmark stop. Nothing was changed." in text, text)
    code, text = pc.command("benchmark", "stop")
    check("the benchmark ends when it is told to", code == 0 and runs.wait(60) is not None, text)
    print(runs.stdout.read())
    check("it is in the list", "a run" in pc.command("benchmark", "list")[1])
    at_work, before = pc.begin("setup", "--yes", LTFA_HANG="scan"), pc.command("benchmark", "list")[1]
    for line in at_work.stdout:
        if "hanging in" in line:
            break
    code, text = pc.command("benchmark", "start", "too late", "--seconds", "5")
    check("none begins while setup is at work", code == 1 and "Setup of LTFA is running" in text and pc.command("benchmark", "list")[1] == before, text)
    at_work.send_signal(signal.SIGINT)
    at_work.communicate(timeout=120)
    code, text = pc.command("benchmark", "start", "in time", "--seconds", "5")
    check("and one does after it", code == 0, text)

    part("Its own servers, given as existing ones")
    before, ports = pc.files(), {k: s[k].rpartition(":")[2] for k in ("influx_url", "grafana_url")}
    for what, more in (("InfluxDB", ("--influx-url", f"http://localhost:{ports['influx_url']}", "--influx-user", "x", "--influx-password-file", token)),
                       ("Grafana", ("--influx-url", "http://192.0.2.1:8086", "--grafana-url", f"http://{host}:{ports['grafana_url']}", "--grafana-token-file", token))):
        _, text = pc.ltfa("setup", "--yes", *more, want=1)
        check(f"{what} is known as LTFA's own", f"{what} at " in text and "LTFA's own on this PC" in text, text.strip().splitlines()[-1])
    check("nothing was changed", pc.files() == before and all(pc.active(u) for u in OURS))

    part("The side menu, with a made-up folder of Steam")
    switch, menu, warning = pc.home / ".steam/steam/.cef-enable-remote-debugging", "ltfa-sidemenu.service", "any program on this PC can control Steam's interface"

    def side_menu() -> tuple[bool, bool, bool]:
        return pc.active(menu), "enabled" in pc.systemctl("is-enabled", menu).split(), switch.exists()
    before = pc.files()
    check("it is off to begin with, and setup did not speak of it", side_menu() == (False,) * 3 and warning not in text)
    _, text = pc.ltfa("setup", "--yes", "--side-menu", want=0)
    check("without Steam setup says why it is missing, and changes nothing", "could not be set up, and everything else works" in text
          and "Steam's folder was not found" in text and side_menu() == (False,) * 3 and pc.files().keys() == before.keys(), text.strip().splitlines()[-4:])
    switch.parent.mkdir(parents=True)
    _, text = pc.ltfa("setup", "--yes", "--side-menu", want=0)
    check("its warning is the first that is said", 0 <= text.find(warning) < text.find("(beta)"), text[:200])
    check("it is on, now and at every sign-in, and Steam's switch is there", side_menu() == (True,) * 3 and "Restart Steam once" in text, side_menu())
    _, text = pc.ltfa("setup", "--yes", "--no-side-menu", want=0)
    check("off: as before, and setup says what becomes of the port", side_menu() == (False,) * 3 and pc.files().keys() == before.keys()
          and "debugging port closes at Steam's next start" in text, sorted(pc.files().keys() ^ before.keys()) or text.strip().splitlines()[-4:])
    pc.ltfa("setup", "--yes", "--side-menu", want=0)
    _, text = pc.ltfa("setup", "--yes", "--no-side-menu", want=1, LTFA_FAIL="verify")
    check("a setup that fails does not turn it off", side_menu() == (True,) * 3, side_menu())
    _, text = pc.ltfa("setup", "--yes", want=0)
    check("and later ones keep it", side_menu() == (True,) * 3 and warning not in text, side_menu())
    time.sleep(3)
    check("it waits for Steam without an error", pc.systemctl("show", "--property=NRestarts", "--value", menu) == "0" and pc.active(menu))

    part("An upgrade that fails, and one that works")
    pc.systemctl("start", "ltfa-tray.service")
    time.sleep(2)
    check("(the tray icon's program runs)", pc.active("ltfa-tray.service"))
    both = [pc.pid("ltfa-control.service"), pc.pid("ltfa-tray.service"), pc.pid(menu)]
    was = {n: t for n, t in pc.files().items()}
    newer = another_version(pc.work, "9.9.9")
    _, text = pc.ltfa("setup", "--yes", tree=newer, want=1, LTFA_FAIL="verify")
    now = pc.files()
    check("everything is as it was", now == was, [n for n in was.keys() | now.keys() if was.get(n) != now.get(n)][:9] or "")
    check("and runs", all(pc.active(u) for u in ("ltfa-telegraf.service", "ltfa-influxdb.service", "ltfa-grafana.service")))
    again = [pc.pid("ltfa-control.service"), pc.pid("ltfa-tray.service"), pc.pid(menu)]
    check("the control service, the tray icon and the side menu run again, with the old program", "0" not in again and not {*both} & {*again}
          and (pc.control("Status") or {}).get("version") == state["version"], [both, again])
    pc.ltfa("setup", "--yes", tree=newer, want=0)
    check("they have the new program", (pc.control("Status") or {}).get("version") == "9.9.9" and pc.pid("ltfa-tray.service") not in ("0", again[1])
          and pc.pid(menu) not in ("0", again[2]) and side_menu() == (True,) * 3)
    check("with a mark again after an update of the root part", len(pc.json("pc")["mark"]) == 64)
    check("the new version is the only one", [p.name for p in (pc.data / "app").iterdir() if not p.is_symlink()] == ["9.9.9"])
    check("Telegraf runs the new program", "9.9.9" in (pc.config / "telegraf.conf").read_text())
    _, text = pc.ltfa("setup", "--yes", want=1)
    check("the older version does not replace it", "newer" in text, text.strip().splitlines()[-1])
    installed = pc.data / "app/9.9.9"

    part("Uninstall, install again, and uninstall with the data")
    _, text = pc.ltfa("uninstall", tree=installed, want=0)
    left = sorted(pc.files())
    kept = [n for n in left if re.search(r"ltfa/(exports/[^/]+\.zip|benchmarks/.+)$", n)]
    check("only the PC's ID, the export and the benchmark are left beside the data", len(kept) > 1 and [n for n in left if n not in kept] == [
        ".local/share/ltfa/pc.json"], left)
    check("no units", not list((pc.home / ".config/systemd/user").rglob("ltfa-*")))
    check("nothing of it runs", not any(pc.active(u) for u in (*OURS, "ltfa-control.service", "ltfa-tray.service", menu)))
    check("Steam's switch is gone too, and uninstall says what becomes of the port", not switch.exists() and "debugging port closes at Steam's next start" in text, text)
    check("and the bus starts nothing any more", subprocess.run(["busctl", "--user", "status", CONTROL], env=pc.env, capture_output=True).returncode != 0
          and CONTROL not in subprocess.run(["busctl", "--user", "list", "--activatable"], env=pc.env, capture_output=True, text=True).stdout)
    pc.ltfa("uninstall", want=0)
    time.sleep(3)
    _, text = pc.ltfa("setup", "--local", "--yes", want=0)
    check("the same PC with the same data", pc.json("pc")["id"] == me["id"] and pc.json("pc")["name"] == host and len(values(pc, host, 3600)) > 20)
    _, text = pc.ltfa("setup", "--yes", "--no-system-services", want=3)
    check("the system services are removed when everything works", not (pc.work / "root.json").exists() and "the system services are removed" in text)
    (pc.home / ".config/systemd/user/ltfa-telegraf.service").unlink()
    (pc.config / "settings.json").write_text("{")
    shutil.rmtree(pc.tools / "telegraf-1.40.4")
    pc.ltfa("uninstall", "--remove-data", "--yes", want=0)
    usual = {".local", ".local/share", ".local/bin", ".local/state", ".config", ".config/systemd", ".config/systemd/user",
             ".config/autostart", ".local/share/applications", ".steam", ".steam/steam"}         # folders of every desktop, and Steam's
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
    after = two.files()
    check("and keeps what was chosen for the next run", after.pop(".local/share/ltfa/setup-chosen.json", ""))
    check("and changed nothing else", after == before, sorted(after))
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
    for name in ("pc.json", "setup-chosen.json"):           # its ID, and what was chosen for the next run
        now.pop(f".local/share/ltfa/{name}", None)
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
    for step in setup.STEPS:
        code, text = pc.ltfa("setup", *there, LTFA_FAIL=step)
        left = remains(pc)
        check(f"{step}: undone", code == 1 and not left and not pc.active("ltfa-telegraf.service") and f"made up: {step} failed." in text
              and len(root.query("", "SHOW USERS")) == users, left or text.strip().splitlines()[-1][:110])
    check("the administrator is not stored", not any(admin.read_text().strip() in t for t in pc.files().values()))
    before = pc.files()
    code, text = pc.ltfa("setup", "--yes")
    check("without an option it is for the same servers, and asks for the administrator again", code == 1 and "administrator" in text and pc.files() == before
          and not (pc.data / "influxdb").exists(), text.strip().splitlines()[-1][:200])
    part("A wrong password, no root part, and a wrong checksum")
    wrong = secret(pc, "wrong", "not this one")
    _, text = pc.ltfa("setup", *there[:-1], wrong, want=1)
    check("a wrong password is found before anything is changed", "undone" not in text and pc.files() == before, text.strip().splitlines()[-1][:160])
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
        left = remains(alone)
        check(f"{step}: undone", code == 1 and not left and not any(alone.active(u) for u in ("ltfa-telegraf.service", "ltfa-influxdb.service", "ltfa-grafana.service")), left or "")
    alone.ltfa("setup", "--local", "--yes", want=0)


def cut(work: Path, programs: Path) -> None:
    pc, other = MadeUpPc(work, "pc", programs), MadeUpPc(work, "other", programs)
    pc.start(), other.start()

    def hanging(pc: MadeUpPc, step: str, *choices: object) -> subprocess.Popen:
        """A setup that got as far as the end of this step, and stays there."""
        while True:
            p, text = pc.begin("setup", "--local", "--yes", *choices, LTFA_HANG=step), ""
            for line in p.stdout:
                text += line
                if f"hanging in {step}" in line:
                    return p
            p.wait()
            if not PORT_TAKEN.search(text):
                raise RuntimeError(f"Setup ended before it was at {step}: {text}")
            print("  (the port was taken by another part: again)", flush=True)

    part("Killed in the middle, and run again")
    for step in ("program", "servers", "pc"):
        p = hanging(pc, step)
        p.kill()
        p.wait()
        code, text = pc.ltfa("status")
        check(f"{step}: status says so", code == 1 and "cut off" in text, text.strip().splitlines()[0])
    code, text = pc.ltfa("setup", "--local", "--yes", LTFA_FAIL="pc")
    left = remains(pc)
    check("a failure after that still goes back to before the first", code == 1 and not left, left or "")
    p = hanging(pc, "scan")
    p.kill()
    p.wait()
    time.sleep(45)              # the collector goes on by itself
    was = pc.files()
    code, text = pc.ltfa("setup", "--local", "--yes", "--share-grafana", LTFA_FAIL="verify")
    now = pc.files()
    of_a_note = re.compile(r"undo|\.setup-|\.ltfa-(before|servers)$")       # of the killed run, with the copies of files that belong to it
    changed = [n for n in was.keys() | now.keys() if was.get(n) != now.get(n) and not of_a_note.search(n)]
    check("killed when it recorded already: a failure after that leaves it working", code == 1 and not changed and all(pc.active(u) for u in UNITS)
          and len(values(pc, os.uname().nodename)) > 20, changed or text.strip().splitlines()[-1][:300])
    code, text = pc.ltfa("status")
    check("and status still says so", code == 1 and "cut off" in text)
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
        left = remains(other)
        check(f"{number.name}: undone", p.returncode == 130 and not left and not other.active("ltfa-grafana.service"), left or text.strip().splitlines()[-1])
    while True:
        ours, theirs = pty.openpty()
        p = subprocess.Popen(["setsid", "--ctty", sys.executable, "-B", __file__, "--driver", LINUX, "setup", "--local", "--yes"],
                             env=other.env | {"LTFA_HANG": "collector"}, stdin=theirs, stdout=theirs, stderr=theirs)
        os.close(theirs)
        text = ""
        while "hanging in collector" not in text and p.poll() is None:
            try:
                text += os.read(ours, 4096).decode(errors="replace")
            except OSError:
                break
        os.close(ours)          # the window is closed: a signal comes, and nothing can be written any more
        code = p.wait(90)
        if "hanging" in text or not PORT_TAKEN.search(text):
            break
        print("  (the port was taken by another part: again)", flush=True)
    left = remains(other)
    check("a terminal window that was closed: undone", "hanging" in text and code == 130 and not left and not any(other.active(u) for u in UNITS),
          left or f"{code}: {text.strip()[-300:]}")

    part("A first install with choices of its own, killed before its database was made")
    fresh = MadeUpPc(work, "fresh", programs)       # the servers' data of an install that was undone stays, and is not moved to a drive
    fresh.start()
    folder = fresh.work / "a drive"
    folder.mkdir()
    p = hanging(fresh, "program", "--days", "0", "--data-folder", folder, "--pc-name", "deck-oled", "--no-tray", "--no-system-services", "--share-grafana")
    code, text = fresh.ltfa("status")
    check("status while it is at work", code == 1 and "Setup of LTFA is running" in text and "cut off" not in text, text.strip())
    p.kill()
    p.wait()
    code, text = fresh.ltfa("status")
    check("and after it was killed", code == 1 and "cut off" in text and "is running" not in text, text.strip())
    half = [fresh.config / ".secrets.json.a1b2c3d4", fresh.home / ".local/bin/..ltfa.ltfa-before.a1b2c3d4"]
    for path in half:
        path.write_text("half of a file that it was writing")
    for step in ("download", "servers"):
        code, text = fresh.ltfa("setup", "--yes", LTFA_FAIL=step)
        left = remains(fresh) - {".local/share/ltfa/influxdb"}
        check(f"the run that finishes it fails at {step}: undone", code == 1 and not left and "what was chosen for this setup" in text, left or text.strip().splitlines()[-1])
    code, text = fresh.ltfa("status")
    check("and status says that it can be finished", "What was chosen for it is kept" in text, text.strip())
    fresh.ltfa("setup", "--yes", want=3)            # it works, without what the system services measure
    s = fresh.json("settings")
    check("the one after it is as chosen", (s["mode"], s["lan"], s["system_services"], fresh.json("pc")["name"]) == ("local", True, False, "deck-oled")
          and not (fresh.home / ".config/autostart/ltfa-tray.desktop").exists(), s)
    check("and the file with what was chosen is gone, with what was left of writing others", not (fresh.data / "setup-chosen.json").exists() and not any(p.exists() for p in half))

    def kept() -> tuple[list[str], int]:
        s, read = fresh.json("settings"), fresh.json("secrets")["influx_read"]
        return [r["duration"] for r in Influx(s["influx_url"], read["user"], read["password"]).query(
            s["database"], f'SHOW RETENTION POLICIES ON "{s["database"]}"')], s["days"]
    check("the next run keeps everything that is recorded, as chosen", kept() == (["0s"], 0), kept())
    check("on the drive that was chosen", (fresh.data / "influxdb").resolve() == folder / "ltfa-influxdb" and (folder / "ltfa-influxdb/meta").is_dir())
    half[0].write_text("half of a file that it was writing")
    fresh.ltfa("uninstall", want=0)
    check("an uninstall leaves no settings, nor a part of them", not fresh.config.exists())
    (fresh.data / "influxdb").unlink()              # a system that was set up anew, and the same drive
    (fresh.data / "pc.json").unlink()
    fresh.ltfa("setup", "--local", "--data-folder", folder, "--yes", want=0)
    check("installed again with that drive, it is the same database, with all of its history", kept() == (["0s"], 0), kept())


UNITS = ("ltfa-telegraf.service", "ltfa-influxdb.service", "ltfa-grafana.service")


def picture(pc: MadeUpPc, root: Influx | None, board: Grafana | None) -> dict[str, object]:
    """Everything that setup can change on a PC and on its servers, but for the recorded values and when a registration was written."""
    found = {"files": pc.files(), "units": {u: (pc.active(u), pc.systemctl("is-enabled", u)) for u in (*UNITS, "ltfa-influxdb-port.socket")},
             "data folder": os.path.lexists(pc.data / "influxdb") and str((pc.data / "influxdb").resolve())}
    if root:
        databases = sorted(r["name"] for r in root.query("", "SHOW DATABASES"))
        found |= {"accounts": sorted(r["user"] for r in root.query("", "SHOW USERS")), "databases": databases,
                  "history": {d: [(r["name"], r["duration"]) for r in root.query("", f'SHOW RETENTION POLICIES ON "{d}"')] for d in databases},
                  "PCs": {d: {(r["host"], r["id"]) for r in root.query(d, 'SELECT last("id") AS "id" FROM "wtf_pc" GROUP BY "host"')} for d in databases if d != "_internal"}}
    if board:
        # It was started again a moment ago: until it is ready it answers with an error.
        check("(Grafana answers)", live.until(lambda: isinstance(board._api("GET", "api/search?type=dash-db").json(), list), 60))
        uids = sorted(d["uid"] for d in board._api("GET", "api/search?type=dash-db").json())
        found |= {"datasources": {d["name"]: (d["uid"], d["url"], d["user"], d["jsonData"]) for d in board._api("GET", "api/datasources").json()},
                  "folders": sorted(d["title"] for d in board._api("GET", "api/folders").json()),
                  "dashboards": {u: {k: v for k, v in board._api("GET", f"api/dashboards/uid/{u}").json()["dashboard"].items() if k != "version"} for u in uids}}
    return found


def same(what: str, was: dict[str, object], now: dict[str, object], but: tuple[str, ...] = ()) -> None:
    """but: what setup said that it leaves, as keys of the picture, with a name in it or without."""
    other = {}
    for key, old in was.items():
        new = now[key]
        if isinstance(old, dict):
            other |= {f"{key}: {k}": (str(old.get(k))[:200], str(new.get(k))[:200]) for k in old.keys() | new.keys() if old.get(k) != new.get(k)}
        elif old != new:
            other[key] = (old, new)
    other = {k: v for k, v in other.items() if k not in but}
    check(f"{what}: everything is as it was", not other, other or "")


def back(work: Path, programs: Path) -> None:
    """An install that is there, and a setup that changes it and fails: everything is as it was, on the servers too."""
    pc, host = MadeUpPc(work, "pc", programs), os.uname().nodename
    pc.start()
    pc.ltfa("setup", "--local", "--yes", "--days", "0", want=0)
    s = pc.json("settings")
    root = Influx(s["influx_url"], "ltfa_admin", (pc.data / "influxdb/secrets/ltfa_admin").read_text().strip())
    board = Grafana(s["grafana_url"], pc.json("secrets")["grafana"]["token"])
    yesterday = time.time_ns() - 86400 * 10**9
    root.write("pcmetrics", f'wtf_pc,host=older id="1f0e6c1a-5a51-4c7e-9a10-3b1f5b0c2d4e",platform="linux",os_name="older",hardware="",model="x; y",version="1" {yesterday}\n'
                            f"wtf_sensor,host=older,component=cpu,sensor=s,reading=r,unit=percent,source=kernel value=1 {yesterday}\n"
                            f"wtf_sensor,host=older,component=cpu,sensor=s,reading=r,unit=percent,source=kernel value=1 {yesterday - 200 * 86400 * 10**9}")

    def old_values() -> list[dict]:         # without what this PC records as older, while it continues that one
        return root.query("pcmetrics", f"SELECT value FROM wtf_sensor WHERE host = 'older' AND time <= {yesterday}")
    was, recorded = picture(pc, root, board), old_values()
    part("A change that fails")
    for step, choices, left in (("commit", ("--days", "1"), ()), ("commit", ("--days", "1", "--continue-pc", "older"), ()),
                                ("commit", ("--pc-name", "other-name"), ("PCs: pcmetrics", "folders")), ("publish", ("--dashboards", "AllPCs,Phone"), ()),
                                ("servers", ("--database", "games"), ("databases", "history: games", "PCs: games")), ("verify", ("--share-grafana",), ())):
        code, text = pc.ltfa("setup", "--yes", *choices, LTFA_FAIL=step)
        name = f"{' '.join(choices)}, {step} fails"
        check(f"{name}: undone", code == 1 and "is back" in text, text.strip().splitlines()[-3:])
        now = picture(pc, root, board)
        same(name, was, now, left)
        if "--pc-name" in choices:
            check("the name that stays is named, and the one from before counts", "other-name" in text and was["PCs"]["pcmetrics"] <= now["PCs"]["pcmetrics"])
        if "games" in choices:
            check("the new database is named", "the new database games" in text)
        was = now
    check("nothing that was recorded is gone", old_values() == recorded and len(recorded) == 2, (recorded, old_values()))
    time.sleep(12)
    pc.ltfa("status", want=0)

    part("A paused install, and a change that fails")
    pc.ltfa("pause", want=0)
    was = picture(pc, None, None)
    for step in ("servers", "verify"):
        pc.ltfa("setup", "--yes", "--share-grafana", want=1, LTFA_FAIL=step)
        same(f"{step} fails", was, picture(pc, None, None))
    pc.ltfa("status", want=3)
    pc.ltfa("resume", want=0)

    part("A value from a clock that was ahead")
    root.write("pcmetrics", f"wtf_collector_health,host={host} readings=1i {time.time_ns() + 90 * 86400 * 10**9}")
    time.sleep(25)
    pc.ltfa("status", want=0)
    pc.ltfa("setup", "--yes", want=0)

    part("How long the history is, when nobody says anything about it")
    def history() -> list[str]:
        return [r["duration"] for r in root.query("", 'SHOW RETENTION POLICIES ON "pcmetrics"')]
    p = pc.begin("setup", "--yes", "--days", "1", LTFA_HANG="publish")
    for line in p.stdout:
        if "hanging in" in line:
            break
    p.kill()
    p.wait()
    pc.ltfa("setup", "--yes", want=0)
    check("a repair does not finish the shorter one of a run that was cut off", history() == ["0s"] and pc.json("settings")["days"] == 0, history())
    pc.ltfa("uninstall", want=0)
    pc.ltfa("setup", "--local", "--yes", want=0)
    check("an install over what was kept leaves it as it is, and says so", history() == ["0s"] and pc.json("settings")["days"] == 0, history())
    check("and everything that was recorded is there", old_values() == recorded, old_values())
    board = Grafana(s["grafana_url"], pc.json("secrets")["grafana"]["token"])

    part("An uninstall that cannot stop the collector")
    was = picture(pc, root, board)
    for what, env in (("no service manager", {"XDG_RUNTIME_DIR": str(pc.work / "nobody")}),
                      ("another home", {"HOME": str(pc.work), "XDG_CONFIG_HOME": "", "XDG_DATA_HOME": "", "XDG_STATE_HOME": ""})):
        code, text = pc.ltfa("uninstall", "--remove-data", "--yes", **env)
        check(f"{what}: refused", code == 1 and "Nothing was deleted" in text, text.strip()[-300:])
        same(what, was, picture(pc, root, board))


def moves(work: Path, programs: Path) -> None:
    """An install with servers that are there, which moves to another database."""
    server, pc = (MadeUpPc(work, n, programs) for n in ("server", "pc"))
    server.start(), pc.start()
    server.ltfa("setup", "--local", "--yes", "--pc-name", "server", want=0)
    s = server.json("settings")
    admin = secret(server, "admin", (server.data / "influxdb/secrets/ltfa_admin").read_text().strip())
    token = secret(server, "token", server.json("secrets")["grafana"]["token"])
    sign = ("--influx-admin-user", "ltfa_admin", "--influx-admin-password-file", admin, "--yes")
    there = ("--influx-url", s["influx_url"], "--grafana-url", s["grafana_url"], "--grafana-token-file", token, *sign)
    root, board = Influx(s["influx_url"], "ltfa_admin", admin.read_text().strip()), Grafana(s["grafana_url"], token.read_text().strip())
    part("A first install that fails, with a new database")
    was = picture(pc, root, board)
    _, text = pc.ltfa("setup", *there, "--database", "games", want=1, LTFA_FAIL="publish")
    now = picture(pc, root, board)
    name = os.uname().nodename
    same("publish fails", was, now, ("databases", "history: games", "PCs: games", "folders", "files: .local/share/ltfa/pc.json", "files: .local/share/ltfa/setup-chosen.json"))
    check("what stays is named", all(w in text for w in ("the new database games", f"the name {name} in the database games", f"the folder {name} in Grafana", "what was chosen for this setup")), text[-500:])
    pc.ltfa("setup", *there, "--database", "games", want=0)
    first = pc.json("settings")["accounts"]
    check("the accounts that it made are noted", len(first) == 2, first)

    part("To another database")
    was = picture(pc, root, board)
    pc.ltfa("setup", *sign, "--database", "second", want=1, LTFA_FAIL="commit")
    same("commit fails", was, picture(pc, root, board), ("databases", "history: second", "PCs: second"))
    time.sleep(12)
    pc.ltfa("status", want=0)
    _, text = pc.ltfa("setup", *sign, "--database", "second", want=0)
    check("values arrive there", len(values(pc, name)) > 20 and pc.json("settings")["database"] == "second")
    check("the accounts of before are named", all(a in text for a in first), first)
    second = pc.json("settings")["accounts"]

    part("Killed when everything was made, and a later setup without the administrator fails")
    was = picture(pc, root, board)
    p = pc.begin("setup", *sign, "--database", "third", LTFA_HANG="servers")
    for line in p.stdout:
        if "hanging in" in line:
            break
    p.kill()
    p.wait()
    _, text = pc.ltfa("setup", "--yes", want=1, LTFA_FAIL="pc")
    now = picture(pc, root, board)
    new = [a for a in now["accounts"] if a not in was["accounts"]]
    same("pc fails", was, now, ("accounts", "databases", "history: third", "PCs: third", *(f"datasources: {n}" for n in now["datasources"] if f"the datasource {n} in" in text)))
    check("the accounts that stay are named", len(new) <= 2 and all(a in text for a in new), new)
    _, text = pc.ltfa("uninstall", want=0)
    check("an uninstall names the accounts that stay", all(a in text for a in second), second)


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
            def tokens() -> list[str]:
                if major == 2:
                    client = Influx(url, token=made, org="home", major=2)
                    return sorted(a["id"] for a in client._json("GET", "/api/v2/authorizations?org=home")[1]["authorizations"])
                ask = urllib.request.Request(f"{url}/api/v3/query_sql?db=_internal&format=json&q=SELECT%20name%20FROM%20system.tokens", headers={"Authorization": f"Bearer {made}"})
                with urllib.request.urlopen(ask, timeout=10) as answer:
                    return sorted(row["name"] for row in json.load(answer))
            was = tokens()
            _, text = pc.ltfa("setup", *there, want=1, LTFA_FAIL="verify")
            check("a setup that fails deletes the tokens that it made", tokens() == was and was and "InfluxDB account" not in text, (was, tokens()))
            _, text = pc.ltfa("setup", *there, want=0)
            check("(one that works makes some)", len(tokens()) > len(was))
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
    folder.rename(pc.work / "away")
    was = picture(pc, None, None)
    code, text = pc.ltfa("uninstall", "--remove-data", "--yes")
    check("while the drive is away its data is not taken for deleted", code == 1 and "not there now" in text and "Nothing was deleted" in text, text.strip()[-300:])
    same("the drive is away", was, picture(pc, None, None))
    (pc.work / "away").rename(folder)
    pc.ltfa("uninstall", "--remove-data", "--yes", want=0)
    check("until the data goes too", not list(folder.iterdir()), [str(p.relative_to(folder)) for p in folder.rglob("*")][:20])
    part("A disk that is full, as by a game that downloads meanwhile")
    small = MadeUpPc(work, "small", programs, disk="700m")
    small.start()
    small.ltfa("setup", "--local", "--yes", want=0)
    was, newer = picture(small, None, None), another_version(work, "99.0.0")
    for step, tree in (("program", LINUX), ("servers", LINUX), ("collector", LINUX), ("verify", LINUX), ("program", newer), ("servers", newer)):
        while PORT_TAKEN.search((done := small.ltfa("setup", "--share-grafana", "--yes", tree=tree, LTFA_FULL=step))[1]):
            (small.home / "a game").unlink()
        code, text = done
        name = f"full after {step}{', an upgrade' if tree == newer else ''}"
        check(f"{name}: setup says so", code == 1 and "The disk is full. Free some space" in text and "failed too" not in text, text.strip().splitlines()[-1][:200])
        check("(and it is still full, but for what this run had made)", shutil.disk_usage(small.home).free < 20_000_000, shutil.disk_usage(small.home).free)
        (small.home / "a game").unlink()
        check(f"{name}: status", live.until(lambda: small.ltfa("status")[0] == 0, 90))
        same(name, was, picture(small, None, None))
    small.ltfa("setup", "--share-grafana", "--yes", tree=newer, want=0)


PARTS = {"drive": drive, "versions": versions, "local": local, "existing": existing, "failures": failures, "back": back, "moves": moves, "cut": cut}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--programs", type=Path, help="keep the unpacked downloads here (on the same disk as /tmp)")
    parser.add_argument("parts", nargs="+", choices=PARTS)
    options = parser.parse_args()
    began, work = time.time(), Path(tempfile.mkdtemp(prefix="ltfa-setup-"))
    programs = (options.programs or work / "programs").resolve()

    def interrupted(number: int, frame: object) -> None:
        raise KeyboardInterrupt
    # Everything is stopped then too. SIGINT as well: a script that starts this with & has it ignored, and then so does every setup started here,
    # as it has to, and the part cut waits in vain for the end of one.
    for number in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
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
