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
say() {
  # /dev/kmsg is the reliable witness channel on this testbench: printk uses
  # the polling 8250 console path, while user-space tty writes depend on TX
  # interrupts that the mock UART does not raise. Do not echo markers to the
  # console first; a blocked tty write would prevent the kmsg record. The
  # explicit <2> prefix is required because witness boots use loglevel=3;
  # unprefixed kmsg writes receive the default priority and are suppressed.
  echo "<2>NETWIT_$*" > /dev/kmsg 2>/dev/null
}

say INIT_START
mount -t proc proc /proc 2>/dev/null
mount -t sysfs sys /sys 2>/dev/null
mount -t devtmpfs dev /dev 2>/dev/null
say MOUNTS_DONE

# --- enumerate what the virtio-net driver gave us ---
say IFACES_BEFORE="$(ls /sys/class/net 2>/dev/null | awk 'BEGIN{ORS=" "} {print}' 2>/dev/null)"
ip link >/dev/null 2>/dev/null
say IP_LINK_RC=$?

# The witness boot runs at a reduced kernel console loglevel so hundreds of
# informational driver lines do not dominate RTL simulation time. The dmesg
# replay pipeline costs ~0.7 guest-seconds (~70M RTL cycles at witness clock
# rates) in fork/exec/page-fault work and never produced a matching line in
# practice, so it is opt-in: a builder that wants boot-log evidence places
# /etc/netwit_dmesg_evidence in the initramfs. Default off keeps the witness
# sequence focused on the verdict-bearing steps.
if [ -e /etc/netwit_dmesg_evidence ]; then
  say DMESG_EVIDENCE_BEGIN
  dmesg 2>/dev/null | awk '/virtio|initramfs|reserved mem|Freeing initrd/ {print}' 2>/dev/null | head -40 2>/dev/null | while IFS= read -r line; do
    echo "<2>NETWIT_DMESG $line" > /dev/kmsg 2>/dev/null
  done
  say DMESG_EVIDENCE_END
fi

# --- configure eth0 statically (no DHCP server in the loopback testbench) ---
if ip link set eth0 up 2>/dev/null; then
  say ETH0_UP_OK
else
  say ETH0_UP_FAIL
fi
ip addr add 10.0.2.15/24 dev eth0 2>/dev/null
say ADDR_RC=$?
ip link show eth0 >/dev/null 2>/dev/null
say MAC_IS="$(cat /sys/class/net/eth0/address 2>/dev/null)"

# hyp8 currently instantiates one virtio-net port at the 1G class. The
# virtio-net driver exposes the hardware config-space speed through ethtool,
# mirrored by the netdev sysfs speed file once the interface is up.
EXPECT_SPEED=1000
link_carrier=$(cat /sys/class/net/eth0/carrier 2>/dev/null)
link_state=$(cat /sys/class/net/eth0/operstate 2>/dev/null)
link_speed=$(cat /sys/class/net/eth0/speed 2>/dev/null)
# duplex is the second half of the SPEED_DUPLEX contract: the virtio config
# space exposes both fields when bit 63 is negotiated. MTU validates the
# config-space mtu field exposure (VIRTIO_NET_F_MTU was already in the
# feature word). Both are cheap sysfs reads that complete the link-attriute
# coverage.
link_duplex=$(cat /sys/class/net/eth0/duplex 2>/dev/null)
link_mtu=$(cat /sys/class/net/eth0/mtu 2>/dev/null)
say LINK_STATUS "carrier=$link_carrier" "state=$link_state" "speed=$link_speed"
say LINK_ATTRS "duplex=$link_duplex" "mtu=$link_mtu"
if [ "$link_carrier" = 1 ] && [ "$link_speed" = "$EXPECT_SPEED" ]; then
  say LINK_PASS
else
  say LINK_INCOMPLETE
fi
if [ "$link_duplex" = full ] && [ "$link_mtu" = 1500 ]; then
  say LINK_ATTRS_PASS
else
  say LINK_ATTRS_INCOMPLETE
fi

# --- proof points: /proc/net/dev packet/byte counters before traffic ---
rxb0=$(awk '/eth0/{print $2}' /proc/net/dev 2>/dev/null)
rxp0=$(awk '/eth0/{print $3}' /proc/net/dev 2>/dev/null)
txb0=$(awk '/eth0/{print $10}' /proc/net/dev 2>/dev/null)
txp0=$(awk '/eth0/{print $11}' /proc/net/dev 2>/dev/null)
say COUNTERS0 "rxb=$rxb0" "rxp=$rxp0" "txb=$txb0" "txp=$txp0"

# --- command sequence in one boot: wget against the loopback gateway ---
# 10.0.2.2 is the conventional virtio host/gateway address. Traffic exercises
# the virtio TX DMA, the MAC/PHY path, and (in loopback) the RX path.
i=1
while [ $i -le 3 ]; do
  # The loopback reactor deliberately has no host HTTP service. A foreground
  # wget would spend its full guest timeout waiting for ARP/TCP even though
  # the looped-back traffic has already proven TX/RX. Run it briefly in the
  # background, then stop it; the RC is diagnostic only, never the verdict.
  # one near-MTU ping per round broadens frame-size coverage through the
  # TX/RX DMA path before the wget probe: 1400-byte payload plus headers
  # stays inside the 1500 MTU while exercising multi-descriptor frames.
  ping -c 1 -W 1 -s 1400 10.0.2.2 >/dev/null 2>&1
  wget -T 5 -q -O /dev/null "http://10.0.2.2/" 2>/dev/null &
  wget_pid=$!
  /bin/busybox sleep 0.2 2>/dev/null
  if kill -0 "$wget_pid" 2>/dev/null; then
    kill "$wget_pid" 2>/dev/null
  fi
  wait "$wget_pid" 2>/dev/null
  say WGET_RC_$i=$?
  rxb1=$(awk '/eth0/{print $2}' /proc/net/dev 2>/dev/null)
  rxp1=$(awk '/eth0/{print $3}' /proc/net/dev 2>/dev/null)
  txb1=$(awk '/eth0/{print $10}' /proc/net/dev 2>/dev/null)
  txp1=$(awk '/eth0/{print $11}' /proc/net/dev 2>/dev/null)
  if [ -n "$rxp1" ] && [ -n "$txp1" ] && [ "$rxp1" -gt "${rxp0:-0}" ] && [ "$txp1" -gt "${txp0:-0}" ]; then
    say COUNTERS_MOVED_AFTER_WGET_$i "rxb=$rxb1" "rxp=$rxp1" "txb=$txb1" "txp=$txp1"
    break
  fi
  i=$((i+1))
done

rxb1=$(awk '/eth0/{print $2}' /proc/net/dev 2>/dev/null)
rxp1=$(awk '/eth0/{print $3}' /proc/net/dev 2>/dev/null)
txb1=$(awk '/eth0/{print $10}' /proc/net/dev 2>/dev/null)
txp1=$(awk '/eth0/{print $11}' /proc/net/dev 2>/dev/null)
say COUNTERS1 "rxb=$rxb1" "rxp=$rxp1" "txb=$txb1" "txp=$txp1"

if [ -n "$rxp1" ] && [ -n "$txp1" ] && [ "$rxp1" -gt "${rxp0:-0}" ] && [ "$txp1" -gt "${txp0:-0}" ]; then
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
