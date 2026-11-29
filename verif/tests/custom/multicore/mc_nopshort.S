// Copyright (c) 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
// Loop-buffer-sized nop stream: 10 nops + addi + bnez = 12 instrs/48 bytes.
// Fits the 8-entry loop buffer (LoopBufEntries=8 fetch blocks = 64B).
// Discriminator: streaming rate far above 0.647 => loop buffer is a fast
// path AND the window-loop cap is confirmed by contrast; same rate =>
// the cap binds even through the buffer (deeper serialization).
#ifndef ITER
#define ITER 2000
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
1:
  addi x0, x0, 0
  addi x0, x0, 0
  addi x0, x0, 0
  addi x0, x0, 0
  addi x0, x0, 0
  addi x0, x0, 0
  addi x0, x0, 0
  addi x0, x0, 0
  addi x0, x0, 0
  addi x0, x0, 0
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
