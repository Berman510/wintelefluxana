#!/bin/bash
# LTFA spike: the part that needs root, run by ltfa-sensors.service from /opt/ltfa (root-owned).
# Changes nothing that outlives a reboot. $1 is the group that may read the CPU energy counters.
set -u
group=${1:?group}

# Motherboard fans and voltages. Nothing is written to the chip: the driver only offers what it reads.
# nct6683 refuses board vendors it does not know; force=1 lifts that check, not the check of the chip itself.
if ! grep -qsE '^(nct6|nct7|it8|f71)' /sys/class/hwmon/hwmon*/name; then
    modprobe -q nct6775 || modprobe -q it87 || modprobe -q nct6683 force=1 || echo "no supported Super I/O chip found"
fi

# CPU power. The kernel keeps these for root because fine-grained energy readings can leak what other programs
# compute (PLATYPUS, CVE-2020-8694); they are opened to one group, not to everyone.
for f in /sys/class/powercap/intel-rapl:*/energy_uj; do
    [ -e "$f" ] && chgrp "$group" "$f" && chmod 0440 "$f"
done

# Drive health, every 5 minutes. A loop, not a timer: SteamOS updates keep *.service in /etc but not *.timer.
umask 022
while :; do
    for d in /dev/nvme[0-9]*; do
        [[ $d =~ ^/dev/nvme[0-9]+$ ]] || continue
        out=$RUNTIME_DIRECTORY/${d##*/}.json
        # Without -i the output has the serial number, and every user can read the file: health data only.
        if smartctl -A --json "$d" > "$out.tmp"; then mv "$out.tmp" "$out"; else rm -f "$out.tmp"; fi
    done
    sleep 300
done
