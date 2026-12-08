#!/bin/sh
# USB xHCI witness probe init: validate the register contract through
# /dev/mem with the freestanding xhci_probe binary, all output to kmsg
# (printk reliably reaches the polling 8250 console on this testbench).
K=/dev/kmsg
[ -e $K ] || K=/dev/console
echo USBWIT_INIT_ALIVE > $K
# devtmpfs is off in this kernel: create the nodes the probe needs.
busybox mknod /dev/mem c 1 1 2>/dev/null
busybox mknod /dev/null c 1 3 2>/dev/null
busybox chmod 666 /dev/mem 2>/dev/null
# pagemap access for the ring-DMA test needs /proc
busybox mkdir -p /proc 2>/dev/null
busybox mount -t proc proc /proc 2>/dev/null
if [ -x /xhci_probe ]; then
  /xhci_probe > $K 2>&1
  echo USBWIT_PROBE_DONE rc=$? > $K
else
  echo USBWIT_NO_PROBE_BINARY > $K
fi
echo USBWIT_INIT_DONE > $K
# Keep the machine alive; a shell on console for any further inspection.
exec /bin/sh < /dev/console > /dev/console 2>&1
