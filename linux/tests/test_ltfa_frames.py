"""Tests of ltfa-frames.py's frame counting. Run: python linux/tests/test_ltfa_frames.py"""
import contextlib, importlib.util, json, os, tempfile, unittest
from unittest import mock

spec = importlib.util.spec_from_file_location("ltfa_frames", os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "root", "ltfa-frames.py"))
lf = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lf)
GAME, PRESENTER, MESA, VKD3D = 100, 101, 102, 103


def wake(t, waker, waker_id, name, tid):
    return f"  {waker}-{waker_id}   [003] d..2. {t:.6f}: sched_waking: comm={name} pid={tid} prio=120 target_cpu=003"


def thaw(t):
    """The kernel's line when it lets the programs go on after a sleep of the PC. The time has stood still meanwhile."""
    return power(t, "thaw_processes[0] begin")


def power(t, step):
    return f"  systemd-sleep-4711    [002] ..... {t:.6f}: suspend_resume: {step}"


def commit(t):
    return f"  kworker/u64:1-77   [001] ..... {t:.6f}: amdgpu_dm_atomic_commit_tail_begin: state=0"


class FrameCounting(unittest.TestCase):
    def measure(self, lines, now, owners=None):
        with tempfile.TemporaryDirectory() as d:
            f = lf.Frames()
            f.program = owners.get if owners else lambda tid: (GAME, "game.exe")
            f.gpu_busy = lambda pid, now: None
            for text in lines:
                f.line(text)
            with mock.patch.object(lf, "OUT", d + "/games.json"):
                f.publish(now)
                with open(lf.OUT, encoding="utf-8") as r:
                    return json.load(r)["games"]

    def test_a_wake_up_by_the_gpus_interrupt_is_not_a_frame(self):
        lines = []
        for i in range(1000):                              # 100 FPS for 10 s, as recorded with frame generation on
            t = 50 + i * 0.01
            lines += [wake(t, "vkd3d_queue", PRESENTER, n, p) for n, p in (("WSI swapchain q", MESA), ("vkd3d-swapchain", VKD3D))]
            lines += [wake(t + 0.004, "<idle>", 0, n, p) for n, p in (("WSI swapchain q", MESA), ("vkd3d-swapchain", VKD3D))]
        fps = self.measure(lines, 60)[0]["fps"]
        self.assertAlmostEqual(fps["framerate_presented_avg"], 100, 1)
        self.assertAlmostEqual(fps["framerate_presented_1_low"], 100, 1)

    def test_another_thread_and_a_second_wake_up_of_the_same_frame_do_not_count(self):
        lines = []
        for i in range(1000):
            t = 50 + i * 0.01
            lines += [wake(t, "dxvk-submit", PRESENTER, "WSI swapchain q", MESA), wake(t + 0.0003, "dxvk-submit", PRESENTER, "WSI swapchain q", MESA)]
            if i % 50 == 0:
                lines.append(wake(t + 0.005, "my-thread [x]", 555, "WSI swapchain q", MESA))
        self.assertAlmostEqual(self.measure(lines, 60)[0]["fps"]["framerate_presented_1_low"], 100, 1)

    def test_in_game_mode_a_game_is_known_by_its_wake_ups_of_gamescope(self):
        lines = []
        for i in range(1000):                              # Direct3D 11: no presentation thread; Xwayland wakes gamescope more often
            t = 50 + i * 0.01
            lines += [wake(t, "dxvk-submit", PRESENTER, "gamescope-wl", 900)]
            lines += [wake(t + d, "Xwayland", 901, "gamescope-wl", 900) for d in (0.001, 0.003, 0.005)]
        games = self.measure(lines, 60, {PRESENTER: (GAME, "game.exe")})
        self.assertEqual([g["process"] for g in games], ["game.exe"])
        self.assertAlmostEqual(games[0]["fps"]["framerate_presented_avg"], 100, 1)

    def test_a_long_frame_shows_in_the_lows(self):
        times = [50 + i * 0.01 for i in range(500)] + [55.09 + i * 0.01 for i in range(491)]
        fps = self.measure([wake(t, "vkd3d_queue", PRESENTER, "WSI swapchain q", MESA) for t in times], 60)[0]["fps"]
        self.assertAlmostEqual(fps["framerate_presented_0_1_low"], 1000 / 100, 1)


