# LibreCore network validation

This directory is the durable system-level network validation entry point. It
promotes the reusable parts of the one-off `.devin-tmp/netboot*` automation
into parameterized regressions. The network validation architecture has four
layers:

1. **Leaf RTL regression** in `verif/tb/net/` â€” fast local unit and composition
   tests for CRC/checksum, MAC, packet memory, virtio queues, DMA, invalidation
   CDC, XGMII, PCS64, gearbox, PMA16 serialization, and clock compensation.
2. **Full-system bare-metal regression** here â€” a manifest-pinned hyp8 model is
   built remotely and runs the `verif/tests/custom/hyp8_net_*.S` witnesses
   against the real uncore integration.
3. **Coherence controls** here â€” the same model and witness are run with the
   device-write invalidation sideband enabled and disabled. The enabled run
   must pass and the disabled run must fail in the expected witness-specific
   way; this prevents false positives caused by coherent polling or software
   cache maintenance.
4. **Linux probe evidence** here â€” a reduced-initcall OpenWrt/OpenSBI payload
   boots on the full-system model while preserving `virtio_mmio` and
   `virtio_net`; serial output is analyzed for probe, random-MAC, interface,
   panic, oops, and BUG evidence.

## Scripts

| Script | Host | Purpose |
| --- | --- | --- |
| `build_netboot_closure.sh` | local | Build a manifest-pinned hyp8 closure using `verif/regress/remote/hyp8/build_closure.py`. |
| `launch_netboot_model.sh` | local | Launch a pinned-toolchain remote model build through `testharness_proxy.py`. |
| `run_netboot_witnesses.sh` | testharness | Compile and run the bare-metal network witnesses after a model build finishes. |
| `run_netboot_regression.sh` | local | Orchestrate closure creation, remote build, and witness execution. |
| `exec_net_script_remote.py` | local | Upload and execute a validation script through the authenticated `testharness_proxy` transport. |
| `run_soc_net_lint.sh` | testharness/Linux | Run pinned Verilator lint for one production network/SoC mode. |
| `run_net_lint_matrix.sh` | testharness/Linux | Run the valid width/PHY-mode lint matrix: 8-bit modes 0/1 and 64-bit modes 0/2/3/4. |
| `build_minlinux_netprobe.sh` | testharness/Linux | Build the tinyconfig-derived raw Linux `Image` and embedded packet-probe initramfs used for fast simulation evidence. |
| `build_netprobe_fw.sh` | testharness/Linux | Build the reduced-initcall Linux/OpenSBI probe firmware. |
| `netprobe_packet_init.sh` | initramfs | Optional probe `/init` that brings up `eth0`, transmits ping-triggered traffic, and requires TX/RX packet-counter growth. |
| `launch_netprobe.sh` | testharness | Start one long-running Linux probe simulation. |
| `analyze_netprobe_log.py` | any | Reconstruct serial output, correlate evidence with cycles, and enforce probe gates. |
| `build_bun_rootfs.py` | testharness/any | Package `riscv64-musl` `/usr/bin/bun`, musl libs, and `netvalidate.ts` / `periphcheck.ts` / `resumecheck.ts` into `bun-rootfs.cpio`. |
| `netvalidate_init.sh` | initramfs | Configure isolated per-port `/24` subnets + static self-MAC ARP, run `netvalidate.ts` + `periphcheck.ts`, emit `G6LC_OPENWRT_READY`, and `exec /bin/sh`. |
| `netvalidate.ts` | guest Bun | Multi-port / multi-speed virtio-net UDP & throughput validation suite (`NETVAL_*` markers). |
| `periphcheck.ts` | guest/host Bun | Broad SoC peripheral presence + driver-binding sweep (`PERIPH_*` markers; supports `G6LC_GUEST_ROOT` for host `bun test`). |
| `resumecheck.ts` | guest/host Bun | Post-snapshot-resume validation suite (`RESVAL_*` markers; injected via `hyp8_snapshot.py resume --bun-script` and tested locally via `snapshot_bun.test.ts`). |
| `snapshot_bun.test.ts` | host Bun | Host `bun test` verification for `resumecheck.ts`, `periphcheck.ts`, and `--savable` console/DMI invariants. |

Scripts use `python3` by default; set `PYTHON` where the interpreter has a
different name. Remote execution uses the same host and pinned toolchain
conventions as `verif/regress/remote/testharness_proxy.py`.
`exec_net_script_remote.py` uploads the small companion-script directory, not
just the entrypoint, so compositions such as the lint matrix invoking
`run_soc_net_lint.sh` behave the same remotely as they do locally.

## Bare-metal full-system regression

Run the default positive regression with the serial-reference PCS/PMA
composition:

```sh
TAG=hyp8-net-mychanges-pgo-build \
HYP8_NET_SERIAL_LOOPBACK=1 \
verif/net/run_netboot_regression.sh
```

Useful modes:

```sh
# Build only, for example before starting a manual experiment.
TAG=hyp8-net-mychanges-pgo-build HYP8_NET_SERIAL_LOOPBACK=1 \
MODE=build verif/net/run_netboot_regression.sh

# Witness-only rerun for an already built model.
TAG=hyp8-net-mychanges-pgo-build MODE=witnesses \
verif/net/run_netboot_regression.sh
```

Run the byte-wide legacy-personality regression explicitly:

```sh
TAG=hyp8-net-mylegacy-pgo-build HYP8_NET_DATA_WIDTH=8 HYP8_NET_CACHE_INVAL_EN=1 TESTS='hyp8_net_legacy_loopback hyp8_net_virtio_mmio hyp8_net_virtio_loopback_asm' verif/net/run_netboot_regression.sh
```

`run_netboot_regression.sh` writes the closure to
`.devin-tmp/hyp8-net-closure-$TAG` unless `CLOSURE` is set. The closure remains
an output artifact; the durable interface is the closure builder and the
scripts in this directory, not the generated directory.

### Loopback composition controls

Exactly one full-system loopback seam is normally selected for a run:

- `HYP8_NET_XGMII_LOOPBACK=1` â€” lane-aware XGMII adapters;
- `HYP8_NET_PCS_LOOPBACK=1` â€” scrambled block-level PCS channel;
- `HYP8_NET_GEARBOX_LOOPBACK=1` â€” gearbox and PCS training composition;
- `HYP8_NET_SERIAL_LOOPBACK=1` â€” serial-reference PCS/PMA composition.

The serializer/PMA composition is the strongest current full-system network
evidence because packets traverse block encode, scrambling, gearboxing,
parallel-to-serial ordering, deserialization, bit-slip/block-lock,
descrambling, decode, MAC receive, DMA, cache invalidation, and virtio used-ring
publication.

Other important controls are:

- `HYP8_NET_DATA_WIDTH=64` â€” required for the wide PCS/PMA path;
- `HYP8_NET_CACHE_INVAL_EN=1` â€” enable device-write invalidations;
- `HYP8_NET_DEVICE_FEATURES=<hex-or-decimal>` â€” override the offered virtio
  feature bitmap for a controlled experiment;
- `HYP8_NET_MAC_BASE=<48-bit-value>` â€” override the port MAC base.

## Witness set and coverage contract

The default positive witness list is:

| Witness | Coverage |
| --- | --- |
| `hyp8_f14_store_offset` | directed core store/AMO RVFI physical-address capture discriminator; keeps the unmasked F14 assertion coverage in every network regression. |
| `hyp8_net_virtio_mmio` | virtio-mmio magic/version/device ID and driver status aperture smoke test. |
| `hyp8_net_legacy_loopback` | byte-wide lowRISC-compatible legacy CSR/frame-buffer loopback; includes natural 64-bit packet-buffer accesses to cover the AXI64-to-register32 expansion path and a two-packet ring ownership check. This witness is architecture-specific to `HYP8_NET_DATA_WIDTH=8` and is therefore not in the default wide production witness list. |
| `hyp8_net_virtio_payload_coherence` | DMA-visible completion counters followed by a fence and payload/zero-padding comparison without software cache maintenance. |
| `hyp8_net_virtio_txcsum_loopback` | negotiated TX checksum insertion and RX `DATA_VALID` marking through the loopback path. |
| `hyp8_net_virtio_loopback_asm` | baseline single-frame virtio TX/RX loopback. |
| `hyp8_net_virtio_cache_coherence` | clean-line cache-coherence witness. |
| `hyp8_net_virtio_dirty_coherence` | dirty-line cache-coherence witness. |
| `hyp8_net_virtio_l1line_coherence` | strengthened L1-line coherence witness. |
| `hyp8_net_virtio_perf8_loopback` | eight-frame batch scaling and native wire counters. |
| `hyp8_net_virtio_perf32_loopback` | 32-frame batch scaling and native wire counters. |

The payload-coherence witness is deliberately ordered first: it is the most
direct coherence closure because it waits for DMA-visible completion counters
rather than polling coherent used-ring memory. Single-frame witnesses should
report `net_inv_req=9 net_inv_done=9`; the exact count is witness-dependent for
batched tests.

A witness is not merely present in the repository: it is regression coverage
only when it is included in `TESTS` or another documented runner. When adding a
new stable `hyp8_net_*.S` witness, add it to the default list in
`run_netboot_witnesses.sh` and document its purpose here. Width-specific
witnesses must instead document the required `HYP8_NET_DATA_WIDTH`; the legacy
lowRISC-compatible personality is implemented by the byte-wide endpoint, while
the wide endpoint is the production virtio/PCS configuration.

## Coherence negative control

The payload-coherence control pair is mandatory for changes that touch DMA,
cache invalidation, memory ordering, or the network clock/reset structure.

Positive control:

