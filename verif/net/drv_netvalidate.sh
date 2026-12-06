#!/usr/bin/env bash
# driver: bun-in-guest networking validation witness. Boots the fast probe
# kernel with the bun runtime + TypeScript validation suite appended as an
# external initrd (see EXT_INITRD in build_netprobe_fw.sh), then executes
# netvalidate.ts inside the guest under the riscv64 bun interpreter.
set -euo pipefail
D=$(dirname "${BASH_SOURCE[0]}")
export OUT=/opt/testharness/runs/fw1cpu-netvalidate/output
export PATCH_INITRAMFS=1
export INIT_SCRIPT=$D/netvalidate_init.sh
export EXT_INITRD=${EXT_INITRD:-/opt/testharness/bun-rootfs.cpio}
export MEMORY_SIZE=0x10000000
export DTS_DIR=${DTS_DIR:-/opt/testharness/hyp8dts}
export FDT_ADDR=0x88000000
export EARLYCON=1
export DROP_EXTERNAL_INITRD=1
export INITCALL_DEBUG=0
export QUIET_BOOT=1
export NET_STACK=1
bash "$D/build_netprobe_fw.sh"
