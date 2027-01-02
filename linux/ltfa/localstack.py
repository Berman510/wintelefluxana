"""InfluxDB and Grafana on this PC, as services of the signed-in user: no root, nothing system-wide.

InfluxDB keeps a door without a login, its port for backups, and it takes its first administrator from whoever asks first.
So its service runs in a network of its own, where nothing else reaches it, and answers through a socket file only this
user can open. ltfa-influxdb-port passes 127.0.0.1:<port> on to that file, and is not started before the logins exist.

Passwords are files of mode 0600 in <data>/secrets and belong to the data beside them: both stay, or both go.
Before a run changes anything it notes what was there (_remember). A run that fails goes back to that. One that is killed
leaves the note, and the next run goes on from where it stopped, with the same passwords. Once Grafana has run since, that
note is no longer the way back: what people did with it would be lost. For the same reason undo() takes back only what this
process installed, or what a killed run left before Grafana ran. Shortening the history cannot be taken back at all, so it is
the last thing that happens (keep_days).

Going back needs no space, as the disk may be full by then: every file and folder that is to be put back was copied beside its
place before the first change, and is only renamed. What the note says while a run goes on is files that are made, and deleted
to go back (_flag).
"""
import base64
import contextlib
import http.client
import json
import os
import re
import secrets
import shutil
import socket
import subprocess
import tempfile
import time
import urllib.parse
from collections.abc import Callable, Iterator
from dataclasses import dataclass, field, replace
from pathlib import Path

from . import downloads, paths
from . import http as web
from .grafana import DATASOURCE, Grafana
from .influx import Influx, quote_ident, quote_string
from .settings import drafts, keep, kept, problem, put_back

try:
    import fcntl
except ImportError:      # not Linux: only the tests run here
    fcntl = None

__all__ = ["Stack", "StackError", "install", "finish", "undo", "forget", "keep_days", "check_drives", "installed", "files", "written", "versions", "newer",
           "start", "stop", "remove", "free_port", "served_at"]

INFLUXDB, GRAFANA = "ltfa-influxdb.service", "ltfa-grafana.service"
PORT, PORT_PROXY = "ltfa-influxdb-port.socket", "ltfa-influxdb-port.service"
UNITS = (INFLUXDB, PORT, PORT_PROXY, GRAFANA)
ENABLED = (INFLUXDB, PORT, GRAFANA)             # the proxy is started by its socket
STOP_ORDER = (GRAFANA, PORT, PORT_PROXY, INFLUXDB)
INFLUXDB_PORT, GRAFANA_PORT = 8086, 3000
DAYS = 30                                       # of history, as on Windows
DATASOURCE_UID = "wintelefluxana-pc-metrics"    # as on Windows
SERVICE_ACCOUNT = "wintelefluxana"
ADMIN, WRITER, READER = "ltfa_admin", "telegraf", "grafana"     # InfluxDB's accounts
PROXY = "/usr/lib/systemd/systemd-socket-proxyd"
# Each of these starts a process of its own or is not needed; only InfluxDB's is.
UNUSED_PLUGINS = ("cloudwatch", "elasticsearch", "grafana-azure-monitor-datasource", "grafana-postgresql-datasource",
                  "grafana-pyroscope-datasource", "grafana-testdata-datasource", "graphite", "jaeger", "loki", "mssql",
                  "mysql", "opentsdb", "parca", "prometheus", "stackdriver", "tempo", "zipkin")
# What is made in the two data folders. remove() deletes these and nothing else.
DATA_NAMES = {"influxdb": ("meta", "meta.newer", "meta.back", "meta.back.part", "data", "wal", "secrets", "state.json"),
              "grafana": ("data", "data.newer", "data.back", "data.back.part", "plugins", "logs", "provisioning", "secrets", "state.json")}
NO_NETWORK = ("This system cannot give InfluxDB a network of its own, which keeps other programs out of it. The kernel has to "
              "allow user namespaces for that, as SteamOS does.")
# What an upgrade copies first. InfluxDB: the accounts and the list of what is recorded, which itself is too large to copy and
# the same for every 1.x.
COPIED = {"influxdb": "meta", "grafana": "data"}
_undoable = False       # this process did install(undoable=True), and neither finish() nor undo() since


class StackError(Exception):
    """InfluxDB or Grafana could not be set up. The message is for people and holds no secret."""


@dataclass(frozen=True)
class Stack:
    influx_url: str
    influx_user: str                            # reads and writes the database, nothing else
    influx_password: str = field(repr=False)
    database: str
    grafana_url: str                            # on this PC, also when Grafana is shared
    grafana_user: str
    grafana_password: str = field(repr=False)   # the one made here; it may since have been changed in Grafana
    grafana_token: str = field(repr=False)      # of the service account "wintelefluxana", an Admin
    datasource_uid: str
    lan: bool
    days: int | None = None                     # of history that the database keeps now, 0: all; None: not known


# ---------------------------------------------------------------------- public

