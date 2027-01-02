"""The dashboards: made by the generator that WTFA has on Windows too, with the PowerShell of dependencies.json, and sent to
Grafana. PowerShell runs only for that, with telemetry and update checks off, and leaves nothing in the home folder.
"""
import json
import re
import subprocess
import tempfile
from collections.abc import Callable, Sequence
from dataclasses import dataclass
from pathlib import Path

from . import program
from .grafana import MAIN_FOLDER, MAIN_FOLDER_TITLE, Grafana, dashboard_host

__all__ = ["KINDS", "TITLES", "DashboardError", "Made", "Published", "generate", "publish", "can_draw"]

# In the order in which they are offered first.
FILES = {"Canvas": "canvas.json", "Full": "dashboard.json", "Phone": "phone.json", "Case": "case-display.json", "AllPCs": "overview.json"}
KINDS = tuple(FILES)
TITLES = {"Canvas": "Canvas overview", "Full": "full dashboard", "Phone": "phone overview", "Case": "case display", "AllPCs": "All PCs overview"}
DRAWN = ("Canvas", "Phone")         # these need Grafana 11.6


class DashboardError(Exception):
    """The dashboards could not be made. The message is for people."""


@dataclass(frozen=True)
class Made:
    files: dict[str, Path]          # by kind
    problems: list[str]             # why others were not made; the rest does not depend on them


@dataclass(frozen=True)
class Published:
    link: str                       # the address of the one to open first, '' without one
    actions: dict[str, str]         # kind: created, replaced, copied or kept


def can_draw(grafana_version: str) -> bool:
    """Whether this Grafana draws the Canvas and phone overviews right. One that does not tell its version is taken to."""
    found = re.match(r"(\d+)\.(\d+)", grafana_version)
    return not found or (int(found[1]), int(found[2])) >= (11, 6)


def generate(scan: Path, into: Path, host: str, kinds: Sequence[str], powershell: Path, files: Path, datasource: str) -> Made:
    """
    Make the dashboards of these kinds from a scan, in the folder into, which also gets the hardware profile. files: LTFA's own
    folder.
    """
    unknown = [k for k in kinds if k not in KINDS]
    if unknown:
        raise DashboardError(f"There is no dashboard {', '.join(unknown)}. Choose from {', '.join(KINDS)}.")
    for name in FILES.values():
        (into / name).unlink(missing_ok=True)
    source = program.generator(files)
    with tempfile.TemporaryDirectory(prefix="ltfa-") as home:
        env = {"HOME": home, "TMPDIR": home, "PATH": "/usr/bin:/bin", "LC_ALL": "C.UTF-8", "DOTNET_SYSTEM_GLOBALIZATION_INVARIANT": "1",
               "POWERSHELL_TELEMETRY_OPTOUT": "1", "POWERSHELL_UPDATECHECK": "Off"}
        command = [str(powershell), "-NoLogo", "-NoProfile", "-NonInteractive", "-File", str(files / "ltfa/dashboards.ps1"),
                   "-Scripts", str(source / "scripts"), "-Scan", str(scan), "-OutputDir", str(into), "-HostName", host,
                   "-Version", program.version(files), "-Datasource", datasource, "-Kinds", ",".join(kinds)]
        try:
            done = subprocess.run(command, stdin=subprocess.DEVNULL, capture_output=True, text=True, encoding="utf-8", errors="replace",
                                  timeout=300, env=env, cwd=home)
        except (OSError, subprocess.TimeoutExpired) as error:
            raise DashboardError(f"PowerShell, which makes the dashboards, did not work: {type(error).__name__}.") from None
    if done.returncode:
        raise DashboardError("The dashboards could not be made. " + " ".join(_plain(done.stderr or done.stdout).split())[:400])
    files_made = {kind: into / FILES[kind] for kind in KINDS if kind in kinds and (into / FILES[kind]).is_file()}
    said = [" ".join(line[8:].split())[:300] for line in _plain(done.stdout).splitlines() if line.startswith("WARNING:")]
    left = [TITLES[kind] for kind in KINDS if kind in kinds and kind not in files_made]
    return Made(files_made, said or [f"Not made: {name}." for name in left])


def _plain(text: str) -> str:
    return re.sub(r"\x1b\[[0-9;]*m", "", text)


def publish(grafana: Grafana, files: dict[str, Path], host: str, version: str, progress: Callable[[int, int], None] | None = None) -> Published:
    """Send the dashboards: this PC's to its folder, the one of all PCs to the WTFA folder. One edited in Grafana is not replaced."""
    actions, link, folder = {}, "", grafana.ensure_pc_folder(host)
    for number, kind in enumerate(k for k in KINDS if k in files):
        if progress:
            progress(number, len(files))
        dashboard = json.loads(files[kind].read_text(encoding="utf-8-sig"))
        place = folder if dashboard_host(dashboard) else grafana.ensure_folder(MAIN_FOLDER, MAIN_FOLDER_TITLE)
        saved = grafana.publish(dashboard, place, version=version)
        actions[kind] = saved["action"]
        # Grafana's path has the part of its own address in it that the root has already.
        link = link or f"{grafana.root}/d/{saved['uid']}"
    return Published(link, actions)
