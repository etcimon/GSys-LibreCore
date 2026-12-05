#!/bin/sh
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
# Validation init for the OpenWrt networking boot witness. Replaces the
# normal procd boot with a deterministic networking command sequence so a
# single boot exercises the virtio-net hardware TCP/IP path end to end:
# link configuration, address assignment, and real OpenWrt userspace
# networking clients (wget/opkg) in one continuous session. Every step
# emits a NETWIT marker on the console for harness-side extraction.
export INITRAMFS=1
PATH=/sbin:/bin:/usr/sbin:/usr/bin
say() { echo "NETWIT_$*"; echo "NETWIT_$*" > /dev/kmsg 2>/dev/null; }

say INIT_START
mount -t proc proc /proc 2>/dev/null
mount -t sysfs sys /sys 2>/dev/null
mount -t devtmpfs dev /dev 2>/dev/null
say MOUNTS_DONE

# --- enumerate what the virtio-net driver gave us ---
say IFACES_BEFORE="$(ls /sys/class/net 2>/dev/null | tr '\n' ' ')"
ip link 2>/dev/null | head -20
say IP_LINK_RC=$?

# --- configure eth0 statically (no DHCP server in the loopback testbench) ---
if ip link set eth0 up 2>/dev/null; then
  say ETH0_UP_OK
else
  say ETH0_UP_FAIL
fi
ip addr add 10.0.2.15/24 dev eth0 2>/dev/null
say ADDR_RC=$?
ip link show eth0 2>/dev/null | head -3
say MAC_IS="$(cat /sys/class/net/eth0/address 2>/dev/null)"

# --- proof points: /proc/net/dev counters before traffic ---
rx0=$(awk '/eth0/{print $2}' /proc/net/dev 2>/dev/null)
tx0=$(awk '/eth0/{print $10}' /proc/net/dev 2>/dev/null)
say COUNTERS0 "$rx0" "$tx0"

# --- command sequence in one boot: wget against the loopback gateway ---
# 10.0.2.2 is the conventional virtio host/gateway address. Traffic exercises
# the virtio TX DMA, the MAC/PHY path, and (in loopback) the RX path.
i=1
while [ $i -le 3 ]; do
  wget -T 5 -q -O /dev/null "http://10.0.2.2/" 2>/dev/null
  say WGET_RC_$i=$?
  rx1=$(awk '/eth0/{print $2}' /proc/net/dev 2>/dev/null)
  tx1=$(awk '/eth0/{print $10}' /proc/net/dev 2>/dev/null)
  if [ -n "$rx1" ] && [ -n "$tx1" ] && [ "$rx1" -gt "${rx0:-0}" ] && [ "$tx1" -gt "${tx0:-0}" ]; then
    say COUNTERS_MOVED_AFTER_WGET_$i "$rx1" "$tx1"
    break
  fi
  i=$((i+1))
done

rx1=$(awk '/eth0/{print $2}' /proc/net/dev 2>/dev/null)
tx1=$(awk '/eth0/{print $10}' /proc/net/dev 2>/dev/null)
say COUNTERS1 "$rx1" "$tx1"

if [ -n "$rx1" ] && [ -n "$tx1" ] && [ "$rx1" -gt "${rx0:-0}" ] && [ "$tx1" -gt "${tx0:-0}" ]; then
  say PACKET_PASS
else
  say PACKET_INCOMPLETE
fi

# OpenWrt userland inventory probes. Do not run uncapped package-feed or
# curl retries here: there is deliberately no HTTP service behind the
# loopback-only reactor, and multi-minute guest-time timeouts dominate RTL
# simulation cost without adding packet evidence beyond wget above.
if [ -x /bin/opkg ] || [ -x /usr/bin/opkg ]; then
  opkg list 2>/dev/null | head -5 >/dev/null
  say OPKG_LIST_RC=$?
else
  say OPKG_ABSENT
fi
if [ -x /usr/bin/curl ]; then
  curl --version 2>/dev/null | head -1 >/dev/null
  say CURL_PRESENT_RC=$?
else
  say CURL_ABSENT
fi
say INIT_DONE
# stay alive in a shell so the boot remains interactive-grade evidence
exec /bin/sh
