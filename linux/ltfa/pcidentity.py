"""Which PC is this: the name its data is stored under, the ID that says whose name it is, and the mark that recognises a PC
after a reinstall. The contract is docs/data-model.md (Which PC is this), and tests/fixtures/pc-identity.json holds its cases,
which the Windows setup (src/scripts/PcIdentity.psm1) passes too. The first half of this file reads and writes nothing: what
it needs is given to it.
"""
import hashlib
import hmac
import re
import secrets
import time
import unicodedata
import uuid
from collections.abc import Callable, Iterable, Sequence
from dataclasses import dataclass, replace
from datetime import UTC, datetime, timedelta

from . import http as web
from .influx import quote_string

__all__ = ["Here", "Database", "Key", "KnownPc", "Decision", "Answer", "Option", "Question", "IdentityError", "Cancelled", "Reader",
           "new_id", "name_problem", "propose_name", "hardware_text", "hardware_mark", "select_keys", "same_parts", "same_model",
           "shown", "known_pcs", "decide", "choose", "answer", "read_database", "ensure_key", "registration", "question",
           "stop_message", "because", "looked_back", "cannot_read", "age"]

SCHEMA = 2                              # of the shared cases that these rules were made for
MAX_NAME = 64
SHOWN = 120                             # characters of a text in the database, for people: a longer one names no CPU or GPU
RUNNING = timedelta(seconds=120)        # values this young: something still sends under that name
SHARED = timedelta(days=3)              # registrations are written every day: one this young is of an install that still runs
WAIT = RUNNING.total_seconds() + 1      # seconds to see whether values still arrive: some collectors send only once a minute
POLL = 10
# How many days back an InfluxDB 3 is asked: the first step that it allows. A registration comes once a day, values all the time.
LOOK_BACK = {"registrations": (365, 90, 30, 7, 3, 1), "values": (30, 14, 7, 3, 1)}
_HEX = re.compile(r"[0-9a-f]{64}")
_UUID = re.compile(r"[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}")
_PLACEHOLDERS = ("00020003-0004-0005-0006-000700080009", "12345678-1234-5678-90ab-cddeefaabbcc", "01234567-89ab-cdef-0123-456789abcdef")
_NO_SERIAL = re.compile(r"NONE|DEFAULTSTRING|TOBEFILLEDBYOEM|TOBEFILLED|(SYSTEM|BASEBOARD|BOARD|CHASSIS)?SERIALNUMBER|"
                        r"NOT(APPLICABLE|SPECIFIED|AVAILABLE|DEFINED|SET)|UNKNOWN|INVALID|EMPTY|BLANK|NULL|UNDEFINED|OEM")
_NEVER = datetime.min.replace(tzinfo=UTC)

Reader = Callable[[str], list[dict]]    # an InfluxQL query, answered as Influx.query does


class IdentityError(Exception):
    """Which PC this is could not be decided without somebody to ask, or what was given cannot be done. For people."""


class Cancelled(Exception):
    """The question was closed without an answer."""


@dataclass(frozen=True)
class Here:
    """What is known on this PC."""
    system_name: str
    new_id: str                         # the random ID that a new registration gets
    id: str = ""                        # of the install here, '' without one
    name: str = ""                      # the name that install writes now
    platform: str = "linux"
    marks: tuple[str, ...] = ()         # this PC's hardware mark under every key of the database
    cpu: str = ""
    gpu: str = ""


@dataclass(frozen=True)
class Key:
    key: str
    created: int                        # nanoseconds since 1970


@dataclass(frozen=True)
class Database:
    """What the database holds. registrations: the points of wtf_pc; names: host, lastSeen, cpu and gpu of the data."""
    readable: bool = False
    registrations: Sequence[dict] = ()
    names: Sequence[dict] = ()
    keys: tuple[Key, ...] = ()          # the first is the one for new marks
    problem: str = ""                   # why it could not be read
    failed: bool = False                # not readable now, although the sign-in can read: the look-up did not work
    looked_back: tuple[int, int] | None = None      # InfluxDB 3: the days of registrations and of values it let setup search


@dataclass(frozen=True)
class _Registration:
    id: str
    platform: str
    mark: str
    model: str
    time: datetime | None


@dataclass(frozen=True)
class KnownPc:
    name: str
    id: str = ""
    platform: str = ""                  # windows, linux or other; '' for data that was never registered
    mark: str = ""
    model: str = ""                     # this, cpu and gpu as shown() gives them
    cpu: str = ""                       # of its data, where it was never registered
    gpu: str = ""
    last_seen: datetime | None = None
    running: bool = False               # values arrived in the last two minutes
    current: bool = True                # False: this PC has a newer name
    registrations: tuple[_Registration, ...] = ()       # of every ID that registered the name, newest first

    @property
    def registered(self) -> bool:
        return bool(self.registrations)


