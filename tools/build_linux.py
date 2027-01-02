#!/usr/bin/env python3
"""Builds the package of the Linux edition: wintelefluxana-linux-x64.tar.gz, its .sha256 and its SBOM (CycloneDX).

    python3 tools/build_linux.py --out DIR

Needs git and Python 3.11, nothing else, and runs on Windows too. The package's bytes depend only on the files and on src/VERSION:
not on the system, the checkout's line endings, the time, the Python version or its zlib. The commit is named only in the SBOM.

Only what ALLOWED and GENERATOR name goes in. A tracked file in linux/ that neither ALLOWED nor LEFT_OUT knows stops the build, so
nobody ships one without deciding about it. So does a script of the generator that loads another one that is not in the list.

The folders ltfa/, root/ and src/ are at the top of the archive, without a folder around them: the step that runs as root
(linux/ltfa/rootpart.py, linux/root/update) unpacks "root" from it. Ark makes a folder around them by itself.
"""
import argparse
import hashlib
import json
import re
import struct
import subprocess
import sys
import uuid
import zlib
from datetime import UTC, datetime
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
PACKAGE = "wintelefluxana-linux-x64.tar.gz"
SBOM = "wintelefluxana-linux-x64.sbom.cdx.json"
PROJECT = "https://github.com/Berman510/wintelefluxana"

# Paths in the repository. In the package, what is in linux/ is at the top.
ALLOWED = (
    r"LICENSE",
    r"src/VERSION",
    r"src/scripts/canvas/[a-z-]+\.svg",
    r"linux/dependencies\.json",
    r"linux/ltfa/[a-z_]+\.py",
    r"linux/ltfa/dashboards\.ps1",
    r"linux/ltfa/sidemenu\.js",
    # Root runs these: each one is named.
    r"linux/root/(install|update|ltfa-sensors\.sh|ltfa-frames\.py|hardware-marks\.py|ltfa-(sensors|frames)\.service)",
)
# The dashboard generator: what Dashboards.psm1 loads for the profile of a Linux PC.
GENERATOR = (
    "Dashboards.psm1", "New-SensorDashboard.ps1", "New-CanvasDashboard.ps1", "New-CaseDisplayDashboard.ps1", "New-OverviewDashboard.ps1",
    "Wtf.Common.psm1", "ReadingSchema.ps1", "HardwareProfile.psm1", "SensorProfile.psm1", "SensorChoices.psm1", "SensorQuery.psm1",
    "DashboardKit.psm1", "SharedPanels.psm1", "CanvasKit.psm1", "CanvasModel.psm1", "CanvasPhone.psm1", "CanvasPreview.psm1",
)
NOT_LOADED = ("New-Dashboard.ps1",)             # Dashboards.psm1 names it for the 1.x profiles, which only Windows has
CHECKED = r"linux/.+|src/scripts/canvas/.+"     # every tracked file here has to be in one of the lists
LEFT_OUT = r"linux/\.gitattributes|linux/[A-Z-]+\.md|linux/tests/.+"
REQUIRED = ("LICENSE", "dependencies.json", "root/install", "root/update", "src/VERSION",
            *(f"ltfa/{name}.py" for name in ("__init__", "__main__", "cli", "setup", "control", "setup_window", "tray", "updates", "benchmark", "export", "sidemenu")), "ltfa/sidemenu.js",
            *(f"src/scripts/{name}" for name in GENERATOR))
LOADS = re.compile(r"""^[^#\n]*?(?:Import-Module|\.|&)\s+\(Join-Path\s+\$\w+\s+'([\w.-]+\.psm?1)'\)""", re.MULTILINE)

FILE, PROGRAM = 0o644, 0o755
TIME = 1577836800                               # 2020-01-01: the time of every file, as in the Windows package

