# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Etienne Cimon
# Bare-metal lowRISC-compatible legacy Ethernet loopback witness. Uses the
# historical CSR/frame-buffer aperture in the byte-wide network endpoint. The
# first packet-buffer write and readback are natural 64-bit accesses so the
# AXI64-to-register32 expansion path is exercised end to end.
.option norvc
.section .text.init
.globl _start
_start:
  .option push
  .option norelax
  la    gp, __global_pointer$
  .option pop

  li    s0, 0x30000000
  li    s1, 0x30000800
  li    s2, 0x30001000
  li    s5, 0x30004000

  # Reset MAC low half and high-half/control behavior. The default MAC is
  # 02:07:89:00:01:23 in lowRISC register order; the directed frame is
  # broadcast, so the exact station address is not part of the datapath check.
  lw    t1, 0x0(s1)
  li    t2, 0x00890702
  bne   t1, t2, fail2
  lw    t1, 0x4(s1)
  bnez  t1, fail3
  li    t1, 0x00c02301       # high MAC bytes plus promiscuous + IRQ enable
  sw    t1, 0x8(s1)
  li    t1, 0xffffffff       # upper 32-bit control half is architectural zero
  sw    t1, 0xc(s1)
  lw    t1, 0x8(s1)
  li    t2, 0x00c02301
  bne   t1, t2, fail4
  lw    t1, 0xc(s1)
  bnez  t1, fail5

  # 18-byte destination-through-payload frame. The MAC pads it to 60 octets,
  # inserts FCS, and the internal loopback returns it through the legacy MAC
  # receive path. First write is a naturally aligned 64-bit packet-store.
  li    t1, 0x0002ffffffffffff
  sd    t1, 0x0(s2)       # ff ff ff ff ff ff 02 00
  li    t1, 0x01000000
  sw    t1, 0x8(s2)       # 00 00 00 01
  li    t1, 0x3647b588       # 88 b5 'G' '6'
  sw    t1, 0xc(s2)
  li    t1, 0x00004e4c       # 'L' 'N' 00 00
  sw    t1, 0x10(s2)
  fence

  li    t1, 18
  sw    t1, 0x10(s1)        # TPLR packet length

  # Wait for the legacy receive-status available bit (bit 12). The looped
  # frame is only a few hundred wire clocks even in the byte-wide endpoint.
  li    s3, 2000000
wait_rx:
  lw    t1, 0x30(s1)
  li    t4, 0x1000
  and   t2, t1, t4
  bnez  t2, rx_ready
  addi  s3, s3, -1
  bnez  s3, wait_rx
  j     fail6
rx_ready:
  li    t4, 0x2000
  and   t2, t1, t4       # legacy IRQ pending bit
  beqz  t2, fail7

  lw    t1, 0x40(s1)        # first RPLR length: 60 payload bytes + FCS length
  li    t2, 64
  bne   t1, t2, fail8
  lw    t1, 0x44(s1)
  bnez  t1, fail9

  # Natural 64-bit readback of the first packet-memory word.
  ld    t1, 0x0(s5)
  li    t2, 0x0002ffffffffffff
  bne   t1, t2, fail10

  # Compare the remaining transmitted bytes and then require zero padding
  # through byte 59 of the stripped frame stored by the legacy receiver.
  lw    t1, 0x8(s5)
  li    t2, 0x01000000
  bne   t1, t2, fail11
  lw    t1, 0xc(s5)
  li    t2, 0x3647b588
  bne   t1, t2, fail12
  lw    t1, 0x10(s5)
  li    t2, 0x00004e4c
  bne   t1, t2, fail13

  li    t3, 20
pad_loop:
  add   t0, s5, t3
  lbu   t1, 0(t0)
  bnez  t1, fail14
  addi  t3, t3, 1
  li    t4, 60
  bne   t3, t4, pad_loop

  # Consume the packet by advancing firstbuf; the IRQ/available bits clear.
  li    t1, 1
  sw    t1, 0x30(s1)
  fence
  lw    t1, 0x30(s1)
  li    t4, 0x3000
  and   t2, t1, t4
  bnez  t2, fail15

  # Transmit the same resident frame a second time. The receiver must place
  # its first byte in slot 1 rather than leaking byte zero into slot 0; the
  # direct multi-packet leaf regression covers the same ring ownership rule.
  li    t1, 18
  sw    t1, 0x10(s1)
  li    s3, 2000000
wait_rx2:
  lw    t1, 0x30(s1)
  li    t4, 0x1000
  and   t2, t1, t4
  bnez  t2, rx2_ready
  addi  s3, s3, -1
  bnez  s3, wait_rx2
  j     fail16
rx2_ready:
  li    t2, 0x3021             # IRQ+avail, first=1, next=2
  bne   t1, t2, fail17
  lw    t1, 0x48(s1)           # second RPLR length
  li    t2, 64
  bne   t1, t2, fail18
  li    t6, 0x30004800
  ld    t1, 0(t6)
  li    t2, 0x0002ffffffffffff
  bne   t1, t2, fail19
  li    t1, 2
  sw    t1, 0x30(s1)
  fence
  lw    t1, 0x30(s1)
  li    t4, 0x3000
  and   t2, t1, t4
  bnez  t2, fail20

pass:
  li    t0, 1
  la    t1, tohost
  sw    t0, 0(t1)
  j     done
fail2:  li t0, 2;  j fail
fail3:  li t0, 3;  j fail
fail4:  li t0, 4;  j fail
fail5:  li t0, 5;  j fail
fail6:  li t0, 6;  j fail
fail7:  li t0, 7;  j fail
fail8:  li t0, 8;  j fail
fail9:  li t0, 9;  j fail
fail10: li t0, 10; j fail
fail11: li t0, 11; j fail
fail12: li t0, 12; j fail
fail13: li t0, 13; j fail
fail14: li t0, 14; j fail
fail15: li t0, 15; j fail
fail16: li t0, 16; j fail
fail17: li t0, 17; j fail
fail18: li t0, 18; j fail
fail19: li t0, 19; j fail
fail20: li t0, 20; j fail
fail:
  la    t1, tohost
  sw    t0, 0(t1)
done:
  j     done

.section .tohost,"aw",@progbits
.align 6
.globl tohost
tohost: .dword 0
.align 6
.globl fromhost
fromhost: .dword 0
