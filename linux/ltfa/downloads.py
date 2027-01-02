"""The pinned third-party programs: download over HTTPS, check size and SHA-256, unpack, move into place."""
import contextlib
import errno
import hashlib
import http.client
import json
import os
import shutil
import tarfile
import tempfile
import urllib.parse
import urllib.request
import zlib
from collections.abc import Callable, Iterator
from dataclasses import dataclass
from pathlib import Path, PurePosixPath
from typing import IO

try:
    import fcntl
except ImportError:      # not Linux: only the tests run here
    fcntl = None

PINS_FILE = Path(__file__).resolve().parent.parent / "dependencies.json"
MARKER = ".ltfa-pin"     # in an unpacked folder: the SHA-256 of the archive it came from
SPACE_FACTOR = 5         # free space needed, in archive sizes: the archive and up to four times that unpacked
TIMEOUT = 60             # seconds without an answer
CHUNK = 1 << 20


class DownloadError(Exception):
    """A pinned program could not be installed. The message is for people."""


@dataclass(frozen=True)
class Pin:
    name: str
    version: str
    url: str
    sha256: str
    size: int
    archive: str
    executable: str      # inside the unpacked folder
    license: str = ""
    homepage: str = ""


def pins() -> dict[str, Pin]:
    entries = json.loads(PINS_FILE.read_text(encoding="utf-8"))["dependencies"]
    return {name: Pin(name, e["version"], e["url"], e["sha256"].lower(), e["size"], e["archive"], e["executable"],
                      e.get("license", ""), e.get("homepage", "")) for name, e in entries.items()}


def _require_https(url: str) -> None:
    if urllib.parse.urlsplit(url).scheme != "https":
        raise DownloadError(f"Only HTTPS downloads are allowed, not {url}")


