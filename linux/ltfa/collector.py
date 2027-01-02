"""The collector: Telegraf as a service of the signed-in user, which runs collect.py and sends what it reads to InfluxDB.

The sign-in for InfluxDB is in files of mode 0600 in <config>/telegraf-secrets, which Telegraf reads through its store for
secrets: not in its settings, its arguments or its environment. The part that runs as root (ltfa-sensors, ltfa-frames) does
nothing while this service is stopped; so the service runs first, and a scan comes after that part's first values.
"""
import glob
import json
import os
import re
import shutil
import subprocess
import time
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path

from . import collect, paths
from .settings import Login, Settings, write_file

__all__ = ["UNIT", "CollectorError", "Missing", "Prototype", "telegraf_conf", "unit", "configure", "files", "systemctl", "check_manager", "start",
           "stop", "state", "pause", "resume", "paused", "hardware", "missing", "wait_for_services", "scan", "drop_services",
           "remove", "prototype", "test_root"]

UNIT = "ltfa-telegraf.service"
PYTHON = "/usr/bin/python3"
BOARD_CHIPS = re.compile(r"nct\d|it8\d|f7\d|w83")           # as in collect.py
NO_SERVICES = "the system services are not installed"
# What collect.py takes from /run/ltfa. Without the services the motherboard's sensors stay until the PC restarts, or longer: the system may
# load their driver by itself.
OF_SERVICES = ("cpu_package_power", "drive_available_spare", "drive_remaining_life", "power_on_hours", "power_on_count", "media_errors",
               "unsafe_shutdowns", "drive_host_data_total")


class CollectorError(Exception):
    """The collector could not be set up or started. The message is for people and holds no secret."""


@dataclass(frozen=True)
class Missing:
    """Something that is not measured on this PC, and why."""
    what: str
    why: str
    pending: bool = False       # it can still come: the system services have just begun


@dataclass(frozen=True)
class Prototype:
    """The settings of an install of the prototype, which had them in telegraf.env."""
    influx_url: str
    database: str
    login: Login


def test_root() -> str:
    """A folder with made-up /sys, /proc and /run, for tests; '' for the real ones."""
    return os.environ.get("LTFA_TEST_ROOT", "")


# ---------------------------------------------------------------------- settings files

def secrets_dir() -> Path:
    return paths.config_dir() / "telegraf-secrets"


def registration_file() -> Path:
    return paths.config_dir() / "pc-registration.lp"


def files() -> list[Path]:
    """Every file configure() writes or replaces, also those of the prototype."""
    return [paths.telegraf_conf(), registration_file(), paths.user_units_dir() / UNIT,
            *(secrets_dir() / name for name in ("influx_user", "influx_password", "influx_token"))]


def _toml(text: str) -> str:
    if re.search(r"[$\x00-\x1f\x7f]|@\{", text):        # Telegraf would put a variable or a secret in its place
        raise CollectorError(f"{''.join(c if c.isprintable() else '?' for c in text)!r} has a character that Telegraf's settings cannot hold.")
    return json.dumps(text, ensure_ascii=False)


