#!/usr/bin/env bash
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
# Build the small raw Linux Image used by the hyp8 virtio-net packet probe.
#
# The OpenWrt payload is a full-featured zboot/EFI kernel whose decompression
# and driver initialization dominate RTL simulation time. This script instead
# builds a tinyconfig-derived virtio-mmio kernel directly from the cached
# upstream Linux tarball and embeds only the probe initramfs. It is intended
# for validation evidence generation, not as a product kernel configuration.
#
# Environment:
#   OUT                 output directory (required)
#   KERNEL_TARBALL      upstream Linux tarball
#   KERNEL_VERSION      kernel version embedded in the tarball (default 6.6.93)
#   OPENWRT_ROOT        OpenWrt target root containing BusyBox/musl runtime
#   KERNEL_CROSS_COMPILE target cross-compiler prefix
#   INIT_SCRIPT         probe init script (default: netprobe_packet_init.sh)
#   JOBS                parallel build jobs (default 8)
set -euo pipefail

NET_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
OUT=${OUT:?set OUT to the minimal-kernel output directory}
KERNEL_VERSION=${KERNEL_VERSION:-6.6.93}
KERNEL_TARBALL=${KERNEL_TARBALL:-/opt/testharness/cache/openwrt-norand/dl/linux-${KERNEL_VERSION}.tar.xz}
OPENWRT_ROOT=${OPENWRT_ROOT:-/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/root-sifiveu}
KERNEL_CROSS_COMPILE=${KERNEL_CROSS_COMPILE:-/opt/testharness/cache/openwrt-norand/staging_dir/toolchain-riscv64_riscv64_gcc-13.3.0_musl/bin/riscv64-openwrt-linux-}
INIT_SCRIPT=${INIT_SCRIPT:-$NET_DIR/netprobe_packet_init.sh}
JOBS=${JOBS:-8}

SRC_PARENT=$OUT/src
SRC=$SRC_PARENT/linux-$KERNEL_VERSION
BUILD=$OUT/build
INITRAMFS=$OUT/initramfs
mkdir -p "$SRC_PARENT" "$BUILD"

test -s "$KERNEL_TARBALL"
test -x "$OPENWRT_ROOT/bin/busybox"
test -s "$OPENWRT_ROOT/lib/libc.so"
test -s "$OPENWRT_ROOT/lib/libgcc_s.so.1"
test -s "$INIT_SCRIPT"
test -x "${KERNEL_CROSS_COMPILE}gcc"

if [[ ! -d $SRC ]]; then
  tar -xf "$KERNEL_TARBALL" -C "$SRC_PARENT"
fi

rm -rf "$INITRAMFS"
mkdir -p "$INITRAMFS/bin" "$INITRAMFS/sbin" "$INITRAMFS/lib" \
  "$INITRAMFS/proc" "$INITRAMFS/sys" "$INITRAMFS/dev"
cp -a "$OPENWRT_ROOT/bin/busybox" "$INITRAMFS/bin/busybox"
ln -s busybox "$INITRAMFS/bin/sh"
ln -s busybox "$INITRAMFS/bin/ping"
ln -s ../bin/busybox "$INITRAMFS/sbin/ifconfig"
ln -s ../bin/busybox "$INITRAMFS/sbin/ip"
cp -a "$OPENWRT_ROOT/lib/libc.so" "$OPENWRT_ROOT/lib/libgcc_s.so.1" "$INITRAMFS/lib/"
ln -s libc.so "$INITRAMFS/lib/ld-musl-riscv64.so.1"
cp "$INIT_SCRIPT" "$INITRAMFS/init"
chmod +x "$INITRAMFS/init"

cd "$SRC"
make O="$BUILD" ARCH=riscv tinyconfig >/dev/null
cfg="scripts/config --file $BUILD/.config"
$cfg -e 64BIT -e ARCH_RV64I -e MMU -e SOC_VIRT -e RISCV_SBI
$cfg -e PRINTK -e TTY -e SERIAL_8250 -e SERIAL_8250_CONSOLE \
  -e SERIAL_OF_PLATFORM -e SERIAL_EARLYCON_RISCV_SBI
$cfg -e BLK_DEV_INITRD -e DEVTMPFS -e DEVTMPFS_MOUNT -e PROC_FS -e SYSFS \
  -e BINFMT_SCRIPT -e FUTEX -e EPOLL
$cfg -e NET -e PACKET -e UNIX -e INET -e NETDEVICES \
  -e VIRTIO_MENU -e VIRTIO_MMIO -e VIRTIO_NET
$cfg -e EXPERT -e CC_OPTIMIZE_FOR_PERFORMANCE \
  -d CC_OPTIMIZE_FOR_SIZE -d DEBUG_KERNEL -d EFI -d EFI_STUB \
  -d SMP -d MODULES -d PCI -d IPV6 -d VT -d INPUT -d USB -d SCSI \
  -d DRM -d SOUND -d WLAN -d ETHERNET
$cfg --set-str INITRAMFS_SOURCE "$INITRAMFS"
make O="$BUILD" ARCH=riscv CROSS_COMPILE="$KERNEL_CROSS_COMPILE" olddefconfig >/dev/null
make O="$BUILD" ARCH=riscv CROSS_COMPILE="$KERNEL_CROSS_COMPILE" \
  -j"$JOBS" Image >"$BUILD/build.log" 2>&1

IMAGE=$BUILD/arch/riscv/boot/Image
test -s "$IMAGE"
sha256sum "$IMAGE" >"$OUT/image.sha256"
cp "$BUILD/.config" "$OUT/config"
printf 'built %s\n' "$IMAGE"
ls -lh "$IMAGE" "$OUT/image.sha256" "$OUT/config"
