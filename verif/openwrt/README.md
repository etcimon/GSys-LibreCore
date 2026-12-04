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


## Boot-integration findings matrix (2026-12-04 witness campaign)

Seven witness iterations (netbootw1..w8) established the following, by
direct experiment on the netboot47 model. Several contradict earlier
campaign assumptions and are now load-bearing facts:

1. **netboot47 is single-hart** (`[hyp8-build] target=g6lc64_hyp8_netboot
   harts=1` in the model build log). The cycprog instrumentation prints all
   `SMT_TRACE_HARTS` harts unconditionally, and only `hart=0` ever appears.
   The long-standing campaign assumption of an SMT2 multi-hart race behind
   the nondeterministic witness stalls is therefore wrong; explanations must
   be sought elsewhere.
2. **`generic` OpenSBI deadlocks on netboot47 regardless of payload or
   print suppression**: netbootw1 (default drivers) wedged in
   `uart8250_putc`; netbootw8 (hyp8min defconfig + no-boot-prints patch +
   xrd-proven DTS) wedges in `spin_lock` (`fence r,rw` ticket-wait loop,
   retired climbing, zero escape over 14M+ cycles). Since the model is
   single-hart this cannot be inter-hart contention; the ticket-lock word
   never reads back owner==ticket, pointing at memory-ordering/atomic or
   corruption interaction unique to this integration. `fpga/ariane` is the
   only viable platform on netboot models, consistent with the netprobe
   campaign's original note.
3. **`fpga/ariane` + minlinux payload boots to Linux userspace** (probe55/
   58/61 evidence) but **`fpga/ariane` + the 38.7 MiB xrd OpenWrt payload
   never reaches the kernel**: netbootw6 cycprog shows at most 6 distinct
   PCs, all in M-mode, zero kernel-space PCs over 8.8M cycles (probe61 was
   in the kernel by ~4-5M). RVFI tracing of the first 500k cycles shows the
   hart oscillating between the `sbi_pmu_ctr_incr_fw` scan and the
   `_trap_handler`/redirect path with ~300 mcause/mstatus CSR operations in
   55k instructions — a pre-kernel M-mode trap storm. The `.text` of the w6
   firmware is byte-identical to the proven fw37 except for 2 bytes (the
   build reproduces exactly), eliminating build-flag divergence.
4. **The payload is the sole remaining variable.** netbootw6 used the
   netprobe DTB byte-for-byte, so DTB content is eliminated. The trap-storm
   mechanism correlating with payload size/identity is the open question;
   candidates are (a) FDT-in-payload placement — the embedded DTB sits at
   the end of the `.payload` section, so with the xrd image it lands near
   0x826Fxxxx, and whatever reads it pre-handoff behaves differently than
   with the minlinux layout; (b) interrupt timing perturbed by preload
   geometry; (c) the kernel's first instructions trapping before any
   kernel-space PC can retire visibly (S-mode bursts too short to appear in
   50k-cycle cycprog sampling, with continuous redirect back to M-mode).
5. **Decisive next experiment**: RVFI-trace the *transition window* of a
   boot that succeeds (probe61-lineage minlinux, first 4M cycles) and diff
   the trap/redirect cadence against the failing xrd boot — the comparison
   isolates whether the xrd boot ever attempts the kernel handoff at all.
   The traced witness harness is `launch_netboot_witness.py` with
   `+rvfi_notrace` removed from the plusargs (see netbootw6rvfi run).
6. **The witness bootargs must not blacklist the networking stack**:
   `virtio_mmio_init`, `virtio_net_driver_init` and `inet_init` are in the
   stock bootwitness blacklist; `maxcpus=1`/`rdinit=/init` are compatible
   with the witness init. The virtio-mmio node (`0x30008000`, PLIC irq 12)
   must be present in the DTS — the xrd-campaign DTS lineage lacks it.
7. **Windows-host transport**: rsync is absent; `testharness_proxy.py` now
   falls back to base64-over-ssh on a direct connection for pushes (the
   control master cannot fd-pass piped stdin, and long base64-in-argv is
   mangled by Windows ssh). Detached witness launches occasionally die
   silently when the mux resets — always verify the model process after
   launch.


## Deep-trace findings — netbootw6rvfi (decisive re-interpretation)

