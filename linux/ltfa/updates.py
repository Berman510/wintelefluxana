"""Is there a newer release? Asks GitHub, and remembers the answer. Installs nothing, and downloads nothing but the answer.

What GitHub gets to know is what every web request tells it, and that LTFA asks. Of its answer only two things are used: a version
number, from which the address of the release's page is made here, and whether that release has the package for Linux.
"""
import contextlib
import json
import re
import time
from dataclasses import dataclass
from pathlib import Path

from . import http as web
from . import paths
from .settings import write_file

__all__ = ["Answer", "check", "newer", "due", "compare", "release_page", "forget"]

PROJECT = "Berman510/wintelefluxana"
LATEST = f"https://api.github.com/repos/{PROJECT}/releases/latest"
PACKAGE = "wintelefluxana-linux-x64.tar.gz"
TIMEOUT = 15                # seconds, as on Windows
DAY = 24 * 3600


@dataclass(frozen=True)
class Answer:
    """state: available, current, unknown (the versions could not be compared) or failed. problem: why it failed, for people."""
    state: str
    installed: str
    latest: str = ""
    problem: str = ""
    for_linux: bool = True      # the newest release has the package for Linux


def _numbers(version: str) -> tuple[int, ...] | None:
    found = re.fullmatch(r"v?(\d{1,6})\.(\d{1,6})\.(\d{1,6})", version, re.ASCII)
    return tuple(map(int, found.groups())) if found else None


def compare(installed: str, latest: str) -> int | None:
    """1 when latest is newer, 0 when they are the same, -1 when it is older, None when one is not MAJOR.MINOR.PATCH."""
    here, there = _numbers(installed), _numbers(latest)
    return None if here is None or there is None else (there > here) - (there < here)


def release_page(version: str) -> str:
    numbers = _numbers(version)
    if numbers is None:
        raise ValueError("not a version")
    return f"https://github.com/{PROJECT}/releases/tag/v{'.'.join(map(str, numbers))}"


def check(installed: str) -> Answer:
    """Ask GitHub now, which takes up to TIMEOUT seconds. Never raises: an answer that did not come is one of its states."""
    try:
        answer = web.send("GET", LATEST, "GitHub", timeout=TIMEOUT,
                          headers={"Accept": "application/vnd.github+json", "User-Agent": "wintelefluxana"})
    except web.ClientError as error:
        return Answer("failed", installed, problem=str(error))
    if answer.status != 200:
        why = " It answers only so many questions from one address in an hour: try again later." if answer.status in (403, 429) else ""
        return Answer("failed", installed, problem=f"GitHub could not say ({answer.status}).{why}")
    data = answer.json()
    numbers = _numbers(str(data.get("tag_name"))) if isinstance(data, dict) else None
    if numbers is None:
        return Answer("failed", installed, problem="GitHub gave an unexpected answer.")
    latest = ".".join(map(str, numbers))
    assets = data.get("assets")
    for_linux = isinstance(assets, list) and any(isinstance(a, dict) and a.get("name") == PACKAGE for a in assets)
    _save(latest if for_linux else "")
    newer_ = compare(installed, latest)
    return Answer("unknown" if newer_ is None else "available" if newer_ > 0 and for_linux else "current", installed, latest, for_linux=for_linux)


# ---------------------------------------------------------------------- what is remembered

def _file() -> Path:
    return paths.state_dir() / "updates.json"


def _save(latest: str) -> None:
    """Losing it loses nothing: GitHub is asked again."""
    with contextlib.suppress(OSError):
        write_file(_file(), json.dumps({"checked": int(time.time()), "latest": latest}) + "\n")


def _remembered() -> tuple[float, str]:
    try:
        data = json.loads(_file().read_text(encoding="utf-8"))
        return float(data["checked"]), str(data["latest"])
    except (OSError, ValueError, TypeError, LookupError):
        return 0, ""


def newer(installed: str) -> str:
    """The version of the last answer when it is newer than this one, '' otherwise. Asks nobody."""
    latest = _remembered()[1]
    return latest if compare(installed, latest) == 1 else ""


def due() -> bool:
    """Whether GitHub was last asked a day ago or longer, or later than now: the clock was wrong then."""
    return not 0 <= time.time() - _remembered()[0] < DAY


def forget() -> None:
    """At an uninstall."""
    with contextlib.suppress(OSError):
        _file().unlink(missing_ok=True)
        paths.state_dir().rmdir()
