#!/bin/sh
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
# Boot-grind pathology diagnostic. Emits the decisive measurements for the
# timekeeping-grind investigation at the first userspace moment:
#   - cumulative /proc/interrupts (counts everything since kernel start)
#   - /proc/uptime vs the sim cycle count harvested from the run log
#   - /proc/stat cpu accounting (how much time in irq/softirq vs user/system)
#   - a timed userspace loop to calibrate retired-instructions per guest-second
# Markers go to /dev/kmsg AND /dev/console with the BOOTDIAG_ prefix so the
# testdb ingest can reconstruct them from the UART stream.
BB=/bin/busybox
say() {
  echo "<2>BOOTDIAG_$*" > /dev/kmsg 2>/dev/null
  echo "BOOTDIAG_$*" > /dev/console 2>/dev/null
}
say INIT_START
$BB mount -t proc proc /proc 2>/dev/null
$BB mount -t sysfs sysfs /sys 2>/dev/null
$BB mount -t devtmpfs dev /dev 2>/dev/null
say MOUNTS_DONE

up=$($BB cat /proc/uptime 2>/dev/null)
say UPTIME_AT_USERSPACE "$up"

# cpu accounting: user nice system idle iowait irq softirq steal
cpu=$($BB head -1 /proc/stat 2>/dev/null)
say CPUSTAT $cpu

# cumulative interrupt counters since kernel start - the decisive evidence.
# each line emitted as its own marker so reconstruction survives truncation.
$BB cat /proc/interrupts 2>/dev/null | while read line; do
  toks=$(echo "$line" | tr -s ' ' | tr ' ' '_')
  say IRQ_LINE "$toks"
done

# calibrate userspace execution speed: iterations of a shell loop per
# guest-centisecond, so host cycles can be converted to retired work.
t0=$($BB cat /proc/uptime 2>/dev/null | $BB cut -d' ' -f1)
i=0
while [ $i -lt 5000 ]; do i=$((i+1)); done
t1=$($BB cat /proc/uptime 2>/dev/null | $BB cut -d' ' -f1)
say CALIB_LOOP t0=$t0 t1=$t1 iters=$i

# clocksource truth: which clocksource and what the kernel thinks its freq is
cs=$($BB cat /sys/devices/system/clocksource/clocksource0/current_clocksource 2>/dev/null)
say CLOCKSOURCE "$cs"

say DONE
$BB poweroff -f
while :; do $BB sleep 60; done
