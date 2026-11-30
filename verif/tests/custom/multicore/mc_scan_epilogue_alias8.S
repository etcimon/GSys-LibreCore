// Copyright (c) 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//
// rfix131a/F4a kernel scan-loop operand-alias repro.
//
// Faithful control-shape replica of the failing Linux boot parameter scan:
//   * scan loop keeps its table cursor in s1 and advances it by 24 bytes;
//   * each active entry calls a parameq-shaped nested function;
//   * parameq saves ra/s0/s1/s2 in one small stack frame, calls a leaf
//     strlen/byte-loop helper, restores ra/s0/s1/s2 in the epilogue, and
//     returns through data-dependent branches;
//   * the outer loop then calls a leaf strcmp-shaped byte loop before the
//     next s1 increment;
//   * s1 is range-checked immediately after every increment.  The boot
//     failure mode turned s1 into ra+24; that is outside the table and is
//     caught here as a deterministic data corruption instead of a wild load.
//
// The strings and entry flags alternate match/mismatch and active/inactive
// paths so the inner byte loops and outer scan branches produce continual
// speculation/recovery churn.  Unlike mc_printc_dep this has nested calls,
// callee-saved epilogue restores, and an outer loop-carried s1 consumer --
// the exact dependency shape implicated by the kernel rvfi.
//
// tohost: 1 pass, 5 corrupted scan cursor, 6 bad parameq result,
// 7 unexpected trap encoding.

#ifndef ITERS
#define ITERS 1024
#endif

  .section .data
  .align 3
bootarg:      .asciz "nomodeset"
str_debug:    .asciz "debug_boot_weak_hash"
str_nomode:   .asciz "nomodeset"
str_console:  .asciz "console"
str_early:    .asciz "earlycon"
str_root:     .asciz "rootwait"
str_quiet:    .asciz "quiet"

  .align 3
param_table:
  .quad str_debug,   0, 1
  .quad str_nomode,  0, 1
  .quad str_console, 0, 0
  .quad str_early,   0, 1
  .quad str_root,    0, 0
  .quad str_quiet,   0, 1
param_end:

  .balign 16
stk:      .space 8192
estack:

  // Cache-pressure buffer. 64 KiB / 64-byte stride covers 1024 cache lines,
  // enough to make the scan epilogue reloads occasionally miss even though the
  // scan data structures themselves remain small and cache resident.
  .align 6
evictbuf: .space 65536

  // Memory-order-violation scratch.  The byte pattern is exactly the
  // hyp8_h37 shape: byte 7 starts as NUL, an unresolved-address older store
  // changes it to 'n', and a younger byte-walk may speculatively read the
  // stale NUL unless the LSQ replays it.
  .align 6
violbuf:  .space 64
  .align 6
violptrs:
  .rept 256
  .dword violbuf, 0, 0, 0, 0, 0, 0, 0
  .endr

  .section .text.init
  .globl _start
_start:
  csrr t0, mhartid
  bnez t0, park
  la   t1, trap
  csrw mtvec, t1
  la   sp, estack
  // Initialize the H37 violation scratch string to "earlyco\0" with a clean
  // NUL after it.  Each parameq call rewrites byte 7 through the violation
  // pattern and then restores the NUL for the next iteration.
  la   t0, violbuf
  li   t1, 0x0101010101010101
  sd   t1, 0(t0)
  sd   t1, 8(t0)
  sd   t1, 16(t0)
  sd   zero, 24(t0)          // byte 31 starts as NUL; bytes 0..30 are nonzero
  li   s10, 0                // per-call rotating violation-line selector
  la   s2, bootarg          // scanned boot argument
  la   s3, str_console      // alternate strcmp input
  li   s7, ITERS
  li   s11, 0x1ace          // nonzero LFSR state for timing entropy

scan_restart:
  la   s1, param_table
  la   s6, param_end

scan_loop:
  bgeu s1, s6, scan_done

  // Galois LFSR step.  The low bits decide whether this entry gets a small
  // cache-pressure burst before the nested call chain.  The branch outcomes
  // are intentionally irregular across table entries and outer iterations.
  srli t0, s11, 1
  andi t1, s11, 1
  beqz t1, lfsr_no_tap
  li   t2, 0xb400
  xor  t0, t0, t2
lfsr_no_tap:
  mv   s11, t0
  andi t0, s11, 7
  bnez t0, no_evict_burst
  jal  ra, evict_cold
no_evict_burst:

  lw   a5, 16(s1)
  beqz a5, scan_alt
  ld   a1, 0(s1)
  mv   a0, s2
  jal  ra, parameq_repro
  beqz a0, scan_alt
  j    scan_next

scan_alt:
  mv   a1, s3
  mv   a0, s2
  jal  ra, strcmp_byte

scan_next:
  addi s1, s1, 24
  // The kernel corruption made this ra+24.  Catch any escape from the
  // table before the next iteration interprets text as parameter data.
  la   t0, param_table
  bltu s1, t0, fail_corrupt
  la   t0, param_end
  bltu t0, s1, fail_corrupt
  j    scan_loop

scan_done:
  addi s7, s7, -1
  bnez s7, scan_restart

  li   a0, 1
  j    done

fail_corrupt:
  li   a0, 5
  j    done

fail_result:
  li   a0, 6
  j    done

