"""A made-up PC for tests: a folder with the /sys, /proc, /run and /usr files that collect.py, collector.py and setup.py read.
Needs symbolic links, so Linux."""
import json
import os
import time
from pathlib import Path

CPU, GPU = "AMD Ryzen 7 Example", "AMD Radeon RX Example"


def write(path: Path, text: object) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(f"{text}\n", encoding="utf-8")


def hwmon(root: Path, number: int, device: Path, name: str, **values: object) -> Path:
    folder = device / f"hwmon/hwmon{number}"
    write(folder / "name", name)
    for key, value in values.items():
        write(folder / key, value)
    (folder / "device").symlink_to(device)
    link = root / f"sys/class/hwmon/hwmon{number}"
    link.parent.mkdir(parents=True, exist_ok=True)
    link.symlink_to(folder)
    return folder


def make(root: Path, *, graphics: bool = True, live: bool = False) -> Path:
    """live: the processor's load and the memory are this system's own, so they change."""
    devices = root / "sys/devices"
    write(root / "proc/cpuinfo", f"processor\t: 0\nmodel name\t: {CPU} 8-Core Processor")
    write(root / "proc/diskstats", " 259 0 nvme0n1 10 0 2048 1 20 0 4096 1 0 1 1")
    write(root / "proc/self/mounts", "/dev/nvme0n1p8 /home ext4 rw 0 0")
    write(root / "proc/net/fib_trie", "Local:\n  +-- 0.0.0.0/0 3 0 5\n     |-- 192.0.2.10\n        /32 host LOCAL")
    (root / "home").mkdir()
    if live:
        for name in ("stat", "meminfo"):
            (root / "proc" / name).symlink_to(f"/proc/{name}")
    else:
        write(root / "proc/stat", "cpu  10 0 10 100 0 0 0 0 0 0\ncpu0 10 0 10 100 0 0 0 0 0 0")
        write(root / "proc/meminfo", "MemTotal: 1000 kB\nMemAvailable: 600 kB\nSwapTotal: 100 kB\nSwapFree: 90 kB")
    write(root / "usr/share/libdrm/amdgpu.ids", f"# ids\n7550,\tC0,\t{GPU}")
    for n in range(2):
        write(devices / f"system/cpu/cpu{n}/topology/core_id", n)
        write(devices / f"system/cpu/cpu{n}/cpufreq/scaling_cur_freq", 4_000_000 + n)
    hwmon(root, 0, devices / "pci0/k10temp", "k10temp", temp1_input=51_000, temp1_label="Tctl", temp3_input=48_000, temp3_label="Tccd1")
    if graphics:
        card = devices / "pci0/0000:03:00.0"
        for name, value in {"device": "0x7550", "revision": "0xc0", "gpu_busy_percent": 12, "mem_info_vram_used": 1 << 30,
                            "mem_info_vram_total": 16 << 30, "aer_dev_correctable": "TOTAL_ERR_COR 0"}.items():
            write(card / name, value)
        hwmon(root, 1, card, "amdgpu", temp1_input=40_000, temp1_label="edge", temp2_input=45_000, temp2_label="junction",
              power1_average=30_000_000, power1_cap=300_000_000, freq1_input=500_000_000, freq1_label="sclk", fan1_input=900, pwm1=51)
    drive = devices / "pci0/0000:04:00.0/nvme/nvme0"
    write(drive / "model", "Example NVMe 1TB")
    hwmon(root, 2, drive, "nvme", temp1_input=38_000, temp1_label="Composite", temp2_input=40_000, temp2_label="Sensor 1")
    (drive / "hwmon2").symlink_to(drive / "hwmon/hwmon2")
    (root / "sys/class/nvme").mkdir(parents=True)
    (root / "sys/class/nvme/nvme0").symlink_to(drive)
    write(root / "sys/class/dmi/id/board_vendor", "Example Boards Inc.")
    write(root / "sys/class/dmi/id/board_name", "X1-E")
    write(root / "sys/class/powercap/intel-rapl:0/name", "package-0")
    return root


def services(root: Path) -> None:
    """What the part that runs as root does on such a PC: the motherboard's chip, and its values in /run."""
    if not (root / "sys/class/hwmon/hwmon9").exists():
        hwmon(root, 9, root / "sys/devices/platform/nct6687", "nct6687", fan1_input=800, pwm1=77, in0_input=1_200, in0_label="VCC",
              temp1_input=35_000, temp1_label="CPU")
    publish(root)


def publish(root: Path) -> None:
    write(root / "run/ltfa/cpu_package_watts", "45.123")
    write(root / "run/ltfa/nvme0.json", json.dumps({"nvme_smart_health_information_log": {"available_spare": 100, "percentage_used": 1}}))
    write(root / "run/ltfa-frames/games.json", json.dumps({"games": []}))


def age(path: Path, seconds: float) -> None:
    os.utime(path, (time.time() - seconds,) * 2)
