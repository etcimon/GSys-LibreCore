// Copyright (c) 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//
// L1-hit throughput + latency probe. The buffer is 256 bytes (L1-resident
// after the first pass). Section 1: independent loads round-robin across
// the buffer — measures hit throughput. Section 2: pointer chase within
// the buffer — measures hit latency (each load depends on the previous).
// tohost: 1 pass, 5 chase mismatch; other harts park.
#ifndef ITER
#define ITER 20000
#endif
  .option norvc
  .section .text.init
  .globl _start
_start:
  csrr t0, mhartid
  la   t1, trap
  csrw mtvec, t1
  bnez t0, park

  // build the chase buffer: buf[i] = &buf[(i+8)%256] as raw words (byte offsets)
  la   s3, buf
  li   t2, 0
  li   t3, 256
init:
  addi t4, t2, 8
  andi t4, t4, 255
  add  t5, s3, t2
  sw   t4, 0(t5)
  addi t2, t2, 8
  blt  t2, t3, init

  // section 1: independent round-robin loads, ITER*8 total
  li   s0, ITER
  li   s1, 0
  la   s3, buf
1:
  andi t2, s1, 255
  add  t5, s3, t2
  lw   t6, 0(t5)
  addi t2, t2, 8
  andi t2, t2, 255
  add  t5, s3, t2
  lw   a1, 0(t5)
  addi t2, t2, 8
  andi t2, t2, 255
  add  t5, s3, t2
  lw   a2, 0(t5)
  addi t2, t2, 8
  andi t2, t2, 255
  add  t5, s3, t2
  lw   a3, 0(t5)
  addi t2, t2, 8
  andi t2, t2, 255
  add  t5, s3, t2
  lw   a4, 0(t5)
  addi t2, t2, 8
  andi t2, t2, 255
  add  t5, s3, t2
  lw   a5, 0(t5)
  addi t2, t2, 8
  andi t2, t2, 255
  add  t5, s3, t2
  lw   a6, 0(t5)
  addi t2, t2, 8
  andi t2, t2, 255
  add  t5, s3, t2
  lw   a7, 0(t5)
  addi s1, s1, 8
  addi s0, s0, -1
  bnez s0, 1b

  // section 2: pointer chase, ITER*8 dependent loads
  li   s0, ITER
  la   s3, buf
  li   t2, 0
2:
  add  t5, s3, t2
  lw   t2, 0(t5)
  add  t5, s3, t2
  lw   t2, 0(t5)
  add  t5, s3, t2
  lw   t2, 0(t5)
  add  t5, s3, t2
  lw   t2, 0(t5)
  add  t5, s3, t2
  lw   t2, 0(t5)
  add  t5, s3, t2
  lw   t2, 0(t5)
  add  t5, s3, t2
  lw   t2, 0(t5)
  add  t5, s3, t2
  lw   t2, 0(t5)
  addi s0, s0, -1
  bnez s0, 2b

  li   a0, 1
  j    done
park:
  wfi
  j    park
done:
  la   t0, tohost
  sw   a0, 0(t0)
  fence rw, rw
  wfi
  j    done
trap:
  csrr a0, mcause
  slli a0, a0, 1
  ori  a0, a0, 1
  addi a0, a0, 32
  j    done
  .section .data
  .align 4
buf:
  .space 256, 0

  .section .tohost,"aw",@progbits
  .align 6
  .globl tohost
tohost: .dword 0
  .globl fromhost
fromhost: .dword 0
