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
ENABLE_PRINTK=${ENABLE_PRINTK:-1}
FAST_LINUX_FDT=${FAST_LINUX_FDT:-1}
STATIC_PROBE_INIT=${STATIC_PROBE_INIT:-0}
STATIC_NET_PROBE=${STATIC_NET_PROBE:-0}
STATIC_NET_REQUIRE_SPEED1000=${STATIC_NET_REQUIRE_SPEED1000:-0}
FAST_LINUX_RANDOM=${FAST_LINUX_RANDOM:-1}
FAST_UNALIGNED_PROBE=${FAST_UNALIGNED_PROBE:-1}
BUN_SUPPORT=${BUN_SUPPORT:-0}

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

if [[ $FAST_LINUX_FDT != 0 ]]; then
  python3 - "$SRC/lib" <<'PYFDT'
import pathlib, sys
for path in pathlib.Path(sys.argv[1]).glob('fdt*.c'):
    text = path.read_text()
    if '../scripts/dtc/libfdt/' not in text or 'FDT_ASSUME_MASK' in text:
        continue
    path.write_text('#define FDT_ASSUME_MASK 0xff\n' + text)
    print('fast-libfdt', path)
PYFDT
fi

if [[ $FAST_LINUX_RANDOM != 0 ]]; then
  python3 - "$SRC/drivers/char/random.c" <<'PYRANDOM'
import pathlib, sys
path = pathlib.Path(sys.argv[1])
text = path.read_text()
if 'G6LC validation fast random output' not in text:
    start = text.index('static void _get_random_bytes(void *buf, size_t len)')
    end_marker = '\n/*\n * This returns random bytes in arbitrary quantities.'
    end = text.index(end_marker, start)
    replacement = '''static void _get_random_bytes(void *buf, size_t len)
{
	/* G6LC validation fast random output: deterministic filler is sufficient
	 * for MAC/interface generation in the RTL probe and avoids spending
	 * millions of simulated cycles in entropy code. This patch is private to
	 * the validation kernel build and is not suitable for production.
	 */
	memset(buf, 0x5a, len);
}'''
    text = text[:start] + replacement + text[end:]
if 'G6LC validation fast random mix' not in text:
    needle = '''static void _mix_pool_bytes(const void *buf, size_t len)
{
	blake2s_update(&input_pool.hash, buf, len);
}
'''
    replacement = '''static void _mix_pool_bytes(const void *buf, size_t len)
{
	/* G6LC validation fast random mix: entropy accumulation is unnecessary
	 * because output generation is deterministic in this private RTL kernel.
	 */
	(void)buf;
	(void)len;
}
'''
    if needle not in text:
        raise SystemExit('random mix needle missing')
    text = text.replace(needle, replacement, 1)
if 'G6LC validation fast random extract' not in text:
    start = text.index('\nstatic void extract_entropy(void *buf, size_t len)\n{') + 1
    end_marker = '\n#define credit_init_bits(bits)'
    end = text.index(end_marker, start)
    replacement = '''static void extract_entropy(void *buf, size_t len)
{
	/* G6LC validation fast random extract: use fixed bytes rather than the
	 * validation-irrelevant HKDF/BLAKE2s entropy extraction path.
	 */
	memset(buf, 0x5a, len);
}
'''
    text = text[:start] + replacement + text[end:]
path.write_text(text)
print('fast-random', path)
PYRANDOM
fi

if [[ $FAST_UNALIGNED_PROBE != 0 ]]; then
  python3 - "$SRC/arch/riscv/kernel/cpufeature.c" <<'PYUNALIGNED'
import pathlib, sys
path = pathlib.Path(sys.argv[1])
text = path.read_text()
needle = 'void check_unaligned_access(int cpu)\n{\n'
if 'G6LC validation skip unaligned benchmark' not in text:
    text = text.replace(needle, needle + '\t/* G6LC validation skip unaligned benchmark: deterministic RTL cost. */\n\treturn;\n', 1)
    path.write_text(text)
print('fast-unaligned-probe', path)
PYUNALIGNED
fi

