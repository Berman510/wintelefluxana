#!/usr/bin/env python3
"""LTFA spike: Linux kernel sensors as WTFA 2.x readings (docs/data-model.md), source=kernel.

  ltfa-collect.py run          Telegraf execd input, signal = "STDIN": one gather per line on standard input
  ltfa-collect.py scan [FILE]  the PC's readings as a sensor scan (what Wtf.Collector profile writes)

Standard library only. Runs without root. What needs root is prepared by ltfa-sensors.sh: the motherboard
driver, and the CPU power and the drives' SMART data in /run/ltfa.
A reading that cannot be taken is left out: never a zero or a repeated value in its place.
"""
import datetime, glob, json, math, os, re, sys, time

ROOT_DIR = "/run/ltfa"      # written by ltfa-sensors.sh
GAMES = "/run/ltfa-frames/games.json"      # written by ltfa-frames.py every 2 seconds
GAMES_MAX_AGE = 6
RATES = ("avg", "99", "1", "0_1", "1_low", "0_1_low")
GAME_READINGS = ([(f"framerate_{k}_{r}", "fps") for k in ("presented", "displayed") for r in RATES] +
                 [(f"frame_time_presented_{r}", "ms") for r in ("avg", "99", "1", "0_1")] + [("gpu_busy_avg", "ms")])
POWER_MAX_AGE = 25           # seconds; refreshed every 10
SMART_MAX_AGE = 900          # seconds; ltfa-sensors.sh refreshes every 300
UNIT_NAMES = {"bytes_per_second": "BytesPerSecond"}


def text(path):
    with open(path, encoding="utf-8", errors="replace") as f:
        return f.read().strip()


def maybe(path):
    try:
        return text(path)
    except OSError:
        return None


def num(path, scale=1.0):
    """A number from a sysfs file, or None when it is not there or the driver has no value now."""
    try:
        return int(text(path)) * scale
    except (OSError, ValueError):
        return None


def slug(s):
    return re.sub(r"[^a-z0-9]+", "_", s.lower()).strip("_")


def labelled(hwmon, kind):
    """(number, label) of each <kind>N_input of a hwmon device."""
    for p in sorted(glob.glob(f"{hwmon}/{kind}*_input"), key=lambda p: int(re.search(r"(\d+)_input$", p)[1])):
        n = re.search(r"(\d+)_input$", p)[1]
        yield n, maybe(f"{hwmon}/{kind}{n}_label") or ""


