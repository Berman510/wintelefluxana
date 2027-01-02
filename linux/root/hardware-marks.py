#!/usr/bin/env python3
"""LTFA: this PC's hardware marks (docs/data-model.md, The hardware mark). Run by root/install, from the checked package: only root can
read the IDs of the system and the mainboard.

Standard input: the database's keys, one per line. Standard output: this PC's mark under each, in the same order, or nothing when the PC has
no usable ID or anything is not as expected. The IDs are used here and nowhere else: not written, not logged, in no message.
The rules are those of ltfa/pcidentity.py, which the user's programs can change and root therefore does not run. The tests compare the two.
"""
import hashlib, hmac, re, sys

IDS = "/sys/class/dmi/id"
KEYS = 256                      # as many as ltfa/rootpart.py sends
KEY = re.compile(r"[0-9a-f]{64}")
UUID = re.compile(r"[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}")
PLACEHOLDERS = ("00020003-0004-0005-0006-000700080009", "12345678-1234-5678-90ab-cddeefaabbcc", "01234567-89ab-cdef-0123-456789abcdef")
NO_SERIAL = re.compile(r"NONE|DEFAULTSTRING|TOBEFILLEDBYOEM|TOBEFILLED|(SYSTEM|BASEBOARD|BOARD|CHASSIS)?SERIALNUMBER|"
                       r"NOT(APPLICABLE|SPECIFIED|AVAILABLE|DEFINED|SET)|UNKNOWN|INVALID|EMPTY|BLANK|NULL|UNDEFINED|OEM")
# Only the letters of ASCII, so that every language gives one answer.
UPPER = {c: c - 32 for c in range(ord("a"), ord("z") + 1)}
LOWER = {c: c + 32 for c in range(ord("A"), ord("Z") + 1)}


def read(name):
    """A text of the firmware, '' when this PC has none. Any other error ends the program: a mark of half the IDs would be a wrong one."""
    try:
        with open(f"{IDS}/{name}", encoding="utf-8", errors="replace") as f:
            return f.read()
    except FileNotFoundError:
        return ""


def message(system_uuid, *board):
    """What is hashed: the system's UUID, else the mainboard's vendor, product and serial number. '' when neither is usable."""
    u = system_uuid.strip(" \t\r\n{}").translate(LOWER)
    if UUID.fullmatch(u):
        # Systems read the first three groups in one byte order or the other: the smaller text counts.
        groups = u.split("-")
        u = min(u, "-".join([bytes.fromhex(g)[::-1].hex() for g in groups[:3]] + groups[3:]))
        digits = u.replace("-", "")
        if digits != digits[:2] * 16 and u not in PLACEHOLDERS:
            return f"wtf-pc-v1\nuuid\n{u}"
    vendor, product, serial = (re.sub(r"[ \t\r\n\f\v]+", " ", s).strip(" ").translate(UPPER) for s in board)
    letters = re.sub("[^A-Z0-9]", "", serial)
    if len(letters) < 4 or len(set(letters)) == 1 or letters in "0123456789" or letters in "1234567890" or NO_SERIAL.fullmatch(letters):
        return ""
    return f"wtf-pc-v1\nboard\n{vendor}\n{product}\n{serial}"


def main():
    keys = sys.stdin.buffer.read(65 * KEYS + 1).decode("ascii", "replace").splitlines()
    if not 0 < len(keys) <= KEYS or not all(map(KEY.fullmatch, keys)):
        sys.exit(1)
    text = message(*map(read, ("product_uuid", "board_vendor", "board_name", "board_serial")))
    if text:
        print(*(hmac.new(bytes.fromhex(k), text.encode(), hashlib.sha256).hexdigest() for k in keys), sep="\n")


if __name__ == "__main__":
    main()
