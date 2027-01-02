"""ltfa/benchmark.py. benchmark-windows.json has what the Windows edition makes of the same frames and sensor values, all made up."""
import json
import os
import re
import socket
import tempfile
import threading
import time
import unittest
from datetime import UTC, datetime, timedelta
from pathlib import Path
from unittest import mock

from ltfa import benchmark, settings, setup
from ltfa import http as web
from ltfa.benchmark import Error
from tests import fake_system

HERE = Path(__file__).resolve().parent
WINDOWS = json.loads((HERE / "fixtures/benchmark-windows.json").read_text(encoding="utf-8"))
T0 = datetime(2026, 12, 8, 20, tzinfo=UTC)


def frame_times(p: dict) -> list[tuple[float, float]]:
    """When each frame was, in seconds, and the milliseconds since the one before: the lines of New-FrameTime in the fixture's script."""
    x, at, spikes, found = p["seed"], round(p["at"] * 1_000_000), dict(map(tuple, p["spikes"])), []
    for i in range(p["count"]):
        x = (x * 1103515245 + 12345) % 2147483648
        us = spikes.get(i, p["base"] + (x >> 8) % p["spread"])
        at += us
        found.append((at / 1e6, us / 1000))
    return found


def program(name: str, pid: int, at: float, count: int, base: int, spread: int = 1, seed: int = 1) -> dict:
    return {"process": name, "pid": pid, "at": at, "count": count, "base": base, "spread": spread, "seed": seed, "spikes": []}


def reports(programs: list[dict], seconds: float, *, start: float = T0.timestamp(), every: float = 2.003, run: str = "a1") -> list[dict]:
    """What ltfa-frames writes of them: one report after the other, the first begun a little before the benchmark."""
    clock, begin, number, found = 5000.0, -1.2, 40, []
    frames = [(p["process"], p["pid"], frame_times(p)) for p in programs]
    while begin < seconds:
        end = begin + every
        games = [{"process": name, "pid": pid, "ms": [ms for at, ms in of if begin <= at < end]} for name, pid, of in frames]
        found.append({"run": run, "number": number, "from": clock + begin, "to": clock + end, "time": start + end, "lost": 0,
                      "games": [g for g in games if g["ms"]]})
        begin, number = end, number + 1
    return found


def steady(seconds: float, ms: float = 10.0, *, name: str = "Game.exe", at: float = 0.0) -> list[dict]:
    return reports([program(name, 7, at, int((seconds - at) * 1000 / ms), int(ms * 1000))], seconds)


def rows(answer: dict) -> list[dict]:
    return [{**(s.get("tags") or {}), **dict(zip(s["columns"], values))} for s in answer.get("series") or [] for values in s["values"]]


ANSWERS = {query.replace(' AND "process" =~ /\\.exe$/', ""): rows(answer) for query, answer in WINDOWS["answers"].items()}


def parts(line: str) -> tuple[str, dict[str, str]]:
    """Of line protocol: what is before the fields and the time, and the fields."""
    head, values, at = re.fullmatch(r"((?:\\.|[^ ])+) (.+) (\d+)", line, re.S).groups()
    return f"{head} {at}", dict(re.findall(r'(\w+)=("(?:\\.|[^"])*"|[^,]*)', values))


class SameAsWindows(unittest.TestCase):
    """Equal results from equal frames and sensor values."""
    maxDiff = None

    def measured(self, case: dict) -> benchmark.Measured:
        most = case.get("maxSeconds", 7200)
        recording = benchmark.read_frames(reports(case["programs"], case["seconds"]), T0.timestamp(), min(case["seconds"], most))
        self.assertEqual(recording.gaps, [])
        return benchmark.measure(recording, case["seconds"], game=case.get("game", ""), app=case.get("app", ""), most=most)

    def same(self, got: dict, want: dict) -> None:
        want = {k: v.replace("pass -Gpu", "give the number with --gpu" if "both" in v else "give its number with --gpu") if isinstance(v, str) else v
                for k, v in want.items()}
        self.assertAlmostEqual(got.pop("telemetry_window_s", 0), want.pop("telemetry_window_s", 0), delta=0.11)
        self.assertEqual(got, want)

    def test_frames(self):
        for case in WINDOWS["scenarios"]:
            with self.subTest(case["name"]):
                if "error" in case:
                    with self.assertRaises(Error) as caught:
                        self.measured(case)
                    self.assertEqual(str(caught.exception), case["error"])
                    continue
                got = self.measured(case)
                self.assertEqual(got.program.app if got.program else None, case["app_measured"])
                self.assertEqual(got.notes, case["notes"])
                self.assertEqual(got.candidates, case["candidates"])
                if case["drawing"]:
                    for mine, theirs in zip(got.window, case["drawing"], strict=True):
                        self.assertAlmostEqual(mine, theirs, delta=0.02)
                else:
                    self.assertIsNone(got.window)
                results, _ = benchmark.work_out({"host": "MADE-UP-PC"}, got, None, T0, T0 + timedelta(seconds=case["seconds"]), game=case.get("game", ""))
                self.same(results, case["results"])

    def test_sensor_values(self):
        for case in WINDOWS["telemetry"]:
            with self.subTest(case["pc"], start=case["from"]):
                got = benchmark.telemetry(ANSWERS.__getitem__, case["pc"], T0 + timedelta(seconds=case["from"]), T0 + timedelta(seconds=case["to"]),
                                          game=case["game"], gpu=case["gpu"])
                self.same(got, case["results"])

    def test_whole_results(self):
        for case in WINDOWS["whole"]:
            scenario = WINDOWS["scenarios"][case["scenario"]]
            with self.subTest(scenario["name"]):
                measured = self.measured(scenario)
                if scenario["drawing"]:
                    measured.window = tuple(scenario["drawing"])        # to the microsecond, as the queries were asked for it
                results, _ = benchmark.work_out({"host": "MADE-UP-PC"}, measured, ANSWERS.__getitem__, T0, T0 + timedelta(seconds=scenario["seconds"]))
                self.same(results, case["results"])

    def test_graphics_card(self):
        for case in WINDOWS["cards"]:
            got = benchmark.select_gpu(dict(map(tuple, case["loads"])), case["requested"])
            want = case["chosen"]
            self.assertEqual((got[0], got[1], got[2].split(";")[0]), (want["Index"], want["Selection"], want["Note"].replace("; pass -Gpu", "").split(";")[0]))

    def test_lines_for_influxdb(self):
        for case in WINDOWS["sessions"]:
            session = case["session"]
            self.assertEqual(benchmark.start_line(session), case["start"])
            self.assertEqual(benchmark.span_line(session), case["span"])
            sent = mock.Mock(ask=None)
            benchmark._send(session, sent)
            result, span = sent.write.call_args[0][0]
            self.assertEqual(span, case["span"])
            self.assertEqual(parts(result), parts(case["result"]))

    def test_names_in_line_protocol(self):
        cases = json.loads((HERE.parents[1] / "tests/fixtures/line-protocol-cases.json").read_text(encoding="utf-8"))
        for case in cases["names"]:
            with self.subTest(case["name"]):
                if "written" in case:
                    self.assertEqual(benchmark._tag_problem(case["name"]) and "\u2028" not in case["name"], "" if "\u2028" not in case["name"] else False)
                    self.assertEqual(benchmark._point("m", {"k": case["name"]}, {"f": 1}, T0).split(" f=")[0], f"m,k={case['written']}")
                else:
                    self.assertNotEqual(benchmark._tag_problem(case["name"]), "")

    def test_ids(self):
        at = time.mktime((2026, 12, 8, 21, 14, 5, 0, 0, -1))
        for case in WINDOWS["ids"]:
            self.assertEqual(benchmark.session_id(case["name"], at), case["id"])

    def test_comparison(self):
        sessions = [s["session"] for s in WINDOWS["sessions"]]
        for case in WINDOWS["compare"]:
            a, b = sessions[case["baseline"]], sessions[case["candidate"]]
            self.assertEqual(benchmark.comparison(a["results"], b["results"]), [
                {"metric": r["Metric"], "baseline": r["Baseline"], "candidate": r["Candidate"], "delta": r["Delta"], "percent": r["DeltaPct"],
                 "verdict": r["Verdict"]} for r in case["rows"]])
            named = [{**s, "process": s["results"]["app"] + ".exe"} for s in (a, b)]
            self.assertEqual(benchmark.warnings(*named), case["warnings"])

    def test_programs_that_are_no_games(self):
        self.assertEqual(benchmark.NO_GAMES.pattern, f"({WINDOWS['exclude']})")