def install(lan: bool, *, database: str = "pcmetrics", days: int | None = None,
            progress: Callable[[str, int, int], None] | None = None, undoable: bool = False,
            made: Callable[[str], None] = lambda database: None) -> Stack:
    """
    Install, repair or upgrade both and start them; lan shares Grafana, never InfluxDB, with the home network.

    days of history to keep (0: forever): without it a new database keeps 30, and one that is there stays as it is.
    progress gets the program's name, the bytes downloaded and all bytes; made the name of a database as soon as it is made,
    as that stays in any case. When this fails, the services and settings from before are back, and the data and its passwords
    stay for the next run. With undoable the caller calls finish() or undo() later; until then an upgrade can be taken back.
    days then counts for a new database only: for one that is there the caller calls keep_days() when everything else has worked.
    """
    global _undoable
    if not re.fullmatch(r"[A-Za-z0-9_][A-Za-z0-9_.-]{0,63}", database):
        raise StackError("The name of the database may hold letters, digits, '_', '-' and '.' only.")
    if days is not None and days < 0:
        raise StackError("The days of history cannot be negative.")
    with _locked(), _plain_errors():
        _undoable = False
        if _flag("done").exists():                     # never finished: no longer to be taken back once this run has started
            _drop_note()
        _check_folders()
        _check_system()
        pins = downloads.pins()
        for name in DATA_NAMES:
            _check_data(name, pins[name].version)
        programs = {name: downloads.fetch(name, paths.tools_dir(), _for(progress, name)) / pins[name].executable
                    for name in DATA_NAMES}
        unfinished = _remember()
        try:
            with _plain_errors():
                stack = _build(programs, pins, lan, database, days, unfinished, made)
                if days is not None and not undoable:
                    _keep_days(database, days)         # the last thing that can fail
                    stack = replace(stack, days=days)
                if undoable:
                    _write(_flag("done"), "")
        except BaseException as error:                 # Ctrl+C as well
            try:
                newer = _go_back()
            except Exception as second:
                raise StackError(f"{error} Going back to the previous state failed too: {second} Run this again.") from error
            if newer and isinstance(error, StackError):
                places = ", ".join(map(str, newer))
                raise StackError(f"{error}\nWhat the newer version had made of its data is kept in {places}.") from error
            raise
        if undoable:
            _undoable = True
        else:
            _forget()
        return stack


def finish() -> None:
    """After install(undoable=True): keep the result, and delete the previous programs and the copies for going back."""
    global _undoable
    with _locked(), _plain_errors():
        _undoable = False
        _forget()


def undo() -> list[Path]:
    """
    After install(undoable=True) in this process, or one that was killed before its Grafana ran: back to the services, settings and
    programs from before. Recorded data stays. Returns where data of a newer version is kept. Does nothing after an install of an
    earlier process that got further, as people may have used the servers since.
    """
    global _undoable
    if not _undoable and not _undo_file().exists():    # before the lock, a new file, for which a full disk has no room
        return []
    with _locked(), _plain_errors():
        if not _undoable and (not _read_note() or _flag("done").exists() or _flag("came-up").exists() or _grafana_up() is not None):
            return []
        _stop(*STOP_ORDER)                             # without an answer of the service manager nothing is changed
        _flag("done").unlink(missing_ok=True)          # cut off from here on, it is a run to be finished, like any other
        _undoable = False
        return _go_back()


def forget() -> None:
    """What is here now is right: an install of an earlier process is not to be taken back any more. All programs stay."""
    with _locked(), _plain_errors():
        _drop_note()


def files() -> list[Path]:
    """The settings files and units that an install writes."""
    return [paths.influxdb_conf(), paths.grafana_conf(), _datasource_file(), *(paths.user_units_dir() / unit for unit in UNITS)]


def written() -> list[Path]:
    """Every file that is written beside itself first, without those in folders that are deleted as a whole."""
    passwords = {"influxdb": (ADMIN, WRITER, READER), "grafana": ("admin-password", "secret-key", "token")}
    return [*_noted(), *(kept(path, NOTED) for path in _noted()), *(_data(name) / "secrets" / one for name, names in passwords.items() for one in names)]


def versions() -> dict[str, str]:
    """Of InfluxDB and Grafana, as their data here is used by now: an older one cannot be relied on to read it."""
    return {name: str(_read_state(name).get("version") or "") for name in DATA_NAMES}


def newer() -> list[Path]:
    """Where data of newer versions is kept that an older one cannot use."""
    return [place for name in DATA_NAMES for place in sorted(_newer(name).glob("*"))]


def keep_days(database: str, days: int) -> Callable[[], None]:
    """
    Change how many days of history a local database keeps (0: all), and return what puts the old length back. InfluxDB deletes
    what is older for good within the hour: so this comes after everything else that can fail.
    """
    with _locked(), _plain_errors():
        return _keep_days(database, days)


def installed() -> bool:
    return any((paths.user_units_dir() / unit).exists() for unit in (INFLUXDB, GRAFANA))


def start() -> None:
    """Start both, also after they crashed too often. Returns before they answer."""
    if not installed():
        raise StackError("InfluxDB and Grafana are not installed on this PC.")
    _systemctl("reset-failed", *UNITS, check=False)
    _systemctl("start", *ENABLED)


def stop() -> None:
    """Stop both until start() or the next sign-in."""
    _stop(*STOP_ORDER)


def remove(data: bool) -> None:
    """
    Remove the services, settings and programs, and with data also what was recorded and its passwords.

    Goes on when a part is gone already, and says at the end what could not be removed.
    """
    if data:
        check_drives()
    with _locked():
        try:
            _systemctl("show", "--property=Version")    # without an answer nobody can tell what runs
        except StackError as error:
            raise StackError(f"{error} Nothing was deleted.") from None
        for unit in STOP_ORDER:                     # one by one: an unknown unit would end the whole command
            _systemctl("stop", unit, check=False)
            _systemctl("disable", unit, check=False)
        running = [unit for unit in UNITS if _state(unit) not in ("inactive", "failed")]      # "" : not known
        if running:
            raise StackError(f"Still running, so nothing was deleted: {', '.join(running)}. Run this again.")
        problems: list[str] = []
        for unit in UNITS:
            _delete(paths.user_units_dir() / unit, problems)
            for target in ("default.target.wants", "sockets.target.wants"):      # left when systemctl did not answer
                _delete(paths.user_units_dir() / target / unit, problems)
        _systemctl("daemon-reload", check=False)
        _systemctl("reset-failed", *UNITS, check=False)
        _drop_note()
        for path in (paths.influxdb_conf(), paths.grafana_conf(), _undo_dir(), *_programs()):
            _delete(path, problems)
        if data:
            for name, names in DATA_NAMES.items():
                folder = _data(name)
                for entry in names:
                    _delete(folder / entry, problems)
                with contextlib.suppress(OSError):       # not empty: it holds something that is not ours
                    real = folder.resolve()              # the folder may be a link, to an SD card for instance
                    real.rmdir()
                    if folder.is_symlink():
                        folder.unlink()
        if problems:
            raise StackError("Could not remove everything: " + "; ".join(problems))


