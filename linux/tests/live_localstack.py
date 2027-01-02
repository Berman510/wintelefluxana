#!/usr/bin/env python3
"""Live check of ltfa/localstack.py: installs, attacks, breaks, upgrades and removes the real InfluxDB and Grafana.

    python3 linux/tests/live_localstack.py [--programs DIR] [--quick] [--upgrade | --upgrade-only]

Downloads 550 MB, 550 MB more for the upgrade, and keeps them in --programs when that is given. Everything else is in a new
folder in $TMPDIR (/tmp): home folder, settings, and a user service manager of its own, so the services, settings and data of
the account it runs under are not touched. Everything is stopped and deleted at the end. --upgrade-only runs nothing but the
upgrade. Do not run two at once: both would pick the same free port before either listens on it.

Needs a user service manager and user namespaces. On an Ubuntu CI runner: `sudo loginctl enable-linger $USER`,
`export XDG_RUNTIME_DIR=/run/user/$UID` and `sudo sysctl kernel.apparmor_restrict_unprivileged_userns=0`.
"""
import argparse
import base64
import json
import os
import random
import re
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import traceback
from dataclasses import replace
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
sys.dont_write_bytecode = True
from ltfa import downloads, localstack, paths  # noqa: E402
from ltfa import http as web  # noqa: E402
from ltfa.grafana import Grafana  # noqa: E402
from ltfa.influx import Influx, InfluxError  # noqa: E402

# Older releases to upgrade from, with their published SHA-256 (the .sha256 file beside each download) and size.
OLD = {"influxdb": ("1.13.1", "https://dl.influxdata.com/influxdb/releases/v1.13.1/influxdb-1.13.1_linux_amd64.tar.gz",
                    "a8a6e648f5271e3286bc965a2d321c86c6404afaa12ca4bf37c44303e0bf2f52"),
       "grafana": ("13.3.2", "https://dl.grafana.com/oss/release/grafana-13.3.2.linux-amd64.tar.gz",
                   "e6f06cf4ad96a4809294c2e78d3ebe6bc42a79bff36ffe35eefbe502fc19aa87")}
THIEF = "CREATE USER thief WITH PASSWORD 'thief' WITH ALL PRIVILEGES"
UNIT = f"ltfa-live-{os.getpid()}"
failed: list[str] = []


def check(what: str, good: object, detail: object = "") -> None:
    print(f"  {'ok  ' if good else 'FAIL'} {what}{f' - {detail}' if detail != '' else ''}", flush=True)
    if not good:
        failed.append(what)


def part(title: str) -> None:
    print(f"\n{title}", flush=True)


class Manager:
    """A `systemd --user` of its own, with its own home folder, inside the real one."""

    def __init__(self, work: Path):
        self.outer = dict(os.environ)
        self.home, self.run = work / "home of a player", work / "run"
        for folder in (self.home, self.run):
            folder.mkdir(mode=0o700)
        self.env = {"HOME": str(self.home), "XDG_RUNTIME_DIR": str(self.run), "XDG_CONFIG_HOME": str(self.home / ".config"),
                    "XDG_DATA_HOME": str(self.home / ".local/share"), "XDG_STATE_HOME": str(self.home / ".local/state")}
        self.around: list[str] = []         # a command that runs the manager, and with it all its services, as by live_setup.small_disk

    def start(self) -> None:
        subprocess.run(["systemd-run", "--user", "--quiet", f"--unit={UNIT}", "-p", "Delegate=yes", "-p", "KillMode=mixed",
                        "-p", "Type=notify", "-p", "NotifyAccess=all",
                        *(f"--setenv={k}={v}" for k, v in self.env.items()), "-p", "UnsetEnvironment=DBUS_SESSION_BUS_ADDRESS",
                        *self.around, "/usr/lib/systemd/systemd", "--user"], env=self.outer, check=True)
        # The manager also reads /etc/environment, which has the folders of the real user on GitHub's machines. Its services would meet that user's bus.
        subprocess.run(["systemctl", "--user", "set-environment", *(f"{k}={v}" for k, v in self.env.items())], env=self.env, check=True)

    def stop(self) -> None:
        subprocess.run(["systemctl", "--user", "stop", UNIT], env=self.outer, capture_output=True)

    def enter(self) -> None:
        os.environ.update(self.env)
        os.environ.pop("DBUS_SESSION_BUS_ADDRESS", None)


