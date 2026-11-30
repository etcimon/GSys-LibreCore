// Copyright (c) 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//
// printc-shaped operand/LSQ dependency repro (RFIX-131a wedge @0x8000a012).
//
// Faithful structural replica of OpenSBI `printc` (fw_payload.elf
// 0x80009fd4-0x8000a018): ONE char per call. It
//   * saves callee-saved regs to ONE stack line in the prologue
//     (sd s0/s2/ra/s1 -> sp+{48,32,56,40}) and reloads the SAME addresses in
//     the epilogue -> store->load same-line ordering + forwarding;
//   * does a global load-modify-store on a write cursor
//     (ld a5,0(a0); sd a1,0(a0)) then a reload (ld a5,0(a0)) that must
//     forward the store -> store->load RAW across ~6 insns;
//   * byte-stores the char and a NUL through the loaded pointer;
//   * decrements a counter with lw/sw (another load-modify-store);
//   * ends on data-dependent branches (beqz/beq) -> wrong-path speculation.
// Called ITERS times so the LSQ/scoreboard fill with the same dependency
// knot the OpenWrt witness wedged on.
//
// tohost: 1 pass, 5 data mismatch; harts other than 0 park in wfi.

#ifndef ITERS
#define ITERS 65536
#endif
#ifndef H1_ITERS
#define H1_ITERS 2000000
#endif

  .option norvc
  .section .data
  .align 3
  .globl cursor
cursor:   .quad 0             // write pointer (printc's a0 target); set in code
  .globl counter
counter:  .dword 0            // chars remaining (printc's a1 target); set in code
  .align 4
  .globl tbuf
tbuf:     .space 262144        // >= ITERS+slack: cursor advances 1B/char
  .balign 16
stk:      .space 8192           // dedicated stack (emit prologue/epilogue)
estack:                       // sp = estack, grows down into stk
  .balign 16
  .globl h1scratch
h1scratch: .space 256          // hart1 stressor scratch (same core0 backend)

  .section .text.init
  .globl _start
_start:
  csrr t0, mhartid
  la   t1, trap
  csrw mtvec, t1
  // hart0 = printc emitter; hart1 = SMT sibling stressor on the SAME core0
  // backend (shared PRF/scoreboard/LSQ) -- recreates the cross-hart
  // phys-reg + wrong-path pressure the OpenWrt wedge needed. harts 2-7 park.
  beqz t0, is_hart0
  li   t1, 1
  beq  t0, t1, is_hart1
  j    park
is_hart0:
  // init cursor=&tbuf, counter=big (bare-metal .data init is not loaded)
  la   t0, cursor
  la   t1, tbuf
  sd   t1, 0(t0)              // cursor = &tbuf
  la   t0, counter
  li   t1, 0x7fffffff
  sw   t1, 0(t0)              // counter = huge
  la   sp, estack             // dedicated stack for emit prologue/epilogue

  la   s0, cursor             // a0 = &cursor  (printc arg0)
  la   s1, counter            // a1 = &counter(printc arg1)
  li   s2, 'A'                // a2 = char     (printc arg2)
  li   s3, 0                  // a3 = flags    (printc arg3, bit4=0 -> no flush)

  li   s4, ITERS
1:
  mv   a0, s0
  mv   a2, s2
  mv   a3, s3
  // Alternate a1 between &counter (normal path) and 0 (emit_empty path) so
  // printc's internal `beqz a1` mispredicts EVERY call -> wrong-path
  // speculation squash churn on the shared phys-reg file / LSQ. This is the
  // condition the OpenWrt phys78 wedge needed (ld a5@0x8000a026 lives only on
  // the emit_empty path).
  andi t0, s4, 1
  bnez t0, 2f
  mv   a1, s1
  j    3f
