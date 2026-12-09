# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Etienne Cimon
#
# Wrong-data repro v6 -- STALENESS-exact.  The rng4 forensic re-interpreted:
# the faulting load received a stale sort-phase generation of the victim
# qword (a linked-list 'next' pointer left over after the entries were
# rewritten back to small keys).  Repro shape: write-write-read chains on
# the same qwords -- generation B must overwrite generation A visibly.
# Verification is EXACT: the load must return the precise value of the last
# store, never the older generation.  Upper32 shape flips every generation
# (small <-> high-set) so any stale read is unambiguous.
#
# PASS tohost=1.  FAIL tohost = 0x600|(qword<<4)|(phase) ; a4=got a5=expected.

  .section .text.init
  .globl _start
_start:
  li   sp, 0x80008000

  li   s0, 3000             # iterations
  li   s1, 0                # iteration counter (generation parity source)
iter_loop:
  la   t0, line0
  # pick victim qword = s1 % 8
  andi t1, s1, 3
  addi t1, t1, 3            # victim qwords 3..6 (never 0..2)
  slli t1, t1, 3
  add  s2, t0, t1           # s2 = &q[victim]

  # generation A: small value, gen tag in bits[31:16], qindex in bits[2:0]
  andi t1, s1, 3
  addi t1, t1, 3
  li   t4, 0x10000
  slli t3, s1, 16
  srli t3, t3, 16
  slli t3, t3, 16           # gen in bits 16-31 hmm keep simple: gen low bits
  or   t4, t4, t3
  or   t4, t4, t1
  sd   t4, 0(s2)            # gen A store (upper32 = 0)

  # interference stores to OTHER qwords of the same line (sort-swap shape)
  la   t0, line0
  li   t5, 0xaaaa0000
  or   t5, t5, s1
  sd   t5, 0(t0)
  sd   t5, 8(t0)
  sd   t5, 16(t0)

  # generation B: high-set value (upper32 = 0xffffffff) overwrites SAME qword
  li   t4, 0xffffffff00000000
  slli t3, s1, 16
  srli t3, t3, 16
  slli t3, t3, 16
  or   t4, t4, t3
  andi t1, s1, 3
  addi t1, t1, 3
  or   t4, t4, t1
  sd   t4, 0(s2)            # gen B store (upper32 = ffffffff)
  mv   s3, t4               # remember exact expected value

  # trailing interference: branch pressure + more stores
  andi t2, s1, 1
  beqz t2, pb
  la   t6, line0
  ld   t5, 64-8(t6)
  j    pd
pb:
  la   t6, line0
  ld   t5, 0(t6)
pd:
  la   t0, line0
  li   t5, 0xbbbb0000
  or   t5, t5, s1
  sd   t5, 0(t0)
  sd   t5, 8(t0)

  # THE VERIFY: read the victim qword -- must be generation B exactly
  ld   a4, 0(s2)
  bne  a4, s3, victim_fail

  addi s1, s1, 1
  blt  s1, s0, iter_loop

  li   a0, 1
  j    write_tohost

victim_fail:
  # a4 = got, s3 = expected (both visible in RVFI); encode victim qword
  andi t1, s1, 3
  addi t1, t1, 3
  slli t1, t1, 4
  li   a0, 0x600
  or   a0, a0, t1
  j    write_tohost

write_tohost:
  la   t0, tohost
  sw   a0, 0(t0)
1: j   1b

  .section .data
  .align 6
line0: .space 64

  .section .tohost,"aw",@progbits
  .align 6
  .globl tohost
tohost: .dword 0
  .align 6
  .globl fromhost
fromhost: .dword 0
