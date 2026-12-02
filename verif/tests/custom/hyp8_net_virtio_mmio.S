# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Etienne Cimon
# System-level virtio-mmio network aperture smoke test.
# Pass: tohost=1. Failure codes identify the first mismatched register.
.option norvc
.section .text.init
.globl _start
_start:
  li    t0, 0x30008000
  lw    t1, 0(t0)          # MagicValue
  li    t2, 0x74726976
  bne   t1, t2, fail_magic
  lw    t1, 4(t0)          # version: modern virtio-mmio
  li    t2, 2
  bne   t1, t2, fail_version
  lw    t1, 8(t0)          # device ID: network card
  li    t2, 1
  bne   t1, t2, fail_device
  li    t1, 1
  sw    t1, 0x70(t0)       # ACKNOWLEDGE
  lw    t2, 0x70(t0)
  bne   t1, t2, fail_status
  li    t1, 3
  sw    t1, 0x70(t0)       # ACKNOWLEDGE|DRIVER
  lw    t2, 0x70(t0)
  bne   t1, t2, fail_status
pass:
  li    t0, 1
  la    t1, tohost
  sw    t0, 0(t1)
  j     done
fail_magic:
  li    t0, 2
  j fail
fail_version:
  li    t0, 3
  j fail
fail_device:
  li    t0, 4
  j fail
fail_status:
  li    t0, 5
fail:
  la    t1, tohost
  sw    t0, 0(t1)
done:
  j done
.section .tohost,"aw",@progbits
.align 6
.globl tohost
tohost: .dword 0
.align 6
.globl fromhost
fromhost: .dword 0
