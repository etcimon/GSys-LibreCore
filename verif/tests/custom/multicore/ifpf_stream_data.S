// Copyright (c) 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//
// I-fetch prefetch (IPC-001) correctness probe — data-integrity variant.
//
// Like ifpf_stream.S this executes a large SEQUENTIAL instruction stream that
// forces I$ misses (footprint >> 16 KiB L1I) so g6lc_ifetch_pf engages. Unlike
// the pure-NOP probe, each stream block also performs a data load and folds it
// into an accumulator (s1). The accumulated checksum is written to tohost.
//
// Purpose: verify that aggressive port-2 speculative fills (which warm L2/L3
// for the I-side) do not corrupt concurrent D-side activity — i.e. the extra
// read traffic, the IPF_RDTXID response routing, and the PMA gating all leave
// architectural state bit-correct. Both IFetchPfEn=1 and =0 builds must produce
// the IDENTICAL tohost checksum; any divergence is a prefetch correctness bug.
//
// The stream stays behind a jal/ret call (a bnez cannot span a >4 KiB .rept
// body). Stream blocks remain one linear fall-through of sequential fetches —
// the clean run pattern the prefetcher learns — with the load/add folded in so
// the frontend still misses I$ at the same rate while the D$ path is exercised.
//
// Boot/exit contract identical to mc_boot_sanity / ifpf_stream: hart0 runs,
// others park, tohost written + fence, trap -> 32+((mcause<<1)|1).
//
// Knobs (all optional -D):
//   OUTER  outer loop iterations        (default 4)
//   STREAM .rept block count, 8 instrs   (default 4096 -> ~128 KiB footprint)
#ifndef OUTER
#define OUTER 4
#endif
#ifndef STREAM
#define STREAM 4096
#endif
  .option norvc
  .section .text.init
  .globl _start
_start:
  csrr t0, mhartid
  la   t1, trap_vec
  csrw mtvec, t1
  bnez t0, park

  la   t4, dataval      // fixed data source address (L1D-resident)
  li   s1, 0            // checksum accumulator

  li   s0, OUTER
1:
  jal  ra, stream
  addi s0, s0, -1
  bnez s0, 1b

  // Write the accumulated checksum to tohost. The runner compares the raw
  // tohost value between En=1 and En=0; identical => no corruption.
  la   t0, tohost
  sw   s1, 0(t0)
  // Same fence requirement as mc_boot_sanity: without it the store executes but
  // HTIF never observes tohost and the watchdog fires.
  fence rw, rw
2: j 2b

park:
  wfi
  j    park

trap_vec:
  csrr a0, mcause
  andi a0, a0, 0xff
  slli a0, a0, 1
  ori  a0, a0, 1
  addi a0, a0, 32
  la   t0, tohost
  sw   a0, 0(t0)
3: j 3b

  // Sequential fetch stream + data activity. Each .rept block is 8 instructions:
  // four x0 nops (pure fetch filler), a data load, an accumulate, two more nops.
  // The load hits the same L1D line every block; the add chains on s1 giving a
  // deterministic checksum = STREAM*OUTER*dataval (mod 2^64).
  .section .text.stream
  .globl stream
  .align 6
stream:
  .rept STREAM
    addi x0, x0, 0
    addi x0, x0, 0
    addi x0, x0, 0
    addi x0, x0, 0
    ld   t1, 0(t4)
    add  s1, s1, t1
    addi x0, x0, 0
    addi x0, x0, 0
  .endr
  ret

  // Fixed data source. Any nonzero deterministic value works; the checksum is
  // compared A/B, not against a golden constant.
  .section .data
  .align 3
  .globl dataval
dataval: .dword 0x00000000deadbeef

  .section .tohost,"aw",@progbits
  .align 6
  .globl tohost
  .globl fromhost
tohost: .dword 0
fromhost: .dword 0