def check_drives() -> None:
    """Whether recorded data could be deleted: a folder on a drive that is not connected would stay, with its passwords."""
    for name in DATA_NAMES:
        if _data(name).is_symlink() and not _data(name).exists():
            raise StackError(f"What was recorded is in {os.readlink(_data(name))}, which is not there now. Connect the drive and run this "
                             f"again, or delete {_data(name)} to leave it on the drive. Nothing was deleted.")


def served_at(url: str) -> str:
    """'InfluxDB' or 'Grafana' when this address leads to that one of the two on this PC, however it is written, else ''. What counts is the
    port, and that the name or address is one of this PC's own."""
    parts = urllib.parse.urlsplit(web.address(url))
    if not installed() or not parts.port:
        return ""
    name = next((name for name in DATA_NAMES if _read_state(name).get("port") == parts.port), "")
    return {"influxdb": "InfluxDB", "grafana": "Grafana"}[name] if name and _is_here(parts.hostname) else ""


def _is_here(host: str) -> bool:
    """Whether a name or address is this PC's own: a socket can be bound to no other."""
    try:
        found = socket.getaddrinfo(host, 0, type=socket.SOCK_STREAM)
    except (OSError, UnicodeError):
        return False                                # nobody knows it: the check of the servers says so
    for family, kind, protocol, _, place in found:
        with contextlib.suppress(OSError), socket.socket(family, kind, protocol) as one:
            one.bind((place[0], 0, *place[2:]))
            return True
    return False


def free_port(first: int, preferred: int = 0) -> int:
    """preferred when nothing listens there, else the first such port from first on."""
    taken = set(_listeners().values())
    for port in ([preferred] if preferred else []) + list(range(first, first + 100)):
        if port not in taken:
            return port
    raise StackError(f"The ports {first} to {first + 99} are all in use.")


# ---------------------------------------------------------------------- the steps of install

def _build(programs: dict[str, Path], pins: dict[str, downloads.Pin], lan: bool, database: str, days: int | None,
           unfinished: bool, made: Callable[[str], None]) -> Stack:
    paths.private_dir(paths.config_dir())
    influx, login = _data("influxdb"), {}
    _prepare("influxdb", pins["influxdb"].version)
    for user in (ADMIN, WRITER, READER):
        login[user] = _secret(influx, user)
    port = _own_port("influxdb", PORT, INFLUXDB_PORT)
    changed = _write(paths.influxdb_conf(), _influxdb_conf(influx))
    changed |= _write_unit(INFLUXDB, _influxdb_unit(programs["influxdb"]))
    port_changed = _write_unit(PORT, _port_unit(port))
    port_changed |= _write_unit(PORT_PROXY, _proxy_unit())
    _systemctl("daemon-reload")
    if changed or unfinished or _state(INFLUXDB) != "active":
        _restart(INFLUXDB)
    _wait_influxdb()
    if not _apart(_main_pid(INFLUXDB)):
        raise StackError(NO_NETWORK)
    _first_admin(login[ADMIN])
    if port_changed or unfinished or _state(PORT) != "active":
        _systemctl("stop", PORT, PORT_PROXY)
        _systemctl("reset-failed", PORT, PORT_PROXY, check=False)
        try:
            _systemctl("start", PORT)
        except StackError:
            raise StackError(f"Another program took port {port} just now. Run this again to use the next free one.") from None
    influx_url = f"http://127.0.0.1:{port}"
    admin = Influx(influx_url, ADMIN, login[ADMIN])
    _database(admin, database, days, login, made)
    kept = _days(_policy(admin, database))
    Influx(influx_url, WRITER, login[WRITER]).query(database, "SHOW MEASUREMENTS LIMIT 1")

    grafana = _data("grafana")
    _prepare("grafana", pins["grafana"].version)
    password = _secret(grafana, "admin-password")
    _secret(grafana, "secret-key")
    port = _own_port("grafana", GRAFANA, GRAFANA_PORT, everywhere=lan)
    for folder in ("datasources", "dashboards", "plugins", "alerting"):
        paths.private_dir(grafana / "provisioning" / folder)
    changed = _write(_datasource_file(), _datasource(influx_url, database))
    changed |= _write(paths.grafana_conf(), _grafana_ini(grafana, port, lan))
    changed |= _write_unit(GRAFANA, _grafana_unit(programs["grafana"]))
    _systemctl("daemon-reload")
    if changed or unfinished or _state(GRAFANA) != "active":
        _restart(GRAFANA)
    # Asked for its health, and given a password, only when it is ours that listens there. The first start takes long: it
    # makes its database, and an upgrade changes it.
    grafana_url = f"http://127.0.0.1:{port}"
    try:
        _wait("Grafana", GRAFANA, 300, lambda: port in _listening(_main_pid(GRAFANA)) and _healthy(grafana_url))
    except StackError as error:
        if not _others_listen(port, GRAFANA):
            raise
        raise StackError(f"{error}\nAnother program listens on port {port} too. Run this again.") from None
    _write(_flag("came-up"), "")        # from here on people may use it, also when this run is killed
    token = _grafana_token(grafana_url, grafana, password)
    _check_datasource(grafana_url, token)
    _systemctl("enable", *ENABLED)
    return Stack(influx_url, WRITER, login[WRITER], database, grafana_url, "admin", password, token, DATASOURCE_UID, lan, kept)


def _prepare(name: str, version: str) -> None:
    """The data folder, ready for this version. Data of an older one is copied first, while nothing writes it."""
    folder = paths.private_dir(_data(name))
    paths.private_dir(folder / "secrets")
    state = _read_state(name)
    if _has_data(name) and state.get("version") != version:
        _stop(*((GRAFANA,) if name == "grafana" else (PORT, PORT_PROXY, INFLUXDB)))
        if not _backup(name).exists():  # there is one from a killed run: that is from before the upgrade, this is not
            paths.private_dir(_newer(name))
            _copy(folder / COPIED[name], _backup(name))
    _save_state(name, version=version)


