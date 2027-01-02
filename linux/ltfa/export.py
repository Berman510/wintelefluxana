"""Exports: what InfluxDB has of this PC for some hours, as one ZIP of CSV files, to look at elsewhere or to send to somebody.

The files, their columns and the resolution are those of the Windows edition (src/scripts/Diagnostics.psm1, docs/tray.md). There is no
incident report: LTFA records no system events, and the README in the ZIP says so.

SHAREABLE has only the tags and texts that SCHEMA names, and in those whatever belongs to this PC or its person is replaced: names, the
home folder, addresses, serial numbers and sign-ins, in every spelling that Check knows. It cannot know all of them, and readme() says
which not. Then the finished ZIP is read again and searched for all of it, as a second look at what nobody took it out of. When that finds
something, or cannot know what to look for, nothing is saved. FULL has every tag and text of these measurements, and is searched for sign-ins only. The registrations of PCs
(wtf_pc, wtf_pc_key) are in neither.

Everything goes row by row, and a file is compressed when it is done: an export needs little memory, and on the disk not much more than
the largest of its files. It is made in a hidden folder beside the finished ones and moved when it is complete and checked.
Nobody is asked anything here. What goes wrong is raised as Error, a sentence for people.
"""
import base64
import contextlib
import csv
import getpass
import glob
import hashlib
import http.client
import io
import ipaddress
import json
import os
import re
import shutil
import socket
import tempfile
import threading
import time
import unicodedata
import urllib.error
import urllib.request
import zipfile
from collections.abc import Callable, Iterable, Iterator
from contextlib import AbstractContextManager
from dataclasses import asdict, dataclass, field
from datetime import UTC, datetime, timedelta
from functools import lru_cache
from itertools import accumulate
from pathlib import Path
from typing import Any, BinaryIO, TextIO
from urllib.parse import quote, urlencode, urlsplit

from . import collector, paths, program, setup
from . import http as web
from . import settings as store
from .grafana import Grafana
from .influx import Influx, quote_ident, quote_string

try:
    import fcntl
    import pwd
except ImportError:      # not Linux: only the tests run here
    fcntl = pwd = None

__all__ = ["Error", "Export", "run", "folder", "parse_time"]

HOURS = 24                          # the longest export
ROWS = 1_000_000                    # of a measurement, as recorded
SERIES = 3000                       # of a measurement, as mean and max
BYTES, ALL_BYTES = 600 * 1024 ** 2, 2 * 1024 ** 3       # that InfluxDB sends for one measurement, and for all
TIMEOUT, DEADLINE = 600, 45 * 60    # seconds for InfluxDB to begin an answer, and for the whole export
FREE = 1024 ** 3                    # bytes that must be free on the drive, before it and during it
KEPT = 10                           # finished exports
REMOVED = "<removed>"


@dataclass(frozen=True)
class Kind:
    """What a shareable export has of a measurement besides its numbers."""
    tags: tuple[str, ...] = ()
    text: tuple[str, ...] = ()
    dense: bool = False             # many readings every 10 seconds: a longer time is exported as mean and max


# As in Diagnostics.psm1, without what only Windows records, and with memory and uptime, which come from Telegraf here.
SCHEMA = {
    "wtf_sensor": Kind(("component", "sensor", "reading", "unit", "source", "coreIndex", "thread", "logicalIndex", "cstate", "ccd", "cpuIndex",
                        "gpuIndex", "gpuKind", "chip", "fan", "lane", "engine", "instance", "lhmSensor", "rail", "probe", "header", "name",
                        "dimmSlot", "driveId", "op", "addonVendor", "process", "hwinfoReading"), dense=True),
    "wtf_collector_health": Kind(("source",), ("state",)),
    "cpu": Kind(("cpu",)),
    "mem": Kind(),
    "system": Kind(),
    "diskio": Kind(("name",)),
    "internal_agent": Kind(("version", "go_version", "wtf_collector")),
    "internal_write": Kind(("output", "version", "wtf_collector")),
    "wtf_annotation": Kind(("category", "kind")),
    "wtf_benchmark": Kind(("session", "status"), ("coverage_source", "gpu_selection", "sampled_fps_note", "telemetry_window")),
    "wtf_benchmark_span": Kind(("session", "status")),
    "wtf_downtime": Kind(("kind",)),
    "wtf_collection_pause": Kind(("scope",)),
}


class Error(Exception):
    """Nothing was exported. The message is for people, and never repeats what was found."""


# The words of _Failed.
FAILURES = ("InfluxDB's answer was cut off", "InfluxDB answered HTTP", "InfluxDB did not answer", "InfluxDB reported a query error",
            "unexpected response from InfluxDB")


class _Failed(Exception):
    """One measurement could not be read. Only the kind of failure, as it goes into the export: a server's words can hold addresses."""


# ---------------------------------------------------------------------- what is asked for

@dataclass(frozen=True)
class Plan:
    start: datetime
    end: datetime
    seconds: int                    # of an interval with one mean and max, 0: every value

    @classmethod
    def of(cls, start: float, end: float) -> "Plan":
        length = end - start
        if length <= 0:
            raise Error("The end of the window must be after its start.")
        if end > time.time() + 60:
            raise Error("The end of the window is in the future.")
        if length > HOURS * 3600:
            raise Error(f"The window is {length / 3600:.1f} hours: export at most {HOURS} hours at a time.")
        seconds = 0 if length <= 15 * 60 + 1 else 10 if length <= 3604 else 60 if length <= 6 * 3600 + 4 else 300
        return cls(datetime.fromtimestamp(start, UTC), datetime.fromtimestamp(end, UTC), seconds)


@dataclass
class Result:
    """One measurement. status: ok, empty, truncated by a limit, failed, or absent: InfluxDB has none of that name."""
    name: str
    status: str = "ok"
    resolution: str = "as recorded"
    rows: int = 0
    series: int | None = None
    firstTime: str | None = None
    lastTime: str | None = None
    rowLimitReached: bool = False
    byteLimitReached: bool = False
    seriesLimitReached: bool = False
    failure: str | None = None


def _iso(at: datetime) -> str:
    return at.strftime("%Y-%m-%dT%H:%M:%S.") + f"{at.microsecond // 1000:03d}Z"


def make_query(name: str, pc: str, plan: Plan, tags: Iterable[str], fields: dict[str, str], full: bool, major: int) -> tuple[str, dict[str, str], bool]:
    """The InfluxQL for one measurement; the columns to write, each with the kind of its values (time, tag, adapter, session, number,
    text); and whether it is of means and maxima. Each column is named, so that nothing comes that is not to be exported."""
    kind = SCHEMA[name]
    numbers = sorted(f for f, type_ in fields.items() if type_ != "string")
    texts = sorted(f for f, type_ in fields.items() if type_ == "string")
    there = set(tags)
    if full:
        tags = sorted(there)
    else:
        tags, texts = [t for t in kind.tags if t in there], [t for t in kind.text if t in texts]
    rules = {"sensor": "adapter", "session": "session"}
    columns = {"time": "time", **{t: rules.get(t, "tag") for t in tags}}
    where = f"\"host\" = {quote_string(pc)} AND time >= '{_iso(plan.start)}' AND time < '{_iso(plan.end)}'"
    if kind.dense and plan.seconds and numbers:
        columns |= {f"{function}_{f}": "number" for function in ("mean", "max") for f in numbers}
        chosen = ", ".join(f"{function}({quote_ident(f)}) AS {quote_ident(f'{function}_{f}')}" for f in numbers for function in ("mean", "max"))
        groups = ", ".join([f"time({plan.seconds}s)", *map(quote_ident, tags)])
        limit = f" SLIMIT {SERIES}" if major < 3 else ""            # InfluxDB 3 has none
        return f'SELECT {chosen} FROM "{name}" WHERE {where} GROUP BY {groups} fill(none){limit}', columns, True
    columns |= {**dict.fromkeys(numbers, "number"), **dict.fromkeys(texts, "text")}
    # A query for tags alone gets no rows: then a field is asked for that is not written.
    chosen = ", ".join(map(quote_ident, [*(numbers + texts or sorted(fields)[:1]), *tags]))
    return f'SELECT {chosen} FROM "{name}" WHERE {where} ORDER BY time ASC LIMIT {ROWS}', columns, False