def telegraf_conf(settings: Settings, host: str, login: Login, program: Path) -> str:
    """Telegraf's settings. program: the folder that holds ltfa/, which has collect.py. Names the secrets, holds none."""
    command = [PYTHON, "-I", str(program / "ltfa/collect.py"), "run", *(["--root", test_root()] if test_root() else [])]
    if settings.influx_major == 1:
        signs_in = ['username = "@{ltfa:influx_user}"', 'password = "@{ltfa:influx_password}"'] if login.user else []
        output = ["[[outputs.influxdb]]", f"urls = [{_toml(settings.influx_url)}]", f"database = {_toml(settings.database)}",
                  "skip_database_creation = true", *signs_in]
    else:
        output = ["[[outputs.influxdb_v2]]", f"urls = [{_toml(settings.influx_url)}]", 'token = "@{ltfa:influx_token}"',
                  f"organization = {_toml(settings.org)}", f"bucket = {_toml(settings.database)}"]
    sent = "\n  ".join(output)
    return f'''# Written by LTFA; changes are lost at the next setup. The same pinned Telegraf and agent settings as on Windows.
[agent]
  interval = "10s"
  round_interval = true
  metric_batch_size = 5000
  metric_buffer_limit = 140000
  flush_interval = "10s"
  skip_processors_after_aggregators = true
  hostname = {_toml(host)}

# The sign-in: one file for each secret, readable by this user only.
[[secretstores.docker]]
  id = "ltfa"
  path = {_toml(str(secrets_dir()))}

{sent}
  timeout = "5s"

[[inputs.execd]]
  alias = "ltfa-collect"
  command = [{", ".join(map(_toml, command))}]
  signal = "STDIN"
  restart_delay = "10s"
  data_format = "influx"

[[inputs.internal]]
  collect_memstats = false
  namepass = ["internal_agent", "internal_write", "internal_gather"]
[[inputs.cpu]]
  percpu = false
  totalcpu = true
[[inputs.diskio]]
  devices = ["nvme*n1", "sd?"]
[[inputs.mem]]
[[inputs.system]]

# Which PC this name belongs to (docs/data-model.md), so that setup finds it again after a reinstall. Read every 10 minutes, and
# sent within 10 minutes of a start, when it changed, and once a day, so that it does not expire with the data.
[[inputs.file]]
  alias = "pc-registration"
  files = [{_toml(str(registration_file()))}]
  interval = "10m"
  data_format = "influx"
[[processors.dedup]]
  namepass = ["wtf_pc", "wtf_pc_key"]
  dedup_interval = "24h"
'''


def unit(telegraf: Path) -> str:
    # env -i: no variable of the session, such as a proxy, decides where the sign-in goes. Telegraf's home is its own folder: a
    # library in it makes a cache there, which goes with that folder and not into the user's.
    return f'''[Unit]
Description=LTFA metrics collector (Telegraf)
StartLimitIntervalSec=0

[Service]
ExecStart=/usr/bin/env -i "HOME={telegraf.parent}" PATH=/usr/bin:/bin "{telegraf}" --config "{paths.telegraf_conf()}"
Restart=always
RestartSec=10
TimeoutStopSec=15
Nice=10
MemoryMax=300M
LimitCORE=0
UMask=0077
NoNewPrivileges=yes

[Install]
WantedBy=default.target
'''


def configure(settings: Settings, host: str, login: Login, registration: str, telegraf: Path, program: Path) -> bool:
    """Write everything the service needs. True when something changed: then it has to be restarted."""
    conf = telegraf_conf(settings, host, login, program)
    paths.private_dir(paths.config_dir())
    paths.private_dir(secrets_dir())
    wanted = {"influx_user": login.user, "influx_password": login.password} if settings.influx_major == 1 and login.user else \
        {"influx_token": login.token} if settings.influx_major > 1 else {}
    changed = False
    for name in ("influx_user", "influx_password", "influx_token"):
        if name in wanted:
            changed |= write_file(secrets_dir() / name, wanted[name])
        else:
            (secrets_dir() / name).unlink(missing_ok=True)
    write_file(registration_file(), registration)         # Telegraf reads that one again by itself
    changed |= write_file(paths.telegraf_conf(), conf)
    if write_file(paths.user_units_dir() / UNIT, unit(telegraf), 0o644):
        systemctl("daemon-reload")
        changed = True
    return changed


# ---------------------------------------------------------------------- the service

def systemctl(*arguments: str, check: bool = True) -> str:
    """systemctl --user. Without check, '' when it fails."""
    try:
        done = subprocess.run(["systemctl", "--user", *arguments], stdin=subprocess.DEVNULL, capture_output=True, text=True,
                              encoding="utf-8", errors="replace", timeout=90, env={**os.environ, "LC_ALL": "C"})
    except (OSError, subprocess.TimeoutExpired) as error:
        if not check:
            return ""
        raise CollectorError(f"The service manager did not answer: {type(error).__name__}.") from None
    if done.returncode and check:
        said = " ".join(done.stderr.split())[:300]
        if "connect to" in said and "bus" in said:
            raise CollectorError("The service manager of your account does not answer. Run this signed in on the PC as yourself, "
                                 "without sudo.")
        raise CollectorError(f"systemctl --user {arguments[0]} failed: {said or done.returncode}")
    return done.stdout


