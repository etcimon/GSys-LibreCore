#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Apply validation-only OpenSBI probe patches to a private source copy."""

import argparse
import re
from pathlib import Path


def patch_fw_options(fw_path: Path) -> None:
    text = fw_path.read_text()
    nl = chr(10)
    needle = "fw_options:" + nl + "	add	a0, zero, zero"
    if needle in text:
        fw_path.write_text(text.replace(needle, "fw_options:" + nl + "	li	a0, 1", 1))


def patch_boot_prints(init_path: Path) -> None:
    text = init_path.read_text()
    marker = "scratch->options |= SBI_SCRATCH_NO_BOOT_PRINTS"
    if marker in text:
        return
    needle = "static void __noreturn init_coldboot(struct sbi_scratch *scratch, u32 hartid)\n{\n\tint rc;"
    if needle not in text:
        raise SystemExit("init_coldboot needle missing")
    text = text.replace(needle, needle + "\n\t" + marker + ";", 1)
    init_path.write_text(text)


def replace_function(text: str, name: str, replacement: str) -> str:
    pattern = re.compile(
        r"void \*sbi_" + name + r"\([^)]*\)\n\{(?:[^{}]|\{[^{}]*\})*\n\}",
        re.MULTILINE,
    )
    match = pattern.search(text)
    if not match:
        raise SystemExit(f"sbi_{name} body missing")
    return text[: match.start()] + replacement + text[match.end() :]


def patch_fast_mem(string_path: Path) -> None:
    text = string_path.read_text()
    if "probe word-wise memset" in text:
        return
    memset = r'''void *sbi_memset(void *s, int c, size_t count)
{
	/* probe word-wise memset: functionally identical, fewer retired instructions */
	unsigned char *d = s;
	unsigned long word = (unsigned char)c;

	word |= word << 8;
	word |= word << 16;
#if __riscv_xlen == 64
	word |= word << 32;
#endif
	while (count && ((unsigned long)d & (sizeof(word) - 1))) {
		*d++ = (unsigned char)c;
		count--;
	}
	while (count >= sizeof(word)) {
		*(unsigned long *)d = word;
		d += sizeof(word);
		count -= sizeof(word);
	}
	while (count) {
		*d++ = (unsigned char)c;
		count--;
	}
	return s;
}'''
    memcpy = r'''void *sbi_memcpy(void *dest, const void *src, size_t count)
{
	unsigned char *d = dest;
	const unsigned char *s = src;

	if ((((unsigned long)d) ^ ((unsigned long)s)) & (sizeof(unsigned long) - 1))
		goto byte_copy;
	while (count && ((unsigned long)d & (sizeof(unsigned long) - 1))) {
		*d++ = *s++;
		count--;
	}
	while (count >= sizeof(unsigned long)) {
		*(unsigned long *)d = *(const unsigned long *)s;
		d += sizeof(unsigned long);
		s += sizeof(unsigned long);
		count -= sizeof(unsigned long);
	}
byte_copy:
	while (count) {
		*d++ = *s++;
		count--;
	}
	return dest;
}'''
    text = replace_function(text, "memset", memset)
    text = replace_function(text, "memcpy", memcpy)
    string_path.write_text(text)


def patch_fast_build(makefile_path: Path) -> None:
    text = makefile_path.read_text()
    needle = "CFLAGS		+=	-fno-omit-frame-pointer -fno-optimize-sibling-calls"
    if needle in text:
        text = text.replace(needle, "CFLAGS		+=	-fomit-frame-pointer", 1)
        makefile_path.write_text(text)


def patch_fast_fdt(makefile_path: Path) -> None:
    """Reduce validation-only libfdt checking for a known-good generated DTB."""
    text = makefile_path.read_text()
    marker = "CFLAGS		+=	-DFDT_ASSUME_MASK=0xff"
    if marker not in text:
        fast_needle = "CFLAGS		+=	-fomit-frame-pointer"
        original = "CFLAGS		+=	-fno-omit-frame-pointer -fno-optimize-sibling-calls"
        if fast_needle in text:
            text = text.replace(fast_needle, fast_needle + "\n" + marker, 1)
        elif original in text:
            text = text.replace(original, original + "\n" + marker, 1)
        else:
            raise SystemExit("OpenSBI CFLAGS needle missing")
        makefile_path.write_text(text)



def patch_nolock_console(console_path: Path) -> None:
    """Drop the console_out_lock around OpenSBI print paths.

    Validation-only: on a single-hart model the spinlock can never
    contendedly block — unless a nested print re-enters while an outer
    print holds the lock (trap dump inside a print), which deadlocks the
    boot forever with zero outward evidence. Removing the lock converts
    that silent deadlock into interleaved-but-completing output, exposing
    the trap evidence the campaign needs. Worst case is garbled lines.
    """
    text = console_path.read_text()
    marker = "nolock-console"
    if marker in text:
        return
    needle = '\tspin_lock(&console_out_lock);\n'
    replacement = '\t/* ' + marker + ': lock elided */\n'
    needle_u = '\tspin_unlock(&console_out_lock);\n'
    replacement_u = '\t/* ' + marker + ': unlock elided */\n'
    if needle not in text and needle_u not in text:
        raise SystemExit("console_out_lock needles missing")
    text = text.replace(needle, replacement)
    text = text.replace(needle_u, replacement_u)
    # With every use elided the lock variable itself becomes an unused
    # variable, which this tree compiles with -Werror; drop the definition.
    import re as _re
    text = _re.sub(
        r"^static spinlock_t console_out_lock\s*= SPIN_LOCK_INITIALIZER;$",
        "/* nolock-console: lock variable elided */",
        text,
        count=1,
        flags=_re.MULTILINE,
    )
    console_path.write_text(text)


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("opensbi", type=Path)
    parser.add_argument("--no-boot-prints", action="store_true")
    parser.add_argument("--fast-mem", action="store_true")
    parser.add_argument("--fast-build", action="store_true")
    parser.add_argument("--fast-fdt", action="store_true")
    parser.add_argument("--nolock-console", action="store_true")
    args = parser.parse_args()
    if args.no_boot_prints:
        patch_fw_options(args.opensbi / "firmware/fw_payload.S")
        patch_boot_prints(args.opensbi / "lib/sbi/sbi_init.c")
    if args.fast_mem:
        patch_fast_mem(args.opensbi / "lib/sbi/sbi_string.c")
    if args.fast_build:
        patch_fast_build(args.opensbi / "Makefile")
    if args.fast_fdt:
        patch_fast_fdt(args.opensbi / "Makefile")
    if args.nolock_console:
        patch_nolock_console(args.opensbi / "lib/sbi/sbi_console.c")


if __name__ == "__main__":
    main()
