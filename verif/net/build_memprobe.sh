#!/usr/bin/env bash
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
# Build the bare-metal memory probe ELF. Run on the harness (riscv-none-elf toolchain).
set -euo pipefail
CC=${CC:-riscv-none-elf-gcc}
OUT=${OUT:-/tmp/memprobe}
D=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
mkdir -p "$OUT"
"$CC" -O2 -march=rv64imac_zicsr -mabi=lp64 -mcmodel=medany -nostdlib -ffreestanding \
  -T "$D/memprobe.ld" -o "$OUT/memprobe.elf" "$D/memprobe_entry.S" "$D/memprobe.c"
"$CC" -print-prog-name=objdump >/dev/null 2>&1 || true
echo built "$OUT/memprobe.elf"
