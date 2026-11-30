# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Etienne Cimon
#
# Linux random.c try_to_generate_entropy() trial-loop shape. Count how often
# rdtime changes across 8191 back-to-back samples. The encoded tohost value is
# ((num_different + 1) << 8) | 1; bit 0 makes it a nonzero completion cookie
# while the payload lets the run log derive samples_per_bit exactly as Linux
# does: ceil(8192 / (num_different + 1)). This is an info probe, not a pass/fail
# timer-interrupt test.

  .equ TRIALS, 8191

  .option norvc
  .section .text.init
  .globl _start
_start:
  csrr t6, mhartid
  bnez t6, park

  li   s0, TRIALS
  csrr s1, time             # last sample
  li   s2, 0                # num_different
1:
  csrr t0, time
  beq  t0, s1, 2f
  addi s2, s2, 1
2:
  mv   s1, t0
  addi s0, s0, -1
  bnez s0, 1b

  addi s2, s2, 1            # Linux uses num_different + 1
  slli a0, s2, 8
  ori  a0, a0, 1
  la   t0, tohost
  sw   a0, 0(t0)
  fence rw, rw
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