def _own_port(name: str, unit: str, first: int, everywhere: bool = False) -> int:
    """The port it had, unless another program has it now. everywhere: it is to listen on every address of this PC."""
    had = _read_state(name).get("port") or 0
    # One of ours in use is not taken. To listen on every address, though, no other program may have the port at any of them.
    if not (had and _state(unit) == "active" and not (everywhere and _others_listen(had, unit))):
        had = free_port(first, had)
    _save_state(name, port=had)
    return had


def _first_admin(password: str) -> None:
    """Sign in as InfluxDB's administrator; on a new InfluxDB make that account, which it allows only as the very first."""
    status, answer = _ask_influxdb("/query", "SHOW USERS", (ADMIN, password))
    if status == 200:
        return
    made, _ = _ask_influxdb("/query", f"CREATE USER {quote_ident(ADMIN)} WITH PASSWORD {quote_string(password)} "
                                      "WITH ALL PRIVILEGES")
    if made == 200:
        status, answer = _ask_influxdb("/query", "SHOW USERS", (ADMIN, password))
        with contextlib.suppress(LookupError, TypeError):
            if status == 200 and answer["results"][0]["series"][0]["values"] == [[ADMIN, True]]:
                return
    raise StackError(f"InfluxDB does not accept the password in {_data('influxdb') / 'secrets' / ADMIN}. Put the right file back "
                     "from a backup, or remove the local servers with their data and install them again.")


def _database(admin: Influx, database: str, days: int | None, login: dict[str, str], made: Callable[[str], None]) -> None:
    """The database and the accounts' rights on it. One that is there keeps its history as it is."""
    if database not in admin.databases():
        _save_state("influxdb", making=database)
        admin.create_database(database, DAYS if days is None else days)
        made(database)
    if _read_state("influxdb").get("making") == database:      # made now, or by a killed run that left its history unset
        _set_history(admin, database, *_history(DAYS if days is None else days))
    admin.create_user(WRITER, login[WRITER], database, "all", reset=True)
    if admin.create_user(READER, login[READER], database, "read", reset=True).right != "read":
        admin.query("", f"REVOKE ALL ON {quote_ident(database)} FROM {quote_ident(READER)}")
        admin.query("", f"GRANT READ ON {quote_ident(database)} TO {quote_ident(READER)}")
    _save_state("influxdb", making="")


def _history(days: int) -> tuple[str, str]:
    """How long data is kept, and how much of it is in one file group, which is deleted as a whole."""
    return (f"{days}d", "1d") if days else ("INF", "7d")


def _set_history(admin: Influx, database: str, duration: str, group: str) -> None:
    admin.query("", f'ALTER RETENTION POLICY "autogen" ON {quote_ident(database)} DURATION {duration} SHARD DURATION {group} DEFAULT')


def _policy(admin: Influx, database: str) -> dict | None:
    return next((row for row in admin.query("", f"SHOW RETENTION POLICIES ON {quote_ident(database)}") if row.get("name") == "autogen"), None)


def _days(policy: dict | None) -> int | None:
    """The days that it keeps, 0: all. None when somebody set something else than whole days."""
    hours = re.fullmatch(r"(?:(\d+)h0m)?0s", str(policy["duration"])) if policy else None
    return None if not hours or int(hours[1] or 0) % 24 else int(hours[1] or 0) // 24


def _keep_days(database: str, days: int) -> Callable[[], None]:
    url = f"http://127.0.0.1:{_read_state('influxdb').get('port')}"
    admin = Influx(url, ADMIN, _read_secret(_data("influxdb") / "secrets" / ADMIN))
    was = _policy(admin, database)
    if not was:
        raise StackError(f"The database {database} has no retention policy 'autogen', so its days of history cannot be changed.")
    if _days(was) == days:
        return lambda: None

    def back() -> None:
        with _plain_errors():
            _set_history(admin, database, "INF" if was["duration"] == "0s" else was["duration"], was["shardGroupDuration"])
    try:
        _set_history(admin, database, *_history(days))
    except BaseException:
        with contextlib.suppress(StackError):          # the answer may be lost, and not the request
            back()
        raise
    return back


def _grafana_token(url: str, folder: Path, password: str) -> str:
    """The token of our own account, which goes on working when the administrator's password is changed in Grafana."""
    token = _read_secret(folder / "secrets/token")
    if token and _accepted(Grafana(url, token)):
        return token
    if not _accepted(Grafana(url, user="admin", password=password)):
        raise StackError(f"Grafana does not accept the password of 'admin' in {folder / 'secrets/admin-password'}. If it was "
                         "changed in Grafana, write the current one in that file. Then wait five minutes, as Grafana refuses "
                         "every password after too many wrong ones, and run this again.")
    token = _new_token(url, password)
    _write(folder / "secrets/token", token)
    return token


def _accepted(client: Grafana) -> bool:
    try:
        client.health()
    except web.ClientError as error:
        if error.status in (401, 403):
            return False
        raise
    return True


def _new_token(url: str, password: str) -> str:
    def call(method: str, path: str, body: dict | None = None) -> object:
        response = web.send(method, url + path, "Grafana", body=None if body is None else json.dumps(body).encode(), headers={
            "Authorization": "Basic " + base64.b64encode(f"admin:{password}".encode()).decode(),
            "Content-Type": "application/json", "Accept": "application/json"})
        if response.status >= 300:
            raise StackError(f"Grafana did not make the account of LTFA ({response.status}). "
                             + web.server_message(response, (password,)))
        return response.json()

    found = call("GET", f"/api/serviceaccounts/search?perpage=100&query={SERVICE_ACCOUNT}")
    account = next((a for a in found.get("serviceAccounts") or [] if a.get("name") == SERVICE_ACCOUNT), None)
    if account is None:
        account = call("POST", "/api/serviceaccounts", {"name": SERVICE_ACCOUNT, "role": "Admin"})
    tokens = f"/api/serviceaccounts/{int(account['id'])}/tokens"
    for old in call("GET", tokens) or []:          # of a killed run, or refused: nobody has them
        call("DELETE", f"{tokens}/{int(old['id'])}")
    return str(call("POST", tokens, {"name": "ltfa-" + secrets.token_hex(4)})["key"])


