#!/bin/sh
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
# snapready_init.sh — console-primed OpenWrt initramfs /init for Hyp8
# Verilator `--savable` save/resume checkpoints.
#
# Ordering invariant (`mock_uart.sv`):
#   Linux `serial8250_do_startup` writes `FCR[1] = 1` (`UART_FCR_CLEAR_RCVR`)
#   when `/dev/ttyS0` is first opened, which clears `rx_valid_q` in `mock_uart`.
#   Opening `/dev/ttyS0` on fd 0/1/2 BEFORE printing `G6LC_OPENWRT_READY\n`
#   guarantees `serial8250_do_startup` and `UART_IER_RDI` enablement have
#   completed before `g6lc_snapshot::boundary()` seals `snapshot.bin`, so zero
#   bytes injected via `console.in` (`--line` or `--bun-script`) are dropped on
#   `hyp8_snapshot.py resume`.

export PATH=/bin:/sbin:/usr/bin:/usr/sbin
/bin/busybox mount -t proc proc /proc 2>/dev/null
/bin/busybox mount -t sysfs sys /sys 2>/dev/null
/bin/busybox mount -t devtmpfs dev /dev 2>/dev/null
[ -c /dev/ttyS0 ] || /bin/busybox mknod /dev/ttyS0 c 4 64 2>/dev/null
exec </dev/ttyS0 >/dev/ttyS0 2>&1

echo "<2>G6LC_OPENWRT_READY" > /dev/kmsg 2>/dev/null
printf 'G6LC_OPENWRT_READY\n'
exec /bin/sh -i
