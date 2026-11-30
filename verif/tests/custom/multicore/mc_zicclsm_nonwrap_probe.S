# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Etienne Cimon
#
# Non-wrapping misaligned load probe — rfix131a/F4 reproducer.
#
# Why: the hyp8 Linux boot dies with load_unit misaligned_entry_excepts firing
# deterministically at the kernel oops point. zicclsm_eligible() covers all plain
# loads but split_now requires wraps(off,sz): NON-WRAPPING misaligned loads
# (LH off 1/3/5, LW off 1/2/3) pass through zicclsm UNMODIFIED, enter the load
# unit as misaligned ldbuf entries, and per Zicclsm must retire CORRECT DATA with
# no exception. This test proves each such case returns the exact bytes.
#
# Pattern: hot_line dword bytes b[i]=i (0x00..0x07), second dword 0x08..0x0f.
#   LH @+1 -> 0x0201    LH @+3 -> 0x0403    LH @+5 -> 0x0605
#   LW @+1 -> 0x04030201  LW @+2 -> 0x05040302  LW @+3 -> 0x06050403
#   LWU@+5 cross-window-halves -> bytes 5..8 -> 0x08070605 (wrapping control)
#
# tohost: 1 pass; 0x100+n data mismatch at step n; ((mcause<<1)|1)+0x200 trap.

  .section .data
  .align 6
  .globl probe_line
probe_line:
  .dword 0x0706050403020100
  .dword 0x0f0e0d0c0b0a0908

  .section .text.init
  .globl _start
_start:
  csrr t0, mhartid
  la   t1, trap
  csrw mtvec, t1
  bnez t0, park

  la   s0, probe_line

  // step 1: LH @+1 -> 0x0201
  lh   a1, 1(s0)
  li   a2, 0x0201
  bne  a1, a2, fail1
  // step 2: LH @+3 -> 0x0403
  lh   a1, 3(s0)
  li   a2, 0x0403
  bne  a1, a2, fail2
  // step 3: LH @+5 -> 0x0605
  lh   a1, 5(s0)
  li   a2, 0x0605
  bne  a1, a2, fail3
  // step 4: LW @+1 -> 0x04030201
  lw   a1, 1(s0)
  li   a2, 0x04030201
  bne  a1, a2, fail4
  // step 5: LW @+2 -> 0x05040302
  lw   a1, 2(s0)
  li   a2, 0x05040302
  bne  a1, a2, fail5
  // step 6: LW @+3 -> 0x06050403
  lw   a1, 3(s0)
  li   a2, 0x06050403
  bne  a1, a2, fail6
  // step 7: LWU @+5 (wraps: bytes 5,6,7,8) -> 0x08070605  (zicclsm split control)
  lwu  a1, 5(s0)
  li   a2, 0x08070605
  bne  a1, a2, fail7
  // step 8: misaligned STORE then readback — SW @+2 = 0xAABBCCDD, verify with LWU @+2
  li   a3, 0xAABBCCDD
  sw   a3, 2(s0)
  lwu  a1, 2(s0)
  bne  a1, a3, fail8

  li   a0, 1
  j    done

fail1: li a0, 0x101; j done
fail2: li a0, 0x102; j done
fail3: li a0, 0x103; j done
fail4: li a0, 0x104; j done
fail5: li a0, 0x105; j done
fail6: li a0, 0x106; j done
fail7: li a0, 0x107; j done
fail8: li a0, 0x108; j done

park:
1:
  wfi
  j    1b

done:
  la   t0, tohost
  sw   a0, 0(t0)
  fence rw, rw
1:
  j    1b

trap:
  csrr a0, mcause
  slli a0, a0, 1
  ori  a0, a0, 1
  addi a0, a0, 0x200
  j    done

  .section .tohost,"aw",@progbits
  .align 6
  .globl tohost
tohost: .dword 0
  .globl fromhost
fromhost: .dword 0
