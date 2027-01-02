"""What an install keeps: its settings, its secrets, and which PC it is.

settings.json holds no secret. secrets.json and pc.json have mode 0600. pc.json (the PC ID of docs/data-model.md and the name
that belongs to it) lies with the data, not with the settings: it stays at an uninstall that keeps the data and after a first
setup that failed, so that the next setup knows this PC by it.

Here is also how a file is changed so that it can be put back on a disk that is full by then: keep() copies it beside itself before the
first change, and put_back() only renames that copy.
"""
import contextlib
import errno
import json
import os
import re
import tempfile
from collections.abc import Iterable
from dataclasses import asdict, dataclass, field, fields
from pathlib import Path

from . import paths

__all__ = ["Login", "Settings", "Secrets", "Pc", "SettingsError", "load_settings", "load_secrets", "load_pc", "read_settings",
           "read_secrets", "read_pc", "save_settings", "save_secrets", "save_pc", "pc_file", "write_file", "drafts", "keep", "kept", "put_back",
           "problem", "DISK_FULL", "LOCAL", "EXISTING"]

LOCAL, EXISTING = "local", "existing"
SCHEMA = 1


class SettingsError(Exception):
    """A file of the install cannot be used. The message is for people."""


@dataclass(frozen=True)
class Login:
    """A user name and password, or a token."""
    user: str = ""
    password: str = field(default="", repr=False)
    token: str = field(default="", repr=False)

    def __bool__(self) -> bool:
        return bool(self.user or self.password or self.token)


@dataclass(frozen=True)
class Settings:
    version: str = ""                                   # of LTFA that wrote them
    mode: str = LOCAL                                   # LOCAL: InfluxDB and Grafana on this PC. EXISTING: servers that were there
    influx_url: str = ""
    influx_major: int = 1
    database: str = "pcmetrics"
    org: str = ""                                       # InfluxDB 2.x
    grafana_url: str = ""                               # '': no Grafana, the dashboards are files to import
    lan: bool = False                                   # the local Grafana is shared with the home network
    days: int | None = None                             # of history in a local database; None: as it is
    dashboards: tuple[str, ...] = ("Canvas", "Full")
    datasource: str = "PC Metrics"                      # its name and uid in Grafana
    datasource_uid: str = ""
    system_services: bool = True                        # False: someone chose to go without the part that runs as root
    link: str = ""                                      # the dashboard to open first
    accounts: tuple[str, ...] = ()                      # those that setup made for this PC in an InfluxDB that was there


@dataclass(frozen=True)
class Secrets:
    influx_write: Login = Login()                       # Telegraf's
    influx_read: Login = Login()                        # Grafana's, and LTFA's own look at the data
    grafana: Login = Login()                            # to send dashboards


@dataclass(frozen=True)
class Pc:
    id: str
    name: str                                           # the tag "host" of its data
    mark: str = field(default="", repr=False)           # the hardware mark under this key of the database
    key: str = field(default="", repr=False)
    created: int = 0                                    # when that key was made, in nanoseconds


def pc_file() -> Path:
    return paths.data_dir() / "pc.json"


def write_file(path: Path, text: str, mode: int = 0o600) -> bool:
    """Replace a file as a whole. False when it is like that already."""
    with contextlib.suppress(FileNotFoundError, UnicodeDecodeError):
        if path.read_text(encoding="utf-8") == text:
            path.chmod(mode)
            return False
    path.parent.mkdir(parents=True, exist_ok=True)
    handle, temporary = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent)      # mode 0600
    try:
        with open(handle, "w", encoding="utf-8", newline="\n") as file:
            file.write(text)
            file.flush()
            os.fsync(file.fileno())
        os.chmod(temporary, mode)
        os.replace(temporary, path)
    except BaseException:
        with contextlib.suppress(OSError):
            os.unlink(temporary)
        raise
    return True


def drafts(files: Iterable[Path]) -> list[Path]:
    """What was left of writing these files when a run was killed: write_file's temporary ones, by the names that mkstemp gives them. For
    whoever holds the lock under which they are written."""
    found = []
    for path in files:
        name = re.compile(re.escape(f".{path.name}.") + "[a-z0-9_]{8}")
        with contextlib.suppress(OSError):
            found += [one for one in path.parent.iterdir() if name.fullmatch(one.name) and one.is_file() and not one.is_symlink()]
    return found


DISK_FULL = "The disk is full. Free some space and run this again."


def problem(error: OSError) -> str:
    """What went wrong with a file, for people. Also of a folder that was copied, whose error is a list of others."""
    if error.errno in (errno.ENOSPC, errno.EDQUOT) or f"[Errno {errno.ENOSPC}]" in str(error):
        return DISK_FULL
    return f"{error.strerror or str(error) or type(error).__name__}{f': {error.filename}' if error.filename else ''}"


