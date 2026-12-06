#!/usr/bin/env bash
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
# Build the reduced-initcall Linux/OpenSBI firmware payload used for the
# virtio-net probe witness. Run this on a host with the OpenWrt kernel payload,
# OpenSBI source tree, device-tree compiler, and bare-metal RISC-V toolchain.
#
# Environment:
#   OUT             output directory for fw_payload.elf and generated DTS/DTB
#   DTS_DIR         directory containing g6lc-hyp8-linux.dts/platform.dtsi
#   OPENSBI_DIR     OpenSBI source tree
#   PAYLOAD         Linux kernel payload binary
#   CROSS_COMPILE   bare-metal RISC-V compiler prefix
#   EXTRA_BLACKLIST extra comma-separated initcall blacklist entries
#   PATCH_INITRAMFS patch payload /init to print virtio-net evidence (default 0)
#   INIT_SCRIPT    optional replacement init script for PATCH_INITRAMFS=1
#   NET_STACK      retain the IPv4 initcall needed for packet evidence (default 0)
#   QUIET_BOOT     suppress informational kernel console output (default 0)
#   UNPACK_INITRAMFS do not blacklist populate_rootfs (default: PATCH_INITRAMFS)
#   DEFAULT_BLACKLIST use the OpenWrt-derived broad initcall blacklist (default 1)
#   SRC            repository/closure root for DTS inputs when executed outside the repo
#   MEMORY_SIZE    probe DRAM bytes in hex (default 0x10000000)
#   FDT_ADDR       OpenSBI payload FDT address, or "embedded" to use the FDT linked into OpenSBI (default 0x88000000)
#   NO_OPENSBI_PRINTS patch a private OpenSBI copy to suppress boot-banner printing (default 0)
#   DROP_EXTERNAL_INITRD remove stale linux,initrd-start/end properties (default: PATCH_INITRAMFS)
#   FAST_OPENSBI_MEM patch the private OpenSBI copy with word-wise memset/memcpy (default: NO_OPENSBI_PRINTS)
#   FAST_OPENSBI_COMPILE omit frame-pointer/sibling-call inhibition in the private copy (default: FAST_OPENSBI_MEM)
#   FAST_OPENSBI_FDT assume the generated probe DTB is valid in private libfdt (default: FAST_OPENSBI_MEM)
#   MINIMAL_OPENSBI_DRIVERS probe only PLIC, MTIMER, and 8250 UART FDT drivers (default: FAST_OPENSBI_MEM)
#   OPENSBI_RISCV_ISA OpenSBI ISA string (default rv64imafdc_zicsr_zifencei)
#   EARLYCON      retain earlycon=sbi (default 1, or 0 with QUIET_BOOT=1)
#   NET_NUM_PORTS virtio-mmio port count for multi-port endpoint models (default 1)
set -euo pipefail

NET_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$NET_DIR/../.." && pwd)
SRC=${SRC:-$ROOT}
OUT=${OUT:?set OUT to the firmware output directory}
DTS_DIR=${DTS_DIR:-$SRC/verif/regress/remote/hyp8}
OPENSBI_DIR=${OPENSBI_DIR:-/opt/testharness/runs/hyp8-net-coherent-firmware2/output/opensbi}
PAYLOAD=${PAYLOAD:-/opt/testharness/runs/hyp8-net-coherent-firmware2/output/inputs/linux-payload.bin}
CROSS_COMPILE=${CROSS_COMPILE:-/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-}
EXTRA_BLACKLIST=${EXTRA_BLACKLIST:-}
TOHOST_ADDR=${TOHOST_ADDR:-}
INITCALL_DEBUG=${INITCALL_DEBUG:-1}
PATCH_INITRAMFS=${PATCH_INITRAMFS:-0}
NET_STACK=${NET_STACK:-0}
INIT_SCRIPT=${INIT_SCRIPT:-}
if [[ -z $INIT_SCRIPT && $NET_STACK != 0 && -f $NET_DIR/netprobe_packet_init.sh ]]; then
  INIT_SCRIPT=$NET_DIR/netprobe_packet_init.sh
