# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Etienne Cimon
#
# Active-loop supervisor-timer injection probe: program the CLINT machine timer, take the
# M-mode timer interrupt, set mip.STIP as OpenSBI does on behalf of S-mode,
# and require the supervisor timer interrupt at the S-mode vector. This closes
# the gap between the bare M-mode CLINT probe and Linux's SBI timer path.

  .equ CLINT_MTIME,    0x0200bff8
  .equ CLINT_MTIMECMP, 0x02004000
  .equ DELTA,          512

  .option norvc
  .section .text.init
  .globl _start
_start:
  csrr t0, mhartid
  bnez t0, park

  la   t1, mtrap_entry
  csrw mtvec, t1
  la   t1, strap_entry
  csrw stvec, t1

  li   t1, (1 << 5)           # delegate supervisor timer interrupts
  csrs mideleg, t1

  li   t1, (1 << 7)           # MTIE
  csrs mie, t1

  li   t1, CLINT_MTIME
  ld   t2, 0(t1)
  addi t2, t2, DELTA
  li   t1, CLINT_MTIMECMP
  sd   t2, 0(t1)

  # PMP entry 0: NAPOT whole address space RWX for S/U.
  li   t0, -1
  csrw pmpaddr0, t0
  li   t0, 0x1f
  csrw pmpcfg0, t0

  la   t1, smode_main
  csrw mepc, t1
  csrr t1, mstatus
  li   t2, 0x1800             # MPP mask
  not  t2, t2
  and  t1, t1, t2
  li   t2, 0x0800             # MPP=S
  or   t1, t1, t2
  csrw mstatus, t1
  csrsi mstatus, 8            # MIE, matching the OpenSBI timer-handler model
  mret

smode_main:
  li   t1, (1 << 5)           # STIE
  csrs sie, t1
  csrsi sstatus, 2            # SIE
1:
  nop
  j 1b

.align 2
mtrap_entry:
  csrr s0, mcause
  li   s1, 0x8000000000000007 # interrupt + machine timer
  bne  s0, s1, bad_mcause
  li   t1, CLINT_MTIMECMP
  li   t2, -1
  sd   t2, 0(t1)              # disarm machine timer
  li   t1, (1 << 5)           # inject STIP for the S-mode returnee
  csrs mip, t1
  mret

.align 2
strap_entry:
  csrr s2, scause
  li   s3, 0x8000000000000005 # interrupt + supervisor timer
  bne  s2, s3, bad_scause
  li   a0, 1
  la   t0, tohost
  sw   a0, 0(t0)
  fence rw, rw
2: j 2b

bad_mcause:
  slli a0, s0, 8
  ori  a0, a0, 3
  la   t0, tohost
  sw   a0, 0(t0)
3: j 3b

bad_scause:
  slli a0, s2, 8
  ori  a0, a0, 5
  la   t0, tohost
  sw   a0, 0(t0)
4: j 4b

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