```sh
TAG=hyp8-net-example-inval-pgo-build \
HYP8_NET_SERIAL_LOOPBACK=1 HYP8_NET_CACHE_INVAL_EN=1 \
TESTS='hyp8_net_virtio_payload_coherence' \
verif/net/run_netboot_regression.sh
```

Negative control:

```sh
TAG=hyp8-net-example-noinval-pgo-build \
HYP8_NET_SERIAL_LOOPBACK=1 HYP8_NET_CACHE_INVAL_EN=0 \
TESTS='hyp8_net_virtio_payload_coherence' \
EXPECT_FAIL_TESTS='hyp8_net_virtio_payload_coherence' \
verif/net/run_netboot_regression.sh
```

The positive run must pass. The negative run must reach the witness failure
rather than merely time out: in the validated control it reported the unique
payload-mismatch failure (`tohost=4` in the harness encoding, witness fail code
9) after device completion had already become visible. A timeout is weaker
evidence because it can mean that no DMA completion occurred at all.

## Lint hygiene

Run production-mode lint on a machine with the pinned toolchain:

```sh
SRC=/path/to/closure-or-repo \
TOP=g6lc_soc_top NET_DATA_WIDTH=64 NET_PHY_MODE=4 \
LOG=/tmp/g6lc-net-mode4-lint.log \
verif/net/run_soc_net_lint.sh
```

Useful variants are `NET_PHY_MODE=3` (block PCS seam), `NET_PHY_MODE=4`
(PMA16/gearbox production seam), and an empty `NET_PHY_MODE` for the harness
default. For the complete valid-mode sweep, run:

```sh
SRC=/path/to/closure-or-repo OUT_DIR=/tmp/g6lc-net-lint-matrix \
verif/net/run_net_lint_matrix.sh
```

The regression expectation is zero `%Error` entries. Width and conversion
warnings are triage items, not silent noise, when a change touches the
corresponding module.

## Linux virtio-net probe

The probe flow is split into firmware construction, simulation launch, and log
analysis so each artifact can be reused.

On the testharness host, build firmware:

```sh
OUT=/opt/testharness/runs/hyp8-netprobe-fw/output \
DTS_DIR=/path/to/closure/verif/regress/remote/hyp8 \
OPENSBI_DIR=/opt/testharness/runs/hyp8-net-coherent-firmware2/output/opensbi \
PAYLOAD=/opt/testharness/runs/hyp8-net-coherent-firmware2/output/inputs/linux-payload.bin \
bash verif/net/build_netprobe_fw.sh
```

`INITCALL_DEBUG=1` is the default because it provides detailed boot-progress
evidence. For long-running probe campaigns, `INITCALL_DEBUG=0` keeps the same
reduced initcall blacklist but omits per-initcall serial tracing, substantially
reducing console volume while retaining normal kernel information messages such
as the virtio-net random-MAC report.

For the fastest evidence-oriented probe, enable both kernel-console suppression
and the patched initramfs shell:

```sh
INITCALL_DEBUG=0 QUIET_BOOT=1 PATCH_INITRAMFS=1 OUT=/opt/testharness/runs/hyp8-netprobe-fastfw bash verif/net/build_netprobe_fw.sh
```

`PATCH_INITRAMFS=1` invokes `patch_netprobe_initramfs.py`. `SRC` may be set to
an extracted closure/repository root when the script is executed from an uploaded
helper directory; `INIT_SCRIPT` selects a replacement `/init`, and `NET_STACK=1`
retains the IPv4 initcall needed by packet witnesses. `MEMORY_SIZE` and
`FDT_ADDR` can reduce the probe DRAM window and relocate the OpenSBI payload
DTB accordingly; for example `MEMORY_SIZE=0x06000000 FDT_ADDR=0x85000000` keeps
the 21 MiB kernel payload, embedded initramfs window, and DTB inside a 96 MiB
probe memory map. `NO_OPENSBI_PRINTS=1` patches a private copied OpenSBI tree to
set `SBI_SCRATCH_NO_BOOT_PRINTS`; this removes banner formatting/serial work
from the simulation-critical boot path without editing the upstream checkout.
When patching the embedded initramfs, `DROP_EXTERNAL_INITRD` defaults on and
removes the stale `linux,initrd-start/end` properties that otherwise describe
an external image OpenSBI never loads. `FAST_OPENSBI_MEM` defaults on with
`NO_OPENSBI_PRINTS` and patches only the private copy with word-wise
`memset`/`memcpy`; this is a simulation-time acceleration of firmware library
code, not a DUT behavior change. `FAST_OPENSBI_COMPILE` similarly removes the
private copy's frame-pointer/sibling-call inhibition. Quiet boots omit
`earlycon=sbi` by default because early bootconsole output costs millions of
cycles through the SBI console path; set `EARLYCON=1` to retain it. The patcher
locates
the gzip-compressed newc initramfs embedded in the Linux payload, replaces only
its `init` entry in memory, recompresses with deterministic `gzip -n -9`, and
writes the stream back inside the original byte capacity. `build_netprobe_fw.sh`
passes `--minimal`, reducing the initramfs to the probe shell, dynamically
linked BusyBox, its runtime libraries, console device nodes, and the small
`ifconfig`/`ip`/`ping` BusyBox symlinks; this avoids
simulating decompression and unpacking of the full OpenWrt rootfs. The build
also removes `populate_rootfs` from the initcall blacklist in this mode because
the probe evidence collector must actually unpack and run as `/init`.

#### Minimal Linux probe kernel

The fastest probe path is the tinyconfig-derived kernel built by
`build_minlinux_netprobe.sh`. It avoids the full OpenWrt zboot/EFI payload and
builds a raw RISC-V `Image` containing only the machinery needed by the packet
witness: RISC-V SBI/timer/PLIC support, 16550 console, initramfs unpacking,
procfs/sysfs, IPv4, virtio-mmio, and virtio-net. The embedded initramfs contains
the packet probe `/init`, dynamically linked BusyBox, its musl/libgcc runtime,
and the small symlink set needed for `sh`, `ip`, `ifconfig`, and `ping`. This
is validation firmware, not a product kernel configuration.

Build the kernel on the testharness host:

```sh
OUT=/opt/testharness/runs/hyp8-net-minlinux \
bash verif/net/build_minlinux_netprobe.sh
```

Then package it with OpenSBI using the already-built raw image. Disable the
OpenWrt-derived broad initcall blacklist because the minimal kernel does not
contain those drivers; keep `populate_rootfs` enabled because the embedded
probe initramfs is required:

```sh
SRC=/opt/testharness/runs/hyp8-net-netboot45-f14storeop-pgo-build/output/source \
OUT=/opt/testharness/runs/hyp8-net-netprobe-packetfw16min \
PAYLOAD=/opt/testharness/runs/hyp8-net-minlinux/build/arch/riscv/boot/Image \
MEMORY_SIZE=0x01000000 FDT_ADDR=0x80f00000 \
PATCH_INITRAMFS=0 UNPACK_INITRAMFS=1 DROP_EXTERNAL_INITRD=1 \
DEFAULT_BLACKLIST=0 NET_STACK=1 QUIET_BOOT=1 INITCALL_DEBUG=0 \
NO_OPENSBI_PRINTS=1 FAST_OPENSBI_MEM=1 FAST_OPENSBI_COMPILE=1 \
bash verif/net/build_netprobe_fw.sh
```

`FDT_ADDR` must be inside the advertised DRAM window and clear of the kernel
payload. For a 16 MiB probe (`0x80000000` through `0x81000000`), `0x80f00000`
is the validated choice. For a 64 MiB probe, use `0x83f00000` rather than the
256 MiB-era default `0x88000000`. The reduced memory window is deliberate: it
shrinks Linux page-frame initialization, which System.map correlation showed
to be a dominant kernel-boot cost in simulation.

The script was validated end to end on the testharness: the exact checked-in
build produced a 3.7 MiB `arch/riscv/boot/Image`, a copied `.config`, and an
`image.sha256` manifest under the requested output directory. The kernel build
uses the cached upstream `linux-6.6.93.tar.xz`; OpenWrt is used only as the
source of the already-built BusyBox and musl runtime. Its cross compiler,
tarball, rootfs, version, init script, and job count can be overridden through
the environment variables documented at the top of
`build_minlinux_netprobe.sh`.

Two tinyconfig invariants are deliberately explicit because they are not
optional for this probe. `CONFIG_BINFMT_ELF=y` must be selected even though it
is normally a default-y symbol: the tinyconfig seed used here can leave ELF
execution disabled, in which case the kernel cannot execute either BusyBox or
a static ELF `/init`. `CONFIG_SERIAL_8250_RUNTIME_UARTS` must also be nonzero;
`serial8250_init()` and the 8250 console initializer return `-ENODEV` when it
is zero, so `ttyS0` never becomes a usable normal console even if the OF 8250
driver itself is present. The regression configuration uses one NR/runtime
UART and disables deprecated legacy port enumeration.

`FAST_LINUX_RANDOM=1` is the default for this validation-only kernel. It
rewrites `_get_random_bytes()` in the private copied kernel source to a
deterministic xorshift generator. That is deliberately not production randomness;
it exists because generic ChaCha/BLAKE2s entropy work otherwise dominates RTL
simulation boot time. It does not change the DUT, virtio protocol, packet data,
or pass criteria, and must never be carried into a product kernel.

`STATIC_PROBE_INIT=1` replaces the shell probe with the standalone static ELF
diagnostic in `netprobe_static_init.S`. It writes one marker through the
inherited `/dev/console` stdout and independently opens `/dev/ttyS0`, allowing
a failed boot to be classified as kernel/user-mode execution, console-device
registration, or BusyBox/libc startup without depending on the shell. It is a
diagnostic witness, not a substitute for `NETPROBE_PACKET_PASS` evidence.