RVFI tracing of the first ~250k cycles of the w6 boot (fpga/ariane +
netprobe DTB + xrd payload) established:

1. **The dominant "spin" pc `0x80004b00` is `sbi_memset`'s byte loop**,
   called from `sbi_scratch_alloc_offset` zeroing freshly allocated scratch.
   The scratch pool is one 4 KiB page (the `lui a3,0x1` bound check in the
   allocator), so the memset is *finite* — worst case ~36k instructions —
   not a deadlock. This loop appears in healthy probe61 boots for the same
   reason. Its prominence in the trace is an artifact of the byte-wise
   memset in the fw37-lineage tree (the fast-mem patch is NOT present in
   that tree — the w6 build copied the tree as-is and the idempotence
   check skipped the patcher entirely).
2. **The memset consumed most of the trace window**: windows 8k-36k of the
   55k-instruction trace are memset; post-memset boot flow only resumes in
   the final windows. Conclusions about the post-memset trap/redirect churn
   therefore rest on very thin evidence, and the trace experiment must be
   redone with either (a) the fastmemcpy tree so memset is ~8x cheaper, or
   (b) a longer/offset window — the methodologically correct comparison.
3. **w8's `spin_lock` wedge re-interpreted**: the scratch allocator itself
   spinlocks (`jal spin_unlock` visible in the same function), and the
   model is single-hart — a ticket lock on one hart can never contendedly
   spin unless the lock word reads back corrupted. This refocuses the
   investigation on *memory/caching integrity in the netboot47 integration*
   rather than firmware logic: wrong read-back of freshly written memory
   (or a spurious invalidation through the net DMA inval sideband) is the
   class of bug consistent with BOTH the spin_lock wedge AND the
   campaign-wide nondeterministic witness stalls.
4. **Zero kernel-space PCs** (`>= 0x80200000`) in the entire trace:
   the kernel handoff genuinely never executes. Max pc ever was
   `0x80020cfa` (fw .data/.bss region, 4 instructions — likely misaligned
   execution fallout, itself suspicious of memory corruption).
5. **Payload-size correlation is NOT explained by the memset** (scratch
   sizes are payload-independent). Open hypotheses, in order of test cost:
   (a) trap redirect loops start before the handoff and never resolve —
   compare against a successful minlinux boot traced identically;
   (b) memory corruption scaling with the preload footprint;
   (c) FDT handling differences when the embedded DTB sits at
   0x826Fxxxx vs low memory.
6. **Immediate next experiments** (in order):
   - rebuild w6-lineage firmware from the fastmemcpy tree and re-trace
     with a 10-20M cycle budget: the post-memset behavior becomes fully
     visible cheaply;
   - trace the probe61-lineage minlinux boot identically as the control;
   - add `+smt_mem_trace`-style observability or a scratch-page canary
     check to distinguish read-back corruption from logic bugs;
   - examine whether the net inval sideband can fire pre-driver-init
     (queues unset) — a spurious-invalidation audit of
     `g6lc_net_inval_join` against boot-time idle state.


## Root-cause breakthrough — netbootw8rvfi trace analysis (2026-12-04)

**The wedge is a confirmed re-entrant spinlock deadlock on the single hart.**

Evidence chain from the RVFI trace of the w8 firmware (generic/hyp8min +
fastmemcpy tree — memset no longer dominates, so the wedge sequence is
fully visible):

1. Execution collapses into the exact OpenSBI `spin_lock` ticket-wait loop
   at `0x80007caa-0x80007cb8` (`lw` / `fence r,rw` / compare) at ~insn 150k
   of the boot and never leaves. The lock word **never changes** across
   thousands of iterations — no other acquirer exists, so the owner field
   is stuck because the ticket holder never unlocks.
2. Counting entries vs exits: `spin_lock` entered **4 times**, `spin_unlock`
   entered **2 times**, and nesting depth reached **2** before the wedge —
   on a single-hart system the hart entered `spin_lock` while already
   inside a `spin_lock` critical section. If both acquisitions target the
   same lock the deadlock is self-inflicted and deterministic (matches the
   perfectly stable iteration counts); if different locks, the outer lock
   was left held because a trap interrupted its critical section — either
   way the failure requires **an execution environment that produces
   mid-critical-section trapping or console-path recursion that upstream
   platforms never exhibit**.