fi
QUIET_BOOT=${QUIET_BOOT:-0}
UNPACK_INITRAMFS=${UNPACK_INITRAMFS:-$PATCH_INITRAMFS}
DEFAULT_BLACKLIST=${DEFAULT_BLACKLIST:-1}
FAST_INITCALL_BLACKLIST=${FAST_INITCALL_BLACKLIST:-0}
JOBS=${JOBS:-2}
MEMORY_SIZE=${MEMORY_SIZE:-0x10000000}
FDT_ADDR=${FDT_ADDR:-0x88000000}
NO_OPENSBI_PRINTS=${NO_OPENSBI_PRINTS:-0}
DROP_EXTERNAL_INITRD=${DROP_EXTERNAL_INITRD:-$PATCH_INITRAMFS}
FAST_OPENSBI_MEM=${FAST_OPENSBI_MEM:-$NO_OPENSBI_PRINTS}
FAST_OPENSBI_COMPILE=${FAST_OPENSBI_COMPILE:-$FAST_OPENSBI_MEM}
FAST_OPENSBI_FDT=${FAST_OPENSBI_FDT:-$FAST_OPENSBI_MEM}
MINIMAL_OPENSBI_DRIVERS=${MINIMAL_OPENSBI_DRIVERS:-$FAST_OPENSBI_MEM}
OPENSBI_PLATFORM=${OPENSBI_PLATFORM:-generic}
SKIP_OPENSBI_FDT_FIXUPS=${SKIP_OPENSBI_FDT_FIXUPS:-$NO_OPENSBI_PRINTS}
OPENSBI_RISCV_ISA=${OPENSBI_RISCV_ISA:-rv64imafdc_zicsr_zifencei}
if [[ -z ${EARLYCON+x} ]]; then
  if [[ $QUIET_BOOT != 0 ]]; then EARLYCON=0; else EARLYCON=1; fi
fi
if [[ $FAST_INITCALL_BLACKLIST != 0 ]]; then
  fast_iblist='uid_cache_init,param_sysfs_init,user_namespace_sysctl_init,oom_init,register_cpu_capacity_sysctl,efisubsys_init,netdev_genl_init,ethnl_init,nexthop_init,vsprintf_init_hashval,proc_cmdline_init,proc_consoles_init,proc_cpuinfo_init,proc_devices_init,proc_interrupts_init,proc_loadavg_init,proc_meminfo_init,proc_stat_init,proc_uptime_init,proc_version_init,proc_softirqs_init,proc_page_init,sysctl_core_init,eth_offload_init,ipv4_offload_init,ipv6_offload_init,af_unix_init,register_kernel_offset_dumper,proc_execdomains_init,ioresources_init,timekeeping_init_ops,init_clocksource_sysfs,init_timer_list_procfs,alarmtimer_init,clockevents_init_sysfs,sched_clock_syscore_init,utsname_sysctl_init,proc_vmalloc_init,proc_filesystems_init,start_dirtytime_writeback,blake2s_mod_init,simple_pm_bus_driver_init,of_fixed_factor_clk_driver_init,of_fixed_clk_driver_init,gpio_clk_driver_init,pty_init,random_sysctls_init,topology_sysfs_init,cacheinfo_sysfs_init,blackhole_netdev_init,net_failover_init,syscon_reboot_driver_init,syscon_poweroff_register,esrt_sysfs_init,sock_diag_init,failover_init,gre_offload_init,sysctl_ipv4_init,cubictcp_register,packet_init,kernel_do_mounts_initrd_sysctls_init,kernel_panic_sysfs_init,kernel_panic_sysctls_init,kernel_exit_sysfs_init,kernel_exit_sysctls_init,param_sysfs_builtin_init,reboot_ksysfs_init,sched_core_sysctl_init,sched_fair_sysctl_init,sched_dl_sysctl_init,sched_rt_sysctl_init,printk_late_init,efi_shutdown_init,efi_earlycon_unmap_fb,of_fdt_raw_init,init_subsystem,bpf_kfunc_init,xdp_metadata_init,tcp_congestion_default,inet_blackhole_dev_init,of_platform_sync_state_init'
  if [[ -n $EXTRA_BLACKLIST ]]; then EXTRA_BLACKLIST="$EXTRA_BLACKLIST,$fast_iblist"; else EXTRA_BLACKLIST=$fast_iblist; fi
