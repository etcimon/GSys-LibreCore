# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Etienne Cimon
#
# Nonzero-vaddr sfence.vma legality probe.
#
# sfence.vma uses rs1 as the virtual-address operand and rs2 as the ASID
# operand. A nonzero rs1 is architecturally legal when the instruction itself
# is legal; it must not be rejected by the generic SYSTEM/funct3=000
# rs1-nonzero encoding check. The hyp8 Linux boot hits exactly this form in
# __set_fixmap as sfence.vma a5,x0.
#
# tohost: 1 pass; 0x101 setup/failure; ((mcause<<1)|1)+0x200 unexpected trap.

  .section .text.init
  .globl _start
_start:
  csrr t0, mhartid
  la   t1, trap
  csrw mtvec, t1
  bnez t0, park

  li   a5, 0x1000
  sfence.vma a5, x0

  li   a0, 1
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