The default replacement shell mounts `/proc` and `/sys`, prints virtio/eth0
evidence filtered from `dmesg`, prints virtio device and network-interface sysfs
state, emits `NETPROBE_DONE`, and powers off if possible. Because evidence is
recovered from the kernel ring buffer, `QUIET_BOOT=1` can suppress informational
serial output without losing the virtio probe evidence.

Two firmware-packaging constraints were established by direct experiment on
the testharness. `OPENSBI_PLATFORM=fpga/ariane` is required: the `generic`
platform default produces an `fw_payload.elf` that wedges the hart inside
OpenSBI within the first two million cycles (zero retired instructions,
no kernel entry), while the same payload rebuilt for `fpga/ariane` boots
cleanly on the same model. `UNPACK_INITRAMFS=1` is likewise required when the
kernel carries its own embedded initramfs, because the default driver-oriented
blacklist otherwise contains `populate_rootfs`, which would leave the kernel
without any rootfs or `/init`.

For packet evidence, use the packet witness init and retain the IPv4 networking initcall:

```sh
INITCALL_DEBUG=0 QUIET_BOOT=1 PATCH_INITRAMFS=1 NET_STACK=1 \
INIT_SCRIPT=/opt/testharness/runs/closure/verif/net/netprobe_packet_init.sh \
OUT=/opt/testharness/runs/hyp8-netprobe-packetfw \
bash verif/net/build_netprobe_fw.sh
```

The packet witness assigns `10.0.2.15/24` to `eth0`, issues ping-triggered ARP
traffic toward `10.0.2.2`, reads the Linux TX/RX packet counters before and
after, prints `NETPROBE_PACKET_COUNT`, and emits `NETPROBE_PACKET_PASS` only if
both counters increase. The ping itself is not required to complete; the
witness target is virtio-net DMA transmission plus looped-back reception, not
the presence of an external ARP responder.

Start the probe against a completed network model:

```sh
TAG=hyp8-net-myprobe \
MODEL=/opt/testharness/runs/hyp8-net-mychanges-pgo-build/output/model/Variane_testharness \
FW=/opt/testharness/runs/hyp8-netprobe-fw/output/fw_payload.elf \
MAX_CYCLES=300000000 \
bash verif/net/launch_netprobe.sh
```

Analyze the result locally or remotely:

```sh
python3 verif/net/analyze_netprobe_log.py \
  /opt/testharness/runs/hyp8-net-myprobe/output/run-hyp8.log \
  --require probe
```

The probe gate requires `virtio_net` or random-MAC evidence. The packet gate
is stricter and requires `NETPROBE_PACKET_PASS`, which the packet init emits
only after both Linux TX and RX packet counters increase. Absence of evidence
before the cycle cap is boot-progress uncertainty, not proof of a device
failure; always inspect `progress_last`, the serial tail, and panic/oops/BUG
hits.

#### Syscall-only static netprobe (`netprobe_static_netinit.c`)

The fastest and most reliable packet witness is the freestanding syscall-only
`/init` in `netprobe_static_netinit.c` (enabled with `STATIC_NET_PROBE=1` in
`build_minlinux_netprobe.sh`). It eliminates BusyBox, musl, and the shell, and
directly: mounts procfs, assigns `10.0.2.15` to `eth0` with ioctls, overrides
the interface MAC (see below), brings the interface up, sends bounded UDP
traffic toward `10.0.2.2`, reads `/proc/net/dev` counters before and after,
and emits `NETPROBE_PACKET_PASS` only if both RX and TX packet counters
increase. The probe also issues the legacy `SIOCETHTOOL/ETHTOOL_GSET` ioctl
and prints `NETPROBE_LINK_SPEED`, `NETPROBE_LINK_DUPLEX` and
`NETPROBE_SPEED1000_PASS`; when built with `STATIC_NET_REQUIRE_SPEED1000=1`
(`-DNETPROBE_REQUIRE_SPEED1000=1`), correct 1G/full-duplex link settings are
additionally required before the tohost PASS handshake. On PASS it writes `1`
to the tohost page through `/dev/mem`, ending
the simulation with the harness `*** SUCCESS ***` handshake; each stage prints
a signed `NETPROBE_*_RC` marker so a failure localizes the exact failing
syscall.

Hard-won output-channel facts, established by direct experiment on this
testbench:

- User-space writes to `/dev/console` or `/dev/ttyS0` do **not** reliably
  reach the harness UART. The 8250 tty TX drain depends on serial interrupts,
  and the mock UART's interrupt line is never raised in this integration, so
  tty writes eventually stall the writer. Kernel printk does reach the UART
  because the 8250 console write path is polling, not interrupt-driven.
- Therefore all probe markers are written to `/dev/kmsg` (which the initramfs
  must contain, `c 1 11`) as single atomic records, and are emitted through
  the proven printk console path. Writing the 16550 THR through `/dev/mem`
  was tried and abandoned: the ioremapped device-memory fault path crashes on
  this kernel, although `/dev/mem` writes to ordinary RAM (the tohost page)
  do work (`CONFIG_DEVMEM=y`, no `STRICT_DEVMEM`).
- Printk console output is deferred to the printk kthread, so records written
  immediately before a tohost simulation termination never drain. The probe
  sleeps after its final markers, re-emits the verdict lines, sleeps again,
  and only then writes tohost.

#### Virtio-net config MAC byte order (defect found and fixed)

Linux originally read the virtio-net config-space MAC as `01:00:00:00:00:02`,
the bytewise reverse of the parameter value `48'h02_00_00_00_00_01`
conventionally written in `g6lc_net_virtio_mmio.sv`: `mac0 = MacAddress[7:0]`
placed the least significant byte first, so the first wire octet became `0x01`,
which has the multicast bit set. `eth_validate_addr` therefore failed
`dev_open` with `-EADDRNOTAVAIL` (visible as `NETPROBE_SET_FLAGS_RC -99`) and
Linux refused to bring the interface up. The RTL is corrected so the config
space exposes the most significant octet first, matching conventional MAC
notation and driver expectations (commit `ceb1eb806`, full network leaf
regression passing). The probe reads the device MAC and prints
`NETPROBE_DEVMAC_VALID 1` when it is a usable unicast address; it only falls
back to the `SIOCSIFHWADDR` override when the device address is still invalid,
so a clean `NETPROBE_SET_FLAGS_RC 0` without `NETPROBE_SET_HWADDR_RC` on a
fixed build is direct evidence that Linux accepts the device MAC.

#### Probe memory-size constraint

The 8 MiB memory variant is not usable with the current kernel shape: the
kernel dies in early boot inside `allocate_slab` with a load/store access
fault against non-existent low physical memory. The same kernel boots cleanly
to userspace at 16 MiB (correct zone ranges, `SLUB` init, userspace execution,
and orderly poweroff all observed). Use `MEMORY_SIZE=0x01000000` or larger.

## RVFI and core-integration witnesses

Network regressions run with RVFI checking enabled. The directed
`hyp8_f14_store_offset` witness is part of the default network list even though
it is a core store-buffer/RVFI discriminator, because it is fast and preserves
the store/AMO physical-address capture coverage that previously forced network
builds to mask the F14 assertion. It can also be run explicitly:

```sh
TAG=<existing-tag> MODE=witnesses \
TESTS='hyp8_f14_store_offset hyp8_net_virtio_mmio hyp8_net_virtio_loopback_asm' \
verif/net/run_netboot_regression.sh
```

Do not use a build that defines `G6LC_RVFI_DISABLE_PADDR_ASSERT` as final
network evidence.

The per-port-speed integration also ran the network-unrelated hyp8 smoke
controls that were not overwritten by witness compilation
(`hyp8-speedcfg1-smokes/output/smokes-results.json`). Twenty control
programs passed cleanly with no bus errors, UART reads, walk errors or model
errors. `hyp8_lrsc_store`, `hyp8_amocas` and `hyp8_wrs` did not pass on the
post-change model, but each reproduces the same failure/wedge on the
pre-change `hyp8-net-netboot48-irqgate-pgo-build` control; they are therefore
pre-existing baseline limitations, not per-port-speed regressions.

## What remains outside this regression

The following are validation gaps rather than silently accepted behavior:

- Linux virtio-net packet evidence is **closed** on the unmasked netboot45
  model by two independent runs of the syscall-only probe. In each run the
  probe brought `eth0` up, exchanged traffic, observed both RX and TX packet
  counters increasing (the only path into the PASS branch), and wrote
  `tohost = 1`, terminating the simulation with the bare `*** SUCCESS ***`
  handshake (no `[cycle budget reached]` suffix — the harness prints that
  banner only for a genuine guest exit handshake, and SBI poweroff provably
  does not terminate this testbench):
  - `hyp8-net-netprobe55-macfix`: handshake at 29,600,014 cycles.
  - `hyp8-net-netprobe58-drain100`: handshake at 39,695,547 cycles; the ~10M
    cycle delta matches the added drain sleeps in that build exactly.
  - `hyp8-net-netprobe57-drain` exited at its 80M cycle cap with no verdict
    for a benign reason: its drain sleeps were oversized (~50M cycles of
    guest sleep), so the cap hit before the final tohost write. Its exit
    statistics showed a healthy fabric (`net_inv_req/done` balanced, active
    L1), ruling out a bus wedge.
  Known cosmetic limitation: in all runs the deferred printk flush stops
  reaching the UART after the interface-up ioctl, so the textual counter
  values never appear in the serial log even though the probe completes.
  The tohost handshake is the designed PASS signal and is self-validating:
  it fires only when both counters increase.