class Collector:
    def __init__(self):
        self.out, self.errors, self.said, self.prev = [], 0, {}, {}
        self.cpu_name = next((l.split(":", 1)[1].strip() for l in text("/proc/cpuinfo").splitlines()
                              if l.startswith("model name")), "CPU")
        self.cpu_name = re.sub(r"\s+\d+-Core Processor$", "", self.cpu_name)
        self.gpu_ids = {}
        for l in (maybe("/usr/share/libdrm/amdgpu.ids") or "").splitlines():
            p = [x.strip() for x in l.split(",", 2)]
            if len(p) == 3 and not l.startswith("#"):
                self.gpu_ids[(p[0].upper(), p[1].upper())] = p[2]

    # ---- output
    def add(self, component, sensor, reading, unit, value, name, label, **tags):
        if value is None or not math.isfinite(value):
            return
        self.out.append(dict(component=component, sensor=sensor, reading=reading, unit=unit, value=float(value),
                             tags=tags, name=name, label=label))

    def rate(self, key, value, now):
        """Change per second of a counter since the last gather; None the first time and after a reset."""
        if value is None:
            return None
        last, self.prev[key] = self.prev.get(key), (value, now)
        if last is None or now <= last[1]:
            return None
        d = value - last[0]
        return d / (now - last[1]) if d >= 0 else None

    def gather(self):
        self.out, self.errors = [], 0
        self.hwmon = {}
        for h in sorted(glob.glob("/sys/class/hwmon/hwmon*")):
            self.hwmon.setdefault(maybe(h + "/name") or "", []).append(h)
        for part in (self.cpu, self.rapl, self.gpus, self.board, self.memory, self.dimms, self.drives, self.network, self.games):
            try:
                part()
            except Exception as e:          # one part that fails is reported and skipped
                self.errors += 1
                msg = f"{part.__name__}: {type(e).__name__}: {e}"
                if time.monotonic() - self.said.get(msg, -1e9) > 3600:
                    self.said[msg] = time.monotonic()
                    print(msg, file=sys.stderr, flush=True)
        seen = {}
        for r in self.out:
            k = metric_key(r)
            if k in seen:
                self.errors += 1
                print(f"two readings share one identity, the second is left out: {k}", file=sys.stderr, flush=True)
            else:
                seen[k] = r
        return list(seen.values())

    # ---- parts
    def cpu(self):
        add = lambda reading, unit, v, label, **t: self.add("cpu", "cpu", reading, unit, v, self.cpu_name, label, cpuIndex="0", **t)
        for h in self.hwmon.get("k10temp", []) + self.hwmon.get("coretemp", []):
            for n, label in labelled(h, "temp"):
                v = num(f"{h}/temp{n}_input", 1e-3)
                if label in ("Tctl", "Package id 0"):
                    add("cpu_package_temperature", "celsius", v, label)
                elif m := re.match(r"Tccd(\d+)$", label):
                    add("cpu_ccd_temperature", "celsius", v, label, ccd=m[1])
                elif m := re.match(r"Core (\d+)$", label):
                    add("cpu_core_temperature", "celsius", v, label, coreIndex=m[1])
        clocks = {}                         # the first logical CPU of each core
        for d in sorted(glob.glob("/sys/devices/system/cpu/cpu[0-9]*"), key=lambda p: int(p.rsplit("cpu", 1)[1])):
            core = maybe(d + "/topology/core_id")
            v = num(d + "/cpufreq/scaling_cur_freq", 1e-3)
            if core is not None and v is not None:
                clocks.setdefault(int(core), v)
        for i, core in enumerate(sorted(clocks)):
            add("cpu_core_clock", "mhz", clocks[core], f"Core #{i + 1}", coreIndex=str(i))
        if clocks:
            add("cpu_average_clock", "mhz", sum(clocks.values()) / len(clocks), "Cores (Average)")
        usage = {}
        for l in text("/proc/stat").splitlines():
            if not (m := re.match(r"cpu(\d*)\s", l)):
                continue
            f = [int(x) for x in l.split()[1:9]]           # guest time is already part of user time
            total, idle = sum(f), f[3] + f[4]
            last, self.prev["stat" + m[1]] = self.prev.get("stat" + m[1]), (total, idle)
            if last and total > last[0]:
                usage[m[1]] = min(100.0, max(0.0, 100 * (1 - (idle - last[1]) / (total - last[0]))))
        add("cpu_total_usage", "percent", usage.pop("", None), "CPU Total")
        for n, v in usage.items():
            add("cpu_logical_usage", "percent", v, f"CPU Thread #{int(n) + 1}", logicalIndex=n)
        if usage:
            add("cpu_max_thread_usage", "percent", max(usage.values()), "CPU Thread Max")

    def rapl(self):
        # The average ltfa-sensors.sh measured: the energy counters are for root only.
        path = ROOT_DIR + "/cpu_package_watts"
        if os.path.exists(path) and time.time() - os.path.getmtime(path) <= POWER_MAX_AGE:
            self.add("cpu", "cpu", "cpu_package_power", "watt", float(text(path)), self.cpu_name, "Package", cpuIndex="0")

    def gpus(self):
        found = []
        for h in self.hwmon.get("amdgpu", []):
            dev = os.path.realpath(h + "/device")
            integrated = any(label == "vddnb" for _, label in labelled(h, "in"))      # only an APU has a northbridge rail
            found.append((integrated, os.path.basename(dev), h, dev))
        for index, (integrated, _, h, dev) in enumerate(sorted(found)):               # discrete first, then by PCI address
            ids = ((maybe(dev + "/device") or "0x")[2:].upper(), (maybe(dev + "/revision") or "0x")[2:].upper())
            name = self.gpu_ids.get(ids) or ("AMD Radeon Graphics" if integrated else "AMD Radeon " + ids[0])
            i = str(index)
            kind = "integrated" if integrated else "discrete"
            add = lambda reading, unit, v, label, **t: self.add("gpu", f"gpu[{i}]", reading, unit, v, name, label,
                                                                gpuIndex=i, gpuKind=kind, **t)
            temps = {"edge": "gpu_temperature", "junction": "gpu_hot_spot_temperature", "mem": "gpu_memory_junction_temperature"}
            for n, label in labelled(h, "temp"):
                if label in temps:
                    add(temps[label], "celsius", num(f"{h}/temp{n}_input", 1e-3), label)
            volts = {"vddgfx": "gpu_core_voltage", "vddnb": "gpu_soc_voltage"}
            for n, label in labelled(h, "in"):
                if label in volts:
                    add(volts[label], "volt", num(f"{h}/in{n}_input", 1e-3), label)
            clocks = {"sclk": "gpu_core_clock", "mclk": "gpu_memory_clock"}
            for n, label in labelled(h, "freq"):
                if label in clocks:
                    add(clocks[label], "mhz", num(f"{h}/freq{n}_input", 1e-6), label)
            watts = num(h + "/power1_average", 1e-6)
            if watts is None:
                watts = num(h + "/power1_input", 1e-6)
            add("gpu_power", "watt", watts, "PPT")
            cap = num(h + "/power1_cap", 1e-6)
            if watts is not None and cap:
                add("gpu_power_percent_of_tdp", "percent", 100 * watts / cap, "PPT / power cap")
            add("gpu_fan_speed", "rpm", num(h + "/fan1_input"), "Fan 1", fan="1")
            add("gpu_fan_duty", "percent", num(h + "/pwm1", 100 / 255), "Fan 1", fan="1")
            add("gpu_core_usage", "percent", num(dev + "/gpu_busy_percent"), "gpu_busy_percent")
            add("gpu_memory_controller_usage", "percent", num(dev + "/mem_busy_percent"), "mem_busy_percent")
            add("gpu_video_engine_usage", "percent", num(dev + "/vcn_busy_percent"), "vcn_busy_percent")
            used, total = num(dev + "/mem_info_vram_used"), num(dev + "/mem_info_vram_total")
            add("gpu_memory_used", "bytes", used, "VRAM used")
            add("gpu_memory_total", "bytes", total, "VRAM total")
            if used is not None and total:
                add("gpu_memory_usage", "percent", 100 * used / total, "VRAM used")
            add("gpu_shared_memory_used", "bytes", num(dev + "/mem_info_gtt_used"), "GTT used")
            # PCIe error counters (AER): the Linux counterpart of Windows' WHEA PCIe events.
            for sev, total_name in (("correctable", "TOTAL_ERR_COR"), ("nonfatal", "TOTAL_ERR_NONFATAL"), ("fatal", "TOTAL_ERR_FATAL")):
                if m := re.search(rf"^{total_name} (\d+)", maybe(f"{dev}/aer_dev_{sev}") or "", re.M):
                    add(f"pcie_aer_{sev}_errors", "count", int(m[1]), f"PCIe {sev} errors")

    def board(self):
        # An unscaled ADC input keeps the chip's name (vin0): which rail it is on, and its divider, differ per board.
        rails = {"VCC": "3vcc", "VSB": "3vsb", "AVSB": "avsb", "VBAT": "vbat", "VTT": "vtt"}
        name = f"{maybe('/sys/class/dmi/id/board_vendor') or ''} {maybe('/sys/class/dmi/id/board_name') or ''}".strip()
        for chip in [c for c in self.hwmon if re.match(r"(nct\d|it8\d|f7\d|w83)", c)]:
            for h in self.hwmon[chip]:
                sensor = f"{name} ({chip.upper()})"
                add = lambda reading, unit, v, label, **t: self.add("board", "board", reading, unit, v, sensor, label, **t)
                for n, _ in labelled(h, "fan"):
                    add("board_fan_speed", "rpm", num(f"{h}/fan{n}_input"), f"Fan #{n}", header=f"fan_{n}")
                    add("board_fan_duty", "percent", num(f"{h}/pwm{n}", 100 / 255), f"Fan #{n}", header=f"fan_{n}")
                for n, label in labelled(h, "in"):
                    label = label or f"in{n}"
                    add("board_voltage", "volt", num(f"{h}/in{n}_input", 1e-3), label, rail=rails.get(label, slug(label)))
                for n, label in labelled(h, "temp"):
                    v = num(f"{h}/temp{n}_input", 1e-3)
                    if v is not None and -40 < v < 125:    # a limit value: nothing connected
                        add("board_temperature", "celsius", v, label or f"Temperature #{n}", probe=slug(label or f"temperature_{n}"))

    def memory(self):
        m = {k: int(v.split()[0]) * 1024 for k, v in (l.split(":", 1) for l in text("/proc/meminfo").splitlines())}
        used = m["MemTotal"] - m["MemAvailable"]
        add = lambda reading, unit, v, label: self.add("system", "system", reading, unit, v, "Memory", label)
        add("system_memory_used", "bytes", used, "Memory used")
        add("system_memory_available", "bytes", m["MemAvailable"], "Memory available")
        add("system_memory_load", "percent", 100 * used / m["MemTotal"], "Memory")
        # Swap, not Windows' commit charge: Linux normally overcommits, so its commit limit is no limit to compare with.
        if m.get("SwapTotal"):
            add("page_file_usage", "percent", 100 * (m["SwapTotal"] - m["SwapFree"]) / m["SwapTotal"], "Swap used")

    def dimms(self):
        for h in self.hwmon.get("spd5118", []):
            addr = int(os.path.basename(os.path.realpath(h + "/device")).split("-")[1], 16)
            slot = str(addr - 0x50)                        # SPD hubs answer at 0x50 + slot
            self.add("dimm", f"dimm[{slot}]", "dimm_temperature", "celsius", num(h + "/temp1_input", 1e-3),
                     f"DDR5 DIMM #{slot}", f"DIMM #{slot}", dimmSlot=slot)

    def drives(self):
        now, blocks, found = time.monotonic(), {}, []
        for l in text("/proc/diskstats").splitlines():
            f = l.split()
            blocks[f[2]] = (int(f[5]) * 512, int(f[9]) * 512)
        for ctrl in sorted(glob.glob("/sys/class/nvme/nvme*")):
            model = re.sub(r"\s+", " ", maybe(ctrl + "/model") or os.path.basename(ctrl))
            found.append((slug(model), maybe(ctrl + "/serial") or "", ctrl, model))
        count = {}
        for s, _, ctrl, model in sorted(found):            # the same model twice: numbered by serial, which is not stored
            count[s] = count.get(s, 0) + 1
            drive = s if count[s] == 1 else f"{s}_{count[s]}"
            add = lambda reading, unit, v, label, **t: self.add("drive", f"drive[{drive}]", reading, unit, v, model, label, driveId=drive, **t)
            for h in glob.glob(ctrl + "/hwmon*"):
                for n, label in labelled(h, "temp"):
                    m = re.match(r"Sensor (\d+)$", label)
                    add(f"temperature_{m[1]}_temperature" if m else "drive_temperature", "celsius", num(f"{h}/temp{n}_input", 1e-3), label)
            node = os.path.basename(ctrl) + "n1"
            if node in blocks:
                for op, v, label in (("read", blocks[node][0], "Read Rate"), ("write", blocks[node][1], "Write Rate")):
                    add("drive_rate", "bytes_per_second", self.rate((drive, op), v, now), label, op=op)
            sizes = {}                                     # each mounted file system of the drive once (/opt and others are binds)
            for l in text("/proc/self/mounts").splitlines():
                dev, mount = l.split()[:2]
                if dev.startswith(f"/dev/{node}p") and dev not in sizes:
                    v = os.statvfs(mount.replace("\\040", " "))
                    sizes[dev] = ((v.f_blocks - v.f_bfree) * v.f_frsize, v.f_blocks * v.f_frsize)
            total = sum(t for _, t in sizes.values())
            if total:
                add("drive_used_space", "percent", 100 * sum(u for u, _ in sizes.values()) / total, "Used Space")
            path = f"{ROOT_DIR}/{os.path.basename(ctrl)}.json"
            if not os.path.exists(path) or time.time() - os.path.getmtime(path) > SMART_MAX_AGE:
                continue
            with open(path, encoding="utf-8") as f:
                j = json.load(f).get("nvme_smart_health_information_log") or {}
            add("drive_available_spare", "percent", j.get("available_spare"), "Available Spare")
            if "percentage_used" in j:                     # may pass 100 on a worn drive
                add("drive_remaining_life", "percent", max(0, 100 - j["percentage_used"]), "Life")
            add("power_on_hours", "count", j.get("power_on_hours"), "Power On Hours")
            add("power_on_count", "count", j.get("power_cycles"), "Power On Count")
            add("media_errors", "count", j.get("media_errors"), "Media Errors")
            add("unsafe_shutdowns", "count", j.get("unsafe_shutdowns"), "Unsafe Shutdowns")
            for op, k, label in (("read", "data_units_read", "Data Read"), ("write", "data_units_written", "Data Written")):
                if k in j:
                    add("drive_host_data_total", "bytes", j[k] * 512000, label, op=op)

    def network(self):
        now = time.monotonic()
        for d in sorted(glob.glob("/sys/class/net/*")):
            if not os.path.exists(d + "/device"):          # virtual: no hardware behind it
                continue
            nic = os.path.basename(d)
            add = lambda reading, unit, v, label, **t: self.add("network", f"nic[{slug(nic)}]", reading, unit, v, nic, label, nicName=nic, **t)
            if maybe(d + "/operstate") == "up":
                for op, k, label in (("download", "rx_bytes", "Download Speed"), ("upload", "tx_bytes", "Upload Speed")):
                    add("nic_rate", "bytes_per_second", self.rate((nic, op), num(f"{d}/statistics/{k}"), now), label, op=op)
                bad = [num(f"{d}/statistics/{k}") for k in ("rx_errors", "tx_errors", "rx_dropped", "tx_dropped")]
                if None not in bad:
                    add("nic_errors_total", "count", bad[0] + bad[1], "Errors")
                    add("nic_discards_total", "count", bad[2] + bad[3], "Discards")
            pci = os.path.realpath(d + "/device")
            for hs in self.hwmon.values():
                for h in hs:
                    if os.path.realpath(h).startswith(pci + "/"):
                        for n, _ in labelled(h, "temp"):
                            add("nic_temperature", "celsius", num(f"{h}/temp{n}_input", 1e-3), "Temperature")


    def games(self):
        if not os.path.exists(GAMES) or time.time() - os.path.getmtime(GAMES) > GAMES_MAX_AGE:
            return
        with open(GAMES, encoding="utf-8") as f:
            doc = json.load(f)
        for g in doc["games"]:
            values = {**g["fps"], **g["ms"]}
            for reading, unit in GAME_READINGS:
                self.add("other", f"other[presentmon_{slug(g['process'])}]", reading, unit, values.get(reading),
                         f"Frames [{g['process']}]", reading, process=g["process"])