class Stranger:
    """Another program on a port LTFA would like. It notes what it is sent."""

    def __init__(self, port: int):
        self.got = got = []

        class Handler(BaseHTTPRequestHandler):
            def do_GET(self):
                got.append((self.path, self.headers.get("Authorization")))
                self.send_response(204)
                self.send_header("X-Influxdb-Version", "1.8.10")
                self.end_headers()

            do_POST = do_GET

            def log_message(self, *_):
                pass

        self.server = ThreadingHTTPServer(("127.0.0.1", port), Handler)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def close(self) -> None:
        self.server.shutdown()
        self.server.server_close()


class Thief(threading.Thread):
    """Tries, from the first moment on, every port our programs open: to become administrator, and the default login."""

    def __init__(self, work: Path):
        super().__init__(daemon=True)
        self.work, self.done, self.seen, self.broke_in = work, False, {}, []

    def run(self) -> None:
        while not self.done:
            for port in ports_of(self.work):
                self.try_port(port)

    def try_port(self, port: int) -> None:
        url = f"http://127.0.0.1:{port}"
        form = {"Content-Type": "application/x-www-form-urlencoded"}
        for what, method, path, headers, body in (
                ("InfluxDB without a login", "POST", "/query", form, b"q=" + THIEF.replace(" ", "+").encode()),
                ("InfluxDB's databases without a login", "GET", "/query?q=SHOW+DATABASES", {}, None),
                *([("Grafana's default password", "GET", "/api/user", {"Authorization": basic("admin", "admin")}, None)]
                  if self.seen.get(port, 0) < 9 else []),       # Grafana locks an account after five wrong passwords
                ("Grafana without a login", "GET", "/api/search", {}, None)):
            try:
                status = web.send(method, url + path, "it", headers=headers, body=body, timeout=3).status
            except web.ClientError:
                continue
            self.seen[port] = self.seen.get(port, 0) + 1
            if status < 400 and not 300 <= status:
                self.broke_in.append(f"{what} on port {port}")


def basic(user: str, password: str) -> str:
    return "Basic " + base64.b64encode(f"{user}:{password}".encode()).decode()


def our_pids(work: Path) -> dict[int, str]:
    found = {}
    for entry in Path("/proc").iterdir():
        if entry.name.isdigit():
            try:
                exe = os.readlink(entry / "exe")
            except OSError:
                continue
            if exe.startswith(str(work)):
                found[int(entry.name)] = exe
    return found


def ports_of(work: Path) -> set[int]:
    ports = set()
    for pid in our_pids(work):
        try:
            ports |= localstack._listening(pid)
        except OSError:
            pass
    config = paths.user_units_dir() / localstack.PORT
    if config.exists():
        port = int(re.search(r"ListenStream=127.0.0.1:(\d+)", config.read_text())[1])
        if localstack._state(localstack.PORT) == "active":
            ports.add(port)
    return ports


def addresses(port: int) -> set[str]:
    lines = subprocess.run(["ss", "-ltnH", f"sport = :{port}"], capture_output=True, text=True).stdout.splitlines()
    return {line.split()[3].rpartition(":")[0] for line in lines}


def refused(action) -> bool:
    try:
        action()
    except InfluxError as error:
        return error.status in (401, 403) or "authorized" in str(error)
    return False


def count(stack: localstack.Stack) -> int:
    rows = Influx(stack.influx_url, stack.influx_user, stack.influx_password).query(stack.database, "SELECT count(value) FROM live")
    return rows[0]["count"] if rows else 0


def write(stack: localstack.Stack) -> None:
    Influx(stack.influx_url, stack.influx_user, stack.influx_password).write(stack.database, f"live,host=demo value={time.time()}")


def same_logins(a: localstack.Stack, b: localstack.Stack) -> bool:
    return (a.influx_password, a.grafana_password, a.grafana_token) == (b.influx_password, b.grafana_password, b.grafana_token)


def until(condition, seconds: float) -> bool:
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        try:
            if condition():
                return True
        except (web.ClientError, OSError):
            pass
        time.sleep(0.2)
    return False


def answers(stack: localstack.Stack) -> bool:
    return count(stack) > 0 and web.send("GET", stack.grafana_url + "/api/health", "Grafana", timeout=3).status == 200


# ---------------------------------------------------------------------- the checks

