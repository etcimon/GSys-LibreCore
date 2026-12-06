# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
# M-mode entry for the bare-metal memory probe.
    .section .text.entry
    .globl _start
_start:
    la      sp, _stack_top
    call    memprobe_main
1:  wfi
    j       1b

    .section .bss.stack, "aw", %nobits
    .align 4
_stack:
    .space 16384
_stack_top:
