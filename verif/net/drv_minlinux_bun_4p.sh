#!/usr/bin/env bash
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
# Build the fast minlinux + riscv64 Bun 4-port multi-speed (1G/2.5G/5G/10G)
# firmware payload for T2 RTL validation. Uses tinyconfig + FAST_* kernel
# patches + NO_OPENSBI_PRINTS/FAST_OPENSBI_MEM to reach userspace ~10x faster
# than full OpenWrt zboot while exercising real Linux virtio-net + PLIC IRQs
# 12..15 + riscv64 Bun netvalidate.ts.
set -euo pipefail
D=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

export OUT=${MINLINUX_OUT:-/opt/testharness/runs/minlinux-bun-4p}
export BUN_SUPPORT=1
export INIT_SCRIPT=${INIT_SCRIPT:-$D/netvalidate_init.sh}
export JOBS=${JOBS:-8}
bash "$D/build_minlinux_netprobe.sh"

export OUT=${FW_OUT:-/opt/testharness/runs/fw4p-minlinux-bun/output}
export PAYLOAD=${MINLINUX_OUT:-/opt/testharness/runs/minlinux-bun-4p}/build/arch/riscv/boot/Image
export DTS_DIR=${DTS_DIR:-/opt/testharness/hyp8dts}
export EXT_INITRD=${EXT_INITRD:-/opt/testharness/bun-rootfs-4p.cpio}
export MEMORY_SIZE=${MEMORY_SIZE:-0x10000000}
export FDT_ADDR=${FDT_ADDR:-0x88000000}
export NET_NUM_PORTS=${NET_NUM_PORTS:-4}
export DEFAULT_BLACKLIST=0
export PATCH_INITRAMFS=0
export UNPACK_INITRAMFS=1
export DROP_EXTERNAL_INITRD=1
export EARLYCON=1
export QUIET_BOOT=0
export NET_STACK=1
export NO_OPENSBI_PRINTS=1
export FAST_OPENSBI_MEM=1
export FAST_OPENSBI_COMPILE=1
export FAST_OPENSBI_FDT=1
export MINIMAL_OPENSBI_DRIVERS=1
bash "$D/build_netprobe_fw.sh"
