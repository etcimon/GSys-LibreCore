// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Etienne Cimon
// Measure core cycles per time-CSR tick. Tohost encodes (delta << 8) | 1.
  .option norvc
  .section .text.init
  .globl _start
_start:
  csrr t6, mhartid
  bnez t6, park
  csrr s1, time
1:
  csrr t0, time
  beq  t0, s1, 1b
  mv   s1, t0
  csrr s2, cycle
  addi s4, s1, 64
2:
  csrr t0, time
  bltu t0, s4, 2b
  csrr s3, cycle
  sub  a0, s3, s2
  srli a0, a0, 6
  slli a0, a0, 8
  ori  a0, a0, 1
  la   t0, tohost
  sw   a0, 0(t0)
  fence rw,rw
3: j 3b
park:
  wfi
  j park
  .section .tohost,"aw",@progbits
  .align 6
  .globl tohost
tohost: .dword 0
