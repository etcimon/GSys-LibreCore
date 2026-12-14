#!/bin/sh
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
# netvalidate_init.sh — initramfs init for the bun-in-guest validation witness.
# Boots the probe kernel, configures every virtio-net interface on its own
# isolated /24 subnet with self-MAC static ARP (preventing Linux cross-port
# routing collapse and PACKET_OTHERHOST drops in loopback topologies), then
# executes the TypeScript validation suite under riscv64 bun.
#
# Expected initramfs layout:
#   /usr/bin/bun                      riscv64-musl bun binary
#   /etc/netvalidate/netvalidate.ts   the validation suite
#   /etc/netvalidate/speeds.json      per-iface expected-speed table (optional)
#   /etc/netvalidate/expect_ports     expected virtio-net port count (optional)

export PATH=/bin:/sbin:/usr/bin

mount -t proc proc /proc 2>/dev/null
mount -t sysfs sys /sys 2>/dev/null
mount -t devtmpfs dev /dev 2>/dev/null

echo "<2>NETVAL_INIT_START" > /dev/kmsg

expect_ports=1
[ -f /etc/netvalidate/expect_ports ] && expect_ports=$(cat /etc/netvalidate/expect_ports | tr -dc '0-9')
[ -z "$expect_ports" ] && expect_ports=1

# wait for all expected virtio-net interfaces to finish probing
tries=0
while [ $tries -lt 200 ]; do
  n=$(ls /sys/class/net 2>/dev/null | grep -v '^lo$' | wc -l)
  [ "$n" -ge "$expect_ports" ] && break
  tries=$((tries+1))
  sleep 1
done

ifaces=$(ls /sys/class/net 2>/dev/null | grep -v '^lo$' | sort)
echo "<2>NETVAL_IFACES=$(echo $ifaces | tr ' ' ',') n=$(echo $ifaces | wc -w) expect=$expect_ports" > /dev/kmsg

# Bring up loopback and each virtio-net port on its own isolated /24 subnet:
#   eth<idx> -> 10.10.<idx>.10/24, static ARP peer 10.10.<idx>.2 -> own MAC.
# Distinct subnets guarantee Linux routes traffic strictly out each targeted
# port; own-MAC ARP guarantees self-loopback frames are accepted as local unicast.
ip link set lo up 2>/dev/null || ifconfig lo 127.0.0.1 up 2>/dev/null
mkdir -p /etc/netvalidate
printf '{' > /etc/netvalidate/ifaces.json
idx=0
sep=""
for iface in $ifaces; do
  ipaddr="10.10.$idx.10"
  peer="10.10.$idx.2"
  mac=$(cat "/sys/class/net/$iface/address" 2>/dev/null | tr -d '\n')
  [ -z "$mac" ] && mac="02:00:00:00:00:01"
  ifconfig "$iface" "$ipaddr" netmask 255.255.255.0 up 2>/dev/null || {
    ip addr add "$ipaddr/24" dev "$iface" 2>/dev/null
    ip link set "$iface" up 2>/dev/null
  }
  ip neigh replace "$peer" lladdr "$mac" dev "$iface" nud permanent 2>/dev/null || \
    arp -i "$iface" -s "$peer" "$mac" 2>/dev/null
  echo "<2>NETVAL_IFUP_$iface=$ipaddr peer=$peer mac=$mac" > /dev/kmsg
  printf '%s"%s":{"idx":%d,"ip":"%s","peer":"%s","mac":"%s"}' \
    "$sep" "$iface" "$idx" "$ipaddr" "$peer" "$mac" >> /etc/netvalidate/ifaces.json
  sep=","
  idx=$((idx+1))
done
printf '}\n' >> /etc/netvalidate/ifaces.json
echo "<2>NETVAL_ARP_PRIMED ports=$idx" > /dev/kmsg

if [ ! -x /usr/bin/bun ]; then
  echo "<2>NETVAL_END pass=0 fail=1 error=no_bun_binary" > /dev/kmsg
  exec /bin/sh
fi

# short settle for link state, then run the suite
sleep 1
/usr/bin/bun /etc/netvalidate/netvalidate.ts
rc=$?
echo "<2>NETVAL_RUN_RC=$rc" > /dev/kmsg

# Broad peripheral sweep (PCIe/USB/CAN/MMC/GPIO/I2C/SPI/WDT/TTY/HWM + net
# presence). Runs under the same riscv64 bun runtime; subsystems absent from
# the device tree report SKIP rather than FAIL. Optional: absent file -> skip.
if [ -f /etc/netvalidate/periphcheck.ts ]; then
  /usr/bin/bun /etc/netvalidate/periphcheck.ts
  prc=$?
  echo "<2>PERIPH_RUN_RC=$prc" > /dev/kmsg
fi

echo "<2>G6LC_OPENWRT_READY" > /dev/kmsg
printf 'G6LC_OPENWRT_READY\n'

exec /bin/sh
