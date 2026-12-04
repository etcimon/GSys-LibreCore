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

Injection reuses the initramfs cpio surgery techniques established in the
`.devin-tmp` boot campaign (`analyze_full_cpio.py`, `build_align8_cpio.py`):
the OpenWrt initramfs cpio (837 entries, uncompressed newc format inside the
kernel image) is rewritten so `/init` is this script, and the image is
repacked. **Promotion status: the cpio surgery tooling itself is still in
`.devin-tmp` and is the next promotion candidate** — see the todo list in
the campaign tracking.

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