class WhichProgramsAreGames(unittest.TestCase):
    def names(self, processes):
        """The game's name, or None, for each of {id: (parent id, command line)}."""
        with tempfile.TemporaryDirectory() as d:
            for pid, (parent, command) in processes.items():
                os.mkdir(f"{d}/{pid}")
                with open(f"{d}/{pid}/status", "w") as f:
                    f.write(f"Name:\tx\nTgid:\t{pid}\nPid:\t{pid}\nPPid:\t{parent}\n")
                with open(f"{d}/{pid}/cmdline", "w") as f:
                    f.write("\0".join(command) + "\0")
            with mock.patch.object(lf, "PROC", d, create=True):
                found = {pid: lf.Frames().program(pid) for pid in processes}
        return {pid: who and who[1] for pid, who in found.items()}

    def test_a_native_program_is_a_game_only_when_steam_launched_it(self):
        self.assertEqual(self.names({
            1: (0, ["/sbin/init"]), 10: (1, ["/home/u/steam", "-gamepadui"]), 11: (10, ["/home/u/steamwebhelper", "--type=gpu-process"]),
            20: (10, ["/home/u/reaper", "SteamLaunch", "AppId=1", "--", "/games/My Game/bin/game"]), 21: (20, ["/usr/bin/bwrap"]),
            22: (21, ["/games/My Game/bin/game"]), 30: (1, ["/usr/bin/firefox"]), 40: (1, ["S:\\common\\A Game\\A Game.exe", "-x"]),
        }), {1: None, 10: None, 11: None, 20: None, 21: "bwrap", 22: "game", 30: None, 40: "A Game.exe"})