def first_install(work: Path) -> localstack.Stack:
    part("First install, with ports 8086 and 3000 in use by another program")
    strangers = []
    for port in (8086, 3000):
        if port not in localstack._listeners().values():
            strangers.append(Stranger(port))
    thief = Thief(work)
    thief.start()
    began = time.monotonic()
    stack = localstack.install(False)
    print(f"  took {time.monotonic() - began:.1f} s with the downloads there")
    time.sleep(1)
    thief.done = True
    thief.join(20)
    check("nobody got in from the first moment on", not thief.broke_in, thief.broke_in or f"tries by port: {thief.seen}")
    check("other ports were chosen", stack.influx_url[-4:] != "8086" and stack.grafana_url[-4:] != "3000",
          f"{stack.influx_url} {stack.grafana_url}")
    sent = [request for s in strangers for request in s.got if request[1]]
    check("the other programs were sent no password", not sent, [request[0] for request in sent] or "")
    for stranger in strangers:
        stranger.close()
    return stack


def access(stack: localstack.Stack, work: Path) -> None:
    part("Who can do what")
    writer = Influx(stack.influx_url, stack.influx_user, stack.influx_password)
    reader = Influx(stack.influx_url, "grafana", localstack._read_secret(paths.influxdb_data_dir() / "secrets/grafana"))
    nobody = Influx(stack.influx_url)
    write(stack)
    check("written and read back", count(stack) == 1)
    check("the history is kept 30 days", any(r["duration"] == "720h0m0s" for r in writer.query("", f'SHOW RETENTION POLICIES ON "{stack.database}"')))
    check("no login, no query", refused(lambda: nobody.query(stack.database, "SHOW MEASUREMENTS")))
    check("no login, no writing", refused(lambda: nobody.write(stack.database, "live value=1")))
    check("Telegraf's account makes no databases", refused(lambda: writer.query("", "CREATE DATABASE other")))
    check("Grafana's account reads", reader.query(stack.database, "SELECT * FROM live"))
    for statement in ("DROP MEASUREMENT live", "DELETE FROM live", "CREATE DATABASE other"):
        check(f"Grafana's account may not: {statement}", refused(lambda s=statement: reader.query(stack.database, s)))
    check("Grafana's account may not write", refused(lambda: reader.write(stack.database, "live value=1")))

    inside = localstack._main_pid(localstack.INFLUXDB)
    check("InfluxDB has a network of its own", localstack._apart(inside))
    check("it has no port in ours", not localstack._listening(inside), localstack._listening(inside))
    door = localstack._socket_file()
    check("its socket file is private", door.stat().st_mode & 0o777 == 0o600 and door.parent.stat().st_mode & 0o777 == 0o700)

    def status(path: str, **headers: str) -> int:
        return web.send("GET", stack.grafana_url + path, "Grafana", headers=headers).status

    check("Grafana wants a login", status("/api/search") == 401 and status("/api/datasources") == 401)
    check("the default password is refused", status("/api/user", Authorization=basic("admin", "admin")) == 401)
    check("our password works", status("/api/user", Authorization=basic("admin", stack.grafana_password)) == 200)
    signup = web.send("POST", stack.grafana_url + "/api/user/signup", "Grafana", body=b'{"email":"a@example.org"}',
                      headers={"Content-Type": "application/json"})
    check("sign-up is off", signup.status in (401, 403, 404), signup.status)
    client = Grafana(stack.grafana_url, stack.grafana_token)
    check("the token may publish", client.health()["can_write"])
    uid = client.ensure_datasource(stack.influx_url, stack.database, 1, user="grafana", password="not used")
    check("setup finds the datasource", uid == stack.datasource_uid, uid)
    settings = web.send("GET", stack.grafana_url + "/api/admin/settings", "Grafana", headers={"Authorization": basic("admin", stack.grafana_password)}).json()
    off = {("analytics", k): "false" for k in ("reporting_enabled", "check_for_updates", "check_for_plugin_updates", "feedback_links_enabled")}
    off |= {("news", "news_feed_enabled"): "false", ("users", "allow_sign_up"): "false", ("auth.anonymous", "enabled"): "false",
            ("snapshots", "external_enabled"): "false", ("security", "disable_gravatar"): "true", ("plugins", "preinstall_disabled"): "true"}
    wrong = {k: settings[k[0]].get(k[1]) for k, v in off.items() if settings[k[0]].get(k[1]) != v}
    check("usage reports, update checks, news, sign-up and anonymous viewing are off", not wrong, wrong or "")
    check("the thief's account was never made", [r["user"] for r in admin(stack).query("", "SHOW USERS")] == ["ltfa_admin", "telegraf", "grafana"])
    for port in (stack.influx_url[-4:], stack.grafana_url[-4:]):
        check(f"port {port} answers on this PC only", addresses(int(port)) == {"127.0.0.1"}, addresses(int(port)))
    outside = subprocess.run(["ss", "-tnpH"], capture_output=True, text=True).stdout.splitlines()
    ours = our_pids(work)
    outside = [line for line in outside if any(f"pid={pid}," in line for pid in ours) and " 127.0.0.1:" not in line]
    check("no connection leaves this PC", not outside, outside or "")