def metric_key(r):
    unit = UNIT_NAMES.get(r["unit"], r["unit"].capitalize())
    return "|".join([r["component"].capitalize(), r["sensor"], r["reading"], unit] + [f"{k}={v}" for k, v in sorted(r["tags"].items())])


def line(r, ns):
    esc = lambda s: re.sub(r"([,= ])", r"\\\1", s)
    tags = dict(r["tags"], component=r["component"], sensor=r["sensor"], reading=r["reading"], unit=r["unit"], source="kernel")
    return "wtf_sensor," + ",".join(f"{k}={esc(v)}" for k, v in sorted(tags.items())) + f" value={r['value']!r} {ns}"


def run():
    c = Collector()
    c.gather()                                             # the counters' starting point
    for _ in sys.stdin:
        start, ns = time.monotonic(), time.time_ns()
        rows = c.gather()
        ms = round((time.monotonic() - start) * 1000)
        state = "ok" if rows else ("failed" if c.errors else "empty")
        rows = [line(r, ns) for r in rows]
        rows.append(f'wtf_collector_health,source=kernel readings={len(rows)}i,written={len(rows)}i,errors={c.errors}i,poll_ms={ms},state="{state}" {ns}')
        sys.stdout.write("\n".join(rows) + "\n")
        sys.stdout.flush()


