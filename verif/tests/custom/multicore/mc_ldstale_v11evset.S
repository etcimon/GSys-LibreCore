# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Etienne Cimon
#
# Wrong-data repro v11 (targeted eviction) -- write-through refill ordering race.
# See generator notes. PASS tohost=1. FAIL tohost=0x700|(qword<<4), a4=got a5=exp.

  .equ TMR_DELTA, 1500

  .section .text.init
  .globl _start
_start:
  li   sp, 0x80008000

  # sv39 identity gigapage
  la   t0, root_pt
  li   t1, 0x200000cf
  sd   t1, 16(t0)
  fence
  la   t0, root_pt
  srli t0, t0, 12
  li   t1, 8
  slli t1, t1, 60
  or   t0, t0, t1
  csrw satp, t0

  # trap vector (data-capture on any unexpected trap)
  la   t1, trap_entry
  csrw mtvec, t1

  # PMP grant
  li   t0, -1
  csrw pmpaddr0, t0
  li   t0, 0x1f
  csrw pmpcfg0, t0

  # enter S-mode
  li   t0, 0x1800
  csrc mstatus, t0
  li   t0, 0x0800
  csrs mstatus, t0
  la   t0, s_entry
  csrw mepc, t0
  mret

  .align 4
s_entry:
  # evictor buffer priming not needed; memory is zeroish, any reads refill.
  li   s0, 20000          # iterations
  li   s1, 0              # iteration counter / gen tag
  li   s4, 0              # victim entry cursor (16 entries, one per line group)

iter_loop:
  # victim = victim_table + (cursor * 64)  -- distinct cache lines
  la   t0, victim_table
  andi t1, s4, 15
  slli t1, t1, 6
  add  s2, t0, t1           # s2 = victim line base

  # 1) gen-A store then fence: establish memory state = genA
  li   t4, 0x4fa000
  add  t4, t4, s1
  sd   t4, 0(s2)
  fence

  # 2) gen-B store: write-through, likely still in flight moments later
  li   t4, 0x10000
  add  t4, t4, s1
  sd   t4, 0(s2)

  # 3) targeted eviction: touch 20 lines at 8KB stride from evictor base,
  #    covering the victim's set under 32KB/4way geometry (set stride 8KB).
  #    the victim line itself sits in victim_table; the evictor region is
  #    offset so its lines alias the same sets.
  la   t0, evictor
  li   t1, 20
  li   t2, 0
ev_loop:
  slli t3, t2, 13           # x 8192 (same-set stride)
  add  t3, t0, t3
  ld   t5, 0(t3)
  addi t2, t2, 1
  blt  t2, t1, ev_loop

  # 4) victim read: refill - must see gen-B
  ld   a4, 0(s2)
  li   a5, 0x10000
  add  a5, a5, s1
  beq  a4, a5, chain_ok

  # mismatch: could be gen-A (stale) or junk -- fail either way
  li   t6, 0x700
  slli t6, t6, 4
  or   t6, t6, s4
  j    fail_t6

chain_ok:
  addi s4, s4, 1
  addi s1, s1, 1
  blt  s1, s0, iter_loop

  li   t6, 1
  j    write_tohost

fail_t6:
  slli t6, t6, 0
write_tohost:
  la   t5, tohost
  sd   t6, 0(t5)
1:  j 1b

  .align 4
trap_entry:
  # unexpected trap: encode mcause in tohost high bits
  csrr t6, mcause
  li   t5, 0xdead0000
  or   t6, t5, t6
  la   t5, tohost
  sd   t6, 0(t5)
1:  j 1b

  .section .data
  .align 12
  .globl victim_table
victim_table: .space 4096
  .align 12
evictor:      .space 163840
  .align 12
root_pt:      .space 4096

  .section .tohost,"aw",@progbits
  .align 6
  .globl tohost
tohost: .dword 0
  .align 6
  .globl fromhost
fromhost: .dword 0