LAUNCHER = r"""#!/bin/sh
# Starts the setup of LTFA from this folder, wherever it is and whatever it is called. Arguments go to "ltfa setup".
# Opened in the file manager, without a terminal, it shows a window. Where none can open it asks in a terminal window instead, which it
# starts with --window (first): that one waits at the end until someone has read the result.
folder=$(dirname -- "$(readlink -f -- "$0")")
python=/usr/bin/python3
window=
if [ "${1-}" = --window ]; then window=1; shift; fi
desktop=
if [ -z "$window" ] && [ $# = 0 ] && [ ! -t 0 ] && [ -n "${DISPLAY-}${WAYLAND_DISPLAY-}" ]; then desktop=1; fi

if [ ! -f "$folder/ltfa/__main__.py" ]; then
    set -- sh -c 'echo "The folder ltfa is missing. Extract the whole package, then start this again." >&2; exit 1'
elif ! "$python" -c 'import sys; sys.exit(sys.version_info < (3, 11))' 2>/dev/null; then
    set -- sh -c 'echo "LTFA needs Python 3.11 or newer in /usr/bin/python3. SteamOS has it." >&2; exit 1'
else
    if [ -n "$desktop" ]; then
        "$python" -IB "$folder/ltfa/__main__.py" settings
        code=$?
        [ "$code" = 5 ] || exit "$code"     # 5: no window can open (NO_WINDOW in cli.py)
    elif [ -n "$window" ] && [ $# = 0 ]; then
        echo "No settings window can open here, as GTK 3 for Python is missing or the desktop does not answer: answer the questions below."
    fi
    set -- "$python" -IB "$folder/ltfa/__main__.py" setup "$@"
fi
if [ -n "$desktop" ]; then
    command -v konsole >/dev/null && exec konsole -e /bin/sh "$folder/ltfa-setup" --window
    echo "Open a terminal in this folder and type: sh ltfa-setup" >&2
    exit 5
fi
[ -n "$window" ] || exec "$@"

trap : INT      # Ctrl+C ends setup, which takes back what it did, and not this window
"$@"
code=$?
printf '\nPress Enter to close this window. '
read -r _
exit "$code"
"""

# Exec: the rules of the Desktop Entry Specification for quotes. Before them this is
#   /bin/sh -c "cd "$(dirname "$1")" && [ -f ltfa-setup ] && exec /bin/sh ./ltfa-setup; konsole -e ..." sh <this file>
# Started through /bin/sh, so it also works where the files have lost the right to be run. The konsole is for someone who opens this file
# inside the archive, or has moved it.
DESKTOP = r"""[Desktop Entry]
Type=Application
Name=LTFA Setup
Comment=Install, repair or change LTFA, which records the sensors of this PC and the frame rates of its games
Exec=/bin/sh -c "cd \\"\\$(dirname \\"\\$1\\")\\" && [ -f ltfa-setup ] && exec /bin/sh ./ltfa-setup </dev/null; konsole -e /bin/sh -c 'echo Extract the whole package first. Then open LTFA Setup in the new folder.; read -r _'" sh %k
Icon=utilities-system-monitor
Terminal=false
Categories=System;
"""

README = """LTFA {version} (beta)
{line}

LTFA records the sensors of a Linux gaming PC and the frame rates of its games, and shows them on dashboards.
Tested on SteamOS with AMD graphics.


Install, in Desktop Mode
------------------------

1. Extract the whole package: right-click it in the file manager and choose Extract, then Extract here.
2. Open the new folder and double-click "LTFA Setup". If the system asks, choose to execute it or to continue.
3. Answer the questions.

Setup asks for your password once. SteamOS comes without one. To set it, open Konsole, type passwd and press Enter.
Without a password setup still works, but frame rates, CPU power, motherboard sensors and drive health are missing.

If a window does not open, open Konsole in this folder and type:  sh ltfa-setup

When setup has finished you can delete this folder and the package.


Later, in Konsole
-----------------

~/.local/bin/ltfa status       shows whether everything works
~/.local/bin/ltfa settings     opens the window for settings and repair
~/.local/bin/ltfa setup        the same in the terminal
~/.local/bin/ltfa pause        stops recording until: ~/.local/bin/ltfa resume
~/.local/bin/ltfa benchmark    measures a game, and compares what was measured
~/.local/bin/ltfa export       saves what was recorded as a file
~/.local/bin/ltfa uninstall    removes LTFA; what was recorded stays

To upgrade, extract the new package and open its "LTFA Setup".


Check the download (optional)
-----------------------------

Put {package}.sha256 beside the package. Then, in that folder:

sha256sum -c {package}.sha256

Project: {project}
"""


class BuildError(Exception):
    """The package cannot be built. The message is for people."""


def _git(repo: Path, *arguments: str) -> str:
    try:
        return subprocess.run(["git", "-C", str(repo), *arguments], check=True, capture_output=True, encoding="utf-8").stdout
    except FileNotFoundError:
        raise BuildError("git was not found.") from None
    except subprocess.CalledProcessError as error:
        raise BuildError(f"git {arguments[0]} failed: {error.stderr.strip()}") from None


def _in_package(path: str) -> str:
    return path.removeprefix("linux/")


def _choose(repo: Path) -> list[str]:
    """The tracked files that go in, as paths in the repository. Stops at one that nobody has decided about."""
    modes = {}
    for entry in _git(repo, "ls-files", "--stage", "-z").split("\0"):
        if entry:
            about, path = entry.split("\t", 1)
            modes[path] = about.split()[0]
    allowed = re.compile("|".join([*ALLOWED, *(re.escape(f"src/scripts/{name}") for name in GENERATOR)]))
    chosen = sorted(p for p in modes if allowed.fullmatch(p))
    unknown = [p for p in modes if re.fullmatch(CHECKED, p) and p not in chosen and not re.fullmatch(LEFT_OUT, p)]
    if unknown:
        raise BuildError(f"Not in the lists of tools/build_linux.py, so add them to one (or move them): {', '.join(unknown)}")
    special = [p for p in chosen if modes[p] not in ("100644", "100755")]
    if special:
        raise BuildError(f"Only plain files go into the package, not links: {', '.join(special)}")
    missing = sorted(set(REQUIRED) - {_in_package(p) for p in chosen})
    if missing:
        raise BuildError(f"Missing in the repository: {', '.join(missing)}")
    return chosen


def _text(repo: Path, path: str) -> bytes:
    """A file with the line endings of Linux, whatever the checkout has."""
    try:
        data = (repo / path).read_bytes().replace(b"\r\n", b"\n")
        data.decode("utf-8")
    except FileNotFoundError:
        raise BuildError(f"{path} is tracked, but not in the folder.") from None
    except UnicodeDecodeError:
        data = b"\0"
    if b"\0" in data or b"\r" in data:
        raise BuildError(f"{path} is not a text file, and the package holds nothing else.")
    return data


def _check_loads(files: dict[str, bytes]) -> None:
    for path, data in files.items():
        if path.startswith("src/scripts/") and path.endswith((".ps1", ".psm1")):
            for name in LOADS.findall(data.decode("utf-8")):
                if name not in GENERATOR and name not in NOT_LOADED:
                    raise BuildError(f"{path} loads {name}, which is not in the package. Add it to GENERATOR in tools/build_linux.py.")


def _notices(pins: dict[str, dict]) -> str:
    lines = ["# Third-party software", "",
             "This package contains no third-party software. Setup downloads these programs from their makers, unchanged, and compares each",
             "with the SHA-256 in `dependencies.json`. InfluxDB and Grafana only when they are to run on this PC.", "",
             "| Program | Version | License | Source |", "|---|---|---|---|"]
    lines += [f"| {name} | {pin['version']} | {pin['license']} | {pin['homepage']} |" for name, pin in pins.items()]
    lines += ["", f"LTFA itself is part of wintelefluxana ({PROJECT}) and has the license in `LICENSE`.", ""]
    return "\n".join(lines)


def collect(repo: Path = REPO) -> dict[str, tuple[bytes, int]]:
    """What the package holds: path, content and mode."""
    files = {_in_package(path): _text(repo, path) for path in _choose(repo)}
    _check_loads(files)
    version = files["src/VERSION"].decode().strip()
    if not re.fullmatch(r"(0|[1-9]\d{0,5})(\.(0|[1-9]\d{0,5})){2}", version):
        raise BuildError(f"src/VERSION is not MAJOR.MINOR.PATCH: {version!r}")
    files["src/VERSION"] = files["root/VERSION"] = f"{version}\n".encode()
    title = f"LTFA {version} (beta)"
    files["README.txt"] = README.format(version=version, line="=" * len(title), package=PACKAGE, project=PROJECT).encode()
    files["THIRD-PARTY-NOTICES.md"] = _notices(json.loads(files["dependencies.json"])["dependencies"]).encode()
    starts = {"ltfa-setup": LAUNCHER.encode(), "LTFA Setup.desktop": DESKTOP.encode()}
    return {path: (data, FILE) for path, data in files.items()} | {path: (data, PROGRAM) for path, data in starts.items()}


# ---------------------------------------------------------------------- the archive, byte by byte: tarfile and zlib change theirs between versions

def _header(path: str, mode: int, size: int, kind: bytes) -> bytes:
    name = path.encode("ascii")
    if len(name) > 100:
        raise BuildError(f"{path} is too long for the archive.")
    fields = (name, b"%07o" % mode, b"%07o" % 0, b"%07o" % 0, b"%011o" % size, b"%011o" % TIME, b" " * 8, kind, b"", b"ustar", b"00", b"", b"",
              b"%07o" % 0, b"%07o" % 0, b"")
    block = bytearray(struct.pack("100s8s8s8s12s12s8s1s100s6s2s32s32s8s8s155s12x", *fields))
    block[148:156] = b"%06o\0 " % sum(block)
    return bytes(block)


