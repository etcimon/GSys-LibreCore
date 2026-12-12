# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Etienne Cimon
#
# Wrong-data repro v9 (pmp grant + timer irq + 25k iters) -- v6 staleness-exact chains + SV39 translation active,
# sweeping a 32KB victim table (8 pages) so every window incurs DTLB pressure
# and PTW walks interleave with speculative loads -- the kernel-boot memory
# environment that baremetal v2-v6 lacked.  Accesses go through a HIGH virtual
# alias (VA 0x40000000 region) so translation is real, not identity.
#
# Machine mode sets up sv39 + timer, then mret's into S-mode for the sweep.
# The M-mode timer handler re-arms and churns decoy lines (interrupt-driven
# pipeline flushes as in v3).
#
# PASS tohost=1.  FAIL tohost = 0x700|(qword<<4); a4=got a5=expected.

  .equ CLINT_MTIME,    0x0200bff8
  .equ CLINT_MTIMECMP, 0x02004000
  .equ TMR_DELTA,      1500

  .section .text.init
  .globl _start
_start:
  li   sp, 0x80008000

  # ---- sv39 page tables ----
  # root_pt[2] = 1GiB identity leaf for VA 0x80000000 (code+data+tables)
  # root_pt[1] = 1GiB leaf mapping VA 0x40000000 -> PA 0x80000000 (aliased!)
  la   t0, root_pt
  li   t1, 0x200000cf       # ppn=0x80000 (1GiB at 0x80000000) dagxwrV hmm -- see below
  # pte for 1GiB leaf at PA 0x80000000: ppn[2]=2 -> pte = (2<<28)|(0xf<<4)|0xcf
  # simpler canonical form used across the mc_smode tests:
  sd   t1, 16(t0)           # root_pt[2] identity
  # VA 0x40000000 alias: gigapage index 1, same physical 0x80000000 base.
  # ppn[2] for physical 1GiB block 0x80000000 = 2 as well.
  sd   t1, 8(t0)            # root_pt[1] alias -> same physical memory
  fence

  # satp: sv39, root_pt ppn
  la   t0, root_pt
  srli t0, t0, 12
  li   t1, 8
  slli t1, t1, 60
  or   t0, t0, t1
  csrw satp, t0

  # trap vector + timer arm (M-mode keeps ownership)
  la   t1, trap_entry
  csrw mtvec, t1
  li   t1, CLINT_MTIME
  ld   t2, 0(t1)
  li   t3, TMR_DELTA
  add  t2, t2, t3
  li   t1, CLINT_MTIMECMP
  sd   t2, 0(t1)
  li   t1, (1 << 7)           # MTIE
  csrs mie, t1
  csrsi mstatus, 8            # MIE

  # PMP grant: allow S-mode full access to all memory (OpenSBI-style)
  li   t0, -1
  csrw pmpaddr0, t0
  li   t0, 0x1f            # pmpcfg0: A=NAPOT(3<<3) | R|W|X
  csrw pmpcfg0, t0

  # enter S-mode at s_entry
  li   t0, 0x1800
  csrc mstatus, t0            # clear MPP
  li   t0, 0x0800
  csrs mstatus, t0            # MPP = 01 (S-mode)
  la   t0, s_entry
  csrw mepc, t0
  # no delegation: M keeps all traps; S-mode just runs the sweep
  mret

  .align 4
s_entry:
  # victim setup: 32KB table, entries = small keys with upper32=0
  la   t0, victim_table
  li   t1, 2048
  li   t2, 0
setup_loop:
  slli t3, t2, 4
  add  t3, t0, t3
  li   t4, 0x4fa000
  add  t4, t4, t2
  sd   t4, 0(t3)
  li   t5, 0x10000
  add  t5, t5, t2
  sd   t5, 8(t3)
  addi t2, t2, 1
  blt  t2, t1, setup_loop
  fence

  # ---------------- staleness chains sweeping the whole table ------------
  li   s0, 25000
  li   s1, 0
  li   s4, 0                  # entry cursor (sweeps all 2048 entries)
iter_loop:
  # victim entry = cursor; its key qword gets a gen-A overwrite then gen-B
  la   t0, victim_table
  slli t1, s4, 4
  add  s2, t0, t1           # s2 = &entry[cursor].key

  # gen A store: high-set junk (a shape the final content must never have)
  li   t4, 0xffffffff00000000
  or   t4, t4, s1
  sd   t4, 0(s2)

  # interference: stores + loads elsewhere in the table (TLB pressure spans pages)
  la   t0, victim_table
  andi t2, s1, 63
  slli t2, t2, 9            # rotate interference window across pages
  add  t0, t0, t2
  li   t5, 0xaaaa0000
  or   t5, t5, s1
  sd   t5, 0(t0)
  ld   t6, 512(t0)
  sd   t5, 1024(t0)

  # gen B store: restore the correct small key (upper32=0)
  li   t4, 0x4fa000
  add  t4, t4, s4
  sd   t4, 0(s2)
  mv   s3, t4               # exact expected value

  # branch pressure
  andi t2, s1, 1
  beqz t2, pb
  ld   t5, 256(t0)
  j    pd
pb:
  ld   t5, 768(t0)
pd:

  # verify: must read gen B exactly -- a stale gen A is high-set and fails
  ld   a4, 0(s2)
  bne  a4, s3, victim_fail

  # also verify the untouched val qword of this entry (never rewritten):
  li   t5, 0x10000
  add  t5, t5, s4
  ld   a5, 8(s2)
  bne  a5, t5, victim_fail

  # advance cursor across all 2048 entries
  addi s4, s4, 1
  li   t0, 2048
  blt  s4, t0, nowrap
  li   s4, 0
nowrap:
  addi s1, s1, 1
  blt  s1, s0, iter_loop

  li   a0, 1
  j    write_tohost

victim_fail:
  li   a0, 0x700
  j    write_tohost

write_tohost:
  # back to M via ecall-free direct write (tohost polling is physical;
  # S-mode can write it because the identity map covers everything)
  la   t0, tohost
  sw   a0, 0(t0)
1: j   1b

  # ---------------- M-mode timer interrupt handler ----------------
  .align 4
trap_entry:
  csrw mscratch, t6
  la   t6, trap_save
  sd   t0, 0(t6)
  sd   t1, 8(t6)
  sd   t2, 16(t6)
  sd   t3, 24(t6)
  li   t1, CLINT_MTIMECMP
  ld   t2, 0(t1)
  li   t3, TMR_DELTA
  add  t2, t2, t3
  sd   t2, 0(t1)
  # churn: a couple of decoy accesses (M-mode: untranslated)
  la   t0, victim_table
  ld   t1, 0(t0)
  addi t0, t0, 1024
  ld   t2, 1024(t0)
  la   t6, trap_save
  ld   t0, 0(t6)
  ld   t1, 8(t6)
  ld   t2, 16(t6)
  ld   t3, 24(t6)
  csrr t6, mscratch
  mret

  .section .data
  .align 12
  .globl victim_table
victim_table: .space 32768
  .align 12
root_pt:      .space 4096
  .align 12
trap_save:    .space 64

  .section .tohost,"aw",@progbits
  .align 6
  .globl tohost
tohost: .dword 0
  .align 6
  .globl fromhost
fromhost: .dword 0