class EveryFrame(unittest.TestCase):
    def setUp(self):
        d = tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        self.dir = d.name
        os.mkdir(d.name + "/reports")
        for name, value in (("OUT", d.name + "/games.json"), ("REPORTS", d.name + "/reports"), ("COLLECTOR", d.name + "/user@*.service/cgroup.events"),
                            ("INSTANCE", d.name + "/instance")):
            p = mock.patch.object(lf, name, value)
            p.start()
            self.addCleanup(p.stop)

    def frames(self, *args):
        f = lf.Frames(*args)
        f.program = {MESA: (GAME, "game.exe"), 202: (200, "other.exe")}.get
        f.gpu_busy = lambda pid, now: None
        return f

    def reports(self):
        found = []
        for name in os.listdir(self.dir + "/reports"):
            with open(f"{self.dir}/reports/{name}", encoding="utf-8") as r:
                found.append(json.load(r))
            self.assertEqual(name, f"{found[-1]['number']}.json")
        return sorted(found, key=lambda r: r["number"])

    def test_the_reports_together_hold_every_frame_once(self):
        f = self.frames(1, 50.0)
        times = [50 + i * 0.01 + (0.15 if i >= 500 else 0) for i in range(1100)]      # 100 FPS, and one frame of 160 ms
        now = 50.0
        while times:
            now += 2.013
            while times and times[0] < now + 0.004:        # some come between the clock and the reading
                f.line(wake(times.pop(0), "vkd3d_queue", PRESENTER, "WSI swapchain q", MESA))
            f.report(now, f.publish(now))
        got = self.reports()
        ms = [x for r in got for g in r["games"] for x in g["ms"]]
        self.assertEqual(len(ms), 1099)
        self.assertEqual([x for x in ms if abs(x - 10) > 0.01], [160.0])
        self.assertEqual([r["from"] for r in got], [50.0] + [r["to"] for r in got[:-1]])
        self.assertEqual({(r["run"], r["lost"]) for r in got}, {(f.run, 0)})
        self.assertEqual({(g["process"], g["pid"]) for r in got for g in r["games"]}, {("game.exe", GAME)})

    def alive(self, *pids):
        """These processes run, and no others."""
        proc = tempfile.TemporaryDirectory(dir=self.dir)
        self.addCleanup(proc.cleanup)
        for pid in pids:
            os.mkdir(f"{proc.name}/{pid}")
        p = mock.patch.object(lf, "PROC", proc.name)
        p.start()
        self.addCleanup(p.stop)
        return proc.name

    def play(self, f, wakes, end, start=50.0, at=None, slept=()):
        """Feed (time, waker, thread) in order, with a report about every 2 seconds. at: what to do when a time has come.
        slept: when the PC went on after a sleep."""
        wakes, now = sorted([*wakes, *((t, 0, None) for t in slept)]), start
        while now < end:
            now += 2.013
            while wakes and wakes[0][0] < now + 0.004:     # some come between the clock and the reading
                t, waker, thread = wakes.pop(0)
                f.line(wake(t, "a", waker, "WSI swapchain q", thread) if waker else thaw(t))
            if at and now >= at[0]:
                at[1]()
            f.report(now, f.publish(now))

    def all_ms(self, pid=GAME):
        return [x for r in self.reports() for g in r["games"] if g["pid"] == pid for x in g["ms"]]

    def expect(self, got, times):
        """Exactly the intervals between these times, in their order."""
        want = [(b - a) * 1000 for a, b in zip(times, times[1:])]
        self.assertEqual(len(got), len(want), (max(got, default=None), max(want)))
        for a, b in zip(got, want):
            self.assertAlmostEqual(a, b, 1)

    def test_a_freeze_of_any_length_is_one_long_interval(self):
        self.alive(GAME)
        # Also with the game coming back just before a report (few frames then), and with few frames before it.
        for freeze in (0.5, 1, 2.9, 3.1, 5, 7.9, 8, 9.5, 9.9, 10, 10.1, 12, 20, 21.9):
            for begin in (0.1, 1.0, 1.95, 2.1, 3.3):
                with self.subTest(freeze=freeze, begin=begin), mock.patch.object(lf, "KEPT", 99):
                    for name in os.listdir(self.dir + "/reports"):
                        os.remove(f"{self.dir}/reports/{name}")
                    lead = [50 + i / 60 for i in range(360)]                           # known as a game before it freezes
                    times = [t for t in lead + [56 + i / 60 for i in range(int(begin * 60))]]
                    times += [times[-1] + freeze + i / 60 for i in range(240)]
                    self.play(self.frames(1, 50.0), [(t, PRESENTER, MESA) for t in times], times[-1] + 1)
                    self.expect(self.all_ms(), times)
                    got = self.reports()
                    self.assertEqual([r["from"] for r in got], [50.0] + [r["to"] for r in got[:-1]])

    def test_a_sleep_of_the_pc_is_neither_a_long_frame_nor_a_gap(self):
        """The time stands still during the sleep itself. What is left of it: stopping the programs, the devices, and all that again."""
        self.alive(GAME)
        for before, after in ((0.1, 0.02), (0.5, 0.3), (2.5, 1), (4, 9), (0.01, 15)):
            for begin in (0.1, 1.0, 1.95, 2.1, 3.3):
                with self.subTest(before=before, after=after, begin=begin), mock.patch.object(lf, "KEPT", 99):
                    for name in os.listdir(self.dir + "/reports"):
                        os.remove(f"{self.dir}/reports/{name}")
                    first = [50 + i / 60 for i in range(360 + int(begin * 60))]
                    slept = first[-1] + before
                    then = [slept + after + i / 60 for i in range(240)]
                    shortest = []
                    f = self.frames(1, 50.0)
                    publish = f.publish

                    def publish_and_look(now):
                        playing = publish(now)
                        with open(lf.OUT, encoding="utf-8") as r:
                            shortest.extend(g["fps"]["framerate_presented_0_1_low"] for g in json.load(r)["games"])
                        return playing
                    f.publish = publish_and_look
                    self.play(f, [(t, PRESENTER, MESA) for t in first + then], then[-1] + 1, slept=[slept])
                    got = self.all_ms()
                    self.assertEqual(len(got), len(first) - 1 + len(then) - 1)
                    self.assertLess(max(got), 17)
                    self.assertGreater(min(shortest), 59)                              # nor in the statistics
                    reports = self.reports()
                    self.assertEqual([r["from"] for r in reports], [50.0] + [r["to"] for r in reports[:-1]])
                    self.assertEqual({r["lost"] for r in reports}, {0})

    def test_a_freeze_before_or_after_a_sleep_still_shows(self):
        self.alive(GAME)
        times = [50 + i / 60 for i in range(360)]
        times += [times[-1] + 9 + i / 60 for i in range(30)]                           # 9 s, and half a second later the PC sleeps
        slept = times[-1] + 1
        then = [slept + 0.2 + i / 60 for i in range(30)]
        then += [then[-1] + 12 + i / 60 for i in range(120)]
        f = self.frames(1, 50.0)
        with mock.patch.object(lf, "KEPT", 99):
            self.play(f, [(t, PRESENTER, MESA) for t in times + then], then[-1] + 1, slept=[slept])
        self.assertEqual([round(x) for x in self.all_ms() if x > 17], [9000, 12000])
        self.assertEqual(len(self.all_ms()), len(times) - 1 + len(then) - 1)

    def test_a_game_that_drew_nothing_before_and_after_two_sleeps(self):
        self.alive(GAME)
        times = [50 + i / 60 for i in range(360)]
        then = [times[-1] + 40 + i / 60 for i in range(600)]
        f = self.frames(1, 50.0)
        with mock.patch.object(lf, "KEPT", 99):
            self.play(f, [(t, PRESENTER, MESA) for t in times + then], then[-1] + 1, slept=[times[-1] + 15, times[-1] + 30])
        got = self.all_ms()
        self.assertEqual(len(got), len(times) - 1 + len(then) - 1)
        self.assertLess(max(got), 17)
        self.assertEqual(f.sleeps, [])                     # those that no frame can span any more are forgotten

    def test_a_sleep_shows_neither_in_the_displayed_frames_nor_in_gpu_busy(self):
        f = self.frames(1, 50.0)
        del f.gpu_busy
        with open(self.dir + "/status", "w") as w:
            w.write("connected\n")
        files = {"/sys/class/drm/card*-*/status": [self.dir + "/status"], f"/proc/{GAME}/fdinfo/*": [self.dir + "/fdinfo"]}
        slept, games = 54.5, []
        times = [50 + i * 0.01 for i in range(300)] + [55 + i * 0.01 for i in range(500)]              # from 53 to 55 stopping and starting
        with mock.patch.object(lf.glob, "glob", lambda p: files[p]):
            for now in (52, 54, 56, 58, 60):
                while times and times[0] < now:
                    t = times.pop(0)
                    if slept and t > slept:
                        f.line(thaw(slept))
                        slept = None
                    f.line(wake(t, "a", PRESENTER, "WSI swapchain q", MESA))
                    f.line(commit(t + 0.002))
                busy = min(now, 53) - 50 + max(now - 55, 0)                            # half of the time in which the game ran
                with open(self.dir + "/fdinfo", "w") as w:
                    w.write(f"drm-client-id:\t5\ndrm-engine-gfx:\t{int(busy * 5e8)} ns\n")
                f.report(now, f.publish(now))
                with open(lf.OUT, encoding="utf-8") as r:
                    games.append(json.load(r)["games"][0])
        for g in games:
            self.assertGreater(g["fps"]["framerate_displayed_0_1_low"], 99)
            self.assertGreater(g["fps"]["framerate_presented_0_1_low"], 99)
        self.assertNotIn("gpu_busy_avg", games[2]["ms"])   # begins anew
        for g in games[3:]:
            self.assertAlmostEqual(g["ms"]["gpu_busy_avg"], 5, 1)

    def displayed(self, game, others, now=60):
        """The statistics of a game on one screen that draws at these times, among the kernel's other lines: time -> line."""
        with open(self.dir + "/status", "w") as w:
            w.write("connected\n")
        f = self.frames(1, 50.0)
        lines = [(t, wake(t, "a", PRESENTER, "WSI swapchain q", MESA)) for t in game] + [(t + 0.002, commit(t + 0.002)) for t in game] + others
        for _, text in sorted(lines):
            f.line(text)
        with mock.patch.object(lf.glob, "glob", lambda p: [self.dir + "/status"]):
            f.publish(now)
        with open(lf.OUT, encoding="utf-8") as r:
            return json.load(r)["games"][0]["fps"], f

    def test_the_drivers_own_display_commits_around_a_sleep_are_nobodys_frames(self):
        """amdgpu switches the screens off when the programs stand still already, and on again before they go on."""
        def sleep(begin, lines, thawed=1.5):
            return [(begin + d, commit(begin + d) if what == "commit" else power(begin + d, what)) for d, what in lines] + [(begin + thawed, thaw(begin + thawed))]
        suspend = [(0, "freeze_processes[0] begin"), (0.01, "freeze_processes[0] end"), (0.02, "dpm_prepare[2] begin"), (0.03, "dpm_prepare[2] end"),
                   (0.04, "dpm_suspend[2] begin"), (0.3, "commit"), (0.9, "dpm_resume[16] begin"), (1.3, "commit"), (1.4, "dpm_complete[16] begin")]
        # To the disk: the devices stop and start once more to write the memory, and there is no line for the stopping of the programs.
        hibernate = [(0.02, "dpm_prepare[1] begin"), (0.1, "commit"), (0.4, "commit"), (0.5, "dpm_prepare[4] begin"), (0.6, "commit"), (1.2, "commit")]
        slow = [(0, "freeze_processes[0] begin"), (0.5, "commit"), (0.9, "freeze_processes[0] end"), (1, "dpm_prepare[2] begin")]       # one program took long
        refused = [(0, "freeze_processes[0] begin"), (1.4, "freeze_processes[0] end")]                 # a program did not stop
        for name, sleeps in {"suspend": [(55, suspend)], "hibernate": [(55, hibernate)], "slow": [(55, slow)], "refused": [(55, refused)],
                             "twice": [(53, suspend), (56, suspend)], "both": [(53, hibernate), (56, suspend)]}.items():
            with self.subTest(name):
                game = [t for t in (50 + i / 60 for i in range(600)) if not any(b - 0.005 <= t <= b + 1.55 for b, _ in sleeps)]
                fps, f = self.displayed(game, [x for b, lines in sleeps for x in sleep(b, lines)])
                for kind in ("presented", "displayed"):
                    for reading in ("avg", "1", "0_1", "1_low", "0_1_low"):
                        self.assertAlmostEqual(fps[f"framerate_{kind}_{reading}"], 60, 0, f"{kind} {reading}")
                self.assertEqual(len(f.commits), len(game))                            # no other is left out

    def test_display_commits_are_kept_when_the_kernels_line_of_the_end_or_the_beginning_of_a_sleep_was_lost(self):
        game = [50 + i / 60 for i in range(600)]
        for lines in ([(55, power(55, "freeze_processes[0] begin"))], [(55, thaw(55))]):
            fps, f = self.displayed(game, lines)
            self.assertAlmostEqual(fps["framerate_displayed_avg"], 60, 0)
            self.assertEqual(len(f.commits), len(game))

    def test_the_kernel_events_that_are_on(self):
        """In a made-up folder in the place of the kernel's."""
        make = os.mkdir

        def mkdir(path, *mode):
            make(path, *mode)
            for event in () if path != lf.INSTANCE else ("sched/sched_waking", "amdgpu_dm/amdgpu_dm_atomic_commit_tail_begin", "power/suspend_resume"):
                os.makedirs(f"{path}/events/{event}")
            if path == lf.INSTANCE:
                open(path + "/trace_pipe", "w").close()
        with mock.patch.object(lf.os, "mkdir", mkdir), mock.patch.object(lf.os, "rmdir", lambda path: None), \
                mock.patch.object(lf.os, "O_NONBLOCK", 0, create=True), lf.trace():
            on = set()
            for folder, _, files in os.walk(lf.INSTANCE + "/events"):
                if "enable" in files:
                    with open(folder + "/enable") as r:
                        self.assertEqual(r.read(), "1", folder)
                    on.add(os.path.basename(folder))
            with open(lf.INSTANCE + "/trace_clock") as r:
                clock = r.read()
        self.assertEqual(on, {"sched_waking", "amdgpu_dm_atomic_commit_tail_begin", "suspend_resume"})
        self.assertEqual(clock, "mono")                    # the clock of time.monotonic(): both stand still while the PC sleeps

    def test_a_thread_that_wakes_the_presenter_now_and_then_does_not_cut_a_freeze(self):
        self.alive(GAME)
        times = [50 + i / 60 for i in range(360)]
        times += [times[-1] + 15 + i / 60 for i in range(360)]
        others = [(50.005 + i * 0.49, 555, MESA) for i in range(50)]
        self.play(self.frames(1, 50.0), [(t, PRESENTER, MESA) for t in times] + others, times[-1] + 1)
        self.expect(self.all_ms(), times)

    def test_a_game_that_gets_very_slow_keeps_its_frames(self):
        self.alive(GAME)
        times = [50 + i / 60 for i in range(360)]
        times += [times[-1] + 0.7 * i for i in range(1, 44)]                           # below 2 FPS for 30 s
        times += [times[-1] + i / 60 for i in range(1, 240)]
        with mock.patch.object(lf, "KEPT", 99):
            self.play(self.frames(1, 50.0), [(t, PRESENTER, MESA) for t in times], times[-1] + 1)
        self.expect(self.all_ms(), times)

    def test_a_new_presentation_thread_of_the_same_game_goes_on_where_the_old_one_stopped(self):
        """As after a change of the resolution: Mesa ends its thread and starts another."""
        self.alive(GAME)
        for gap in (0.05, 1, 4, 12):
            with self.subTest(gap=gap), mock.patch.object(lf, "KEPT", 99):
                for name in os.listdir(self.dir + "/reports"):
                    os.remove(f"{self.dir}/reports/{name}")
                f = self.frames(1, 50.0)
                f.program = {MESA: (GAME, "game.exe"), 303: (GAME, "game.exe")}.get
                old = [50 + i / 60 for i in range(600)]
                new = [old[-1] + gap + i / 60 for i in range(600)]
                self.play(f, [(t, PRESENTER, MESA) for t in old] + [(t, PRESENTER, 303) for t in new], new[-1] + 4)
                self.expect(self.all_ms(), old + new)

    def test_another_program_with_the_number_of_one_that_ended_starts_anew(self):
        proc = self.alive(GAME)
        old, new = [50 + i / 60 for i in range(300)], [70 + i / 60 for i in range(300)]
        f = self.frames(1, 50.0)
        self.play(f, [(t, PRESENTER, MESA) for t in old] + [(t, PRESENTER, MESA) for t in new], 80,
                  at=(58, lambda: os.path.isdir(f"{proc}/{GAME}") and os.rmdir(f"{proc}/{GAME}")))
        got = self.all_ms()
        self.assertEqual(len(got), 299 + 299)
        self.assertLess(max(got), 17)
        self.assertEqual(f.last, {})                       # nothing is kept of a program that is gone

    def test_time_that_was_not_covered_is_not_called_a_freeze(self):
        self.alive(GAME)
        f = self.frames(1, 50.0)
        times = [50 + i / 60 for i in range(1500)]
        for now in (52, 54, 72, 74):                       # the reading stood still for 18 s, the game did not
            while times and times[0] < now:
                f.line(wake(times.pop(0), "a", PRESENTER, "WSI swapchain q", MESA))
            f.report(now, f.publish(now))
        self.assertEqual([(r["from"], r["to"]) for r in self.reports()], [(50.0, 52), (52, 54), (62.0, 72), (72, 74)])
        self.assertLess(max(self.all_ms()), 17)

    def test_two_games_are_kept_apart(self):
        f = self.frames(1, 50.0)
        for i in range(200):
            f.line(wake(50 + i * 0.01, "a", PRESENTER, "WSI swapchain q", MESA))
            if i % 2:
                f.line(wake(50 + i * 0.01, "b", 201, "WSI swapchain q", 202))
        f.report(52, f.publish(52))
        self.assertEqual({g["process"]: (len(g["ms"]), set(g["ms"])) for g in self.reports()[0]["games"]},
                         {"game.exe": (199, {10.0}), "other.exe": (99, {20.0})})

    def test_the_last_15_are_kept_and_a_late_reader_sees_what_it_missed(self):
        f = self.frames(1, 50.0)
        for i in range(1, 21):
            f.report(50 + 2 * i, f.publish(50 + 2 * i))
        self.assertEqual([r["number"] for r in self.reports()], list(range(6, 21)))

    def test_after_standing_still_too_long_the_report_does_not_claim_the_time_it_cannot_cover(self):
        f = self.frames(1, 50.0)
        f.report(52, f.publish(52))
        f.report(70, f.publish(70))
        self.assertEqual([(r["from"], r["to"]) for r in self.reports()], [(50.0, 52), (60.0, 70)])

    def test_lost_events_are_reported_once(self):
        f = self.frames(1, 50.0)
        for text in ("CPU:3 [LOST 54 EVENTS]", "CPU:4 [LOST EVENTS]", wake(51, "[LOST 9 EVENTS]", PRESENTER, "WSI swapchain q", MESA)):
            f.line(text)
        f.report(52, f.publish(52))
        f.report(54, f.publish(54))
        self.assertEqual([r["lost"] for r in self.reports()], [55, 0])

    def test_the_collector_reads_the_statistics(self):
        spec = importlib.util.spec_from_file_location("ltfa_collect", os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "ltfa/collect.py"))
        lc = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(lc)
        f = self.frames(1, 50.0)
        for i in range(200):
            f.line(wake(50 + i * 0.01, "a", PRESENTER, "WSI swapchain q", MESA))
        f.publish(52)
        c = object.__new__(lc.Collector)
        c.out = []
        with mock.patch.object(lc, "GAMES", lf.OUT):
            c.games()
        got = {r["reading"]: (round(r["value"], 3), r["tags"]["process"]) for r in c.out}
        self.assertEqual(got["framerate_presented_avg"], (100.0, "game.exe"))
        self.assertEqual(got["frame_time_presented_99"], (10.0, "game.exe"))

    def collector(self, populated):
        os.makedirs(self.dir + "/user@1.service", exist_ok=True)
        with open(self.dir + "/user@1.service/cgroup.events", "w") as w:
            w.write(f"populated {populated}\nfrozen 0\n")

    def test_the_collector_runs_only_when_its_unit_has_processes(self):
        self.assertFalse(lf.collecting())
        self.collector(0)
        self.assertFalse(lf.collecting())
        self.collector(1)
        self.assertTrue(lf.collecting())

    def test_the_kernel_events_are_on_only_while_the_collector_runs(self):
        clock, log, state = [1000.0], [], {"on": False}
        # When the collector runs: from 20 s on, away for 10 s as after a crash, and stopped at 100 s.
        runs = lambda t: 20 <= t < 50 or 60 <= t < 100 or t >= 200

        class End(Exception):
            pass

        def sleep(seconds):
            clock[0] += seconds
            if clock[0] > 1250:
                raise End
            if state["on"] and os.path.exists(lf.OUT):
                log[-1][1] = clock[0] - 1000

        @contextlib.contextmanager
        def trace():
            state["on"] = True
            log.append([clock[0] - 1000, None])
            r, w = os.pipe()
            os.close(w)
            try:
                yield r
            finally:
                os.close(r)
                state["on"] = False

        with mock.patch.object(lf, "trace", trace), mock.patch.object(lf, "collecting", lambda: runs(clock[0] - 1000)), \
                mock.patch.object(lf.time, "sleep", sleep), mock.patch.object(lf.time, "monotonic", lambda: clock[0]), \
                mock.patch.object(lf.signal, "signal"), mock.patch.object(lf.os, "umask"):
            self.assertRaises(End, lf.main)
        self.assertEqual(len(log), 2, log)                                          # not off for the 10 s away
        self.assertTrue(20 <= log[0][0] <= 20 + lf.IDLE and 200 <= log[1][0] <= 200 + lf.IDLE, log)
        self.assertTrue(100 + lf.GRACE - 2.5 <= log[0][1] <= 100 + lf.GRACE + 2.5, log)
        got = self.reports()
        self.assertEqual(len({r["run"] for r in got}), 1)                           # 15 of the second run
        self.assertEqual([b["number"] - a["number"] for a, b in zip(got, got[1:])], [1] * 14)

    def test_before_the_collector_runs_there_is_an_answer_without_games(self):
        with mock.patch.object(lf.time, "sleep", side_effect=SystemExit), mock.patch.object(lf.signal, "signal"), mock.patch.object(lf.os, "umask"):
            self.assertRaises(SystemExit, lf.main)
        with open(lf.OUT, encoding="utf-8") as r:
            self.assertEqual(json.load(r)["games"], [])
        self.assertFalse(os.path.exists(lf.INSTANCE))


if __name__ == "__main__":
    unittest.main()
