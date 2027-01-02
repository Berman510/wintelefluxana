#!/usr/bin/env python3
"""LTFA spike: frame rates and frame times of running games, measured from outside them (ltfa-frames.service, root).

Nothing is loaded into a game and no launch option is needed. Two kernel events are read, in a trace instance of our own:
  sched_waking of a thread that Mesa or vkd3d-proton wakes once per presented frame   -> presented frames, per process
  amdgpu's display commits                                                            -> displayed frames (one screen only)
and the kernel's per-process GPU time (fdinfo) gives GPU busy. Every 2 seconds the statistics of the last 10 seconds go to
/run/ltfa-frames/games.json. They are calculated as Wtf.Core/GameStatistics.cs does (docs/data-model.md, Game readings).
"""
import collections, glob, json, math, os, re, signal, sys, time

OUT = os.environ.get("RUNTIME_DIRECTORY", "/run/ltfa-frames") + "/games.json"
INSTANCE = "/sys/kernel/tracing/instances/ltfa_frames"
PROC = "/proc"
WINDOW, EVERY = 10.0, 2.0
# In order of preference. Mesa's presentation thread, for any Vulkan program in an X11 window; vkd3d-proton's, Direct3D 12 only.
# In Game Mode, for any game: gamescope's own thread, which the game's presenting thread wakes; there the waker is the game.
COMPOSITOR = "gamescope-wl"
MARKERS = ("WSI swapchain q", "vkd3d-swapchain", COMPOSITOR)
MIN_FPS = 3                    # as on Windows: a program that draws less is not a game being played
# Woken, not switched to: a thread that was only interrupted for a moment is switched to again in the same frame.
# Who wakes it matters: the thread that presents does so once per frame, the GPU's interrupt (task 0 or any other) when work is done.
WAKE = re.compile(r"-(\d+)\s+\[\d+\]\s+\S+\s+([\d.]+): sched_waking: comm=(.+) pid=(\d+) prio=")
SAME_FRAME = 0.0005            # seconds: two wake-ups this close are of one frame
COMMIT = re.compile(r"([\d.]+): amdgpu_dm_atomic_commit_tail_begin:")


def write(path, value):
    with open(path, "w") as f:
        f.write(value)


def percentile(s, share):
    rank = share * (len(s) - 1)
    i = int(rank)
    return s[i] + (rank - i) * (s[i + 1] - s[i]) if i + 1 < len(s) else s[i]


def longest(s, share):
    n = min(len(s), max(1, math.ceil(share * len(s) - 1e-9)))
    return sum(s[-n:]) / n


def rates(name, s):
    return {f"framerate_{name}_avg": 1000 * len(s) / sum(s), f"framerate_{name}_99": 1000 / percentile(s, .01),
            f"framerate_{name}_1": 1000 / percentile(s, .99), f"framerate_{name}_0_1": 1000 / percentile(s, .999),
            f"framerate_{name}_1_low": 1000 / longest(s, .01), f"framerate_{name}_0_1_low": 1000 / longest(s, .001)}


def intervals(times):
    t = sorted(times)
    return sorted((b - a) * 1000 for a, b in zip(t, t[1:]) if b > a)


def launched_by_steam(pid):
    """Whether Steam's launcher of a game is among the parents of a process. Steam's own windows, browsers and the desktop have none."""
    for _ in range(64):
        with open(f"{PROC}/{pid}/status") as f:
            pid = int(re.search(r"^PPid:\s+(\d+)", f.read(), re.M)[1])
        if pid < 2:
            break
        with open(f"{PROC}/{pid}/cmdline", encoding="utf-8", errors="replace") as f:
            if "SteamLaunch" in f.read().split("\0")[1:2]:
                return True
    return False