fi
# EXT_INITRD relies on stripping: injected linux,initrd-start/end must be the only ones.
export INITCALL_DEBUG QUIET_BOOT PATCH_INITRAMFS NET_STACK DROP_EXTERNAL_INITRD EARLYCON UNPACK_INITRAMFS DEFAULT_BLACKLIST

mkdir -p "$OUT"
if [[ $PATCH_INITRAMFS != 0 ]]; then
  PATCHED_PAYLOAD=$OUT/linux-payload-netprobe.bin
  patch_args=(--minimal "$PAYLOAD" "$PATCHED_PAYLOAD")
  if [[ -n $INIT_SCRIPT ]]; then patch_args+=(--init-script "$INIT_SCRIPT"); fi
  ${PYTHON:-python3} "$NET_DIR/patch_netprobe_initramfs.py" "${patch_args[@]}"
  PAYLOAD=$PATCHED_PAYLOAD
fi

# EXT_INITRD: append an uncompressed cpio archive to the payload image itself.
# OpenSBI loads the payload contiguously at 0x80200000, so the appended archive
# lands in DRAM right after the page-aligned kernel - no separate loading
# mechanism needed. The archive start/end are exposed to the kernel through
# linux,initrd-start/end in /chosen (injected below after the bootargs edit,
# which may strip stale properties). The kernel unpacks external initrds after
# the built-in initramfs, auto-detecting compression per chunk - uncompressed
# cpio is deliberate: decompression costs tens of cycles per byte on the
# simulated core, while memcpy of the archive costs a fraction of a cycle per
# byte.
if [[ -n ${EXT_INITRD:-} ]]; then
  COMBO=$OUT/linux-payload-with-initrd.bin
  ${PYTHON:-python3} - "$PAYLOAD" "$EXT_INITRD" "$COMBO" <<'PYCOMBO'
import struct, sys
from pathlib import Path
payload = Path(sys.argv[1]).read_bytes()
initrd = Path(sys.argv[2]).read_bytes()
# Raw RISC-V Linux Image header (offset +16: u64 image_size including .bss,
# offset +48: "RISCV\0\0\0"). Place EXT_INITRD past max(file_len, image_size)
# + 64 KiB guard so Linux never disables initrd for overlapping kernel .bss.
min_off = len(payload)
if len(payload) >= 64 and payload[48:53] == b'RISCV':
    img_size = struct.unpack('<Q', payload[16:24])[0]
    if img_size > min_off and img_size < 0x06000000:
        min_off = img_size + 0x10000
off = (min_off + 4095) & ~4095
pad = off - len(payload)
Path(sys.argv[3]).write_bytes(payload + b'\0' * pad + initrd)
start = 0x80200000 + off
end = start + len(initrd)
Path(sys.argv[3] + '.initrd-addrs').write_text(hex(start) + ' ' + hex(end))
print('initrd appended: start=%#x end=%#x size=%d (pad=%d)' % (start, end, len(initrd), pad))
PYCOMBO
  PAYLOAD=$COMBO
fi
DTS=$OUT/g6lc-hyp8-netprobe.dts
DTB=$OUT/g6lc-hyp8-netprobe.dtb
cp "$DTS_DIR/g6lc-hyp8-linux.dts" "$DTS"
cp "$DTS_DIR/g6lc-hyp8.dts" "$OUT/g6lc-hyp8.dts"
if [[ -n $TOHOST_ADDR ]]; then
  python3 - "$OUT/g6lc-hyp8.dts" "$TOHOST_ADDR" <<'PYMEMRES'
import sys
from pathlib import Path
p=Path(sys.argv[1]); text=p.read_text(); needle="/dts-v1/;\n"
if "/memreserve/" not in text:
    text=text.replace(needle, needle+"/memreserve/ "+sys.argv[2]+" 0x1000;\n", 1)
    p.write_text(text)
