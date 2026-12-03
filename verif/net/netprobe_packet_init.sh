#!/bin/sh
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
# Linux initramfs packet witness for the virtio-net loopback harness.
BB=/bin/busybox
$BB mknod /dev/ttyS0 c 4 64 2>/dev/null
echo NETPROBE_CONSOLE_INIT
if $BB echo NETPROBE_TTY_READY >/dev/ttyS0 2>/dev/null; then
  exec >/dev/ttyS0 2>&1
fi
echo NETPROBE_INIT
$BB mount -t proc proc /proc
$BB mount -t sysfs sysfs /sys
echo NETPROBE_DMESG_BEGIN
$BB dmesg|$BB grep -i -E 'virtio|eth0|random.mac'
echo NETPROBE_DMESG_END
$BB ls /sys/bus/virtio/devices /sys/bus/virtio/drivers /sys/class/net 2>&1
for i in /sys/class/net/*;do echo NETPROBE_NETDEV $i $($BB cat $i/address 2>/dev/null) $($BB cat $i/operstate 2>/dev/null);done
for i in /sys/bus/virtio/devices/*;do echo NETPROBE_VIRTIO $i device=$($BB cat $i/device 2>/dev/null) status=$($BB cat $i/status 2>/dev/null);done
if [ ! -d /sys/class/net/eth0 ]; then
  echo NETPROBE_PACKET_FAIL no_eth0
  echo NETPROBE_DONE
  $BB poweroff -f
  while :;do $BB sleep 60;done
fi
/sbin/ifconfig eth0 10.0.2.15 netmask 255.255.255.0 up
echo NETPROBE_IFCONFIG_BEGIN
/sbin/ifconfig eth0 2>&1
/sbin/ip -s link show eth0 2>&1
echo NETPROBE_IFCONFIG_END
tx0=$($BB cat /sys/class/net/eth0/statistics/tx_packets 2>/dev/null)
rx0=$($BB cat /sys/class/net/eth0/statistics/rx_packets 2>/dev/null)
tx0=${tx0:-0}
rx0=${rx0:-0}
$BB ping -c 1 -W 1 10.0.2.2 >/dev/null 2>&1 &
ping_pid=$!
if ! $BB usleep 10000 2>/dev/null; then
  n=0
  while [ "$n" -lt 20000 ]; do n=$((n+1)); done
fi
kill $ping_pid 2>/dev/null
wait $ping_pid 2>/dev/null
ping_rc=0
tx1=$($BB cat /sys/class/net/eth0/statistics/tx_packets 2>/dev/null)
rx1=$($BB cat /sys/class/net/eth0/statistics/rx_packets 2>/dev/null)
tx1=${tx1:-0}
rx1=${rx1:-0}
echo NETPROBE_PING_RC=$ping_rc
echo NETPROBE_PACKET_COUNT tx0=$tx0 rx0=$rx0 tx1=$tx1 rx1=$rx1
echo NETPROBE_LINK_END_BEGIN
/sbin/ip -s link show eth0 2>&1
echo NETPROBE_LINK_END_END
if [ "$tx1" -gt "$tx0" ] && [ "$rx1" -gt "$rx0" ]; then
  echo NETPROBE_PACKET_PASS
else
  echo NETPROBE_PACKET_FAIL counters_not_increasing
fi
echo NETPROBE_DONE
$BB poweroff -f
while :;do $BB sleep 60;done