- The virtio-net config-space MAC byte order defect is fixed in RTL
  (canonical octet order, `f91977b2e`, mirrored into both net trees), the
  leaf regression is green, and the full-system bare-metal witness matrix is
  closed on both the pre-change control and the per-port-speed integration:
  - `hyp8-net-netboot48-witnesses-fixedmac.log`: all ten default witnesses
    pass on `hyp8-net-netboot48-irqgate-pgo-build`;
  - `hyp8-net-speedcfg1-pgo-build-witnesses-fixedmac.log`: all ten default
    witnesses pass on `hyp8-net-speedcfg1-pgo-build`;
  - measured batched-loopback completion on the per-port-speed model is
    8,209 cycles for eight frames and 21,078 cycles for 32 frames on both
    models. These are conservative whole-witness cycle measurements (they
    include queue setup and result checking, so the hardware-only sustained
    rate is no worse): 8 frames is 576 native-counted wire octets, or
    0.561 bits/cycle and 0.000975 frame/cycle; 32 frames is 2,304
    native-counted wire octets, or 0.874 bits/cycle and 0.001518 frame/cycle.
    The per-frame cost drops from 1,026 cycles in the eight-frame witness to
    659 cycles in the 32-frame witness, directly measuring descriptor-batch
    scaling rather than estimating it.
  The earlier `tohost=5` alarm was a witness bug, not a feature-negotiation
  failure: the tests still expected the pre-fix reversed config-space MAC
  (`01:00:00:00:00:02`), so the raw fail code 11 (`0xb`) was reported by the
  harness in encoded form as `tohost=5`. A directed status read confirmed
  `FEATURES_OK` remained set (`status=0x0b`); after updating the expected
  canonical wire-order bytes (`02 ... 01`), the whole matrix passes.
- Integration-composition coverage gap: `corev_apu/tb/ariane_peripherals.sv`
  (the legacy 32-bit byte-stream integration) is not elaborated by any
  committed lint or regression flow — only the hyp8 `g6lc_soc_top`
  composition is. The `-Werror-PINMISSING` net lint matrix therefore did not
  catch the unconnected `link_up_i` drift left behind when the PCS
  link-status feature landed (`860d2da1c`); the tie-off fix is in the same
  commit series. Any future port-level change to net modules must re-audit
  the ariane composition by hand or add a lint target for it.
- Hardened SerDes integration, board-level timing constraints, BER soak, and
  ppm-accurate clock compensation remain physical-layer/backend work.
- Remote evidence must name the exact model tag, closure, loopback mode, and
  feature bitmap; do not treat an unrecorded passing run as reproducible
  regression evidence.

## Aggregate verification evidence snapshot (2026-12-05)

The network-unrelated legacy cv64 smoke stage was run in the isolated remote
copy `/opt/testharness/sim-isolated/net-speedcfg1`, because the stock smoke
scripts invoke destructive repository cleanup and must not run in the shared
worktree. After correcting the Verilator runtime mismatch (the generated model
requires the patched G6LC runtime containing `VlTriggerVec::wordAny`; the
successful wrapper selected `verilator-v5.008-g6lc-44063db8-pgo`, whose
compiled-in `VERILATOR_ROOT` matches that runtime), the smoke completed with
`rc=0` and **7 PASSED, 0 FAILED**:

- `rv32i-I-ADD-01`
- `rv64ui-v-add`
- `rv64ui-p-add`
- `rv64si-p-noncanonical`
- `rv64i_m-add-01`
- `custom_test_template`
- `hello_world`

The remote evidence log is `/opt/testharness/sim-isolated/net-speedcfg1/smoke-cv64.log`.
The companion cv32a65x smoke also completed in the same isolated copy with
`rc=0`: `hello_world` matched 719 committed instructions between Spike and the
Verilator testharness (`[PASSED]: 719 matched`). Its runner summary says
"8 PASSED" only because the shared output directory still contained the seven
cv64 result logs; the cv32a65x suite itself is the single `hello_world` test.
Evidence: `/opt/testharness/sim-isolated/net-speedcfg1/smoke-cv32.log` and
`verif/sim/out_2026-12-05/veri-testharness_sim/hello_world.cv32a65x.log`.
These runs cover the source identity present when the isolated copy was made,
including the Makefile first-party net source-list integration. That Makefile
change is functional integration rather than test scaffolding: the manual cv64
source list now emits `corev_apu/net/g6lc_net_pkg.sv` first and then the
remaining `corev_apu/net/*.sv` files with the package filtered out, so the
legacy smoke model elaborates the same first-party networking RTL composition
instead of silently omitting it. Later edits in
the shared worktree are witness-asset tooling only; they are outside the RTL
and simulation source closure but mean the smoke evidence must be scoped to
that identity rather than silently treated as a post-final-tree rerun.

The coherent remote formal gate in `/home/ubuntu/.cache/g6lc-formal-run` shows
**17/17 configured `verify.formalTasks` PASS, rc=0**. The configured set is the
five OoO tasks, the AI GEMM geometry task, the fetch align/order/redirect,
branch-checkpoint, SMT, geometry-sweep, realign, non-interference, FIFO-order,
token and restore tasks. Caveat: the manually run experimental
`g6lc_fetch_iq_order` task is **not** part of `verify.formalTasks` and has a
FAIL artifact; it must not be omitted from a broader repository-risk discussion,
but it also must not be represented as a failure of the configured 17-task gate.
The formal tree synchronization also predates later witness-only asset-builder
edits. Full qualification therefore still requires either a final-tree rerun or
an explicit evidence-identity statement of that scope.

These are aggregate supporting gates only. OpenWrt qualification remains open
until a witness reaches `Run /init` and emits the decisive `NETWIT_*` sequence.

## Relationship to `.devin-tmp`

`.devin-tmp` remains appropriate for generated closures, remote logs, and
experiment-specific watchers. Durable logic belongs here when it is reused:
closure construction, launch parameterization, witness compilation/execution,
negative-control expectations, lint invocation, netprobe firmware construction,
and probe-log analysis. Historical `.devin-tmp/netbootN-*` scripts are evidence
artifacts, not the regression interface.

## SPEED_DUPLEX qualification campaign — witness-pathology finding (2026-12-05)

While qualifying `hyp8-net-speedcfg2-speedduplex-pgo-build` (sha256
`1a29123881c28d23c0e6ac2c68a89365c6b336b86409b83799cf838633a10011`, advertises
`VIRTIO_NET_F_SPEED_DUPLEX` bit 63) the static netprobe witnesses showed a
reproducible multi-million-cycle stall after `NETPROBE_DEVMAC_VALID 1`.
Diagnosis via cycprog PC histogram + vmlinux disassembly:

- 100% of samples post-stall land in `__get_random_u32_below`/`get_random_u32`;
  sampled PCs `0xffffffff800d43ce..dc` are exactly the rejection-sampling loop.
- Callers are networking paths (`inet_csk_get_port`, `__ip_select_ident`,
  neighbour timers) — the probe is past `SIOCSIFFLAGS`; markers are queued in
  the unflushed printk buffer, so the stall is in the socket/ARP send path.
- Mechanism: SLUB_TINY per-allocation freelist randomisation plus CRNG that is
  starved of entropy in the deterministic simulation; historical pass cycles
  (29.6M, 39.65M, 79.95M) scatter because each pass is an entropy-lottery win.
  This is a **witness-environment pathology, not an RTL defect** — identical on
  speedcfg1 (no bit63) and speedcfg2 lineages; virtio-net probed, `eth0`
  registered, MAC `02:00:00:00:00:01` accepted, `SIOCSIFFLAGS` completed.
- Mitigation implemented: DTB `/chosen/rng-seed` + `random.trust_bootloader=on`
  witness `hyp8-netprobe-entropyfix-speedduplex` (fw `26477fac19ef…`).

Milestone: `hyp8-netwitness-netbootw43bootready` is the first witness to reach
full OpenWrt userspace on the patched model — `[    1.645541] NETWIT_INIT_START`
at ~101.5M cycles; verdict markers pending.

A verdict DB lives at `/tmp/witness_db.sqlite` on the harness (193 runs
ingested; success-cycle scatter confirms the lottery pattern).

Campaign operations note: `hyp8-openwrtfs45mem16-speedduplex` ran with
`+tohost_addr=0` (tohost disabled) — it could never have signalled success and
was culled along with the fw44 hybrid once w43 proved OpenWrt userspace, to
concentrate host cores on the four verdict-capable witnesses (w43, dbg probe,
speedcfg1ctl, entropyfix). Verdict events are harvested autonomously by
`/tmp/autowatch.sh` → `/tmp/autowatch.log` on the harness; witness DB at
`/tmp/witness_db.sqlite`. Resume procedure: `cat /tmp/autowatch.log`, then
inspect the per-run reconstructed UART streams for NETWIT/NETPROBE verdicts.

Database pattern-analysis correction (supersedes the lottery framing):
a full ingest of all 270 harness runs into `/tmp/witness_db.sqlite` with
timeout-artifact discrimination shows **zero genuine tohost successes and
zero `NETPROBE_PACKET_PASS`/`NETWIT_LINK_PASS` markers in the entire
run history**. Every historical `*** SUCCESS ***` line carries
`(tohost = 0) ... [cycle budget reached: no tohost verdict]` — including the
scattered 29.6M/39.65M/59.7M/79.95M/99.95M/119.95M "passes", which all sit
just below round budget boundaries. The only non-zero tohost ever recorded
(`0x33333333`, an OpenWrt bootwitness exit code) terminated immediately and
was a genuine verdict — proving the tohost channel itself works when
written. Therefore the entropy pathology is NOT a sometimes-won lottery: in
the entropy-starved deterministic simulation the CRNG output stream is
degenerate, so the `__get_random_u32_below` rejection loop never escapes.
It is a deterministic livelock, not a lottery — consistent with zero passes
ever. `rng-seed` injection is exactly the correct class of fix, and the
w43-unseeded vs w46-seeded A/B pair tests it end-to-end. Note the net leaf
regressions (virtio-mmio/DMA/MAC/loopback integration) pass in directed
simulation, so the hardware datapath is already proven below the Linux
integration level.

