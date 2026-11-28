// Copyright (c) 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//
// Unrolled independent-ALU throughput probe: 32 independent adds per
// iteration (4x unroll of mc_aluind), one branch per 34 instructions.
// Discriminator: if the throughput cap is branch-resolution serialization,
// the per-instruction rate jumps ~3x vs mc_aluind; if it is width/window
// bound, the rate stays flat. Runs on the existing binary, no rebuild.
#ifndef ITER
#define ITER 5000
#endif
  .option norvc
  .section .text.init
  .globl _start
_start:
  csrr t0, mhartid
  la   t1, trap
  csrw mtvec, t1
  bnez t0, park

  li   s0, ITER
  li   s8, 1
  li   s9, 3
1:
  add  s1, s8, s9
  add  s2, s8, s9
  add  s3, s8, s9
  add  s4, s8, s9
  add  s5, s8, s9
  add  s6, s8, s9
  add  s7, s8, s9
  add  s10, s8, s9
  add  s1, s8, s9
  add  s2, s8, s9
  add  s3, s8, s9
  add  s4, s8, s9
  add  s5, s8, s9
  add  s6, s8, s9
  add  s7, s8, s9
  add  s10, s8, s9
  add  s1, s8, s9
  add  s2, s8, s9
  add  s3, s8, s9
  add  s4, s8, s9
  add  s5, s8, s9
  add  s6, s8, s9
  add  s7, s8, s9
  add  s10, s8, s9
  add  s1, s8, s9
  add  s2, s8, s9
  add  s3, s8, s9
  add  s4, s8, s9
  add  s5, s8, s9
  add  s6, s8, s9
  add  s7, s8, s9
  add  s10, s8, s9
  addi s0, s0, -1
  bnez s0, 1b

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

  .section .tohost,"aw",@progbits
  .align 6
  .globl tohost
tohost: .dword 0
  .globl fromhost
fromhost: .dword 0
