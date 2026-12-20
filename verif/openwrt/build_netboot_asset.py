#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Build the OpenWrt networking-boot witness firmware asset on the testharness.

This is the promoted, parameterized form of the ad-hoc
``.devin-tmp/build_*xrd*_asset.py`` scripts. It reuses the proven
xrd-class boot witness inputs:

* the skipfree/mvmemcpy patched xrd kernel Image. The builder reads the
  RISC-V header image size and places the replacement initramfs after that
  span plus a small guard, rather than copying the historical zero padding
  out to 30 MiB;
* the align8 cpio itself, into which ``netboot_init.sh`` is injected as
  ``/init`` with ``inject_initramfs_init.py`` (full rootfs preserved, so
  wget/opkg/network services all ship);
* a witness DTS generated from the committed ``g6lc-hyp8-platform.dtsi``
  (the description proven on this model class by the netprobe campaign:
  correct cpu/intc/plic structure, virtio-mmio node already present) with
  a chosen node whose initcall blacklist keeps the networking stack —
  virtio-mmio/virtio-net probe and inet/packet init — and whose initrd
  range matches the rebuilt cpio size. The earlier camref2-derived DTB
  patching approach wedged the firmware in the OpenSBI trap handler.

The output is a complete fw_payload.elf plus its sha256 and the launch
parameters for ``run_hyp8_witness.py``. This script never executes a CPU
model.
"""
from __future__ import annotations

import argparse
import base64
import os
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "verif/regress/remote"))
import testharness_proxy as th  # noqa: E402

REMOTE_BUILDER = r'''
import hashlib, os, posixpath, re, stat, subprocess, sys
from pathlib import Path

base = Path("/opt/testharness/smt2pkg")
work = Path(sys.argv[1])
init_script = Path(sys.argv[2])
tag = sys.argv[3]
fast_witness = len(sys.argv) > 4 and sys.argv[4] == "1"
initcall_debug = len(sys.argv) > 5 and sys.argv[5] == "1"
loglevel = sys.argv[6] if len(sys.argv) > 6 else ("8" if initcall_debug else "4")
aggressive_prune = len(sys.argv) > 7 and sys.argv[7] == "1"
patch_initcalls = len(sys.argv) > 8 and sys.argv[8] == "1"
patch_ultra = len(sys.argv) > 9 and sys.argv[9] == "1"
ultra_rootfs = len(sys.argv) > 10 and sys.argv[10] == "1"
patch_blockless = len(sys.argv) > 11 and sys.argv[11] == "1"

img_src = base / "Image-openwrt-nohvc-zempty-xrd64-mvmemcpy-a8cpio-skipfree"
cpio_src = base / "initramfs_data.align8.cpio"
for p in (img_src, cpio_src):
    if not p.exists():
        raise SystemExit(f"missing input {p}")

# --- 1. inject /init into the align8 cpio -------------------------------
new_cpio = work / "initramfs_netboot.cpio"
rc = subprocess.run([
    sys.executable, str(work / "inject_initramfs_init.py"),
    "--cpio", str(cpio_src), "--init", str(init_script),
    "--out", str(new_cpio), "--ensure-kmsg",
], capture_output=True, text=True)
print(rc.stdout.strip())
if rc.returncode != 0:
    print(rc.stderr[-2000:])
    raise SystemExit("initramfs injection failed")

if fast_witness:
    # The fast witness is a boot-time optimization of the same OpenWrt
    # userspace, not a different networking contract: remove unused kernel
    # modules, firewall/nftables payloads, remote-access/service daemons and
    # certificate/MII material while preserving busybox, libc, ip, wget,
    # opkg, curl inventory and the injected /init. This halves the initramfs
    # unpacking/copying cost on the RTL model. The canonical full-rootfs
    # witness remains the default; this pruning is strictly opt-in.
    import importlib.util
    spec = importlib.util.spec_from_file_location(
        "inject_initramfs_init", work / "inject_initramfs_init.py")
    inj = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(inj)
    entries, _ = inj.parse_newc(new_cpio.read_bytes())
    drop_exact = {
        "usr/lib/libnftables.so.1.1.0", "usr/lib/libnftnl.so.11.6.0",
        "usr/sbin/pppd", "usr/sbin/dnsmasq", "usr/sbin/dropbear",
        "etc/ssl/certs/ca-certificates.crt", "sbin/netifd", "sbin/procd",
        "sbin/ujail", "usr/sbin/odhcpd",
    }
    ultra_exact = {
        "usr/sbin/odhcp6c", "sbin/ubusd", "usr/bin/ucode",
        "usr/bin/jsonfilter", "usr/bin/jshn", "usr/bin/usign",
        "usr/bin/fwtool", "usr/bin/getrandom", "sbin/kmodloader",
        "sbin/mtd", "sbin/urngd", "sbin/logd", "usr/libexec/logread-ubox",
        "sbin/uci", "sbin/init", "bin/config_generate", "sbin/sysupgrade",
        "sbin/upgraded", "sbin/mount_root", "sbin/jffs2reset",
        "sbin/jffs2mark", "sbin/validate_data", "sbin/udevtrigger",
        "usr/sbin/nft", "lib/functions.sh",
    }
    ultra_prefixes = (
        "etc/init.d/", "etc/rc.d/", "etc/hotplug.d/", "etc/board.d/",
        "etc/uci-defaults/", "etc/config/", "etc/modules.d/",
        "etc/modules-boot.d/", "etc/ssl/", "etc/opkg/keys/",
        "etc/nftables.d/", "usr/share/firewall4/", "usr/share/ucode/",
        "usr/lib/ucode/", "usr/lib/pppd/", "usr/share/dnsmasq/",
        "lib/netifd/", "lib/preinit/", "lib/upgrade/", "lib/functions/",
        "usr/lib/opkg/info/", "usr/share/libubox/", "usr/share/acl.d/",
        "etc/capabilities/",
    )
    ultra_fragments = (
        "libmbed", "libustream", "libucode", "libjansson", "libjson-c",
        "libuci.", "libubus.", "libfstools", "libvalidate", "libjson_script",
        "libblobmsg_json", "libnl-tiny", "libmnl", "libsetlbf",
    )
    kept, dropped, saved = [], [], 0
    for entry in entries:
        name = entry["name"]
        ultra_drop = ultra_rootfs and (
            name in ultra_exact or
            any(name.startswith(prefix) for prefix in ultra_prefixes) or
            any(fragment in name for fragment in ultra_fragments)
        )
        if (name in drop_exact or ultra_drop or name.startswith("lib/modules/") or
                name.startswith("usr/share/ucode/fw4.uc")):
            if name != "TRAILER!!!":
                dropped.append(name)
                saved += len(entry["data"])
            continue
        kept.append(entry)
    if ultra_rootfs:
        # Most OpenWrt applet links are irrelevant to the witness shell but
        # each cpio entry costs dentry/inode work during unpack_to_rootfs.
        # Keep only the commands /init actually invokes plus the real busybox,
        # opkg and uclient-fetch executables.
        preserve_exec = {
            "bin/busybox", "bin/opkg", "bin/uclient-fetch",
            "bin/sh", "bin/cat", "bin/ls", "bin/mount", "bin/dmesg", "bin/tr",
            "bin/echo", "bin/uname", "sbin/ip", "usr/bin/awk", "usr/bin/wget",
            "usr/bin/head", "usr/bin/bun",
        }
        exec_roots = ("bin/", "sbin/", "usr/bin/", "usr/sbin/")
        filtered = []
        for entry in kept:
            name = entry["name"]
            if (name.startswith(exec_roots) and name not in preserve_exec and
                    not stat.S_ISDIR(entry["vals"][1])):
                dropped.append(name)
                saved += len(entry["data"])
                continue
            filtered.append(entry)
        # Drop directory entries that no longer have any kept descendant;
        # initramfs still needs the ancestors of every real file plus the
        # witness mount points.
        needed_dirs = {"proc", "sys", "dev", "tmp", "root"}
        for entry in filtered:
            if stat.S_ISDIR(entry["vals"][1]):
                continue
            parent = posixpath.dirname(entry["name"])
            while parent:
                needed_dirs.add(parent)
                parent = posixpath.dirname(parent)
        kept = []
        for entry in filtered:
            name = entry["name"]
            if stat.S_ISDIR(entry["vals"][1]) and name not in needed_dirs and name != ".":
                dropped.append(name)
                continue
            kept.append(entry)
    pruned = inj.build_newc(kept)
    check, _ = inj.parse_newc(pruned)
    if not any(entry["name"] == "init" for entry in check):
        raise SystemExit("fast witness prune lost /init")
    if any(entry["name"].startswith("lib/modules/") for entry in check):
        raise SystemExit("fast witness prune left kernel modules")
    new_cpio.write_bytes(pruned)
    print(f"FAST_PRUNE_OK entries={len(check)} dropped={len(dropped)} saved={saved} out={len(pruned)}")

# --- 2. rebuild the image blob: xrd head + injected cpio ----------------
img = bytearray(img_src.read_bytes())
if img[48:53] != b"RISCV":
    raise SystemExit("kernel image header magic missing")

if patch_initcalls:
    # Experimental witness-only kernel-image pruning. The pinned xrd kernel
    # stores its built-in initcall table as one contiguous array of function
    # pointers. The initcall_blacklist mechanism used by earlier witnesses is
    # itself expensive on the RTL model: with even one blacklist entry, every
    # initcall performs a kallsyms lookup and string comparisons. Here we
    # instead patch unused entries in that table to a tiny no-op and omit the
    # blacklist bootarg entirely. This does not change the networking contract
    # under test: virtio-mmio, virtio-net, IPv4, packet sockets, proc/sysfs and
    # rootfs initialization are deliberately preserved, while unrelated
    # devices, filesystems, crypto algorithms and storage/input/LED subsystems
    # are skipped. The image hash pin prevents applying these exact table
    # locations to a different kernel.
    pinned_sha256 = "35d798295aeddf862ff53840b8ca3c3a039db04539adff0b367918927f8a500b"
    if hashlib.sha256(img).hexdigest() != pinned_sha256:
        raise SystemExit("initcall patch requested for an unpinned kernel image")
    kallsyms_path = Path("/opt/testharness/v2e-min/openwrt.kallsyms.fixed2")
    if not kallsyms_path.exists():
        raise SystemExit("fixed kallsyms needed for initcall patching is missing")
    symmap = {}
    for line in kallsyms_path.read_text().splitlines():
        parts = line.split()
        if len(parts) >= 3:
            symmap.setdefault(parts[2], []).append(int(parts[0], 16))
    patch_names = """
        inet6_init br_init vlan_proto_init virtio_pci_driver_init
        virtio_blk_init virtio_gpu_driver_init virtio_console_init
        gen_pci_driver_init xilinx_pcie_driver_init fu740_pcie_driver_init
        switchtec_init macb_driver_init cavium_ptp_driver_init
        net_failover_init failover_init phylink_init fixed_mdio_bus_init
        phy_module_init ehci_hcd_init xhci_hcd_init usb_storage_driver_init
        init_sd spi_nor_module_init sifive_spi_driver_init mmc_blk_init
        sdhci_drv_init mmc_spi_driver_init sdhci_pltfm_drv_init
        sdhci_cdns_driver_init ext4_init_fs init_jffs2_fs jent_mod_init
        pcrypt_init check_unaligned_access_boot_cpu uio_init
        uio_pdrv_genirq_init pps_init ptp_init edac_init
        vga_arb_device_init pcie_portdrv_init pci_hotplug_init shpcd_init
        genl_init netdev_genl_init ethnl_init bpf_prog_test_run_init ovl_init
        init_scsi usb_init spi_init ata_init mmc_init deadline_init kyber_init
        init_squashfs_fs serial_pci_driver_init exar_pci_driver_init
        ehci_pci_init xhci_pci_init mtdsplit_squashfs_init mtdblock_tr_init
        init_mtd pci_sysfs_init pci_proc_init pci_slot_init
        journal_init init_fat_fs init_vfat_fs init_nls_cp437
        init_nls_iso8859_1 init_mqueue_fs i2c_init serio_init input_init
        rtc_init leds_init fbmem_init drm_core_init hvc_sbi_init
        echainiv_module_init rsa_init hmac_module_init crypto_null_mod_init
        sha256_generic_mod_init sha512_generic_mod_init sha3_generic_mod_init
        crypto_ctr_module_init crypto_gcm_module_init crypto_ccm_module_init
        aes_init crc32c_mod_init drbg_init ghash_mod_init
        cfi_probe_init serport_init goldfish_rtc_init ocores_i2c_driver_init
        gpio_poweroff_driver_init gpio_restart_driver_init
        restart_poweroff_driver_init syscon_reboot_driver_init
        syscon_poweroff_register sifive_edac_init mmc_pwrseq_simple_driver_init
        mmc_pwrseq_emmc_driver_init led_pwm_driver_init timer_led_trigger_init
        ledtrig_disk_init heartbeat_trig_init defon_led_trigger_init
        netdev_led_trigger_init esrt_sysfs_init llc_init snap_init
        blackhole_init gre_offload_init
    """.split()
    base_vaddr = 0xFFFFFFFF80000000
    noop_name = "init_scsi"
    noop_addr = symmap[noop_name][0]
    # init_scsi is itself in the prune set. Replace its prologue with
    #   li a0,0 ; ret
    # and point every other pruned initcall at the same harmless leaf. The
    # xrd kernel has the compressed ISA extension, but these are ordinary
    # 32-bit instructions, so the implementation does not depend on it.
    code_off = noop_addr - base_vaddr
    if code_off <= 0 or code_off + 8 > len(img):
        raise SystemExit("no-op initcall offset outside kernel image")
    img[code_off:code_off + 8] = bytes.fromhex("1305000067800000")
    patched = 0
    absent = []
    ambiguous = []
    img_bytes = bytes(img)
    if patch_ultra:
        # Second-stage witness experiment: in addition to the w26 leaf/device
        # prune, remove optional BPF registrations, the unused block layer,
        # nonessential proc/debug/sysfs leaf initializers, and tiny platform
        # devices that cannot exist in this hyp8 virtio-mmio machine. Core
        # networking, rootfs, exec/binfmt, eventpoll/pipes, memory management,
        # sysctl, serial8250 and console initialization remain intact.
        patch_names += """
            bpf_jit_charge_init bpf_offload_init cgroup_bpf_wq_init dev_map_init
            cpu_map_init netns_bpf_init mpi_init
            blake2s_mod_init
            debugfs_init gpiolib_dev_init gpiolib_sysfs_init gpiolib_debugfs_init
            pwm_debugfs_init pwm_sysfs_init misc_init dma_buf_init efisubsys_init
            ras_init nvmem_init watchdog_init iomem_init_inode ipv6_offload_init
            vlan_offload_init pci_apply_final_quirks proc_locks_init proc_cmdline_init
            proc_consoles_init proc_cpuinfo_init proc_devices_init proc_interrupts_init
            proc_loadavg_init proc_meminfo_init proc_stat_init proc_uptime_init
            proc_version_init proc_softirqs_init proc_execdomains_init proc_modules_init
            proc_vmalloc_init procswaps_init proc_filesystems_init init_timer_list_procfs
            key_proc_init init_devpts_fs ipc_init ipc_sysctl_init mbcache_init
            inotify_user_setup dnotify_init fanotify_user_setup aio_setup dio_init
            simple_pm_bus_driver_init gpio_export_driver_init sifive_gpio_driver_init
            pwm_sifive_driver_init reset_simple_driver_init n_null_init pty_init
            sysrq_init sifive_serial_init random_sysctls_init topology_sysfs_init
            cacheinfo_sysfs_init ofpart_parser_init pci_resource_alignment_sysfs_init
            clk_debug_init swiotlb_create_default_debugfs fault_around_debugfs
            tk_debug_sleep_time_init register_kernel_offset_dumper register_warn_debugfs
            hvc_console_init hvc_sbi_console_init sifive_console_init
            wq_sysfs_init irq_sysfs_init mm_sysfs_init
            pci_realloc_setup_params pcibus_class_init pci_driver_init
            component_debug_init devlink_class_init software_node_init
            regmap_initcall syscon_init topology_init param_sysfs_init
            user_namespace_sysctl_init pm_sysrq_init cgroup_sysfs_init
            bpf_init firmware_class_init
            init_clocksource_sysfs clockevents_init_sysfs kallsyms_init
            seccomp_sysctl_init utsname_sysctl_init
            slab_sysfs_init efi_shutdown_init efi_earlycon_unmap_fb of_fdt_raw_init
            kernel_do_mounts_initrd_sysctls_init kernel_panic_sysfs_init
            kernel_panic_sysctls_init kernel_exit_sysfs_init kernel_exit_sysctls_init
            param_sysfs_builtin_init reboot_ksysfs_init sched_core_sysctl_init
            sched_fair_sysctl_init sched_dl_sysctl_init sched_rt_sysctl_init
            sched_init_debug
            init_lru_gen kswapd_init kcompactd_init proc_genhd_init sg_pool_init
        """.split()

    if patch_blockless:
        # CONFIG_BLOCK=n is a legal embedded Linux configuration and this
        # initramfs witness has no block device. Patch the coherent unused
        # block/swap-writeback init set together rather than partially
        # repeating the netbootw28 mempool failure mode. This remains an
        # explicit experiment because binary patching cannot remove non-init
        # code references the way a real kernel configuration rebuild does.
        patch_names += """
            af_unix_init swap_init_sysfs swapfile_init max_swapfiles_check
            mem_cgroup_swap_init init_bio blk_ioc_init blk_mq_init
            genhd_device_init blkdev_init throtl_init blk_timeout_init
            cgwb_init cgroup_writeback_init
        """.split()

    for name in dict.fromkeys(patch_names):
        addrs = symmap.get(name, [])
        if not addrs:
            absent.append(name)
            continue
        for addr in addrs:
            needle = addr.to_bytes(8, "little")
            offs = []
            start = 0
            while True:
                pos = img_bytes.find(needle, start)
                if pos < 0:
                    break
                offs.append(pos)
                start = pos + 1
            if len(offs) != 1:
                ambiguous.append((name, len(offs)))
                continue
            img[offs[0]:offs[0] + 8] = noop_addr.to_bytes(8, "little")
            patched += 1
    if patch_ultra:
        # Static BPF iterator/kfunc registration runs contain duplicate local
        # symbol names (init_subsystem), so patch their pinned table offsets
        # directly. Preserve sch_default_qdisc, tcp_congestion_default and
        # inet_blackhole_dev_init in the later range: they are part of the
        # networking contract rather than optional BPF registration.
        table_ranges = [
            (0xA0D100, 0xA0D160),  # BPF ksym/rstat/global/syscall/iters/trampolines
            (0xA0D1F0, 0xA0D210),  # BPF kfunc/xdp/sockmap/sk-storage registration
            (0xA0D238, 0xA0D250),  # TCP/UDP BPF protocol and congestion kfuncs
        ]
        for first, last in table_ranges:
            for off in range(first, last + 1, 8):
                img[off:off + 8] = noop_addr.to_bytes(8, "little")
                patched += 1
    if ambiguous:
        raise SystemExit("ambiguous initcall patch sites: " + repr(ambiguous))
    print(f"INITCALL_PATCH_OK entries={patched} absent={len(absent)} noop={noop_name}@{noop_addr:x}")
    if absent:
        print("INITCALL_PATCH_ABSENT", ",".join(absent))
img = bytes(img)
# The RISC-V header image_size field is _end - _start, so it includes the
# kernel bss. Keep a conservative 1 MiB guard after that span, but do not
# retain the historical zero padding out to 30 MiB. OpenSBI jumps directly
# to payload_bin rather than copying it, so the padding was not a runtime
# memcpy cost; removing it still matters because it moves the initrd much
# lower and permits a substantially smaller witness memory map.
kernel_image_size = int.from_bytes(img[16:24], "little")
head_len = (kernel_image_size + 0x100000 + 0xfffff) & ~0xfffff
head = img[:head_len]
cpio = new_cpio.read_bytes()
if len(head) + len(cpio) > 0x1f00000:
    raise SystemExit("kernel/initrd exceeds the 31 MiB payload budget of the 64 MiB memory map")
blob = head + cpio
# zero-pad the tail to 4 KiB so trailing memory is deterministic
blob += b"\0" * ((4096 - len(blob) % 4096) % 4096)
out_img = work / f"Image-netboot-{tag}"
out_img.write_bytes(blob)
print(f"ASSET_IMAGE len={len(blob)} cpio={len(cpio)}")

# virtio-net config smoke check: driver strings must be inside the kernel
vcheck = blob[:0x1e00000]
for needle in (b"virtio_net", b"virtio_mmio"):
    print("KERNEL_HAS", needle.decode(), needle in vcheck)

# --- 3. witness DTS from the committed netboot platform description --------
# The earlier approach (patching the camref2 bootwitness DTB) is abandoned:
# that DTB describes a different integration, and the firmware wedged in the
# OpenSBI trap handler with it. The netprobe-proven firmware instead uses
# the committed g6lc-hyp8-platform.dtsi, which describes this exact model:
# correct cpu/intc/plic structure and the virtio-mmio node already present.
initrd_start = 0x80200000 + len(head)
initrd_end = initrd_start + len(cpio)
# Keep the blacklist to leaf initcalls. Do not blacklist subsystem-core
# initcalls such as pci_driver_init, phy_init, usb_init, init_scsi, ata_init,
# mmc_init, input_init, leds_init or init_mtd: later built-in initcalls assume
# those buses/classes exist. netbootw12 demonstrated the failure mode when
# pci_driver_init was blacklisted: pci_slot_init dereferenced the missing PCI
# bus kset parent and panicked in kobject_get before reaching the network probe.
safe_blacklist = (
    "inet6_init,br_init,vlan_proto_init,virtio_pci_driver_init,"
    "virtio_blk_init,virtio_gpu_driver_init,virtio_console_init,"
    "gen_pci_driver_init,xilinx_pcie_driver_init,fu740_pcie_driver_init,"
    "switchtec_init,macb_driver_init,cavium_ptp_driver_init,"
    "net_failover_init,failover_init,phylink_init,fixed_mdio_bus_init,"
    "phy_module_init,ehci_hcd_init,xhci_hcd_init,usb_storage_driver_init,"
    "init_sd,spi_nor_module_init,sifive_spi_driver_init,mmc_blk_init,"
    "sdhci_drv_init,mmc_spi_driver_init,sdhci_pltfm_drv_init,"
    "sdhci_cdns_driver_init,ext4_init_fs,init_jffs2_fs,jent_mod_init,"
    "pcrypt_init,check_unaligned_access_boot_cpu,uio_init,"
    "uio_pdrv_genirq_init,pps_init,ptp_init,edac_init,"
    "vga_arb_device_init,pcie_portdrv_init,pci_hotplug_init,shpcd_init,"
    # Generic netlink family construction was a measured hotspot in the
    # netbootw20 witness. The witness configures eth0 through rtnetlink (`ip`)
    # and reads plain sysfs/proc counters, so the coherent generic-netlink set
    # can be omitted together rather than paying for unused family setup.
    "genl_init,netdev_genl_init,ethnl_init,bpf_prog_test_run_init,ovl_init"
)
if aggressive_prune:
    # Experimental witness-only pruning. Drop several tiny no-device PCI host
    # driver blacklist entries to buy command-line budget for whole unused
    # subsystem cores. Every listed core has its dependent leaf drivers in the
    # blacklist already; this is deliberately not the default because it is a
    # boot-time experiment rather than the conservative asset contract.
    blacklist_items = [x for x in safe_blacklist.split(",") if x not in {
        "gen_pci_driver_init", "xilinx_pcie_driver_init",
        "fu740_pcie_driver_init", "switchtec_init",
    }]
    blacklist_items += [
        "init_scsi", "usb_init", "spi_init", "ata_init", "mmc_init",
        "deadline_init", "kyber_init", "init_squashfs_fs",
    ]
    safe_blacklist = ",".join(blacklist_items)
bootargs = (
    # earlycon is required for witness observability: the xrd bootwitness
    # kernels emit their milestone lines before the normal 8250 console is
    # registered, while netbootw10 otherwise advanced deep into kernel
    # execution with an empty UART. Do not repeat console=ttyS0 here: the
    # fixed kernel's CONFIG_CMDLINE_EXTEND suffix already appends it, and the
    # 1024-byte combined command-line budget is tight. init_on_alloc/free are
    # hardening defaults in the OpenWrt kernel; disable them for this witness
    # because page zeroing is a dominant cost on the RTL model and the witness
    # does not need boot-time heap scrubbing. The testharness has one hart, so
    # maxcpus=1 is redundant with the machine description; dropping it and
    # nokaslr keeps enough budget for the coherent generic-netlink blacklist.
    # init_on_alloc/init_on_free/page_alloc.shuffle were dropped: the
    # OpenWrt witness kernel configures none of them, so the parameters were
    # dead weight in the tight 1024-byte combined command-line budget.
    "earlycon=uart8250,mmio32,0x10000000 "
    "rdinit=/init "
    # The deterministic RTL simulation starves the kernel CRNG of entropy:
    # SLUB freelist randomisation then grinds in __get_random_u32_below for
    # tens of millions of cycles at interface-up. rng-seed (below) is always
    # mixed into the pool; trust_bootloader additionally credits it so the
    # CRNG initialises at boot instead of after a long interrupt-entropy
    # lottery. This is witness-environment mitigation, not an RTL change.
    "random.trust_bootloader=on "
    "loglevel=" + loglevel + " " +
    # virtio_mmio_init, virtio_net_driver_init, inet_init, packet_init and
    # the IPv4/sysctl path are deliberately absent from the blacklist.
    # inet6 stays blacklisted for boot time; wget is happy on IPv4.
    ("initcall_blacklist=" + safe_blacklist if not patch_initcalls else "nokaslr")
)
if initcall_debug:
    bootargs += " initcall_debug=1"
# The fixed OpenWrt kernel has CONFIG_CMDLINE_EXTEND=y with this built-in
# suffix and a 1024-byte RISC-V command-line buffer. Keep the combined line
# below that limit rather than silently truncating blacklist entries.
builtin_cmdline_suffix = (
    " console=ttyS0,115200n8 console=hvc0 earlycon=sbi maxcpus=2"
    " uio_pdrv_genirq.of_id=g6lc,ai-matrix"
)
if len(bootargs + builtin_cmdline_suffix) >= 1024:
    raise SystemExit("combined kernel command line exceeds 1024 bytes")
dts_lines = [
    "// Generated by build_netboot_asset.py - do not edit by hand.",
    "/dts-v1/;",
    '/include/ "g6lc-hyp8-platform.dtsi"',
    "/ {",
    "    chosen {",
    '        rng-seed = [' + " ".join(format(b, "02x") for b in os.urandom(32)) + '];',
    '        bootargs = "' + bootargs + '";',
    "        linux,initrd-start = <0x0 0x" + format(initrd_start, "x") + ">;",
    "        linux,initrd-end = <0x0 0x" + format(initrd_end, "x") + ">;",
    "    };",
    # Keep the witness on a small memory map instead of the platform default
    # 256 MiB. The canonical witness uses the proven xrd-class 64 MiB geometry;
    # the pruned fast witness uses 40 MiB, still comfortably above its kernel
    # image plus initrd end while avoiding needless RTL-simulation boot cost.
    "    memory@80000000 {",
    "        reg = <0x0 0x80000000 0x0 " + ("0x2800000" if fast_witness else "0x4000000") + ">;",
    "    };",
    "};",
]
dts_text = chr(10).join(dts_lines) + chr(10)
out_dts = work / f"g6lc-hyp8-netboot-{tag}.dts"
out_dtb = work / f"g6lc-hyp8-netboot-{tag}.dtb"
out_dts.write_text(dts_text)
rc = subprocess.run(["dtc", "-I", "dts", "-O", "dtb", "-o", str(out_dtb), str(out_dts)],
                    capture_output=True, text=True, cwd=work)
if rc.returncode != 0:
    print(rc.stderr[-1500:])
    raise SystemExit("dtc compile failed")
print("ASSET_DTB", out_dtb, out_dtb.stat().st_size)
print("BOOTARGS", bootargs[:140], "len", len(bootargs + builtin_cmdline_suffix))
print("INITRD_START", hex(initrd_start), "HEAD", hex(len(head)), "KERNEL_IMAGE_SIZE", hex(kernel_image_size))
print("INITRD_END", hex(initrd_end))
'''


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--tag", default="netbootw1")
    ap.add_argument("--init", type=Path, default=ROOT / "verif/openwrt/netboot_init.sh")
    ap.add_argument("--host", default=os.environ.get("TH_REMOTE_HOST", th.HOST))
    ap.add_argument("--fast-witness", action="store_true",
                    help="prune unused service/module payloads and use a 40 MiB memory map")
    ap.add_argument("--initcall-debug", action="store_true",
                    help="add initcall_debug so a boot fault can be attributed to the active initcall")
    ap.add_argument("--loglevel", type=int, choices=range(0, 9), default=None,
                    help="kernel console loglevel (default: 8 with --initcall-debug, otherwise 4)")
    ap.add_argument("--aggressive-init-prune", action="store_true",
                    help="experimental: trade tiny PCI-driver blacklist entries for unused subsystem cores")
    ap.add_argument("--patch-initcalls", action="store_true",
                    help="experimental: patch unused pinned-kernel initcall table entries to a no-op")
    ap.add_argument("--patch-initcalls-ultra", action="store_true",
                    help="experimental: extend --patch-initcalls to optional BPF/block/proc/debug init work")
    ap.add_argument("--ultra-rootfs", action="store_true",
                    help="experimental: extend --fast-witness pruning of unused OpenWrt service/library payloads")
    ap.add_argument("--patch-initcalls-blockless", action="store_true",
                    help="experimental: additionally patch the coherent unused block/writeback initcall set")
    args = ap.parse_args()

    if not args.init.is_file():
        raise SystemExit(f"init script not found: {args.init}")

    r = th.Remote(args.host)
    r.start_master()
    work = f"/opt/testharness/smt2pkg/netboot-{args.tag}"
    r.run(f"mkdir -p {work}", check=True, capture=True, timeout=15)

    # Upload the injection tool and init script through the proxy push:
    # the base64-in-argv pattern is mangled by Windows ssh argument
    # concatenation once the payload exceeds a few hundred bytes.
    import tempfile
    for local, name in [
        (ROOT / "verif/openwrt/inject_initramfs_init.py", "inject_initramfs_init.py"),
        (ROOT / "verif/net/patch_opensbi_probe.py", "patch_opensbi_probe.py"),
        (ROOT / "verif/regress/remote/hyp8/g6lc-hyp8-platform.dtsi", "g6lc-hyp8-platform.dtsi"),
        (args.init, "netboot_init.sh"),
    ]:
        r.push(Path(local), f"{work}/{name}")

    # Run the remote builder: inject init, rebuild image, patch DTB.
    with tempfile.NamedTemporaryFile("w", suffix=".py", delete=False, newline="\n") as tf:
        tf.write(REMOTE_BUILDER)
        tmp_builder = Path(tf.name)
    r.push(tmp_builder, f"{work}/builder.py")
    tmp_builder.unlink()
    fast_arg = "1" if args.fast_witness else "0"
    debug_arg = "1" if args.initcall_debug else "0"
    loglevel_arg = str(args.loglevel if args.loglevel is not None else (8 if args.initcall_debug else 4))
    aggressive_arg = "1" if args.aggressive_init_prune else "0"
    patch_arg = "1" if (args.patch_initcalls or args.patch_initcalls_ultra) else "0"
    ultra_arg = "1" if args.patch_initcalls_ultra else "0"
    ultra_rootfs_arg = "1" if args.ultra_rootfs else "0"
    blockless_arg = "1" if args.patch_initcalls_blockless else "0"
    cmd = f"python3 {work}/builder.py {work} {work}/netboot_init.sh {args.tag} {fast_arg} {debug_arg} {loglevel_arg} {aggressive_arg} {patch_arg} {ultra_arg} {ultra_rootfs_arg} {blockless_arg}"
    p = r.run(cmd + " 2>&1", capture=True, check=False, timeout=120)
    print(p.stdout)
    if p.returncode != 0:
        r.close()
        raise SystemExit("remote asset build failed")

    # OpenSBI firmware build. The imcr8sf bootwitness recipe (generic/hyp8min)
    # wedges on the netboot-class integration before kernel entry - the same
    # signature the netprobe campaign isolated, where PLATFORM=fpga/ariane is
    # required. Use the netprobe-proven OpenSBI tree and replicate its
    # fpga/ariane adaptations: extend the PLIC source count to the hyp8
    # complement and keep fdt_fixups enabled. The fixups are not merely
    # legacy-peripheral surgery: fdt_reserved_memory_fixup() publishes the
    # PMP-protected OpenSBI memory as /reserved-memory. Dropping them let
    # Linux allocate the firmware page pool, producing an early new_slab
    # access fault in netbootw16diag.
    opensbi = r"""#!/bin/bash