PYMEMRES
fi
python3 - "$DTS" "$DTS_DIR/g6lc-hyp8-platform.dtsi" "$OUT/g6lc-hyp8-platform.dtsi" "$MEMORY_SIZE" <<'PYMEM'
import os
import sys
from pathlib import Path
out = Path(sys.argv[3])
text = Path(sys.argv[2]).read_text()
old = "reg = <0x0 0x80000000 0x0 0x10000000>;"
new = "reg = <0x0 0x80000000 0x0 " + sys.argv[4] + ">;"
if old not in text:
    raise SystemExit("memory reg needle missing")
text = text.replace(old, new, 1)
# NET_NUM_PORTS>1 expands the single stock-ABI virtio-mmio slot into the
# ep64 per-port array: 0x200-byte slots at +0x200 stride above 0x30008000,
# PLIC source 12+port (irq_sources[11+port] in RTL). Port 0 already exists
# in the platform dtsi; only ports 1..N-1 are appended here. Requires a
# model built with the matching -GNetNumPorts override.
nports = int(os.environ.get("NET_NUM_PORTS", "1"), 0)
if nports > 1:
    needle = "        virtio_mmio@30008000 {\n            compatible = \"virtio,mmio\";\n            reg = <0x0 0x30008000 0x0 0x200>;\n            interrupt-parent = <&PLIC0>;\n            interrupts = <12>;\n        };\n"
    if needle not in text:
        raise SystemExit("virtio_mmio slot needle missing")
    extra = ""
    for port in range(1, nports):
        addr = 0x30008000 + port * 0x200
        extra += ("\n        virtio_mmio@%x {\n"
                  "            compatible = \"virtio,mmio\";\n"
                  "            reg = <0x0 0x%x 0x0 0x200>;\n"
                  "            interrupt-parent = <&PLIC0>;\n"
                  "            interrupts = <%d>;\n"
                  "        };\n") % (addr, addr, 12 + port)
    text = text.replace(needle, needle + extra, 1)
out.write_text(text)
PYMEM
DTS_DIR=$OUT

${PYTHON:-python3} - "$DTS" "$EXTRA_BLACKLIST" <<'PYDTS'
import os
import sys
from pathlib import Path
path = Path(sys.argv[1])
extra = sys.argv[2]
initcall_debug = os.environ.get("INITCALL_DEBUG", "1") not in ("0", "false", "False")
quiet_boot = os.environ.get("QUIET_BOOT", "0") not in ("0", "false", "False")
text = path.read_text()
old = 'console=ttyS0,115200 earlycon=sbi maxcpus=1 nokaslr rdinit=/init loglevel=7'
skip = ''
if os.environ.get('DEFAULT_BLACKLIST', '1') not in ('0', 'false', 'False'):
    skip = (
    'populate_rootfs,inet_init,inet6_init,packet_init,br_init,vlan_proto_init,'
    'phy_init,phylink_init,fixed_mdio_bus_init,usb_init,xhci_hcd_init,xhci_pci_init,'
    'ehci_pci_init,usb_storage_driver_init,virtio_pci_driver_init,virtio_blk_init,'
    'virtio_gpu_driver_init,virtio_console_init,gen_pci_driver_init,fu740_pcie_driver_init,'
    'xilinx_pcie_driver_init,pcie_portdrv_init,spi_nor_module_init,sifive_spi_driver_init,'
    'mmc_spi_driver_init,mmc_blk_init,ocores_i2c_driver_init,input_init,drm_core_init,'
    'fbmem_init,leds_init,ata_init,init_scsi,init_mtd,mtdblock_tr_init,'
    'sifive_gpio_driver_init,jent_mod_init,init_jffs2_fs,init_squashfs_fs,ext4_init_fs,'
    'pcrypt_init,pci_driver_init,pci_slot_init,pci_sysfs_init,pci_proc_init,pci_hotplug_init,shpcd_init,'
    'switchtec_init,serial_pci_driver_init,exar_pci_driver_init,of_platform_serial_driver_init,'
    'sifive_serial_init,macb_driver_init,cavium_ptp_driver_init,net_failover_init,'
    'failover_init,uio_init,uio_pdrv_genirq_init,ehci_hcd_init,xhci_hcd_init,'
    'goldfish_rtc_init,gpio_poweroff_driver_init,gpio_restart_driver_init,'
    'restart_poweroff_driver_init,syscon_reboot_driver_init,syscon_poweroff_driver_init,'
    'sifive_edac_init,mmc_pwrseq_simple_driver_init,mmc_pwrseq_emmc_driver_init,'
    'sdhci_drv_init,sdhci_pltfm_drv_init,sdhci_cdns_driver_init,led_pwm_driver_init,'
    'timer_led_trigger_init,ledtrig_disk_init,heartbeat_trig_init,defon_led_trigger_init,'
    'netdev_led_trigger_init,esrt_sysfs_init,init_fat_fs,init_vfat_fs,init_nls_cp437,'
    'init_nls_iso8859_1,ovl_init,init_mqueue_fs,journal_init,deadline_init,kyber_init,'
    'throtl_init,blake2s_mod_init'
    )