# ---------------------------------------------------------------------- reading InfluxDB

class _Counted(io.RawIOBase):
    """An answer as it comes, up to a number of bytes."""

    def __init__(self, answer: BinaryIO, most: int, stop: threading.Event):
        self._answer, self._most, self._stop, self.bytes, self.cut = answer, most, stop, 0, False

    def readable(self) -> bool:
        return True

    def readinto(self, buffer: Any) -> int:
        if self._stop.is_set():
            raise Error("The export was cancelled. Nothing was saved.")
        left = self._most - self.bytes
        if left <= 0:
            self.cut = True
            return 0
        try:
            data = self._answer.read(min(len(buffer), left))
            if not data and getattr(self._answer, "length", None):
                raise _Failed("InfluxDB's answer was cut off")
        except (OSError, http.client.HTTPException, ValueError):
            raise _Failed("InfluxDB's answer was cut off") from None
        buffer[:len(data)] = data
        self.bytes += len(data)
        return len(data)


class Source:
    """InfluxDB with a sign-in of this install that can read: its own, or Grafana's through the datasource."""

    def __init__(self, major: int, ask: Callable[[str], list[dict]], address: str, headers: dict[str, str]):
        self.major, self.ask, self._address, self._headers = major, ask, address, headers

    def stream(self, query: str) -> AbstractContextManager[BinaryIO]:
        """The answer as CSV, while it comes."""
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), web._Stay, urllib.request.HTTPSHandler(context=web.tls_context()))
        try:
            return opener.open(urllib.request.Request(self._address + "&q=" + quote(query, safe=""), headers=self._headers), timeout=TIMEOUT)
        except urllib.error.HTTPError as error:
            error.close()
            raise _Failed(f"InfluxDB answered HTTP {error.code}") from None
        except (OSError, http.client.HTTPException, ValueError):
            raise _Failed("InfluxDB did not answer") from None


def connect(settings: store.Settings, secrets: store.Secrets) -> Source:
    """The first sign-in that can read, in the order of setup._reader()."""
    major, problem = settings.influx_major, None
    database = urlencode({"db": settings.database}, quote_via=quote)
    parts = "&epoch=ms&chunked=true&chunk_size=10000"       # InfluxDB sends rows as it has them, and need not keep them all in memory
    for login in (secrets.influx_read, secrets.influx_write):
        if not login and major > 1:
            continue
        client = Influx(settings.influx_url, login.user, login.password, login.token, settings.org, major=major, timeout=60)

        def ask(query: str, client: Influx = client) -> list[dict]:
            return client.query(settings.database, query)
        try:
            ask(setup._probe(major))
        except web.ClientError as error:
            problem = problem or error
            continue
        if major >= 3:
            return Source(major, ask, f"{client.url}/api/v3/query_influxql?{database}&format=csv",
                          {"Authorization": f"Bearer {login.token}", "Accept": "text/csv"})
        return Source(major, ask, f"{client.url}/query?{database}{parts}", {**client._auth(major), "Accept": "application/csv"})
    if settings.grafana_url and settings.datasource_uid and secrets.grafana and major < 3:
        login = secrets.grafana
        with contextlib.suppress(web.ClientError):
            grafana = Grafana(settings.grafana_url, login.token, login.user, login.password)
            ask = setup._through_grafana(grafana, login, settings)
            ask(setup._probe(major))
            return Source(major, ask, f"{grafana.root}/api/datasources/proxy/uid/{quote(settings.datasource_uid, safe='')}/query?{database}{parts}",
                          {"Authorization": grafana._authorization, "Accept": "application/csv"})
    raise Error(f"InfluxDB cannot be read: {problem or 'no sign-in on this PC can do it.'} Nothing was saved.")


# ---------------------------------------------------------------------- CSV

def _time(text: str) -> str:
    """Milliseconds since 1970 (1.x, 2.x) or a time as text (3.x, in UTC)."""
    try:
        if text.isdecimal():
            return _iso(datetime(1970, 1, 1, tzinfo=UTC) + timedelta(milliseconds=int(text)))
        return _iso(datetime.fromisoformat(text))
    except (ValueError, OverflowError):
        raise _Failed("unexpected response from InfluxDB") from None


# What is no text: a number, a yes or no, a time, and a benchmark's id without its name.
VALUE = re.compile(r"\d{4}-\d\d-\d\dT[\d:.]+Z|\d{8}-\d{4,6}|[+-]?\d+(?:\.\d+)?(?:e[+-]?\d+)?|true|false|nan|[+-]?inf", re.IGNORECASE)
ADAPTER = re.compile(r"nic\[adapter \d+\]")


def no_formula(text: str) -> str:
    """A text that a spreadsheet would run gets an apostrophe. A number stays one."""
    if text[:1] in ("=", "+", "-", "@", "\t", "\r") and text and not re.fullmatch(r"[+-](\d+\.?\d*|\.\d+)([eE][+-]?\d+)?", text):
        return "'" + text
    return text


def _quoted(text: str) -> str:
    if any(c in text for c in ',"\r\n') or text[:1] == " " or text[-1:] == " ":
        return '"' + text.replace('"', '""') + '"'
    return text


def _tags(text: str) -> dict[str, str]:
    """InfluxDB's column "tags": k=v,k=v, escaped as in line protocol."""
    found = {}
    for part in re.findall(r"(?:\\.|[^,\\])+", text, re.S):
        key, _, value = re.match(r"((?:\\.|[^=\\])*)(=?)(.*)", part, re.S).groups()
        found[re.sub(r"\\(.)", r"\1", key, flags=re.S)] = re.sub(r"\\(.)", r"\1", value, flags=re.S)
    return found