class Frames(unittest.TestCase):
    def read(self, given: list[dict], seconds: float) -> benchmark.Recording:
        return benchmark.read_frames(given, T0.timestamp(), seconds)

    def test_a_missing_report_is_named_and_not_filled(self):
        given = steady(60)
        del given[10:13]
        got = self.read(given, 60)
        self.assertEqual([(round(a), round(b)) for a, b in got.gaps], [(19, 25)])
        measured = benchmark.measure(got, 60)
        self.assertFalse(measured.results["capture_complete"])
        self.assertIn("no frames are known for 19 to 25 s after the start", "; ".join(measured.notes))
        self.assertAlmostEqual(measured.results["capture_duration_s"], 60 - 3 * 2.003, delta=0.1)
        self.assertEqual(measured.results["frametime_max_ms"], 10)
        self.assertAlmostEqual(measured.window[1], 60, delta=0.05)

    def test_reports_that_begin_late_or_end_early(self):
        got = self.read(steady(60)[3:-4], 60)
        self.assertEqual([(round(a), round(b)) for a, b in got.gaps], [(0, 5), (53, 60)])

    def test_another_run_is_a_gap_also_when_numbers_follow(self):
        given = steady(60)
        for report in given[10:]:
            report |= {"run": "b2", "from": report["from"] + 3, "to": report["to"] + 3, "time": report["time"] + 3}
        self.assertEqual([(round(a), round(b)) for a, b in self.read(given, 60).gaps], [(19, 22)])

    def test_lost_events_leave_out_what_may_be_wrong(self):
        given = steady(60)
        given[10]["lost"] = 5
        given[11]["games"][0]["ms"][0] = 30.0            # its frame before may be one that was dropped
        measured = benchmark.measure(self.read(given, 60), 60)
        self.assertEqual(measured.results["frametime_max_ms"], 10)
        self.assertFalse(measured.results["capture_complete"])
        self.assertIn("19 to 21 s after the start: the system dropped events", "; ".join(measured.notes))

    def test_sleep_is_no_gap_and_no_long_frame(self):
        given = steady(60)
        for report in given[10:]:
            report["time"] += 3600                       # the clock of the reports stands still meanwhile
        got = self.read(given, 3660)
        self.assertEqual(got.gaps, [])
        measured = benchmark.measure(got, 3660)
        self.assertEqual(measured.results["frametime_max_ms"], 10)
        self.assertIn("the PC slept for 3600 s", measured.notes)
        self.assertAlmostEqual(measured.window[1], 3660, delta=0.05)

    def test_a_report_counts_once(self):
        given = steady(60)
        again = given[:20] + given[6:20] + given[20:] + given[-3:]
        self.assertEqual(self.read(again, 60), self.read(given, 60))

    def test_frames_before_and_after_the_benchmark_do_not_count(self):
        given = reports([program("Game.exe", 7, -1.2, 2000, 10000)], 10)
        got = self.read(given, 5)
        self.assertAlmostEqual(got.programs[0].frames, 500, delta=2)

    def test_a_freeze_is_one_long_frame(self):
        case = {**program("Game.exe", 7, 0, 3000, 10000), "spikes": [[1000, 7000000]]}
        measured = benchmark.measure(self.read(reports([case], 37), 37), 37)
        self.assertEqual(measured.results["frametime_max_ms"], 7000)
        self.assertTrue(measured.results["capture_complete"])

    def test_a_native_game_keeps_its_name(self):
        measured = benchmark.measure(self.read(steady(30, name="hades2"), 30), 30, game="other")
        self.assertEqual(measured.program.app, "hades2")
        self.assertEqual(measured.notes, ["other was named, but drew no frames: measured hades2 instead (2999 frames)"])

    def test_nothing_recorded(self):
        got = self.read([], 30)
        self.assertEqual((got.programs, got.gaps), ([], [(0, 30)]))
        self.assertEqual(benchmark.measure(got, 30).results, {})