if extra:
    skip = skip + ',' + extra if skip else extra
if (os.environ.get('PATCH_INITRAMFS', '0') not in ('0', 'false', 'False')
        or os.environ.get('UNPACK_INITRAMFS', '0') not in ('0', 'false', 'False')):
    skip = skip.replace('populate_rootfs,', '', 1)
if os.environ.get('DROP_EXTERNAL_INITRD', '0') not in ('0', 'false', 'False'):
    nl = chr(10)
    text = nl.join(line for line in text.splitlines()
                    if 'linux,initrd-start' not in line and 'linux,initrd-end' not in line) + nl
if os.environ.get('NET_STACK', '0') not in ('0', 'false', 'False'):
    keep = {'inet_init'}
    skip = ','.join(x for x in skip.split(',') if x not in keep)
base = old.replace('loglevel=7', 'loglevel=3') if quiet_boot else old
# Entropy-starvation mitigation: the deterministic RTL simulation never
# feeds the kernel CRNG, so SLUB freelist randomisation livelocks in the
# __get_random_u32_below rejection loop at interface-up. Seeding /chosen
# rng-seed and trusting it is witness-environment mitigation, not an RTL
# change. Opt out with ENTROPY_SEED=0 for bit-exact reproduction of the
# pre-fix witness behaviour.
if os.environ.get('ENTROPY_SEED', '1') not in ('0', 'false', 'False'):
    base += ' random.trust_bootloader=on'
    seed = ' '.join(format(b, '02x') for b in os.urandom(32))
    text = text.replace('    chosen {\n', '    chosen {\n        rng-seed = [' + seed + '];\n', 1)
if os.environ.get('EARLYCON', '1') in ('0', 'false', 'False'):
    base = base.replace('earlycon=sbi ', '', 1)
new = base if quiet_boot else base + ' ignore_loglevel'
if initcall_debug:
    new += ' initcall_debug'
if skip:
    new += ' initcall_blacklist=' + skip
if old not in text:
    raise SystemExit('bootargs needle missing')
path.write_text(text.replace(old, new, 1))
print('initcall_blacklist=' + skip)
PYDTS

if [[ -n ${EXT_INITRD:-} ]]; then
  ${PYTHON:-python3} - "$DTS" "$OUT/linux-payload-with-initrd.bin.initrd-addrs" <<'PYINITRD'
import sys
from pathlib import Path
dts = Path(sys.argv[1])
start, end = Path(sys.argv[2]).read_text().split()
text = dts.read_text()
needle = '    chosen {\n'
assert needle in text, 'chosen needle missing'
inj = ('        linux,initrd-start = <0x0 ' + start + '>;\n'
       '        linux,initrd-end = <0x0 ' + end + '>;\n')
text = text.replace(needle, needle + inj, 1)
dts.write_text(text)
print('initrd addrs injected into dts: ' + start + '..' + end)
PYINITRD
fi