def transform(lines: Iterable[str], out: TextIO, columns: dict[str, str], clean: Callable[[str], str] | None, most: int,
              cut: Callable[[], bool] = lambda: False) -> dict[str, Any]:
    """
    InfluxDB's CSV as a file of the export: DiagCsv.Transform. clean takes out of a text what is this PC's, None for a full export. cut:
    whether the answer was ended by a limit, and its last row may be half a one. Returns rows, series, first and last time, and full:
    there were more than most rows.
    """
    csv.field_size_limit(16 * 1024 ** 2)
    out.write(",".join(map(_quoted, columns)) + "\n")
    found: dict[str, Any] = {"rows": 0, "series": 0, "first": None, "last": None, "full": False}
    reader = csv.reader(lines)
    try:
        header = next(reader, None)
        if not header:
            return found
        if header == ["error"]:
            raise _Failed("InfluxDB reported a query error")
        # 1.x and 2.x begin each row with the measurement's name and its tags; a tag called name is among those.
        first = 1 if header[:2] == ["name", "tags"] else 0
        at = {name: i for i, name in reversed([*enumerate(header)][first:])}
        if "time" not in at:
            raise _Failed("unexpected response from InfluxDB")
        adapters: dict[str, str] = {}
        series: set[tuple[str, ...]] = set()

        @lru_cache(maxsize=50_000)                  # the same few values come again and again
        def written(rule: str, text: str, game: str = "") -> str:
            if clean and rule == "session":
                text = re.sub(r"^(\d{8}-\d{6})-.*", r"\1", text, flags=re.S)         # the rest is made of the benchmark's name
            if clean and rule == "adapter" and text.startswith("nic["):
                return adapters.setdefault(text, f"nic[adapter {len(adapters) + 1}]")
            if clean and rule == "adapter" and text.startswith("other[presentmon_") and REMOVED in clean(game):
                return f"other[presentmon_{REMOVED}]"           # made of the program's name, without the letters that are not ASCII
            return _quoted(no_formula(clean(text) if clean else text))
        tags_of = lru_cache(maxsize=10_000)(_tags)
        where = [(name, rule, at.get(name)) for name, rule in columns.items()]
        is_tag = [rule in ("tag", "adapter", "session") for rule in columns.values()]
        row = next(reader, None)
        while row is not None:
            after = next(reader, None)
            if after is None and cut():
                break
            if row and row != [""] and row[at["time"]:at["time"] + 1] != ["time"]:       # a new part can begin with the header again
                if len(row) != len(header):
                    raise _Failed("unexpected response from InfluxDB")
                if found["rows"] >= most:
                    found["full"] = True
                    break
                tags = tags_of(row[at["tags"]]) if "tags" in at else {}
                game = tags.get("process", "") if "process" not in at else row[at["process"]]
                values = []
                for name, rule, i in where:
                    text = tags.get(name, "") if i is None else row[i]
                    # A field can have been a text once, and is called a number all the same.
                    values.append(_time(text) if rule == "time" else text if rule == "number" and VALUE.fullmatch(text) else
                                  written(rule, text, game if rule == "adapter" else ""))
                series.add(tuple(v for v, yes in zip(values, is_tag) if yes))
                found["first"] = min(found["first"] or values[0], values[0])
                found["last"] = max(found["last"] or values[0], values[0])
                found["rows"] += 1
                out.write(",".join(values) + "\n")
            row = after
    except (csv.Error, UnicodeDecodeError):
        raise _Failed("unexpected response from InfluxDB") from None
    found["series"] = len(series)
    return found


def measurement(source: Source, name: str, pc: str, plan: Plan, file: Path, clean: Callable[[str], str] | None, most_bytes: int,
                stop: threading.Event) -> tuple[Result, int]:
    """One measurement to one file, which is only there when it has rows. Returns how it went and how many bytes InfluxDB sent."""
    result, counted = Result(name), None
    try:
        try:
            fields = {row["fieldKey"]: row["fieldType"] for row in source.ask(f"SHOW FIELD KEYS FROM {quote_ident(name)}")}
            tags = [row["tagKey"] for row in source.ask(f"SHOW TAG KEYS FROM {quote_ident(name)}")] if fields else []
        except web.ClientError as error:
            raise _Failed(f"InfluxDB answered HTTP {error.status}" if error.status >= 300 else "InfluxDB reported a query error" if error.status
                          else "InfluxDB did not answer") from None
        if not fields:
            result.status = "absent"
            return result, 0
        query, columns, means = make_query(name, pc, plan, tags, fields, clean is None, source.major)
        if means:
            result.resolution = f"mean and max per {plan.seconds} s"
        with source.stream(query) as answer, open(file, "w", encoding="utf-8", newline="") as out:
            counted = _Counted(answer, most_bytes, stop)
            data = io.BufferedReader(counted, 1 << 16)
            if data.peek(1)[:1] == b"{":
                _no_rows(data.read(1 << 20))
                found = {"rows": 0, "series": 0, "first": None, "last": None, "full": False}
            else:
                # At most 360 intervals of each series: this limit is for an answer that is not as it should be.
                found = transform(io.TextIOWrapper(data, encoding="utf-8", newline=""), out, columns, clean, SERIES * 400 if means else ROWS,
                                  lambda: counted.cut)
        result.rows, result.firstTime, result.lastTime = found["rows"], found["first"], found["last"]
        result.byteLimitReached = counted.cut
        result.rowLimitReached = found["full"] or (not means and found["rows"] >= ROWS)
        if means:
            result.series, result.seriesLimitReached = found["series"], found["series"] >= SERIES
        if not result.rows:
            result.status = "empty"
        elif result.rowLimitReached or result.byteLimitReached or result.seriesLimitReached:
            result.status = "truncated"
    except _Failed as error:
        result = Result(name, "failed", result.resolution, failure=str(error))
    if result.status in ("empty", "failed"):
        file.unlink(missing_ok=True)
    return result, counted.bytes if counted else 0


def _no_rows(data: bytes) -> None:
    """Instead of CSV, InfluxDB may answer with JSON: an error, or no rows."""
    try:
        answer = json.loads(data)
        first = (answer.get("results") or [{}])[0]
    except (ValueError, AttributeError, LookupError):
        raise _Failed("unexpected response from InfluxDB") from None
    if answer.get("error") or first.get("error"):
        raise _Failed("InfluxDB reported a query error")
    if first.get("series"):
        raise _Failed("unexpected response from InfluxDB")


# ---------------------------------------------------------------------- what identifies this PC

# Accounts that many people have: a name that says nothing about one of them, and that exports hold for other reasons.
EVERYBODYS = re.compile(r"admin|administrator|root|user|users|guest|default|telegraf|influx|influxdb|grafana|ltfa|ltfa_admin|kapacitor|homeassistant|"
                        r"hassio|pcmetrics|metrics|wintelefluxana|reader|writer|readonly|read|write|monitor|monitoring|deck|steam|steam deck user|"
                        r"steamos|gamer|bazzite|linux|localhost|localhost\.localdomain|127(\.\d+){3}|::1|0\.0\.0\.0", re.IGNORECASE)
# What firmware writes when there is no serial number.
NO_SERIAL = re.compile(r"to be filled.*|default string|system serial number|chassis serial number|base board serial number|none|n/?a|unknown|"
                       r"not (specified|available|applicable)|o\.?e\.?m\.?|([0fx])\2*|0123456789.*|123456789.*", re.IGNORECASE)
# Of anybody, and never in a shareable export.
PATTERNS = (
    ("an e-mail address", "@", re.compile(r"[a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,}", re.IGNORECASE)),
    ("an IPv6 address", ":", re.compile(r"(?<![0-9a-f:.])(?:(?:[0-9a-f]{1,4}:){7}[0-9a-f]{1,4}|(?:[0-9a-f]{1,4}:){1,6}(?::[0-9a-f]{1,4}){1,6}|"
                                        r"(?:[0-9a-f]{1,4}:){2,7}:|::(?:[0-9a-f]{1,4}:)+[0-9a-f]{1,4}|(?:[0-9a-f]{0,4}:){2,7}\d{1,3}(?:\.\d{1,3}){3})"
                                        r"(?:%[\w.-]+)?(?![0-9a-f:])", re.IGNORECASE)),
    ("a MAC address", "", re.compile(r"(?<![0-9a-f])[0-9a-f]{2}([:-])[0-9a-f]{2}(?:\1[0-9a-f]{2}){4}(?![0-9a-f])", re.IGNORECASE)),
    ("a private network address", ".", re.compile(r"(?<![0-9.])(?:0*10\.\d{1,3}|0*192\.0*168|0*172\.0*(?:1[6-9]|2\d|3[01])|0*169\.0*254)"
                                                    r"(?:\.\d{1,3}){2}(?![0-9.])")),
    ("a home folder", "/", re.compile(r"(?<![\w])/(?:var/)?home/[^/\s\"',<]+", re.IGNORECASE)),
    ("a GPU UUID", "", re.compile(r"\bGPU-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f-]+", re.IGNORECASE)),
    ("a credential", "", re.compile(r"\b(?:bearer|basic)\s+[a-z0-9+/=._-]{16,}|glsa_\w{8,}|\b(?:password|passwd|api[_-]?key|secret)\s*[=:]\s*\S+",
                                    re.IGNORECASE)),
)
_V4 = re.compile(r"(?<![0-9])(\d{1,3})([.\-_])(\d{1,3})\2(\d{1,3})\2(\d{1,3})(?![0-9])")


