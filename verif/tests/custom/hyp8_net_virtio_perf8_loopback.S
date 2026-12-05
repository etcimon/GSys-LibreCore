# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Etienne Cimon
# Bare-metal virtio-net split-ring DMA loopback test for the hyp8 integration.
# Uses only handwritten instructions (no compiler runtime, BSS assumptions or
# compressed instructions) and negotiates exactly the features offered by the
# device so both development and final feature bitmaps are handled.
.option norvc
.section .text.init
.globl _start
_start:
  .option push
  .option norelax
  la    gp, __global_pointer$
  .option pop
  li    s0, 0x30008000

  lw    t1, 0(s0)
  li    t2, 0x74726976
  bne   t1, t2, fail2
  lw    t1, 4(s0)
  li    t2, 2
  bne   t1, t2, fail3
  lw    t1, 8(s0)
  li    t2, 1
  bne   t1, t2, fail4

  # Device reset, ACKNOWLEDGE, DRIVER.
  sw    zero, 0x70(s0)
  li    t1, 1
  sw    t1, 0x70(s0)
  li    t1, 3
  sw    t1, 0x70(s0)

  # Accept exactly the offered feature bits. This makes the system test
  # independent of the controller feature-set revision while still exercising
  # the modern VERSION1 transport bit.
  sw    zero, 0x14(s0)
  lw    s1, 0x10(s0)
  sw    zero, 0x24(s0)
  sw    s1, 0x20(s0)
  li    t1, 1
  sw    t1, 0x14(s0)
  lw    s2, 0x10(s0)
  sw    t1, 0x24(s0)
  sw    s2, 0x20(s0)

  li    t1, 0x0b
  sw    t1, 0x70(s0)
  lw    t2, 0x70(s0)
  andi  t2, t2, 8
  beqz  t2, fail5

  # Linux reads virtio-net config with byte and halfword accesses rather than
  # aligned 32-bit words. Validate the AXI narrowing path end to end: MAC
  # 02:00:00:00:00:01 is exposed in virtio wire order as bytes
  # 02 00 00 00 00 01, followed by link status 1, one queue pair and MTU 1500.
  lbu   t1, 0x100(s0)
  li    t2, 2
  bne   t1, t2, fail11
  lbu   t1, 0x105(s0)
  li    t2, 1
  bne   t1, t2, fail12
  li    s3, 2000000
wait_link:
  lhu   t1, 0x106(s0)
  li    t2, 1
  beq   t1, t2, link_up
  addi  s3, s3, -1
  bnez  s3, wait_link
  j     fail13
link_up:
  lhu   t1, 0x108(s0)
  bne   t1, t2, fail14
  lhu   t1, 0x10a(s0)
  li    t2, 1500
  bne   t1, t2, fail15

  # Program RX queue 0 and TX queue 1, eight entries each.
  sw    zero, 0x30(s0)
  li    t1, 8
  sw    t1, 0x38(s0)
  la    t1, rx_desc
  sw    t1, 0x80(s0)
  srli  t2, t1, 32
  sw    t2, 0x84(s0)
  la    t1, rx_avail
  sw    t1, 0x90(s0)
  srli  t2, t1, 32
  sw    t2, 0x94(s0)
  la    t1, rx_used
  sw    t1, 0xa0(s0)
  srli  t2, t1, 32
  sw    t2, 0xa4(s0)
  li    t1, 1
  sw    t1, 0x44(s0)

  sw    t1, 0x30(s0)       # queue 1 (t1 still 1)
  li    t1, 8
  sw    t1, 0x38(s0)
  la    t1, tx_desc
  sw    t1, 0x80(s0)
  srli  t2, t1, 32
  sw    t2, 0x84(s0)
  la    t1, tx_avail
  sw    t1, 0x90(s0)
  srli  t2, t1, 32
  sw    t2, 0x94(s0)
  la    t1, tx_used
  sw    t1, 0xa0(s0)
  srli  t2, t1, 32
  sw    t2, 0xa4(s0)
  li    t1, 1
  sw    t1, 0x44(s0)


  # Eight RX descriptors, each with an independent 2048-byte device-writeable
  # buffer. Eight TX descriptors share the same immutable frame source; the
  # device may therefore pipeline the batch without depending on repeated CPU
  # descriptor writes.
  la    t0, rx_desc
  la    t1, rxbuf
  li    t3, 0
rx_desc_init:
  sd    t1, 0(t0)
  li    t2, 2048
  sw    t2, 8(t0)
  li    t2, 2
  sh    t2, 12(t0)
  sh    zero, 14(t0)
  addi  t0, t0, 16
  li    t2, 2048
  add   t1, t1, t2
  addi  t3, t3, 1
  li    t4, 8
  bne   t3, t4, rx_desc_init

  la    t0, rx_avail
  sh    zero, 0(t0)
  li    t1, 8
  sh    t1, 2(t0)
  li    t3, 0