@dataclass(frozen=True)
class Decision:
    """
    action: 'keep' the name and ID of this install; 'register' this name with this ID; 'continue': take over another name and
    its ID; 'ask': somebody has to choose one of options, or a new name; 'stop': nobody can be asked, or it cannot be done.
    """
    action: str
    reason: str
    name: str                           # with ask and stop: the new name to propose
    id: str
    options: tuple[str, ...] = ()
    selected: str | None = None         # the preselected option; None: the new name
    running: tuple[str, ...] = ()       # names among them that still get values
    checked: bool = True                # False: the database was not searched
    shared: bool = False                # another install registers this name too: both mix their data


# ---------------------------------------------------------------------- names

def new_id() -> str:
    return str(uuid.uuid4())


def _kind(c: str) -> str:
    return unicodedata.category(c)[0] if c <= "\uffff" else "S"       # as .NET: nothing outside the basic plane is a letter


def name_problem(name: str) -> str:
    """Why this name cannot be given to a PC, as a sentence; '' when it can."""
    if not name:
        return "The name is empty."
    length = len(name.encode("utf-16-le", "surrogatepass")) // 2
    if length > MAX_NAME:
        return f"The name has {length} characters; {MAX_NAME} is the most."
    if not all(_kind(c) in "LMN" or c in "_.-" for c in name):
        return "A name has letters, digits, hyphens, dots and underscores only."
    if _kind(name[0]) not in "LN" or _kind(name[-1]) not in "LMN":
        return "A name starts and ends with a letter or a digit."
    return ""


# Every setup, in whatever language it is written, has to come to the same answer. So capitals are those of the letters a to z
# only, and texts are compared character by character.
_LOWER = {c: c + 32 for c in range(ord("A"), ord("Z") + 1)}
_UPPER = {small: capital for capital, small in _LOWER.items()}


def _fold(text: str) -> str:
    """With A to Z in lowercase, and everything else as it is."""
    return text.translate(_LOWER)


def _trim(text: str) -> str:
    while text and _kind(text[0]) not in "LN":
        text = text[1:]
    while text and _kind(text[-1]) not in "LMN":
        text = text[:-1]
    return text


def propose_name(name: str, pc_id: str, taken: Iterable[str] = ()) -> str:
    """
    The system's own name when nobody has it (in any capitals), else the same with a hyphen and the first four characters of
    the ID, more of them while that is taken too. Each character that a name cannot have becomes a hyphen.
    """
    used = {_fold(t) for t in taken}
    base = _trim("".join(c if _kind(c) in "LMN" or c in "_.-" else "-" for c in name)) or "pc"
    base = _trim(base[:MAX_NAME])
    if _fold(base) not in used:
        return base
    digits = pc_id.replace("-", "")
    one = base
    for n in range(4, len(digits) + 1):
        end = "-" + digits[:n]
        one = _trim(base[:MAX_NAME - len(end)]) + end
        if _fold(one) not in used:
            break
    return one


# ---------------------------------------------------------------------- the hardware mark

def hardware_text(system_uuid: str, board_vendor: str, board_product: str, board_serial: str) -> str:
    """
    What the hardware mark is made of, '' when this PC has no usable ID. Firmware that was never given real values holds zeros,
    counting digits or "To be filled by O.E.M.", the same on thousands of PCs: those count as empty. For the part that runs as
    root, which alone can read these; the text is used at once, and never stored or shown.
    """
    u = _fold(system_uuid.strip(" \t\r\n{}"))
    if _UUID.fullmatch(u):
        # Systems read the first three groups in one byte order or the other: the smaller text counts, so both give one mark.
        groups = u.split("-")
        other = "-".join([bytes.fromhex(g)[::-1].hex() for g in groups[:3]] + groups[3:])
        u = min(u, other)
        bare = u.replace("-", "")
        if bare != bare[:2] * 16 and u not in _PLACEHOLDERS:
            return f"wtf-pc-v1\nuuid\n{u}"
    vendor, product, serial = (re.sub(r"[ \t\r\n\f\v]+", " ", s).strip(" ").translate(_UPPER) for s in (board_vendor, board_product, board_serial))
    letters = re.sub("[^A-Z0-9]", "", serial)
    if len(letters) < 4 or len(set(letters)) == 1 or letters in "0123456789" or letters in "1234567890" or _NO_SERIAL.fullmatch(letters):
        return ""
    return f"wtf-pc-v1\nboard\n{vendor}\n{product}\n{serial}"


def hardware_mark(key: str, text: str) -> str:
    """HMAC-SHA-256 of hardware_text with a key of the database; '' without a text."""
    return hmac.new(bytes.fromhex(key), text.encode(), hashlib.sha256).hexdigest() if text else ""


