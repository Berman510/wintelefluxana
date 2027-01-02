#!/usr/bin/env python3
"""LTFA: frame rates and frame times of running games, measured from outside them (ltfa-frames.service, root).

Nothing is loaded into a game and no launch option is needed. Three kernel events are read, in a trace instance of our own:
  sched_waking of a thread that Mesa or vkd3d-proton wakes once per presented frame   -> presented frames, per process
  amdgpu's display commits                                                            -> displayed frames (one screen only)
  suspend_resume, when a sleep of the PC begins and ends                              -> which interval is the sleep's and nobody's frame
and the kernel's per-process GPU time (fdinfo) gives GPU busy. Every 2 seconds the statistics of the last 10 seconds go to
/run/ltfa-frames/games.json. They are calculated as Wtf.Core/GameStatistics.cs does (docs/data-model.md, Game readings).

Every frame, for benchmarks: /run/ltfa-frames/reports/<number>.json, the last 15, one about every 2 seconds:
  run      the same as long as recording went on without a stop; number goes up by one, across runs too
  from, to the time the report covers, in seconds of the monotonic clock, which stands still while the PC sleeps: in one run each
           begins where the one before ended, so a reader that finds another "from" has missed something
  time     the wall clock at "to"
  lost     kernel events dropped because they were not read in time; when it is not 0, frames may be missing
  games    process, pid, and ms: for each frame presented in that time, in order, the milliseconds since the game's frame before it,
           however long ago that was: a freeze, or a time in which the game drew nothing, is one long interval when it goes on.
           The interval in which the PC slept is left out, also when the game already stood still before that or went on late: the first
           frame after the sleep only begins the next interval. So the intervals can add up to less than the time.
           When a game replaces the thread that presents, frames can come some reports later than their time. Only when it does so twice
           within seconds, or is slower than 3 FPS right after it, several frames can be in one interval or the last ones be missing

While the collector (the user's unit ltfa-telegraf) is stopped, nothing is recorded and the kernel events are off.
"""
import bisect, collections, contextlib, glob, json, math, os, re, shutil, signal, sys, time

RUNTIME = os.environ.get("RUNTIME_DIRECTORY", "/run/ltfa-frames")
OUT, REPORTS = RUNTIME + "/games.json", RUNTIME + "/reports"
KEPT = 15
# The kernel's own answer to whether a unit runs: systemd keeps every unit in a folder here. All a user's program can do by faking one is
# to have this service work.
COLLECTOR = "/sys/fs/cgroup/user.slice/user-*.slice/user@*.service/*.slice/ltfa-telegraf.service/cgroup.events"
IDLE, GRACE = 5.0, 15.0        # seconds between two looks for it; how long it may be gone (systemd restarts it after 10)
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
LOST = re.compile(r"CPU:\d+ \[LOST (?:(\d+) )?EVENTS\]")
# The kernel stops all programs before the PC sleeps. This comes just before it lets them go on: it is later than every frame from before
# the sleep and earlier than every frame after it.
AWAKE = re.compile(r"([\d.]+): suspend_resume: thaw_processes\[\d+\] begin")
# The first of these comes when it begins to stop them; the second, after that, before it stops the devices. A sleep to the disk has only
# the second, more than once.
STOPS = re.compile(r"([\d.]+): suspend_resume: (?:freeze_processes|dpm_prepare)\[\d+\] begin")
COMMIT = re.compile(r"([\d.]+): amdgpu_dm_atomic_commit_tail_begin:")


def write(path, value):
    with open(path, "w") as f:
        f.write(value)


def write_json(path, value):
    """In one step, so that a reader sees the old file or the new one."""
    with open(path + ".tmp", "w", encoding="utf-8") as f:
        json.dump(value, f)
    os.replace(path + ".tmp", path)


