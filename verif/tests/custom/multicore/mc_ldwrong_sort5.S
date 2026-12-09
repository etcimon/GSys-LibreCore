# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Etienne Cimon
#
# Wrong-data load repro v5 -- the jump-label-sort access shape (rng4 trace
# lines 14437401-14443123): rotating MUTATING stores to qwords of one shared
# cache line interleaved with loads of the same line, under branch pressure.
# Values alternate small (upper32=0) and high-bits-set (upper32=0xffffffff),
# qindex embedded in bits[2:0], generation parity in bit8.  Any cross-qword
# or alien-data delivery trips the shape/marker checks.
#
# PASS tohost=1.  FAIL tohost = 0x500 | (qword_index << 4).

  .section .text.init
  .globl _start
_start:
  li   sp, 0x80008000

  la   t0, line0
  li   t1, 8
  li   t2, 0
init_loop:
  slli t3, t2, 3
  add  t3, t0, t3
  li   t4, 0x10000
  add  t4, t4, t2
  sd   t4, 0(t3)
  addi t2, t2, 1
  blt  t2, t1, init_loop
  fence

  li   s0, 200
  li   s1, 0
iter_loop:
  # --- branch pressure ---
  andi t2, s1, 1
  beqz t2, press_a
  la   t4, line0
  ld   t5, 0(t4)
  xor  t5, t5, s1
  j    press_done
press_a:
  la   t4, line0
  ld   t5, 8(t4)
  xor  t5, t5, s1
press_done:

  la   t0, line0
  # --- phase 1: small-shape store to qword (s1 % 8) ---
  andi t1, s1, 7
  slli t2, t1, 3
  add  t2, t0, t2
  li   t4, 0x10000
  andi t3, s1, 1
  slli t3, t3, 8            # generation parity in bit8
  or   t4, t4, t3
  or   t4, t4, t1           # qindex in bits[2:0]
  sd   t4, 0(t2)

  # --- phase 2: high-shape store to qword (s1+3) % 8 ---
  addi t1, t1, 3
  andi t1, t1, 7
  slli t2, t1, 3
  add  t2, t0, t2
  li   t4, 0xffffffff00000000
  andi t3, s1, 1
  slli t3, t3, 8
  or   t4, t4, t3
  or   t4, t4, t1
  sd   t4, 0(t2)

  # --- phase 3: verify all 8 qwords ---
  li   t1, 0
verify_loop:
  slli t2, t1, 3
  add  t2, t0, t2
  ld   a4, 0(t2)
  srli t3, a4, 32
  beqz t3, chk_marker
  li   t4, 0xffffffff
  bne  t3, t4, victim_fail   # alien upper32: neither 0 nor 0xffffffff
chk_marker:
  andi t4, a4, 7
  bne  t4, t1, victim_fail   # wrong qindex marker: cross-qword contamination
  addi t1, t1, 1
  li   t2, 8
  blt  t1, t2, verify_loop

  addi s1, s1, 1
  blt  s1, s0, iter_loop

  li   a0, 1
  j    write_tohost

victim_fail:
  slli t1, t1, 4
  li   a0, 0x500
  or   a0, a0, t1
  j    write_tohost

write_tohost:
  la   t0, tohost
  sw   a0, 0(t0)
1: j   1b

  .section .data
  .align 6
line0: .space 64

  .section .tohost,"aw",@progbits
  .align 6
  .globl tohost
tohost: .dword 0
  .align 6
  .globl fromhost
fromhost: .dword 0
