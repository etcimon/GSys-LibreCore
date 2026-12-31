// Copyright (c) 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//
// r132 PID 1 trace, cycles 322147841..322147973: overlapping word clears,
// an aligned pointer store at page offset 0x558, and a linked load via
// another line. Exercise the access pattern, not the Linux VA translation.

  .section .text.init
  .globl _start
_start:
  la   s0, nodes
  la   s1, links
  li   s2, 0x0000003fbf686548
  li   s3, 256
  li   s5, 0x0000000100000001
1:
  // Repeat cold and hot, varying both halves so stale bytes cannot pass.
  sw   zero, 0(s0)
  sw   zero, 12(s0)
  sw   zero, 4(s0)
  sw   zero, 8(s0)
  sw   zero, 4(s0)
  sw   zero, 8(s0)
  sd   s2, 8(s0)
  sd   s0, 0(s1)
  sd   s0, 8(s1)
  ld   a5, 8(s1)
  bne  a5, s0, bad_link
  sd   zero, 0(a5)
  ld   s4, 0(s1)
  sd   s1, 8(s1)
  bne  s4, s0, bad_link
  ld   a0, 8(s4)
  bne  a0, s2, bad_early
  fence rw, rw
  ld   a0, 8(s4)
  bne  a0, s2, bad_late
  ld   a0, 0(s4)
  bnez a0, bad_neighbor
  add  s2, s2, s5
  xori s0, s0, 64
  addi s3, s3, -1
  bnez s3, 1b
  li   a0, 1
  j    finish
bad_link:
  li   a0, 3
  j    finish
bad_early:
  li   a0, 5
  j    finish
bad_late:
  li   a0, 7
  j    finish
bad_neighbor:
  li   a0, 9
finish:
  la   t0, tohost
  sw   a0, 0(t0)
2: j   2b

  .section .data
  .balign 4096
  .zero 0x550
nodes:
  .zero 16
  .zero 0x388
links:
  .zero 16

  .section .tohost,"aw",@progbits
  .balign 64
  .globl tohost
tohost:
  .dword 0
  .balign 64
  .globl fromhost
fromhost:
  .dword 0