def _check_datasource(url: str, token: str) -> None:
    """Grafana reads InfluxDB with the read-only account."""
    answer = web.send("GET", f"{url}/api/datasources/uid/{DATASOURCE_UID}/health", "Grafana",
                      headers={"Authorization": f"Bearer {token}", "Accept": "application/json"}, timeout=60)
    data = answer.json()
    if answer.status != 200 or not isinstance(data, dict) or data.get("status") != "OK":
        raise StackError(f"Grafana cannot read the local InfluxDB ({answer.status}). {web.server_message(answer)}".strip())


# ---------------------------------------------------------------------- settings files and units

def _influxdb_conf(data: Path) -> str:
    return f'''# Written by LTFA; changes are lost at the next setup. As in the Windows edition, tuned for little load on a gaming PC.
reporting-disabled = true
# Backups need no login, so this port is in the service's own network, where nothing reaches it.
bind-address = "127.0.0.1:0"

[meta]
  dir = "{data / 'meta'}"

[data]
  dir = "{data / 'data'}"
  wal-dir = "{data / 'wal'}"
  index-version = "tsi1"
  cache-max-memory-size = "256m"
  cache-snapshot-memory-size = "25m"
  query-log-enabled = false

[retention]
  enabled = true
  check-interval = "1h"

[monitor]
  store-enabled = false

[continuous_queries]
  enabled = false

[http]
  enabled = true
  # Used through the socket file only; ltfa-influxdb-port.socket holds the port of this PC.
  bind-address = "127.0.0.1:0"
  unix-socket-enabled = true
  unix-socket-permissions = "0600"
  bind-socket = "{_socket_file()}"
  auth-enabled = true
  pprof-enabled = false
  log-enabled = false
  flux-enabled = false

[logging]
  level = "warn"
'''


def _grafana_ini(data: Path, port: int, lan: bool) -> str:
    return f'''; Written by LTFA; changes are lost at the next setup.
[paths]
data = """{data / 'data'}"""
logs = """{data / 'logs'}"""
plugins = """{data / 'plugins'}"""
provisioning = """{data / 'provisioning'}"""

[server]
; 0.0.0.0: shared with the home network.
http_addr = {'0.0.0.0' if lan else '127.0.0.1'}
http_port = {port}

[security]
admin_user = admin
admin_password = """$__file{{{data / 'secrets' / 'admin-password'}}}"""
secret_key = """$__file{{{data / 'secrets' / 'secret-key'}}}"""
disable_gravatar = true

[users]
allow_sign_up = false

[auth.anonymous]
enabled = false

[analytics]
reporting_enabled = false
check_for_updates = false
check_for_plugin_updates = false
feedback_links_enabled = false

[news]
news_feed_enabled = false

[snapshots]
external_enabled = false

[log]
mode = console
level = warn

[plugins]
preinstall_disabled = true
plugin_admin_enabled = false
public_key_retrieval_disabled = true
disable_plugins = {','.join(UNUSED_PLUGINS)}
'''


def _datasource(influx_url: str, database: str) -> str:
    reader = _data("influxdb") / "secrets" / READER
    return f'''# Written by LTFA: the local InfluxDB, read with an account that cannot change data.
apiVersion: 1
datasources:
  - name: {DATASOURCE}
    uid: {DATASOURCE_UID}
    type: influxdb
    access: proxy
    url: {influx_url}
    isDefault: true
    editable: true
    user: {READER}
    jsonData:
      dbName: {json.dumps(database)}
      httpMode: GET
      version: InfluxQL
    secureJsonData:
      password: {json.dumps(f"$__file{{{reader}}}", ensure_ascii=False)}
'''


def _service(name: str, program: Path, arguments: str, memory: int) -> str:
    # env -i: no variable of the session (INFLUXDB_..., GF_...) changes a setting of these servers.
    # The runtime folder is emptied at every stop; Grafana would leave a folder in /tmp at each start.
    # Killed before the game when memory runs out. No core dump, which would hold passwords.
    # No IPv6: a shared Grafana would also listen on the PC's IPv6 addresses, which can be reachable from the internet.
    return f'''ExecStart=/usr/bin/env -i "HOME={_data(name)}" "TMPDIR={_runtime_dir() / f'ltfa-{name}'}" PATH=/usr/bin:/bin GOMEMLIMIT={memory}MiB "{program}" {arguments}
Restart=on-failure
RestartSec=10
TimeoutStopSec=10
KillMode=mixed
Nice=10
OOMScoreAdjust=500
MemoryHigh={memory * 3 // 2}M
MemoryMax={memory * 2}M
LimitCORE=0
LimitNOFILE=65536
UMask=0077
NoNewPrivileges=yes
RestrictAddressFamilies=AF_UNIX AF_INET AF_NETLINK
RuntimeDirectory=ltfa-{name}
RuntimeDirectoryMode=0700
'''


def _influxdb_unit(program: Path) -> str:
    return f'''[Unit]
Description=LTFA recorded data (InfluxDB)
Before=ltfa-grafana.service ltfa-telegraf.service
StartLimitIntervalSec=10min
StartLimitBurst=5

[Service]
{_service("influxdb", program, f'-config "{paths.influxdb_conf()}"', 384)}PrivateNetwork=yes

[Install]
WantedBy=default.target
'''