2:  li   a1, 0
3:  jal  ra, emit
  addi s4, s4, -1
  bnez s4, 1b

  // verify: last char written should be 'A', next byte NUL
  la   t0, cursor
  ld   t1, 0(t0)              // final write ptr
  lbu  t2, -1(t1)             // last char
  li   t3, 'A'
  bne  t2, t3, mismatch
  lbu  t2, 0(t1)              // NUL terminator
  bnez t2, mismatch
  li   a0, 1
  j    done

mismatch:
  li   a0, 5
  j    done

// ---- hart1: SMT sibling backend stressor (shared core0 PRF/scoreboard/LSQ)
// Runs concurrently with hart0's emit loop. Pointer-chase loads + stores +
// data-dependent mispredict branches -> wrong-path speculation churn on the
// shared phys-reg file / freelist / scoreboard, the context the OpenWrt
// wedge needed. Parks when done; hart0's tohost is the verdict.
is_hart1:
  la   sp, estack
  la   s0, h1scratch
  li   s1, H1_ITERS
h1_loop:
  // dependent-load chain (long RAW) into a register
  ld   t0, 0(s0)
  ld   t1, 8(s0)
  add  t0, t0, t1
  sd   t0, 16(s0)
  // a store whose data depends on the loads (ST <- LD RAW)
  ld   t2, 24(s0)
  add  t2, t2, t0
  sd   t2, 32(s0)
  // data-dependent branch -> frequent mispredict -> squash/phys-reg churn
  andi t3, t2, 3
  bne  t3, zero, h1_a
  addi t0, t0, 1
h1_a:
  // second aliasing-window store pair (store->load forward pressure)
  sd   t1, 0(s0)
  ld   t4, 0(s0)
  xor  t4, t4, t1
  sd   t4, 40(s0)
  addi s1, s1, -1
  bnez s1, h1_loop
  j    park

// emit(a0=&cursor, a1=&counter, a2=char, a3=flags) -- printc replica.
// Writes ONE char at *cursor, advances cursor, NUL-terminates, decrements
// *counter. Faithful to 0x80009fd4-0x8000a018 control + dependency shape.
emit:
  addi sp, sp, -64
  sd   s0, 48(sp)
  sd   s2, 32(sp)
  sd   ra, 56(sp)
  addi s0, sp, 64
  mv   s2, a0
  beqz a1, emit_empty
  sd   s1, 40(sp)
  lw   a5, 0(a1)              // a5 = *counter
  li   a4, 1
  mv   s1, a1
  bgeu a4, a5, emit_done      // counter exhausted -> epilogue
  ld   a5, 0(a0)              // a5 = *cursor  (LD)
  andi a3, a3, 16
  add  a1, a5, a4             // a1 = cursor + 1
  sd   a1, 0(a0)              // *cursor = cursor+1  (ST dep on LD a5)
  sb   a2, 0(a5)              // *cursor_old = char
  ld   a5, 0(a0)              // a5 = *cursor (reload, must forward ST)
  sb   zero, 0(a5)            // *cursor_new = NUL
  lw   a5, 0(s1)              // a5 = *counter
  addiw a5, a5, -1
  sw   a5, 0(s1)              // *counter = counter-1
  beqz a3, emit_done          // flags bit4 clear -> return
  // flush path omitted (printc's nputs call) -- not needed for the knot
  j    emit_done
emit_empty:
  ld   a5, 0(a0)
  addi a4, a5, 1
  sd   a4, 0(a0)
  sb   a2, 0(a5)
  ld   a5, 0(a0)
  sb   zero, 0(a5)
  // emit_empty epilogue -- s1 was never saved (sd s1 is past beqz), so do
  // NOT restore it (matches real printc @0x8000a02c; restoring would load
  // garbage and corrupt the caller's s1).
  ld   ra, 56(sp)
  ld   s0, 48(sp)
  ld   s2, 32(sp)
  addi sp, sp, 64
  ret
emit_done:
  ld   s1, 40(sp)
  ld   ra, 56(sp)
  ld   s0, 48(sp)
  ld   s2, 32(sp)
  addi sp, sp, 64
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