def admin(stack: localstack.Stack) -> Influx:
    return Influx(stack.influx_url, "ltfa_admin", localstack._read_secret(paths.influxdb_data_dir() / "secrets/ltfa_admin"))


def secrets_stay(stack: localstack.Stack, work: Path, since: float) -> None:
    part("Where the passwords are")
    values = {}
    for name in localstack.DATA_NAMES:
        folder = localstack._data(name) / "secrets"
        for file in folder.iterdir():
            values[file.read_text()] = file
            check(f"{name}/secrets/{file.name} has mode 0600", file.stat().st_mode & 0o777 == 0o600 and folder.stat().st_mode & 0o777 == 0o700)
    found = []
    for root in (paths.config_dir(), paths.user_units_dir(), paths.data_dir()):
        for file in root.rglob("*"):
            if file.is_file() and not file.is_relative_to(paths.tools_dir()) and file.parent.name != "secrets":
                content = file.read_bytes()
                found += [f"{source.name} in {file}" for value, source in values.items() if value.encode() in content]
    check("in no other file", not found, found or "")
    private = [paths.config_dir(), paths.data_dir(), localstack._data("influxdb"), localstack._data("grafana")]
    check("the folders are closed to others", all(folder.stat().st_mode & 0o777 == 0o700 for folder in private))
    shown = b""
    for pid in our_pids(work):
        shown += Path(f"/proc/{pid}/cmdline").read_bytes() + Path(f"/proc/{pid}/environ").read_bytes()
    log = subprocess.run(["journalctl", f"_UID={os.getuid()}", f"--since=@{int(since)}", "-o", "cat"], capture_output=True).stdout
    check("not in arguments, variables or logs", not any(v.encode() in shown + log for v in values), f"{len(log)} bytes of log")
    check("not in the result's text", not any(v in repr(stack) for v in values))


def units_are_valid() -> None:
    part("Units")
    files = [str(paths.user_units_dir() / unit) for unit in localstack.UNITS]
    with tempfile.TemporaryDirectory() as empty:       # in the real one it would replace the service manager's socket
        done = subprocess.run(["systemd-analyze", "--user", "verify", *files], capture_output=True, text=True,
                              env={**os.environ, "XDG_RUNTIME_DIR": empty})
    said = [line for line in done.stderr.splitlines() if "ltfa" in line]
    check("systemd-analyze verify", done.returncode == 0 and not said, said or "")


def measure(work: Path) -> None:
    part("Memory, processor and disk")
    time.sleep(30)

    def processor(unit: str) -> float:
        return int(localstack._property(unit, "CPUUsageNSec")) / 1e9

    units = (localstack.INFLUXDB, localstack.PORT_PROXY, localstack.GRAFANA)
    before = {unit: processor(unit) for unit in units}
    time.sleep(20)
    for unit in units:
        group = Path("/sys/fs/cgroup" + localstack._property(unit, "ControlGroup"))
        stat = dict(line.split() for line in (group / "memory.stat").read_text().splitlines())
        rss = sum(int(re.search(r"VmRSS:\s+(\d+)", Path(f"/proc/{pid}/status").read_text())[1]) for pid in (group / "cgroup.procs").read_text().split())
        peak = int((group / "memory.peak").read_text()) >> 20
        limits = [int(localstack._property(unit, key)) >> 20 for key in ("MemoryHigh", "MemoryMax") if localstack._property(unit, key) != "infinity"]
        print(f"  {unit}: RSS {rss >> 10} MB, own memory {int(stat['anon']) >> 20} MB, counted {int((group / 'memory.current').read_text()) >> 20} MB, "
              f"most {peak} MB, limits {limits} MB, processor {(processor(unit) - before[unit]) / 20 * 100:.2f}% of a core")
        check(f"{unit} was never held back by its limit", "high 0" in (group / "memory.events").read_text())
    for folder in (*sorted(paths.tools_dir().glob("*-*")), paths.influxdb_data_dir(), paths.grafana_data_dir()):
        size = subprocess.run(["du", "-sm", str(folder)], capture_output=True, text=True).stdout.split()[0]
        print(f"  {folder.relative_to(paths.data_dir())}: {size} MB on disk")