3. The nested acquisition originates in console-I/O-adjacent code
   (`sbi_ngets` region, `0x800094e6-0x80009534`, with retry loops at
   `0x80009548-0x8000954e` whose branch-and-retry pattern mirrors the
   uart8250 tx-drain spin from the netbootw1 wedge). OpenSBI console
   paths take scratch/heap locks — a console write re-entered from within
   a locked section (e.g. a print inside a trap handler or nested error
   path) deadlocks exactly as observed.
4. Corollary re-interpretation of the whole campaign: the boots that died
   in `plic_context_init` (w4), in trap churn (w6) and in `spin_lock` (w8)
   are plausibly **the same underlying phenomenon at different pipeline
   stages** — heavy asynchronous trap activity during M-mode boot
   interacting with non-reentrant firmware locking. The nondeterministic
   witness stalls (probes 57/61) share the signature.
5. **What produces heavy traps on netboot47 but not camref2 remains the
   hardware-side open question.** The virtio-net irq line is level-
   triggered and asserts permanently once `irq_set[1]` fires
   (link-up transition via `link_sync_q`, or `invalid_access`, or
   `config_event_i`) until the kernel driver acks it — but it still needs
   a delivery path to M-mode to matter pre-kernel. Next analyses, in
   order: (a) extract mcause/mepc distribution across the full w8 trace
   window before the wedge to identify the trap sources; (b) check
   whether the fpga/ariane PLIC init flow momentarily enables external
   interrupt delivery in M-mode with the virtio irq already pending;
   (c) audit `used_event_i`/`config_event_i` for boot-time assertion in
   the netboot47 bench configuration; (d) determine whether the trap
   handler itself prints (the `sbi_ngets` adjacency hints at console
   input being *polled*, which only happens in the netboot harness if
   the testbench feeds or probes the UART).


## Mechanism confirmed — `sbi_printf` re-entry on `console_out_lock`

The nested spinlock acquisition is now fully resolved at instruction level:

```
0000000080009534 <sbi_printf>:
    8000953e: addi a0,a0,-1098 # 800210f0 <console_out_lock>
```

- `sbi_printf` acquires the **`console_out_lock` spinlock at `0x800210f0`**
  — the exact address the wedged spin loop re-reads forever
  (`mem 0x00000000800210f0` in the trace operand lines).
- The deadlock sequence on the single hart: a boot-time `sbi_printf`
  acquires the console lock and begins printing (through `uart8250_putc`,
  whose tx-drain spin is long on this testbench); **while inside that
  critical section, a nested `sbi_printf` executes** — from a trap/error
  path (OpenSBI's unexpected-trap handler prints the register dump via
  `sbi_printf`), or from a recursive fault — which attempts to acquire
  the same lock, increments the ticket, and waits for an owner field
  that can never advance because the outer frame is suspended inside
  the inner wait. Perfectly deterministic once entered; perfectly
  nondeterministic in *whether* it is entered — matching every observed
  boot outcome in the campaign (w1 wedge in `uart8250_putc`, w4 wedge in
  PLIC init with console output active, w6 trap churn, w8 spinlock
  deadlock, probes 55/58 pass vs 57/61 stall).
- mret count across the 566k-instruction trace: **zero** — no trap ever
  returned and the kernel handoff never executed, consistent with the
  hart dying inside nested trap/console machinery.
- mcause writes `0xd`/`0xfffffffffffffffd` in alternating pairs (107-108
  each) are the trap-redirect path being exercised repeatedly — M-mode
  exceptions or interrupts ARE occurring during boot at a rate real
  platforms do not exhibit.

## Fixes implied by the mechanism (in order of leverage)

1. **Firmware mitigation (fastest, witness-unblocking)**: make OpenSBI's
   trap/error paths non-printing *and* non-nesting — the
   `--no-boot-prints` patch only suppresses the banner, not
   `sbi_trap_error`'s register dump. Patch the trap handler to halt
   silently (or the printf lock to be recursive-safe) and the boot should
   survive long enough to reach the kernel, converting all future wedges
   into visible halts instead of silent deadlock.
