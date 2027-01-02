"""LTFA's own files: where they are, and how a version gets into its place on the PC.

The package, and each installed version, is a folder with PARTS in it. In the repository src/ is one folder further up.
"""
import contextlib
import gzip
import hashlib
import io
import os
import shutil
import tarfile
import tempfile
from pathlib import Path

from . import paths
from .settings import write_file

__all__ = ["PARTS", "HERE", "generator", "version", "install", "undo", "forget_older", "finish", "current", "root_package", "remove"]

PARTS = ("ltfa", "root", "src", "dependencies.json")            # src: VERSION and scripts/, the dashboard generator of WTFA
ALSO = ("LICENSE", "THIRD-PARTY-NOTICES.md")                    # when they are there
HERE = Path(__file__).resolve().parent.parent
PYTHON = "/usr/bin/python3"


def generator(program: Path | None = None) -> Path:
    """The folder with VERSION and scripts/; of this program when none is given."""
    program = program or HERE
    return next((p for p in (program / "src", program.parent / "src") if (p / "scripts").is_dir()), program / "src")


def version(program: Path | None = None) -> str:
    """The version of these files, for instance 2.2.0."""
    return (generator(program) / "VERSION").read_text(encoding="utf-8").strip()


def _skip(folder: str, names: list[str]) -> list[str]:
    return [n for n in names if n == "__pycache__" or n.endswith(".pyc")]


def _digest(tree: Path) -> str:
    found = hashlib.sha256()
    for path in sorted(p for p in tree.rglob("*") if p.is_file() and not _skip("", list(p.parts))):
        found.update(f"{path.relative_to(tree).as_posix()}\0{hashlib.sha256(path.read_bytes()).hexdigest()}\n".encode())
    return found.hexdigest()


def _before(number: str) -> Path:
    """What install() replaced: the files of a version, or the link, whose name is current."""
    return paths.app_root() / f".before-{number}"


def _delete(path: Path) -> None:
    if path.is_symlink():
        path.unlink()
    else:
        shutil.rmtree(path, ignore_errors=True)


def install() -> tuple[Path, bool]:
    """
    Copy these files to the version's folder, link it as the current one, and make the command. Returns that folder, and whether
    its content is new. What was there is kept until finish(); undo() puts it back.
    """
    number = version()
    dest, root = paths.app_dir(number), paths.app_root()
    root.mkdir(parents=True, exist_ok=True)
    changed = False
    if HERE != dest.resolve():
        stage = Path(tempfile.mkdtemp(prefix=".new-", dir=root))
        try:
            for name in (*PARTS, *(n for n in ALSO if (HERE / n).exists())):
                source = generator() if name == "src" else HERE / name
                if source.is_dir():
                    shutil.copytree(source, stage / name, ignore=_skip_windows if name == "src" else _skip)
                else:
                    shutil.copy(source, stage / name)
            stage.chmod(0o755)
            changed = not dest.is_dir() or _digest(stage) != _digest(dest)
            if changed:
                if dest.is_dir() and _before(number).exists():      # of a run that was cut off: what is kept there is older
                    shutil.rmtree(dest)
                elif dest.is_dir():
                    os.replace(dest, _before(number))
                os.replace(stage, dest)
        finally:
            shutil.rmtree(stage, ignore_errors=True)
    _link(number)
    write_file(paths.command(), f'#!/bin/sh\nexec {PYTHON} -IB "{paths.current_link()}/ltfa/__main__.py" "$@"\n', 0o755)
    return dest, changed


def _skip_windows(folder: str, names: list[str]) -> list[str]:
    """In the repository src/ also holds the Windows edition: only what the generator needs is taken."""
    return [n for n in names if n not in ("VERSION", "scripts")] if Path(folder).name == "src" else _skip(folder, names)


def _link(number: str) -> None:
    link = paths.current_link()
    if current() == number:
        return
    if current() and not _before("current").is_symlink():       # of a run that was cut off: what is kept there is older
        _before("current").symlink_to(current())
    new = link.with_name(".current")
    new.unlink(missing_ok=True)
    new.symlink_to(number)
    os.replace(new, link)


def current() -> str:
    """The version the link leads to, '' without one."""
    try:
        return os.readlink(paths.current_link())
    except OSError:
        return ""


def undo(was: str) -> bool:
    """After install(): back to what was there, which needs no space. was: the version that was the current one, '' for none. Returns
    whether there were other files meanwhile, which a program that was started then goes on using."""
    number = version()
    others = _before(number).exists() or current() != was
    if _before(number).exists():
        shutil.rmtree(paths.app_dir(number), ignore_errors=True)
        os.replace(_before(number), paths.app_dir(number))
    elif number != was and HERE != paths.app_dir(number).resolve():
        shutil.rmtree(paths.app_dir(number), ignore_errors=True)
    if not was:
        paths.current_link().unlink(missing_ok=True)
    elif current() != was:
        if _before("current").is_symlink() and os.readlink(_before("current")) == was:
            os.replace(_before("current"), paths.current_link())
        else:
            _link(was)
    forget_older()
    for path in paths.app_root().glob("*"):         # those that a run which was cut off installed
        if path.name not in (was, paths.current_link().name) and path.resolve() != HERE:
            _delete(path)
    with contextlib.suppress(OSError):
        paths.app_root().rmdir()
    return others


def forget_older() -> None:
    """Delete what a run that was cut off while it cleared up had kept: it is not from before the run that begins now."""
    for pattern in (".before-*", ".new-*", ".current"):
        for path in paths.app_root().glob(pattern):
            _delete(path)


def finish() -> None:
    """Delete every version but the current one."""
    for path in paths.app_root().iterdir():
        if path.name not in (current(), paths.current_link().name):
            _delete(path)


def root_package(into: Path) -> tuple[Path, str]:
    """
    The part that runs as root as a package of its own, and its SHA-256: for installing it again when the downloaded package is
    gone. The same bytes every time.
    """
    data = io.BytesIO()
    with gzip.GzipFile(fileobj=data, mode="wb", mtime=0) as zipped, tarfile.open(fileobj=zipped, mode="w", format=tarfile.USTAR_FORMAT) as tar:
        folder = tarfile.TarInfo("root")
        folder.type, folder.mode = tarfile.DIRTYPE, 0o755
        tar.addfile(folder)
        files = {p.name: p.read_bytes() for p in (HERE / "root").iterdir() if p.is_file()}
        files["VERSION"] = (version() + "\n").encode()
        for name in sorted(files):
            member = tarfile.TarInfo(f"root/{name}")
            member.size, member.mode = len(files[name]), 0o644
            tar.addfile(member, io.BytesIO(files[name]))
    path = into / "root.tar.gz"
    path.write_bytes(data.getvalue())
    return path, hashlib.sha256(data.getvalue()).hexdigest()


def remove() -> list[str]:
    """Delete every version and the command. Returns what could not be removed."""
    problems = []
    for path in (paths.app_root(), paths.command()):
        try:
            if path.is_dir() and not path.is_symlink():
                shutil.rmtree(path)
            else:
                path.unlink(missing_ok=True)
        except OSError as error:
            problems.append(f"{path} ({error.strerror})")
    return problems