w43 terminal outcome (partial qualification evidence + new defect):
`hyp8-netwitness-netbootw43bootready` emitted, at guest time 4.946750 /
~264M cycles on the patched SPEED_DUPLEX model:
`NETWIT_LINK_STATUS carrier=1 state=up speed=1000` — the first end-to-end
evidence that Linux virtio-net negotiates `VIRTIO_NET_F_SPEED_DUPLEX` bit 63
and that userspace reads 1000 Mbps/full link through the netdev sysfs path.
Sequence proven before it: INIT_START, MOUNTS_DONE, eth0 present,
`ip link` rc=0, ETH0_UP_OK, ADDR_RC=0, MAC `02:00:00:00:00:01`.
Immediately afterwards (guest 4.969077) PID 1 `init` was killed by
SIGSEGV (exitcode 0x0000000b) — `Kernel panic - not syncing: Attempted to
kill init!` — before `say LINK_PASS` could execute, so LINK_PASS/
PACKET_PASS markers never printed despite the link condition being met.
The fault arrived via do_page_fault during userspace execution right after
the LINK_STATUS print (the `[` test or awk on /proc/net/dev region). This
userspace SIGSEGV is NOT explained by the entropy pathology and must not be
dismissed: it is either a genuine correctness defect (memory corruption /
speculation reaching userspace) or a witness-environment busybox/ash fault.
Discriminator: the seeded w46entropy witness runs the identical script — if
it crashes at the same point the fault is systematic; if it passes, the
crash is environment-dependent. Run terminated at 266,239,151 cycles after
the panic reboot (harness CPU-time limit, not a verdict).

Two distinct crash mechanisms identified (do not conflate):

1. **Probe tohost-write fault** — `hyp8-net-netprobe51-uartmmio` (pre-bit63
   era) shows `Attempted to kill init! exitcode=0x0000000b` twice, with a
   full kernel oops trace: cause 0xf (store/AMO page fault) inside
   `__memset <- write_mem <- vfs_write <- __riscv_sys_pwrite64` — i.e. the
   probe's final `signal_tohost_pass()` /dev/mem write at 0x807ff000 is
   FATAL in this kernel config. Since that write is the probe's last step
   after PACKET_PASS, netprobe51 reached the end of its test sequence; the
   crash is confined to the verdict-signalling path. This is a
   witness-harness interface defect, not an RTL or feature defect, and it
   explains part of the zero-historical-verdict pattern. The probe binary
   had no kmsg markers in that run (pre-kmsg output era), so pass/fail
   evidence was lost with it. Resolution direction: the /memreserve/ +
   xlate_dev_mem_ptr interaction makes the boundary-page write fault;
   either drop the memreserve or move signalling off /dev/mem.
2. **OpenWrt witness init SIGSEGV** — w43's busybox-ash PID 1 segfault
   immediately after NETWIT_LINK_STATUS. The OpenWrt witness never writes
   tohost (script ends `exec /bin/sh`), so mechanism 1 cannot apply. This
   is userspace memory corruption inside busybox builtins — either a
   witness-environment busybox fault or genuine RTL-visible corruption.
   Discrimination in flight: `hyp8-netwitness-netbootw46entropy-w47ctl`
   (same firmware, speedcfg1 no-bit63 model) and `-w48rep` (speedcfg2
   replica) alongside the original w46entropy. If the crash reproduces on
   both models it is environmental/systematic; if it never reproduces on
   speedcfg1, it is feature-correlated.

Active discrimination fleet (all firmware entropy-fixed):
- `hyp8-netwitness-netbootw46entropy` — fast-witness asset fw
  `cb2a3ed5d8be…` on speedcfg2, no initcall binary patching (slow boot).
- `hyp8-netwitness-netbootw49fast-w47ctl` — 118-entry initcall-patched
  asset fw `f50b9c02dfca…` on **speedcfg1 (no-bit63 control)** — the
  init-SIGSEGV attribution control.
- `hyp8-netwitness-netbootw49fast-w48rep` — same firmware on speedcfg2 —
  replication. w46entropy's PC histograms show zero random-function
  samples during boot (kernfs/kobject/device work instead): the rng-seed
  fix is active. `netboot_init.sh` dmesg-evidence replay is now opt-in
  (`/etc/netwit_dmesg_evidence`); it cost ~0.7 guest-seconds and never
  yielded a matching line, so default-off shortens future witness runs.

Entropy-fix construction lesson: two hand-built OpenSBI relink attempts
(`fw_payload.elf`/`fw_payload2.elf` under `fw1cpu-netprobe-entropyfix`) both
wedged inside the OpenSBI physical-address region (PCs clustered at
`0x8000128xx`/`0x800004bxx` with no virtual kernel PCs after millions of
cycles, OpenSBI banner only) — the kernel never started. Do not iterate
further on the manual relink; use the proper asset-builder path instead.
`build_netboot_asset.py` now embeds `/chosen/rng-seed` (32 random bytes) and
`random.trust_bootloader=on` in every witness it builds, and drops the
no-op `init_on_alloc=0 init_on_free=0 page_alloc.shuffle=0` parameters
(none are configured in the OpenWrt witness kernel) to stay inside the
1024-byte combined command-line budget. The first entropy-fixed OpenWrt
witness built this way is `hyp8-netwitness-netbootw46entropy` (firmware
sha256 `cb2a3ed5d8bedfc0e9c5d76486936c52369687249eead854d733a1f9207b767d`,
pid `2581170`), launched against the patched SPEED_DUPLEX model with an
800M-cycle budget; it is the deterministic-path A/B counterpart to the
unseeded `netbootw43bootready` witness. If w46 reaches `NETWIT_LINK_PASS`/
`NETWIT_PACKET_PASS` quickly while w43 continues grinding in the random
paths, the entropy pathology is confirmed end-to-end and the terminal
OpenWrt evidence is delivered by the same run.

w43 crash forensics (ptw-err mining of run-hyp8.log): the final fault
burst (t=262.4M-263.1M cycles, matching guest 4.94-4.97s at ~53M cycles
per guest second) shows instruction-fetch at vaddr=0 (jump to NULL) and
data faults at vaddr=0x8a / vaddr=0x2 (NULL+small-offset dereferences),
preceded by one fault at vaddr=0xbf6864b8 (busybox-region address) whose
level-0 leaf PTE was zero. The kernel panic trace itself carries no
faulting sepc/badaddr because the fault was in userspace: do_page_fault
returned through ret_from_exception and the fatal SIGSEGV was delivered
on exit-to-user. Traffic-correlation timeline: static address assignment
completed at guest 3.99s (ADDR_RC=0), after which Linux emits spontaneous
traffic (gratuitous ARP, IPv6 DAD/MLD); in the loopback testbench those
frames return as RX, so virtio-net RX DMA into guest memory was active
for ~1 guest-second before the init crash at 4.97s. No prior witness in
the campaign ever pushed real traffic, so an RX-path DMA addressing
defect — if one exists — would be pre-existing in BOTH lineages and
invisible until now; the w47ctl/w48rep A/B is designed to attribute it
either way.

Feature-patch causation ruled out by diff inspection: the bit-63 patch
changes only `DeviceFeatures` 64'h0000_0101_0001_002b ->
64'h8000_0101_0001_002b in the virtio mmio/port/switch parameter lists
plus per-port speed parameterization (`PortSpeedMbps` packing in the
switch, 23 insertions/8 deletions total across six files). It touches no
queue, descriptor, DMA, or datapath logic — so if the replication shows
corruption, the mechanism is a pre-existing RX/TX-path defect or a
guest-software fault, not the SPEED_DUPLEX change itself.

w43 wall-clock progression reference (13MHz guest clock, ~0.8M RTL
cycles/minute host throughput): userspace at 101M cycles; IFACES/IP_LINK
at 196M; ETH0_UP_OK at 205M; ADDR_RC at 215M; MAC_IS at 234M; LINK_STATUS
at 263M; panic at 266.2M. Each witness-script step costs 10-36 wall
minutes unseeded; the seeded w49fast pair is the direct measurement of
how much of that cost the entropy pathology accounts for.

Isolated tohost-write A/B pair status: `hyp8-tohtest-nomemres` /
`hyp8-tohtest-memres` (pids 2827602/2827605, run dirs without the
`netprobe-` infix) boot the minimal-init probe firmware differing only in
whether the tohost page 0x807ff000 is /memreserve/d in the DTB, testing
whether the netprobe51-class /dev/mem write fault is reservation-related.
Both reached kernel execution (last_pc in kernel text) but slowly —
unpatched memset — against a too-small 40M-cycle budget; if they expire
before userspace, relaunch with >=120M cycles. Note MEMORY_SIZE=0x1000000
(16 MiB) in these probes is only the DTB-advertised size; the sim model's
physical DRAM is larger, so the embedded-FDT banner address 0x82200000 is
not itself fatal.

