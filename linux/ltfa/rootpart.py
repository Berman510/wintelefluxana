"""The one step that runs as root: installs, updates and removes what belongs in /opt/ltfa and the two system services.

Any program of the same user can change the user's files at any moment, this one included. So root opens none of them: the package comes
in on standard input, opened with the user's rights, and root checks and unpacks its own copy. The commands below are fixed; only
the expected checksum is added, as an argument. Everything after that is in the package: linux/root/install.

Both ways to install also give this PC's hardware marks (docs/data-model.md, The hardware mark), which only root can make. Every process can
read the arguments of another, so the database's keys do not go there: standard output is a socket of which this program holds the other end.
The keys are in it, one per line, before the step begins. At its end linux/root/hardware-marks.py writes the marks into it, in the same order.
"""
import contextlib
import hashlib
import os
import re
import socket
import subprocess
from collections.abc import Sequence
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import IO

from . import paths

PKEXEC = "/usr/bin/pkexec"
SERVICES = ("ltfa-sensors", "ltfa-frames")
KEY = re.compile(r"[0-9a-f]{64}")       # of the database, and a mark made with it
KEYS = 256                              # as many as are used, and as root/hardware-marks.py takes: they fit in the socket at once
# No variable of the caller's reaches the shell or the tools it starts: TAR_OPTIONS alone could make tar run a program.
SHELL = ("/usr/bin/env", "-i", "PATH=/usr/bin:/usr/sbin", "LC_ALL=C", "/usr/bin/bash", "-pc")

# /opt/.ltfa-new: made new by root and closed to everyone else. One that is there was left by a run that was cut off, as by a power cut,
# and can hold the only copy of the old version: tidy puts that back before it deletes anything. During an installation the old version is
# in it, and a closed terminal or Ctrl-C signals every process at once. So from then on this shell only waits (trap :) and clears up when
# root/install has ended, which decides what to do.
# A signal clears up by itself (end; exit 1): one that comes when the EXIT trap has just begun ends that trap.
# The lock counts only while its file still has its name: a removal deletes it, and a run that had opened it before would not be alone.
INSTALL = """set -euo pipefail; umask 077; d=/opt/.ltfa-new l=/run/ltfa-install.lock
exec 9>$l; { flock -n 9 && [ /proc/self/fd/9 -ef $l ]; } || exit 12
tidy() { [ -e /opt/ltfa ] || [ ! -e $d/old/ltfa ] || mv -T $d/old/ltfa /opt/ltfa && rm -rf $d; }
end() { trap '' HUP INT TERM QUIT PIPE; tidy; }
trap end EXIT; trap 'end; exit 1' HUP INT TERM
tidy; mkdir $d
head -c 300M >$d/package
[ "$(sha256sum <$d/package)" = "$1  -" ] || exit 10
[ "$(tar -tvzf $d/package root | grep -cv '^[-d]')" = 0 ] || exit 13
tar -xzf $d/package -C $d --no-same-owner --no-same-permissions root
trap : HUP INT TERM
bash -p $d/root/install"""

# Once begun it goes on to its end: half a removal helps nobody. The lock file goes last, because from then on others can begin.
REMOVE = """set -eu; umask 077; u=/etc/systemd/system l=/run/ltfa-install.lock
trap '' HUP INT TERM QUIT PIPE
exec 9>$l; { flock -n 9 && [ /proc/self/fd/9 -ef $l ]; } || exit 12
for s in ltfa-sensors ltfa-frames; do
systemctl stop $s.service || :
if systemctl -q is-active $s.service; then exit 1; fi
systemctl disable $s.service || :
rm -f $u/$s.service $u/.$s.service.new $u/multi-user.target.wants/$s.service
done
systemctl daemon-reload || :
rmdir /sys/kernel/tracing/instances/ltfa_frames 2>/dev/null || :
rm -rf /opt/ltfa /opt/.ltfa-new /run/ltfa /run/ltfa-frames $l"""

SET_PASSWORD = "Open Konsole in Desktop Mode, type passwd and choose a password. Then start this again."
REASONS = {
    10: ("changed", "The package does not match its checksum. Download it again."),
    11: ("newer", "A newer version of the system services is installed already. It stays."),
    12: ("busy", "Another installation is running. Wait until it has finished."),
    13: ("changed", "The package contains links or special files, which do not belong in it. Download it again."),
    14: ("download", "The release could not be downloaded from GitHub. Check the connection and try again."),
    15: ("failed", "This is not a version number, for example 2.2.0."),
    16: ("unpublished", "This version is no published release, so the system cannot download it. Give its package: "
                        "{ltfa} setup --package FILE, with its .sha256 beside it."),
    126: ("cancelled", "The password prompt was closed. Nothing was changed."),
    127: ("refused", "The system did not allow it. In Game Mode there is no password prompt: use Desktop Mode. Nothing was changed."),
}


class RootPartError(Exception):
    """The step as root did not happen or did not finish. The message is for people.

    reason: no_password, cancelled, refused, changed, newer, busy, download, unpublished or failed.
    """

    def __init__(self, reason: str, message: str):
        super().__init__(message)
        self.reason = reason


def has_password() -> bool | None:
    """Whether the user has a password, without which the system's prompt can never succeed. None: not known."""
    import pwd      # not on Windows, where only the tests run
    try:
        name = pwd.getpwuid(os.getuid()).pw_name
        answer = subprocess.run(["/usr/bin/passwd", "-S", name], stdin=subprocess.DEVNULL, capture_output=True, text=True,
                                timeout=10, env={"LC_ALL": "C"}).stdout.split()
    except (OSError, KeyError, subprocess.TimeoutExpired):
        return None
    status = answer[1] if len(answer) > 1 and answer[0] == name else ""
    return {"P": True, "PS": True, "NP": False, "L": False, "LK": False}.get(status)