def select_keys(points: Iterable[dict]) -> tuple[Key, ...]:
    """The database's keys, each once. The first is the one that counts: made first, and of the same nanosecond the smaller."""
    first: dict[str, int] = {}
    for point in points:
        key, made = _fold(_text(point.get("key"))), _whole(point.get("created"))
        if _HEX.fullmatch(key) and made is not None and 0 <= made < 1 << 63:
            first[key] = min(made, first.get(key, made))
    return tuple(Key(k, t) for k, t in sorted(first.items(), key=lambda item: (item[1], item[0])))


# ---------------------------------------------------------------------- CPU and GPU, to recognise a PC

def _part(name: str | None) -> str:
    """Without what differs between the programs that report it: marks, makers, clock, core count, "Processor"."""
    s = re.sub(r"\((r|tm|c)\)|[^\x20-\x7e]", " ", _fold(name or ""))
    s = re.sub(r"\b[0-9]+-core\b", " ", re.sub(r"\bwith radeon\b.*$", "", re.sub(r" @.*$", "", s)))
    drop = {"", "amd", "ati", "intel", "nvidia", "corporation", "cpu", "processor", "graphics"}
    return " ".join(w for w in re.split(r"[^a-z0-9.]+", s) if w not in drop)


def same_parts(cpu: str | None, gpu: str | None, recorded_cpu: str | None, recorded_gpu: str | None) -> bool:
    """Whether the CPU and GPU that stored data names are this PC's: at least one is named, and none differs."""
    named = [(_part(here), _part(was)) for here, was in ((cpu, recorded_cpu), (gpu, recorded_gpu)) if _part(was)]
    return bool(named) and all(here == was for here, was in named)


def same_model(cpu: str | None, gpu: str | None, model: str | None) -> bool:
    """The same for the model of a registration ("CPU; GPU"): at least one is named, and each of them is in this PC."""
    mine = {_part(cpu), _part(gpu)}
    named = [part for part in map(_part, (model or "").split(";")) if part]
    return bool(named) and all(part in mine for part in named)


def shown(text: str, length: int = SHOWN) -> str:
    """
    A text of the database for people. Whoever can write there can put anything into it: control characters (an escape sequence
    clears the screen), line breaks and everything else that is not seen become a space, and a long text is cut.
    """
    plain = "".join(" " if c > "\uffff" or unicodedata.category(c)[0] in "CZ" else c for c in text)      # as .NET, see _kind
    return re.sub(" +", " ", plain).strip(" ")[:length].strip(" ")


# ---------------------------------------------------------------------- the decision

def _text(value: object) -> str:
    return "" if value is None else str(value)


def _whole(value: object) -> int | None:
    if isinstance(value, float) and value.is_integer():
        return int(value)
    return int(str(value)) if re.fullmatch(r"-?[0-9]{1,19}", _text(value)) else None


def _time(value: object) -> datetime | None:
    if isinstance(value, datetime):
        return value
    if not re.match(r"[0-9]{4}-[0-9]{2}-[0-9]{2}T", _text(value)):
        return None
    try:
        at = datetime.fromisoformat(str(value))
    except ValueError:
        return None
    return at if at.tzinfo else at.replace(tzinfo=UTC)


def known_pcs(database: Database, now: datetime) -> list[KnownPc]:
    """
    The PCs a database knows, newest first: one for each name, from the registrations and the names data is stored under. What
    no setup would have written is left out. Of one ID under several names only the newest is current.
    """
    registered: dict[str, dict[str, _Registration]] = {}
    for r in database.registrations:
        name, pc_id, system = _text(r.get("host")), _fold(_text(r.get("id"))), _text(r.get("platform"))
        if name_problem(name) or not _UUID.fullmatch(pc_id):
            continue
        mark = _text(r.get("hardware"))
        one = _Registration(pc_id, system if system in ("windows", "linux", "") else "other", mark if _HEX.fullmatch(mark) else "",
                            shown(_text(r.get("model"))), _time(r.get("time")))
        ids = registered.setdefault(name, {})
        if pc_id not in ids or (ids[pc_id].time or _NEVER) < (one.time or _NEVER):
            ids[pc_id] = one
    data = {_text(n.get("host")): n for n in database.names if not name_problem(_text(n.get("host")))}
    pcs = []
    for name in {**registered, **data}:
        d = data.get(name, {})
        last = _time(d.get("lastSeen"))
        # Whether it still sends is told by its values alone: a registration is written by setup too.
        pc = KnownPc(name, cpu=shown(_text(d.get("cpu"))), gpu=shown(_text(d.get("gpu"))), last_seen=last, running=last is not None and now - last <= RUNNING)
        ids = sorted(registered.get(name, {}).values(), key=lambda r: r.id)
        if ids:
            ids.sort(key=lambda r: r.time or _NEVER, reverse=True)
            r = ids[0]
            pc = replace(pc, id=r.id, platform=r.platform, mark=r.mark, model=r.model, registrations=tuple(ids),
                         last_seen=max((t for t in (last, r.time) if t), default=None))
        pcs.append(pc)
    pcs.sort(key=lambda p: p.name)
    pcs.sort(key=lambda p: p.last_seen or _NEVER, reverse=True)
    seen: set[str] = set()
    for i, pc in enumerate(pcs):
        if pc.id in seen:
            pcs[i] = replace(pc, current=False)
        elif pc.id:
            seen.add(pc.id)
    return pcs


