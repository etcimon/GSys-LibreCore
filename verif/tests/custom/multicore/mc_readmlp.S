// Copyright (c) 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//
// Read-miss MLP probe: UNROLL independent loads per iteration over a
// cache-busting DRAM buffer. With L2 disabled (default hyp8) every L1 miss is
// a ~DramLatency DRAM round-trip; the unrolled loads are address-independent
// so the OoO core + NrLoadBufEntries=8 can have several misses in flight at
// once. A serial single-entry MSHR (D1) retires them one latency-window at a
// time; a depth-4 FIFO MSHR (D4) overlaps up to 4 -> higher ipc / fewer cycles
// for identical work. mshr_occ{...} census buckets are the direct occupancy
// metric. tohost reports (checksum&0xff)<<1|1; SUCCESS is signalled by the
// harness on a clean tohost write.
//
// Buffer is initialised once (compulsory store misses) then read UNROLL times
// per pass for ITER passes; the read pass is the measured region.

#ifndef BUF_BYTES
#define BUF_BYTES 262144          // 256 KiB >> L1, well inside 256 MiB DRAM
#endif
#ifndef STRIDE
#define STRIDE   64               // one load per cache line
#endif
#ifndef UNROLL
#define UNROLL   8                // independent loads issued together
#endif
#ifndef ITER
#define ITER    6
#endif

#define BUF_BASE 0x80100000
#define CHUNK    (UNROLL*STRIDE)  // bytes advanced per unrolled iteration

  .option norvc
  .section .text.init
  .globl _start
_start:
  csrr t0, mhartid
  la   t1, trap
  csrw mtvec, t1
  bnez t0, park

  // ---- initialise buffer (stores; data value irrelevant, just must be real) --
  li   s0, BUF_BASE
  li   s1, BUF_BYTES
  li   s9, 0                   // running checksum seed
  li   t2, 0
init:
  add  t3, s0, t2
  sd   s9, 0(t3)               // store seed (t2==0 -> 0)
  addi s9, s9, 1
  addi t2, t2, STRIDE
  bltu t2, s1, init

  // ---- read pass: ITER sweeps, each UNROLL independent loads per chunk ------
  li   s5, 0                   // pass counter
pass:
  li   t2, 0                   // byte offset
chunk:
  add  t3, s0, t2             // chunk base
  // UNROLL independent loads at stride-64 offsets; accumulate into s8.
  // (offsets are literal byte displacements: STRIDE*0..STRIDE*7 = 0..448)
  ld   t4,   0(t3)
  ld   t5,  64(t3)
  ld   t6, 128(t3)
  ld   a0, 192(t3)
  ld   a1, 256(t3)
  ld   a2, 320(t3)
  ld   a3, 384(t3)
  ld   a4, 448(t3)
  xor  s9, s9, t4
  xor  s9, s9, t5
  xor  s9, s9, t6
  xor  s9, s9, a0
  xor  s9, s9, a1
  xor  s9, s9, a2
  xor  s9, s9, a3
  xor  s9, s9, a4
  addi t2, t2, CHUNK
  bltu t2, s1, chunk
  addi s5, s5, 1
  li   t0, ITER
  bltu s5, t0, pass

  // tohost = (checksum&0xff)<<1 | 1  (nonzero odd -> clean completion)
  andi a0, s9, 0xff
  slli a0, a0, 1
  ori  a0, a0, 1
  j    done

park:
1:
  wfi
  j    1b

done:
  la   t0, tohost
  sw   a0, 0(t0)
  fence rw, rw
1:
  wfi
  j    1b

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
