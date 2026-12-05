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

  # RX descriptor zero: 2048-byte device-writeable buffer.
  la    t0, rx_desc
  la    t1, rxbuf
  sd    t1, 0(t0)
  li    t2, 2048
  sw    t2, 8(t0)
  li    t2, 2
  sh    t2, 12(t0)
  sh    zero, 14(t0)
  la    t0, rx_avail
  sh    zero, 0(t0)
  sh    zero, 4(t0)
  li    t1, 1
  sh    t1, 2(t0)

  # TX frame: a modern virtio header requesting checksum offload, then a
  # 46-byte UDP/IPv4 frame in a chained payload descriptor. csum_start=34
  # and csum_offset=6 select the UDP checksum field at frame bytes 40/41;
  # the field initially contains the uncomplemented IPv4 pseudo-header sum 0x8171.
  la    t0, txframe
  sd    zero, 0(t0)
  sd    zero, 8(t0)
  li    t1, 1
  sb    t1, 0(t0)          # VIRTIO_NET_HDR_F_NEEDS_CSUM
  li    t1, 34
  sh    t1, 6(t0)          # transport checksum starts after 14+20 bytes
  li    t1, 6
  sh    t1, 8(t0)          # UDP checksum field offset

  li    t1, 0xffffffff
  sw    t1, 12(t0)
  li    t1, 0x0002ffff
  sw    t1, 16(t0)
  li    t1, 0x01000000
  sw    t1, 20(t0)
  li    t1, 0x00450008
  sw    t1, 24(t0)
  li    t1, 0x01002000
  sw    t1, 28(t0)
  li    t1, 0x11400000
  sw    t1, 32(t0)
  li    t1, 0xa8c00000
  sw    t1, 36(t0)
  li    t1, 0xa8c00100
  sw    t1, 40(t0)
  li    t1, 0x39300200
  sw    t1, 44(t0)
  li    t1, 0x0c003500
  sw    t1, 48(t0)
  li    t1, 0x42417181
  sw    t1, 52(t0)
  li    t1, 0x4443
  sh    t1, 56(t0)

  la    t0, tx_desc
  la    t1, txframe
  sd    t1, 0(t0)
  li    t2, 12             # header-only first descriptor
  sw    t2, 8(t0)
  li    t2, 1              # VRING_DESC_F_NEXT
  sh    t2, 12(t0)
  li    t2, 1
  sh    t2, 14(t0)
  la    t1, txframe
  addi  t1, t1, 12
  sd    t1, 16(t0)
  li    t2, 46             # UDP/IPv4 frame payload
  sw    t2, 24(t0)
  sh    zero, 28(t0)
  sh    zero, 30(t0)
  la    t0, tx_avail
  sh    zero, 0(t0)
  sh    zero, 4(t0)
  li    t1, 1
  sh    t1, 2(t0)
  fence

  li    t1, 0x0f
  sw    t1, 0x70(s0)       # DRIVER_OK
  li    t1, 1
  sw    t1, 0x30(s0)
  sw    t1, 0x50(s0)       # notify TX queue

  li    s3, 2000000
  la    t0, tx_used
wait_tx:
  lhu   t1, 2(t0)
  li    t2, 1
  beq   t1, t2, tx_done
  addi  s3, s3, -1
  bnez  s3, wait_tx
  j     fail6
tx_done:
  li    s3, 2000000
  la    t0, rx_used
wait_rx:
  lhu   t1, 2(t0)
  li    t2, 1
  beq   t1, t2, rx_done
  addi  s3, s3, -1
  bnez  s3, wait_rx
  j     fail7
rx_done:
  fence
  la    t0, rx_used
  lw    t1, 8(t0)          # first used length
  li    t2, 72             # 12-byte virtio header + 60-byte padded frame
  bne   t1, t2, fail8

  # RX checksum validation must mark the looped-back valid UDP/IPv4 frame
  # DATA_VALID in the modern virtio header without altering the other header bytes.
  la    t0, rxbuf
  lbu   t1, 0(t0)
  li    t2, 2              # VIRTIO_NET_HDR_F_DATA_VALID
  bne   t1, t2, fail24
  li    t3, 1
rxhdr_zero_loop:
  la    t0, rxbuf
  add   t0, t0, t3
  lbu   t1, 0(t0)
  bnez  t1, fail24
  addi  t3, t3, 1
  li    t4, 12
  bne   t3, t4, rxhdr_zero_loop

  # Compare payload bytes outside the checksum field. The looped-back frame
  # must contain hardware-inserted checksum bytes c9 8d at positions 40/41.
  li    t3, 0
cmp_before:
  la    t0, txframe
  add   t0, t0, t3
  lbu   t1, 12(t0)
  la    t5, rxbuf
  add   t5, t5, t3
  lbu   t2, 12(t5)
  bne   t1, t2, fail9
  addi  t3, t3, 1
  li    t4, 40
  bne   t3, t4, cmp_before

  la    t0, rxbuf
  lbu   t1, 12+40(t0)
  li    t2, 0xc9
  bne   t1, t2, fail9
  lbu   t1, 12+41(t0)
  li    t2, 0x8d
  bne   t1, t2, fail9

  li    t3, 42
cmp_after:
  la    t0, txframe
  add   t0, t0, t3
  lbu   t1, 12(t0)
  la    t5, rxbuf
  add   t5, t5, t3
  lbu   t2, 12(t5)
  bne   t1, t2, fail9
  addi  t3, t3, 1
  li    t4, 46
  bne   t3, t4, cmp_after

  # Padding bytes 46..59 must be zero.
pad_loop:
  la    t0, rxbuf
  add   t0, t0, t3
  lbu   t1, 12(t0)
  bnez  t1, fail10
  addi  t3, t3, 1
  li    t4, 60
  bne   t3, t4, pad_loop

  # Native G6LC personality at the top of the controller aperture. Validate
  # the AXI decode path, per-port wire counters and statistics-reset control.
  # The wire frame is 72 octets: 8 preamble/SFD + 60 padded payload + 4 FCS.
  li    s4, 0x3000f000
  lw    t1, 0x000(s4)
  li    t2, 0x47364e54     # "G6NT"
  bne   t1, t2, fail16
  lw    t1, 0x100(s4)      # port0 TX frame count
  li    t2, 1
  bne   t1, t2, fail17
  lw    t1, 0x104(s4)      # port0 RX frame count
  bne   t1, t2, fail18
  lw    t1, 0x108(s4)      # port0 TX wire byte count low
  li    t2, 72
  bne   t1, t2, fail19
  lw    t1, 0x110(s4)      # port0 RX wire byte count low
  bne   t1, t2, fail20
  lw    t1, 0x118(s4)      # port0 link status
  li    t2, 1
  bne   t1, t2, fail21
  li    t1, 1
  sw    t1, 0x028(s4)      # reset native statistics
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
fail24: li t0, 24; j fail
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
rxbuf:     .space 2048

.section .tohost,"aw",@progbits
.align 6
.globl tohost
tohost: .dword 0
.align 6
.globl fromhost
fromhost: .dword 0