@dataclass
class Identity:
    """What to look for, each with its kind. Only ever compared with, and never shown or written."""
    names: list[tuple[str, str]] = field(default_factory=list)          # found inside of longer words too, unless they are short: _patterns()
    whole: list[tuple[str, str]] = field(default_factory=list)          # serial numbers and ids: found only on their own
    addresses: set[ipaddress.IPv4Address | ipaddress.IPv6Address] = field(default_factory=set)
    macs: set[str] = field(default_factory=set)                         # 12 digits
    secrets: list[tuple[str, str]] = field(default_factory=list)

    def name(self, kind: str, value: str | None) -> None:
        """One that says who or what it is."""
        if (value := (value or "").strip()) and not EVERYBODYS.fullmatch(value):
            self.names.append((kind, value))

    def serial(self, value: str | None) -> None:
        value = (value or "").strip()
        # Not "1234" or "00010": numbers like that are among the values of sensors.
        if len(value) >= (6 if re.search(r"[^\W\d_]", value) and re.search(r"\d", value) else 9) and not NO_SERIAL.fullmatch(value):
            self.whole.append(("a serial number", value))

    def server(self, url: str) -> None:
        host = urlsplit(url).hostname or ""
        try:
            address = ipaddress.ip_address(host)
            if not (address.is_loopback or address.is_unspecified):
                self.addresses.add(address)
        except ValueError:
            self.name("a server's name", host)

    def secret(self, kind: str, value: str | None) -> None:
        if value := (value or "").strip():
            self.secrets.append((kind, value))


def identify(settings: store.Settings, secrets: store.Secrets, pc: store.Pc) -> Identity:
    """All of this PC and install. Raises OSError when something cannot be read that must be known; what may be missing is passed over."""
    found, root = Identity(), collector.test_root()

    def there(pattern: str) -> Iterator[str]:
        """The texts of files that not every PC has, and that only root may read on some."""
        for path in sorted(glob.glob(root + pattern)):
            with contextlib.suppress(OSError):
                yield Path(path).read_text(encoding="utf-8", errors="replace").strip()

    for name in (pc.name, socket.gethostname(), *there("/etc/hostname"), *(m[1] for t in there("/etc/machine-info")
                                                                         if (m := re.search(r'^PRETTY_HOSTNAME="?([^"\n]*)', t, re.M)))):
        found.names += [("the PC's name", part) for part in {name, name.split(".")[0]} if part and part.lower() != "localhost"]
    account = pwd.getpwuid(os.getuid()) if pwd else None
    found.name("the user's name", account.pw_name if account else getpass.getuser())
    full_name = account.pw_gecos.split(",")[0] if account else ""
    # A program can have only one word of it in its name. One of two letters is in too many others.
    for name in (full_name, *(word for word in NO_LETTERS.split(full_name) if _weight(word) > 2)):
        found.name("the user's name", name)
    for home in {paths.home().as_posix(), account.pw_dir if account else ""} - {"", "/"}:
        found.name("the home folder", home.strip("/"))

    # IPv4: the kernel's table of its own addresses, which every user can read.
    table = Path(root + "/proc/net/fib_trie").read_text(encoding="ascii")
    found.addresses |= {ipaddress.ip_address(a) for a in re.findall(r"\|-- ([\d.]+)\n\s+/32 host LOCAL", table)}
    for text in there("/proc/net/if_inet6"):
        found.addresses |= {ipaddress.IPv6Address(int(line.split()[0], 16)) for line in text.splitlines()}
    found.addresses = {a for a in found.addresses if not a.is_loopback}
    for pattern in ("/sys/class/net/*/address", "/sys/class/net/*/phy80211/macaddress", "/sys/class/bluetooth/*/address"):
        found.macs |= {mac for text in there(pattern) if re.fullmatch(r"[0-9a-f]{12}", mac := re.sub(r"[:-]", "", text.lower())) and mac.strip("0f")}

    for pattern in ("/sys/class/nvme/*/serial", "/sys/block/*/serial", "/sys/block/*/device/serial", "/sys/block/*/wwid", "/sys/block/*/device/wwid",
                    "/sys/class/dmi/id/*serial", "/sys/class/dmi/id/product_uuid", "/sys/class/power_supply/*/serial_number"):
        for text in there(pattern):
            found.serial(text)
    for text in there("/run/udev/data/*"):
        for value in re.findall(r"^E:(?:ID_SERIAL_SHORT|ID_WWN|ID_WWN_WITH_EXTENSION|ID_FS_UUID|ID_PART_ENTRY_UUID|ID_PART_TABLE_UUID)=(.+)$", text, re.M):
            found.serial(value)
    for text in (*there("/etc/machine-id"), *there("/proc/sys/kernel/random/boot_id")):
        found.whole.append(("an id of this PC", text))

    for url in (settings.influx_url, settings.grafana_url, settings.link):
        found.server(url)
    found.name("an InfluxDB organization", settings.org)
    for server, login in (("InfluxDB", secrets.influx_write), ("InfluxDB", secrets.influx_read), ("Grafana", secrets.grafana)):
        found.name(f"{server}'s user name", login.user)
        found.secret(f"{server}'s password", login.password)
        found.secret(f"{server}'s token", login.token)
        if login.password:
            found.secret(f"{server}'s password", base64.b64encode(f"{login.user}:{login.password}".encode()).decode())
    for account_ in settings.accounts:
        found.name("InfluxDB's user name", account_)
    for place in (paths.influxdb_data_dir() / "secrets", paths.grafana_data_dir() / "secrets", collector.secrets_dir()):
        for file in place.iterdir() if place.is_dir() else ():
            if not file.name.endswith("user"):
                found.secret("a password", file.read_text(encoding="utf-8"))
    for value in (pc.key, pc.mark, pc.id):                  # setup's own, which are in no export
        found.secret("this PC's registration", value)
    return found


# What a name is recognised by: its letters and digits. Case, what is between them and how they are escaped make no difference, and a letter
# that is not ASCII can be written in three ways: without its accent, as two letters, or left out, as in the ids of sensors. A name and a
# text are brought into the same three forms (_forms), and where they share one, it is the name: whichever of the two was written how.
# Where neither shows the letter any more, as in m_ller for a mueller, they are compared more loosely (_Loose).
LIKE = str.maketrans({"æ": "ae", "œ": "oe", "ø": "o", "ł": "l", "đ": "d", "ð": "d", "þ": "th", "ı": "i"})       # no accents, for Unicode
AS_TWO = str.maketrans({"ä": "ae", "ö": "oe", "ü": "ue", "ø": "oe", "å": "aa", "đ": "dj"})
TWO = re.compile("a[ae]+|oe+|ue+|dj+|ss|th")         # the same, and after another letter that is written so
MISSING = re.compile("[acdegilnorstuyz\x80-\U0010ffff]{1,2}|dj|th")       # what can be left out: letters that are common with an accent
ESCAPED = re.compile(r"(?:%[0-9a-f]{2})+|(?:\\u[0-9a-f]{4})+|[^\x00-\x7f]{2,}", re.IGNORECASE)     # or UTF-8 that was read as something else
NO_LETTERS = re.compile(r"[\s!-@\[-`{-~\u2019]+")       # between the words of a person's name
GONE = "\0"                         # stands for REMOVED, letter by letter, while a text is searched: no name goes across it
ASCII = str.maketrans({c: " " for c in map(chr, range(1, 128)) if not c.isalnum()})
DROPPED, LEFT_OUT, WORDS = 0, 2, 3  # the first two are places in _forms()
SHORT_END = r"s?(?!\w)"             # of a short name: Tims Game