rm -rf "$INITRAMFS"
mkdir -p "$INITRAMFS/bin" "$INITRAMFS/sbin" "$INITRAMFS/lib" \
  "$INITRAMFS/proc" "$INITRAMFS/sys" "$INITRAMFS/dev"
if [[ $STATIC_NET_PROBE == 0 ]]; then
  cp -a "$OPENWRT_ROOT/bin/busybox" "$INITRAMFS/bin/busybox"
  ln -s busybox "$INITRAMFS/bin/sh"
  ln -s busybox "$INITRAMFS/bin/ping"
  ln -s ../bin/busybox "$INITRAMFS/sbin/ifconfig"
  ln -s ../bin/busybox "$INITRAMFS/sbin/ip"
  cp -a "$OPENWRT_ROOT/lib/libc.so" "$OPENWRT_ROOT/lib/libgcc_s.so.1" "$INITRAMFS/lib/"
  ln -s libc.so "$INITRAMFS/lib/ld-musl-riscv64.so.1"
fi
if [[ $STATIC_NET_PROBE != 0 ]]; then
  speed_flags=()
  if [[ $STATIC_NET_REQUIRE_SPEED1000 != 0 ]]; then
    speed_flags+=(-DNETPROBE_REQUIRE_SPEED1000=1)
  fi
  "${KERNEL_CROSS_COMPILE}gcc" -nostdlib -static -ffreestanding -fno-pic -fno-stack-protector -O2 \
    "${speed_flags[@]}" -Wl,-e,_start -Wl,--build-id=none -o "$INITRAMFS/init" "$NET_DIR/netprobe_static_netinit.c"
elif [[ $STATIC_PROBE_INIT != 0 ]]; then
  "${KERNEL_CROSS_COMPILE}gcc" -nostdlib -static -Wl,-e,_start -Wl,--build-id=none \
    -o "$INITRAMFS/init" "$NET_DIR/netprobe_static_init.S"
else
  cp "$INIT_SCRIPT" "$INITRAMFS/init"
fi
chmod +x "$INITRAMFS/init"
INITRAMFS_LIST=$OUT/initramfs.list
cat >"$INITRAMFS_LIST" <<EOF
dir /bin 0755 0 0
dir /sbin 0755 0 0
dir /lib 0755 0 0
dir /proc 0755 0 0
dir /sys 0755 0 0
dir /dev 0755 0 0
nod /dev/console 0600 0 0 c 5 1
nod /dev/kmsg 0666 0 0 c 1 11
nod /dev/null 0666 0 0 c 1 3
nod /dev/mem 0660 0 0 c 1 1
nod /dev/ttyS0 0666 0 0 c 4 64
file /init $INITRAMFS/init 0755 0 0
file /bin/busybox $INITRAMFS/bin/busybox 0755 0 0
slink /bin/sh busybox 0755 0 0
slink /bin/ping busybox 0755 0 0
slink /bin/mount busybox 0755 0 0
slink /bin/ls busybox 0755 0 0
slink /bin/grep busybox 0755 0 0
slink /bin/cat busybox 0755 0 0
slink /bin/mkdir busybox 0755 0 0
slink /bin/sleep busybox 0755 0 0
slink /bin/rm busybox 0755 0 0
slink /bin/dmesg busybox 0755 0 0
slink /bin/wc busybox 0755 0 0
slink /bin/sort busybox 0755 0 0
slink /bin/tr busybox 0755 0 0
slink /sbin/ifconfig ../bin/busybox 0755 0 0
slink /sbin/ip ../bin/busybox 0755 0 0
slink /sbin/arp ../bin/busybox 0755 0 0
file /lib/libc.so $INITRAMFS/lib/libc.so 0755 0 0
file /lib/libgcc_s.so.1 $INITRAMFS/lib/libgcc_s.so.1 0755 0 0
slink /lib/ld-musl-riscv64.so.1 libc.so 0755 0 0
EOF
if [[ $STATIC_NET_PROBE != 0 ]]; then
  grep -v -E 'busybox|/bin/sh|/bin/ping|sbin/ifconfig|sbin/ip|/lib/' "$INITRAMFS_LIST" >"$INITRAMFS_LIST.tmp"
  mv "$INITRAMFS_LIST.tmp" "$INITRAMFS_LIST"