def decide(here: Here, database: Database, now: datetime, *, attended: bool, pc_name: str = "", continue_pc: str = "") -> Decision:
    """Under which name and ID this PC's data goes. One pure function of what is given to it: the table in docs/data-model.md."""
    own = _fold(here.id) if _UUID.fullmatch(_fold(here.id)) else ""
    pc_id, installed, system = own or here.new_id, here.name, here.system_name
    marks = {m for m in here.marks if _HEX.fullmatch(m)}
    pcs = known_pcs(database, now) if database.readable else []

    def is_here(p: KnownPc) -> bool:
        return bool(installed) and p.name == installed
    known = [p for p in pcs if p.current and not is_here(p)]                # those this PC could continue

    def sends(p: KnownPc) -> bool:
        """What the install on this PC writes itself comes from here, not from elsewhere."""
        return p.running and not is_here(p)

    def has(p: KnownPc, its_id: str) -> bool:
        return any(r.id == its_id for r in p.registrations)

    def result(action: str, reason: str, name: str, its_id: str = pc_id, options: Sequence[KnownPc] = (), selected: KnownPc | None = None) -> Decision:
        of = [p for p in pcs if p.name == name]
        # Somebody else registers this name too, every day; or only somebody else did.
        others = [r for p in of for r in p.registrations if r.id != its_id]
        shared = action == "keep" and bool(others) and (not has(of[0], its_id) or any(r.time and now - r.time <= SHARED for r in others))
        return Decision(action, reason, name, its_id, tuple(p.name for p in options), selected.name if selected else None,
                        tuple(p.name for p in [*options, *(of if action == "continue" else ())] if sends(p)), database.readable, shared)

    def find(name: str, exact: bool = False) -> list[KnownPc]:
        """The PCs of a name: the exact spelling first, then those in other capitals."""
        return [p for p in pcs if p.name == name] + [p for p in pcs if not exact and p.name != name and _fold(p.name) == _fold(name)]

    def propose(name: str) -> str:
        return propose_name(name, pc_id, [p.name for p in pcs])

    def whose(p: KnownPc) -> str:
        """Whose hardware a registered PC has. No mark says nothing: then nobody can tell."""
        return "unknown" if not p.mark or not marks else "same" if p.mark in marks else "other"

    def fits(p: KnownPc) -> bool:
        """Whether a PC that nobody can tell about looks like this one, and sends no more."""
        if sends(p):
            return False
        return p.platform == here.platform and same_model(here.cpu, here.gpu, p.model) if p.registered else \
            same_parts(here.cpu, here.gpu, p.cpu, p.gpu)

    def ask(reason: str, name: str, options: Sequence[KnownPc], selected: KnownPc | None = None) -> Decision:
        return result("ask", reason, name, options=options, selected=selected) if attended else result("stop", reason, name, options=options)

    def in_use(name: str, there: list[KnownPc]) -> Decision:
        """A name that somebody registered, or that data is stored under."""
        of = [p for p in there if p.registered]
        rest = [] if marks else [p for p in known if p not in there]        # nothing tells whose it is: the others are listed too
        owner = whose(of[0]) if of else "unknown"
        if owner == "unknown":
            return ask("unregistered-data", propose(name), there + rest, there[0] if fits(there[0]) else None)
        return ask("name-taken" if owner == "other" else "other-platform", propose(name), of + rest)

    # ---- what was given
    if pc_name and name_problem(pc_name):
        return result("stop", "bad-name", propose(system))
    if not database.readable:
        why = "look-up-failed" if database.failed else "not-checked"
        if continue_pc:
            return result("stop", why, propose(system))
        if installed and not pc_name:
            return result("keep" if own else "register", "not-checked", installed)
        if database.failed and not pc_name:
            return ask(why, propose(system), [])
        return result("register", "not-checked", pc_name or system)
    if continue_pc:
        there = find(continue_pc)
        if not there or (len(there) > 1 and there[0].name != continue_pc):
            return result("stop", "not-found", propose(system), options=known)
        its_id = there[0].id or pc_id
        if is_here(there[0]) and its_id == own:
            return result("keep", "own-id", installed)
        return result("continue", "given", there[0].name, its_id)
    if pc_name:
        itself = pc_name == installed
        if itself and own:
            return result("keep", "own-id", installed)
        there = find(pc_name, exact=itself)
        mine = [p for p in there if own and has(p, own)]
        if mine:
            return result("continue", "own-id", mine[0].name)
        of = [p for p in there if p.registered]
        if itself and not of:
            return result("register", "given", pc_name)
        owner = whose(of[0]) if of else "unknown"
        if owner == "same" and of[0].platform == here.platform:
            if sends(of[0]):
                return result("stop", "still-running", propose(pc_name), options=of[:1])
            return result("continue", "same-hardware", of[0].name, of[0].id)
        if owner != "unknown":
            return result("stop", "name-taken" if owner == "other" else "other-platform", propose(pc_name), options=of)
        if there:
            return result("stop", "unregistered-data", propose(pc_name), options=there)
        return result("register", "given", pc_name)

    # ---- an install is here. InfluxDB keeps names in other capitals apart, and so do these installs: only the exact spelling counts
    if installed:
        if own:
            return result("keep", "own-id", installed)
        there = [p for p in find(installed, exact=True) if p.registered]
        if not there:
            return result("register", "upgrade", installed)
        # It is registered with another ID. By this very PC (an ID that was lost): that ID again, and nothing else changes.
        if whose(there[0]) == "same" and there[0].platform == here.platform:
            return result("continue", "same-hardware", installed, there[0].id)
        return in_use(installed, there)
    mine = [p for p in pcs if own and has(p, own)]
    if mine:
        return result("keep", "own-id", mine[0].name)

    # ---- nothing is here
    same = [p for p in known if whose(p) == "same"]
    these, other = [p for p in same if p.platform == here.platform], [p for p in same if p.platform != here.platform]
    if these:
        pick = next((p for p in these if p.name == system), these[0])
        if attended:
            return result("ask", "same-hardware", propose(system), options=these + other, selected=None if pick.running else pick)
        if len(these) > 1 and pick.name != system:
            return result("stop", "several", propose(system), options=these)
        if pick.running:
            return result("stop", "still-running", propose(system), options=[pick])
        return result("continue", "same-hardware", pick.name, pick.id)
    if other:
        return ask("other-platform", propose(system), other)
    there = find(system)
    if there:
        return in_use(system, there)
    if not marks and known and attended:
        return result("ask", "no-hardware-id", propose(system), options=known)
    return result("register", "new", system)