set -euo pipefail
WORK=%s
TAG=%s
BASE=/opt/testharness/smt2pkg
SRCMASTER="${OPENSBI_SRCMASTER:-/opt/testharness/runs/hyp8-net-netprobe-packetfw16min37devmac/opensbi-src}"
if [ ! -f "$SRCMASTER/Makefile" ]; then
  for cand in "$BASE"/netboot-*/opensbi-src "$BASE"/out/opensbi-fastmemcpy "$BASE"/out/opensbi; do
    if [ -f "$cand/Makefile" ]; then
      SRCMASTER="$cand"
      break
    fi
  done
fi
SRC=$WORK/opensbi-src
OUT=$BASE/out-$TAG
BUILD=$OUT/opensbi-build
RUN=/opt/testharness/runs/fw1cpu-$TAG/output
mkdir -p "$OUT" "$BUILD" "$RUN"
export CROSS_COMPILE=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-
test -f "$SRCMASTER/Makefile" || { echo "OPENSBI_SOURCE_MISSING $SRCMASTER"; exit 1; }
test -d "$SRC" || cp -a "$SRCMASTER" "$SRC"
if ! grep -q "ARIANE_PLIC_NUM_SOURCES 30" "$SRC/platform/fpga/ariane/platform.c" 2>/dev/null; then
  sed -i 's/#define ARIANE_PLIC_NUM_SOURCES[[:space:]]*3/#define ARIANE_PLIC_NUM_SOURCES 30/' "$SRC/platform/fpga/ariane/platform.c"