@lru_cache(maxsize=10_000)
def _letters(text: str) -> str:
    """Small letters without accents, ss for ß, and a space for each other character; nothing for an accent by itself."""
    text = unicodedata.normalize("NFKD", unicodedata.normalize("NFKD", text).casefold())
    text = "".join(c for c in text if not unicodedata.combining(c)).casefold().translate(LIKE)
    return "".join(c if c.isalnum() or c == GONE else " " for c in text)


def _forms(characters: Iterable[str]) -> tuple[list[str], list[str], list[str]]:
    """The letters of each character in the three ways: without accents, as two letters, and with a gap for what is not ASCII."""
    characters = list(characters)
    dropped = [_letters(c) for c in characters]
    return dropped, [_letters(c.casefold().translate(AS_TWO)) for c in characters], [found if c.isascii() else " " for c, found in zip(characters, dropped)]


def _meaning(run: str) -> str:
    """What a run of ESCAPED stands for. Raises ValueError when it is only itself."""
    if run[0] == "\\":
        return json.loads(f'"{run}"')
    if run[0] != "%":
        return b"".join(bytes([ord(c)]) if ord(c) < 256 else c.encode("cp1252") for c in run).decode()
    data = bytes.fromhex(run.replace("%", ""))
    try:
        return data.decode()
    except UnicodeDecodeError:
        return data.decode("cp1252", "replace")             # Latin-1 and more


def _escapes(text: str) -> dict[int, tuple[int, str]]:
    """Where something may be escaped: its end and what it means, by its beginning."""
    found = {}
    for run in ESCAPED.finditer(text):
        with contextlib.suppress(ValueError):
            found[run.start()] = run.end(), _meaning(run[0])
    return found


def _characters(text: str, meant: dict[int, tuple[int, str]] | None = None) -> list[tuple[str, int, int]]:
    """Each character, composed, and the place in the text it is from. meant: _escapes(), to read them as what they mean."""
    found, at, meant = [], 0, meant or {}
    while at < len(text):
        end, part = meant.get(at, (at + 1, text[at]))
        for c in part:
            if unicodedata.combining(c) and found:          # an accent belongs to the letter before it
                found[-1] = unicodedata.normalize("NFC", found[-1][0] + c), found[-1][1], end
            else:
                found.append((c, at, end))
        at = end
    return found


def _apart(characters: list[tuple[str, int, int]]) -> list[tuple[str, int, int]]:
    """With a space before each word that only a capital letter begins: TimLauncher is "Tim Launcher"."""
    found = []
    for i, (c, begin, end) in enumerate(characters):
        before, after = characters[i - 1][0] if i else "", characters[i + 1][0] if i + 1 < len(characters) else ""
        if c.isupper() and (before.islower() or before.isupper() and after.islower()):
            found.append((" ", begin, begin))
        found.append((c, begin, end))
    return found


def _readings(text: str, words: bool = False) -> Iterator[tuple[int, str, list[tuple[int, int]] | None]]:
    """The forms of a text, each with the place in the text that its letters are from (None: the same). Twice when something in it may be
    escaped: in "100%declan" it is not, although "%de" looks like it. words: also as WORDS, with those apart that only capitals divide."""
    def read(characters: list[tuple[str, int, int]]) -> Iterator[tuple[int, str, list[tuple[int, int]]]]:
        seen = set()
        for form, letters in enumerate(_forms(c for c, _, _ in characters)):
            if (joined := "".join(letters)) not in seen:
                seen.add(joined)
                yield form, joined, [(begin, end) for (_, begin, end), found in zip(characters, letters) for _ in found]
    words = words and text != text.lower()
    if text.isascii():
        yield DROPPED, text.lower().translate(ASCII), None
    for meant in ({}, _escapes(text)):
        new = bool(meant) or not text.isascii()             # else it was read above
        if new or words and not meant:
            characters = _characters(text, meant)
            if new:
                yield from read(characters)
            if words and len(apart := _apart(characters)) > len(characters):
                yield from ((WORDS, letters, places) for form, letters, places in read(apart) if form != LEFT_OUT)


def _patterns(value: str, whole: bool = False) -> set[str]:
    """
    For a name, in a text as _readings() gives it. Its parts may have anything that is no letter between them, or nothing, and from 6
    letters on so may all its letters: a PC called annasdeck is found in "Annas Deck". whole, and a name of less than 4 letters: only on
    its own, because it is a part of many words; the name may have an s then, from 2 letters on. Letters without capitals count twice: of
    Chinese, Japanese and Korean two are a name, and the next word follows without a space.
    A name of digits only counts on its own too, and with less than 4 of them not at all: every export is full of such numbers.
    """
    found = set()
    for form, letters in enumerate(_forms(c for c, _, _ in _characters(value))):
        parts = "".join(letters).split()
        name = "".join(parts)
        if len(name) < (4 if name.isdecimal() else 3 if form == LEFT_OUT and not value.isascii() else 1):
            continue
        pattern = " *".join(parts if len(name) < 6 or name.isdecimal() else name)
        if whole or name.isdecimal() or len(name) == 1:
            pattern = rf"(?<!\w){pattern}(?!\w)"
        elif _weight(name) < 4:
            pattern = rf"(?<!\w){pattern}{SHORT_END}"
        found.add(pattern)
    return found


def _weight(name: str) -> int:
    """How many letters it has, where those without capitals count twice."""
    return sum(2 if unicodedata.category(c) == "Lo" else 1 for c in unicodedata.normalize("NFC", name))


def _one(text: str) -> str:
    """One letter for each two that are written for one."""
    return TWO.sub(lambda m: "ß" if m[0] == "ss" else m[0][0], text)


class _Loose:
    """
    A name whose letters may be missing in a text, or be one there and two here. That is a guess, so it counts only on its own, and with
    at least 3 letters and half of the name there. A gap is for one or two letters that can have an accent; at the ends of the name only
    for one that is written as two, or an e: "max" is no "maxi". short: _one(), or str for a name in which the two letters are two.
    """

    def __init__(self, value: str, short: Callable[[str], str]):
        parts = _letters(value).split() or [""]
        self._short, self.name = short, "".join(map(short, parts))
        # Where words of the text may follow each other without a letter missing: as in _patterns().
        self._ends = set(range(len(self.name) + 1)) if len(self.name) >= 6 else {0, *accumulate(len(short(p)) for p in parts)}
        first, last = TWO.match(parts[0]), re.search(f"(?:{TWO.pattern}|e)$", parts[-1])
        self._starts = {0, len(short(first[0][:2])) if first else 0}
        self._last = len(self.name) - (len(short(last[0])) if last else 0)

    def find(self, letters: str) -> Iterator[tuple[int, int]]:
        for run in re.finditer(f"[^{GONE}]+", letters):
            words = [(run.start() + m.start(), run.start() + m.end(), self._short(m[0])) for m in re.finditer("[^ ]+", run[0])]
            for i, (begin, _, _) in enumerate(words):
                at, seen = set(), 0                         # how far the words until now can go in the name
                for _, end, word in (words[j] for j in range(i, len(words))):       # no copy: a text can have many
                    at = {p + len(word) for p in (self._after(at) if seen else self._starts) if self.name.startswith(word, p)}
                    seen += len(word)
                    if not at:
                        break
                    if max(at) >= self._last and 2 * seen >= len(self.name) and end - begin >= 3:
                        yield begin, end

    def _after(self, at: set[int]) -> set[int]:
        """Where the next word can begin."""
        return (at & self._ends) | {p + n for p in at for n in (1, 2) if MISSING.fullmatch(self.name[p:p + n])}


def _address_forms(address: ipaddress.IPv4Address | ipaddress.IPv6Address) -> set[str]:
    if address.version == 4:
        parts = str(address).split(".")
        return {mark.join(p) for mark in ".-_" for p in (parts, [f"{int(x):03d}" for x in parts])} | {f"{int(address):08x}", f"0x{int(address):x}", str(int(address))}
    return {text.replace(":", mark).strip("_-") for mark in ":_-" for text in (str(address), address.exploded)} | {f"{int(address):032x}"}