fi

cd "$SRC"
make O="$BUILD" ARCH=riscv tinyconfig >/dev/null
cfg="scripts/config --file $BUILD/.config"
$cfg -e 64BIT -e ARCH_RV64I -e MMU -e SOC_VIRT -e RISCV_SBI -e RISCV_SBI_V01 -e FPU
if [[ $ENABLE_PRINTK != 0 ]]; then
  $cfg -e PRINTK
else
  $cfg -d PRINTK
fi
$cfg -e TTY -e SERIAL_8250 -e SERIAL_8250_CONSOLE \
  -e SERIAL_OF_PLATFORM -e SERIAL_EARLYCON_RISCV_SBI \
  -d SERIAL_8250_DEPRECATED_OPTIONS \
  --set-val SERIAL_8250_NR_UARTS 1 --set-val SERIAL_8250_RUNTIME_UARTS 1
$cfg -e BLK_DEV_INITRD -e PROC_FS \
  -e BINFMT_ELF -e BINFMT_SCRIPT -e FUTEX -e EPOLL -d SYSFS -d DEVTMPFS -d DEVTMPFS_MOUNT -d SYSCTL -d PROC_SYSCTL -d KOBJECT_UEVENT -e DEVMEM -d STRICT_DEVMEM -d IO_STRICT_DEVMEM
$cfg -e NET -e INET -e NETDEVICES \
  -e VIRTIO_MENU -e VIRTIO_MMIO -e VIRTIO_NET
if [[ $BUN_SUPPORT != 0 ]]; then
  $cfg -e SYSFS -e DEVTMPFS -e DEVTMPFS_MOUNT -e SYSCTL -e PROC_SYSCTL \
    -e UNIX -e EVENTFD -e SIGNALFD -e TIMERFD -e INOTIFY_USER \
    -e SHMEM -e TMPFS -e MULTIUSER -e ANON_INODES -e POSIX_TIMERS \
    -e HIGH_RES_TIMERS -e FILE_LOCKING -e ADVISE_SYSCALLS
fi
$cfg -e INITRAMFS_COMPRESSION_NONE   -d INITRAMFS_COMPRESSION_GZIP -d INITRAMFS_COMPRESSION_BZIP2   -d INITRAMFS_COMPRESSION_LZMA -d INITRAMFS_COMPRESSION_XZ   -d INITRAMFS_COMPRESSION_LZO -d INITRAMFS_COMPRESSION_LZ4   -d INITRAMFS_COMPRESSION_ZSTD   -d RD_GZIP -d RD_BZIP2 -d RD_LZMA -d RD_XZ -d RD_LZO -d RD_LZ4 -d RD_ZSTD
$cfg -e EXPERT -e KALLSYMS -e CC_OPTIMIZE_FOR_PERFORMANCE \
  -d CC_OPTIMIZE_FOR_SIZE -d DEBUG_KERNEL -d EFI -d EFI_STUB \
  -d SMP -d MODULES -d PCI -d IPV6 -d VT -d INPUT -d USB -d SCSI \
  -d DRM -d SOUND -d WLAN -d ETHERNET -d INET_DIAG -d UNIX98_PTYS \
  -d NETWORK_FILESYSTEMS -d BPF -d PACKET -d UNIX -d INIT_STACK_ALL_ZERO -e INIT_STACK_NONE
$cfg --set-str INITRAMFS_SOURCE "$INITRAMFS_LIST"
make O="$BUILD" ARCH=riscv CROSS_COMPILE="$KERNEL_CROSS_COMPILE" olddefconfig >/dev/null
make O="$BUILD" ARCH=riscv CROSS_COMPILE="$KERNEL_CROSS_COMPILE" \
  -j"$JOBS" Image >"$BUILD/build.log" 2>&1

IMAGE=$BUILD/arch/riscv/boot/Image
test -s "$IMAGE"
sha256sum "$IMAGE" >"$OUT/image.sha256"
cp "$BUILD/.config" "$OUT/config"
printf 'built %s\n' "$IMAGE"
ls -lh "$IMAGE" "$OUT/image.sha256" "$OUT/config"
