"""Tests of ltfa-frames.py's frame counting. Run: python linux/tests/test_ltfa_frames.py"""
import importlib.util, json, os, tempfile, unittest
from unittest import mock

spec = importlib.util.spec_from_file_location("ltfa_frames", os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "ltfa-frames.py"))
lf = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lf)
GAME, PRESENTER, MESA, VKD3D = 100, 101, 102, 103


def wake(t, waker, waker_id, name, tid):
    return f"  {waker}-{waker_id}   [003] d..2. {t:.6f}: sched_waking: comm={name} pid={tid} prio=120 target_cpu=003"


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


if __name__ == "__main__":
    unittest.main()
