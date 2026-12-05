# SPDX-License-Identifier: MIT
# Measurement-only dependent-branch/ALU loop cost probe. Nonzero tohost is data.
  .option norvc
  .section .text.init
  .globl _start
_start:
  csrr t0, mhartid
  bnez t0, park

.macro MEASURE nsep, dst
  rdcycle s0
  li   t2, 1000
1:
  addi t2, t2, -1
  .rept \nsep
  nop
  .endr
  bnez t2, 1b
  rdcycle s1
  sub  s1, s1, s0
  li   t0, 1000
  divu \dst, s1, t0
.endm

  MEASURE 0, s3
  MEASURE 4, s4
  MEASURE 8, s5

  slli s4, s4, 10
  slli s5, s5, 20
  or   a0, s3, s4
  or   a0, a0, s5
  slli a0, a0, 1
  ori  a0, a0, 1
  la   t0, tohost
  sw   a0, 0(t0)
2: j 2b

park:
  wfi
  j park

  .section .tohost,"aw",@progbits
  .align 6
  .globl tohost
tohost: .dword 0