def installed_version() -> str | None:
    """The version of the root part on this PC, or None when there is none (or one from before versions were recorded)."""
    try:
        return Path(paths.ROOT_DIR / "VERSION").read_text(encoding="utf-8").strip() or None
    except OSError:
        return None


def is_there() -> bool:
    """Whether anything of a root part is on this PC, also the prototype's, which has no version."""
    return installed_version() is not None or Path(paths.ROOT_DIR).exists() or any(
        Path(paths.SYSTEM_UNITS_DIR / f"{name}.service").exists() for name in SERVICES)


def service_states() -> dict[str, str]:
    """What systemd says of each root service: active, inactive, failed, ... A service that waits for the collector is active."""
    answer = subprocess.run(["/usr/bin/systemctl", "is-active", *(s + ".service" for s in SERVICES)], stdin=subprocess.DEVNULL,
                            capture_output=True, text=True, timeout=10).stdout.split()
    return dict(zip(SERVICES, answer))


def _privileged() -> list[str]:
    return [] if os.geteuid() == 0 else [PKEXEC]


def _as_root(command: Sequence[str], stdin: IO[bytes] | int = subprocess.DEVNULL, stdout: socket.socket | int = subprocess.DEVNULL) -> None:
    """Run a command as root and wait for its end, also after Ctrl-C: KeyboardInterrupt comes when nothing is being changed any more."""
    prefix = _privileged()
    if prefix and has_password() is False:
        raise RootPartError("no_password", "This account has no password, so the system cannot ask for it. " + SET_PASSWORD)
    try:
        # In a thread, because Ctrl-C only reaches the main one: there, run() would kill the command in the middle of its work. Leaving
        # the "with" waits for it. The command gets the same Ctrl-C from the terminal, and ends or puts the old version back.
        with ThreadPoolExecutor(1) as step:
            done = step.submit(subprocess.run, [*prefix, *command], stdin=stdin, stdout=stdout, stderr=subprocess.PIPE,
                               cwd="/").result()
    except OSError as e:
        raise RootPartError("failed", f"{e.filename or command[0]} could not be started: {e.strerror}") from e
    if done.returncode == 0:
        return
    said = done.stderr.decode("utf-8", "replace").strip().splitlines()[-5:]
    reason, message = REASONS.get(done.returncode, ("failed", f"The system services could not be changed (code {done.returncode})."))
    message = message.replace("{ltfa}", paths.command_name())
    raise RootPartError(reason, "\n".join([message, *said]) if reason in ("failed", "refused", "download") else message)


def _with_marks(command: Sequence[str], stdin: IO[bytes] | int, keys: Sequence[str]) -> list[str]:
    """Run an installation as root, and return this PC's hardware marks as install_root_part does."""
    sent = [k for k in dict.fromkeys(keys) if KEY.fullmatch(k)][:KEYS]
    if not sent:
        _as_root(command, stdin)
        return []
    ours, roots = socket.socketpair()
    with ours, roots:
        ours.sendall("\n".join(sent).encode("ascii"))
        ours.shutdown(socket.SHUT_WR)
        _as_root(command, stdin, roots)
        # All that the step wrote is here by now, so nothing is waited for.
        answer = b""
        ours.setblocking(False)
        with contextlib.suppress(BlockingIOError):
            while part := ours.recv(65536):
                answer += part
    marks = [line for line in answer.decode("ascii", "replace").splitlines() if KEY.fullmatch(line)]
    if len(marks) != len(sent):
        return []
    by_key = dict(zip(sent, marks))
    return [by_key.get(k, "") for k in keys]


def install_root_part(package: Path, sha256: str, keys: Sequence[str] = ()) -> list[str]:
    """
    Install the part of the package that runs as root, or replace an older one. Asks for the password. Raises RootPartError.

    keys: the database's keys for hardware marks, each 64 hexadecimal digits in lowercase, the one that counts first. Returns this PC's
    mark under each, in the same order, '' for a key of another form. Returns an empty list when there are none: the PC has no usable ID,
    or they could not be made, which does not make the installation fail.
    """
    want = sha256.strip().lower()
    if not re.fullmatch(r"[0-9a-f]{64}", want):
        raise RootPartError("changed", "The checksum of the package is not a SHA-256.")
    try:
        with open(package, "rb") as f:
            # Only to spare someone a password for a broken download: what counts is the check that root makes on its copy.
            if hashlib.file_digest(f, "sha256").hexdigest() != want:
                raise RootPartError(*REASONS[10])
            f.seek(0)
            return _with_marks([*SHELL, INSTALL, "ltfa", want], f, keys)
    except OSError as e:
        raise RootPartError("failed", f"The package could not be read: {e.strerror}") from e


def update_root_part(version: str, keys: Sequence[str] = ()) -> list[str]:
    """
    Let /opt/ltfa/update download and install this version of the root part. Asks for the password. Raises RootPartError.
    Keys and marks are as for install_root_part.
    """
    return _with_marks([str(paths.ROOT_UPDATE), version], subprocess.DEVNULL, keys)


def remove_root_part() -> None:
    """Remove the services and everything in /opt/ltfa, also when parts are missing. Asks for the password. Raises RootPartError."""
    _as_root([*SHELL, REMOVE, "ltfa"])