def scan(path):
    c = Collector()
    c.gather()
    time.sleep(2)
    rows = c.gather()
    doc = dict(schemaVersion=1, kind="scan", generatedUtc=datetime.datetime.now(datetime.timezone.utc).isoformat(), readings=[
        dict(metricKey=metric_key(r), component=r["component"], sensor=r["sensor"], reading=r["reading"], unit=r["unit"], source="kernel",
             tags=r["tags"], sourceSensorName=r["name"], sourceReadingName=r["label"], hasValue=True) for r in rows if "process" not in r["tags"]],
        # What a game gets, known without one running; the dashboards take the kinds from here.
        processReadings=[dict(component="other", sensor="other[presentmon]", reading=reading, unit=unit) for reading, unit in GAME_READINGS]
        if os.path.exists(GAMES) else [])
    with (open(path, "w", encoding="utf-8") if path else sys.stdout) as f:
        json.dump(doc, f, indent=2)
    print(f"{len(rows)} readings, {c.errors} errors", file=sys.stderr)
    return 0 if rows else 1


if __name__ == "__main__":
    if sys.argv[1:] == ["run"]:
        run()
    elif sys.argv[1:2] == ["scan"] and len(sys.argv) <= 3:
        sys.exit(scan(sys.argv[2] if len(sys.argv) == 3 else None))
    else:
        sys.exit(__doc__)