def again(stack: localstack.Stack) -> None:
    part("The same again, shared and not shared")
    pids = [localstack._main_pid(u) for u in (localstack.INFLUXDB, localstack.GRAFANA)]
    began = time.monotonic()
    second = localstack.install(False)
    check("a second run changes nothing and restarts nothing", second == stack and pids == [localstack._main_pid(u) for u in (localstack.INFLUXDB, localstack.GRAFANA)], f"{time.monotonic() - began:.1f} s")
    shared = localstack.install(True)
    grafana, influx = int(shared.grafana_url[-4:]), int(shared.influx_url[-4:])
    check("shared: Grafana on every IPv4 address and none of IPv6, InfluxDB not",
          addresses(grafana) == {"0.0.0.0"} and addresses(influx) == {"127.0.0.1"}, f"{addresses(grafana)} {addresses(influx)}")
    check("shared: still with a login", web.send("GET", shared.grafana_url + "/api/search", "Grafana").status == 401)
    check("InfluxDB went on running", localstack._main_pid(localstack.INFLUXDB) == pids[0])
    check("no longer shared", localstack.install(False) == stack and addresses(grafana) == {"127.0.0.1"})
    localstack.install(False, days=7)
    durations = [r["duration"] for r in admin(stack).query("", f'SHOW RETENTION POLICIES ON "{stack.database}"')]
    check("other days of history when asked", durations == ["168h0m0s"], durations)
    localstack.install(False)

    def history() -> list[str]:
        return [r["duration"] for r in admin(stack).query("", f'SHOW RETENTION POLICIES ON "{stack.database}"')]
    check("kept after that", history() == durations)
    localstack.install(False, days=1, undoable=True)
    check("an install that can be taken back leaves it to its caller", history() == durations)
    back = localstack.keep_days(stack.database, 1)
    shorter = history()
    back()
    check("who can shorten it, and take that back", (shorter, history()) == (["24h0m0s"], durations), shorter)
    localstack.finish()


def crash(stack: localstack.Stack) -> None:
    part("Crash, pause and a new sign-in")
    for unit in (localstack.INFLUXDB, localstack.GRAFANA):
        os.kill(localstack._main_pid(unit), signal.SIGKILL)
    time.sleep(1)
    check("both are gone", not any(localstack._main_pid(u) for u in (localstack.INFLUXDB, localstack.GRAFANA)))
    began = time.monotonic()
    check("both are back by themselves", until(lambda: answers(stack), 60), f"{time.monotonic() - began:.0f} s")
    began = time.monotonic()
    localstack.stop()
    check("stopped", localstack._state(localstack.PORT) == "inactive" and not localstack._main_pid(localstack.INFLUXDB), f"{time.monotonic() - began:.1f} s")
    localstack.start()
    check("started", until(lambda: answers(stack), 60))


def sign_in(manager: Manager, stack: localstack.Stack) -> None:
    write(stack)
    before = count(stack)
    began = time.monotonic()
    manager.stop()
    stopped = time.monotonic()
    manager.start()
    ready = time.monotonic()
    check("signing out and in is not held up", stopped - began < 15 and ready - stopped < 5, f"out {stopped - began:.1f} s, in {ready - stopped:.1f} s")
    check("both answer after it, with the data", until(lambda: answers(stack) and count(stack) == before, 90), f"{time.monotonic() - ready:.1f} s after sign-in")


