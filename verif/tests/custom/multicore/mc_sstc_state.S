// Sstc architectural-state probe. With stimecmp reset to zero and a live
// rtc_time_i, enabling menvcfg.STCE must make mip.STIP pend. Exits:
// 1 pass, 2 menvcfg.STCE readback clear, 3 mip.STIP clear.
  .section .text.init
  .align 6
  .globl _start
_start:
  csrr t0, mhartid
  bnez t0, park

  li   t1, 1
  slli t1, t1, 63
  csrs menvcfg, t1
  csrr t2, menvcfg
  bltz t2, 1f
  li   a0, 2
  j    exit
1:
  .rept 16
  nop
  .endr
  csrr t2, mip
  andi t2, t2, 0x20
  bnez t2, 2f
  li   a0, 3
  j    exit
2:
  li   a0, 1
exit:
  la   t0, tohost
  sw   a0, 0(t0)
  fence rw,rw
1: j 1b

park:
  wfi
  j park

  .align 4
  .globl tohost
tohost:
  .dword 0