def kept(path: Path, by: str) -> Path:
    """Where keep() has the copy: beside the file, as a rename needs the same file system, and hidden, as systemd reads that folder too."""
    return path.with_name(f".{path.name}.ltfa-{by}")


def keep(path: Path, by: str) -> list | None:
    """Before a file is changed: copy it. Returns what put_back() needs to know, its text and mode; None when there is no such file."""
    if not path.is_file():
        kept(path, by).unlink(missing_ok=True)
        return None
    was = [path.read_text(encoding="utf-8"), path.stat().st_mode & 0o777]
    write_file(kept(path, by), *was)
    return was


def put_back(path: Path, was: list | None, by: str) -> None:
    """The file as it was at keep(). Needs no space while the copy is there; the text is for when it is not."""
    copy = kept(path, by)
    if was is None:
        path.unlink(missing_ok=True)
        return
    text, mode = was
    if _text(path) != text and _text(copy) == text:
        os.replace(copy, path)
    if _text(path) == text:
        path.chmod(mode)
    else:
        write_file(path, text, mode)


def _text(path: Path) -> str | None:
    try:
        return path.read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError):
        return None


def _again() -> str:
    return f"Delete it and run {paths.command_name()} setup again, with the servers, sign-ins and choices as at the first time."


def _read(path: Path) -> dict | None:
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        return None
    except (OSError, ValueError) as error:
        raise SettingsError(f"{path} cannot be read ({type(error).__name__}). Put it right. Or: {_again()}") from None
    if not isinstance(data, dict) or not isinstance(data.get("schema"), int):
        raise SettingsError(f"{path} is damaged. {_again()}")
    if data["schema"] > SCHEMA:
        raise SettingsError(f"{path} was written by a newer LTFA. Install that version again.")
    return data


def _known(kind: type, data: dict) -> dict:
    """The values of data that kind knows. What an older or newer LTFA added is left out."""
    if not isinstance(data, dict):
        raise TypeError("not an object")
    return {f.name: data[f.name] for f in fields(kind) if f.name in data}


def _save(path: Path, data: dict) -> None:
    write_file(path, json.dumps({"schema": SCHEMA, **data}, indent=2, ensure_ascii=False) + "\n")


def load_settings() -> Settings | None:
    """The settings of the install, None when there is none. Raises SettingsError for a file that cannot be used."""
    data = _read(paths.settings_file())
    return None if data is None else read_settings(data)


def read_settings(data: dict) -> Settings:
    path = paths.settings_file()
    values = _known(Settings, data)
    for name in ("dashboards", "accounts"):
        if not isinstance(values.get(name, []), list):
            raise SettingsError(f"{path} is damaged. {_again()}")
        if name in values:
            values[name] = tuple(str(one) for one in values[name])
    made = Settings(**values)
    wrong = [f.name for f in fields(Settings) if f.name not in ("days", "dashboards", "accounts")
             and type(getattr(made, f.name)) is not type(f.default)]
    if wrong or made.mode not in (LOCAL, EXISTING) or type(made.days) not in (int, type(None)):
        raise SettingsError(f"{path} is damaged ({', '.join(wrong) or 'mode or days'}). {_again()}")
    return made


def save_settings(settings: Settings) -> None:
    paths.private_dir(paths.config_dir())
    _save(paths.settings_file(), asdict(settings))


def load_secrets() -> Secrets:
    """The saved sign-ins; empty ones when nothing is saved."""
    return read_secrets(_read(paths.secrets_file()) or {})


def read_secrets(data: dict) -> Secrets:
    try:
        return Secrets(**{name: Login(**{k: str(v) for k, v in _known(Login, login).items()})
                          for name, login in _known(Secrets, data).items()})
    except (TypeError, AttributeError):
        raise SettingsError(f"{paths.secrets_file()} is damaged. {_again()}") from None


def save_secrets(secrets: Secrets) -> None:
    paths.private_dir(paths.config_dir())
    _save(paths.secrets_file(), asdict(secrets))


def load_pc() -> Pc | None:
    """Which PC this is, None when it was never registered from here. A damaged file counts as none: setup then asks."""
    try:
        return read_pc(_read(pc_file()))
    except SettingsError:
        return None


def read_pc(data: dict | None) -> Pc | None:
    try:
        pc = Pc(**_known(Pc, data)) if data else None
    except TypeError:
        return None
    good = pc and all(isinstance(v, str) for v in (pc.id, pc.name, pc.mark, pc.key)) and type(pc.created) is int and pc.id and pc.name
    return pc if good else None


def save_pc(pc: Pc) -> None:
    paths.data_dir().mkdir(parents=True, exist_ok=True)
    _save(pc_file(), asdict(pc))
