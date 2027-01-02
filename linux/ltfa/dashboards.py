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
from urllib.parse import quote

from . import http as web
from . import program
from .grafana import MAIN_FOLDER, MAIN_FOLDER_TITLE, Grafana, dashboard_host, pc_folder_uid

__all__ = ["KINDS", "TITLES", "DashboardError", "Made", "Published", "Before", "generate", "before", "publish",
           "put_back", "still_there", "can_draw"]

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


@dataclass(frozen=True)
class Before:
    """What Grafana had before publish(), to go back to."""
    there: dict[str, dict | None]   # by uid: Grafana's answer, None when there was none
    no_folders: dict[str, str]      # the folders that were not there: uid and title

    def note(self) -> dict:
        """What still_there() needs of it, without the dashboards themselves."""
        return {"versions": {uid: _version(one) for uid, one in self.there.items()}, "folders": self.no_folders}


def _version(answer: dict | None) -> int | None:
    return answer["dashboard"].get("version") if answer else None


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


def before(grafana: Grafana, files: dict[str, Path], host: str) -> Before:
    """What is there now under every uid that publish() can write to."""
    there = {}
    for path in files.values():
        uid = str(json.loads(path.read_text(encoding="utf-8-sig")).get("uid") or "")
        for one in (uid, uid[:36] + "-new") if uid else ():         # the second: beside one that was edited in Grafana
            answer = grafana._api("GET", _at(one))
            if answer.status not in (200, 404):
                raise grafana._error(f"Reading the dashboard '{one}' failed", answer)
            there[one] = answer.json() if answer.status == 200 else None
    folders = {MAIN_FOLDER: MAIN_FOLDER_TITLE, pc_folder_uid(host): host}
    return Before(there, {uid: title for uid, title in folders.items() if grafana._api("GET", f"api/folders/{uid}").status == 404})


def _at(uid: str) -> str:
    return f"api/dashboards/uid/{quote(uid, safe='')}"


def still_there(grafana: Grafana, note: dict) -> list[str]:
    """What of a publish() that was cut off is in Grafana, in words. It is not put back: people may have changed it since."""
    try:
        left = []
        for uid, version in note["versions"].items():
            answer = grafana._api("GET", _at(uid))
            if answer.status != 404 and (answer.status != 200 or _version(answer.json()) != version):
                left.append(f"the new dashboard {uid} in Grafana")
        return left + _folders(grafana, note["folders"])
    except web.ClientError:
        return ["the new dashboards and folders in Grafana"]


def _folders(grafana: Grafana, new: dict[str, str]) -> list[str]:
    return [f"the folder {title} in Grafana" for uid, title in new.items() if grafana._api("GET", f"api/folders/{uid}").status == 200]


def put_back(grafana: Grafana, was: Before) -> list[str]:
    """
    After publish(): delete the dashboards that it made, and save the earlier content of those it replaced. Folders stay, as others
    may use them by now. Returns what is still there of the run, in words.
    """
    left = []
    try:
        for uid, old in was.there.items():
            answer = grafana._api("GET", _at(uid))
            if answer.status == 404 and not old or answer.status == 200 and old and _version(answer.json()) == _version(old):
                continue
            if old:
                dashboard = {k: v for k, v in old["dashboard"].items() if k not in ("id", "version")}
                folder = (old.get("meta") or {}).get("folderUid")
                # The message says that it is ours: else the next setup would take it for one that was edited in Grafana.
                done = grafana._api("POST", "api/dashboards/db", {"dashboard": dashboard, "overwrite": True, "message": "wintelefluxana: put back",
                                                                  **({"folderUid": folder} if folder else {})})
            else:
                done = grafana._api("DELETE", _at(uid))
            if done.status != 200:
                left.append(f"the new dashboard {uid} in Grafana")
        return left + _folders(grafana, was.no_folders)
    except web.ClientError:
        return ["the new dashboards and folders in Grafana"]