fi
# Older netboot asset iterations disabled fdt_fixups wholesale. Restore the
# call if such a tree is reused: reserved-memory publication is mandatory.
if grep -q "^	(void)fdt;$" "$SRC/platform/fpga/ariane/platform.c" 2>/dev/null; then
  sed -i 's/^	(void)fdt;/	fdt_fixups(fdt);/' "$SRC/platform/fpga/ariane/platform.c"
fi
# The python patcher is idempotent by design and must run unconditionally:
# the source master is already partially patched, so gating it on the PLIC
# sed silently drops every newer patch (this bug hid --nolock-console in
# the netbootw9 build).
python3 "$WORK/patch_opensbi_probe.py" "$SRC" --no-boot-prints --fast-mem --fast-build --fast-fdt --nolock-console >>"$OUT/build.log" 2>&1 || { echo "OPENSBI_PROBE_PATCH_FAILED"; exit 1; }
make -C "$SRC" O="$BUILD" PLATFORM=fpga/ariane   FW_TEXT_START=0x80000000   FW_PAYLOAD_PATH="$WORK/Image-netboot-$TAG"   FW_FDT_PATH="$WORK/g6lc-hyp8-netboot-$TAG.dtb"   CROSS_COMPILE="$CROSS_COMPILE" OPENSBI_ALLOW_NO_PIE=y   PLATFORM_RISCV_ISA=rv64imafdc_zicsr_zifencei -j2 >"$OUT/build.log" 2>&1
cp "$BUILD/platform/fpga/ariane/firmware/fw_payload.elf" "$RUN/fw_payload.elf"
sha256sum "$RUN/fw_payload.elf" | awk '{print $1}' | tee "$RUN/firmware.sha256"
echo "FW_PAYLOAD_BUILT $RUN/fw_payload.elf"
""" % (work, args.tag)
    # The base64-in-argv transfer of this multi-KB script is mangled by the
    # Windows ssh argument concatenation; push it through the proxy's
    # stdin-streamed fallback instead.
    import tempfile
    with tempfile.NamedTemporaryFile("w", suffix=".sh", delete=False, newline="\n") as tf:
        tf.write(opensbi)
        tmp_script = Path(tf.name)
    r.push(tmp_script, f"{work}/build_fw.sh")
    tmp_script.unlink()
    p2 = r.run(
        f"bash {work}/build_fw.sh 2>&1 | tail -5",
        capture=True, check=False, timeout=300,
    )
    print(p2.stdout)
    r.close()
    if p2.returncode != 0:
        raise SystemExit("opensbi firmware build failed")
    print(f"ASSET_BUILD_COMPLETE tag={args.tag}")
    return 0



if __name__ == "__main__":
    sys.exit(main())
