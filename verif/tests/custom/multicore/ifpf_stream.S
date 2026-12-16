// Copyright (c) 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//
// I-fetch prefetch (IPC-001) A/B probe.
//
// A large SEQUENTIAL instruction stream is executed OUTER times. The stream is
// sized well beyond the 16 KiB L1I (and the 256 KiB L2) so every pass re-fetches
// lines that cannot all stay resident; being sequential it is exactly the run
// pattern g6lc_ifetch_pf learns. With IFetchPfEn=1 the arbiter port-2 prefetch
// warms L2/L3 ahead of the demand I$ misses; with En=0 each miss pays full
// memory latency. The cycle delta between the two builds isolates the feature.
//
// The stream lives behind a jal/ret call rather than inside the counted loop:
// a conditional branch (bnez) only reaches +/-4 KiB, so it cannot span a
// ~512 KiB .rept body. jal reaches the stream label (placed right after the
// small .text.init code) and ret returns; the counter loop's bnez stays a
// short-range branch. The stream body itself is one linear fall-through, which
// is the clean sequential-fetch run the prefetcher is built to detect.
//
// Stream contents are x0-destination nops: zero execution cost, no register or
// memory dependencies, so the frontend (I$ miss -> L2/L3/DRAM) is the bottleneck
// and the measured cycle count tracks fetch latency, not ALU throughput.
//
// Boot/exit contract identical to mc_boot_sanity (the proven minimal control):
// hart0 runs, all other harts park, tohost=1 pass, trap -> 32+((mcause<<1)|1).
//
// Knobs (all optional -D):
//   OUTER  outer loop iterations        (default 8)
//   STREAM .rept block count, 8 instrs   (default 16384 -> ~512 KiB footprint)
#ifndef OUTER
#define OUTER 8
#endif
#ifndef STREAM
#define STREAM 16384
#endif
  .option norvc
  .section .text.init
  .globl _start
_start:
  csrr t0, mhartid
  la   t1, trap_vec
  csrw mtvec, t1
  bnez t0, park

  li   s0, OUTER
1:
  jal  ra, stream
  addi s0, s0, -1
  bnez s0, 1b

  li   a0, 1
  la   t0, tohost
  sw   a0, 0(t0)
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

  // Sequential fetch stream, in its own .text.* section so the linker places it
  // after .text.init. Only the `stream` label position matters for the jal
  // range (short); the body may be arbitrarily large because it is reached by
  // fall-through and left by ret, never by a spanning branch.
  .section .text.stream
  .globl stream
  .align 6
stream:
  .rept STREAM
    addi x0, x0, 0
    addi x0, x0, 0
    addi x0, x0, 0
    addi x0, x0, 0
    addi x0, x0, 0
    addi x0, x0, 0
    addi x0, x0, 0
    addi x0, x0, 0
  .endr
  ret

  .section .tohost,"aw",@progbits
  .align 6
  .globl tohost
  .globl fromhost
tohost: .dword 0
fromhost: .dword 0
