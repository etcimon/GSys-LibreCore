// Copyright (c) 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//
// Two-hart flat-stream probe: identical 200-add loop executed on hart 0 AND
// hart 1 simultaneously (same core, SMT shared backend). Discriminator:
// combined rate ~2x single-hart (1.3 instr/cy) => the streaming cap is
// PER-HART (supply or per-hart serialization; backend has slack). Combined
// rate ~flat (0.65) => a SHARED resource saturates — the cap is downstream
// backend machinery. Runs on the existing binary, no rebuild.
#ifndef ITER
#define ITER 1000
#endif
  .option norvc
  .section .text.init
  .globl _start
_start:
  csrr t0, mhartid
  la   t1, trap
  csrw mtvec, t1
  // harts 0 and 1 (same core) both run; everything else parks
  li   t2, 1
  bgtu t0, t2, park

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
  add  s11, s8, s9
  add  t2, s8, s9
  add  t3, s8, s9
  add  t4, s8, s9
  add  t5, s8, s9
  add  t6, s8, s9
  add  a1, s8, s9
  add  a2, s8, s9
  add  a3, s8, s9
  add  a4, s8, s9
  add  a5, s8, s9
  add  a6, s8, s9
  add  s1, s8, s9
  add  s2, s8, s9
  add  s3, s8, s9
  add  s4, s8, s9
  add  s5, s8, s9
  add  s6, s8, s9
  add  s7, s8, s9
  add  s10, s8, s9
  add  s11, s8, s9
  add  t2, s8, s9
  add  t3, s8, s9
  add  t4, s8, s9
  add  t5, s8, s9
  add  t6, s8, s9
  add  a1, s8, s9
  add  a2, s8, s9
  add  a3, s8, s9
  add  a4, s8, s9
  add  a5, s8, s9
  add  a6, s8, s9
  add  s1, s8, s9
  add  s2, s8, s9
  add  s3, s8, s9
  add  s4, s8, s9
  add  s5, s8, s9
  add  s6, s8, s9
  add  s7, s8, s9
  add  s10, s8, s9
  add  s11, s8, s9
  add  t2, s8, s9
  add  t3, s8, s9
  add  t4, s8, s9
  add  t5, s8, s9
  add  t6, s8, s9
  add  a1, s8, s9
  add  a2, s8, s9
  add  a3, s8, s9
  add  a4, s8, s9
  add  a5, s8, s9
  add  a6, s8, s9
  add  s1, s8, s9
  add  s2, s8, s9
  add  s3, s8, s9
  add  s4, s8, s9
  add  s5, s8, s9
  add  s6, s8, s9
  add  s7, s8, s9
  add  s10, s8, s9
  add  s11, s8, s9
  add  t2, s8, s9
  add  t3, s8, s9
  add  t4, s8, s9
  add  t5, s8, s9
  add  t6, s8, s9
  add  a1, s8, s9
  add  a2, s8, s9
  add  a3, s8, s9
  add  a4, s8, s9
  add  a5, s8, s9
  add  a6, s8, s9
  add  s1, s8, s9
  add  s2, s8, s9
  add  s3, s8, s9
  add  s4, s8, s9
  add  s5, s8, s9
  add  s6, s8, s9
  add  s7, s8, s9
  add  s10, s8, s9
  add  s11, s8, s9
  add  t2, s8, s9
  add  t3, s8, s9
  add  t4, s8, s9
  add  t5, s8, s9
  add  t6, s8, s9
  add  a1, s8, s9
  add  a2, s8, s9
  add  a3, s8, s9
  add  a4, s8, s9
  add  a5, s8, s9
  add  a6, s8, s9
  add  s1, s8, s9
  add  s2, s8, s9
  add  s3, s8, s9
  add  s4, s8, s9
  add  s5, s8, s9
  add  s6, s8, s9
  add  s7, s8, s9
  add  s10, s8, s9
  add  s11, s8, s9
  add  t2, s8, s9
  add  t3, s8, s9
  add  t4, s8, s9
  add  t5, s8, s9
  add  t6, s8, s9
  add  a1, s8, s9
  add  a2, s8, s9
  add  a3, s8, s9
  add  a4, s8, s9
  add  a5, s8, s9
  add  a6, s8, s9
  add  s1, s8, s9
  add  s2, s8, s9
  add  s3, s8, s9
  add  s4, s8, s9
  add  s5, s8, s9
  add  s6, s8, s9
  add  s7, s8, s9
  add  s10, s8, s9
  add  s11, s8, s9
  add  t2, s8, s9
  add  t3, s8, s9
  add  t4, s8, s9
  add  t5, s8, s9
  add  t6, s8, s9
  add  a1, s8, s9
  add  a2, s8, s9
  add  a3, s8, s9
  add  a4, s8, s9
  add  a5, s8, s9
  add  a6, s8, s9
  add  s1, s8, s9
  add  s2, s8, s9
  add  s3, s8, s9
  add  s4, s8, s9
  add  s5, s8, s9
  add  s6, s8, s9
  add  s7, s8, s9
  add  s10, s8, s9
  add  s11, s8, s9
  add  t2, s8, s9
  add  t3, s8, s9
  add  t4, s8, s9
  add  t5, s8, s9
  add  t6, s8, s9
  add  a1, s8, s9
  add  a2, s8, s9
  add  a3, s8, s9
  add  a4, s8, s9
  add  a5, s8, s9
  add  a6, s8, s9
  add  s1, s8, s9
  add  s2, s8, s9
  add  s3, s8, s9
  add  s4, s8, s9
  add  s5, s8, s9
  add  s6, s8, s9
  add  s7, s8, s9
  add  s10, s8, s9
  add  s11, s8, s9
  add  t2, s8, s9
  add  t3, s8, s9
  add  t4, s8, s9
  add  t5, s8, s9
  add  t6, s8, s9
  add  a1, s8, s9
  add  a2, s8, s9
  add  a3, s8, s9
  add  a4, s8, s9
  add  a5, s8, s9
  add  a6, s8, s9
  add  s1, s8, s9
  add  s2, s8, s9
  add  s3, s8, s9
  add  s4, s8, s9
  add  s5, s8, s9
  add  s6, s8, s9
  add  s7, s8, s9
  add  s10, s8, s9
  add  s11, s8, s9
  add  t2, s8, s9
  add  t3, s8, s9
  add  t4, s8, s9
  add  t5, s8, s9
  add  t6, s8, s9
  add  a1, s8, s9
  add  a2, s8, s9
  add  a3, s8, s9
  add  a4, s8, s9
  add  a5, s8, s9
  add  a6, s8, s9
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
