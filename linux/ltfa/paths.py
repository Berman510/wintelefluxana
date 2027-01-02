"""Every path LTFA uses. Those below the home folder follow HOME and the XDG variables and are read at each call."""
import contextlib
import os
import shutil
from pathlib import Path, PurePosixPath

# The part owned by root, and what the root services publish. Fixed: nothing of the user's decides them.
ROOT_DIR = PurePosixPath("/opt/ltfa")
ROOT_UPDATE = ROOT_DIR / "update"
SYSTEM_UNITS_DIR = PurePosixPath("/etc/systemd/system")
SENSORS_RUN_DIR = PurePosixPath("/run/ltfa")
FRAMES_RUN_DIR = PurePosixPath("/run/ltfa-frames")
GAMES_FILE = FRAMES_RUN_DIR / "games.json"


def home() -> Path:
    return Path(os.environ.get("HOME") or Path.home())


def _xdg(variable: str, default: str) -> Path:
    value = os.environ.get(variable, "")
    return Path(value) if os.path.isabs(value) else home() / default      # the XDG rules ignore relative values


def _data_home() -> Path:
    return _xdg("XDG_DATA_HOME", ".local/share")


def _config_home() -> Path:
    return _xdg("XDG_CONFIG_HOME", ".config")


def data_dir() -> Path:
    return _data_home() / "ltfa"


def app_root() -> Path:
    return data_dir() / "app"


def app_dir(version: str) -> Path:
    return app_root() / version


def current_link() -> Path:
    return app_root() / "current"


def tools_dir() -> Path:
    return data_dir() / "tools"


def influxdb_data_dir() -> Path:
    return data_dir() / "influxdb"


def grafana_data_dir() -> Path:
    return data_dir() / "grafana"


def config_dir() -> Path:
    return _config_home() / "ltfa"


def settings_file() -> Path:
    return config_dir() / "settings.json"


def secrets_file() -> Path:
    return config_dir() / "secrets.json"


def telegraf_conf() -> Path:
    return config_dir() / "telegraf.conf"


def telegraf_env() -> Path:
    return config_dir() / "telegraf.env"


def influxdb_conf() -> Path:
    return config_dir() / "influxdb.conf"


def grafana_conf() -> Path:
    return config_dir() / "grafana.ini"


def state_dir() -> Path:
    return _xdg("XDG_STATE_HOME", ".local/state") / "ltfa"


def command() -> Path:
    return home() / ".local/bin/ltfa"


def command_name() -> str:
    """The command as this person can type it in a terminal: every message names it so. SteamOS does not look for programs in its folder."""
    with contextlib.suppress(OSError):
        if (found := shutil.which("ltfa")) and os.path.samefile(found, command()):
            return "ltfa"
    return "~/.local/bin/ltfa"


def user_units_dir() -> Path:
    return _config_home() / "systemd/user"


def applications_dir() -> Path:
    return _data_home() / "applications"


def autostart_dir() -> Path:
    return _config_home() / "autostart"


def private_dir(path: Path) -> Path:
    """Make a folder that holds secrets, or close one that is there, to everyone but its owner."""
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    path.chmod(0o700)
    return path