def check_manager() -> None:
    """The service manager answers, and the collector that it knows is the one of this home folder."""
    unit_file = systemctl("show", "--property=FragmentPath", "--value", UNIT).strip()
    if unit_file and Path(unit_file).parent.resolve() != paths.user_units_dir().resolve():
        raise CollectorError(f"LTFA of this account is installed with other settings folders: its collector is {unit_file}, and this "
                             f"run looks in {paths.user_units_dir()}. Run it as you did then, with the same HOME and XDG_CONFIG_HOME.")


def state() -> str:
    """active, inactive, failed, activating, ...; '' when the service manager does not answer."""
    return systemctl("show", "--property=ActiveState", "--value", UNIT, check=False).strip()


def start(restart: bool = False) -> None:
    """Run now and at every sign-in. Fails when it does not stay up for a moment."""
    systemctl("reset-failed", UNIT, check=False)
    systemctl("enable", UNIT)
    systemctl("restart" if restart else "start", UNIT)
    end = time.monotonic() + 3              # settings that Telegraf cannot use end it at once
    while time.monotonic() < end:
        if state() != "active":
            raise CollectorError("The collector stopped right after its start. To see why: journalctl --user -u ltfa-telegraf")
        time.sleep(0.5)


def stop() -> None:
    if state() != "inactive":               # '': not known, and systemctl then says why
        systemctl("stop", UNIT)


def pause() -> None:
    """Stop until resume(), also after a restart of the PC."""
    systemctl("disable", UNIT)
    stop()


def resume() -> None:
    start()


def paused() -> bool:
    return (paths.user_units_dir() / UNIT).exists() and \
        systemctl("show", "--property=UnitFileState", "--value", UNIT, check=False).strip() == "disabled"


def remove() -> list[str]:
    """Stop the service and delete its files, also when parts are gone. Returns what could not be removed."""
    systemctl("stop", UNIT, check=False)
    systemctl("disable", UNIT, check=False)
    problems = []
    if (now := state()) not in ("inactive", "failed"):
        return [f"{UNIT} is still running" if now else f"the service manager does not answer, so {UNIT} may still be running"]
    for path in (*files(), paths.telegraf_env(), paths.user_units_dir() / "default.target.wants" / UNIT):
        try:
            path.unlink(missing_ok=True)
        except OSError as error:
            problems.append(f"{path} ({error.strerror})")
    shutil.rmtree(secrets_dir(), ignore_errors=True)
    systemctl("daemon-reload", check=False)
    systemctl("reset-failed", UNIT, check=False)
    return problems


# ---------------------------------------------------------------------- this PC's sensors

def hardware() -> tuple[str, str]:
    """The CPU and the graphics card by name, for people to recognise the PC; '' for one that is not known."""
    collect.use_root(test_root())
    try:
        return collect.parts()
    except OSError:
        return "", ""


def _chips() -> set[str]:
    found = set()
    for path in glob.glob(test_root() + "/sys/class/hwmon/hwmon*/name"):
        try:
            found.add(Path(path).read_text(encoding="utf-8", errors="replace").strip())
        except OSError:
            pass
    return found


def _fresh(name: str, seconds: float) -> bool:
    try:
        return time.time() - os.stat(f"{test_root()}/run/{name}").st_mtime <= seconds
    except OSError:
        return False


def _has_energy_counter() -> bool:
    for path in glob.glob(test_root() + "/sys/class/powercap/intel-rapl:*/name"):
        try:
            if Path(path).read_text(encoding="ascii", errors="replace").strip() == "package-0":
                return True
        except OSError:
            pass
    return False


