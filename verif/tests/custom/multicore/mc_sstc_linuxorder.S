// Linux-order Sstc probe: enable STIE before programming stimecmp with reset-hit pending.
// Sstc repeated supervisor timer probe: require four rearmed comparator-generated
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

  # Return into S-mode at smode_main.
  la   t1, smode_main
  csrw mepc, t1
  li   t1, 0x1800
  csrc mstatus, t1
  li   t1, 0x0800
  csrs mstatus, t1
  mret

smode_main:
  # Match the Linux riscv_clock_next_event ordering exactly: enable STIE
  # before writing stimecmp. With reset-time stimecmp=0, STIP is already
  # pending here, so the first write may architecturally lose the race to
  # the immediate interrupt. The handler must recover by programming the
  # comparator while trap entry has masked sstatus.SIE.
  csrsi sstatus, 2
  csrr t1, time
  addi t1, t1, DELTA
  li   t2, 0x20
  csrs sie, t2
  csrw stimecmp, t1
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

  # Linux clears STIE before invoking the clock-event handler.
  li   t2, 0x20
  csrc sie, t2

  # The clock-event handler then reprograms using the same enable-before-
  # write order. Since sstatus.SIE is masked in the trap handler, this
  # write must complete even though the old comparator source may still be
  # pending.
  csrr t1, time
  addi t1, t1, DELTA
  csrs sie, t2
  csrw stimecmp, t1

  addi s4, s4, 1
  li   t1, 5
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

  .align 4
  .globl tohost
tohost:
  .dword 0