2. **Hardware-side root cause (the real fix)**: identify what raises
   repeated M-mode traps/exceptions in the netboot47 integration during
   the OpenSBI phase. Candidates in cost order: (a) PLIC init flow
   momentarily unmasking the permanently-asserted level-triggered
   virtio-net irq (asserts once `irq_set[1]` fires — link-up transition,
   `invalid_access`, or `config_event_i` — and cannot deassert until a
   driver acks); (b) spurious `invalid_access` assertion from the virtio
   register decoder on boot-time reads; (c) mtimer/uart interactions.
   The trap-rate difference vs camref2 should be measurable directly
   from comparative RVFI traces.
3. **RTL hardening regardless of the boot outcome**: consider whether
   `irq_set[1]` should fire for the initial link-up at all before the
   driver has initialized the device — real virtio devices raise the
   config-change interrupt only after DRIVER_OK; asserting it into an
   uninitialized system is spec-permitted but hostile to firmware that
   pre-scans the PLIC. Gating `irq_set` on `device_live` (or at least
   on DRIVER_OK status) would make the device inert until claimed.


## Trace-analysis addendum (2026-12-04, late session)

- MMIO access scan of the full w8rvfi trace: **zero** loads/stoys logged to
  the virtio-net region (`0x3000xxxx`), PLIC (`0x0c000000`), CLINT
  (`0x0200xxxx`) and UART (`0x10000000`) in rvfi mem-operand lines. Caveat:
  this tracer may only log mem operands for a subset of instructions
  (stores/AMOs may be omitted — the observed hits were on `lw`), so absence
  is weak evidence; but if the UART load side (tx-empty polling) truly
  never appears, the deadlock forms on the *first* `sbi_printf` entry,
  before any character is emitted — meaning the re-entry happens almost
  immediately at boot, not deep into a print. Consistent with the boot
  dying extremely early: before PLIC/CLINT initialization, which in turn
  constrains the trap-source theories — a PLIC-delivered virtio irq cannot
  be the initial trigger if the PLIC is never configured. The residual
  candidates narrow to: (a) boot-time exceptions (misaligned/illegal/page)
  inside the console path itself; (b) the harness UART model interacting
  with the very first tx-empty poll; (c) mtimer expiry during the earliest
  printf once the timer is armed (CLINT absence argues against); or
  (d) the redirect writes being a *normal* part of this OpenSBI version's
  printf/scratch flow rather than evidence of real traps at all — the
  alternating `0xd`/`0xfffffffffffffffd` mcause pairs must be disassembled
  in their exact function context before further hardware theorizing.
- **Methodological lesson now on record**: before attributing trap storms,
  verify whether the mcause/mstatus writes are actually inside
  `sbi_trap_redirect` or inside ordinary boot-flow CSR manipulation. The
  `mret=0` result means no trap ever returned — but it equally means the
  handoff `mret` never executed, so some of those writes may be the
  handoff preparation itself.
- Next session entry point: disassemble the exact function(s) containing
  the mcause-write sites (`0x80006cc0-0x80006cd6` pattern in w6; identify
  the w8 equivalents), then decide between the firmware-mitigation
  experiment (non-printing trap path) and the DTB bisect (virtio node
  removal) as the first unblock attempt. Both build pipelines are ready:
  `build_netboot_asset.py` for the asset, `launch_netboot_witness.py` for
  the run, bootwatch glob spec already covers any `netbootw*` tag.


## BREAKTHROUGH — nolock-console firmware reaches the kernel (netbootw9g)

The re-entrant printf deadlock was **the** boot blocker. netbootw9g —
identical to w8/w6 except the console spinlock is elided — crossed the
kernel handoff within 450k cycles (pc `0x80201102`, retired 93k), the
first time any xrd OpenWrt payload entered kernel space on the netboot47
integration. Prior firmware never showed a single kernel-space PC in
8.8M+ cycles.

Causal chain now established end-to-end: OpenSBI boot prints suppressed →
the only printfs are trap/error paths → a trap very early in boot →
`sbi_trap_error`'s register dump acquires `console_out_lock` → a nested
fault/print inside the dump re-acquires it → single-hart deadlock with
zero outward evidence. Eliding the lock lets the nested output complete
(interleaved but harmless), the trap path finishes, and the boot
proceeds. The residual question — what the initial trap is — is now
*visible in the UART output* for the first time, since trap dumps print
instead of deadlocking.

