# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Etienne Cimon
#
# Wrong-data load repro v2 (v7 read-integrity defect isolation).
# v1 flaw fixed: victim table now 32KB (2048 entries x 16B) -- exceeds L1D,
# so every sweep window is real fill traffic, matching the forensic cold-miss
# conditions.  Rotating 64-entry verify window per iteration.
# Victim upper dwords are architecturally ZERO; any nonzero upper32 is proof
# of misdirected fill/bypass data (lines never written after setup).
#
# PASS tohost=1.  FAIL tohost = 0x300 | ((index & 0x3F) << 4); bad values in
# a4/a5.  Iteration count tuned for the 2M-cycle budget.

  .section .text.init
  .globl _start
_start:
  li   sp, 0x80008000

  # ---------------- setup victim + decoy patterns ----------------
  la   t0, victim_table
  li   t1, 2048
  li   t2, 0
setup_loop:
  slli t3, t2, 4
  add  t3, t0, t3
  li   t4, 0x4fa000
  add  t4, t4, t2
  sd   t4, 0(t3)               # key: 0x00000000004faXXX upper32=0
  li   t5, 0x10000
  add  t5, t5, t2
  sd   t5, 8(t3)               # val: 0x0000000000010XXX upper32=0
  addi t2, t2, 1
  blt  t2, t1, setup_loop

  la   t0, decoy_table
  li   t1, 2048
  li   t2, 0
decoy_loop:
  slli t3, t2, 4
  add  t3, t0, t3
  li   t4, -1
  sd   t4, 0(t3)               # 0xffffffffffffffff
  li   t5, 0xffffffff00000000
  add  t5, t5, t2
  sd   t5, 8(t3)               # high-bits-set forensic shape
  addi t2, t2, 1
  blt  t2, t1, decoy_loop

  fence

  # ---------------- rotating sweep under pressure ----------------
  li   s0, 512                 # iterations
  li   s1, 0                   # iter counter
  li   s3, 0                   # window base (entry index)
iter_loop:
  # --- speculation pressure: data-dependent branch, decoy shadow loads ---
  la   t0, ctrl_word
  ld   t1, 0(t0)
  andi t2, s1, 1
  xor  t3, t1, t2
  beqz t3, spec_path_a
  # path B: rotating decoy window loads (fill pressure + eviction churn)
  la   t4, decoy_table
  slli t5, s3, 4
  add  t4, t4, t5
  ld   t5, 0(t4)
  ld   t6, 512(t4)
  ld   t0, 1024(t4)
  j    spec_done
spec_path_a:
  la   t4, decoy_table
  slli t5, s3, 4
  add  t4, t4, t5
  ld   t5, 1536(t4)
  addi t4, t4, 1024
  ld   t6, 1024(t4)
  ld   t0, 1536(t4)
spec_done:

  # --- store bursts: rotating scratch window (writeback/evict traffic) ---
  la   t0, scratch_buf
  andi t1, s1, 63
  slli t1, t1, 6               # rotate start within scratch
  add  t0, t0, t1
  li   t1, 8
  mv   t2, s1
store_burst:
  sd   t2, 0(t0)
  addi t0, t0, 8
  addi t2, t2, 1
  addi t1, t1, -1
  bnez t1, store_burst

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
  # expected key low32 = 0x4fa000 + (s3 + t2)
  add  t5, s3, t2
  li   t6, 0x4fa000
  add  t6, t6, t5
  bne  a4, t6, victim_fail
  li   t6, 0x10000
  add  t6, t6, t5
  bne  a5, t6, victim_fail
  addi t2, t2, 1
  blt  t2, t1, verify_loop

  # advance window: 64 entries per iter, wrap at 2048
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
  # encode failing window-relative index; a4/a5 hold the bad values
  slli t2, t2, 4
  li   a0, 0x300
  or   a0, a0, t2
  j    write_tohost

write_tohost:
  la   t0, tohost
  sw   a0, 0(t0)
1: j   1b

  .section .data
  .align 12
  .globl victim_table
victim_table: .space 32768
  .align 12
  .globl decoy_table
decoy_table:  .space 32768
  .align 12
ctrl_word:    .dword 1
  .align 12
scratch_buf:  .space 4096

  .section .tohost,"aw",@progbits
  .align 6
  .globl tohost
tohost: .dword 0
  .align 6
  .globl fromhost
fromhost: .dword 0