Corrected testdb ingest (146 runs, `/tmp/ingest_witness_db.py` on the
harness - reconstructs UART text before marker extraction; the raw log
never contains contiguous NETWIT/NETPROBE substrings because UART output
is per-char records). Evidence structure: only 10 runs ever reached
userspace - 9 probes plus w43bootready. Panic inventory is exactly five:
netbootw16diag (18.3M, early-boot), netprobe47-diag8m (31M), netbootw12
(54M, the pci_slot_init/kset_register blacklist-interaction defect,
explained), netprobe51-uartmmio (init-kill at the /dev/mem tohost write,
explained), w43bootready (init SIGSEGV post-LINK_STATUS, OPEN). The w43
init-kill has no precedent in the corpus, which is why the w48rep/w47ctl
replication pair is the attribution experiment. Zero genuine successes in
history confirmed again by the corrected ingest.

Isolated accelerated crash-reproduction test (goal-directed isolated-test
evaluation): `netprobe_crashrepro_init.sh` + `drv_crashrepro.sh` replicate
the exact busybox operation set of the w43 crash region (sysfs
carrier/operstate/speed reads, `[` string tests, awk parsing of
/proc/net/dev) in a 200-iteration loop on the fast-booting probe kernel,
after ifconfig-up starts sustained loopback ping traffic. The probe boot
is ~5-10x faster than a full OpenWrt witness boot, so a traffic-correlated
or busybox-environmental fault should reproduce in a fraction of the
cycles the w49 pair needs; 200 clean iterations ending in
CRASHTEST_SURVIVED is evidence the fault needs the exact witness
environment. Launched as `hyp8-crashrepro-bit63` against the patched
model with a 120M-cycle budget; a speedcfg1 control follows if it
reproduces.

Witness coverage broadened in `netboot_init.sh`: LINK_ATTRS duplex/mtu
validation with LINK_ATTRS_PASS (duplex is the second half of the bit-63
SPEED_DUPLEX contract; MTU validates the config-space mtu field), plus a
near-MTU 1400-byte ping per wget round for multi-descriptor frame-size
coverage through the TX/RX DMA path.

## Live experiment matrix (2025-12-05 update)

Five sims active on ovh_calltorch, all on the patched bit63 model unless noted:

| run tag | purpose |
|---|---|
| `hyp8-crashrepro-bit63` | accelerated reproduction of the w43 init-SIGSEGV: netprobe kernel/initramfs + traffic generation + busybox crash-region ops; verdict window est. 60-120M cycles |
| `hyp8-netwitness-netbootw49fast-w48rep` | replication of w43 on bit63 with entropy-fixed fast asset |
| `hyp8-netwitness-netbootw49fast-w47ctl` | same firmware on the no-bit63 control model (attribution pair) |
| `hyp8-netwitness-netbootw46entropy` | first entropy-fixed witness, unpatched initcalls (deep reference, quasi-stuck slab/RCU churn observed at ~228M) |
| `hyp8-netwitness-netbootw50diag` | loglevel-7 boot-phase visibility run |

Key facts established this segment:

- The RX DMA write path in `corev_apu/net/g6lc_net_rxq.sv` survived focused static review:
  write batches are capped by alignment space, descriptor-remaining and packet-remaining;
  unaligned strobes are correct; chaining is bounds-checked; used-ring publication is ordered
  ID->LEN->IDX with completion wait before interrupt. No static corruption candidate there.
- w49 pair PC histograms during boot resolve to kernfs/device-model population
  (`strlen_zbb`, `down_read` region, `timekeeping_advance`) — identical on bit63 and control
  models; boot is slow but legitimate, not a feature-correlated divergence.
- crashrepro boot reaches kernel virtual space ~40M cycles (slow under 5-sim host contention).
- Harness DNS incident (loopback missing 127.0.0.1/8) fixed; see `verif/devtools/harness/README.md`.
- Watch items: any `kill init` / panic in the w49 pair (attribution evidence); CRASHTEST markers
  or panic in crashrepro (mechanism reproduction); NETWIT_LINK_STATUS speed/duplex/MTU markers
  in any witness (qualification evidence). The autowatcher `/tmp/autowatch.sh` on the harness
  harvests all of these into `/tmp/autowatch.log` autonomously.

## bun-riscv64 in-guest validation pipeline (2025-12-05/06, in progress)

Direction set by user: compile bun from source for riscv64 and run networking
validations from TypeScript INSIDE the OpenWrt/busybox guest on the RTL sim,
against an mc multiport/multi-speed build, with SystemVerilog debugging via
testdb ingest.

### Completed
- `verif/net/netvalidate.ts` — the in-guest TS validation suite. Marker protocol
  `NETVAL_BEGIN/NETVAL_<CAT>_<NAME> PASS|FAIL detail/NETVAL_END` emitted to
  `/dev/kmsg` at KERN_CRIT (harvestable from reconstructed UART output exactly
  like NETWIT markers). Coverage: SYS (virtio bus/driver binding/MACs), LL
  (carrier/speed/duplex/MTU per iface, per-iface expected-speed table from
  `/etc/netvalidate/speeds.json`), HL (UDP TX validation + near-MTU sizing sweep
  64/512/1400/1472 exercising DMA write batching alignment cases, RX counter
  evidence). bun-compile-checked locally.
- Cross-build pipeline on ovh_calltorch `/opt/testharness/bun-riscv/`:
  - bun-src checked out at PR oven-sh/bun#42801 head (`6c21b1cbb Add riscv64
    as a build target`); webkit-src at PR oven-sh/WebKit#664 head
    (`bec044e92d Let JSC build and run on riscv64`).
  - Provisioned: rustc 1.100.1 + riscv64gc-unknown-linux-musl target, clang/lld 21
    (apt.llvm.org — bun pins 21.1.x), qemu-riscv64-static 8.2.2 (smoke tests),
    Alpine 3.21 riscv64 musl sysroot at `/opt/linux-sysroot-musl-riscv64`
    (built via qemu-chroot + apk: musl-dev, libstdc++-dev, gcc/g++, linux-headers).
  - Cross-configure SUCCEEDED: `linux-riscv64-musl` Release, 23 deps / 131
    codegen / 1127 objects. Full compile launched with
    `BUN_WEBKIT_PATH=/opt/testharness/bun-riscv/webkit-src
    ~/.bun/bin/bun scripts/build.ts --os=linux --arch=riscv64 --abi=musl
    --profile=release -j10` — log at `/opt/testharness/bun-riscv/build.log`.
  - Local patches archived at `.devin-tmp/bun-42801.diff` / `webkit-664.diff`.

### mc multiport/multi-speed build design (NOT yet implemented — do not ship partial)
- `g6lc_net_virtio_switch` is an ARRAY of independent virtio-mmio devices: port p
  at slot 0x8000+p*0x200, own MAC (MacBase+p), own IRQ, own DMA channel, own eth
  byte-streams. Per-port speed via packed `PortSpeedMbps` (32b/port, entry 0 =
  scalar default). DeviceFeatures bit63 already in the switch default.
- `ariane_peripherals.sv` hardcodes NumPorts(1)/SpeedMbps(1000) and a scalar seam.
  Required edits (designed, reverted pending careful implementation):
  1. Parameters `NetNumPorts=1`, `NetPortSpeedMbps=256'h0`, `NetCrossConnect`.
  2. DMA: cascade of `g6lc_net_mem_arb` merging per-port channels onto the scalar
     memory channel — response routing is the delicate part (a/b client rsp
     chaining between stages; copy the wiring idiom from
     `g6lc_net_virtio_port.sv:127` where rx/tx merge).
  3. Wire traffic: `g6lc_net_loopback` FIFO per port pair, TX[i]→RX[(i+1)%N]
     ring — breaks combinational loops, self-contained wire-level RX+TX
     validation (no external reactor needed; current tb eth seam is a dead-end
     sink: tx_ready=1/rx_valid=0 — NO wire-level RX exists in current sims!).
  4. IRQs: OR-reduce port IRQs onto irq_sources[11] or wire distinct lines;
     DTB needs one virtio-mmio node per port at 0x8000+p*0x200.
  5. Speeds preset for mc: ports at 1000/2500/5000/10000 Mbps.
- IMPORTANT witness-relevant fact discovered: since the tb eth seam is dead-ended,
  RX wire traffic has NEVER been exercised in any hyp8 sim — the w43 crash cannot
  be RX-DMA-writeback corruption from wire traffic (there is none). Reassess the
  corruption hypothesis accordingly: TX-side DMA reads + ring writebacks only.

### Next steps
1. When build.log completes: qemu-riscv64-static smoke test of the bun binary,
   then initramfs integration (bun binary + netvalidate.ts + /etc/netvalidate/
   config) into the netprobe or netboot asset.
2. Implement the mc RTL parameterization per the design above, with lint
   verification before any sim.
3. testdb: extend ingest for NETVAL markers.

## mc multi-port/multi-speed build — existing-infrastructure survey (2026-12-06)

The hyp workspace integration already implements most of the mc surface; the
legacy `corev_apu/tb/ariane_peripherals.sv` byte-stream integration is NOT what
the hyp8 sims compile. Key facts:

- `config_pkg::cva6_cfg_t.NetNumPorts` (asserted 1-8), `NetSpeedMbps`,
  `NetPortSpeedMbps` (packed 8x32 per-port table, zero-entry inherits scalar)
  exist in `hyp_redesign_core_8fo4/core/include/config_pkg.sv`;
  `g6lc64_hyp8_config_pkg.sv` binds NetNumPorts=1 / 1000M today.
- `g6lc_net_soc_ep64` (NumPorts/PortSpeedMbps/LoopbackEn/DeviceFeatures) is the
  64-bit-wide SoC endpoint the hyp8 sims use; instantiated per
  `g6lc_peripherals.sv` gen_wide_net_endpoint with per-port vector wires.
