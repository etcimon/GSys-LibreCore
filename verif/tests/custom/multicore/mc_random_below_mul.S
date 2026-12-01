// Copyright (c) 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//
// Linux __get_random_u32_below() rejection-loop arithmetic probe.
//
// The seeded-CRNG OpenWrt diagnostic entered the exact reciprocal-multiply
// rejection loop in random.c and remained there for millions of cycles. This
// test isolates the arithmetic shape independently of Linux:
//   - REMUW computation of the rejection bound for ceil=5,000,000;
//   - low-64-bit MUL products for representative 32-bit operands;
//   - SEXT.W semantics used by the compiled comparison;
//   - a bounded xorshift-driven rejection loop using the same instruction
//     sequence as the kernel.
//
// tohost=1 pass. Failure codes:
//   3 REMUW bound mismatch, 4 MUL product mismatch, 5 SEXT.W mismatch,
//   6 rejection loop exceeded its small bound.

  .option norvc
  .section .text.init
  .globl _start
_start:
  csrr t0, mhartid
  la   t1, trap_vec
  csrw mtvec, t1
  bnez t0, park

  # bound = (u32)(-ceil) % ceil, ceil = 5,000,000 (0x004c4b40)
  li   s1, 0x004c4b40
  negw a3, s1
  remuw s0, a3, s1
  li   t2, 0x004bcb80
  bne  s0, t2, fail_remuw

  # Check exact low-64 MUL products for ceil times representative u32s.
  la   t0, mul_vectors
  li   t1, 7
mul_check:
  ld   a0, 0(t0)       # u32 random input, zero-extended in memory
  ld   t2, 8(t0)       # expected exact 64-bit product
  slli a0, a0, 32
  srli a0, a0, 32
  slli s2, s1, 32
  srli s2, s2, 32
  mul  a5, a0, s2
  bne  a5, t2, fail_mul
  addi t0, t0, 16
  addi t1, t1, -1
  bnez t1, mul_check

  # SEXT.W must sign-extend bit 31, as used before the unsigned comparison.
  li   t0, 0xffffff80
  sext.w t1, t0
  li   t2, 0xffffffffffffff80
  bne  t1, t2, fail_sext
  li   t0, 0x7fffff80
  sext.w t1, t0
  li   t2, 0x7fffff80
  bne  t1, t2, fail_sext

  # Exercise the exact kernel rejection-loop shape through 64 consecutive
  # inputs that are mathematically guaranteed to reject, then one accepting
  # input. This is deliberately adversarial for the tight backwards control
  # flow: a correct core must stay in the loop 64 times and then leave it.
  li   s2, 0x004c4b40       # zero-extended ceil multiplier operand
  li   s3, 0x004bcb80       # zero-extended rejection bound
  la   s7, reject_vectors
  li   s8, 64
forced_reject_loop:
  ld   s4, 0(s7)
  slli a5, s4, 32
  srli a5, a5, 32
  mul  a5, a5, s2
  sext.w a4, a5
  bgeu a4, s3, fail_early_accept
  addi s7, s7, 8
  addi s8, s8, -1
  bnez s8, forced_reject_loop

  # rand=1 produces low32=ceil, which is strictly above the rejection bound.
  li   s4, 1
  slli a5, s4, 32
  srli a5, a5, 32
  mul  a5, a5, s2
  sext.w a4, a5
  bgeu a4, s3, reject_done
  jal  x0, fail_reject

reject_done:
  li   a0, 1
  jal  x0, write_tohost

fail_early_accept:
  li   a0, 7
  jal  x0, write_tohost

fail_remuw:
  li   a0, 3
  jal  x0, write_tohost
fail_mul:
  li   a0, 4
  jal  x0, write_tohost
fail_sext:
  li   a0, 5
  jal  x0, write_tohost
fail_reject:
  li   a0, 6
write_tohost:
  la   t0, tohost
  sw   a0, 0(t0)
  fence rw, rw
1: jal x0, 1b

park:
  wfi
  jal  x0, park

trap_vec:
  csrr a0, mcause
  andi a0, a0, 0xff
  slli a0, a0, 1
  ori  a0, a0, 1
  addi a0, a0, 32
  la   t0, tohost
  sw   a0, 0(t0)
2: jal x0, 2b

  .section .data,"aw",@progbits
  .align 3
reject_vectors:
  .dword 0x055e2f61, 0xf3dd730e, 0xd8944ed7, 0xc85bfc81, 0xe973f4c5, 0x8150763b, 0x6835afe6, 0xd44a911e
  .dword 0x94645946, 0x22172abf, 0x9b300de5, 0x65b2a5db, 0x87e22e5e, 0xb020d8be, 0x6f4a416d, 0x2170351d
  .dword 0xf9ab191e, 0x6ab536af, 0x93cb0c03, 0xd3e4e84d, 0xed0e6d82, 0x309ff930, 0x4725d4a6, 0x01bca2b4
  .dword 0x2dfb38f1, 0x93212367, 0x2df680fc, 0xf517c5f0, 0xa970b49f, 0x304827b7, 0x6cb14d15, 0x5dd18aa2
  .dword 0xc365b3b9, 0xc964ac53, 0x0738ed88, 0xc01c7b61, 0xc1dfcd5b, 0x8cb9b3ec, 0x05caec22, 0x34a29efc
  .dword 0xbaee8b64, 0x5e81dc0e, 0xe04b7f5b, 0x4fe19e16, 0x4bb5f51a, 0x21717086, 0x36077da3, 0x46743dc0
  .dword 0x67287dce, 0x644131fa, 0x6f55e1b4, 0xb74f4690, 0xd12be48b, 0xdbe9dca9, 0x69fde8cf, 0xf4759c65
  .dword 0xf2413a5d, 0x038a7463, 0x81b19610, 0x600c1c6e, 0x88d7faff, 0x0c7b2464, 0x20e2b71a, 0x731e7a3f
mul_vectors:
  .dword 0x0000000000000000, 0x0000000000000000
  .dword 0x0000000000000001, 0x00000000004c4b40
  .dword 0x0000000012345678, 0x00056ce38e0ac600
  .dword 0x00000000ffffffff, 0x004c4b3fffb3b4c0
  .dword 0x0000000080000000, 0x002625a000000000
  .dword 0x000000009e3779b9, 0x002f26f9f173a140
  .dword 0x00000000deadbeef, 0x00425d094153c0c0

  .section .tohost,"aw",@progbits
  .align 6
  .globl tohost
tohost: .dword 0
