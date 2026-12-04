# OpenWrt networking boot witness (`verif/openwrt/`)

Validation infrastructure for exercising the G6LC virtio-net hardware TCP/IP
path from a full OpenWrt userspace in **one continuous boot**: link
configuration, address assignment, and the real OpenWrt networking clients
(`wget`, `opkg`, `curl` when present) run in sequence without rebooting
between commands, every step emitting a `NETWIT_*` console marker for
harness-side extraction.

## Evidence baseline this infrastructure builds on

- The OpenWrt kernel (`openwrt-norand` tree, linux-6.6.93) already carries
  `CONFIG_VIRTIO_NET=y`, `CONFIG_VIRTIO_MMIO=y`, and
  `CONFIG_VIRTIO_MMIO_CMDLINE_DEVICES=y`; no kernel rebuild is required.
- The rootfs ships `wget` and the full init.d service set (dnsmasq, dropbear,
  firewall); the package manager is opkg.
- `bootwitness-camref-stqloopfix2mini64-200` proves the mini64-class boot
  reaches `Run /bin/sh as init process` (~133M cycles on this testbench) —
  the boot vehicle is validated.
- `hyp8-net-netboot47-macfix2-pgo-build` is the networking-enabled
  full-system model whose virtio-net config MAC is canonical, and
  `build_boot_firmware.py` already parameterizes per-port virtio-mmio DTS
  nodes (`HYP8_NET_PORTS`).
- The virtio loopback composition forwards TX traffic back into RX inside
  the endpoint, so packet counters move without external cabling; application
 -level reachability (wget completing a transfer) depends on what the harness
  loopback does with the frames and is part of what this witness measures.

## Design

`netboot_init.sh` replaces the procd boot with a deterministic sequence:
bring `eth0` up with a static `10.0.2.15/24`, snapshot `/proc/net/dev`
counters, run repeated `wget` transfers toward `10.0.2.2`, probe `opkg
update` and `curl` when present, snapshot counters again, and emit
`NETWIT_PACKET_PASS` only when both RX and TX counters increased. It ends by
`exec /bin/sh` so the boot remains a live interactive-grade session rather
than powering off — one boot, many commands.

## Asset construction (validated)

The witness asset is built by `build_netboot_asset.py` (promoted, replacing
the ad-hoc `.devin-tmp/build_*xrd*_asset.py` family), which exploits the
proven xrd-class boot geometry:

- The skipfree/mvmemcpy xrd kernel Image carries the align8 initramfs cpio
  verbatim at file offset `0x1e00000`; since OpenSBI loads the payload at
  `0x80200000`, the cpio lands exactly at the DTB `linux,initrd-start`
  `0x82000000`. The image blob is therefore `head[0:0x1e00000] + cpio`.
- `inject_initramfs_init.py` rewrites the cpio with `netboot_init.sh` as
  `/init`, preserving the align8 body-placement property (8-byte-aligned
  file bodies via inflated name fields), self-verifying the roundtrip. All
  837 rootfs entries are preserved so wget/opkg/network services ship.
- The validated imcr8-class DTB is text-patched: (a) the virtio and network
  stack initcall blacklist entries (`virtio_mmio_init`, `virtio_net_driver_init`,
  `inet_init`, `inet6_init`, `packet_init`, ...) are removed — the speed-oriented
  bootwitness blacklist would otherwise prevent all networking; (b)
  `rdinit=/sbin/init` is dropped because it would bypass the injected `/init`;
  (c) the virtio-mmio node is added (first slot of the legacy Ethernet
  aperture `0x30008000`, PLIC source 12, matching the committed platform
  dtsi); (d) `linux,initrd-end` tracks the rebuilt cpio size.
- OpenSBI firmware replicates the validated imcr8sf recipe (generic platform,
  hyp8min defconfig, fastmemcpy source) — the recipe with demonstrated
  userspace-reaching boots.
- `launch_netboot_witness.py` runs the frozen ELF on the netboot47-class
  model via `run_hyp8_witness.py`. Launching requires WSL on Windows
  development hosts (the proxy upload path needs rsync).

First witness `hyp8-netwitness-netbootw1` launched against
`hyp8-net-netboot47-macfix2-pgo-build`; verdict markers pending at commit
time.

## Relationship to other infrastructure

- Witness execution: `verif/regress/remote/run_hyp8_witness.py` (committed).
- Boot-progress automation: `verif/regress/remote/hyp8/bootwatch/`.
- Minimal-kernel packet witness (predecessor, self-validating):
  `verif/net/` — the NETWIT markers deliberately mirror its `NETPROBE`
  conventions so `analyze_netprobe_log.py` patterns can be reused.

## Validation status

**Infrastructure newly committed; first end-to-end witness run pending.**
The init sequence is modeled on the proven netprobe ioctl/counter logic but
the full OpenWrt userspace path (busybox ip, wget applet behaviour, kmsg
visibility under the full kernel) has not yet run on the model; treat every
assumption above as a hypothesis until the first `NETWIT_PACKET_PASS`.
