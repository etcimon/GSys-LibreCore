# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Etienne Cimon
#
# CLINT machine-timer liveness probe: program mtimecmp a short interval in
# the future, enable MTIE/MIE and sleep in WFI. The timer interrupt must wake
# hart 0 and reach the M-mode trap vector. A cap-hit means the timer interrupt
# path is dead; a wrong cause fails with a nonzero diagnostic cookie.

  .equ CLINT_MTIME,    0x0200bff8
  .equ CLINT_MTIMECMP, 0x02004000
  .equ DELTA,          64

  .option norvc
  .section .text.init
  .globl _start
_start:
  csrr t0, mhartid
  bnez t0, park

  la   t1, trap_entry
  csrw mtvec, t1

  li   t1, (1 << 7)           # MTIE
  csrs mie, t1
  csrsi mstatus, 8            # MIE

  li   t1, CLINT_MTIME
  ld   t2, 0(t1)
  addi t2, t2, DELTA
  li   t1, CLINT_MTIMECMP
  sd   t2, 0(t1)

1:
  wfi
  j 1b

trap_entry:
  csrr s0, mcause
  li   s1, 0x8000000000000007 # interrupt + machine timer
  bne  s0, s1, bad_cause
  li   t1, CLINT_MTIMECMP
  li   t2, -1
  sd   t2, 0(t1)              # disarm
  li   a0, 1
  la   t0, tohost
  sw   a0, 0(t0)
  fence rw, rw
2: j 2b

bad_cause:
  slli a0, s0, 8
  ori  a0, a0, 3
  la   t0, tohost
  sw   a0, 0(t0)
3: j 3b

park:
  wfi
  j park

  .section .tohost,"aw",@progbits
  .align 6
  .globl tohost
tohost: .dword 0
  .align 6
  .globl fromhost
fromhost: .dword 0
