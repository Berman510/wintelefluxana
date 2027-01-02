#!/bin/bash
# LTFA spike: the part that needs root, run by ltfa-sensors.service from /opt/ltfa (root-owned).
# Changes nothing that outlives a reboot.
set -u
export LC_ALL=C

# Motherboard fans and voltages. Nothing is written to the chip: the driver only offers what it reads.
# nct6683 refuses board vendors it does not know; force=1 lifts that check, not the check of the chip itself.
if ! grep -qsE '^(nct6|nct7|it8|f71)' /sys/class/hwmon/hwmon*/name; then
    modprobe -q nct6775 || modprobe -q it87 || modprobe -q nct6683 force=1 || echo "no supported Super I/O chip found"
fi

# CPU power: the average over about 10 seconds, in watts. The energy counters themselves stay readable by root only:
# fine-grained readings can leak what other programs compute (PLATYPUS, CVE-2020-8694).
package=
for d in /sys/class/powercap/intel-rapl:*; do
    [ "$(cat "$d/name" 2>/dev/null)" = package-0 ] && package=$d
done

publish() { cat > "$RUNTIME_DIRECTORY/$1.tmp" && mv "$RUNTIME_DIRECTORY/$1.tmp" "$RUNTIME_DIRECTORY/$1"; }

# One loop, not timers: SteamOS updates keep *.service in /etc but not *.timer.
umask 022
last_uj= last_us= round=0
while :; do
    if [ -n "$package" ] && uj=$(cat "$package/energy_uj"); then
        us=${EPOCHREALTIME/./}
        # No value the first time, or after the counter started again.
        if [ -n "$last_uj" ] && (( uj >= last_uj && us > last_us )); then
            mw=$(( (uj - last_uj) * 1000 / (us - last_us) ))
            printf '%d.%03d\n' $((mw / 1000)) $((mw % 1000)) | publish cpu_package_watts
        fi
        last_uj=$uj last_us=$us
    fi
    # Drive health, every 5 minutes. Health data only (-A, not -i): every user can read the file, so no serial number.
    if (( round++ % 30 == 0 )); then
        for d in /dev/nvme[0-9]*; do
            [[ $d =~ ^/dev/nvme[0-9]+$ ]] || continue
            json=$(smartctl -A --json "$d") && printf '%s\n' "$json" | publish "${d##*/}.json"
        done
    fi
    sleep 10
done
