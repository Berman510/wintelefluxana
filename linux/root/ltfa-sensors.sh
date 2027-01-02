#!/bin/bash
# LTFA: the part that needs root, run by ltfa-sensors.service from /opt/ltfa (root-owned). Does nothing while the collector is stopped.
# Changes nothing that outlives a reboot.
set -u
export LC_ALL=C PATH=/usr/bin:/usr/sbin

# Whether the collector (ltfa-telegraf, a unit of whoever is signed in) runs. The kernel's own answer, read without starting a program:
# systemd keeps every unit in a folder here. All a user's program can do by faking one is to have this service work.
collecting() {
    local events line
    for events in /sys/fs/cgroup/user.slice/user-*.slice/user@*.service/*.slice/ltfa-telegraf.service/cgroup.events; do
        while read -r line; do
            [ "$line" = "populated 1" ] && return 0
        done 2>/dev/null < "$events"
    done
    return 1
}

# Motherboard fans and voltages. Nothing is written to the chip: the driver only offers what it reads.
# nct6683 refuses board vendors it does not know; force=1 lifts that check, not the check of the chip itself.
load_driver() {
    grep -qsE '^(nct6|nct7|it8|f71)' /sys/class/hwmon/hwmon*/name && return
    modprobe -q nct6775 || modprobe -q it87 || modprobe -q nct6683 force=1 || echo "no supported Super I/O chip found"
}

# CPU power: the average over about 10 seconds, in watts. The energy counters themselves stay readable by root only:
# fine-grained readings can leak what other programs compute (PLATYPUS, CVE-2020-8694).
# The time is the kernel's uptime, in hundredths of a second: setting the clock does not change it, and it goes on while the PC sleeps.
# So a sleep shows as a much longer time than the 10 seconds, and that average, mostly of the sleep, is left out.
longest=1500
package=''
for d in /sys/class/powercap/intel-rapl:*; do
    [ "$(cat "$d/name" 2>/dev/null)" = package-0 ] && package=$d
done

publish() { cat > "$RUNTIME_DIRECTORY/$1.tmp" && mv "$RUNTIME_DIRECTORY/$1.tmp" "$RUNTIME_DIRECTORY/$1"; }

# One loop, not timers: SteamOS updates keep *.service in /etc but not *.timer.
umask 022
last_uj='' last_cs='' round=0 driver=''
while :; do
    if ! collecting; then
        last_uj='' round=0                # no average over the time it stood still; drive health at once afterwards
        sleep 5
        continue
    fi
    [ -n "$driver" ] || load_driver
    driver=looked
    if [ -n "$package" ] && uj=$(cat "$package/energy_uj"); then
        read -r cs _ < /proc/uptime
        cs=${cs/./}
        # No value the first time, after a sleep, or after the counter started again.
        if [ -n "$last_uj" ] && (( uj >= last_uj && cs > last_cs && cs - last_cs <= longest )); then
            mw=$(( (uj - last_uj) / (10 * (cs - last_cs)) ))
            printf '%d.%03d\n' $((mw / 1000)) $((mw % 1000)) | publish cpu_package_watts
        fi
        last_uj=$uj last_cs=$cs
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