class Recorder(unittest.TestCase):
    """What is copied from the folder of ltfa-frames."""

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.reports, self.file = Path(folder.name) / "run/ltfa-frames/reports", Path(folder.name) / "frames.jsonl"
        self.reports.mkdir(parents=True)
        self.file.touch()
        patch = mock.patch.dict(os.environ, {"LTFA_TEST_ROOT": folder.name})
        patch.start()
        self.addCleanup(patch.stop)
        self.began = time.monotonic()
        self.recorder = benchmark._Recorder(self.file, T0.timestamp(), benchmark._uptime())

    def write(self, number: int, **more) -> Path:
        """The report from number - 1 to number seconds after the start."""
        path = self.reports / f"{number}.json"
        path.write_text(json.dumps({"run": "a1", "number": number, "from": self.began + number - 1, "to": self.began + number, "time": 0.0, "lost": 0,
                                    "games": [], **more}), encoding="utf-8")
        return path

    def recorded(self) -> list[int]:
        self.recorder.collect()
        self.assertEqual(self.recorder.problem, "")
        return [r["number"] for r in benchmark._recorded(self.file)]

    def test_one_that_is_deleted_while_they_are_listed(self):
        """The others are neither left out nor taken again."""
        for number in range(1, 16):
            self.write(number)
        self.assertEqual(self.recorded(), [*range(1, 16)])
        self.write(16)
        gone = mock.Mock(path=str(self.reports / "1.json"), **{"stat.side_effect": FileNotFoundError})
        gone.name = "1.json"
        (self.reports / "1.json").unlink()
        with mock.patch("os.scandir", return_value=[gone, *os.scandir(self.reports)]):
            self.assertEqual(self.recorded(), [*range(1, 17)])
        self.assertEqual(self.recorded(), [*range(1, 17)])

    def test_their_order_when_the_clock_was_set_back_between_them(self):
        """The times of the files are of the clock that people set: the newest one can look like the oldest."""
        for number, at in ((1, 1000), (2, 1002), (3, 999), (4, 1001)):
            os.utime(self.write(number), (at, at))
        self.assertEqual(self.recorded(), [1, 2, 3, 4])

    def test_times_of_a_clock_that_nobody_sets(self):
        self.write(1, time=T0.timestamp() - 3600)
        self.write(0, time=T0.timestamp() + 3600)           # from before the start
        self.assertEqual(self.recorded(), [1])
        self.assertAlmostEqual(next(benchmark._recorded(self.file))["time"], T0.timestamp() + 1, delta=0.05)
        self.assertAlmostEqual(self.recorder.until, T0.timestamp() + 1, delta=0.05)
        self.assertAlmostEqual(self.file.stat().st_mtime, T0.timestamp(), delta=5)


REAL = benchmark._Database


class Database:
    """Stands in for benchmark._Database, and answers with nothing unless told."""
    major = 1

    def __init__(self, ask=lambda query: []):
        self.ask, self.lines, self.deleted, self.refuses = ask, [], [], False

    def write(self, lines: list[str]) -> None:
        if self.refuses:
            raise web.ClientError("Cannot reach InfluxDB.")
        self.lines += lines

    def delete(self, statement: str) -> None:
        self.deleted.append(statement)
        if self.major == 2:
            raise web.ClientError("The answer is not InfluxDB's.")           # an empty one, after it was deleted