class Check:
    """Finds what belongs to this PC in a text, and takes it out. Both by the same rules: what is found can be taken out."""

    def __init__(self, identity: Identity, full: bool):
        secrets = [(kind, form) for kind, value in identity.secrets
                   for form in {value, quote(value, safe=""), json.dumps(value)[1:-1], value.replace('"', '""')}]
        # One of digits only is no part of a longer number, and with less than 4 it cannot be told from others, as with names. short: it can
        # be in LTFA's own numbers, times and checksums by chance.
        self._secrets = [(kind, re.compile(rf"(?<!\d){form}(?!\d)" if form.isdecimal() else re.escape(form)), form.isdecimal() or len(form) < 8)
                         for kind, form in secrets if len(form) > 3 or not form.isdecimal()]
        self._full, self._own = full, {a for a in identity.addresses if a.version == 4}
        found = {pattern: kind for values, whole in ((identity.names, False), (identity.whole, True)) for kind, value in values
                 for pattern in _patterns(value, whole)} | {" *".join(mac): "a MAC address" for mac in identity.macs}
        self._names = [(kind, re.compile(pattern)) for pattern, kind in found.items()]
        self._any = re.compile("|".join(found) or r"(?!)")
        self._short = any(pattern.endswith(SHORT_END) for pattern in found)
        self._loose = [(kind, loose) for value, kind in {value: kind for kind, value in identity.names}.items()
                       for loose in {loose.name: loose for loose in (_Loose(value, str), _Loose(value, _one))}.values()
                       if not loose.name.isdecimal()]
        forms = {form for address in identity.addresses for form in _address_forms(address)}
        self._addresses = re.compile(rf"(?<![^\W_])(?:{'|'.join(map(re.escape, sorted(forms, key=len, reverse=True)))})(?![^\W_])" if forms else r"(?!)",
                                     re.IGNORECASE)
        # Those that a column of numbers can hold. Shorter ones are there by chance.
        self._numbers = {text: kind for kind, text in [*secrets, *([] if full else [*identity.whole, *(("a MAC address", m) for m in identity.macs),
                                                                                      *(("a network address", f) for f in forms)])]
                         if text.isdecimal() and len(text) >= 8}

    def _called(self, text: str) -> Iterator[tuple[int, int, str]]:
        """Where a name is in a text, from, to and its kind."""
        for form, letters, places in _readings(text.replace(REMOVED, GONE * len(REMOVED)), self._short):
            found = []
            if self._any.search(letters):
                # A gap is there for a letter: without one in it, "mon" is no name in "Pokémon".
                found = [(*match.span(), kind) for kind, pattern in self._names for match in pattern.finditer(letters) if form != LEFT_OUT or " " in match[0]]
            if form == DROPPED:
                found += [(*span, kind) for kind, loose in self._loose for span in loose.find(letters)]
            for begin, end, kind in found:
                yield (begin, end, kind) if places is None else (places[begin][0], places[end - 1][1], kind)

    def clean(self, text: str) -> str:
        """The text with all of it replaced."""
        text = unicodedata.normalize("NFC", text)
        for _, secret, _ in self._secrets:
            text = secret.sub(REMOVED, text)
        kept, at = [], 0
        for begin, end, _ in sorted(self._called(text)):
            if begin >= at:
                kept += text[at:begin], REMOVED
            at = max(at, end)
        text = "".join(kept) + text[at:]
        text = self._addresses.sub(REMOVED, text)
        for _, _, pattern in PATTERNS:
            text = pattern.sub(REMOVED, text)
        text = _V4.sub(lambda m: REMOVED if self._is_own(m) else m[0], text)
        # Without what was between them, two parts can be one more: then nothing of it stays.
        return REMOVED if self.find(text) else text

    def _is_own(self, match: re.Match) -> bool:
        numbers = [int(match[i]) for i in (1, 3, 4, 5)]
        return max(numbers) < 256 and bool({ipaddress.IPv4Address(bytes(n)) for n in (numbers, numbers[::-1])} & self._own)

    def find(self, text: str, own: bool = False) -> tuple[str, int] | None:
        """The first thing in a text that must not be there, as its kind and its place. own: a text that LTFA writes, whose numbers, times
        and checksums are no names."""
        text = text.replace(REMOVED, GONE * len(REMOVED))               # the word itself is nobody's name
        others = OWN_VALUE.sub(lambda m: " " * len(m[0]), text) if own else text
        for kind, secret, short in self._secrets:
            if match := secret.search(others if short else text):
                return kind, match.start()
        if self._full:
            return None
        if called := min(self._called(others), default=None):
            return called[2], called[0]
        if match := self._addresses.search(text):
            return "a network address", match.start()
        for kind, needs, pattern in PATTERNS:
            if needs in text and (match := pattern.search(text)):
                return kind, match.start()
        for match in _V4.finditer(text):
            if self._is_own(match):
                return "a network address", match.start()
        return None

    def find_number(self, text: str) -> str | None:
        """The kind of what a number (VALUE) is besides, if anything."""
        return self._numbers.get(text.lstrip("+-").partition(".")[0])


# ---------------------------------------------------------------------- the second look

OWN_VALUE = re.compile(rf"(?<!\w)(?:[0-9a-f]{{64}}|{VALUE.pattern})(?!\w)", re.IGNORECASE)


def _own_words() -> set[str]:
    """Every word that LTFA itself writes into an export, whatever happened in it. A PC or a person may be called like one of them, as Mark or
    Bench, whose letters are in wtf_benchmark. Such a word stays: it is the same in the export of every PC, and says nothing about this
    one. In what was recorded the name is taken out all the same."""
    now, words = datetime.now(UTC), set()
    every = [Result(name, status, failure=why) for name in SCHEMA for status in ("ok", "empty", "truncated", "failed", "absent") for why in FAILURES]
    for full in (False, True):
        for seconds in (0, 10, 60, 300):
            plan = Plan(now, now, seconds)
            text = " ".join((readme(plan, every, full, program.version()), json.dumps(manifest(plan, every, [], full, program.version())), _name(plan, full)))
            words |= _words(OWN_VALUE.sub(" ", text))                   # the times of now are not those of the export
    return words | _words("README.txt manifest.json metrics csv zip name bytes sha256")


def check_archive(path: Path, check: Check, name: str) -> None:
    """Read a finished ZIP again and search it, its files' names and its own name. Raises Error when something must not be in it."""
    own = _own_words()

    def refuse(kind: str, where: str, line: int) -> None:
        raise Error(f"The privacy check found {kind} in {where}, line {line}. Nothing was saved.")

    def look(text: str, where: str, more: set[str] = frozenset()) -> None:
        """At a text that LTFA wrote: without its own words, and more."""
        text = re.sub(r"\w+", lambda m: " " if m[0].lower() in own or m[0].lower() in more else m[0], text)
        if found := check.find(text, own=True):
            refuse(found[0], where, 1 + text.count("\n", 0, found[1]))
    look(name, "the file's name")
    with zipfile.ZipFile(path) as archive:
        for entry in archive.namelist():
            if not re.fullmatch(r"README\.txt|manifest\.json|metrics/[a-z_]+\.csv", entry):
                raise Error("The privacy check found a file that does not belong there. Nothing was saved.")
            look(entry, "a file's name")
            with io.TextIOWrapper(archive.open(entry), encoding="utf-8", newline="") as file:
                if not entry.startswith("metrics/"):
                    look(file.read(), entry)
                    continue
                rows = csv.reader(file)
                header = ",".join(next(rows, []))
                look(header, entry, _words(header))
                seen = {""}                                             # the same few texts come again and again
                for row in rows:
                    for cell in row:
                        if cell in seen:
                            continue
                        if VALUE.fullmatch(cell):
                            kind = check.find_number(cell)
                        else:
                            kind = None if ADAPTER.fullmatch(cell) else (check.find(cell) or (None,))[0]
                            if len(seen) < 50_000:
                                seen.add(cell)
                        if kind:
                            refuse(kind, entry, rows.line_num)


