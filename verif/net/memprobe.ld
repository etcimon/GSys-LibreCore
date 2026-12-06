/* Copyright (c) 2026 Etienne Cimon
 * SPDX-License-Identifier: MIT */
OUTPUT_ARCH("riscv")
ENTRY(_start)
SECTIONS
{
  . = 0x80000000;
  .text : {
    *(.text.entry)
    *(.text)
    *(.text.*)
  }
  . = ALIGN(16);
  .rodata : { *(.rodata) *(.rodata.*) *(.srodata*) }
  . = ALIGN(16);
  .data : { *(.data) *(.data.*) *(.sdata*) }
  . = ALIGN(16);
  .bss : { *(.bss) *(.bss.*) *(.sbss*) *(COMMON) }
  /DISCARD/ : { *(.comment) *(.note*) *(.eh_frame*) }
}