def tar(files: dict[str, tuple[bytes, int]]) -> bytes:
    """A ustar archive of these files and their folders, which belong to user and group 0, in a fixed order."""
    folders = {str(parent) for path in files for parent in map(Path.as_posix, Path(path).parents) if parent != "."}
    parts = [_header(f"{folder}/", PROGRAM, 0, b"5") for folder in sorted(folders)]
    for path in sorted(files):
        data, mode = files[path]
        parts += [_header(path, mode, len(data), b"0"), data, bytes(-len(data) % 512)]
    archive = b"".join(parts) + bytes(1024)
    return archive + bytes(-len(archive) % 10240)


def gzip(data: bytes) -> bytes:
    """
    Gzip without compression. Each zlib compresses to other bytes, and Python's comes with zlib on one system and zlib-ng on
    another. The package is about 1 MB, beside the 170 to 700 MB that setup downloads.
    """
    parts = [b"\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\xff"]
    for start in range(0, len(data), 0xffff):
        block = data[start:start + 0xffff]
        parts += [struct.pack("<BHH", start + 0xffff >= len(data), len(block), len(block) ^ 0xffff), block]
    return b"".join([*parts, struct.pack("<II", zlib.crc32(data), len(data))])


# ---------------------------------------------------------------------- what goes with it

def _sbom(pins: dict[str, dict], version: str, sha256: str, commit: str, committed: datetime) -> bytes:
    """Like the one of the Windows package (Build-Release.ps1): the programs setup downloads. The same commit gives the same bytes."""
    def component(name: str, pin: dict) -> dict:
        local = name in ("influxdb", "grafana")
        return {"type": "application", "name": name, "version": pin["version"], "scope": "optional" if local else "required",
                "hashes": [{"alg": "SHA-256", "content": pin["sha256"].lower()}], "licenses": [{"expression": pin["license"]}],
                "externalReferences": [{"type": "distribution", "url": pin["url"]}, {"type": "website", "url": pin["homepage"]}],
                "properties": [{"name": "wintelefluxana:usedBy", "value": ", ".join(pin["usedBy"])},
                               {"name": "wintelefluxana:class", "value": "local-stack" if local else "installer"}]}
    serial = uuid.uuid5(uuid.NAMESPACE_URL, f"{PROJECT}/linux/{commit}/{version}")
    return (json.dumps({
        "bomFormat": "CycloneDX", "specVersion": "1.5", "version": 1, "serialNumber": f"urn:uuid:{serial}",
        "metadata": {"timestamp": committed.strftime("%Y-%m-%dT%H:%M:%SZ"),
                     "component": {"type": "application", "name": "wintelefluxana-linux", "version": version,
                                   "hashes": [{"alg": "SHA-256", "content": sha256}],
                                   "externalReferences": [{"type": "vcs", "url": f"{PROJECT}/tree/{commit}"}]}},
        "components": [component(name, pin) for name, pin in pins.items()]}, indent=2) + "\n").encode()


def build(out: Path, repo: Path = REPO) -> Path:
    """Write the package, its .sha256 and its SBOM to the folder out. Returns the package's path."""
    files = collect(repo)
    data = gzip(tar(files))
    sha256 = hashlib.sha256(data).hexdigest()
    commit, committed = _git(repo, "show", "--no-patch", "--format=%H %ct", "HEAD").split()
    sbom = _sbom(json.loads(files["dependencies.json"][0])["dependencies"], files["src/VERSION"][0].decode().strip(), sha256, commit,
                 datetime.fromtimestamp(int(committed), UTC))
    out.mkdir(parents=True, exist_ok=True)
    (out / PACKAGE).write_bytes(data)
    (out / f"{PACKAGE}.sha256").write_bytes(f"{sha256}  {PACKAGE}\n".encode())          # as sha256sum writes it
    (out / SBOM).write_bytes(sbom)
    return out / PACKAGE


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0], allow_abbrev=False)
    parser.add_argument("--out", type=Path, required=True, metavar="DIR", help="the folder to write to")
    options = parser.parse_args()
    try:
        package = build(options.out)
        changed = _git(REPO, "status", "--porcelain", "--", "linux", "src/scripts", "src/VERSION", "LICENSE").splitlines()
    except BuildError as error:
        print(error, file=sys.stderr)
        return 1
    if changed:
        more = [f"and {len(changed) - 10} more"] if len(changed) > 10 else []
        print("Not committed, so this package is no commit's (files marked ?? are left out):", *changed[:10], *more, sep="\n  ", file=sys.stderr)
    print(f"{package} ({package.stat().st_size // 1000} kB)\nSHA-256 {hashlib.sha256(package.read_bytes()).hexdigest()}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