// ---------------------------------------------------------------------------
// parameq_repro(a0=bootarg, a1=table_string)
// Faithful prologue/epilogue and nested strlen/byte-loop shape of the kernel
// parameq at 0xffffffff8002e8f4.  Returns 1 on equality, 0 otherwise.
// ---------------------------------------------------------------------------
parameq_repro:
  addi sp, sp, -32
  sd   s0, 16(sp)
  sd   s1, 8(sp)
  sd   s2, 0(sp)
  sd   ra, 24(sp)
  addi s0, sp, 32
  mv   s1, a0
  mv   s2, a1

  // v5: interleave an H37-style memory-order violation with the nested-call
  // scan shape.  The older store's address depends on a load, while the
  // younger violstrlen byte-walk can issue speculatively before that address
  // resolves.  This exercises cancel/replay physical-register lifetimes in
  // the exact parameq frame whose epilogue is corrupted in the kernel boot.
  la   t4, violptrs
  andi t3, s10, 255
  addi s10, s10, 1
  slli t3, t3, 6              // rotate through 256 separate pointer lines
  add  t4, t4, t3
  ld   t5, 0(t4)             // slow address producer
  li   t6, 0x6e              // nonzero byte
  sb   t6, 31(t5)            // older store, initially unresolved address
  // v7: inline the younger byte-walk exactly as in H37.  The v5/v6 helper
  // call gave the pointer-load/store address too much time to resolve, so no
  // memory-order violation was actually generated (mem_viol stayed zero).
  la   a0, violbuf
  mv   t4, a0
violscan_loop:
  lbu  t0, 0(t4)
  beqz t0, violscan_done
  addi t4, t4, 1
  j    violscan_loop
violscan_done:
  la   t4, violbuf
  sb   zero, 31(t4)          // restore the initial NUL for the next call

  mv   a0, s1                // restore strlen input after the violation probe
  jal  ra, strlen_repro       // strlen(bootarg), nested leaf call
  addi a4, s1, 1
  mv   a5, s1
  mv   a1, s2
  add  a0, a0, a4             // end-of-bootarg+1 bound, as in parameq
  li   a2, 45                 // '-'

peq_loop:
  lbu  a4, 0(a5)
  lbu  a3, 0(a1)
  beq  a4, a2, peq_dash_left
  beq  a3, a2, peq_dash_right
  bne  a4, a3, peq_neq
peq_next:
  addi a5, a5, 1
  addi a1, a1, 1
  bne  a5, a0, peq_loop

  // v3: pressure the epilogue itself.  In v2 the burst ran before the call,
  // but parameq's prologue then pulled the stack frame back into cache.  Here
  // the burst runs after the compare and immediately before the four epilogue
  // reloads, so those reloads can miss while nested-call ra state is live.
  andi t0, s11, 3
  bnez t0, peq_eq_no_evict
  jal  ra, evict_cold
peq_eq_no_evict:
  ld   ra, 24(sp)
  ld   s0, 16(sp)
  ld   s1, 8(sp)
  ld   s2, 0(sp)
  li   a0, 1
  addi sp, sp, 32
  ret

peq_neq:
  andi t0, s11, 3
  bnez t0, peq_neq_no_evict
  jal  ra, evict_cold
peq_neq_no_evict:
  ld   ra, 24(sp)
  ld   s0, 16(sp)
  ld   s1, 8(sp)
  ld   s2, 0(sp)
  li   a0, 0
  addi sp, sp, 32
  ret

peq_dash_left:
  beq  a3, a2, peq_next
  j    peq_neq
peq_dash_right:
  li   a3, 95                 // '_' matches '-' in the kernel helper
  beq  a4, a3, peq_next
  j    peq_neq

// violstrlen: the H37 byte-walk shape.  Its result is intentionally ignored;
// the purpose is to create a memory-order violation/replay window overlapping
// parameq's live callee-saved frame and nested-call return state.
violstrlen:
  mv   t4, a0
violstrlen_loop:
  lbu  t0, 0(t4)
  beqz t0, violstrlen_done
  addi t4, t4, 1
  j    violstrlen_loop
violstrlen_done:
  sub  a0, t4, a0
  ret

// strlen_repro: leaf byte-loop shape used by parameq before its compare loop.
strlen_repro:
  mv   t1, a0
strlen_loop:
  lbu  t0, 0(t1)
  beqz t0, strlen_done
  addi t1, t1, 1
  j    strlen_loop
strlen_done:
  sub  a0, t1, a0
  ret

// strcmp_byte: leaf byte-at-a-time compare, matching the second outer-loop
// call in the kernel scan path.  Returns 0 on equality, nonzero otherwise.
strcmp_byte:
strcmp_loop:
  lbu  t0, 0(a0)
  lbu  t1, 0(a1)
  addi a0, a0, 1
  addi a1, a1, 1
  bne  t0, t1, strcmp_diff
  bnez t0, strcmp_loop
  li   a0, 0
  ret
strcmp_diff:
  sub  a0, t0, t1
  ret

// evict_cold: bounded cache-pressure burst using only caller-saved t registers.
// Thirty-two line touches are enough to perturb L1 timing without dwarfing the
// scan work itself.  The dependent store also creates store-buffer/writeback
// pressure, approximating the kernel boot's memory-system noise.
evict_cold:
  la   t0, evictbuf
  andi t1, s11, 31
  addi t1, t1, 32            // 32..63 cache lines, LFSR-dependent
  li   t2, 64
evict_loop:
  ld   t3, 0(t0)
  sd   t3, 0(t0)
  add  t0, t0, t2
  addi t1, t1, -1
  bnez t1, evict_loop
  ret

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