def _port_unit(port: int) -> str:
    return f'''[Unit]
Description=LTFA port of InfluxDB on this PC only
Before=ltfa-grafana.service ltfa-telegraf.service

[Socket]
ListenStream=127.0.0.1:{port}

[Install]
WantedBy=sockets.target
'''


def _proxy_unit() -> str:
    return f'''[Unit]
Description=LTFA port of InfluxDB: passes connections on
Wants=ltfa-influxdb.service
After=ltfa-influxdb.service

[Service]
ExecStart={PROXY} "{_socket_file()}"
TimeoutStopSec=5
MemoryMax=64M
LimitCORE=0
NoNewPrivileges=yes
'''


def _grafana_unit(program: Path) -> str:
    arguments = f'server --homepath "{program.parent.parent}" --config "{paths.grafana_conf()}"'
    return f'''[Unit]
Description=LTFA dashboards (Grafana)
After=ltfa-influxdb.service
Before=ltfa-telegraf.service
StartLimitIntervalSec=10min
StartLimitBurst=5

[Service]
{_service("grafana", program, arguments, 384)}
[Install]
WantedBy=default.target
'''


# ---------------------------------------------------------------------- data folders

def _data(name: str) -> Path:
    return {"influxdb": paths.influxdb_data_dir, "grafana": paths.grafana_data_dir}[name]()


def _datasource_file() -> Path:
    return _data("grafana") / "provisioning/datasources/ltfa.yaml"


def _has_data(name: str) -> bool:
    kept = ("meta", "data", "wal") if name == "influxdb" else ("data/grafana.db",)
    return any(os.path.lexists(_data(name) / entry) for entry in kept)


def _check_system() -> None:
    """Before a download: a service manager of this user, and services that can have a network of their own."""
    _systemctl("show", "--property=Version")
    if not os.path.exists(PROXY):
        raise StackError(f"This system has no {PROXY}, which the local InfluxDB needs.")
    # Where it cannot, systemd starts the service in everyone's network and only logs that. So this asks for the same.
    try:
        allowed = not subprocess.run(["unshare", "--user", "--map-root-user", "--net", "true"], capture_output=True,
                                     timeout=30).returncode
    except (OSError, subprocess.TimeoutExpired):
        allowed = False
    if not allowed:
        raise StackError(NO_NETWORK)


def _apart(pid: int) -> bool:
    """Whether this process has a network of its own."""
    return os.readlink(f"/proc/{pid}/ns/net") != os.readlink("/proc/self/ns/net")


def _check_folders() -> None:
    """These paths go into settings files and units, each with its own special characters; the rare ones are refused."""
    for folder in (paths.data_dir(), paths.config_dir(), _runtime_dir()):
        if re.search(r'["\\$%`{}=\x00-\x1f\x7f]', str(folder)):      # '=': env would take the program's path for a variable
            raise StackError(f"The folder {str(folder)!r} has a character in its name that InfluxDB and Grafana cannot use here.")


def _check_data(name: str, version: str) -> None:
    """Data that is there is used only when it is ours and not from a newer version."""
    folder, title = _data(name), {"influxdb": "InfluxDB", "grafana": "Grafana"}[name]
    if folder.is_symlink() and not folder.exists():
        raise StackError(f"{folder} leads to a folder that is not there now. Is the drive connected? Nothing was changed.")
    if not _has_data(name):
        return
    found = _read_state(name).get("version")
    needed = (ADMIN,) if name == "influxdb" else ("secret-key",)
    missing = [str(folder / "secrets" / s) for s in needed if not _read_secret(folder / "secrets" / s)]
    if not found or missing:
        raise StackError(f"{folder} holds data of {title}, but {missing[0] if missing else folder / 'state.json'} is missing. "
                         "Nothing was changed. Put that file back from a backup, or move the folder away to start anew.")
    if _number(found) > _number(version):
        raise StackError(f"The data in {folder} is from {title} {found}, which is newer than {version}. Nothing was changed. "
                         "Install a newer LTFA.")


def _number(version: str) -> tuple[int, ...]:
    return tuple(int(part) for part in re.findall(r"\d+", version)[:3])


def _read_state(name: str) -> dict:
    try:
        state = json.loads((_data(name) / "state.json").read_text(encoding="utf-8"))
    except (FileNotFoundError, ValueError):
        return {}
    return state if isinstance(state, dict) else {}


def _save_state(name: str, **values: object) -> None:
    _write(_data(name) / "state.json", json.dumps({**_read_state(name), **values}))


def _read_secret(path: Path) -> str:
    try:
        return path.read_text(encoding="utf-8").strip()
    except FileNotFoundError:
        return ""


def _secret(folder: Path, name: str) -> str:
    """The password of this name, made the first time and on the disk before anything uses it."""
    path = folder / "secrets" / name
    value = _read_secret(path)
    if value:
        path.chmod(0o600)
    else:
        value = secrets.token_urlsafe(24)
        _write(path, value)
    return value


def _write(path: Path, text: str) -> bool:
    """Replace a file as a whole, mode 0600. False when it is like that already."""
    try:
        if path.read_text(encoding="utf-8") == text:
            return False
    except FileNotFoundError:
        pass
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    handle, temporary = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent)      # mode 0600
    try:
        with open(handle, "w", encoding="utf-8", newline="\n") as file:
            file.write(text)
            file.flush()
            os.fsync(file.fileno())
        os.replace(temporary, path)
    except BaseException:
        with contextlib.suppress(OSError):
            os.unlink(temporary)
        raise
    return True


def _write_unit(unit: str, text: str) -> bool:
    return _write(paths.user_units_dir() / unit, text)


def _copy(source: Path, target: Path) -> None:
    """Copy a folder so that target is there only when it is complete."""
    part = target.with_name(target.name + ".part")
    shutil.rmtree(part, ignore_errors=True)
    shutil.copytree(source, part)
    shutil.rmtree(target, ignore_errors=True)
    os.replace(part, target)