def _words(text: str) -> set[str]:
    return {word.lower() for word in re.findall(r"\w+", text) if not word.isdecimal()}


# ---------------------------------------------------------------------- the ZIP

def readme(plan: Plan, results: list[Result], full: bool, version: str) -> str:
    """What the export is, for whoever opens it."""
    lines = [f"LTFA diagnostics export ({version}), export schema 1, from a Linux PC", "",
             f"Window: {plan.start:%Y-%m-%dT%H:%M:%SZ} to {plan.end:%Y-%m-%dT%H:%M:%SZ} (UTC). All times in the CSV files are UTC.",
             "Resolution: " + (f"sensor readings (wtf_sensor): the mean and the max per {plan.seconds} seconds (columns mean_<field>, max_<field>); "
                               "everything else as recorded" if plan.seconds else "every sample as collected"),
             "System events were not recorded: LTFA does not read the system's log. That there are none here does not mean that nothing",
             "  happened. There is no incident report either."]
    if full:
        lines += ["Privacy: FULL. Everything that is recorded for this PC in the window: its name, the names of its network adapters, all tags and",
                  "  texts, serial numbers of drives where Telegraf recorded them, the names of games, the names and notes of benchmarks, and",
                  "  markers with their text. For your own analysis. Do not post it publicly. It was checked only for the passwords and tokens of",
                  "  this install. Not in it: the registration of this PC, which LTFA uses to know it again."]
    else:
        lines += ["Privacy: SHAREABLE. Kept: hardware telemetry (sensor and reading names, drive models, versions, counters), memory and uptime,",
                  "  the kinds and times of markers, the time and results of benchmarks, and the names of the games' programs.",
                  "  Left out: notes and the text of markers, the names of benchmarks, and the names of network adapters, which are numbered.",
                  f"  In what is kept, {REMOVED} stands for what a check found of this PC: its name and its network addresses, and those of",
                  "  its servers; the account's name, home folder and full name, and each word of the full name with at least 3 letters; the",
                  "  serial numbers of its parts that the account can read; and the passwords and tokens of this install. What makes no",
                  "  difference: capitals; the usual ways to write a letter with an accent; spaces and punctuation between the words of a",
                  "  name, and in a name of 6 letters and more between any of its letters. E-mail addresses, private network addresses, MAC",
                  "  addresses and home folders of anybody are replaced too. The finished file was searched for all of it once more before it",
                  "  was saved.",
                  "  What the check cannot find: nicknames, and the names of other people; a part of the PC's or the account's name by itself; a",
                  "  name that is shortened, misspelled or in another alphabet, or that lost letters; a name of 2 or 3 letters inside a longer",
                  "  word, unless an s or a capital letter shows its end; a name of 2 or 3 letters right before a number, as in Tim2; a name of",
                  "  up to 5 letters that is written as more words than it has, as J. Doe for jdoe; a name or a password of 1 to 3 digits; very",
                  "  short serial numbers, and those that only an administrator can read. An account's name that many have, such as user, stays.",
                  "  A word that happens to be spelled like one of the names is replaced as well.",
                  "  So look through the names of the programs (the column process) before you publish this file."]
    lines += ["", "Files",
              "  metrics/<name>.csv  One file per measurement: time (UTC), then tags, then fields.",
              "                      wtf_sensor: one row per sensor reading: value, with component, sensor, reading, unit and the tags that",
              "                      tell instances apart. wtf_collector_health: each gather of the collector.",
              "                      mem: memory. system: load and uptime. cpu: load per core. diskio: drives.",
              "                      A text that starts with = + - or @ and is not a number has a leading apostrophe, so that a",
              "                      spreadsheet does not run it as a formula.",
              "  manifest.json       Per measurement: status, resolution, rows, first and last time, limits reached; the SHA-256 of every file."]
    if cut := [f"{r.name} (up to {r.lastTime})" for r in results if r.status == "truncated"]:
        lines += ["", f"CUT SHORT by a limit (not complete evidence for the window): {', '.join(cut)}. Export a shorter window for all of it."]
    if failed := [f"{r.name} ({r.failure})" for r in results if r.status == "failed"]:
        lines += ["", f"Not exported (the query failed): {'; '.join(failed)}"]
    if empty := [r.name for r in results if r.status in ("empty", "absent")]:
        lines += ["", f"No data in the window: {', '.join(empty)}"]
    return "\r\n".join(lines) + "\r\n"


def manifest(plan: Plan, results: list[Result], files: list[dict[str, Any]], full: bool, version: str) -> dict[str, Any]:
    """The same for programs. The keys are those of a Windows export, so that whoever reads one can read the other."""
    return {"product": "ltfa", "kind": "diagnostics", "schemaVersion": 1, "version": version, "generatedUtc": f"{datetime.now(UTC):%Y-%m-%dT%H:%M:%SZ}",
            "privacy": "full" if full else "shareable", "startUtc": f"{plan.start:%Y-%m-%dT%H:%M:%SZ}", "endUtc": f"{plan.end:%Y-%m-%dT%H:%M:%SZ}",
            "hwinfoResolution": f"Sensor readings: {plan.seconds}s mean and max" if plan.seconds else "raw",
            "limits": {"rowsPerMeasurement": ROWS, "hwinfoSeries": SERIES, "bytesPerQuery": BYTES, "bytesTotal": ALL_BYTES}, "reportFailed": None,
            "systemEvents": "not recorded", "measurements": [asdict(r) for r in results], "files": files}


def _name(plan: Plan, full: bool) -> str:
    return f"ltfa-diagnostics-{'full' if full else 'shareable'}-{plan.start.astimezone():%Y%m%d-%H%M}-custom"


def folder() -> Path:
    return paths.data_dir() / "exports"