def choose(here: Here, database: Database, now: datetime) -> Decision:
    """For somebody who wants to continue another PC's history: those to choose from (reason 'choose'), or a stop."""
    pcs = known_pcs(database, now) if database.readable else []
    others = [p for p in pcs if p.current and p.name != here.name]
    pc_id = here.id or here.new_id
    return Decision("ask" if others else "stop", "choose" if others else "no-other" if database.readable else "not-checked",
                    propose_name(here.system_name, pc_id, [p.name for p in pcs]), pc_id, tuple(p.name for p in others), None,
                    tuple(p.name for p in others if p.running), database.readable)


# ---------------------------------------------------------------------- the question

@dataclass(frozen=True)
class Option:
    name: str
    label: str
    text: str


@dataclass(frozen=True)
class Question:
    """What a person has to answer: continue one of options, or a name of its own (proposed)."""
    reason: str
    title: str
    text: str
    options: tuple[Option, ...]
    selected: str | None
    proposed: str


@dataclass(frozen=True)
class Answer:
    pc_name: str = ""
    continue_pc: str = ""


def answer(here: Here, database: Database, *, pc_name: str = "", continue_pc: str = "", pick: bool = False,
           ask: Callable[[Question], Answer | None] | None = None, again: Callable[[], Database] | None = None,
           say: Callable[[str], None] = lambda text: None, pause: Callable[[float], None] = time.sleep,
           clock: Callable[[], datetime] = lambda: datetime.now(UTC)) -> Decision:
    """
    The decision carried through: its action is 'keep', 'register' or 'continue'. ask gets the question, without it nobody can
    be asked; None as its answer raises Cancelled. A name that is taken is asked for again. pick: somebody wants to continue
    another PC. again reads the database once more, for when this PC's own last values may be all that is "still sending".
    """
    name, other, answered, waited, quiet = pc_name, continue_pc, False, False, timedelta()
    while True:
        now = clock() + quiet
        d = choose(here, database, now) if pick and not answered else \
            decide(here, database, now, attended=ask is not None, pc_name=name, continue_pc=other)
        if d.action == "ask" and ask:
            q = question(d, known_pcs(database, now), now, database.problem)
            if d.reason == "choose" and database.looked_back:
                q = replace(q, text=f"{q.text} {looked_back(database)}")
            got = ask(q)
            if got is None or not (got.pc_name or got.continue_pc):
                raise Cancelled("Nothing was chosen.")
            name, other, answered = got.pc_name, got.continue_pc, True
            continue
        if d.action not in ("ask", "stop"):
            return d
        if d.reason == "still-running" and not answered and not waited and again:
            # Right after an uninstall this PC's own last values look the same: they stop coming, another install's do not.
            say(f"Values for {d.options[0]} arrived in the last 2 minutes. Waiting until nothing new came for 2 minutes, to see whether "
                "something still sends them.")

            def last(db: Database) -> datetime | None:
                return next((p.last_seen for p in known_pcs(db, now) if p.name == d.options[0]), None)
            waited, left, before, over = True, WAIT, last(database), False
            while not over:
                pause(min(POLL, left))
                left -= POLL
                over = left <= 0 or clock() - before > RUNNING          # taken before the look: what comes later is not missed
                new = again()
                if not new.readable:
                    if over:                    # the old value is out of date by now, but whether a newer one came is not known
                        raise IdentityError(stop_message(d))
                    continue
                database = new
                if (last(new) or before) > before:
                    break
                if over:                        # nobody sends, also when the clock of what was sent is ahead of this one
                    quiet = max(before - clock(), timedelta()) + RUNNING + timedelta(seconds=1)
            continue
        why = stop_message(d, name + other, database.problem)
        if not answered:
            raise IdentityError(why)
        say(why)
        name, other, answered = pc_name, continue_pc, False