dtc -i "$DTS_DIR" -I dts -O dtb -o "$DTB" "$DTS"
test -s "$DTB"
test -s "$PAYLOAD"
test -d "$OPENSBI_DIR"
if [[ $NO_OPENSBI_PRINTS != 0 || $FAST_OPENSBI_MEM != 0 || $FAST_OPENSBI_COMPILE != 0 || $FAST_OPENSBI_FDT != 0 || $OPENSBI_PLATFORM == fpga/ariane ]]; then
  OPENSBI_WORK=$OUT/opensbi-src
  if [[ ! -d $OPENSBI_WORK ]]; then cp -a "$OPENSBI_DIR" "$OPENSBI_WORK"; fi
  patch_flags=()
  if [[ $NO_OPENSBI_PRINTS != 0 ]]; then patch_flags+=(--no-boot-prints); fi
  if [[ $FAST_OPENSBI_MEM != 0 ]]; then patch_flags+=(--fast-mem); fi
  if [[ $FAST_OPENSBI_COMPILE != 0 ]]; then patch_flags+=(--fast-build); fi
  if [[ $FAST_OPENSBI_FDT != 0 ]]; then patch_flags+=(--fast-fdt); fi
  if [[ ${#patch_flags[@]} != 0 ]]; then
    python3 "$NET_DIR/patch_opensbi_probe.py" "$OPENSBI_WORK" "${patch_flags[@]}"
    echo "OpenSBI probe patches applied in private copy: ${patch_flags[*]}"
  fi
  if [[ $OPENSBI_PLATFORM == fpga/ariane ]]; then
    sed -i 's/#define ARIANE_PLIC_NUM_SOURCES[[:space:]]*3/#define ARIANE_PLIC_NUM_SOURCES 30/' "$OPENSBI_WORK/platform/fpga/ariane/platform.c"
    if [[ $SKIP_OPENSBI_FDT_FIXUPS != 0 ]]; then
      sed -i 's/^\tfdt_fixups(fdt);/\t(void)fdt;/' "$OPENSBI_WORK/platform/fpga/ariane/platform.c"
    fi
  fi
  OPENSBI_DIR=$OPENSBI_WORK
fi

platform_defconfig=defconfig
if [[ $OPENSBI_PLATFORM == generic && $MINIMAL_OPENSBI_DRIVERS != 0 ]]; then
  cat >"$OPENSBI_DIR/platform/generic/configs/g6lc_netprobe" <<'EOF'
CONFIG_FDT_IRQCHIP=y
CONFIG_FDT_IRQCHIP_PLIC=y
CONFIG_FDT_SERIAL=y
CONFIG_FDT_SERIAL_UART8250=y
CONFIG_FDT_TIMER=y
CONFIG_FDT_TIMER_MTIMER=y
EOF
  platform_defconfig=g6lc_netprobe
fi

fdt_make_arg=()
if [[ -n $FDT_ADDR && $FDT_ADDR != embedded ]]; then
  fdt_make_arg=(FW_PAYLOAD_FDT_ADDR="$FDT_ADDR")
fi

make -C "$OPENSBI_DIR" O="$OUT/build" PLATFORM="$OPENSBI_PLATFORM" PLATFORM_DEFCONFIG="$platform_defconfig" FW_TEXT_START=0x80000000 \
  FW_PAYLOAD_OFFSET=0x200000 "${fdt_make_arg[@]}" \
  FW_PAYLOAD_PATH="$PAYLOAD" FW_FDT_PATH="$DTB" \
  CROSS_COMPILE="$CROSS_COMPILE" OPENSBI_ALLOW_NO_PIE=y \
  PLATFORM_RISCV_ISA="$OPENSBI_RISCV_ISA" -j"$JOBS" >"$OUT/build.log" 2>&1

cp "$OUT/build/platform/$OPENSBI_PLATFORM/firmware/fw_payload.elf" "$OUT/fw_payload.elf"
sha256sum "$OUT/fw_payload.elf" >"$OUT/firmware.sha256"
echo "built $OUT/fw_payload.elf"