def no_answer(stack: localstack.Stack) -> None:
    part("A service manager that does not answer, as in a shell without a session bus")
    def kept() -> list[str]:
        return sorted(str(p) for root in (paths.config_dir(), paths.user_units_dir(), paths.tools_dir()) for p in root.rglob("*"))

    before, runtime = kept(), os.environ["XDG_RUNTIME_DIR"]
    os.environ["XDG_RUNTIME_DIR"] = runtime + "/nobody"
    try:
        for name, action in (("remove", lambda: localstack.remove(False)), ("remove with data", lambda: localstack.remove(True)),
                             ("stop", localstack.stop), ("undo", localstack.undo)):
            try:
                action()
                check(f"{name}: an error", name == "undo")          # nothing to take back: it asks nobody
            except localstack.StackError as error:
                check(f"{name}: an error", "does not answer" in str(error), error)
    finally:
        os.environ["XDG_RUNTIME_DIR"] = runtime
    check("nothing was deleted", kept() == before)
    check("both still run and answer", until(lambda: answers(stack), 30))


def taken_elsewhere(stack: localstack.Stack) -> None:
    part("Sharing while another program has Grafana's port at another address")
    port = int(stack.grafana_url.rpartition(":")[2])
    with socket.socket() as other:
        other.bind(("127.0.0.2", port))             # as one on the home network's address would, without leaving this PC
        other.listen()
        was, now = replace(stack, days=7), localstack.install(False)        # the days of history that again() chose
        check("not shared: nothing moves", now == was, "" if now == was else f"{was} became {now}")
        shared = localstack.install(True)
        moved = int(shared.grafana_url.rpartition(":")[2])
        check("shared: the next free port", moved != port and addresses(moved) == {"0.0.0.0"}, f"{port} to {moved}")
        check("shared: it answers", web.send("GET", shared.grafana_url + "/api/health", "Grafana", timeout=5).status == 200)
        check("shared again: the same port", localstack.install(True) == shared)
    localstack.install(False)