class _HttpsRedirects(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        _require_https(newurl)
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def _open(url: str) -> IO[bytes]:
    request = urllib.request.Request(url, headers={"User-Agent": "LTFA"})     # dl.influxdata.com refuses Python's own
    return urllib.request.build_opener(_HttpsRedirects).open(request, timeout=TIMEOUT)


def fetch(name: str, into: Path, progress: Callable[[int, int], None] | None = None) -> Path:
    """Install the pinned program `name` into `into/<name>-<version>` and return that folder.

    Nothing is downloaded when it is there already. A run that fails or is killed leaves what was there before.
    `progress` gets the bytes downloaded and the size of the download.
    """
    try:
        pin = pins().get(name)
    except (OSError, ValueError, LookupError, TypeError, AttributeError) as error:
        raise DownloadError(f"The list of downloads {PINS_FILE} is damaged or missing: {error}. Install LTFA again.") from error
    if pin is None:
        raise DownloadError(f"There is no pinned download named {name}")
    _require_https(pin.url)
    dest = into / f"{pin.name}-{pin.version}"
    try:
        into.mkdir(parents=True, exist_ok=True)
        with _locked(into / f".{pin.name}.lock"):
            for left in into.glob(f".{pin.name}.*.part"):      # of a killed run: the lock says no run is using them
                _discard(left, pin.name)
            if not _done(dest, pin):
                _install(pin, dest, progress)
    except OSError as error:
        if error.errno in (errno.ENOSPC, errno.EDQUOT):
            raise DownloadError(f"Not enough free space in {into} for {pin.name}. Free some and run this again.") from error
        raise DownloadError(f"Could not install {pin.name} in {into}: {error}") from error
    return dest


@contextlib.contextmanager
def _locked(path: Path) -> Iterator[None]:
    """One run at a time for each program. The system releases the lock of a killed run."""
    with open(path, "a", encoding="utf-8") as file:
        if fcntl:
            fcntl.flock(file, fcntl.LOCK_EX)
        yield


def _done(dest: Path, pin: Pin) -> bool:
    try:      # a marker that is damaged or cannot be read means not done: the folder is replaced
        return (dest / MARKER).read_bytes() == pin.sha256.encode() and _runnable(dest / pin.executable)
    except OSError:
        return False


def _runnable(path: Path) -> bool:
    return path.is_file() and os.access(path, os.X_OK) and path.stat().st_size > 0


def _discard(stage: Path, name: str) -> None:
    """Remove a run's working folder, first putting back an install it had moved there and not replaced."""
    for old in stage.glob(f"{name}-*"):
        dest = stage.parent / old.name
        if not os.path.lexists(dest):
            try:
                os.replace(old, dest)
            except OSError:
                return      # keep it: a later run tries again
    shutil.rmtree(stage, ignore_errors=True)


def _install(pin: Pin, dest: Path, progress: Callable[[int, int], None] | None) -> None:
    into = dest.parent
    if shutil.disk_usage(into).free < pin.size * SPACE_FACTOR:
        raise DownloadError(f"Not enough free space in {into}: {pin.name} needs about {pin.size * SPACE_FACTOR // 1_000_000} MB.")
    # A folder of this run's own (mode 0700), so nothing changes the archive between the check and the unpacking.
    stage = Path(tempfile.mkdtemp(prefix=f".{pin.name}.", suffix=".part", dir=into))
    try:
        package, tree = stage / "archive", stage / "tree"
        _download(pin, package, progress)
        tree.mkdir()
        _unpack(pin, package, tree)
        package.unlink()
        entries = list(tree.iterdir())
        if len(entries) == 1 and entries[0].is_dir():      # the archive's own top folder, such as grafana-13.4.1
            tree = entries[0]
        if not _runnable(tree / pin.executable):
            raise DownloadError(f"The {pin.name} archive holds no program {pin.executable}")
        # The marker vouches for the files, so they reach the disk before it does: a power cut leaves no marked half.
        if hasattr(os, "sync"):      # not on Windows, where only the tests run
            os.sync()
        with open(tree / MARKER, "wb") as marker:
            marker.write(pin.sha256.encode())
            marker.flush()
            os.fsync(marker.fileno())
        tree.chmod(0o755)
        if os.path.lexists(dest):
            os.replace(dest, stage / dest.name)
        os.replace(tree, dest)
    finally:
        _discard(stage, pin.name)


def _download(pin: Pin, package: Path, progress: Callable[[int, int], None] | None) -> None:
    digest, done = hashlib.sha256(), 0
    with open(package, "xb") as out:
        try:
            response = _open(pin.url)
        except (OSError, ValueError, http.client.HTTPException) as error:      # ValueError: a redirect to a broken address
            raise DownloadError(f"Could not download {pin.name}: {error}. Check the connection and run this again.") from error
        with response:
            while True:
                try:
                    block = response.read(CHUNK)
                except (OSError, http.client.HTTPException) as error:
                    raise DownloadError(f"Could not download {pin.name}: {error}. Run this again.") from error
                if not block:
                    break
                done += len(block)
                if done > pin.size:
                    raise DownloadError(f"The {pin.name} download is larger than the pinned {pin.size} bytes")
                digest.update(block)
                out.write(block)
                if progress:
                    progress(done, pin.size)
    if done != pin.size:
        raise DownloadError(f"The {pin.name} download is incomplete: {done} of {pin.size} bytes. Run this again.")
    if digest.hexdigest() != pin.sha256:
        raise DownloadError(f"The {pin.name} download does not match its pinned SHA-256 and was thrown away")


def _unpack(pin: Pin, package: Path, tree: Path) -> None:
    """Only folders and plain files inside `tree`. No pinned archive has links, so none are accepted."""
    try:
        with tarfile.open(package, "r|gz") as tar:
            for member in tar:
                name = PurePosixPath(member.name)
                if (name.is_absolute() or ".." in name.parts or "\\" in member.name or os.path.isabs(member.name)
                        or not (member.isreg() or member.isdir())):
                    raise DownloadError(f"The {pin.name} archive holds an entry that is not allowed: {member.name!r}")
                target = tree.joinpath(*name.parts)
                if member.isdir():
                    target.mkdir(parents=True, exist_ok=True)
                    target.chmod(0o755)
                    continue
                target.parent.mkdir(parents=True, exist_ok=True)
                with tar.extractfile(member) as source, open(target, "xb") as out:
                    shutil.copyfileobj(source, out)
                target.chmod(member.mode & 0o755 | 0o600)      # keeps the executable bits; no set-ID, no group write
    except (tarfile.TarError, zlib.error, EOFError, FileExistsError) as error:
        raise DownloadError(f"Could not unpack {pin.name}: {error}") from error
