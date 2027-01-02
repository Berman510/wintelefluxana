"""Benchmarks: a named, timed run of a game, so that runs before and after a change can be compared.

The values, their names and how they are calculated are those of the Windows edition (src/scripts/Benchmark.psm1, docs/benchmarks.md),
and so is what goes to InfluxDB: the measurements wtf_benchmark and wtf_benchmark_span. Every frame comes from the reports of
ltfa-frames.py, where Windows has a PresentMon capture, and the rest from the sensor values in InfluxDB.

ltfa-frames keeps only its last reports, so run() copies them to the benchmark's folder as they come. What is missing there is named in
the result and never made up. The folder (paths.data_dir()/benchmarks/<id>) has session.json, written before anything is sent, and
frames.jsonl, which is written to or touched every second: when it stops, the benchmark was cut short, and finish() closes it there.
The time of day counts only for when a benchmark began. Its length and its frames follow from clocks that nobody sets.
Nobody is asked anything here. What goes wrong is raised as Error, a sentence for people.
"""
import contextlib
import json
import math
import os
import re
import shutil
import threading
import time
import unicodedata
from array import array
from bisect import bisect_right
from collections import Counter
from collections.abc import Callable, Iterable, Iterator
from dataclasses import dataclass, field
from datetime import UTC, datetime, timedelta
from decimal import ROUND_HALF_UP, Decimal
from itertools import accumulate
from pathlib import Path
from typing import Any

from . import collector, paths, program, setup
from . import http as web
from . import settings as store
from .influx import Influx, quote_string

try:
    import fcntl
except ImportError:      # not Linux: only the tests run here
    fcntl = None

__all__ = ["Error", "state", "run", "stop", "finish", "choose", "send", "sessions", "find", "compare", "folder"]

MOST = 7200                     # seconds of frames that are recorded, as on Windows
KEPT = 10                       # benchmarks whose frames are kept, to choose another program of theirs
LONGEST = 10000                 # ms: a longer frame is a loading screen or a pause. It is counted, and left out of the frame rates
IDLE = 10                       # seconds without a frame that count as a gap in the drawing
LAST_REPORT = 5                 # seconds to wait for the report with the last frames: one comes every 2
LAST_VALUES = 15                # seconds to wait for the last sensor values: the collector sends what it has every 10
INTERVAL = 10                   # seconds between two sensor values: Telegraf's (collector.telegraf_conf)
NOISE = 2.0                     # percent: a smaller difference is none
# Results that are whole numbers in InfluxDB. Every other number is a float: it refuses a field that changes its type.
WHOLE = ("frames", "stutters", "frames_invalid", "frames_excluded", "gpu_index", "sampled_fps_apps", "samples", "intervals_expected",
         "intervals_with_data")
# Programs that are found as the game only when they are named: Get-DefaultPresentMonExclude in HardwareProfile.psm1.
NO_GAMES = re.compile(
    r"(dwm|explorer|ApplicationFrameHost|ShellHost|SearchHost|StartMenuExperienceHost|LockApp|SystemSettings|TextInputHost|smartscreen|"
    r"backgroundTaskHost|StoreDesktopExtension|csrss|audiodg|WindowsTerminal|powershell|pwsh|firefox|chrome|msedge|msedgewebview2|opera|"
    r"brave|vivaldi|Discord|Slack|Teams|ms-teams|Spotify|Code|claude|1Password|steamwebhelper|Steam|EpicWebHelper|EpicGamesLauncher|"
    r"Battle\.net|EADesktop|EACefSubProcess|Link2EA|Launcher|REDlauncher|SocialClubHelper|RockstarService|GalaxyClient|UbisoftConnect|upc|"
    r"Overwolf|obs64|lghub|lghub_software_manager|iCUE|SignalRgb|FanControl|HWiNFO64|MSIAfterburner|RTSS|RadeonSoftware|NVIDIA App|"
    r"NVIDIA Overlay|aquasuite|vlc|mpc-hc64|CrashReportClient|Vortex)", re.IGNORECASE)
BETTER = {"fps_avg": 1, "fps_1pct_low": 1, "fps_01pct_low": 1, "sampled_fps_avg": 1, "sampled_fps_1pct_low": 1,
          **dict.fromkeys(("frametime_avg_ms", "frametime_p99_ms", "frametime_max_ms", "stutters", "gpu_temp_avg_c", "gpu_temp_max_c",
                           "gpu_hotspot_max_c", "cpu_temp_avg_c", "cpu_temp_max_c", "gpu_power_avg_w", "gpu_power_max_w", "cpu_power_avg_w",
                           "ram_used_max_pct"), -1)}
SENSORS = ("cpu_", "ram_", "gpu_temp", "gpu_hotspot", "gpu_power", "gpu_clock", "gpu_load")     # how the results from sensor values begin
Reader = Callable[[str], list[dict]]


class Error(Exception):
    """A benchmark that could not be made, or not as asked. The message is for people."""


# ---------------------------------------------------------------------- numbers, as .NET writes them

def _n(value: float) -> str:
    return str(int(value)) if value == int(value) else repr(value)


def _shown(value: float, digits: int) -> str:
    """With at most so many digits, as the format 0.# does it: halves away from zero."""
    return _n(float(Decimal(repr(value)).quantize(Decimal(1).scaleb(-digits), ROUND_HALF_UP)))


def _bare(name: str) -> str:
    """A program without .exe: what a result calls it."""
    return re.sub(r"\.exe$", "", name, flags=re.IGNORECASE)


# ---------------------------------------------------------------------- frames

def percentile(ordered: array, percent: float) -> float:
    rank = percent / 100 * (len(ordered) - 1)
    low, high = math.floor(rank), math.ceil(rank)
    return ordered[low] + (ordered[high] - ordered[low]) * (rank - low)


def frame_statistics(ms: Iterable[float]) -> dict[str, float]:
    """The exact values of a run's frame times, {} with fewer than two frames. docs/benchmarks.md says what each one means."""
    every = array("d", sorted(ms))
    first, last = bisect_right(every, 0), bisect_right(every, LONGEST)
    used, left_out = every[first:last], every[last:]
    if len(used) < 2:
        return {}
    total, median, p99 = sum(used), percentile(used, 50), percentile(used, 99)
    return {"frames": len(used), "capture_duration_s": round(total / 1000, 2), "fps_avg": round(len(used) / (total / 1000), 2),
            "fps_1pct_low": round(1000 / p99, 2), "fps_01pct_low": round(1000 / percentile(used, 99.9), 2),
            "frametime_avg_ms": round(total / len(used), 3), "frametime_p50_ms": round(median, 3), "frametime_p99_ms": round(p99, 3),
            "frametime_max_ms": round(used[-1], 3), "stutters": len(used) - bisect_right(used, max(25, 2.5 * median)),
            "frames_invalid": first, "frames_excluded": len(left_out),
            **({"excluded_max_ms": round(left_out[-1], 1), "excluded_total_ms": round(sum(left_out), 1)} if left_out else {})}


class _Stream:
    """The frames of one process. A report has the time between them, and the time in which they all were: from the two follows when
    each one was, the more exactly the more reports follow each other without a gap. Times are in seconds since the benchmark's start."""

    def __init__(self, name: str):
        self.name, self.ms, self.at = name, array("d"), array("d")
        self._cut()

    def _cut(self) -> None:
        self._begins, self._sum, self._low, self._high = len(self.at), 0.0, -math.inf, math.inf

    def settle(self) -> None:
        """What was added until now follows from these reports; the next one stands for itself."""
        if self._begins < len(self.at):
            shift = min((self._low + self._high) / 2, self._high)
            self.at[self._begins:] = array("d", (x + shift for x in self.at[self._begins:]))
        self._cut()

    def add(self, ms: list[float], begin: float, end: float) -> None:
        after = [x / 1000 for x in accumulate(ms)]
        low, high = max(self._low, begin - self._sum - after[0]), min(self._high, end - self._sum - after[-1])
        if low > high + 0.002:             # the PC slept, its clock was set, or frames came later than their time
            self.settle()
            low, high = begin - after[0], end - after[-1]
        self._low, self._high = low, high
        self.at.extend(self._sum + x for x in after)
        self.ms.extend(ms)
        self._sum += after[-1]


