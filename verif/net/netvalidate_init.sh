#!/bin/sh
# netvalidate_init.sh — initramfs init for the bun-in-guest validation witness.
# Boots the probe kernel, brings up every virtio-net interface, then executes
# the TypeScript validation suite under the riscv64 bun interpreter. Verdict
# markers (NETVAL_*) are written to /dev/kmsg by the suite itself.
#
# Expected initramfs layout:
#   /usr/bin/bun                      static riscv64-musl bun binary
#   /etc/netvalidate/netvalidate.ts   the validation suite
#   /etc/netvalidate/speeds.json      per-iface expected-speed table (optional)
#   /etc/netvalidate/gateway          traffic target address (optional)

export PATH=/bin:/sbin:/usr/bin

mount -t proc proc /proc 2>/dev/null
mount -t sysfs sys /sys 2>/dev/null
mount -t devtmpfs dev /dev 2>/dev/null

echo "<2>NETVAL_INIT_START" > /dev/kmsg

# wait for virtio-net interfaces to appear (probe completes asynchronously)
tries=0
while [ $tries -lt 200 ]; do
  n=$(ls /sys/class/net 2>/dev/null | grep -v '^lo$' | wc -l)
  [ "$n" -gt 0 ] && break
  tries=$((tries+1))
  sleep 1
done

ifaces=$(ls /sys/class/net 2>/dev/null | grep -v '^lo$')
echo "<2>NETVAL_IFACES=$(echo $ifaces | tr ' ' ',') n=$(echo $ifaces | wc -w)" > /dev/kmsg

# bring every interface up with a static per-port address in 10.0.2.0/24
i=15
for iface in $ifaces; do
  ifconfig $iface 10.0.2.$i/24 up 2>/dev/null || ip addr add 10.0.2.$i/24 dev $iface 2>/dev/null
  ip link set $iface up 2>/dev/null
  echo "<2>NETVAL_IFUP_$iface=10.0.2.$i" > /dev/kmsg
  i=$((i+1))
done

if [ ! -x /usr/bin/bun ]; then
  echo "<2>NETVAL_END pass=0 fail=1 error=no_bun_binary" > /dev/kmsg
  exec /bin/sh
fi

# static ARP for the validation traffic target: UDP test frames egress
# immediately without waiting for a peer that may not exist. In loopback
# topologies the frames return as RX regardless of destination MAC.
for iface in $ifaces; do
  ip neigh add 10.0.2.2 lladdr 02:00:00:00:00:02 dev $iface nud permanent 2>/dev/null ||     arp -i $iface -s 10.0.2.2 02:00:00:00:00:02 2>/dev/null
done
echo "<2>NETVAL_ARP_PRIMED" > /dev/kmsg

# traffic target for the suite: gateway file overrides, default 10.0.2.2
[ -f /etc/netvalidate/gateway ] || echo 10.0.2.2 > /etc/netvalidate/gateway

# small settle for link negotiation, then run the suite
sleep 2
/usr/bin/bun /etc/netvalidate/netvalidate.ts
rc=$?
echo "<2>NETVAL_RUN_RC=$rc" > /dev/kmsg

# keep the shell alive for interactive debugging; the harness reads markers
# from the UART stream regardless of what happens after this point.
exec /bin/sh