class Home(unittest.TestCase):
    """A made-up PC for whole benchmarks, with a stand-in for ltfa-frames that writes a report every 0.3 seconds."""

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.reports = self.root / "root/run/ltfa-frames/reports"
        self.reports.mkdir(parents=True)
        self.database = Database()
        for patch in (mock.patch.dict(os.environ, {"HOME": str(self.root), "XDG_DATA_HOME": str(self.root / "data"), "XDG_CONFIG_HOME":
                                                   str(self.root / "config"), "LTFA_TEST_ROOT": str(self.root / "root")}),
                      mock.patch("ltfa.collector.paused", lambda: self.paused), mock.patch("ltfa.benchmark._Database", self.connect),
                      mock.patch("ltfa.benchmark._boot", lambda: self.boot), mock.patch("ltfa.benchmark.LAST_REPORT", 1.5),
                      mock.patch("ltfa.collector.state", lambda: self.collector)):
            patch.start()
            self.addCleanup(patch.stop)
        self.paused, self.boot, self.offline, self.collector = False, "boot-1", False, "inactive"
        settings.save_settings(settings.Settings(influx_url="http://127.0.0.1:1"))
        settings.save_pc(settings.Pc("id", "made-up"))
        self.stop, self.writes, self.number, self.kept = threading.Event(), True, 0, 10 ** 6
        self.clock()
        writer = threading.Thread(target=self.write)
        self.ended = threading.Event()
        writer.start()
        self.addCleanup(writer.join)
        self.addCleanup(self.ended.set)
        self.addCleanup(self.stop.set)          # a test that fails leaves none running

    def connect(self) -> Database:
        if self.offline:
            raise web.ClientError("Cannot reach InfluxDB at http://127.0.0.1:1 (Connection refused).")
        return self.database

    def write(self) -> None:
        began = time.monotonic()
        while not self.ended.wait(0.3):
            now, self.number = time.monotonic(), self.number + 1
            if self.writes:
                count = round((now - began) * 100)
                path = self.reports / f"{self.number}.json"
                path.with_suffix(".tmp").write_text(json.dumps({
                    "run": "a1", "number": self.number, "from": began, "to": now, "time": time.time(), "lost": 0, "games": [
                        {"process": "Game.exe", "pid": 7, "ms": [(now - began) * 1000 / count] * count},
                        {"process": "Other.exe", "pid": 8, "ms": [(now - began) * 2000 / count] * (count // 2)}]}), encoding="utf-8")
                path.with_suffix(".tmp").replace(path)
                (self.reports / f"{self.number - self.kept}.json").unlink(missing_ok=True)
            began = now

    def run_for(self, seconds: float, **request) -> str:
        threading.Timer(seconds, self.stop.set).start()
        return benchmark.run({"name": "A run", **request}, self.stop)

    def clock(self, set_by: float = 0.0, after: float = 0.0) -> None:
        """The time of day, which is set once. Without that it is steady, also where the machine that runs the tests corrects its own."""
        wall, began = time.time(), time.monotonic()

        def now() -> float:
            passed = time.monotonic() - began
            return wall + passed + (set_by if passed > after else 0)
        patch = mock.patch("time.time", now)
        patch.start()
        self.addCleanup(patch.stop)


class Runs(Home):
    def test_start_to_result(self):
        said = []
        threading.Timer(6.5, self.stop.set).start()
        line = benchmark.run({"name": "A run", "notes": "new driver"}, self.stop, said.append)
        session = benchmark.find("latest")
        self.assertEqual(said, ["measuring", "working out the result"])
        self.assertEqual((session["status"], session["host"], session["synced"]), ("completed", "made-up", True))
        results = session["results"]
        self.assertTrue(results["exact"])
        self.assertTrue(results["capture_complete"], results["notes"])
        self.assertAlmostEqual(results["fps_avg"], 100, delta=2)
        self.assertAlmostEqual(results["session_duration_s"], 6.5, delta=0.5)
        self.assertAlmostEqual(results["capture_duration_s"], results["session_duration_s"], delta=0.3)
        self.assertRegex(line, r"^A run: completed\. Game\.exe: \d+(\.\d+)? FPS on average, 1% low ")
        self.assertEqual([x.split(",")[0] for x in self.database.lines], ["wtf_benchmark", "wtf_benchmark", "wtf_benchmark_span"])
        self.assertIn('text="Benchmark started: A run (new driver)"', self.database.lines[0])
        programs = benchmark.state()["last"]["programs"]
        self.assertEqual([(p["name"], p["used"]) for p in programs], [("Game", True), ("Other", False)])

        # Another program of it.
        line = benchmark.choose(session["id"], "Other")
        self.assertRegex(line, r"Other\.exe: (49|50|51)(\.\d+)? FPS")
        again = benchmark.find(session["id"])
        self.assertEqual((again["results"]["app"], again["results"]["app_source"]), ("Other", "chosen"))
        self.assertEqual([again[k] for k in ("start", "end", "status")], [session[k] for k in ("start", "end", "status")])
        with self.assertRaisesRegex(Error, "no frames of 'Third'"):
            benchmark.choose(session["id"], "Third")
        self.offline = True
        with self.assertRaisesRegex(Error, "was not changed"):
            benchmark.choose(session["id"], "Game")
        self.assertEqual(benchmark.find(session["id"]), again)

    def test_a_look_at_the_reports_that_takes_long(self):
        """The disk is busy while a game loads: nobody has set the clock."""
        real, looks = benchmark._Recorder.collect, []

        def collect(recorder) -> None:
            real(recorder)
            looks.append(1)
            if len(looks) == 3:
                time.sleep(2.2)
        with mock.patch.object(benchmark._Recorder, "collect", collect):
            benchmark.run({"name": "A run", "seconds": 6})
        session = benchmark.find("latest")
        self.assertNotIn("clockSetBy", session)
        self.assertNotIn("clock", session["results"]["notes"])
        self.frames_are_right(6)

    def test_a_length(self):
        began = time.monotonic()
        benchmark.run({"name": "A run", "seconds": 5})
        self.assertLess(time.monotonic() - began, 8)
        results = benchmark.find("latest")["results"]
        self.assertEqual(results["session_duration_s"], 5)
        self.assertNotIn("clock", results["notes"])

    def frames_are_right(self, seconds: float, unreported: float = 0.0) -> dict:
        """All of the last benchmark's frames, each once, and none from before or after it. unreported: how long before its end the last
        report can have come, when nobody waited for the next one."""
        results = benchmark.find("latest")["results"]
        self.assertAlmostEqual(results["session_duration_s"], seconds, delta=0.3)
        missing = results["session_duration_s"] - results["capture_duration_s"]
        self.assertTrue(-0.1 < missing < 0.3 + unreported, missing)
        self.assertNotRegex(results["notes"], "no frames are known for|slept")
        return results

    def test_the_clock_is_set(self):
        """It lasts as long as it should and has the frames of that time, and the result says that other values may not be."""
        for set_by, way in ((-3.0, "back"), (60.0, "forward")):
            with self.subTest(way):
                self.clock(set_by, after=2)
                began = time.monotonic()
                benchmark.run({"name": f"Set {way}", "seconds": 5})
                self.assertGreater(time.monotonic() - began, 4.9)
                results = self.frames_are_right(5)
                self.assertRegex(results["notes"], rf"the clock of this PC was set {way} by {abs(set_by):.0f} s during the session")
                self.assertTrue(results["capture_complete"])

    def test_the_clock_is_set_just_before_the_start(self):
        """Reports from before have a later time than the start then."""
        for set_by in (-2.5, 60.0):
            with self.subTest(set_by):
                time.sleep(2)
                self.clock(set_by)
                benchmark.run({"name": f"Before {set_by}", "seconds": 5})
                self.assertNotIn("clock", self.frames_are_right(5)["notes"])

    def test_the_clock_is_set_just_after_the_end(self):
        """While the report with the last frames is awaited: those that come later are not of the benchmark."""
        for set_by in (-1.3, 60.0):
            with self.subTest(set_by):
                benchmark.run({"name": f"After {set_by}", "seconds": 5}, None, lambda text: self.clock(set_by) if text.startswith("working") else None)
                self.assertTrue(self.frames_are_right(5)["capture_complete"])

    def test_the_clock_is_set_and_it_is_cut_short(self):
        """It ends when its process did, by a clock that nobody sets, and the result says what was set."""
        for set_by, way in ((-3.0, "back"), (60.0, "forward")):
            with self.subTest(way):
                self.clock(set_by, after=1.5)
                self.killed(3.5)
                time.sleep(1)
                self.assertIn("interrupted", benchmark.finish())
                results = self.frames_are_right(3.5, unreported=0.4)
                self.assertRegex(results["notes"], rf"the clock of this PC was set {way} by {abs(set_by):.0f} s during the session")

    def killed(self, after: float) -> None:
        """A benchmark whose process ends in the middle, after some seconds."""
        real, end = benchmark._Recorder.collect, time.monotonic() + after

        def collect(recorder) -> None:
            real(recorder)
            if time.monotonic() > end - 0.05:
                raise KeyboardInterrupt
        # It looks once a second: one that wakes it in time.
        threading.Timer(after, self.stop.set).start()
        with mock.patch.object(benchmark._Recorder, "collect", collect), self.assertRaises(KeyboardInterrupt):
            benchmark.run({"name": f"Killed {after} {end}"}, self.stop)
        self.stop.clear()

    def test_sensor_values_after_the_clock_was_set_forward(self):
        """They have later times, and are of the benchmark all the same."""
        asked = []
        self.database.ask = lambda query: asked.append(query) or []
        self.clock(60.0, after=2)
        benchmark.run({"name": "A run", "seconds": 5})
        session = benchmark.find("latest")
        until = max(benchmark._parse(x) for x in re.findall(r"time <= '([^']+)'", asked[0]))
        self.assertAlmostEqual((until - benchmark._parse(session["end"])).total_seconds(), 60, delta=0.5)

    def test_cancelled(self):
        self.stop.cancelled = True
        self.offline = True
        self.assertIn("A run: aborted.", self.run_for(1))
        session = benchmark.find("latest")
        self.assertEqual((session["status"], session["synced"]), ("aborted", False))
        self.assertIn("InfluxDB could not be reached", session["results"]["notes"])
        self.offline = False
        benchmark.send(session["id"])
        self.assertTrue(benchmark.find("latest")["synced"])
        self.assertEqual(len(self.database.lines), 3)            # with the marker of the start, which could not be sent then

    def test_waits_before_the_start(self):
        line = self.run_for(0.5, delay=60)
        self.assertIn("stopped before it began", line)
        self.assertEqual(benchmark.sessions(), [])
        self.assertEqual(self.database.lines, [])

    def test_state_while_it_waits_and_runs(self):
        thread = threading.Thread(target=benchmark.run, args=({"name": "A run", "delay": 1}, self.stop))
        thread.start()
        time.sleep(0.6)
        waiting = benchmark.state()["running"]
        self.assertGreater(waiting["started"], time.time())
        time.sleep(1.2)
        running = benchmark.state()["running"]
        self.assertLess(running["started"], time.time())
        self.assertEqual(running["name"], "A run")
        if benchmark.fcntl:
            self.assertEqual((running["interrupted"], running["open_because"]), (False, ""))
            with self.assertRaisesRegex(Error, "Another benchmark is running"):
                benchmark.run({"name": "Second"})
            with self.assertRaisesRegex(Error, "Another benchmark is running"):
                benchmark.finish()
            self.assertTrue(benchmark.stop(cancel=True))         # as another process does it
        else:
            self.stop.set()
        thread.join()
        self.assertEqual(benchmark.find("latest")["status"], "aborted" if benchmark.fcntl else "completed")
        self.assertIsNone(benchmark.state()["running"])
        self.assertFalse(benchmark.stop())

    def test_not_while_paused(self):
        self.paused = True
        with self.assertRaisesRegex(Error, "paused"):
            benchmark.run({"name": "A run"})
        self.assertEqual(benchmark.sessions(), [])

    def test_paused_while_it_waited(self):
        threading.Timer(0.3, setattr, (self, "paused", True)).start()
        with self.assertRaisesRegex(Error, "paused"):
            benchmark.run({"name": "A run", "delay": 1})
        self.assertEqual(benchmark.sessions(), [])

    def test_no_frames(self):
        self.writes = False
        line = self.run_for(1)
        self.assertIn("No game was measured.", line)
        results = benchmark.find("latest")["results"]
        self.assertFalse(results["exact"])
        self.assertFalse([k for k in results if k.startswith(("fps", "frame"))])
        self.assertIn("no exact FPS: ltfa-frames.service gave no report", results["notes"])

    def test_influxdb_away_at_the_end(self):
        self.offline = True
        with self.assertRaisesRegex(Error, "stays open and its end is kept"):
            self.run_for(1)
        end = benchmark._open()["stopRequestedAt"]
        running = benchmark.state()["running"]
        self.assertEqual((running["name"], running["interrupted"], running["open_because"]), ("A run", True, "influxdb"))
        self.offline = False
        self.assertIn("A run: completed.", benchmark.finish())
        session = benchmark.find("latest")
        self.assertEqual(session["end"], end)
        self.assertNotIn("openBecause", session)

    def test_influxdb_that_does_not_answer_takes_no_frames(self):
        """It takes connections and says nothing, so that each sign-in takes 15 seconds to fail. ltfa-frames keeps its last reports only."""
        self.kept = 8                                            # 2.4 seconds of them
        listener = socket.create_server(("127.0.0.1", 0))
        self.addCleanup(listener.close)
        settings.save_settings(settings.Settings(influx_url=f"http://127.0.0.1:{listener.getsockname()[1]}"))
        began = time.monotonic()
        with mock.patch("ltfa.benchmark._Database", REAL), self.assertRaisesRegex(Error, "stays open and its end is kept"):
            # At its end InfluxDB refuses at once: this test is not about the wait for the result.
            benchmark.run({"name": "A run", "seconds": 5}, None, lambda text: listener.close() if text.startswith("working") else None)
        self.assertLess(time.monotonic() - began, 12)
        self.assertIn("A run: completed.", benchmark.finish())
        self.assertTrue(self.frames_are_right(5)["capture_complete"])
        self.assertEqual(len(self.database.lines), 3)            # with the marker of the start, which could not be sent then

    def test_the_start_is_marked_while_it_runs(self):
        """InfluxDB answers late. What it has then is not sent a second time."""
        answers = threading.Event()
        self.addCleanup(answers.set)
        with mock.patch("ltfa.benchmark._Database", lambda: answers.wait(20) and self.database):
            thread = threading.Thread(target=benchmark.run, args=({"name": "A run"}, self.stop))
            thread.start()
            time.sleep(1)
            self.assertEqual(self.database.lines, [])
            answers.set()
            time.sleep(1)
            self.assertEqual([x.split(",")[0] for x in self.database.lines], ["wtf_benchmark"])
            self.assertIn("Benchmark started: A run", self.database.lines[0])
            self.stop.set()
            thread.join()
        self.assertEqual(len(self.database.lines), 3)

    def test_influxdb_refuses_the_result(self):
        self.database.refuses = True
        self.assertIn("not in InfluxDB yet: Cannot reach InfluxDB.", self.run_for(1))
        self.assertFalse(benchmark.find("latest")["synced"])

    def cut_short(self) -> None:
        """A benchmark whose process ended after a second."""
        with mock.patch("ltfa.benchmark._close", side_effect=KeyboardInterrupt), self.assertRaises(KeyboardInterrupt):
            self.run_for(1.5)
        session = benchmark._open()
        for key in ("stopRequestedAt", "stopStatus", "captureStopped"):
            del session[key]
        benchmark._save(session)

    def test_cut_short_by_a_restart(self):
        self.cut_short()
        self.boot = "boot-2"
        frames = benchmark._frames(benchmark._open())
        last = time.time() - 0.2
        with open(frames, "a", encoding="utf-8") as file:
            file.write('{"run": "a1", "num')                     # the line it was writing
        os.utime(frames, (last, last))
        running = benchmark.state()["running"]
        self.assertEqual((running["interrupted"], running["open_because"]), (True, "restart"))
        self.offline = True                                      # and then a second reason
        with self.assertRaisesRegex(Error, "stays open and its end is kept"):
            benchmark.finish()
        self.assertEqual(benchmark.state()["running"]["open_because"], "influxdb")
        self.offline = False
        time.sleep(1)
        self.assertIn("A run: interrupted.", benchmark.finish())
        session = benchmark.find("latest")
        self.assertAlmostEqual(benchmark._parse(session["end"]).timestamp(), last, delta=0.01)
        self.assertEqual(session["restartedAt"], session["end"])
        self.assertFalse(session["results"]["capture_complete"])
        self.assertTrue(session["results"]["exact"])
        self.assertIn("the PC restarted during the session", session["results"]["notes"])
        with self.assertRaisesRegex(Error, "No benchmark is running"):
            benchmark.finish()

    def test_cut_short_without_a_restart(self):
        self.cut_short()
        benchmark.finish(cancel=True)
        session = benchmark.find("latest")
        self.assertEqual(session["status"], "aborted")
        self.assertNotIn("restartedAt", session)
        self.assertIn("the program that recorded it ended during the session", session["results"]["notes"])

    def test_cut_short_while_it_waited(self):
        with mock.patch("ltfa.benchmark._stopped", side_effect=KeyboardInterrupt), self.assertRaises(KeyboardInterrupt):
            benchmark.run({"name": "A run", "delay": 60})
        running = benchmark.state()["running"]
        self.assertEqual((running["interrupted"], running["open_because"]), (True, "not begun"))
        self.assertIn("before it began", benchmark.finish())
        self.assertEqual(benchmark.sessions(), [])

    def test_not_while_setup_runs(self):
        """At its end setup restarts the collector and the control service."""
        def refused() -> None:
            with self.assertRaisesRegex(Error, "^Setup of LTFA is running. Wait until it is done.$"):
                benchmark.run({"name": "A run", "seconds": 5})
            self.assertEqual([p.name for p in benchmark.folder().iterdir() if p.name != ".lock"], [])
        with mock.patch("ltfa.setup.busy", lambda: True):
            refused()
        if benchmark.fcntl:
            with setup._locked():
                refused()
        self.assertEqual(self.database.lines, [])

    def test_setup_that_begins_at_the_same_moment(self):
        """Each of the two makes itself known first and looks for the other then: one of them sees the other, whoever is first."""
        seen = []
        with mock.patch("ltfa.setup.busy", lambda: seen.append(benchmark.state()["running"]["name"]) or True), self.assertRaises(Error):
            benchmark.run({"name": "A run", "delay": 1, "seconds": 5})
        self.assertEqual(seen, ["A run"])

    def test_a_full_disk_ends_the_frames_and_says_so(self):
        real = open

        def full(path, mode="r", **more):
            if str(path).endswith("frames.jsonl") and mode == "a" and time.monotonic() > begun + 1.5:
                raise OSError(28, "No space left on device")
            return real(path, mode, **more)
        begun = time.monotonic()
        with mock.patch("ltfa.benchmark.open", full, create=True):
            self.run_for(3)
        results = benchmark.find("latest")["results"]
        self.assertEqual(results["capture_stopped"], "No space left on device")
        self.assertFalse(results["capture_complete"])
        self.assertLess(results["capture_duration_s"], 2.5)

    def test_names(self):
        for name, why in (("", "1 to 100"), ("x" * 101, "1 to 100"), ("a\nb", "one line"), ("a\\", "backslash")):
            with self.assertRaisesRegex(Error, why):
                benchmark.run({"name": name})
        for more in ({"seconds": 4}, {"seconds": 7201}, {"delay": 601}):
            with self.assertRaisesRegex(Error, "length must be"):
                benchmark.run({"name": "x", **more})


class Values(Home):
    """The sensor values of a result, and what is said while it is worked out."""

    def test_influxdb_that_answers_only_the_first_question(self):
        """It hangs from then on: the benchmark stays open as with one that is off, and not after 15 questions of 15 seconds each."""
        asked = []

        def hangs(query: str) -> list[dict]:
            asked.append(query)
            raise web.ClientError("InfluxDB did not answer within 15 seconds.")
        self.database.ask = hangs
        for close in (lambda: self.run_for(1), benchmark.finish):
            del asked[:]
            with self.assertRaisesRegex(Error, "InfluxDB did not answer every question .* stays open and its end is kept"):
                close()
            self.assertEqual(len(asked), 1)
            running = benchmark.state()["running"]
            self.assertEqual((running["interrupted"], running["open_because"], benchmark.state()["last"]), (True, "influxdb", None))
        self.assertEqual(len(self.database.lines), 1, "the marker of the start")

        # Cancelling needs no InfluxDB, and the result says only what is known.
        line = benchmark.finish(cancel=True)
        self.assertRegex(line, r"^A run: aborted\. Game\.exe: .* There are no sensor values, see its notes\.$")
        notes = benchmark.find("latest")["results"]["notes"]
        self.assertIn("telemetry queries failed: gpu_selection,gpu_temp_avg_c,", notes)
        self.assertIn("coverage_cpu_temp,coverage_memory_load", notes)
        self.assertNotRegex(notes, "sampled no FPS|no telemetry found|no GPU load readings")

    def sensors(self, query: str) -> list[dict]:
        """One sensor, whose values cover all of a benchmark."""
        if "wtf_collector_health" in query:
            return [{"time": "2026-12-08T20:00:00Z", "last": 120}]
        if "cpu_package_temperature" not in query:
            return []
        first, last = (benchmark._parse(x) for x in re.findall(r"time >= '([^']+)' AND time <= '([^']+)'", query)[0])
        if query.startswith('SELECT "value"'):
            return [{"time": benchmark._iso(at), "value": 61.0} for at in (first, last)]
        return [{"mean": 61.0, "max": 62.0}]

    def test_values_that_come_after_the_end(self):
        """The collector sends what it has every 10 seconds, and what it kept while InfluxDB was away."""
        self.collector, self.offline = "active", True
        with self.assertRaises(Error):
            self.run_for(1)
        end = benchmark._parse(benchmark._open()["stopRequestedAt"])
        self.offline, began, asked = False, time.monotonic(), []

        def ask(query: str) -> list[dict]:
            asked.append(query)
            return self.sensors(query) if time.monotonic() > began + 3 else []
        self.database.ask = ask
        line = benchmark.finish()
        self.assertTrue(3 <= time.monotonic() - began < 6, time.monotonic() - began)
        results = benchmark.find("latest")["results"]
        self.assertEqual(results["cpu_temp_avg_c"], 61)
        self.assertNotIn("sensor values", line)
        self.assertNotIn("no telemetry found", results["notes"], "it was too short to say how much of it has values")
        waited = [q for q in asked if "wtf_collector_health" in q]
        self.assertTrue(3 <= len(waited) <= 5, len(waited))
        self.assertIn('"host" = \'made-up\'', waited[0])
        self.assertEqual(re.search("time > '(.+)'", waited[0])[1], benchmark._time(end - timedelta(seconds=10)), "what was read last before the end")

    def test_one_that_ended_days_ago(self):
        """InfluxDB 3 Core refuses a question about more than about 3 days, and everything since the end can be more. The values are there."""
        self.collector, self.offline = "active", True
        with self.assertRaises(Error):
            self.run_for(1)
        self.offline, began = False, time.monotonic()

        def ask(query: str) -> list[dict]:
            if "wtf_collector_health" in query and "time <= " not in query:
                raise web.ClientError("InfluxDB: Query would scan 432 Parquet files, exceeding the file limit.", 200)
            return self.sensors(query)
        self.database.ask = ask
        self.assertIn("A run: completed.", benchmark.finish())
        self.assertEqual(benchmark.find("latest")["results"]["cpu_temp_avg_c"], 61)
        self.assertLess(time.monotonic() - began, 5)

    def test_a_wait_that_is_refused_keeps_nothing_open(self):
        """It counts as no value yet. Whether the values can be read is decided by the questions for them."""
        self.collector, left = "active", 0

        def ask(query: str) -> list[dict]:
            nonlocal left
            if "wtf_collector_health" in query:
                left -= 1
                if left >= 0:
                    raise web.ClientError("InfluxDB refused the request (503).", 503)
            return self.sensors(query)
        self.database.ask = ask
        for refused, over in ((2, True), (99, False)):
            left, self.stop = refused, threading.Event()
            with self.subTest(refused), mock.patch("ltfa.benchmark.LAST_VALUES", 2.5):
                self.assertIn("A run: completed.", self.run_for(1, name=f"Run {refused}").replace(f"Run {refused}", "A run"))
                self.assertEqual(benchmark.find("latest")["results"]["cpu_temp_avg_c"], 61)
                self.assertEqual(left < 0, over, "it went on to ask")

    def test_values_that_never_come(self):
        self.collector, began = "active", time.monotonic()
        with mock.patch("ltfa.benchmark.LAST_VALUES", 1.5):
            line = self.run_for(1)
        self.assertTrue(2.4 < time.monotonic() - began < 9)
        self.assertRegex(line, r"^A run: completed\. Game\.exe: .* There are no sensor values, see its notes\.$")

    def test_influxdb_that_goes_while_the_values_are_awaited(self):
        self.collector = "active"
        self.database.ask = mock.Mock(side_effect=web.ClientError("Cannot reach InfluxDB."))
        with self.assertRaisesRegex(Error, "stays open and its end is kept"):
            self.run_for(1)
        self.assertEqual(self.database.ask.call_count, 1)

    def test_no_values_are_awaited_that_nobody_sends(self):
        self.database.ask = mock.Mock(return_value=[])
        for self.collector, cancel in (("inactive", False), ("active", True)):
            self.stop = threading.Event()
            self.stop.cancelled = cancel
            self.run_for(1)
            self.assertEqual([c for c in self.database.ask.call_args_list if "wtf_collector_health" in c[0][0]], [])
        self.collector, self.database.ask, self.stop = "active", None, threading.Event()     # no sign-in can read
        began = time.monotonic()
        self.assertIn("There are no sensor values", self.run_for(1))
        self.assertLess(time.monotonic() - began, 6)

    def test_values_after_the_clock_was_set_forward(self):
        """Those of its end have later times, and those from before that are not it."""
        asked = []
        session = {"host": "pc", "stopRequestedAt": "2026-12-08T20:05:00Z", "stopStatus": "completed"}
        self.collector, self.database.ask = "active", lambda query: asked.append(query) or [{"last": 1}]
        for set_by, want in ((0, "20:04:50"), (60.0, "20:05:50"), (-60.0, "20:04:50")):
            benchmark._wait_for_values(session | {"clockSetBy": set_by}, self.database)
            self.assertIn(f"time > '2026-12-08T{want}.000Z'", asked.pop())

    @unittest.skipUnless(benchmark.fcntl, "the lock needs Linux")
    def test_one_whose_result_is_worked_out(self):
        """As the menu sees one that the command runs: it has ended, and cannot be cancelled without an error any more."""
        answers, lines = threading.Event(), []
        with mock.patch("ltfa.benchmark._Database", lambda: answers.wait(20) and self.database):
            thread = threading.Thread(target=lambda: lines.append(benchmark.run({"name": "A run"}, self.stop)))
            self.addCleanup(thread.join)
            self.addCleanup(answers.set)
            thread.start()
            time.sleep(1.5)
            self.assertFalse(benchmark.state()["running"]["ending"])
            self.assertTrue(benchmark.stop())
            end = time.monotonic() + 5
            while not benchmark.state()["running"]["ending"]:
                self.assertLess(time.monotonic(), end)
                time.sleep(0.05)
            self.assertFalse(benchmark.state()["running"]["interrupted"])
            for cancel in (False, True):
                with self.assertRaisesRegex(Error, "^The benchmark A run has ended already, and its result is being worked out. Wait until it is done.$"):
                    benchmark.stop(cancel)
            answers.set()
            thread.join()
        self.assertIn("A run: completed.", lines[0])

    @unittest.skipUnless(benchmark.fcntl, "the lock needs Linux")
    def test_cancelled_at_the_moment_of_its_end(self):
        """Just before and just after the end is saved: it either counts or is refused."""
        real, said = benchmark._save, []

        def save(session: dict) -> None:
            if session.get("stopRequestedAt") and not said:
                said.append(self.when)
                if self.when == "before":                    # it was looked for already
                    benchmark.stop(cancel=True)
            real(session)
        with mock.patch("ltfa.benchmark._save", save):
            self.when = "before"
            self.assertIn("A run: aborted.", self.run_for(1))
        write = settings.write_file
        ended = threading.Event()

        def late(path: Path, text: str, *more) -> None:
            if path.name == "stop":                          # and it ends before this is there
                self.stop.set()
                self.assertTrue(ended.wait(10))
            write(path, text, *more)
        self.stop, answers = threading.Event(), threading.Event()
        with mock.patch("ltfa.settings.write_file", late), mock.patch("ltfa.benchmark._Database", lambda: answers.wait(20) and self.database):
            thread = threading.Thread(target=benchmark.run, args=({"name": "Late"}, self.stop, lambda text: ended.set() if "working" in text else None))
            self.addCleanup(thread.join)
            self.addCleanup(answers.set)
            thread.start()
            time.sleep(1)
            with self.assertRaisesRegex(Error, "has ended already"):
                benchmark.stop(cancel=True)
            answers.set()
            thread.join()
        self.assertEqual(benchmark.find("latest")["status"], "completed")


class Sessions(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        patch = mock.patch.dict(os.environ, {"XDG_DATA_HOME": folder.name, "LTFA_TEST_ROOT": str(Path(folder.name) / "root")})
        patch.start()
        self.addCleanup(patch.stop)
        self.root = Path(folder.name) / "root"
        for case in WINDOWS["sessions"]:
            benchmark._save(case["session"])

    def test_find_and_list(self):
        self.assertEqual([s["id"][:15] for s in benchmark.sessions()], ["20261208-230000", "20261208-220000", "20261208-210000", "20261208-200000"])
        self.assertEqual(benchmark.find("latest")["name"], "Minutes")
        self.assertEqual(benchmark.find("20261208-21")["name"], "Another")
        for text, why in (("20261208", "matches 4"), ("nothing", "There is no")):
            with self.assertRaisesRegex(Error, why):
                benchmark.find(text)

    def test_find_by_name(self):
        """As the guide shows it: compare before after."""
        session = WINDOWS["sessions"][0]["session"]
        for id_, name in (("20270101-100000-before", "before"), ("20270101-110000-after", "After"), ("20270101-120000-twice", "twice"),
                          ("20270101-130000-twice", "twice"), ("20270101-140000-2026", "2026")):
            benchmark._save({**session, "id": id_, "name": name})
        self.assertEqual(benchmark.find("before")["id"], "20270101-100000-before")
        self.assertEqual(benchmark.find("after")["id"], "20270101-110000-after")
        self.assertEqual([benchmark.compare("before", "after")[k]["name"] for k in ("baseline", "candidate")], ["before", "After"])
        self.assertEqual(benchmark.find("20270101-12")["name"], "twice")
        with self.assertRaises(Error) as caught:
            benchmark.find("twice")
        self.assertEqual(str(caught.exception), "'twice' matches 2 benchmarks. Give the id of one: 20270101-130000-twice, 20270101-120000-twice.")
        with self.assertRaisesRegex(Error, "'2026' matches 5 benchmarks"):        # a name, and the beginning of four ids: nothing is guessed
            benchmark.find("2026")
        for number in range(10, 30):
            benchmark._save({**session, "id": f"20270102-1000{number}-many", "name": "many"})
        with self.assertRaises(Error) as caught:
            benchmark.find("many")
        self.assertRegex(str(caught.exception), r"^'many' matches 20 benchmarks\. Give the id of one: 20270102-100029-many, .*, 20270102-100020-many and 10 more\.$")

    def test_what_is_no_benchmark_is_passed_over(self):
        good = WINDOWS["sessions"][0]["session"]
        for number, text in enumerate(("", "[]", "{", json.dumps(good), json.dumps({**good, "id": "20261209-000004-x", "status": "what"}))):
            file = benchmark.folder() / f"20261209-00000{number}-x/session.json"
            file.parent.mkdir()
            file.write_text(text, encoding="utf-8")
        self.assertEqual(len(benchmark.sessions()), 4)

    def test_compare(self):
        a, b = (dict(WINDOWS["sessions"][i]["session"]) for i in (0, 1))
        a["config"] = {"os.kernel": {"Category": "system", "Label": "Kernel", "Value": "6.1"}, "x": {"Category": "", "Label": "Same", "Value": "1"}}
        b["config"] = {"os.kernel": {"Category": "system", "Label": "Kernel", "Value": "6.5"}, "x": {"Category": "", "Label": "Same", "Value": "1"}}
        benchmark._save(a)
        benchmark._save(b)
        got = benchmark.compare(a["id"], b["id"])
        self.assertEqual(got["config"], [{"label": "Kernel", "old": "6.1", "new": "6.5"}])
        self.assertEqual(next(r["verdict"] for r in got["rows"] if r["metric"] == "fps_avg"), "worse")
        self.assertIn("DIFFERENT APPLICATIONS", got["warnings"][0])

    def test_what_the_pc_was(self):
        if os.name == "nt":
            self.skipTest("needs the links of a Linux /sys")
        fake_system.make(self.root)
        fake_system.write(self.root / "etc/os-release", 'NAME="Example"\nPRETTY_NAME="Example OS"\nBUILD_ID=20261201.1\n')
        fake_system.write(self.root / "usr/lib/holo/pacmandb/local/mesa-26.1.0-1/desc", "")
        got = {k: v["Value"] for k, v in benchmark._config().items()}
        self.assertEqual((got["os.version"], got["gpu.driver"], got["board.model"]), ("Example OS 20261201.1", "26.1.0-1", "Example Boards Inc. X1-E"))

    def test_another_result_leaves_nothing_of_the_first(self):
        session = {**WINDOWS["sessions"][0]["session"]}
        stored = {"time": "2026-12-08T20:05:00Z", "host": "MADE-UP-PC", "session": session["id"], "status": "completed", "fps_avg": 1.0,
                  "sampled_fps_avg": 60.0, "sampled_fps_app": "Game", "sampled_fps_apps": 3, "app_ambiguous": True, "excluded_max_ms": None}
        for major, gone in ((1, True), (2, True), (3, False)):
            with self.subTest(major):
                database = Database(lambda query: [] if gone and database.deleted else [stored])
                database.major = major
                benchmark._send(session, database, replace=True)
                fields = parts(database.lines[0])[1]
                self.assertEqual(bool(database.deleted), gone)
                if gone:
                    self.assertNotIn("sampled_fps_avg", fields)
                    self.assertIn('"session" = \'20261208-200000-a-run-with-notes\' AND "status" = \'completed\'', database.deleted[0])
                else:
                    self.assertEqual([fields[k] for k in ("sampled_fps_avg", "sampled_fps_app", "sampled_fps_apps", "app_ambiguous")],
                                     ["0", '""', "0i", "false"])
                self.assertEqual(fields["fps_avg"], "92.81")


class Telemetry(unittest.TestCase):
    def test_a_failed_query_is_no_missing_reading(self):
        def ask(query):
            if "gpu_power" in query:
                raise web.ClientError("refused", 400)
            return []
        got = benchmark.telemetry(ask, "pc", T0, T0 + timedelta(seconds=60))
        self.assertEqual(got["telemetry_failed"], "gpu_power_avg_w,gpu_power_max_w")

    def test_no_answer_to_one_is_none_to_the_rest(self):
        """Each of them takes 15 seconds not to answer. One that it refuses says nothing about the next one."""
        asked = []

        def ask(query):
            asked.append(query)
            if len(asked) > 3:
                raise web.ClientError("It did not answer.", self.status)
            return []
        every = ("gpu_temp_max_c,gpu_hotspot_max_c,gpu_power_avg_w,gpu_power_max_w,gpu_clock_avg_mhz,gpu_load_avg_pct,cpu_temp_avg_c,"
                 "cpu_temp_max_c,cpu_power_avg_w,ram_used_max_pct,sampled_fps,coverage_cpu_temp,coverage_memory_load")
        for self.status, count in ((0, 4), (400, 15)):
            del asked[:]
            got = benchmark.telemetry(ask, "pc", T0, T0 + timedelta(seconds=60))
            self.assertEqual(len(asked), count)
            self.assertEqual(got["telemetry_failed"], every.partition(",")[2])

    def test_what_is_said_of_a_part_of_the_values(self):
        session = {"name": "Run", "status": "completed", "results": {"exact": True, "app": "Game", "fps_avg": 99.5, "fps_1pct_low": 60.0, "frames": 5, "stutters": 0,
                                                                     "cpu_temp_avg_c": 61.0}}
        for covered, said in ((62.5, " Sensor values cover 62.5% of the time."), (90.0, ""), (None, "")):       # None: too short for one value every 10 seconds
            session["results"] |= {} if covered is None else {"coverage_pct": covered}
            self.assertEqual(benchmark.summary(session), "Run: completed. Game: 99.5 FPS on average, 1% low 60 FPS, 5 frames." + said)
            session["results"].pop("coverage_pct", 0)

    def test_a_native_game_has_samples(self):
        def ask(query):
            return [{"process": "hades2", "mean": 99.0, "count": 6, "hwinfoReading": ""}] if "count(" in query else []
        self.assertEqual(benchmark.telemetry(ask, "pc", T0, T0 + timedelta(seconds=60))["sampled_fps_app"], "hades2")


if __name__ == "__main__":
    unittest.main()