@dataclass
class Program:
    """What one program drew. With several processes, times and statistics are of the busiest."""
    name: str                       # as the system has it, with .exe or without
    frames: int
    processes: int
    busiest: int                    # its frames
    ms: array
    began: float
    drawing: set[int]               # the seconds in which it drew at least 3 frames: more than a blinking cursor
    first: float
    last: float
    idle: int                       # seconds in gaps of more than IDLE between the two

    @property
    def app(self) -> str:
        return _bare(self.name)

    @property
    def excluded(self) -> bool:
        return NO_GAMES.fullmatch(self.app) is not None

    def called(self, name: str) -> bool:
        return self.app.lower() == _bare(name).lower()


@dataclass
class Recording:
    programs: list[Program]                         # the one with the most frames first
    gaps: list[tuple[float, float]]                 # times without a usable report, in seconds since the start
    lost: bool = False                              # one of them because the kernel dropped events
    slept: float = 0.0                              # seconds


def read_frames(reports: Iterable[dict], start: float, length: float) -> Recording:
    """The reports of ltfa-frames, in order, from the time start (since 1970) on and length seconds long."""
    streams: dict[tuple[str, int], _Stream] = {}
    gaps: list[tuple[float, float]] = []
    lost, slept, until, run, was = False, 0.0, 0.0, None, -math.inf
    unsure: set[tuple[str, int]] = set()            # their next interval began at a frame that may not have been the last before it
    for report in reports:
        if report["to"] <= was:                     # its frames were counted already
            continue
        end = report["time"] - start
        begin = end - (report["to"] - report["from"])
        if end <= 0:
            continue
        if begin >= length:
            break
        follows = run == report["run"] and was == report["from"]
        if not follows:
            if begin > until:
                gaps.append((until, begin))
            for stream in streams.values():
                stream.settle()
        elif begin > until + 1:
            slept += begin - until
        run, was, until = report["run"], report["to"], end
        if report["lost"]:
            gaps.append((max(0.0, begin), end))
            lost = True
            for stream in streams.values():
                stream.settle()
            unsure |= {*streams, *((g["process"], g["pid"]) for g in report["games"])}
            continue
        for game in report["games"]:
            key, ms = (game["process"], game["pid"]), game["ms"]
            stream = streams.setdefault(key, _Stream(game["process"]))
            if ms and key in unsure:
                unsure.discard(key)
                ms = ms[1:]
            if ms:
                stream.add(ms, begin, end)
    if until < length:
        gaps.append((until, length))
    together: list[tuple[float, float]] = []
    for begin, end in gaps:
        if together and begin <= together[-1][1]:
            together[-1] = (together[-1][0], end)
        else:
            together.append((begin, min(end, length)))
    return Recording(_programs(streams.values(), length), [g for g in together if g[1] - g[0] > 0.5], lost, slept)


def _programs(streams: Iterable[_Stream], length: float) -> list[Program]:
    grouped: dict[str, list[tuple[str, array, array]]] = {}
    for stream in streams:
        stream.settle()
        inside = [i for i, (at, ms) in enumerate(zip(stream.at, stream.ms)) if at - ms / 1000 >= 0 and at <= length]
        if inside:
            grouped.setdefault(_bare(stream.name).lower(), []).append(
                (stream.name, array("d", (stream.ms[i] for i in inside)), array("d", (stream.at[i] for i in inside))))
    found = []
    for group in grouped.values():
        name, ms, at = max(group, key=lambda s: len(s[1]))
        drawing = {second for _, _, times in group for second, count in Counter(map(int, times)).items() if count >= 3}
        seconds = sorted(set(map(int, at)))
        found.append(Program(group[0][0], sum(len(s[1]) for s in group), len(group), len(ms), ms, min(s[2][0] for s in group), drawing, at[0],
                             at[-1], sum(b - a - 1 for a, b in zip(seconds, seconds[1:]) if b - a > IDLE)))
    return sorted(found, key=lambda p: (-p.frames, p.app.lower()))


def _took_over(named: Program, other: Program) -> bool:
    """Whether a launcher was named and this is the test it started: Test-CaptureTookOver, which says why each condition is there."""
    if other.frames < 2 * named.frames or len(other.drawing) < 0.5 * len(named.drawing):
        return False
    if named.drawing and len(named.drawing & other.drawing) >= 0.25 * len(named.drawing):
        return False
    return other.began > named.began or len(other.drawing) >= 4 * len(named.drawing)


@dataclass
class Measured:
    """What the frames of a benchmark say: Measure-BenchmarkCapture."""
    program: Program | None
    source: str                                     # named, capture or chosen
    results: dict[str, Any]
    notes: list[str]
    window: tuple[float, float] | None              # when it was drawing, in seconds since the start
    candidates: list[dict]                          # programs to choose from: app, frames, seconds, fps


def measure(recording: Recording, length: float, *, game: str = "", app: str = "", cut: str = "", most: float = MOST) -> Measured:
    """
    The exact values of one program, and why that one. game: the one named before the start, a preference. app: the one chosen
    afterwards, exactly that. cut: why the recording ended before the benchmark. length: of the benchmark in seconds.
    """
    programs, results, notes = recording.programs, {}, []
    used, source, passed, second = _choose(programs, game, app)
    values = frame_statistics(used.ms) if used else {}
    candidates = _candidates(programs, used, game)
    if app and not values:
        have = ", ".join(c["app"] for c in candidates)
        raise Error(f"The capture has no frames of '{app}'." + (f" It has: {have}." if have else ""))
    if used and source == "capture":
        if passed:
            drew = (f"only {passed.frames} frames, and next to nothing while {used.name} was drawing" if isinstance(passed, Program)
                    else "no frames")
            name = passed.name if isinstance(passed, Program) else passed
            notes.append(f"{name} was named, but drew {drew}: measured {used.name} instead ({used.frames} frames)")
        else:
            notes.append(f"measured {used.name}, the application with the most frames")
        if second and second.frames >= 0.25 * used.frames:
            results["app_ambiguous"] = True
            notes.append(f"{second.name} also presented {second.frames} frames (vs {used.frames}): if that was the game, choose it")
    elif used and source == "named" and second and second.frames > used.frames:
        notes.append(f"measured {used.name} as named; {second.name} drew more frames ({second.frames} vs {used.frames})")
    if used and used.processes > 1:
        notes.append(f"{used.name} presented in {used.processes} windows or processes: the exact values are from the busiest "
                     f"({used.busiest} of {used.frames} frames)")
    if not used or not values:
        return Measured(used, source, results, [*notes, "the capture has no frames of a game", *_missing(recording)], None, candidates)
    results |= values
    if values["frames_excluded"]:
        notes.append(f"{values['frames_excluded']} frame(s) longer than {LONGEST} ms excluded (longest {_n(values['excluded_max_ms'])} ms)")
    window = (max(0.0, used.first), min(length, used.last))
    full = length > most + 10 and window[1] >= most - 10            # it was still drawing when the recording reached its limit
    gaps = [g for g in recording.gaps if g[0] < most]
    results["capture_complete"] = not (cut or full or gaps)
    if cut:
        notes.append(f"frame capture ended before the session: {cut}")
    notes += _missing(recording)
    if not results["capture_complete"]:
        covered = values["capture_duration_s"] + values.get("excluded_total_ms", 0) / 1000
        limit = f" (capture limit {round(most / 60)} min)" if length > most else ""
        notes.append(f"frames cover {round(covered)} s of the {round(length)} s session{limit}")
    return Measured(used, source, results, notes, window if window[1] > window[0] else None, candidates)


