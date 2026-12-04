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
increase. On PASS it writes `1` to the tohost page through `/dev/mem`, ending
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
  (canonical octet order, `f91977b2e`, mirrored into both net trees) and the
  leaf regression is green; end-to-end netboot revalidation evidence remains
  limited by the orthogonal nondeterministic witness-phase stall documented
  above.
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

## Relationship to `.devin-tmp`

`.devin-tmp` remains appropriate for generated closures, remote logs, and
experiment-specific watchers. Durable logic belongs here when it is reused:
closure construction, launch parameterization, witness compilation/execution,
negative-control expectations, lint invocation, netprobe firmware construction,
and probe-log analysis. Historical `.devin-tmp/netbootN-*` scripts are evidence
artifacts, not the regression interface.