The builder defects that hid the patch (idempotence gate, argv transfer)
are fixed in `build_netboot_asset.py`; the patcher lives in
`verif/net/patch_opensbi_probe.py` as `--nolock-console`.


## Cure-test in flight — netboot48-irqgate model (2026-12-04)

Sequence of events this session:

1. **netbootw9g breakthrough**: the nolock-console firmware crossed the
   kernel handoff within 450k cycles (pc `0x80201102`) — first xrd-payload
   kernel entry on netboot47 — then wedged deeper, in `sbi_trap_handler`
   after `sbi_irqchip_process` returned error: external interrupts reach
   M-mode post-kernel-entry and the error path never completes. The
   interrupt-interference theory was confirmed in the same run that proved
   the console deadlock.
2. **RTL root-cause fix committed** (`3a5a0fd3c` lineage): virtio-net
   config-change interrupt sources are now gated on DRIVER_OK in both RTL
   copies, with the pre-driver silence contract encoded in the leaf bench
   (all virtio leaf benches pass on iverilog). Rationale: level-triggered
   assertion before driver init is unackable and carries no information —
   the probing driver reads initial config at probe regardless.
3. **netboot48-irqgate model building** from the fixed closure (verifying
   `driver_present` present in the closure tree). Build launched through
   WSL (native rsync; the Windows path has MSYS toolchain-path mangling in
   `run_hyp8_integration.py` — `C:/Program Files/Git/opt/...` — and the
   proxy `rsync()` now has a tar-stream fallback committed for the upload
   side, but the integration runner itself remains Windows-incompatible:
   use WSL for model builds).
4. **On completion**: launch `python verif/openwrt/launch_netbootw10.py`
   (committed; uses the w9g firmware sha
   `86e2b821…` against `hyp8-net-netboot48-irqgate-pgo-build`). Watch for
   kernel boot progression past the former irqchip wedge and then the
   NETWIT marker sequence; bootwatch glob spec already covers the tag.
5. If the boot still wedges in the irqchip error path on the fixed model,
   the virtio irq is exonerated and the next suspects are the uart/timer
   paths — the trap-error loop semantics (`ld a4,320(a4)` pointer chase in
   the print path) then becomes the priority analysis.


## netbootw10 cure-test — interim status (in flight)

The irqgate model build (`hyp8-net-netboot48-irqgate-pgo-build`) completed
with `BUILD OK` (PGO phase 2, 270 profiles) and lint clean; the closure
carries `driver_present` gating verified in the build tree. The witness
launcher needed `TH_OUT_DIR` (proxy-provided) — chain scripts must set it;
the witness was launched via the committed `launch_netbootw10.py` instead.

**Breakthrough**: netbootw10 is the deepest netboot boot ever recorded —
the hart crossed into kernel space, transitioned to high-half virtual
memory (`last_pc=ffffffff80xxxxxx`), and is progressing through late-boot
kernel code (BTF parse + bridge/netlink init territory identified by
rodata strings). At cyc~28M retired~7.3M (~0.26 IPC — slow but moving;
pcs move through distinct kernel regions, no wedge). The pre-driver
virtio irq gate is strongly implicated as the cure: on netboot47 the same
firmware died in `sbi_irqchip_process` M-mode error before any of this.

Console caveat: w9g/w10 uart.txt holds a single ESC byte — the
generic/hyp8min firmware stubs OpenSBI putc to the DRAM console ring
(visible in hang dumps), so OpenSBI output is expectedly absent. Kernel
8250 console output visibility in the netboot composition is still
unverified — if NETWIT markers never appear despite userspace progress,
evidence must come from the virtio-net device model counters/harness
network sideband instead. hang_dump=2000 remains active.


## w10 deep-boot forensics (cyc 28M+)

- Retirement pacing matches the successful camref2 bootwitness almost
  exactly (w10: 7.3M retired @ cyc 28M; bootwitness-1cpu: 7.7M @ cyc 30M)
  — xrd payloads simply boot slowly in simulation; the speed is NOT
  evidence of a fault storm.