def age(last_seen: datetime | None, now: datetime) -> str:
    """When a PC sent last, in words."""
    if last_seen is None:
        return "at an unknown time"
    s = int((now - last_seen).total_seconds())
    if s <= RUNNING.total_seconds():
        return "now"
    n, unit = (s // 60, "minute") if s < 7200 else (s // 3600, "hour") if s < 172800 else (s // 86400, "day")
    return f"{n} {unit}{'' if n == 1 else 's'} ago"


def because(problem: str) -> str:
    """Why the database could not be searched, in brackets; '' when it is not known."""
    text = shown(problem, 200).rstrip(".")
    return f" ({text})" if text else ""


def looked_back(database: Database) -> str:
    """How far back an InfluxDB 3 was searched: a PC that was off for longer does not exist for setup. '' for the others."""
    if not database.looked_back:
        return ""
    return (f"InfluxDB 3 let setup look back {database.looked_back[0]} days for registered PCs and {database.looked_back[1]} days for the data of "
            "others. A PC that sent nothing in that time is not in the list.")


def question(d: Decision, known: Iterable[KnownPc], now: datetime, problem: str = "") -> Question:
    """What a decision with the action 'ask' asks, and what each choice means. problem: why the look-up failed."""
    pcs = {p.name: p for p in known}
    options = []
    for name in d.options:
        p = pcs.get(name) or KnownPc(name)
        about = [f"last seen {age(p.last_seen, now)}", p.model or "; ".join(x for x in (p.cpu, p.gpu) if x),
                 {"windows": "Windows", "linux": "Linux", "": ""}.get(p.platform, "another system")]
        text = ", ".join(x for x in about if x) + (" (still sending)" if name in d.running else "")
        options.append(Option(name, f"Continue {name}", text))
    first = d.options[0] if d.options else ""
    title, text = {
        "choose": ("Continue which PC?", "From now on this PC's data goes on under that name. What it recorded until now stays under its "
                                         "present name; nothing is moved."),
        "same-hardware": ("This PC is known", f"This PC's hardware is in the database as {first}. Continuing adds to its history."),
        "other-platform": ("This PC is known under another system", f"The same hardware is in the database as {first}, with another "
                                                                    "operating system. Most people keep the two apart."),
        "name-taken": ("The name is taken", f"Another PC already stores its data as {first}. Two PCs with one name would mix their data."),
        "unregistered-data": ("There is data under this name", f"The database has data of a PC named {first}. If it is this PC, continue "
                                                               "its history; if not, choose another name."),
        "look-up-failed": ("The database could not be searched", f"The look-up of the PCs it knows failed{because(problem)}. So nobody can tell "
                                                                 "whether it knows this PC from before, or whether another PC has this name: then "
                                                                 "the data of both would mix."),
    }.get(d.reason, ("Is this a new PC?", "Setup cannot read a hardware ID of this PC, so it cannot tell whether the database knows it."))
    if d.running and d.reason != "choose":
        text += f" Values for {', '.join(d.running)} arrived in the last 2 minutes: if another PC or install sends them, their data would mix."
    return Question(d.reason, title, text, tuple(options), d.selected, d.name)


def stop_message(d: Decision, given: str = "", problem: str = "") -> str:
    """Why setup stops, and the options that answer it. given: the name or PC that was given. problem: why the look-up failed."""
    names, one = ", ".join(d.options), d.options[0] if d.options else ""
    wanted = "".join(c if c.isprintable() else "?" for c in given)
    instead = ": --continue-pc needs it" if given else \
        f", or give --pc-name with a name that no other PC has, for example --pc-name {d.name}, to go on without the look-up"
    both = (f"Give --continue-pc {one} if it is this PC (its history goes on), or --pc-name with a name of its own, for example "
            f"--pc-name {d.name}.")
    return {
        "bad-name": f"--pc-name '{wanted}' cannot be used: {name_problem(given)} For example: --pc-name {d.name}.",
        "not-checked": f"--continue-pc needs a look at the database, and no sign-in here can read it{because(problem)}. Give one that can read "
                       "(--influx-read-user or --influx-read-token-file), or Grafana.",
        "look-up-failed": f"The PCs the database knows could not be looked up{because(problem)}, so nobody can tell whether it knows this PC from "
                          f"before, or whether another PC has this name. Run this again{instead}.",
        "no-other": "The database knows no other PC to continue with --continue-pc.",
        "not-found": f"The database has no PC named '{wanted}'{f'. It knows: {names}' if names else ''}.",
        "still-running": f"This PC's hardware is in the database as {one}, and values for that name arrived in the last 2 minutes, so another "
                         f"install may still send them. Stop that one and run this again, or give --continue-pc {one} to continue all the "
                         "same, or --pc-name for a name of its own.",
        "several": f"This PC's hardware is in the database under several names: {names}. Give --continue-pc with the one to continue, or "
                   "--pc-name for a name of its own.",
        "other-platform": f"The same hardware is in the database as {one}, with another operating system. Give --pc-name {d.name} to keep "
                          f"the two apart, or --continue-pc {one} to go on with its history.",
        "name-taken": f"Another PC stores its data as {one}, and two PCs with one name would mix their data. {both}",
        "unregistered-data": f"The database already has data of a PC named {one}, and nothing says whether it is this one. {both}",
    }.get(d.reason, f"Which PC this is could not be decided ({d.reason}). {both}")


# ---------------------------------------------------------------------- the database

def _ask(reader: Reader, major: int, query: str, what: str = "registrations", back: dict[str, int] | None = None) -> list[dict]:
    """
    {time} in a query becomes a limit in time: none, except for InfluxDB 3, which refuses to open too many files at once (there
    are some for every day) and looks only one day back for the values of a tag. There the days of LOOK_BACK are asked for, and
    fewer as long as it says that these are too many files. back keeps how many were answered: the next query starts there.
    """
    back = {} if back is None else back
    if major != 3:
        return reader(query.replace(" {time}", "").replace("{andtime}", ""))
    steps = [days for days in LOOK_BACK[what] if days <= back.get(what, days)]
    for days in steps:
        try:
            rows = reader(query.replace("{time}", f"WHERE time > now() - {days}d").replace("{andtime}", f" AND time > now() - {days}d"))
        except web.ClientError as error:
            if days == steps[-1] or "file limit" not in str(error):
                raise
        else:
            back[what] = days
            return rows
    raise AssertionError


def cannot_read(error: web.ClientError) -> bool:
    """Whether a query failed because this login may not read the data: asking again changes nothing. InfluxDB 2 says "database
    not found" to a token that can only write."""
    return error.status in (401, 403, 404) or bool(re.search(
        r"authoriz|authenticat|forbidden|permission|access denied|database not found|HTTP 40[134]\b", str(error), re.IGNORECASE))


_KEYS = 'SELECT "key", "created" FROM "wtf_pc_key" {time} GROUP BY "host" ORDER BY time DESC LIMIT 50'


def read_database(reader: Reader, major: int, system_name: str = "", gpu: str = "", pause: Callable[[float], None] = time.sleep) -> Database:
    """
    What the database knows about PCs. Only reads. For data under system_name (in any capitals) from before PCs were
    registered, also the CPU and GPU it names; gpu is this PC's, to find it among several. A look-up that fails although the
    login can read is tried once more.
    """
    for again in (True, False):
        try:
            return _read_once(reader, major, system_name, gpu)
        except web.ClientError as error:
            refused = cannot_read(error)
            if refused or not again:
                return Database(problem=shown(str(error), 200), failed=not refused)
        pause(2)
    raise AssertionError


def _read_once(reader: Reader, major: int, system_name: str, gpu: str) -> Database:
    back: dict[str, int] = {}
    names: dict[str, dict] = {}

    def add(name: str, at: object = None) -> None:
        if name:
            one = names.setdefault(name, {"host": name, "lastSeen": None})
            if (new := _time(at)) and (one["lastSeen"] is None or new > one["lastSeen"]):
                one["lastSeen"] = new
    reader("SHOW MEASUREMENTS LIMIT 1")           # a login that can only write fails here, or at the next query
    keys = select_keys(_ask(reader, major, _KEYS, back=back))
    registrations = _ask(reader, major, 'SELECT "id", "platform", "os_name", "hardware", "model", "version" FROM "wtf_pc" {time} '
                                        'GROUP BY "host" ORDER BY time DESC LIMIT 100', back=back)
    for row in _ask(reader, major, 'SHOW TAG VALUES FROM "wtf_sensor", "hwinfo", "wtf_collector_health", "internal_agent" '
                                   'WITH KEY = "host" {time}', "values", back):
        add(_text(row.get("value")))
    # One small measurement of each kind of collector says when a PC sent last.
    for query in ('SELECT last("readings") AS "v" FROM "wtf_collector_health" {time} GROUP BY "host"',
                  'SELECT last("metrics_gathered") AS "v" FROM "internal_agent" {time} GROUP BY "host"'):
        for row in _ask(reader, major, query, "values", back):
            add(_text(row.get("host")), row.get("time"))
    registered = {_text(r.get("host")) for r in registrations}
    for one in names.values():
        if system_name and _fold(one["host"]) == _fold(system_name) and one["host"] not in registered:
            try:
                one["cpu"], one["gpu"] = _recorded_parts(reader, major, one["host"], gpu, dict(back))
            except (web.ClientError, ValueError):
                pass                              # then nothing is preselected
    return Database(True, registrations, list(names.values()), keys, looked_back=(back["registrations"], back["values"]) if major == 3 else None)


def _recorded_parts(reader: Reader, major: int, host: str, gpu: str, back: dict[str, int]) -> tuple[str, str]:
    where = f'WHERE "host" = {quote_string(host)}{{andtime}}'

    def values(measurement: str, tag: str) -> list[str]:
        return [_text(row.get("value")) for row in
                _ask(reader, major, f'SHOW TAG VALUES FROM "{measurement}" WITH KEY = "{tag}" {where}', "values", back)]
    sensors = values("hwinfo", "sensorName")
    cards = values("nvidia_smi", "name") + [m[1].strip() for s in sensors if (m := re.match(r"d?GPU \[#\d+\]: ([^:]+)", s))]
    cpus = [m[1].strip() for s in sensors if (m := re.match(r"CPU \[#0\]: ([^:]+)", s))]
    return next(iter(cpus), ""), next((c for c in cards if _part(c) == _part(gpu)), next(iter(cards), ""))


def _line(measurement: str, host: str, fields: dict[str, str | int], time_ns: int | None) -> str:
    tag = ",host=" + re.sub(r"([,= ])", r"\\\1", host) if host else ""
    values = ",".join(f"{k}={v}i" if isinstance(v, int) else k + '="' + v.replace("\\", "\\\\").replace('"', '\\"') + '"'
                      for k, v in sorted(fields.items()))
    return f"{measurement}{tag} {values}{f' {time_ns}' if time_ns else ''}"


def ensure_key(reader: Reader, write: Callable[[str], None], major: int, host: str,
               pause: Callable[[float], None] = time.sleep) -> tuple[Key, ...]:
    """
    The database's keys for hardware marks, one made when there is none: written, and read again after a moment, so that two
    installs that did this together both take the one that was made first.
    """
    there = select_keys(_ask(reader, major, _KEYS))
    if there:
        return there
    own = Key(secrets.token_hex(32), time.time_ns())
    write(_line("wtf_pc_key", host, {"key": own.key, "created": own.created}, own.created))
    pause(1.5)
    return select_keys([*_ask(reader, major, _KEYS), {"key": own.key, "created": own.created}])


def registration(pc_id: str, system_name: str, version: str, mark: str = "", model: str = "", key: Key | None = None, *,
                 host: str = "", time_ns: int | None = None) -> str:
    """
    The points that register this PC: wtf_pc, and wtf_pc_key with the database's key when it is known. Without host they have no
    tag and no time: that is the text of the file the collector sends again every day (Telegraf adds both). What is not known is
    an empty text: Telegraf drops a point that only has a field more than the one before, so it would wait for a day later on.
    """
    fields: dict[str, str | int] = {"id": pc_id, "platform": "linux", "os_name": system_name, "hardware": mark, "model": model, "version": version}
    lines = [_line("wtf_pc", host, fields, time_ns)]
    if key:
        lines.append(_line("wtf_pc_key", host, {"key": key.key, "created": key.created}, time_ns))
    return "\n".join(lines) + "\n"