def _missing(recording: Recording) -> list[str]:
    notes = []
    if recording.gaps:
        which = ", ".join(f"{round(a)} to {round(b)} s" for a, b in recording.gaps[:5]) + (", and more" if len(recording.gaps) > 5 else "")
        why = ("the system dropped events because it was too busy" if recording.lost else "ltfa-frames.service gave no report, or it was not read in time")
        notes.append(f"no frames are known for {which} after the start: {why}")
    if recording.slept:
        notes.append(f"the PC slept for {round(recording.slept)} s")
    return notes


def _choose(programs: list[Program], game: str, app: str) -> tuple[Program | None, str, Program | str | None, Program | None]:
    """The program a recording is about, how it was found, the named one when that is another, and the next one: Select-CaptureApp."""
    if app:
        return next((p for p in programs if p.called(app)), None), "chosen", None, None
    mine = next((p for p in programs if p.called(game)), None) if game else None
    others = [p for p in programs if not p.excluded and p is not mine]
    if mine and mine.frames >= 2:
        used = next((p for p in others if _took_over(mine, p)), None)
        if not used:
            return mine, "named", None, others[0] if others else None
    elif others:
        used = others[0]
    else:
        return mine, "named", None, None
    asked = (game if re.search(r"\.exe$", used.name, re.I) is None else _bare(game) + ".exe") if game else None
    return used, "capture", mine or asked, next((p for p in others if p is not used), None)


def _candidates(programs: list[Program], used: Program | None, game: str) -> list[dict]:
    asked = [p for p in programs if p is used or (game and p.called(game))]
    found = []
    for p in asked + [p for p in programs if p not in asked and not p.excluded and len(p.drawing) >= 5]:
        # Menus show the name and send it back: only what a file can be called.
        if len(found) < 8 and re.fullmatch(r'[^"\\/:*?<>|]{1,128}', p.app) and not any(unicodedata.category(c) in ("Cc", "Cf") for c in p.app):
            if values := frame_statistics(p.ms):
                found.append({"app": p.app, "frames": values["frames"], "seconds": values["capture_duration_s"], "fps": values["fps_avg"]})
    return found


# ---------------------------------------------------------------------- sensor values, from InfluxDB

def _time(at: datetime) -> str:
    return at.strftime("%Y-%m-%dT%H:%M:%S.") + f"{at.microsecond // 1000:03d}Z"


