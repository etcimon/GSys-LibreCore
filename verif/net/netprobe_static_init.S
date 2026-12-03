// Copyright (c) 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
// Minimal static initramfs witness used to separate ELF/user-mode execution
// and serial-device availability from BusyBox/libc startup failures.
    .section .text
    .globl _start
_start:
    /* stdout is /dev/console for the init process. */
    li      a7, 64              /* write */
    li      a0, 1
    la      a1, msg_console
    li      a2, 24
    ecall

    /* Independently probe whether ttyS0 is backed by the serial driver. */
    li      a7, 56              /* openat */
    li      a0, -100            /* AT_FDCWD */
    la      a1, tty_path
    li      a2, 1               /* O_WRONLY */
    li      a3, 0
    ecall
    bltz    a0, tty_failed

    mv      t0, a0
    li      a7, 64              /* write */
    mv      a0, t0
    la      a1, msg_tty
    li      a2, 26
    ecall
    j       idle

tty_failed:
    li      a7, 64              /* write */
    li      a0, 1
    la      a1, msg_tty_fail
    li      a2, 25
    ecall

idle:
    li      a7, 101             /* nanosleep */
    la      a0, sleep_ts
    li      a1, 0
    ecall
    j       idle

    .section .rodata
msg_console:
    .ascii "NETPROBE_STATIC_CONSOLE\n"
    .equ msg_console_len, 24
msg_tty:
    .ascii "NETPROBE_STATIC_TTY_READY\n"
    .equ msg_tty_len, 26
msg_tty_fail:
    .ascii "NETPROBE_STATIC_TTY_FAIL\n"
    .equ msg_tty_fail_len, 25
tty_path:
    .asciz "/dev/ttyS0"

    .section .data
    .align 3
sleep_ts:
    .quad 60
    .quad 0