def collecting():
    """Whether the collector of whoever is signed in runs."""
    for path in glob.glob(COLLECTOR):
        try:
            with open(path) as f:
                if "populated 1" in f.read().splitlines():
                    return True
        except OSError:
            pass                                           # stopped in this moment
    return False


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
    """One recording without a stop."""

    def __init__(self, number=1, since=0.0):
        self.run = os.urandom(4).hex()
        self.number, self.since, self.lost = number, since, 0  # of the next report
        self.presents = {}                                 # (thread id, id of the thread that woke it) -> (marker, times)
        self.commits = collections.deque()
        self.owner = {}                                    # thread id -> (process id, program)
        self.gpu = {}                                      # process id -> times and GPU nanoseconds
        self.sleeps = []                                   # when the PC went on after one
        self.stops = None                                  # when the one that is not over yet began
        self.last = {}                                     # process id -> (key in presents, time) of its last frame in a report

    def line(self, text):
        if m := WAKE.search(text):
            waker, t = int(m[1]), float(m[2])
            if waker:
                times = self.presents.setdefault((int(m[4]), waker), (m[3], collections.deque()))[1]
                if not times or abs(t - times[-1]) > SAME_FRAME:
                    times.append(t)
        elif m := COMMIT.search(text):
            self.commits.append(float(m[1]))
        elif m := STOPS.search(text):
            self.stops = self.stops or float(m[1])
        elif m := AWAKE.search(text):
            self.sleeps.append(float(m[1]))
            while self.stops and self.commits and self.commits[-1] > self.stops:
                self.commits.pop()                         # amdgpu itself switched the screens off and on again: no frames
            self.stops = None
            self.gpu = {}                                  # GPU busy begins anew: the time it took to stop and start is not the game's
        elif m := LOST.match(text):
            self.lost += int(m[1] or 1)

    def intervals(self, times):
        """Milliseconds between each two of these times, which are in order, without the intervals in which the PC slept."""
        slept = {bisect.bisect_left(times, s) for s in self.sleeps}
        return [(b - a) * 1000 for i, (a, b) in enumerate(zip(times, times[1:]), 1) if b > a and i not in slept]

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
        """Write the statistics; return what to report the frames of: process id, program, key in presents and times."""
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
                    best[who[0]] = (rank, who[1], times, (tid, waker))
        self.gpu = {p: v for p, v in self.gpu.items() if p in best}
        games, playing = [], []
        for pid, (_, exe, times, key) in sorted(best.items(), key=lambda x: -len(x[1][2]))[:4]:
            s = sorted(self.intervals(sorted(times)))
            drawing = len(s) > 1 and 1000 * len(s) / sum(s) >= MIN_FPS
            # A game in the reports stays there when it gets slower: those are the frames that matter most.
            if drawing or key == self.last.get(pid, (None,))[0]:
                playing.append((pid, exe, key, times))
            if not drawing:
                continue
            fps, ms = rates("presented", s), {"frame_time_presented_avg": sum(s) / len(s), "frame_time_presented_99": percentile(s, .99),
                                              "frame_time_presented_1": percentile(s, .01), "frame_time_presented_0_1": percentile(s, .001)}
            busy = self.gpu_busy(pid, now)
            if busy is not None:
                ms["gpu_busy_avg"] = busy * sum(s) / len(s)
            games.append(dict(process=exe, fps=fps, ms=ms))
        # Display updates belong to no program: they are a game's only when there is one game and one screen.
        shown, screens = sorted(self.intervals(sorted(self.commits))), 0
        for p in glob.glob("/sys/class/drm/card*-*/status"):
            with open(p) as f:
                screens += f.read().strip() == "connected"
        if len(games) == 1 and screens == 1 and len(shown) > 2:
            games[0]["fps"].update(rates("displayed", shown))
        write_json(OUT, dict(time=time.time(), games=games))
        return playing

    def report(self, now, playing):
        """Write every frame that is in no report yet, until now. All kernel events before now must have been read."""
        since = max(self.since, now - WINDOW)
        if since > self.since:                             # older frames are gone: "from" shows the gap, and it is nobody's long frame
            self.last = {}
        self.last = {pid: v for pid, v in self.last.items() if os.path.exists(f"{PROC}/{pid}")}        # its number can be given again
        games = []
        for pid, exe, key, times in playing:
            t = sorted(x for x in times if x < now)
            # The frame before the first new one. It can be older than the window, and of a thread that is gone.
            before = self.last[pid][1] if pid in self.last else max((x for x in t if x < since), default=None)
            if before is not None:
                t = [before] + [x for x in t if x > before + SAME_FRAME]
            games.append(dict(process=exe, pid=pid, ms=[round(x, 3) for x in self.intervals(t)]))
            if t and t[-1] != before:
                self.last[pid] = (key, t[-1])
        oldest = min([now - WINDOW, *(t for _, t in self.last.values())])
        self.sleeps = [s for s in self.sleeps if s > oldest]                   # the others are in no interval that is still to come
        write_json(f"{REPORTS}/{self.number}.json", {"run": self.run, "number": self.number, "from": since, "to": now,
                                                     "time": time.time() - (time.monotonic() - now), "lost": self.lost, "games": games})
        with contextlib.suppress(FileNotFoundError):
            os.remove(f"{REPORTS}/{self.number - KEPT}.json")
        self.number, self.since, self.lost = self.number + 1, now, 0


@contextlib.contextmanager
def trace():
    """The kernel events, on as long as this is open. Gives the file descriptor to read them from."""
    if os.path.isdir(INSTANCE):
        os.rmdir(INSTANCE)                                 # left by a run that was killed
    os.mkdir(INSTANCE)
    fd = None
    try:
        write(INSTANCE + "/trace_clock", "mono")           # the clock of time.monotonic()
        write(INSTANCE + "/buffer_size_kb", "512")
        # Filtered in the kernel: without this every wake-up on the PC would be recorded.
        write(INSTANCE + "/events/sched/sched_waking/filter", " || ".join(f'comm == "{m}"' for m in MARKERS))
        write(INSTANCE + "/events/sched/sched_waking/enable", "1")
        if os.path.isdir(INSTANCE + "/events/amdgpu_dm"):
            write(INSTANCE + "/events/amdgpu_dm/amdgpu_dm_atomic_commit_tail_begin/enable", "1")
        if os.path.isdir(INSTANCE + "/events/power/suspend_resume"):           # not in a kernel that cannot sleep
            write(INSTANCE + "/events/power/suspend_resume/enable", "1")
        fd = os.open(INSTANCE + "/trace_pipe", os.O_RDONLY | os.O_NONBLOCK)
        yield fd
    finally:
        if fd is not None:
            os.close(fd)
        write(INSTANCE + "/events/enable", "0")
        os.rmdir(INSTANCE)


def record(fd, frames):
    """Read the kernel events and write the results until the collector has been stopped for a while."""
    rest, seen = "", time.monotonic()
    due = seen + EVERY
    while True:
        # Not woken for every frame: the buffer holds many seconds, and it is emptied a few times a second.
        time.sleep(0.25)
        now = time.monotonic()                             # before reading: what comes later is of the next report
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
        if now >= due:
            due = now + EVERY
            frames.report(now, frames.publish(now))
            if collecting():
                seen = now
            elif now - seen > GRACE:
                return


def main():
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    os.umask(0o022)
    shutil.rmtree(REPORTS, ignore_errors=True)
    os.mkdir(REPORTS)
    number = 1
    while True:
        write_json(OUT, dict(time=time.time(), games=[]))  # no game, rather than the last one for ever
        while not collecting():
            time.sleep(IDLE)
        with trace() as fd:
            frames = Frames(number, time.monotonic())
            record(fd, frames)
        number = frames.number


if __name__ == "__main__":
    main()