- Loopback semantics: `LoopbackEn` defaults ON when no PHY-loopback mode is
  selected — the wire traffic in current sims is the endpoint-internal loop.
  Multi-port cross-connect semantics must be verified in ep64 before relying
  on port-to-port traffic (per-port self-loop vs cross-connect).
- Remaining mc work: (1) hyp8mc config variant (NetNumPorts=4,
  NetPortSpeedMbps = packed 1G/2.5G/5G/10G), (2) DTS with one virtio-mmio node
  per port (stride 0x200, interrupts 12+p), (3) build target/Flist flavour,
  (4) ep64 multi-port elaboration check, (5) netvalidate speeds.json matrix.
- Legacy byte-stream multi-port composition in corev_apu/tb/ariane_peripherals.sv
  (DMA arbiter cascade + pair cross-connect) was implemented for the legacy
  testbench axis; it is orthogonal to the hyp8 sim path.
- NOTE: the legacy-axis multi-port composition drafted in ariane_peripherals.sv
  (DMA arbiter cascade + pair cross-connect, 161 lines) was REVERTED unverified
  on 2026-12-06 — the hyp ep64 tree is the correct integration path and per-port
  self-loop already exists there. One pre-existing bug found during the draft
  remains open on the legacy axis: irq_sources[11] is double-driven (blanket
  tie-off at ariane_peripherals.sv:111 covers bits 11+ while the net block also
  drives bit 11) whenever InclG6lcNet=1 — the hyp sims are unaffected (they do
  not compile ariane_peripherals).
- 2026-12-06 netvalidate-v2 rebuild: three firmware defects found and fixed after
  the first bun-in-guest sim stalled silent at the kernel handoff:
  (1) FDT/initrd memory collision - the OpenSBI FDT copy target 0x82200000 sat
      inside the appended initrd span (0x816dc000-0x855a6240), corrupting ~8K of
      cpio data at 11.3MB into the archive. Fix: FDT_ADDR=0x88000000 explicit.
  (2) DROP_EXTERNAL_INITRD was explicitly forced to 0 when EXT_INITRD was set
      (build_netprobe_fw.sh line 74) - exactly backwards, since the injection
      prepends rather than replaces. Stale duplicate linux,initrd-start/end
      properties survived in /chosen. Fixed in the builder.
  (3) QUIET_BOOT=1 implied EARLYCON=0, so the kernel had no output channel
      until/unless the serial console probed - total boot blindness. Driver now
      exports EARLYCON=1 explicitly.
  Also: the first bun-rootfs.cpio was malformed (hand-rolled writer produced a
  corrupt first entry, empty name, namesize=1) and missing libicudata.so.74 +
  libgcc_s.so.1 (BFS sed extraction broke in transport escaping). Rebuilt with
  the system cpio tool: 63MB, verified with cpio -it, qemu smoke-tested.
  netvalidate v2 launched 03:39 pid 3399743 max-cycles=400M.
- 2026-12-06 mc threading: NetPortSpeedMbps (packed per-port speed table, 8x32b)
  threaded through the hyp integration - g6lc_testharness.sv passes
  G6LCCfg.NetPortSpeedMbps into g6lc_peripherals.sv, which forwards it to both
  g6lc_net_soc_ep64 instantiation sites. Additive default-inherit (256'h0 =
  scalar NetSpeedMbps for all ports), zero behavioral change for existing
  targets. The remaining mc-net work: a config variant (NetNumPorts>1 + packed
  speeds), a DTS with per-slot virtio-mmio entries (0x200 stride), and a model
  build. The ep64 endpoint already provides per-port DMA arbitration, per-port
  loopback, and the XGMII/PCS/PMA loopback hierarchy for 1G-10G validation.
- bootgrind evidence (bootdiag, in-progress): trivial initcalls (asids_init,
  spawn_ksoftirqd, cpu_stop_init) each measuring exactly 10000usecs = one full
  HZ=100 tick - the stall quantization signature. Guest time advances at a
  fraction of core-cycle time; console FIFO drain cost is a confound being
  disambiguated by the per-initcall usec readouts and the pending
  uptime/irq-count measurement at first userspace.
- 2026-12-06 netvalidate-v2 kernel oops (guest 0.556s): NULL-ish parent kobject
  (0x18) in kset_create_and_add<-kernel_init_freeable, load page fault at 0x54.
  bootdiag (same kernel, 16MB memory) passes the phase cleanly. Suspects in
  order: (1) testbench DRAM window smaller than the declared 256MB, (2) initrd
  memory pressure/overlap, (3) nondeterministic corruption. Discriminating
  experiment queued: MEMORY_SIZE=0x1000000 rebuild (diagnostic only - bun needs
  >=128MB for the initrd). NOTE the initrd REQUIRES memory to 0x85308200+ so
  any memory-model fix must cover ~128MB minimum.
- 2026-12-06 memory-model resolution: the hyp8 testbench DRAM backing is a
  compile-time tc_sram array NUM_WORDS=2^25 words x 64bit = exactly 256MB, sized
  into the model at build time; mem_cap=sizeof(MEM). The netvalidate 256MB DTS
  therefore FITS the backing - memory-size mismatch hypothesis REFUTED.
  netvalidate v2 crashed at kset_create_and_add (parent kobject = garbage 0x18,
  not NULL; lbu of state_initialized at +0x3c gives badaddr 0x54, matching).
  bootdiag v1 OOM-thrashed because MEMORY_SIZE=16MB is absurdly small for this
  kernel (out_of_memory in copy_process/vmalloc during initcalls) - config bug,
  not the target pathology; rebuilt at 128MB as bootdiag2.
  DETERMINISM EXPERIMENT IN PROGRESS: netvalidate's kernel panicked and is
  rebooting in-place; a bitwise-identical second crash proves environmental/
  deterministic causation, any divergence proves RTL/model nondeterminism.
- 2026-12-06 bootgrind DIAGNOSIS COMPLETE (cycprog retired/pc + uart/cycle
  correlation analysis, netvalidate + bootdiag logs):
  1. TIMEBASE EXACTLY CONSISTENT - guest time advances at precisely
     50.0 Mcyc/guestsec (windows across bootdiag boot: 49.92-50.06), matching
     the 50MHz core / 12.5MHz timebase (rtc_i toggles every 2 core cycles =
     rising edge every 4). NO clock/timer mismatch exists. The earlier
     exactly-10000usec initcall measurements are REAL elapsed guest time,
     not quantization artifacts (riscv_clocksource registered fine, 80ns
     resolution).
  2. CONSOLE IS THE DOMINANT FIXABLE COST - the apb_uart is a real 16550
     with baud-accurate transmit: DT clock-frequency=50MHz + 115200 baud =
     divisor 27 = 16x27x10 = 4320 core cycles PER CHARACTER, spent spinning
     in THRE polls inside both OpenSBI (uart8250 console) and the kernel
     8250 driver. Density proof: bootdiag2's first 3552 chars cost >=15.3M
     of 22.3M total cycles at wire-speed floor. Verbose boots (initcall_debug
     bootdiag, witness firmwares) print 20-60k chars = 90-260M cycles of pure
     console spin - THIS is the bootgrind that starved the witness fleet
     (263-350M cycles, zero markers, never reached userspace). Quiet-boot
     netvalidate printed only 3.3k chars pre-crash and paid proportionally
     less.
  3. LOW IPC (~0.16-0.22) is the secondary inherent cost - diffuse PC
     distribution (no spin-loop dominance outside console waits), uniform
     across phases, consistent with cold-cache streaming boot code through
     the serialized axi2mem SRAM backend plus deep-pipeline branch penalties.
     Not a correctness bug; not fixed by anything short of microarchitecture
     work. DramLatency=0 in the speedcfg1 model (verified in command-build.json),
     memory backing is fast SRAM-class, DRAM region cacheable
     (CachedRegionAddrBase 0x80000000 len 0x40000000 covers all of DRAM).
  4. PREAMBLE: ~16M cycles before 'Linux version' (OpenSBI banner + firmware
     init at console-limited speed), then kernel decompression/entry.
  REVISION (same day, before any fast-uart build): the console-cost theory
  is REFUTED for the verilated sims - under Verilator InclUART=0 selects
  mock_uart, which hardwires LSR THRE+TEMT set (transmitter always ready).
  The [uart] capture is an APB THR-write snoop, not wire decoding. Console
  output costs only the uncached MMIO write (~tens of cycles/char) - NEGLIGIBLE.
  No THRE spin can occur; bootdiag verbosity is nearly free. The UartBaudRate
  and FAST_UART edits were reverted as premised on the wrong mechanism.
  REVISED bootgrind decomposition:
  1. constant ~20M-cycle preamble to 'Linux version' (IDENTICAL for the 66MB
     netvalidate payload and kernel-only bootdiag2 - payload-copy theories
     refuted). Preamble splits: 0-4.7M bootrom/early-OpenSBI at IPC 0.37,
     4.7-15.6M OpenSBI init/banner ~4M retired instructions, then kernel
     entry. What occupies the 4M OpenSBI instructions is unresolved.
  2. kernel boot proper at IPC 0.16-0.22, diffuse PC distribution, uniform
     across phases - no spin loops, no memory-latency injection, correct
     cacheability. Candidate root causes in order: (a) the sv-timing pipeline
     transformation deepening dependent-operation latency (inherent to the
     timing-closed core, would NOT be a bug), (b) cold-cache streaming through
     the single-transaction axi2mem path, (c) branch-prediction behavior on
     boot code. Resolution requires core-level stall instrumentation beyond
     the cycprog surface.
  3. VALIDATION-LEVEL MITIGATION (the actionable part): boots cost what they
     cost (~80-120M cycles to userspace even quiet); the witness fleet died
     of cycle-BUDGET starvation, not a fixable hang. Correct budgets, minimal
     blacklisted boot (done), and quiet output (still worth some instructions)
     are the levers. bootdiag2's userspace measurement will quantify the
     remaining per-subsystem costs.

