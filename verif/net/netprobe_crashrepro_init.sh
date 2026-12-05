#!/bin/sh
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
# Isolated crash-reproduction witness for the w43 init-SIGSEGV mechanism.
# Replicates the exact busybox operations of the OpenWrt witness script's
# crash region - sysfs link-attribute reads, [ string tests, awk parsing of
# /proc/net/dev - in a loop, AFTER interface-up traffic has begun flowing
# through the virtio-net loopback. If the w43 fault is environmental
# (busybox + traffic-correlated memory corruption), this fast-booting probe
# kernel reproduces it in a small fraction of the cycles a full OpenWrt
# witness boot needs. Markers go to /dev/kmsg with the <2> priority prefix.
BB=/bin/busybox
say() {
  echo "<2>CRASHTEST_$*" > /dev/kmsg 2>/dev/null
  echo "CRASHTEST_$*" > /dev/console 2>/dev/null
}
say INIT_START
$BB mount -t proc proc /proc 2>/dev/null
$BB mount -t sysfs sysfs /sys 2>/dev/null
$BB mount -t devtmpfs dev /dev 2>/dev/null
say MOUNTS_DONE

# interface up + static address, mirroring the witness sequence. This is
# what starts spontaneous traffic (gratuitous ARP, IPv6 DAD/MLD) which the
# loopback returns as RX, activating the virtio-net RX DMA path.
/sbin/ifconfig eth0 10.0.2.15 netmask 255.255.255.0 up 2>/dev/null || \
  $BB ifconfig eth0 10.0.2.15 netmask 255.255.255.0 up 2>/dev/null
say IFCONFIG_RC=$?

# generate sustained traffic in the background: loopback returns every
# frame as RX, maximizing DMA exposure during the test window.
( while :; do $BB ping -c 1 -W 1 10.0.2.2 >/dev/null 2>&1; done ) &
pingloop=$!

# the crash-region operation set, looped: this mirrors exactly what init
# executed between NETWIT_LINK_STATUS and the fault in w43.
i=0
while [ $i -lt 200 ]; do
  i=$((i+1))
  link_carrier=$($BB cat /sys/class/net/eth0/carrier 2>/dev/null)
  link_state=$($BB cat /sys/class/net/eth0/operstate 2>/dev/null)
  link_speed=$($BB cat /sys/class/net/eth0/speed 2>/dev/null)
  if [ "$link_carrier" = 1 ] && [ "$link_speed" = 1000 ]; then
    linkok=1
  else
    linkok=0
  fi
  rxb=$($BB awk '/eth0/{print $2}' /proc/net/dev 2>/dev/null)
  rxp=$($BB awk '/eth0/{print $3}' /proc/net/dev 2>/dev/null)
  txb=$($BB awk '/eth0/{print $10}' /proc/net/dev 2>/dev/null)
  txp=$($BB awk '/eth0/{print $11}' /proc/net/dev 2>/dev/null)
  if [ $((i % 20)) = 0 ]; then
    say ITER_$i "linkok=$linkok" "rxp=$rxp" "txp=$txp"
  fi
done
kill $pingloop 2>/dev/null
say SURVIVED iters=$i rxp=$rxp txp=$txp
$BB poweroff -f
while :; do $BB sleep 60; done