def missing(services: bool) -> list[Missing]:
    """What is not measured on this PC now, and why. services: the part that runs as root is installed."""
    found, chips = [], _chips()

    def add(what: str, unit_name: str, why: str = "", pending: bool = True) -> None:
        if not services:
            found.append(Missing(what, NO_SERVICES))
        elif why:
            found.append(Missing(what, why, pending))
        else:
            found.append(Missing(what, f"the system service gives no values; to see why: journalctl -u {unit_name}", pending))

    if "amdgpu" not in chips:
        found.append(Missing("graphics card", "no AMD graphics card was found, and others are not supported yet"))
    if not _fresh("ltfa-frames/games.json", 10):
        add("frame rates of games", "ltfa-frames")
    if not _has_energy_counter():
        found.append(Missing("CPU power", "this processor has no energy counter that Linux knows"))
    elif not _fresh("ltfa/cpu_package_watts", collect.POWER_MAX_AGE):
        add("CPU power", "ltfa-sensors")
    if not any(BOARD_CHIPS.match(chip) for chip in chips):
        add("motherboard fans, voltages and temperatures", "ltfa-sensors", "no sensor chip that Linux knows was found on the motherboard")
    drives = [os.path.basename(p) for p in glob.glob(test_root() + "/sys/class/nvme/nvme*")]
    if any(not _fresh(f"ltfa/{drive}.json", collect.SMART_MAX_AGE) for drive in drives):
        add("drive health", "ltfa-sensors")
    return found


def wait_for_services(seconds: float = 45, pause: Callable[[float], None] = time.sleep) -> list[Missing]:
    """
    After start(): wait until the part that runs as root has published its first values, which takes it up to 20 seconds.
    Returns what is missing then. A motherboard chip is given 15 seconds, the time its driver may need.
    """
    began = time.monotonic()
    while True:
        found, waited = missing(True), time.monotonic() - began
        open_ = [m for m in found if m.pending and not (m.what.startswith("motherboard") and waited > 15)]
        if not open_ or waited > seconds:
            return found
        pause(1)


def scan(into: Path, program: Path) -> None:
    """Write this PC's readings as a sensor scan, with the same program as the collector's."""
    command = [PYTHON, "-I", str(program / "ltfa/collect.py"), "scan", str(into), *(["--root", test_root()] if test_root() else [])]
    try:
        done = subprocess.run(command, stdin=subprocess.DEVNULL, capture_output=True, text=True, errors="replace", timeout=60)
    except (OSError, subprocess.TimeoutExpired) as error:
        raise CollectorError(f"The sensors could not be read: {type(error).__name__}.") from None
    if done.returncode:
        raise CollectorError("No sensor of this PC could be read. " + " ".join(done.stderr.split())[-300:])


def drop_services(scan_: Path) -> None:
    """Take out of a scan what collect.py reads from the part that runs as root, which is about to be removed: no dashboard shows it then."""
    found = json.loads(scan_.read_text(encoding="utf-8"))
    found["readings"] = [r for r in found["readings"] if r["reading"] not in OF_SERVICES]
    found["processReadings"] = []
    scan_.write_text(json.dumps(found), encoding="utf-8")


# ---------------------------------------------------------------------- the prototype

def prototype() -> Prototype | None:
    """The settings of a prototype's install (linux/ before the package), None when there is none."""
    values = {}
    try:
        for line in paths.telegraf_env().read_text(encoding="utf-8").splitlines():
            name, equals, value = line.strip().partition("=")
            value = value.strip()
            if len(value) > 1 and value[0] == value[-1] and value[0] in "'\"":
                value = re.sub(r"\\(.)", r"\1", value[1:-1]) if value[0] == '"' else value[1:-1]
            if equals and not name.startswith(("#", ";")):
                values[name.strip()] = value
    except (OSError, UnicodeDecodeError):
        return None
    if not values.get("LTFA_INFLUX_URL"):
        return None
    return Prototype(values["LTFA_INFLUX_URL"], values.get("LTFA_INFLUX_DB", ""),
                     Login(values.get("LTFA_INFLUX_USER", ""), values.get("LTFA_INFLUX_PASSWORD", "")))