def _delete(path: Path, problems: list[str]) -> None:
    try:
        if path.is_dir() and not path.is_symlink():
            shutil.rmtree(path)
        else:
            path.unlink(missing_ok=True)
    except OSError as error:
        problems.append(f"{path} ({error.strerror})")


def _programs() -> list[Path]:
    tools = paths.tools_dir()
    return [path for name in DATA_NAMES for pattern in (f"{name}-*", f".{name}.*") for path in tools.glob(pattern)]


# ---------------------------------------------------------------------- the way back

NOTED = "servers"       # in the names of the copies of files


def _undo_dir() -> Path:
    return paths.data_dir() / "localstack-undo"


def _undo_file() -> Path:
    return _undo_dir() / "before.json"


def _flag(name: str) -> Path:
    """There when it is so. done: the install returned, and its caller has not decided yet. came-up: Grafana ran."""
    return _undo_dir() / name


def _backup(name: str) -> Path:
    """The copy of a program's data from before an upgrade, beside it."""
    return _data(name) / f"{COPIED[name]}.back"


def _newer(name: str) -> Path:
    """The folder for what a newer version made of its data."""
    return _data(name) / f"{COPIED[name]}.newer"


def _noted() -> list[Path]:
    return [*files(), *(_data(name) / "state.json" for name in DATA_NAMES)]


def _read_note() -> dict:
    try:
        return json.loads(_undo_file().read_text(encoding="utf-8"))
    except FileNotFoundError:
        return {}


def _drop_note() -> None:
    """Delete the note with its copies. The note first: a copy without one is not taken for anything, and a note without its flags is."""
    with contextlib.suppress(OSError):
        _undo_file().unlink()
    shutil.rmtree(_undo_dir(), ignore_errors=True)
    for name in DATA_NAMES:
        for copy in (_backup(name), _backup(name).with_name(_backup(name).name + ".part")):
            shutil.rmtree(copy, ignore_errors=True)
        with contextlib.suppress(OSError):      # not empty, or not there
            _newer(name).rmdir()
    for path in _noted():
        with contextlib.suppress(OSError):
            kept(path, NOTED).unlink()


def _remember() -> bool:
    """
    Note what is there now, before the first change. True when a killed run was here.

    The note of a killed run is older than this and stays, to be finished from. Unless its Grafana came up, or one runs now:
    people may have used it since, and going back past that would lose their work. Then what is here now is noted instead.
    """
    note = _read_note()
    killed = bool(note) and not _flag("done").exists()
    ran = []
    if killed:
        version = _grafana_up()
        if version is None and not _flag("came-up").exists():
            return True
        if version:                             # killed between noting a new version and starting it: the old one runs
            _save_state("grafana", version=version)
        ran = note["running"]
    _drop_note()                                # a copy left here would pass for one of this run
    running = [unit for unit in ENABLED if unit in ran or _state(unit) == "active"]
    try:
        was = {str(f): keep(f, NOTED) for f in _noted()}
        paths.private_dir(_undo_dir())
        _write(_undo_file(), json.dumps({"files": was, "running": running}))
    except BaseException:                       # nothing is changed yet
        _drop_note()
        raise
    return killed


def _go_back() -> list[Path]:
    """Back to what the note holds. The places where data of a newer version is kept."""
    before = _read_note()
    units = {str(paths.user_units_dir() / unit): unit for unit in UNITS}
    _stop(*STOP_ORDER)
    _flag("came-up").unlink(missing_ok=True)   # until this is done, the note is the way back
    new = [units[name] for name, was in before["files"].items() if name in units and was is None]
    if new:
        _systemctl("disable", *new, check=False)
    newer = [_restore("grafana")]              # an older Grafana does not work with the database of a newer one
    for name, was in before["files"].items():
        path = Path(name)
        if was is not None or path.name != "state.json":        # a new one stays with the data, which stays too
            put_back(path, was, NOTED)
    _systemctl("daemon-reload")
    _systemctl("reset-failed", *UNITS, check=False)
    if before["running"]:
        _systemctl("start", *before["running"])
    if INFLUXDB in before["running"] and _backup("influxdb").exists():
        try:
            _wait_influxdb()
        except StackError:                     # only then: the copy does not know what was recorded since
            _systemctl("stop", INFLUXDB)
            newer.append(_restore("influxdb"))
            _systemctl("reset-failed", *UNITS, check=False)
            _systemctl("start", INFLUXDB, PORT)
            _wait_influxdb()
    _drop_note()
    return [place for place in newer if place]


def _restore(name: str) -> Path | None:
    """The copy made before an upgrade, in place of what the newer version made of it. That is kept beside it: where."""
    if not _backup(name).exists():
        return None
    target, number = _data(name) / COPIED[name], 1
    while (_newer(name) / str(number)).exists():        # one folder for each time, so that none is overwritten
        number += 1
    if target.exists():
        os.replace(target, _newer(name) / str(number))
    else:                                               # cut off between these two lines
        number -= 1
    os.replace(_backup(name), target)
    return _newer(name) / str(number) if number else None


def _forget() -> None:
    _drop_note()
    used = {f"{name}-{pin.version}" for name, pin in downloads.pins().items()}
    for path in _programs():
        if path.name not in used and not path.name.startswith("."):
            shutil.rmtree(path, ignore_errors=True)


# ---------------------------------------------------------------------- systemd, processes and ports

def _runtime_dir() -> Path:
    return Path(os.environ.get("XDG_RUNTIME_DIR") or f"/run/user/{getattr(os, 'getuid', int)()}")


def _socket_file() -> Path:
    return _runtime_dir() / "ltfa-influxdb/http.sock"


def _systemctl(*arguments: str, check: bool = True) -> str:
    try:
        done = subprocess.run(["systemctl", "--user", *arguments], stdin=subprocess.DEVNULL, capture_output=True, text=True,
                              encoding="utf-8", errors="replace", timeout=90, env={**os.environ, "LC_ALL": "C"})
    except (OSError, subprocess.TimeoutExpired) as error:
        if not check:
            return ""
        raise StackError(f"The service manager did not answer: {type(error).__name__}.") from None
    if done.returncode and check:
        said = " ".join(done.stderr.split())[:300]
        if "connect to" in said and "bus" in said:
            raise StackError("The service manager of your account does not answer. Run this signed in on the PC as yourself, "
                             "without sudo.")
        raise StackError(f"systemctl --user {arguments[0]} failed: {said or done.returncode}")
    return done.stdout