@contextlib.contextmanager
def _alone() -> Iterator[None]:
    """One at a time. The system releases the lock of a process that has ended."""
    paths.private_dir(folder())
    with open(folder() / ".lock", "a", encoding="utf-8") as file:
        if fcntl:
            try:
                fcntl.flock(file, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except OSError:
                raise Error("Another export is running: wait for it to finish.") from None
        yield


@dataclass(frozen=True)
class Export:
    """A finished one."""
    path: Path
    bytes: int
    sha256: str
    truncated: tuple[str, ...]          # measurements that a limit cut short
    failed: tuple[str, ...]             # measurements that InfluxDB did not give

    def text(self) -> str:
        """For people: where it is, and what is not in it."""
        lines = [f"The export is saved: {self.path}"]
        if self.truncated:
            lines.append(f"Cut short by a limit, so it is not complete: {', '.join(self.truncated)}. Export a shorter time for all of it.")
        if self.failed:
            lines.append(f"Not exported, because InfluxDB did not give it: {', '.join(self.failed)}.")
        return "\n".join(lines)


def run(start: float, end: float, full: bool, report: Callable[[str], None] = lambda text: None, stop: threading.Event | None = None) -> Export:
    """Save the ZIP of this time (seconds since 1970) in folder(). report: what it is doing, in some words. stop ends it. What it returns
    may be incomplete: its text() says so."""
    plan, stop = Plan.of(start, end), stop or threading.Event()
    settings, pc = store.load_settings(), store.load_pc()
    if not settings or not pc:
        raise Error(setup._not_installed())
    with _alone():
        for left in folder().glob(".work-*"):                   # of an export that was cut short
            shutil.rmtree(left)
        work = Path(tempfile.mkdtemp(prefix=".work-", dir=folder()))
        try:
            return _make(plan, full, settings, pc, work, report, stop)
        except OSError as error:
            raise Error(f"The export could not be written ({error.strerror or type(error).__name__}). Nothing was saved.") from None
        finally:
            shutil.rmtree(work, ignore_errors=True)


def _make(plan: Plan, full: bool, settings: store.Settings, pc: store.Pc, work: Path, report: Callable[[str], None], stop: threading.Event) -> Export:
    deadline, secrets = time.monotonic() + DEADLINE, store.load_secrets()
    try:
        check = Check(identify(settings, secrets, pc), full)
    except (OSError, ValueError, KeyError) as error:
        why = error.strerror if isinstance(error, OSError) else ""
        raise Error(f"The privacy check cannot run: what identifies this PC could not be read ({why or type(error).__name__}). Nothing was saved.") from None
    _room(work)
    report("connecting to InfluxDB")
    source = connect(settings, secrets)
    results: list[Result] = []
    files: list[dict[str, Any]] = []
    received, version = 0, program.version()
    made = work / "export.zip"
    with zipfile.ZipFile(made, "x", zipfile.ZIP_DEFLATED) as archive:
        def add(name: str, file: Path) -> None:
            with open(file, "rb") as data:
                files.append({"name": name, "bytes": file.stat().st_size, "sha256": hashlib.file_digest(data, "sha256").hexdigest()})
            entry = zipfile.ZipInfo(name, time.gmtime()[:6])                 # nothing of the file on this disk
            entry.compress_type = zipfile.ZIP_DEFLATED
            with open(file, "rb") as data, archive.open(entry, "w", force_zip64=True) as out:
                shutil.copyfileobj(data, out, 1 << 20)
            file.unlink()
        for name in SCHEMA:
            if stop.is_set():
                raise Error("The export was cancelled. Nothing was saved.")
            if time.monotonic() > deadline:
                raise Error(f"The export took longer than {DEADLINE // 60} minutes: export a shorter window. Nothing was saved.")
            if received >= ALL_BYTES:
                raise Error(f"InfluxDB sent more than {ALL_BYTES // 1024 ** 3} GB for this window: export a shorter one. Nothing was saved.")
            _room(work)
            report(f"reading {name}")
            file = work / f"{name}.csv"
            result, size = measurement(source, name, pc.name, plan, file, None if full else check.clean, min(BYTES, ALL_BYTES - received), stop)
            received += size
            results.append(result)
            if file.exists():
                add(f"metrics/{name}.csv", file)
        failed = tuple(r.name for r in results if r.status == "failed")
        if failed and not any(r.rows for r in results):
            raise Error(f"Nothing could be read: {next(r.failure for r in results if r.failure)}. Nothing was saved.")
        text = work / "text"
        text.write_text(readme(plan, results, full, version), encoding="utf-8", newline="")
        add("README.txt", text)
        text.write_text(json.dumps(manifest(plan, results, files, full, version), indent=2), encoding="utf-8")
        add("manifest.json", text)
    report("checking the file for what identifies this PC" if not full else "checking the file for passwords")
    base = _name(plan, full)
    check_archive(made, check, base + ".zip")
    with open(made, "rb+") as data:
        digest = hashlib.file_digest(data, "sha256").hexdigest()
        os.fsync(data.fileno())
    target, number = folder() / f"{base}.zip", 2
    while target.exists():
        target, number = folder() / f"{base}-{number}.zip", number + 1
    size = made.stat().st_size
    made.replace(target)
    others = (p for p in folder().glob("*.zip") if p != target)         # never the new one, also when the clock was set back
    for old in sorted(others, key=lambda p: p.stat().st_mtime, reverse=True)[KEPT - 1:]:
        old.unlink(missing_ok=True)
    return Export(target, size, digest, tuple(r.name for r in results if r.status == "truncated"), failed)


def _room(place: Path) -> None:
    if shutil.disk_usage(place).free < FREE:
        raise Error(f"Less than {FREE // 1024 ** 3} GB is free on the drive of {folder()}: free some space first. Nothing was saved.")


# ---------------------------------------------------------------------- times as people type them

DAYS = ("monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday")
UNITS = {"s": 1, "sec": 1, "second": 1, "m": 60, "min": 60, "minute": 60, "h": 3600, "hr": 3600, "hour": 3600, "d": 86400, "day": 86400, "w": 604800,
         "week": 604800}


def parse_time(text: str, now: datetime | None = None) -> float:
    """
    Seconds since 1970 of a time as the Windows tray understands it: now, 30 minutes ago, half an hour ago, today, yesterday at 10pm, last
    monday 22:30, noon, or 2026-12-08 21:14. A time of day alone is the most recent one. Raises ValueError with a sentence.
    """
    now = now or datetime.now()
    words = " ".join(text.lower().split())
    if not words:
        raise ValueError('Type a time, for example "30 minutes ago" or "yesterday at 10pm".')
    if len(words) > 60:
        raise ValueError("That is longer than any time.")
    if words == "now":
        return now.timestamp()
    if words == "half an hour ago":
        return now.timestamp() - 1800
    if match := re.fullmatch(r"(\d{1,5}|an?|one) ?([a-z]+) ago", words):
        unit = UNITS.get(match[2]) or UNITS.get(match[2].removesuffix("s"))
        if unit:
            count = int(match[1]) if match[1].isdecimal() else 1
            # Days are days of the calendar, also when the clocks were changed in between.
            return (now - timedelta(seconds=count * unit)).timestamp() if unit >= 86400 else now.timestamp() - count * unit
    day_, time_ = rf"(today|yesterday|(?:last )?(?:{'|'.join(DAYS)}))", r"(noon|midnight|\d{1,2}(?::\d{2}){0,2} ?(?:am|pm|a\.m\.|p\.m\.)?)"
    match = re.fullmatch(f"{day_}(?:,? (?:at )?{time_})?", words)
    day, at = match.groups() if match else (None, None)
    if not match and (match := re.fullmatch(f"(?:at )?{time_}(?: {day_})?", words)):
        at, day = match.groups()
    if day or (at and not at.isdecimal()):
        seconds = _time_of_day(at) if at else 0
        found = datetime(now.year, now.month, now.day)
        if day == "yesterday":
            found -= timedelta(days=1)
        elif day and day != "today":
            back = (now.weekday() - DAYS.index(day.removeprefix("last "))) % 7
            found -= timedelta(days=7 if back == 0 and day.startswith("last ") else back)
        found = found.replace(hour=seconds // 3600, minute=seconds // 60 % 60, second=seconds % 60)
        if not day and found > now:
            found -= timedelta(days=1)
        return found.timestamp()
    with contextlib.suppress(ValueError, OverflowError, OSError):
        if re.match(r"\d{4}-\d", words):
            return datetime.fromisoformat(words.upper()).timestamp()
    raise ValueError(f'"{text.strip()}" is not a time LTFA understands. Try "30 minutes ago", "yesterday at 10pm", "last monday 22:30" or '
                     '"2026-12-08 21:14".')


def _time_of_day(text: str) -> int:
    """Seconds since midnight."""
    if text in ("noon", "midnight"):
        return 12 * 3600 if text == "noon" else 0
    match = re.fullmatch(r"(\d{1,2})(?::(\d{2}))?(?::(\d{2}))?(am|pm)?", text.replace(".", "").replace(" ", ""))
    hour, minute, second, half = int(match[1]), int(match[2] or 0), int(match[3] or 0), match[4]
    if minute > 59 or second > 59 or (not 1 <= hour <= 12 if half else hour > 23):
        raise ValueError(f"'{text}' is not a time of day.")
    return ((hour % 12 + (12 if half == "pm" else 0)) if half else hour) * 3600 + minute * 60 + second
