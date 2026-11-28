// Copyright (c) 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//
// Dependent-ALU-chain latency probe. Loop body: 8 serially-dependent adds
// (each reads the previous one's result) + loop overhead. The per-link
// latency of the wakeup/forwarding loop is directly
//   (total cycles - overhead) / (8 * ITER).
// Compare against mc_aluind (independent adds) for the machine's parallel
// ALU throughput ceiling. tohost: 1 pass; other harts park.
#ifndef ITER
#define ITER 40000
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
  li   s1, 1
  li   s2, 3
1:
  add  s1, s1, s2
  add  s1, s1, s2
  add  s1, s1, s2
  add  s1, s1, s2
  add  s1, s1, s2
  add  s1, s1, s2
  add  s1, s1, s2
  add  s1, s1, s2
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