class Frames:
    def __init__(self):
        self.presents = {}                                 # (thread id, id of the thread that woke it) -> (marker, times)
        self.commits = collections.deque()
        self.owner = {}                                    # thread id -> (process id, program)
        self.gpu = {}                                      # process id -> times and GPU nanoseconds

    def line(self, text):
        if m := WAKE.search(text):
            waker, t = int(m[1]), float(m[2])
            if waker:
                times = self.presents.setdefault((int(m[4]), waker), (m[3], collections.deque()))[1]
                if not times or abs(t - times[-1]) > SAME_FRAME:
                    times.append(t)
        elif m := COMMIT.search(text):
            self.commits.append(float(m[1]))

    def program(self, tid):
        """The game a thread belongs to, or None. A Windows program is one; a native program only when Steam launched it as a game."""
        if tid not in self.owner:
            self.owner[tid] = None
            try:
                with open(f"{PROC}/{tid}/status") as f:
                    pid = int(re.search(r"^Tgid:\s+(\d+)", f.read(), re.M)[1])
                with open(f"{PROC}/{pid}/cmdline", encoding="utf-8", errors="replace") as f:
                    exe = re.split(r"[\\/]", f.read().split("\0")[0])[-1]
                if re.fullmatch(r"[^\x00-\x1f]{1,100}", exe) and (exe.lower().endswith(".exe") or launched_by_steam(pid)):
                    self.owner[tid] = (pid, exe)
            except (OSError, TypeError):
                pass
        return self.owner[tid]

    def gpu_busy(self, pid, now):
        """GPU graphics time of a process in the window, per second."""
        clients = {}
        for p in glob.glob(f"/proc/{pid}/fdinfo/*"):
            try:
                with open(p) as f:
                    t = f.read()
            except OSError:
                continue
            c, ns = re.search(r"^drm-client-id:\s+(\d+)", t, re.M), re.search(r"^drm-engine-gfx:\s+(\d+) ns", t, re.M)
            if c and ns:
                clients[c[1]] = int(ns[1])                 # several files can be of one client
        if not clients:
            return None
        seen = self.gpu.setdefault(pid, collections.deque())
        seen.append((now, sum(clients.values())))
        while seen[0][0] < now - WINDOW - 0.5:
            seen.popleft()
        (t0, n0), (t1, n1) = seen[0], seen[-1]
        return (n1 - n0) / 1e9 / (t1 - t0) if t1 - t0 > 1 and n1 >= n0 else None

    def publish(self, now):
        for times in [self.commits] + [t for _, t in self.presents.values()]:
            while times and times[0] < now - WINDOW:
                times.popleft()
        self.presents = {k: v for k, v in self.presents.items() if v[1]}
        self.owner = {t: v for t, v in self.owner.items() if any(t in k for k in self.presents)}
        best = {}                                          # one pair per program: the preferred marker, then the busiest waker
        for (tid, waker), (marker, times) in self.presents.items():
            if marker not in MARKERS or max(times) <= now - 3:
                continue
            who = self.program(waker if marker == COMPOSITOR else tid)
            if who:
                rank = (-MARKERS.index(marker), len(times))
                if who[0] not in best or rank > best[who[0]][0]:
                    best[who[0]] = (rank, who[1], times)
        self.gpu = {p: v for p, v in self.gpu.items() if p in best}
        games = []
        for pid, (_, exe, times) in sorted(best.items(), key=lambda x: -len(x[1][2]))[:4]:
            s = intervals(times)
            if len(s) < 2 or 1000 * len(s) / sum(s) < MIN_FPS:
                continue
            fps, ms = rates("presented", s), {"frame_time_presented_avg": sum(s) / len(s), "frame_time_presented_99": percentile(s, .99),
                                              "frame_time_presented_1": percentile(s, .01), "frame_time_presented_0_1": percentile(s, .001)}
            busy = self.gpu_busy(pid, now)
            if busy is not None:
                ms["gpu_busy_avg"] = busy * sum(s) / len(s)
            games.append(dict(process=exe, fps=fps, ms=ms))
        # Display updates belong to no program: they are a game's only when there is one game and one screen.
        shown, screens = intervals(self.commits), 0
        for p in glob.glob("/sys/class/drm/card*-*/status"):
            with open(p) as f:
                screens += f.read().strip() == "connected"
        if len(games) == 1 and screens == 1 and len(shown) > 2:
            games[0]["fps"].update(rates("displayed", shown))
        with open(OUT + ".tmp", "w", encoding="utf-8") as f:
            json.dump(dict(time=time.time(), games=games), f)
        os.replace(OUT + ".tmp", OUT)


def main():
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    os.umask(0o022)
    if os.path.isdir(INSTANCE):
        os.rmdir(INSTANCE)                                 # left by a run that was killed
    os.mkdir(INSTANCE)
    fd = None
    try:
        write(INSTANCE + "/trace_clock", "mono")
        write(INSTANCE + "/buffer_size_kb", "512")
        # Filtered in the kernel: without this every wake-up on the PC would be recorded.
        write(INSTANCE + "/events/sched/sched_waking/filter", " || ".join(f'comm == "{m}"' for m in MARKERS))
        write(INSTANCE + "/events/sched/sched_waking/enable", "1")
        if os.path.isdir(INSTANCE + "/events/amdgpu_dm"):
            write(INSTANCE + "/events/amdgpu_dm/amdgpu_dm_atomic_commit_tail_begin/enable", "1")
        fd = os.open(INSTANCE + "/trace_pipe", os.O_RDONLY | os.O_NONBLOCK)
        frames, rest, due = Frames(), "", time.monotonic() + EVERY
        while True:
            # Not woken for every frame: the buffer holds many seconds, and it is emptied a few times a second.
            time.sleep(0.25)
            while True:
                try:
                    data = os.read(fd, 65536)
                except BlockingIOError:
                    break
                if not data:
                    break
                lines = (rest + data.decode("utf-8", "replace")).split("\n")
                rest = lines.pop()
                for text in lines:
                    frames.line(text)
            if time.monotonic() >= due:
                due = time.monotonic() + EVERY
                frames.publish(time.monotonic())
    finally:
        if fd is not None:
            os.close(fd)
        write(INSTANCE + "/events/enable", "0")
        os.rmdir(INSTANCE)


if __name__ == "__main__":
    main()