- pc diversity is high (408 unique last_pcs in cycprog) but the plurality
  of samples sit in one polling loop (`ffffffff8080ec52-7e`) that polls
  bit1 of a device struct at +848, calls into `%u`-printing machinery near
  BTF/rodata strings, and retries. Interpretation unresolved: could be
  slow legitimate boot work or a device wait that never satisfies.
- UART activity in 28M cycles: exactly 3 events (one TX byte 0x1b, LSR
  read 0x60 = TX-ready, one RBR read). The UART model responds correctly
  to reads, but the kernel has NEVER written console output despite
  `console=ttyS0 loglevel=7`. The healthy bootwitness-1cpu shows
  `Linux version` in uart.txt — either w10 is still pre-console-init
  (possible: memory init + BTF-less early boot of a 38MB payload is heavy)
  or console output is broken in this composition. 91 `ptw-err` lines
  (vmemmap-range walks with valid-looking PTEs — likely demand-fault
  instrumentation, not fatal).
- Witness continues autonomously; bootwatch covers termination cases.
  If userspace is reached without console output, network evidence must
  come from /proc/net/dev-scraping alternatives (none currently exist in
  the harness — a future harness readout of the initramfs counters file
  in DRAM would be the robust fix).


## netboot48 control validation + w10 console isolation (2026-12-04 eve)

- **Console path validated on netboot48**: the minlinux netprobe control
  witness (`hyp8-netwitness-npctl48`, fw sha `ff628c3a…` from
  `hyp8-net-netprobe-fw`) prints the OpenSBI banner to uart.txt from
  cyc~8M — the mock_uart/AXI/capture path is sound on the fixed model.
  This control also exercises the netprobe networking path on the irqgate
  model — its pass/fail verdict is the regression check that the fix did
  not break driver-time interrupt delivery.
- **w10 silence is therefore xrd-specific**: same model, same harness,
  same mock_uart — the xrd/OpenWrt boot retired 9.5M+ instructions in
  high-half kernel text without a single THR write. Either the xrd boot
  is in a multi-million-instruction pre-console-init phase (unlikely but
  not impossible given payload size) or it hit a silent panic/fault loop
  before console registration. The tight loop at kernel text +0x3134
  (bit-flag manipulation on stack-loaded flags, branching at bit test)
  is the current terminal state — unidentified.
- w10 continues autonomously (cyc 51M+ at last check); bootwatch covers
  termination. If npctl48 passes networking while w10 stays silent, the
  campaign bifurcates: netboot48 hardware+model validated by control,
  xrd boot integration becomes its own work item (candidates: kernel
  config differences vs netprobe kernel — the netprobe kernel is a
  tinyconfig-derived raw Image, the xrd kernel is the full OpenWrt build;
  early-memory-layout interaction with the 7.3MB initramfs preload at
  0x82000000; the fw payload DTB handoff).


## Isolation matrix on netboot47/48 (2026-12-04 late)

Four simultaneous witnesses isolate the xrd silence:

| witness | firmware | model | state |
|---|---|---|---|
| npctl48 | minlinux netprobe | netboot48 (fixed) | **kernel printing, booting cleanly** — console+boot validated on the fixed model |
| npctl47 | minlinux netprobe | netboot47 (unfixed) | cyc 16M, **uart empty — not even the OpenSBI banner** — the unfixed model kills even the tiny kernel boot, consistent with pre-driver virtio irq interference hitting OpenSBI before first output |
| imcctl48 | proven xrd bootwitness imcr8sf | netboot48 (fixed) | cyc 1.95M, uart 1 byte — verdict pending |
| w10 | netbootw9g xrd netwitness | netboot48 (fixed) | cyc 79M, 15M+ retired, zero console output — definitively abnormal |

The npctl47/npctl48 contrast is direct evidence the irqgate fix repairs
real boot damage: identical firmware, identical boot flow, only the
model differs — the unfixed model cannot even print the banner while
the fixed one boots the kernel.

If imcctl48 prints kernel output: netbootw9g asset build is defective —
bisect the asset pipeline (initramfs injection, DTB surgery, blacklist).
If imcctl48 goes silent like w10: netboot composition kills full OpenWrt
kernels specifically (netprobe kernel immune) — prime suspect becomes
memory-layout/initramfs interaction or a driver-probe path that the full
kernel exercises and the tiny kernel skips.