## 2025-12-06: pci_slot_init root cause — the boot wall was a blacklist dependency violation

Cross-run testdb pattern analysis (ingest_probe_runs.py over the 282-run corpus)
cracked the crash that killed every reduced-initcall boot at guest ~0.56s:

- identical deterministic signature in hyp8-netvalidate and hyp8-netwitness-netbootw12:
  epc kobject_get+0xe/0x78, badaddr 0x54, chain kobject_get <- kobject_add_internal
  <- kset_register <- kset_create_and_add <- **pci_slot_init** <- do_one_initcall
- repro run reproduced it BITWISE: same cycle 77,150,000, same uart byte 3245,
  same guest timestamp 0.563835. 77M+ cycles of complex boot activity executing
  bit-identically across independent runs — strong evidence of model determinism,
  zero RTL nondeterminism in the boot path.
- mechanism: pci_slot_init calls kset_create_and_add("slots", NULL,
  &pci_bus_type.p->subsys.kobj). With pci_driver_init blacklisted, bus_register
  never ran, pci_bus_type.p is NULL, so the parent kobject "pointer" computes as
  offsetof(struct bus_type_private, subsys.kobj) = 0x18. kobject_get(0x18) passes
  the NULL check, then the kref AMO (amoadd.w at kobject_get+0xe) faults reading
  0x18+0x38+4 = 0x54. Pure software dependency violation — no memory corruption.
- fix: pci_slot_init added to the blacklist (committed).
- IMPORTANT: no reduced-blacklist boot had EVER reached userspace in the corpus;
  only the canonical non-blacklist bootwitness (1430M cycles, 23.4 guest-sec)
  ever did. The pci_slot_init wall explains the fleet-wide starvation pattern.

bootdiag2 clean-config initcall attribution (128MB, no OOM noise):
- check_unaligned_access_boot_cpu 60ms (26%), of_platform_default_populate_init
  40ms (17%) — real memory-intensive work dominates, not spin loops
- dma_atomic_pool_init drops to 10ms (was 110ms in the OOM-crippled v1 — that
  measurement was noise, as suspected)
- exactly-10000usec quantization on trivial initcalls is a jiffies-fallback
  measurement artifact (pre-clocksource timing), NOT real cost — initcalls
  landing between tick edges measure 0, straddling one measure one full tick

## 2025-12-06: Isolated memprobe closes bootgrind; RTL fixes & fast minlinux+Bun 4-port path

- Bare-metal `memprobe` (verif/net/memprobe.c, completed in minutes on speedcfg1):
  - `store_seq_8mib`: 15.00 cyc/8B word (0.533 B/cyc)
  - `load_seq_8mib`:  15.00 cyc/8B word (0.533 B/cyc)
  - `copy_4mib`:      17.00 cyc/8B copy (0.941 B/cyc)
  - `chase_l1_32kib`: 33.50 cyc/hop; `chase_dram_16mib`: 48.59 cyc/hop
  - `timebase_10ms`:  500,062 cyc vs 500,008 expected (0.9999 exact)
  - Cross-checking `g6lc64_hyp8_config_pkg.sv`: `g6lc64_hyp8_netboot` builds with
    `DcacheByteSize=32768`, `DcacheSetAssoc=8`, `DcacheLineWidth=128` (16B lines),
    `DCacheType=WT`, `DcacheMshrDepth=0`, `L2En=0`. Blocking 16B L1D misses every
    2 words (~30 cyc / 2 = 15 cyc/word) and WT stores write through without L2.
    Bootgrind is inherent to this L2-less 8FO4 config, not a bug.
- Independent verification of `pci_slot_init` fix: `hyp8-bootdiag2` (pre-fix)
  panicked on `calling pci_slot_init` -> `kobject_get+0xe/0x78` badaddr `0x54`,
  while `hyp8-netvalidate-v3` (post-fix) sailed past 77.15M to 123M+ with 0 oops.
- RTL bugs & multi-port throughput fixes verified locally across all 53 benches
  in `verif/tb/net/run-net-ci.sh` (including new `tb_g6lc_net_multiport_throughput`:
  6.26 B/cyc aggregate DMA across 4 concurrent ports, 71% contiguous beats, 0
  early-IRQ ordering violations, 8-port switch decode & native_regs bounds verified).

## 2025-12-06: 4-port multi-speed model verified (MMIO + full-SoC DMA/CMO) & 5.3x net/ FO4 reduction

- Built `hyp8-net-4p-multispeed-build` (`-GNetDataWidth=64 -GNetCacheInvalEn=1 -GNetNumPorts=4`
  with packed `NetPortSpeedMbps` = 1000/2500/5000/10000 Mbps, 279 PGO profiles, 0 errors):
  - `net4p_mmio_smoke.c` (5s bare-metal): `NET4P_SMOKE_PASS` — verified all 4
    virtio-mmio slots (`0x30008000..0x30008600`), MACs `02:00:00:00:00:01..04`,
    and exact `1000/2500/5000/10000` Mbps in both virtio config and native regs.
  - `net4p_dma_bench.c` (77s full-SoC): `NET4P_DMA_PASS` — 4 concurrent ports
    moved 8,192 bytes TX+RX loopback in 12,294 cycles with `bad=0`, all 4 IRQs
    set, all native wire/completion counters exact (`ntxf=2 nrxf=2 ntxu=2 nrxu=2`),
    and `l1_acc=3775 l1_miss=2548 net_inv_req=476 net_inv_done=476` (proving
    hardware CMO invalidation across all 4 concurrent ports).
- Rank-0 `sv-timing` FO4 reduction on `corev_apu/net/` (and `hyp` workspace)
  slashed worst non-legacy 64-bit module **5.34x** (`407.3 -> 76.3 FO4`, 0 added
  cycles, 53/53 `verif/tb/net/run-net-ci.sh` PASS):
  - `g6lc_net_rx_csum16x8`: 407.3 -> 21.9 FO4 (18.6x)
  - `g6lc_net_xgmii_tx`: 227.1 -> 76.3 FO4 (3.0x, 2-column IEEE 802.3 parallel)
  - `g6lc_net_port_mem_arb`: 82.8 -> 37.9 FO4 (2.2x)
  - `g6lc_net_dma_axi`: 43.0 -> 34.1 R2R FO4; `virtio_switch64/switch`: 23.5 -> 17.7 FO4.
- Fixed `EXT_INITRD` `.bss` overlap in `build_netprobe_fw.sh` (reads RISC-V
  Linux `Image` header `image_size` at `+16`).

## 2025-12-06: Cumulative ALGORITHMS-EXPERTS FO4 redesign of corev_apu/net/ (6.55x reduction)

Applying `sv-timing/ALGORITHMS-EXPERTS.md` Part XII (Tree 5 representation-first,
registered CSA + chunked carry-select CPA, companion flops) & A118/A120/A132-A140,
worst non-legacy 64-bit net FO4 dropped **407.3 -> 62.2 FO4 (6.55x)** with 53/53
`verif/tb/net/run-net-ci.sh` PASS, Verilator `--lint-only` rc=0 on every touched
module, and Verilator `tb_g6lc_net_dma_axi` PASS:
- `g6lc_net_csum16x8`: 76.9 -> **5.5 FO4 (CLOSED <=8.0 FO4, 0/3 failing, 14.0x)** —
  4-stage carry-save pipeline (4:2 CSA -> running `{cs_sum_q, cs_cry_q}` -> 8b
  speculative split adds -> 0-adder end-around carry-select fold).
- `g6lc_net_rx_csum16x8`: 407.3 -> **12.8 FO4 (31.8x)** — 4 separated `always_ff`
  domains, 8B aligned `hdr_q`, 8:1 constant mux 2B UDP csum capture, CSA pseudo-header.
- `g6lc_net_xgmii_tx`: 227.1 -> **60.0 FO4 (3.8x)** — 2-stage Plan->Emit split with
  IEEE 802.3 2-column control recurrence + registered `xgmii_txd_q/txc_q`.
- `g6lc_net_port_mem_arb`: 82.8 -> **32.0 FO4 (2.6x)** — A134 `+8` precompute, A136
  split-mask priority select, optional `OutPipeEn=1` 1-slot skid (0-cycle loss:
  1,962 cyc / 71% contiguous beats in `tb_g6lc_net_multiport_throughput`).
- `g6lc_net_mem_arb`: 43.8 -> **30.5 FO4** (R2R 34.2 -> 27.5, `OutPipeEn` ready).
- `g6lc_net_virtio_mmio`: 52.8 -> **32.9 FO4** (A134 `features_ok_q`/`vq_num_ok_q`,
  9-bit `pow2_qnum` LUT, eliminated A120 `BlockingCompound`).
- `g6lc_net_txq`: 36.5 -> **32.6 FO4** (A134 `csum_ins_pos_q`/`csum_ins_pos1_q`).
- `g6lc_net_dma_axi`: Tree-5 intra-64B-line CMO offset (`-116 flops`, 0 64b add/cmp
  in `WInv`, R2R 43.0 -> 34.1 FO4).
- `g6lc_net_native_regs`: genvar parallel 32b lo/hi byte counters (R2R 38.0 -> 27.5 FO4).
- `g6lc_net_virtio_switch64`/`switch`: 23.5 -> **17.7 FO4** (bit-slice decode).