def killed_runs(work: Path) -> None:
    part("Install, killed again and again")
    localstack.remove(True)
    kept = None
    child = [sys.executable, "-c", f"import sys; sys.path.insert(0, {str(Path(__file__).resolve().parent.parent)!r}); sys.dont_write_bytecode = True\n"
             "from ltfa import localstack; localstack.install(False)"]
    chosen = [round(random.uniform(0.1, 1.5), 2) for _ in range(4)] + [round(random.uniform(1.5, 20), 1) for _ in range(5)]
    same = True
    for seconds in chosen:
        run = subprocess.Popen(child, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        try:
            run.wait(seconds)
            if run.returncode:
                check("a run that was not killed works", False, run.stderr.read().decode()[-400:])
        except subprocess.TimeoutExpired:
            run.kill()
            run.wait()
        now = {str(f): f.read_text() for n in localstack.DATA_NAMES for f in (localstack._data(n) / "secrets").glob("[!.]*") if f.name != "token"}
        same &= kept is None or all(now.get(k) == v for k, v in kept.items())
        kept = now
    stack = localstack.install(False)
    check(f"finished after being killed at {chosen} s", until(lambda: web.send("GET", stack.grafana_url + "/api/health", "Grafana").status == 200, 30))
    check("always the same passwords", same)
    check("nothing left of the killed runs", not (paths.data_dir() / "localstack-undo").exists() and not [f for f in paths.data_dir().rglob(".*.part")])
    durations = [r["duration"] for r in admin(stack).query("", f'SHOW RETENTION POLICIES ON "{stack.database}"')]
    check("the history is kept 30 days", durations == ["720h0m0s"], durations)


def not_ours() -> None:
    part("Data that is not to be touched")
    localstack.remove(False)
    for name, file, what in (("influxdb", "secrets/ltfa_admin", "InfluxDB's password is missing"), ("grafana", "secrets/secret-key", "Grafana's key is missing")):
        path = localstack._data(name) / file
        path.rename(path.with_name("away"))
        try:
            localstack.install(False)
            check(f"refused when {what}", False)
        except localstack.StackError as error:
            check(f"refused when {what}", "Nothing was changed" in str(error) and not localstack.installed(), error)
        path.with_name("away").rename(path)


def upgrade(work: Path, programs: Path) -> None:
    part("Upgrade, a broken one first")
    localstack.remove(True)
    real = downloads.PINS_FILE
    pins = json.loads(real.read_text(encoding="utf-8"))

    def use(name: str, changes: dict[str, dict]) -> None:
        mine = json.loads(json.dumps(pins))
        for program, values in changes.items():
            mine["dependencies"][program].update(values)
        downloads.PINS_FILE = work / name
        downloads.PINS_FILE.write_text(json.dumps(mine), encoding="utf-8")

    sizes = {}
    for name, (version, url, sha256) in OLD.items():
        done = subprocess.run(["curl", "-sfIL", "-A", "LTFA", url], capture_output=True, text=True, check=True).stdout
        sizes[name] = int(re.findall(r"(?i)content-length: (\d+)", done)[-1])
    use("old.json", {n: {"version": v, "url": u, "sha256": s, "size": sizes[n]} for n, (v, u, s) in OLD.items()})
    for name in OLD:
        downloads.fetch(name, programs)
    link_programs(programs)
    old = localstack.install(False)
    write(old)
    check("the running Grafana says its version without a login", localstack._grafana_up() == OLD["grafana"][0], localstack._grafana_up())
    client = Grafana(old.grafana_url, old.grafana_token)
    client.publish({"uid": "mine", "title": "Mine", "panels": []}, None)

    def works(stack: localstack.Stack, versions: dict[str, str]) -> bool:
        seen = {"influxdb": ".".join(map(str, Influx(stack.influx_url).version())), "grafana": Grafana(stack.grafana_url, stack.grafana_token).health()["version"]}
        found = web.send("GET", stack.grafana_url + "/api/dashboards/uid/mine", "Grafana", headers={"Authorization": f"Bearer {stack.grafana_token}"}).status
        print(f"    {seen}, points {count(stack)}, dashboard {found}")
        return seen == versions and count(stack) >= 1 and found == 200

    before, after = {n: v[0] for n, v in OLD.items()}, {n: pins["dependencies"][n]["version"] for n in OLD}
    check("the old versions work", works(old, before))

    # A Grafana that damages its database and stops.
    broken = paths.tools_dir() / "grafana-99.0.0/bin"
    broken.mkdir(parents=True)
    (broken / "grafana").write_text('#!/bin/sh\necho broken > "$HOME/data/grafana.db"\nexit 1\n')
    (broken / "grafana").chmod(0o755)
    (broken.parent / downloads.MARKER).write_text(pins["dependencies"]["grafana"]["sha256"].lower())
    use("broken.json", {"grafana": {"version": "99.0.0"}})
    try:
        localstack.install(False)
        check("a broken version is an error", False)
    except localstack.StackError as error:
        check("a broken version is an error", "journalctl" in str(error) and "data.newer" in str(error), error)
    check("the old versions are back, with data and dashboards", until(lambda: answers(old), 90) and works(old, before))

    downloads.PINS_FILE = real
    new = localstack.install(False, undoable=True)
    check("upgraded, with the same logins, data and dashboards", same_logins(new, old) and works(new, after))
    other = subprocess.run([sys.executable, "-B", "-c", f"import sys; sys.path.insert(0, {str(Path(__file__).resolve().parent.parent)!r}); "
                            "from ltfa import localstack; print(localstack.undo())"], capture_output=True, text=True)
    check("another process takes nothing of it back", other.stdout.strip() == "[]" and works(new, after), other.stderr[-300:])
    localstack.undo()
    check("taken back", until(lambda: answers(old), 90) and works(old, before))

    killed = subprocess.run([sys.executable, "-c", f"import os, sys; sys.path.insert(0, {str(Path(__file__).resolve().parent.parent)!r}); "
                             "sys.dont_write_bytecode = True\nfrom ltfa import localstack\n"
                             "localstack._check_datasource = lambda url, token: os._exit(9)\nlocalstack.install(False)"],
                            capture_output=True, text=True)
    check("an upgrade killed near its end", killed.returncode == 9, killed.stderr[-300:] or killed.returncode)
    publisher = Grafana(old.grafana_url, old.grafana_token)
    publisher.publish({"uid": "later", "title": "Later", "panels": []}, None)

    def fail(url: str, token: str) -> None:
        raise localstack.StackError("made to fail")

    real_check, localstack._check_datasource = localstack._check_datasource, fail
    try:
        localstack.install(False)
        check("the next run fails", False)
    except localstack.StackError as error:
        check("the next run fails", "made to fail" in str(error), error)
    finally:
        localstack._check_datasource = real_check
    check("the services run again", until(lambda: answers(old), 90))
    saved = web.send("GET", old.grafana_url + "/api/dashboards/uid/later", "Grafana", headers={"Authorization": f"Bearer {old.grafana_token}"})
    check("what was saved since is still there", saved.status == 200 and works(old, after), saved.status)
    new = localstack.install(False)
    check("upgraded again", same_logins(new, old) and works(new, after))
    check("the old programs are gone", sorted(p.name for p in paths.tools_dir().glob("*-*")) == sorted(f"{n}-{v}" for n, v in after.items()))
    use("old.json", {n: {"version": v, "url": u, "sha256": s, "size": sizes[n]} for n, (v, u, s) in OLD.items()})
    try:
        localstack.install(False)
        check("no downgrade", False)
    except localstack.StackError as error:
        check("no downgrade", "newer" in str(error) and works(new, after), error)
    downloads.PINS_FILE = real


def removal(work: Path) -> None:
    part("Remove")
    stack = localstack.install(False)
    write(stack)
    before = count(stack)
    localstack.remove(False)
    check("nothing runs", not our_pids(work), our_pids(work) or "")
    left = [p for root in (paths.config_dir(), paths.user_units_dir(), paths.tools_dir()) for p in root.rglob("*") if not p.is_dir()]
    check("no settings, units or programs left", not left, left or "")
    link_programs(PROGRAMS)
    back = localstack.install(False)
    check("installed again: the same logins and data", same_logins(back, stack) and count(back) == before)
    (paths.influxdb_data_dir() / "of the user.txt").write_text("keep")
    (paths.user_units_dir() / localstack.GRAFANA).unlink()       # somebody deleted a unit by hand
    localstack._systemctl("daemon-reload")
    localstack.remove(True)
    left = sorted(str(p.relative_to(paths.data_dir())) for p in paths.data_dir().rglob("*") if p.is_file())
    check("with data: all gone but what is not ours", left == [".localstack.lock", "influxdb/of the user.txt"], left)
    check("no process left", not our_pids(work), our_pids(work) or "")


def link_programs(programs: Path) -> None:
    """Programs unpacked before, as hard links, so a run does not download them again."""
    for folder in programs.glob("*-*"):
        target = paths.tools_dir() / folder.name
        if not target.exists():
            target.parent.mkdir(parents=True, exist_ok=True)
            subprocess.run(["cp", "-al", str(folder), str(target)], check=True)


def checks(manager: Manager, work: Path, began: float, quick: bool) -> None:
    stack = first_install(work)
    access(stack, work)
    secrets_stay(stack, work, began)
    units_are_valid()
    if not quick:
        measure(work)
    again(stack)
    crash(stack)
    sign_in(manager, stack)
    no_answer(stack)
    taken_elsewhere(stack)
    not_ours()
    link_programs(PROGRAMS)
    killed_runs(work)
    removal(work)


def main() -> int:
    global PROGRAMS
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--programs", type=Path, help="keep the unpacked downloads here (on the same disk as /tmp)")
    parser.add_argument("--upgrade", action="store_true", help="also upgrade from older versions")
    parser.add_argument("--quick", action="store_true", help="skip the slow measurement")
    parser.add_argument("--upgrade-only", action="store_true", help="nothing but the upgrade from older versions")
    options = parser.parse_args()
    began = time.time()
    work = Path(tempfile.mkdtemp(prefix="ltfa-live-"))
    sockets = set(Path("/tmp").glob("plugin*"))
    PROGRAMS = (options.programs or work / "programs").resolve()
    manager = Manager(work)
    try:
        manager.start()
        manager.enter()
        for name in localstack.DATA_NAMES:
            downloads.fetch(name, PROGRAMS)
        link_programs(PROGRAMS)
        if not options.upgrade_only:
            checks(manager, work, began, options.quick)
        if options.upgrade or options.upgrade_only:
            upgrade(work, PROGRAMS)
    except Exception:
        traceback.print_exc()
        failed.append("stopped by an error")
        for unit in localstack.UNITS:
            print(subprocess.run(["systemctl", "--user", "status", "--no-pager", "--lines=5", unit], capture_output=True, text=True).stdout, flush=True)
    finally:
        manager.stop()
        subprocess.run(["chmod", "-R", "u+rwx", str(work)], capture_output=True)      # systemd makes folders without any rights
        shutil.rmtree(work, ignore_errors=True)
        new = sorted(str(p) for p in set(Path("/tmp").glob("plugin*")) - sockets)      # only said: /tmp is shared
        if new:
            print(f"  new in /tmp, perhaps empty socket files of Grafana plugins that were killed with it: {new}")
        if work.exists():
            failed.append(f"{work} is still there")
    print(f"\n{'FAILED: ' + '; '.join(failed) if failed else 'All checks passed'} ({time.time() - began:.0f} s)")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