rx_avail_init:
  slli  t2, t3, 1
  add   t2, t0, t2
  sh    t3, 4(t2)
  addi  t3, t3, 1
  li    t4, 8
  bne   t3, t4, rx_avail_init

  # TX frame: 12 zero virtio-net header bytes, then a directed broadcast
  # Ethernet payload. The MAC pads the 29-byte payload to 60 bytes on wire.
  la    t0, txframe
  sd    zero, 0(t0)
  sw    zero, 8(t0)
  li    t1, 0xffffffff
  sw    t1, 12(t0)
  li    t1, 0x0002ffff
  sw    t1, 16(t0)
  li    t1, 0x01000000
  sw    t1, 20(t0)
  li    t1, 0x3647b588
  sw    t1, 24(t0)
  li    t1, 0x4e2d434c
  sw    t1, 28(t0)
  li    t1, 0x4c2d5445
  sw    t1, 32(t0)
  li    t1, 0x5a504f4f
  sw    t1, 36(t0)
  li    t1, 0xa5
  sb    t1, 40(t0)

  la    t0, tx_desc
  la    t1, txframe
  li    t3, 0
tx_desc_init:
  sd    t1, 0(t0)
  li    t2, 41
  sw    t2, 8(t0)
  sh    zero, 12(t0)
  sh    zero, 14(t0)
  addi  t0, t0, 16
  addi  t3, t3, 1
  li    t4, 8
  bne   t3, t4, tx_desc_init

  la    t0, tx_avail
  sh    zero, 0(t0)
  li    t1, 8
  sh    t1, 2(t0)
  li    t3, 0
tx_avail_init:
  slli  t2, t3, 1
  add   t2, t0, t2
  sh    t3, 4(t2)
  addi  t3, t3, 1
  li    t4, 8
  bne   t3, t4, tx_avail_init
  fence

  li    t1, 0x0f
  sw    t1, 0x70(s0)       # DRIVER_OK
  li    t1, 1
  sw    t1, 0x30(s0)
  sw    t1, 0x50(s0)       # one notify submits the eight-frame batch

  li    s3, 8000000
  la    t0, tx_used
wait_tx:
  lhu   t1, 2(t0)
  li    t2, 8
  beq   t1, t2, tx_done
  addi  s3, s3, -1
  bnez  s3, wait_tx
  j     fail6
tx_done:
  li    s3, 8000000
  la    t0, rx_used
wait_rx:
  lhu   t1, 2(t0)
  li    t2, 8
  beq   t1, t2, rx_done
  addi  s3, s3, -1
  bnez  s3, wait_rx
  j     fail7
rx_done:
  fence

  # Every used RX element must describe a padded 60-byte wire frame behind
  # the 12-byte virtio header.
  la    t0, rx_used
  li    t3, 0
used_len_loop:
  slli  t1, t3, 3
  add   t1, t0, t1
  lw    t2, 8(t1)
  li    t4, 72
  bne   t2, t4, fail8
  addi  t3, t3, 1
  li    t4, 8
  bne   t3, t4, used_len_loop

  # Compare the first returned frame byte-exactly. The input payload is the
  # same for all eight frames, while the used lengths and wire counters below
  # account for every frame in the batch.
  li    t3, 0
cmp_payload:
  la    t0, txframe
  add   t0, t0, t3
  lbu   t1, 12(t0)
  la    t5, rxbuf
  add   t5, t5, t3
  lbu   t2, 12(t5)
  bne   t1, t2, fail9
  addi  t3, t3, 1
  li    t4, 29
  bne   t3, t4, cmp_payload

pad_loop:
  la    t0, rxbuf
  add   t0, t0, t3
  lbu   t1, 12(t0)
  bnez  t1, fail10
  addi  t3, t3, 1
  li    t4, 60
  bne   t3, t4, pad_loop

  # Native counters must account for all eight wire frames. Each wire frame
  # is 72 octets, so the low byte counters are 576.
  li    s4, 0x3000f000
  lw    t1, 0x000(s4)
  li    t2, 0x47364e54
  bne   t1, t2, fail16
  lw    t1, 0x100(s4)
  li    t2, 8
  bne   t1, t2, fail17
  lw    t1, 0x104(s4)
  bne   t1, t2, fail18
  lw    t1, 0x108(s4)
  li    t2, 576
  bne   t1, t2, fail19
  lw    t1, 0x110(s4)
  bne   t1, t2, fail20
  lw    t1, 0x118(s4)
  li    t2, 1
  bne   t1, t2, fail21
  li    t1, 1
  sw    t1, 0x028(s4)
  fence
  lw    t1, 0x100(s4)
  bnez  t1, fail22
  lw    t1, 0x108(s4)
  bnez  t1, fail23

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
fail21: li t0, 21; j fail
fail22: li t0, 22; j fail
fail23: li t0, 23; j fail
fail:
  la    t1, tohost
  sw    t0, 0(t1)
done:
  j     done

.section .bss
.align 8
rx_desc:   .space 256
rx_avail:  .space 256
rx_used:   .space 256
tx_desc:   .space 256
tx_avail:  .space 256
tx_used:   .space 256
txframe:   .space 256
rxbuf:     .space 16384

.section .tohost,"aw",@progbits
.align 6
.globl tohost
tohost: .dword 0
.align 6
.globl fromhost
fromhost: .dword 0
