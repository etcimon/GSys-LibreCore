// Copyright (c) 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//
// Store-path (write) bandwidth probe for high-DRAM-latency IPC analysis.
//
// A hart0-only sequential STORE stream writes zeros over a buffer sized well
// beyond the 256 KiB L2 / L3 so each line is a write miss that must reach DRAM.
// On the write-through L2 + posted-write path every store eventually becomes a
// DRAM write whose B response returns ~DramLatency cycles later; the L2 write
// tracker (L2WriteTrackDepth) and the core store queue (MaxOutstandingStores /
// LsqStoreEntries) bound how many can be in flight. At high DRAM latency this
// is the dominant IPC limiter identified by the stall census (wbusy / store
// drain), independent of the I-fetch side that ifpf_stream probes.
//
// The store body is one linear fall-through loop reached by jal/ret (the same
// reachability trick as ifpf_stream: a spanning conditional branch cannot
// cover a large body). Stores are to sequential, non-aliasing addresses so
// they are all independent and can be outstanding simultaneously — maximum
// pressure on the write tracker / posted-write queue.
//
// Boot/exit contract identical to mc_boot_sanity / ifpf_stream: hart0 runs,
// other harts park, tohost=1 pass, trap -> 32+((mcause<<1)|1).
//
// Knobs (all optional -D):
//   OUTER  outer loop iterations              (default 8)
//   NST    sd stores per stream call          (default 65536 -> 512 KiB footprint)
#ifndef OUTER
#define OUTER 8
#endif
#ifndef NST
#define NST 65536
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

  // Sequential store stream in its own .text.* section so the linker places it
  // after .text.init. t0 walks bigbuf upward by 8 per sd; t1 counts down.
  .section .text.stream
  .globl stream
  .align 6
stream:
  la   t0, bigbuf
  li   t1, NST
.Lstloop:
  sd   x0, 0(t0)
  addi t0, t0, 8
  addi t1, t1, -1
  bnez t1, .Lstloop
  ret

  .section .bss
  .align 6
  // Store target: sized > L2 (256 KiB) so the stream cannot stay resident and
  // every pass re-issues write misses toward DRAM. NST*8 bytes.
  .globl bigbuf
bigbuf: .space (NST*8)

  .section .tohost,"aw",@progbits
  .align 6
  .globl tohost
  .globl fromhost
tohost: .dword 0
fromhost: .dword 0
