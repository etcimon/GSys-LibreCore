# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Etienne Cimon
#
# Wrong-data load repro v4 -- v3 + same-value victim-line store pressure.
# (v3 lineage: v2 + machine-timer interrupt churn + indirect-
# branch mispredict pressure.  The interrupt storm mirrors the kernel boot
# environment (handle_irq_desc-dominated fault bursts in the rng5b ingest):
# every trap flushes the pipeline and reopens speculation windows mid-sweep.
# Victim-table upper dwords are architecturally ZERO: any nonzero upper32 in
# a verify load is proof of misdirected fill/bypass data.
#
# PASS tohost=1.  FAIL tohost = 0x300 | ((index & 0x3F) << 4).

  .equ CLINT_MTIME,    0x0200bff8
  .equ CLINT_MTIMECMP, 0x02004000
  .equ TMR_DELTA,      800

  .section .text.init
  .globl _start
_start:
  li   sp, 0x80008000

  # trap vector + timer arm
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

  # ---------------- setup victim + decoy patterns ----------------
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

  la   t0, decoy_table
  li   t1, 2048
  li   t2, 0
decoy_loop:
  slli t3, t2, 4
  add  t3, t0, t3
  li   t4, -1
  sd   t4, 0(t3)
  li   t5, 0xffffffff00000000
  add  t5, t5, t2
  sd   t5, 8(t3)
  addi t2, t2, 1
  blt  t2, t1, decoy_loop

  fence

  # ---------------- rotating sweep under pressure ----------------
  li   s0, 512
  li   s1, 0
  li   s3, 0                   # window base
  li   s5, 0                   # jalr target selector
iter_loop:
  # --- indirect-branch mispredict pressure: jalr through alternating targets
  la   t0, target_a
  la   t1, target_b
  andi t2, s1, 1
  beqz t2, use_b
  mv   t1, t0
use_b:
  jalr ra, 0(t1)              # BTB trains on one target, alternating breaks it
  j    spec_done
target_a:
  la   t4, decoy_table
  slli t5, s3, 4
  add  t4, t4, t5
  ld   t5, 0(t4)
  ld   t6, 512(t4)
  ret
target_b:
  la   t4, decoy_table
  slli t5, s3, 4
  add  t4, t4, t5
  ld   t5, 1024(t4)
  ld   t6, 1536(t4)
  ret
spec_done:

  # --- store bursts ---
  la   t0, scratch_buf
  andi t1, s1, 63
  slli t1, t1, 6
  add  t0, t0, t1
  li   t1, 8
  mv   t2, s1
store_burst:
  sd   t2, 0(t0)
  addi t0, t0, 8
  addi t2, t2, 1
  addi t1, t1, -1
  bnez t1, store_burst

  # --- same-value store sweep: 16 entries at the verify-window leading edge.
  #     Architectural content unchanged; stores exercise the bypass/forward
  #     machinery on exactly the lines the verify loads then read ---
  la   t0, victim_table
  slli t1, s3, 4
  add  t0, t0, t1
  li   t1, 16
  li   t2, 0
svstore_loop:
  slli t3, t2, 4
  add  t3, t0, t3
  add  t5, s3, t2
  li   t6, 0x4fa000
  add  t6, t6, t5
  sd   t6, 0(t3)
  li   t6, 0x10000
  add  t6, t6, t5
  sd   t6, 8(t3)
  addi t2, t2, 1
  blt  t2, t1, svstore_loop

  # --- victim verify window: 64 entries at rotating base ---
  la   t0, victim_table
  slli t1, s3, 4
  add  t0, t0, t1
  li   t1, 64
  li   t2, 0
verify_loop:
  slli t3, t2, 4
  add  t3, t0, t3
  ld   a4, 0(t3)
  ld   a5, 8(t3)
  srli t4, a4, 32
  bnez t4, victim_fail
  srli t4, a5, 32
  bnez t4, victim_fail
  add  t5, s3, t2
  li   t6, 0x4fa000
  add  t6, t6, t5
  bne  a4, t6, victim_fail
  li   t6, 0x10000
  add  t6, t6, t5
  bne  a5, t6, victim_fail
  addi t2, t2, 1
  blt  t2, t1, verify_loop

  addi s3, s3, 64
  li   t0, 2048
  blt  s3, t0, nowrap
  li   s3, 0
nowrap:
  addi s1, s1, 1
  blt  s1, s0, iter_loop

  li   a0, 1
  j    write_tohost

victim_fail:
  slli t2, t2, 4
  li   a0, 0x300
  or   a0, a0, t2
  j    write_tohost

  # ---------------- timer interrupt handler ----------------
  # save/restore only what we use; re-arm next timer; small memory churn.
  .align 4
trap_entry:
  csrw mscratch, t6           # preserve t6 itself
  la   t6, trap_save
  sd   t0, 0(t6)
  sd   t1, 8(t6)
  sd   t2, 16(t6)
  sd   t3, 24(t6)
  # re-arm: mtimecmp += TMR_DELTA (monotonic, no mtime read needed)
  li   t1, CLINT_MTIMECMP
  ld   t2, 0(t1)
  li   t3, TMR_DELTA
  add  t2, t2, t3
  sd   t2, 0(t1)
  # churn: a few decoy lines in the flush-recovery shadow
  la   t0, decoy_table
  ld   t1, 0(t0)
  addi t0, t0, 1024
  ld   t2, 1024(t0)
  la   t6, trap_save
  ld   t0, 0(t6)
  ld   t1, 8(t6)
  ld   t2, 16(t6)
  ld   t3, 24(t6)
  csrr t6, mscratch           # recover original t6
  mret

write_tohost:
  la   t0, tohost
  sw   a0, 0(t0)
  # disarm timer so the verdict write is the end
  li   t1, CLINT_MTIMECMP
  li   t2, -1
  sd   t2, 0(t1)
1: j   1b

  .section .data
  .align 12
  .globl victim_table
victim_table: .space 32768
  .align 12
  .globl decoy_table
decoy_table:  .space 32768
  .align 12
trap_save:    .space 64
  .align 12
scratch_buf:  .space 4096

  .section .tohost,"aw",@progbits
  .align 6
  .globl tohost
tohost: .dword 0
  .align 6
  .globl fromhost
fromhost: .dword 0