def _property(unit: str, name: str) -> str:
    # Checked: a service manager that does not answer must not pass for a service that does not run.
    return _systemctl("show", f"--property={name}", "--value", unit).strip()


def _state(unit: str) -> str:
    return _property(unit, "ActiveState")


def _main_pid(unit: str) -> int:
    return int(_property(unit, "MainPID") or 0)


def _stop(*units: str) -> None:
    running = [unit for unit in units if _state(unit) != "inactive"]
    if running:
        _systemctl("stop", *running)


def _restart(unit: str) -> None:
    _systemctl("reset-failed", unit, check=False)        # it may have used up its restarts
    _systemctl("restart", unit)


def _wait(title: str, unit: str, seconds: int, answers: Callable[[], bool]) -> None:
    end = time.monotonic() + seconds
    while True:
        with contextlib.suppress(OSError, http.client.HTTPException):
            if answers():
                return
        late = time.monotonic() > end
        if late or _state(unit) != "active":
            raise StackError(f"{title} {f'did not answer within {seconds} seconds' if late else 'stopped right after its start'}. "
                             f"To see why: journalctl --user -u {unit.removesuffix('.service')}")
        time.sleep(0.25)


def _wait_influxdb() -> None:
    _wait("InfluxDB", INFLUXDB, 120, lambda: _ask_influxdb("/ping")[0] == 204)


def _healthy(url: str) -> bool:
    try:
        return web.send("GET", url + "/api/health", "Grafana", timeout=5).status == 200
    except web.ClientError:
        return False


def _grafana_up() -> str | None:
    """The version of our Grafana when it runs and answers now, "" when it does not say which; else None."""
    if _state(GRAFANA) != "active":
        return None
    for port in _listening(_main_pid(GRAFANA)):
        with contextlib.suppress(web.ClientError):
            answer = web.send("GET", f"http://127.0.0.1:{port}/api/health", "Grafana", timeout=5)
            if answer.status == 200:
                data = answer.json()
                return str(data.get("version", "")) if isinstance(data, dict) else ""
    return None


class _SocketFile(http.client.HTTPConnection):
    def connect(self) -> None:
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(self.timeout)
        self.sock.connect(str(_socket_file()))


def _ask_influxdb(path: str, statement: str = "", login: tuple[str, str] | None = None) -> tuple[int, dict]:
    """One request through InfluxDB's socket file."""
    headers = {"Content-Type": "application/x-www-form-urlencoded"}
    if login:
        headers["Authorization"] = "Basic " + base64.b64encode(":".join(login).encode()).decode()
    connection = _SocketFile("localhost", timeout=30)
    try:
        connection.request("POST" if statement else "GET", path, urllib.parse.urlencode({"q": statement}) if statement else None,
                           headers)
        answer = connection.getresponse()
        body = answer.read()
        return answer.status, json.loads(body) if body else {}
    finally:
        connection.close()


def _listeners(ipv4: bool = False) -> dict[str, int]:
    """
    Every TCP port something on this PC listens on, by the number of its socket.

    ipv4: only sockets at an IPv4 address, among them those of IPv6 that stand for one (::ffff:a.b.c.d).
    """
    found = {}
    for table in ("/proc/net/tcp", "/proc/net/tcp6"):
        with contextlib.suppress(FileNotFoundError), open(table, encoding="ascii") as lines:
            for columns in map(str.split, lines):
                if columns[3] == "0A":
                    address, _, port = columns[1].rpartition(":")
                    if not (ipv4 and len(address) == 32 and not address.startswith("0000000000000000FFFF0000")):
                        found[columns[9]] = int(port, 16)
    return found


def _sockets(pid: int) -> set[str]:
    """The sockets this process holds, by their number."""
    found = set()
    if pid:
        with contextlib.suppress(OSError):          # it has just ended
            for entry in os.scandir(f"/proc/{pid}/fd"):
                with contextlib.suppress(OSError):  # closed since it was listed
                    link = os.readlink(entry.path)
                    if link.startswith("socket:["):
                        found.add(link[len("socket:["):-1])
    return found


def _listening(pid: int) -> set[int]:
    """The ports this process listens on."""
    own = _sockets(pid)
    return {port for number, port in _listeners().items() if number in own}


def _others_listen(port: int, unit: str) -> bool:
    """Whether a program other than this service's listens on the port at some IPv4 address."""
    own = _sockets(_main_pid(unit))
    return any(taken == port and number not in own for number, taken in _listeners(ipv4=True).items())


# ---------------------------------------------------------------------- shared

def _for(progress: Callable[[str, int, int], None] | None, name: str) -> Callable[[int, int], None] | None:
    return (lambda done, size: progress(name, done, size)) if progress else None


@contextlib.contextmanager
def _locked() -> Iterator[None]:
    """One run at a time. The system releases the lock of a killed run."""
    with _plain_errors():
        paths.private_dir(paths.data_dir())
        file = open(paths.data_dir() / ".localstack.lock", "a", encoding="utf-8")
    with file:
        if fcntl:
            try:
                fcntl.flock(file, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except OSError:
                raise StackError("Another setup of InfluxDB and Grafana is running. Wait until it is done.") from None
        for path in drafts(written()):              # of a run that was killed
            with contextlib.suppress(OSError):
                path.unlink()
        yield


@contextlib.contextmanager
def _plain_errors() -> Iterator[None]:
    try:
        yield
    except (downloads.DownloadError, web.ClientError) as error:
        raise StackError(str(error)) from error
    except OSError as error:
        raise StackError(problem(error)) from error