def coverage(times: Iterable[datetime], start: datetime, end: datetime) -> dict[str, float]:
    """How much of a window has values, as the share of its intervals with at least one: a burst cannot hide a gap."""
    step = timedelta(seconds=INTERVAL)
    count = (end - start) // step
    if count < 1:
        return {}
    inside = sorted(t for t in times if start <= t <= end)
    seen = {i for t in inside if (i := (t - start) // step) < count}
    edges = [start, *inside, end]
    return {"coverage_pct": round(100 * len(seen) / count, 1), "intervals_expected": count, "intervals_with_data": len(seen),
            "largest_gap_s": round(max((b - a).total_seconds() for a, b in zip(edges, edges[1:])), 1)}


def select_gpu(loads: dict[int, float], requested: int = -1) -> tuple[int, str, str]:
    """Which graphics card a benchmark is about, how that was found, and a note."""
    if requested >= 0:
        return requested, "explicit", ""
    ranked = sorted(loads.items(), key=lambda x: -x[1])
    if not ranked:
        return 0, "unknown", "no GPU load readings in the window; assumed GPU 0"
    (first, top), others = ranked[0], ranked[1:]
    if not others:
        return first, "only", ""
    if top < 5:
        return first, "ambiguous", f"no GPU was busy (max {round(top)} %); give its number with --gpu"
    if others[0][1] > 20 and top - others[0][1] < 15:
        return first, "ambiguous", f"GPU {first} ({round(top)} %) and GPU {others[0][0]} ({round(others[0][1])} %) were both busy; give the number with --gpu"
    return first, "busiest", ""


def telemetry(ask: Reader, pc: str, start: datetime, end: datetime, *, game: str = "", gpu: int = -1) -> dict[str, Any]:
    """
    The summary of a PC's sensor values: Get-BenchmarkTelemetry, with its queries for wtf_sensor. A reading the PC does not have is left
    out; a query that failed is named in telemetry_failed, so that it does not look like one. After one that got no answer, which takes 15
    seconds, the rest is not asked and named too. Unlike on Windows a game need not end in .exe.
    """
    where = f"\"host\" = {quote_string(pc)} AND time >= '{_time(start)}' AND time <= '{_time(end)}'"
    out: dict[str, Any] = {}
    failed: list[str] = []
    answers = True

    def rows(name: str, query: str) -> list[dict]:
        nonlocal answers
        if answers:
            try:
                # A second reading with the same name is a series of its own (docs/data-model.md): each reading counts once.
                return [row for row in ask(query) if not row.get("hwinfoReading")]
            except web.ClientError as error:
                answers = error.status != 0
        if name not in failed:
            failed.append(name)
        return []

    def of(component: str, reading: str, unit: str, more: str = "") -> str:
        return (f"{where} AND \"component\" = '{component}' AND \"reading\" =~ /^({reading})$/ AND \"unit\" = '{unit}'"
                + (f" AND {more}" if more else ""))

    def value(name: str, function: str, which: str) -> None:
        got = rows(name, f'SELECT {function}("value") FROM "wtf_sensor" WHERE {which} GROUP BY "hwinfoReading"')
        if got and got[0].get(function) is not None:
            out[name] = round(got[0][function], 2)

    loads: dict[int, float] = {}
    for row in rows("gpu_selection", f'SELECT mean("value") FROM "wtf_sensor" WHERE {of("gpu", "gpu_core_usage|gpu_d3d_usage", "percent")} '
                                     'GROUP BY "gpuIndex", "hwinfoReading"'):
        if str(row.get("gpuIndex") or "").isdecimal() and row.get("mean") is not None:
            index = int(row["gpuIndex"])
            loads[index] = max(row["mean"], loads.get(index, row["mean"]))
    index, how, note = select_gpu(loads, gpu)
    if note and "gpu_selection" in failed:
        note = f"which GPU was busy is not known; assumed GPU {index}"
    out |= {"gpu_index": index, "gpu_selection": how, **({"gpu_note": note} if note else {})}
    card, cpu, power = f"\"gpuIndex\" = '{index}'", "\"cpuIndex\" = '0'", "gpu_power|total_board_power_tbp_power|gpu_asic_power"
    for name, function, which in (
            ("gpu_temp_avg_c", "mean", of("gpu", "gpu_temperature", "celsius", card)),
            ("gpu_temp_max_c", "max", of("gpu", "gpu_temperature", "celsius", card)),
            ("gpu_hotspot_max_c", "max", of("gpu", "gpu_hot_spot_temperature", "celsius", card)),
            ("gpu_power_avg_w", "mean", of("gpu", power, "watt", card)),
            ("gpu_power_max_w", "max", of("gpu", power, "watt", card)),
            ("gpu_clock_avg_mhz", "mean", of("gpu", "gpu_core_clock", "mhz", card)),
            ("gpu_load_avg_pct", "mean", of("gpu", "gpu_core_usage", "percent", card)),
            ("cpu_temp_avg_c", "mean", of("cpu", "cpu_package_temperature", "celsius", cpu)),
            ("cpu_temp_max_c", "max", of("cpu", "cpu_package_temperature", "celsius", cpu)),
            ("cpu_power_avg_w", "mean", of("cpu", "cpu_ppt_power|cpu_package_power", "watt", cpu)),
            ("ram_used_max_pct", "max", of("system", "system_memory_load", "percent"))):
        value(name, function, which)

    # The sampled frame rate of one program, never an average of several.
    apps = [(row["process"], row["mean"], row["count"]) for row in
            rows("sampled_fps", f'SELECT mean("value"), count("value") FROM "wtf_sensor" WHERE {of("other", "framerate_presented_avg", "fps")} '
                                'GROUP BY "process", "hwinfoReading"') if row.get("process") and row.get("mean") is not None and row.get("count")]
    if game:
        app = next((a for a in apps if _bare(a[0]).lower() == _bare(game).lower()), None)
    else:
        app = max((a for a in apps if not NO_GAMES.fullmatch(_bare(a[0]))), key=lambda a: a[2], default=None)
    if app:
        out |= {"sampled_fps_app": _bare(app[0]), "sampled_fps_avg": round(app[1], 2)}
        value("sampled_fps_1pct_low", "mean", of("other", "framerate_presented_1_low", "fps", f'"process" = {quote_string(app[0])}'))
    if len(apps) > 1:
        out["sampled_fps_apps"] = len(apps)

    # How complete the values are, by one that every PC has.
    found = []
    for name, which in (("cpu_temp", of("cpu", "cpu_package_temperature", "celsius", cpu)),
                        ("memory_load", of("system", "system_memory_load", "percent"))):
        found = [datetime.fromisoformat(r["time"]).replace(tzinfo=UTC)
                 for r in rows(f"coverage_{name}", f'SELECT "value" FROM "wtf_sensor" WHERE {which} GROUP BY "source", "hwinfoReading"')]
        if found:
            if covered := coverage(found, start, end):
                out |= {**covered, "samples": len(found), "coverage_source": name, "interval_s": float(INTERVAL)}
            break
    if found and not apps and "sampled_fps" not in failed:
        out["sampled_fps_note"] = "No sampled FPS: the PC's sensors gave no game readings in this time."
    if failed:
        out["telemetry_failed"] = ",".join(failed)
    return out


def work_out(session: dict, measured: Measured | None, ask: Reader | None, start: datetime, end: datetime, *, game: str = "",
             notes: Iterable[str] = ()) -> tuple[dict[str, Any], dict[str, str]]:
    """
    A benchmark's results and the window its sensor values are of: Get-BenchmarkResult. That is the time in which the program was
    drawing when the frames say so, and otherwise the whole benchmark.
    """
    results: dict[str, Any] = {}
    notes = list(notes)
    used = measured.program if measured else None
    name, source = (used.name, measured.source) if measured and used else (game, "named" if game else "")
    if measured:
        results |= measured.results
        notes += measured.notes
    begin, until, drawing = start, end, bool(measured and measured.window)
    if measured and measured.window:
        begin, until = (start + timedelta(seconds=s) for s in measured.window)
    seconds, whole = (until - begin).total_seconds(), (end - start).total_seconds()
    if ask:
        # After the clock was set forward the values have later times. When it was set back nothing is added: that could be from before.
        ahead = timedelta(seconds=max(0, session.get("clockSetBy", 0)))
        got = telemetry(ask, session["host"], begin, until + ahead, game=name, gpu=session.get("gpu", -1))
        results |= got
        if not name and "sampled_fps_app" in got:
            name, source = got["sampled_fps_app"], "sampled"
        failed = got.get("telemetry_failed", "").split(",")
        if name and "sampled_fps" not in failed and not {"sampled_fps_app", "sampled_fps_note"} & got.keys():
            notes.append(f"the PC's sensors sampled no FPS for {name}")
        notes += [got[k] for k in ("sampled_fps_note", "gpu_note") if k in got]
        if "telemetry_failed" in got:
            notes.append(f"telemetry queries failed: {got['telemetry_failed']} (those values are unknown, not zero)")
        if not any(k.startswith(SENSORS) or k == "coverage_pct" for k in got) and not any(f.startswith("coverage_") for f in failed):
            notes.append(f"no telemetry found for the {round(seconds)} s {name} was drawing" if drawing
                         else "no telemetry found for the session window")
        if drawing and seconds < 0.9 * whole:
            notes.append(f"temperatures, power, clocks and load cover the {round(seconds)} s {name} was drawing, not the whole "
                         f"{round(whole)} s session")
        if drawing and used and used.idle:
            notes.append(f"{name} drew nothing for {used.idle} s of that (loading, or a pause); they are part of it")
    results |= {"telemetry_window": "drawing" if drawing else "session", "telemetry_window_s": round(seconds, 1)}
    if drawing and used:
        results["window_idle_s"] = float(used.idle)
    results["exact"] = bool(measured and "fps_avg" in measured.results)
    if name:
        results |= {"app": _bare(name), "app_source": source}
    results["session_duration_s"] = round(whole, 1)
    if notes:
        results["notes"] = "; ".join(notes)
    return results, {"kind": results["telemetry_window"], "start": _iso(begin), "end": _iso(until)}


# ---------------------------------------------------------------------- what goes to InfluxDB

def _tag_problem(text: str) -> str:
    """Why line protocol cannot carry this as a tag, or ''. Changed, two things could be stored as one (docs/data-model.md)."""
    if any(unicodedata.category(c) in ("Cc", "Cs", "Zl", "Zp") for c in text):
        return "it must be one line of text"
    return "it must not end in a backslash" if text.endswith("\\") else ""


def _point(measurement: str, tags: dict[str, str], fields: dict[str, Any], at: datetime) -> str:
    def written(value: Any) -> str:
        if isinstance(value, bool):
            return "true" if value else "false"
        if isinstance(value, int):
            return f"{value}i"
        return _n(value) if isinstance(value, float) else '"' + value.replace("\\", "\\\\").replace('"', '\\"') + '"'
    names = "".join(f",{k}=" + re.sub(r"([,= ])", r"\\\1", v) for k, v in sorted(tags.items()) if v)
    values = ",".join(f"{k}={written(v)}" for k, v in sorted(fields.items()) if v is not None)
    return f"{measurement}{names} {values} {round((at - datetime(1970, 1, 1, tzinfo=UTC)) / timedelta(microseconds=1)) * 1000}"


def _tags(session: dict, status: str = "") -> dict[str, str]:
    return {"host": session["host"], "benchmark": session["name"], "session": session["id"], "status": status or session["status"]}


def _milliseconds(at: str) -> int:
    return (_parse(at) - datetime(1970, 1, 1, tzinfo=UTC)) // timedelta(milliseconds=1)


def start_line(session: dict) -> str:
    """The marker of the start."""
    notes = f" ({session['notes']})" if session.get("notes") else ""
    return _point("wtf_benchmark", _tags(session, "started"), {"text": f"Benchmark started: {session['name']}{notes}"}, _parse(session["start"]))


def span_line(session: dict) -> str:
    """The time of the benchmark, which the dashboards shade."""
    start = _parse(session["start"])
    end = max(start, _parse(session.get("restartedAt") or session["end"]))
    seconds = (end - start).total_seconds()
    length = (f"{_shown(seconds / 3600, 1)} h" if seconds >= 7200 else f"{_shown(seconds / 60, 0)} min" if seconds >= 600
              else f"{_shown(seconds / 60, 1)} min" if seconds >= 60 else f"{_shown(seconds, 0)} s")
    return _point("wtf_benchmark_span", _tags(session), {"title": f"Benchmark: {session['name']}", "time_end": _milliseconds(_iso(end)),
                                                         "text": f"{session['name']} ({session['status']}, {length})"}, start)


def result_fields(session: dict) -> dict[str, Any]:
    return {"text": f"Benchmark {session['status']}: {session['name']}", "start_ms": _milliseconds(session["start"]),
            **{k: v if isinstance(v, (bool, str)) else int(v) if k in WHOLE else float(v) for k, v in session["results"].items() if v is not None}}


def _send(session: dict, database: "_Database", replace: bool = False) -> None:
    """Write a result and its span. The same tags and time each time, so that sending it again makes no second one."""
    fields = result_fields(session)
    if replace:
        fields = {**_clear(session, database, fields), **fields}
    database.write([*([start_line(session)] if session.get("startSent") is False else []),
                    _point("wtf_benchmark", _tags(session), fields, _parse(session["end"])), span_line(session)])


def _clear(session: dict, database: "_Database", new: dict[str, Any]) -> dict[str, Any]:
    """
    Make room for another result of a benchmark that InfluxDB has: a point that is written again keeps the fields the new one lacks, and
    they would look like its own. InfluxDB 3 cannot delete rows: for it, and where it is refused, the fields to write empty are returned.
    """
    where = " AND ".join(f'"{k}" = {quote_string(session[v])}' for k, v in (("host", "host"), ("session", "id"), ("status", "status")))

    def stale() -> dict[str, Any]:
        return {k: False if isinstance(v, bool) else "" if isinstance(v, str) else 0 if k in WHOLE else 0.0
                for row in database.ask(f'SELECT * FROM "wtf_benchmark" WHERE {where}') for k, v in row.items()
                if v is not None and k not in ("time", "host", "benchmark", "session", "status") and new.get(k) is None}
    if not database.ask:
        return {}
    if (left := stale()) and database.major < 3:
        with contextlib.suppress(web.ClientError):          # 2.x has no answer to a deletion that worked, which counts as an error
            database.delete(f'DELETE FROM "wtf_benchmark" WHERE {where}')
        left = stale()
    return left


class _Database:
    """InfluxDB with this install's sign-ins. ask is None when none of them can read."""

    def __init__(self) -> None:
        settings, secrets = store.load_settings(), store.load_secrets()
        if not settings or not settings.influx_url:
            raise Error(setup._not_installed())
        login = secrets.influx_write
        self.major, self._name = settings.influx_major, settings.database
        self._client = Influx(settings.influx_url, login.user, login.password, login.token, settings.org, major=self.major)
        self.ask: Reader | None = setup._reader(settings, secrets)
        if self.ask:
            self.ask(setup._probe(self.major))          # it raises now, and not once for each value

    def write(self, lines: list[str]) -> None:
        self._client.write(self._name, "\n".join(lines))

    def delete(self, statement: str) -> None:
        self._client.query(self._name, statement)


# ---------------------------------------------------------------------- the files

def folder() -> Path:
    return paths.data_dir() / "benchmarks"


def _iso(at: datetime) -> str:
    return at.astimezone(UTC).isoformat(timespec="microseconds").replace("+00:00", "Z")


def _parse(text: str) -> datetime:
    at = datetime.fromisoformat(text)
    return at if at.tzinfo else at.replace(tzinfo=UTC)


def _at(seconds: float) -> datetime:
    return datetime.fromtimestamp(seconds, UTC)


def session_id(name: str, start: float) -> str:
    """Of the local time and the name, as on Windows."""
    slug = re.sub(r"[^A-Za-z0-9]+", "-", name).strip("-").lower()[:40].rstrip("-")
    return time.strftime("%Y%m%d-%H%M%S-", time.localtime(start)) + (slug or "run")


def _problem(session: Any, name: str) -> str:
    """Why this is not a benchmark of ours, or ''."""
    try:
        if session["id"] != name or not re.fullmatch(r"\d{8}-\d{6}-[a-z0-9]+(-[a-z0-9]+)*", name):
            return "its id is not its folder's name"
        if session["status"] not in ("running", "completed", "aborted", "interrupted"):
            return "its state is not one"
        if not all(isinstance(session[k], str) and session[k] and not _tag_problem(session[k]) for k in ("name", "host")):
            return "its name or its PC is not one"
        if session["status"] != "running" and (_parse(session["end"]) < _parse(session["start"]) or not isinstance(session["results"], dict)):
            return "its end or its results cannot be"
        _parse(session["start"])
    except (KeyError, TypeError, ValueError):
        return "something in it is missing or not as it should be"
    return ""


def _save(session: dict) -> None:
    store.write_file(folder() / session["id"] / "session.json", json.dumps(session, indent=2, ensure_ascii=False) + "\n")


def _frames(session: dict) -> Path:
    return folder() / session["id"] / "frames.jsonl"


def sessions() -> list[dict]:
    """Every benchmark on this PC, newest first. What is not one is passed over."""
    found = []
    for file in folder().glob("*/session.json"):
        with contextlib.suppress(OSError, ValueError):
            if file.stat().st_size < 2 * 1024 * 1024:
                session = json.loads(file.read_text(encoding="utf-8"))
                if not _problem(session, file.parent.name):
                    found.append(session)
    return sorted(found, key=lambda s: s["id"], reverse=True)


def find(benchmark: str) -> dict:
    """By its id, the beginning of it, its name when no other has it, or 'latest'."""
    every = sessions()
    got = every[:1] if benchmark == "latest" else [s for s in every if s["id"] == benchmark] or [
        s for s in every if s["id"].startswith(benchmark) or s["name"].lower() == benchmark.lower()]
    if not got:
        raise Error(f"There is no benchmark '{benchmark}'.")
    if len(got) > 1:
        ids = ", ".join(s["id"] for s in got[:10]) + (f" and {len(got) - 10} more" if len(got) > 10 else "")
        raise Error(f"'{benchmark}' matches {len(got)} benchmarks. Give the id of one: {ids}.")
    return got[0]


def _open() -> dict | None:
    return next((s for s in sessions() if s["status"] == "running"), None)


@contextlib.contextmanager
def _alone(tries: int = 10) -> Iterator[None]:
    """One at a time. The system releases the lock of a process that has ended. Several tries: state() holds it for a moment."""
    paths.private_dir(folder())
    with open(folder() / ".lock", "a", encoding="utf-8") as file:
        while fcntl:
            try:
                fcntl.flock(file, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except OSError:
                tries -= 1
                if not tries:
                    raise Error("Another benchmark is running, or its result is being worked out.") from None
                time.sleep(0.05)
        yield


def _is_recorded() -> bool:
    """Whether a process records the open benchmark now."""
    try:
        with _alone(tries=1):
            return False
    except Error:
        return True


def state() -> dict:
    """
    Quick, from files. running: None, or {id, name, started, ending, interrupted, open_because}: started in seconds since 1970, later
    than now while it waits; ending when its recording is over and its result is being worked out, so that it can be neither stopped nor
    cancelled; interrupted when nothing records it any more and finish() can close it, and then why it is still open: "restart" (of
    the PC, or the program that recorded it ended), "influxdb" (its result could not be worked out without it) or "not begun" (it was
    cut short while it waited for its start: nothing was recorded, and finish() removes it).
    last: None, or {id, name, programs}: those that can be chosen, each {name, frames, seconds, fps, used}.
    """
    every = sessions()
    running = next((s for s in every if s["status"] == "running"), None)
    last = next((s for s in every if s["status"] != "running"), None)
    interrupted = bool(running) and not _is_recorded()
    why = (running.get("openBecause") or ("restart" if _frames(running).exists() else "not begun")) if interrupted else ""
    return {"running": running and {"id": running["id"], "name": running["name"], "started": _parse(running["start"]).timestamp(),
                                    "ending": not interrupted and "stopRequestedAt" in running, "interrupted": interrupted, "open_because": why},
            "last": last and {"id": last["id"], "name": last["name"], "programs": [
                {"name": c["app"], "frames": c["frames"], "seconds": c["seconds"], "fps": c["fps"], "used": c["app"] == last["results"].get("app")}
                for c in last.get("candidates", []) if _frames(last).exists()]}}


# ---------------------------------------------------------------------- recording

def _reports_dir() -> Path:
    return Path(f"{collector.test_root()}{paths.FRAMES_RUN_DIR}/reports")


class _Recorder:
    """Copies the reports of ltfa-frames to a benchmark's folder, each once and in their order. A report's "time" becomes that of a clock
    that showed start when _uptime() was begun and was never set since: the PC's own may be set at any moment."""

    def __init__(self, file: Path, start: float, begun: float):
        self._file, self._start, self._begun, self._seen = file, start, begun, set[tuple[str, int]]()
        self.until = 0.0                # the time at the end of the newest one
        self.problem = ""               # why no more are recorded

    def touch(self) -> None:
        """The file's time is the last moment of the recording, by the same clock."""
        now = self._start + _uptime() - self._begun
        os.utime(self._file, (now, now))

    def collect(self) -> None:
        """Takes what is new, and touches the file also when nothing is."""
        try:
            new = []
            with contextlib.suppress(FileNotFoundError):
                for entry in os.scandir(_reports_dir()):
                    # Every 2 seconds the oldest one is deleted, which can be now: that ends neither the list nor what is known of the others.
                    with contextlib.suppress(FileNotFoundError):
                        if re.fullmatch(r"\d+\.json", entry.name) and (key := (entry.name, entry.stat().st_mtime_ns)) not in self._seen:
                            with open(entry.path, encoding="utf-8") as file:
                                new.append(json.load(file))
                            self._seen.add(key)
            # When the PC slept since the last look, a report from just before that gets the time after it. Its frames count all the same.
            shift = self._start + _uptime() - self._begun - time.monotonic()
            new = [r | {"time": r["to"] + shift} for r in sorted(new, key=lambda r: r["to"]) if r["to"] + shift > self._start]
            if new and not self.problem:
                with open(self._file, "a", encoding="utf-8") as file:
                    file.writelines(json.dumps(r, separators=(",", ":")) + "\n" for r in new)
                self.until = new[-1]["time"]
            self.touch()
        except (OSError, ValueError, LookupError, TypeError) as error:
            self.problem = self.problem or (error.strerror if isinstance(error, OSError) and error.strerror else "a report could not be read")


def _recorded(file: Path) -> Iterator[dict]:
    """The reports in a benchmark's folder. A line that was cut off ends them."""
    with contextlib.suppress(FileNotFoundError), open(file, encoding="utf-8") as lines:
        for line in lines:
            try:
                yield json.loads(line)
            except ValueError:
                return


def _boot() -> str:
    try:
        return Path("/proc/sys/kernel/random/boot_id").read_text(encoding="ascii").strip()
    except OSError:
        return ""


def _config() -> dict[str, dict[str, str]]:
    """What of this PC may explain a difference, for compare(): in the form of ConfigSnapshot.psm1. No serial number and no name."""
    root = collector.test_root()

    def read(path: str) -> str:
        try:
            return Path(root + path).read_text(encoding="utf-8", errors="replace").strip()
        except OSError:
            return ""
    cpu, gpu = collector.hardware()
    system = re.search(r'^PRETTY_NAME="?([^"\n]*)', read("/etc/os-release"), re.M)
    build = re.search(r'^BUILD_ID="?([^"\n]*)', read("/etc/os-release"), re.M)
    memory = re.search(r"^MemTotal:\s+(\d+) kB", read("/proc/meminfo"), re.M)
    mesa = next((m[1] for folder_ in ("/usr/lib/holo/pacmandb/local", "/var/lib/pacman/local") for p in Path(root + folder_).glob("mesa-[0-9]*")
                 if (m := re.fullmatch(r"mesa-(.+)", p.name))), "")
    values = {"os.version": ("system", "System", " ".join(m[1] for m in (system, build) if m)),
              "os.kernel": ("system", "Kernel", read("/proc/sys/kernel/osrelease")),
              "bios.version": ("bios", "BIOS version", f"{read('/sys/class/dmi/id/bios_version')} {read('/sys/class/dmi/id/bios_date')}"),
              "board.model": ("hardware", "Motherboard", f"{read('/sys/class/dmi/id/board_vendor')} {read('/sys/class/dmi/id/board_name')}"),
              "cpu.model": ("hardware", "CPU", cpu), "gpu.0.model": ("hardware", "GPU", gpu), "gpu.driver": ("gpu-driver", "Mesa version", mesa),
              "memory.config": ("memory", "Memory", f"{round(int(memory[1]) / 1024 ** 2)} GB" if memory else ""),
              "cpu.governor": ("system", "CPU governor", read("/sys/devices/system/cpu/cpu0/cpufreq/scaling_governor")),
              "tools.ltfa": ("software", "LTFA version", program.version())}
    return {key: {"Category": category, "Label": label, "Value": value.strip()} for key, (category, label, value) in values.items() if value.strip()}


# ---------------------------------------------------------------------- start, stop, finish

def run(request: dict, stop: threading.Event | None = None, report: Callable[[str], None] = lambda text: None) -> str:
    """
    One whole benchmark; returns the line with its result. request: name, game ('' to find it), seconds (0: until stop is set), delay
    and notes, and gpu, the index of the graphics card, when it is not to be found. stop ends it; with stop.cancelled set before, it is
    kept, marked aborted. report gets what is being done, in some words.
    """
    stop = stop or threading.Event()
    name, game = request["name"].strip(), request.get("game", "").strip()
    seconds, delay = request.get("seconds", 0), request.get("delay", 0)
    if not 1 <= len(name) <= 100 or (why := _tag_problem(name)):
        raise Error("The name must have 1 to 100 characters." if not 1 <= len(name) <= 100 else f"The name cannot be used: {why}.")
    if seconds and not 5 <= seconds <= MOST or not 0 <= delay <= 600:
        raise Error(f"The length must be 0 or 5 to {MOST} seconds, and the delay 0 to 600.")
    settings, pc = store.load_settings(), store.load_pc()
    if not settings or not pc:
        raise Error(setup._not_installed())
    with _alone():
        if there := _open():
            raise Error(f"A benchmark is there already ({there['name']}): stop or finish it first.")
        _not_paused()
        start = time.time() + delay
        session = {"schemaVersion": 3, "platform": "linux", "id": session_id(name, start), "name": name, "notes": request.get("notes", "").strip(),
                   "host": pc.name, "game": _bare(game), "gpu": request.get("gpu", -1), "sensorIntervalSec": INTERVAL, "seconds": seconds,
                   "status": "running", "start": _iso(_at(start)), "boot": _boot(), "influx": True, "startSent": False, "synced": False}
        place = folder() / session["id"]
        try:
            place.mkdir(mode=0o700)
        except FileExistsError:
            raise Error("There is a benchmark with this name and time already.") from None
        _save(session)
        # Only now: setup looks for a benchmark after it has taken its lock. So one of the two sees the other, whoever is first.
        if setup.busy():
            shutil.rmtree(place)
            raise Error("Setup of LTFA is running. Wait until it is done.")
        _forget_frames(session)
        if delay:
            report(f"waiting {delay} seconds")
            end = time.monotonic() + delay
            while (left := end - time.monotonic()) > 0 and not _stopped(stop, place):
                stop.wait(min(1, left))
            if _stopped(stop, place):
                shutil.rmtree(place)
                return f"{name}: stopped before it began. Nothing was recorded."
            try:
                _not_paused()
            except Error:
                shutil.rmtree(place)
                raise
        begun, start = _uptime(), time.time()
        session |= {"start": _iso(_at(start)), "config": _config()}
        _frames(session).touch(0o600)
        _save(session)
        report("measuring")
        marked = _mark_start(start_line(session))
        recorder = _Recorder(_frames(session), start, begun)
        limit = seconds or math.inf
        while True:
            passed = _uptime() - begun
            if passed < MOST + LAST_REPORT:
                recorder.collect()
            else:
                recorder.touch()
            _watch_clock(session, time.time() - start - (_uptime() - begun))         # read together: collect() can take long
            if passed >= limit or _stopped(stop, place):
                break
            stop.wait(min(1, limit - passed))
        end = start + min(_uptime() - begun, limit)
        session |= {"startSent": marked.is_set(), "stopRequestedAt": _iso(_at(end)), "captureStopped": recorder.problem,
                    "stopStatus": "aborted" if _cancelled(stop, place) else "completed"}
        _save(session)
        if session["stopStatus"] != "aborted" and _cancelled(stop, place):      # just now: stop() refuses it only when it sees the end
            session["stopStatus"] = "aborted"
            _save(session)
        report("working out the result")
        waits = time.monotonic() + LAST_REPORT
        while recorder.until and not recorder.problem and recorder.until < min(end, start + MOST) and time.monotonic() < waits:
            time.sleep(0.2)
            recorder.collect()
        return _close(session)


def _uptime() -> float:
    """Seconds that go on while the PC sleeps, and when its clock is set."""
    return time.clock_gettime(time.CLOCK_BOOTTIME) if hasattr(time, "CLOCK_BOOTTIME") else time.monotonic()


def _mark_start(line: str) -> threading.Event:
    """Send the marker of the start beside the recording. InfluxDB can take a minute not to answer, and ltfa-frames keeps its reports for
    half of one. The event is set when it has the marker. One that is sent again later is the same point."""
    marked = threading.Event()

    def send_() -> None:
        with contextlib.suppress(web.ClientError, store.SettingsError, Error, OSError):
            _Database().write([line])
            marked.set()
    threading.Thread(target=send_, name="start", daemon=True).start()
    return marked


def _watch_clock(session: dict, step: float) -> None:
    """Note by how much the time of day is not what it would be if nobody had set it. At once: a benchmark can be cut short."""
    if abs(step) > max(1, abs(session.get("clockSetBy", 0)) + 0.5):
        session["clockSetBy"] = round(step, 1)
        with contextlib.suppress(OSError):
            _save(session)


def _not_paused() -> None:
    if collector.paused():
        raise Error("Collection is paused: resume it first, or the benchmark would have no data.")


def _stopped(stop: threading.Event, place: Path) -> bool:
    return stop.is_set() or (place / "stop").exists()


def _cancelled(stop: threading.Event, place: Path) -> bool:
    with contextlib.suppress(OSError):
        if (place / "stop").read_text(encoding="ascii") == "cancel":
            return True
    return bool(getattr(stop, "cancelled", False))


def _forget_frames(new: dict) -> None:
    for old in [s for s in sessions() if s["id"] != new["id"]][KEPT - 1:]:
        _frames(old).unlink(missing_ok=True)


def stop(cancel: bool = False) -> bool:
    """Tell the process that records a benchmark to end it: for the command, when another process runs it. cancel: keep it, marked aborted.
    False when none records one; one that was cut short is closed with finish(). Raises Error when it has ended already."""
    there = _open()
    if not there or not _is_recorded():
        return False
    if "stopRequestedAt" not in there:
        store.write_file(folder() / there["id"] / "stop", "cancel" if cancel else "stop")
        # It can have ended by itself meanwhile, and then nobody reads this any more.
        if not cancel or (_open() or {}).get("stopStatus", "aborted") == "aborted":
            return True
    raise Error(f"The benchmark {there['name']} has ended already, and its result is being worked out. Wait until it is done.")


def finish(cancel: bool = False) -> str:
    """
    Close the one that was cut short, by a restart or the end of the program that recorded it: it ends at the last moment of its
    recording, marked interrupted, or aborted with cancel. Also one whose end is known and whose result could not be worked out. With
    cancel that needs no InfluxDB. Returns its line.
    """
    with _alone():
        session = _open()
        if not session:
            raise Error("No benchmark is running.")
        try:
            last = _frames(session).stat().st_mtime
        except FileNotFoundError:                        # it was still waiting for its start
            shutil.rmtree(folder() / session["id"])
            return f"{session['name']}: it was cut short before it began. Nothing was recorded."
        if not session.get("stopRequestedAt"):
            end = _at(max(last, _parse(session["start"]).timestamp()))
            restarted = session.get("boot") != _boot()
            session |= {"stopRequestedAt": _iso(end), "stopStatus": "interrupted", **({"restartedAt": _iso(end)} if restarted else {}),
                        "cut": "the PC restarted" if restarted else "the program that recorded it ended"}
        if cancel:
            session["stopStatus"] = "aborted"
        _save(session)
        return _close(session)


def _close(session: dict) -> str:
    """Work out, save and send the result of a benchmark whose end is known."""
    status = session["stopStatus"]
    database, why = None, ""

    def stays_open(problem: str) -> Error:
        _save(session | {"openBecause": "influxdb"})
        return Error(f"{problem} The benchmark stays open and its end is kept: finish it later, or cancel it to close it without them.")
    try:
        database = _Database()
        if status != "aborted":
            _wait_for_values(session, database)
    except web.ClientError as error:
        if status != "aborted":
            raise stays_open(f"InfluxDB cannot be reached for the sensor values of the benchmark: {error}") from None
        why = "InfluxDB could not be reached: there are no sensor values"
    done = {k: v for k, v in session.items() if k not in ("stopRequestedAt", "stopStatus", "openBecause")} | {"status": status, "end": session["stopRequestedAt"]}
    done |= _result(done, database, notes=[why] if why else [])
    if "telemetry_failed" in done["results"] and status != "aborted":
        raise stays_open("InfluxDB did not answer every question about the sensor values of the benchmark.")
    _save(done)                                          # before it is sent: what is on this PC counts
    with contextlib.suppress(OSError):
        (folder() / done["id"] / "stop").unlink(missing_ok=True)
    return _sent(done, database)


def _wait_for_values(session: dict, database: "_Database") -> None:
    """
    Until InfluxDB has what this PC's collector read last before the end, and with it all from before that: the collector sends what it
    has every 10 seconds, in order, and what it kept while InfluxDB did not answer. Not when there is no collector to send it.
    """
    if not database.ask or collector.state() != "active":
        return
    # After the clock was set forward the values have later times, as in work_out().
    last = _parse(session["stopRequestedAt"]) + timedelta(seconds=max(0, session.get("clockSetBy", 0)) - INTERVAL)
    # With an end: InfluxDB 3 Core refuses a question about more than about 3 days, and the benchmark may have ended long ago.
    query = (f'SELECT last("readings") FROM "wtf_collector_health" WHERE "host" = {quote_string(session["host"])} '
             f"AND time <= '{_time(last + timedelta(minutes=1))}' AND time > '{_time(last)}'")

    def there() -> bool:
        try:
            return bool(database.ask(query))
        except web.ClientError as error:
            if not error.status:
                raise
            return False                # refused: whether the result can be worked out is decided by the questions for the values
    until = time.monotonic() + LAST_VALUES
    while not there() and time.monotonic() < until:
        time.sleep(1)


def _result(session: dict, database: _Database | None, app: str = "", notes: Iterable[str] = ()) -> dict:
    """The parts of a session that depend on which program is measured."""
    start, end = _parse(session["start"]), _parse(session["end"])
    length = (end - start).total_seconds()
    notes, measured = list(notes), None
    if session.get("cut"):
        notes.append(f"{session['cut']} during the session: it ends at {_time(end)}, the last moment that was recorded")
    if step := session.get("clockSetBy"):
        notes.append(f"the clock of this PC was set {'back' if step < 0 else 'forward'} by {abs(step):.0f} s during the session: which "
                     "sensor values are in it is not exact")
    if database and not database.ask:
        notes.append("no sensor values: no sign-in on this PC can read the database")
    reports = _recorded(_frames(session))
    first = next(reports, None)
    if first:
        def every() -> Iterator[dict]:
            yield first
            yield from reports
        recording = read_frames(every(), start.timestamp(), min(length, MOST))
        if session.get("cut"):                           # the last seconds before it are in no report: that is said already
            recording.gaps = [g for g in recording.gaps if g[1] < length]
        measured = measure(recording, length, game=session["game"], app=app, cut=session.get("cut", ""))
        if session.get("captureStopped"):
            measured.results["capture_stopped"] = session["captureStopped"]
            measured.notes.append(f"frame capture ended early: {session['captureStopped']}")
    elif app:
        raise Error("This benchmark has no frames, so there is no other program to measure.")
    else:
        why = session.get("captureStopped") or ("ltfa-frames.service gave no report" if _reports_dir().exists() else "ltfa-frames.service is not running")
        notes.append(f"no exact FPS: {why}")
    results, window = work_out(session, measured, database.ask if database else None, start, end, game=session["game"], notes=notes)
    used = measured.program if measured else None
    return {"results": results, "window": window, "process": used.name if used else "", "candidates": measured.candidates if measured else []}


def _sent(session: dict, database: _Database | None, replace: bool = False) -> str:
    later = ""
    if database:
        try:
            _send(session, database, replace)
            session |= {"synced": True, "startSent": True}
            _save(session)
        except web.ClientError as error:
            later = f" It is saved on this PC, but not in InfluxDB yet: {error}"
    return summary(session) + later


def choose(benchmark: str, program: str) -> str:
    """Work out the result of a finished one again, for another of its programs (state()). Returns its line."""
    with _alone():
        session = find(benchmark)
        if session["status"] == "running":
            raise Error("The benchmark is still running: stop it first.")
        if not _frames(session).exists():
            raise Error(f"The frames of this benchmark are no longer there: those of the newest {KEPT} are kept.")
        try:
            database = _Database()
        except web.ClientError as error:
            raise Error(f"InfluxDB cannot be reached, so the result was not changed: {error}") from None
        new = session | _result(session, database, program) | {"synced": False}
        if failed := new["results"].get("telemetry_failed"):
            raise Error(f"InfluxDB did not answer every query ({failed}): the result was not changed. Try again.")
        _save(new)
        return _sent(new, database, replace=True)


def send(benchmark: str) -> str:
    """Send a result to InfluxDB again: one that could not be sent, or that is not there any more."""
    with _alone():
        session = find(benchmark)
        if session["status"] == "running":
            raise Error("The benchmark is still running: stop it first.")
        try:
            _send(session, _Database(), replace=True)
        except web.ClientError as error:
            raise Error(f"It could not be sent: {error}") from None
        _save(session | {"synced": True, "startSent": True})
        return summary(session)


def _called(session: dict) -> str:
    return session.get("process") or session["results"].get("app", "")


def summary(session: dict) -> str:
    """A finished benchmark in some sentences."""
    got = session["results"]
    text = f"{session['name']}: {session['status']}."
    if got.get("exact"):
        text += (f" {_called(session)}: {_n(got['fps_avg'])} FPS on average, 1% low {_n(got['fps_1pct_low'])} FPS, {got['frames']} frames"
                 + (f", {got['stutters']} stutters" if got["stutters"] else "") + ".")
        if not got.get("capture_complete", True):
            text += " Frames are missing, see its notes."
    elif "sampled_fps_avg" in got:
        text += f" {got['app']}: about {_n(got['sampled_fps_avg'])} FPS on average, from samples: the frames were not recorded."
    else:
        text += " No game was measured."
    if not any(k.startswith(SENSORS) for k in got):
        text += " There are no sensor values, see its notes."
    elif got.get("coverage_pct", 100) < 90:
        text += f" Sensor values cover {_n(got['coverage_pct'])}% of the time."
    return text


# ---------------------------------------------------------------------- compare

def compare(baseline: str, candidate: str, noise: float = NOISE) -> dict:
    """
    Two finished benchmarks beside each other. rows: {metric, baseline, candidate, delta, percent, verdict}. config: what was different on
    the PC, {label, old, new}. warnings: why they may not be comparable, as sentences. baseline and candidate: their sessions.
    """
    a, b = find(baseline), find(candidate)
    for session in (a, b):
        if session["status"] == "running":
            raise Error(f"{session['name']} is still running: stop it first.")
    old, new = (s.get("config", {}) for s in (a, b))
    return {"baseline": a, "candidate": b, "rows": comparison(a["results"], b["results"], noise), "warnings": warnings(a, b), "config": [
        {"label": (new.get(k) or old[k])["Label"], "old": old.get(k, {}).get("Value", ""), "new": new.get(k, {}).get("Value", "")}
        for k in dict.fromkeys((*new, *old)) if old.get(k, {}).get("Value") != new.get(k, {}).get("Value")]}


def comparison(a: dict, b: dict, noise: float = NOISE) -> list[dict]:
    """Compare-BenchmarkResult. better and worse only where more or less is either."""
    rows = []
    for metric, was in a.items():
        now = b.get(metric)
        if any(isinstance(v, (bool, str)) or v is None for v in (was, now)):
            continue
        delta, direction = now - was, BETTER.get(metric, 0)
        percent = round(100 * delta / abs(was), 1) if was else None
        verdict = ("" if not direction or percent is None else "same (within noise)" if abs(percent) < noise
                   else "better" if direction * delta > 0 else "worse")
        rows.append({"metric": metric, "baseline": float(was), "candidate": float(now), "delta": round(delta, 3), "percent": percent,
                     "verdict": verdict})
    return rows


def warnings(a: dict, b: dict) -> list[str]:
    """Why two benchmarks may not be comparable: Get-BenchmarkComparisonWarning."""
    both, found = (a, b), []
    got = [s["results"] for s in both]
    apps = [r.get("app", "") for r in got]
    if all(apps) and apps[0].lower() != apps[1].lower():
        found.append(f"DIFFERENT APPLICATIONS: {a['id']} measured {_called(a)}, {b['id']} measured {_called(b)}. The FPS values are not comparable.")
    elif any(apps) and not all(apps):
        found.append("Only one session records which application it measured: check both were the same game.")
    without = [s for s, r in zip(both, got) if r.get("fps_avg") is None and r.get("sampled_fps_avg") is None]
    if len(without) == 1:
        why = without[0]["results"].get("sampled_fps_note")
        found.append(f"Session {without[0]['id']} has no FPS values{f' ({why})' if why else ''}: FPS cannot be compared.")
    elif bool(got[0].get("exact")) != bool(got[1].get("exact")):
        found.append("One session has exact FPS and the other only sampled FPS: compare like with like.")
    for s, r in zip(both, got):
        if r.get("app_ambiguous"):
            found.append(f"Session {s['id']}: the application was ambiguous (another one had nearly as many frames): {r.get('notes', '')}")
        if r.get("capture_complete") is False:
            found.append(f"Session {s['id']}: the frame capture is incomplete (frames cover less of the session than it lasted).")
    part = [r.get("telemetry_window") == "drawing" for r in got]
    if all("coverage_pct" in r for r in got) and part[0] != part[1]:
        x, y = both if part[0] else (b, a)
        found.append(f"Different windows: temperatures, power, clocks and load cover only the time the program was drawing in {x['id']}, and the "
                     f"whole session, menus and loading included, in {y['id']}.")
    if a["name"].lower() != b["name"].lower():
        found.append(f"Different benchmarks: '{a['name']}' vs '{b['name']}'.")
    return found + [f"Session {s['id']} has only {_n(r['coverage_pct'])}% telemetry coverage." for s, r in zip(both, got) if r.get("coverage_pct", 100) < 90]
