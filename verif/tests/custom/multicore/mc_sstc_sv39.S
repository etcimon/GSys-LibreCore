// Sstc repeated supervisor timer probe under Sv39 identity translation.
// STIP interrupts to reach the S-mode handler.

#define DELTA 128

  .section .text.init
  .align 6
  .globl _start
_start:
  csrr t0, mhartid
  bnez t0, park

  la   t1, strap_entry
  csrw stvec, t1

  # Delegate supervisor timer interrupts to S-mode.
  li   t1, (1 << 5)
  csrs mideleg, t1

  # Let S-mode read the time CSR and access stimecmp (menvcfg.STCE = bit 63).
  li   t1, (1 << 1)
  csrs mcounteren, t1
  li   t1, 1
  slli t1, t1, 63
  csrs menvcfg, t1

  # PMP entry 0: NAPOT whole address space RWX for S/U.
  li   t0, -1
  csrw pmpaddr0, t0
  li   t0, 0x1f
  csrw pmpcfg0, t0

  # Identity-map the 1 GiB region containing the test with a gigapage leaf,
  # then enable Sv39 before entering S-mode. Interrupt redirection therefore
  # depends on translated fetch exactly as in the Linux boot environment.
  la   t0, root_pt
  li   t1, 0x200000cf
  sd   t1, 16(t0)
  fence rw, rw
  la   t0, root_pt
  srli t0, t0, 12
  li   t1, 8
  slli t1, t1, 60
  or   t0, t0, t1
  csrw satp, t0
  sfence.vma

  # Return into S-mode at smode_main.
  la   t1, smode_main
  csrw mepc, t1
  li   t1, 0x1800
  csrc mstatus, t1
  li   t1, 0x0800
  csrs mstatus, t1
  mret

smode_main:
  csrr t1, time
  addi t1, t1, DELTA
  csrw stimecmp, t1
  li   t1, 0x20
  csrs sie, t1
  csrsi sstatus, 2
1:
  nop
  j 1b

.balign 4
strap_entry:
  csrr s2, scause
  li   s3, 5
  li   t0, 1
  slli t0, t0, 63
  or   s3, s3, t0
  bne  s2, s3, bad_scause

  # Rearm the comparator for the next tick, then count the interrupt.
  csrr t1, time
  addi t1, t1, DELTA
  csrw stimecmp, t1
  addi s4, s4, 1
  li   t1, 4
  blt  s4, t1, 1f

  li   a0, 1
  la   t0, tohost
  sw   a0, 0(t0)
  fence rw,rw
2: j 2b
1: sret

bad_scause:
  slli a0, s2, 8
  ori  a0, a0, 5
  la   t0, tohost
  sw   a0, 0(t0)
1: j 1b

park:
  wfi
  j park

  .balign 4096
root_pt:
  .zero 4096

  .align 4
  .globl tohost
tohost:
  .dword 0
