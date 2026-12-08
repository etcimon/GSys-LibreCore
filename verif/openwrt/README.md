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
  Its cycle budget is applied to both independent caps (`+max-cycles` in the
  C++ harness and `+time_out` in the RVFI tracer); omitting `+time_out` hits
  the tracer's 40M-cycle default even when `+max-cycles` is larger.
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


## netbootw11 asset repair -- in flight (2026-12-04 late)

The imcctl48 branch of the isolation matrix subsequently printed xrd
kernel output on the fixed netboot48 model, so the campaign moved to the
asset-pipeline branch as predicted. Two concrete defects in the netboot
witness asset were repaired in `build_netboot_asset.py`:

* the generated bootargs now include
  `earlycon=uart8250,mmio32,0x10000000` (the proven xrd witnesses emit
  their earliest kernel evidence through earlycon, before the normal
  8250 console registration);
* the generated DTB overrides the platform memory node to the proven
  xrd-class 64 MiB geometry. The injected image/initrd ends below
  `0x82700000`; the earlier 256 MiB map needlessly multiplied memory-init
  cost in an RTL simulation witness.

The netbootw11 asset built cleanly with virtio driver strings present,
`linux,initrd-end=0x826f7e00`, and firmware sha256
`75ebea22ae2d94fc21eb6b0b7621c982836dbb61146fa278461418d8c7588877`.
It is running as `hyp8-netwitness-netbootw11` on
`hyp8-net-netboot48-irqgate-pgo-build`. Unlike w9g/w10, it reaches
visible kernel output: the UART now contains the Linux banner, machine
model, SBI extensions, earlycon registration, and the correct 64 MiB
memory map (`DMA32 [mem 0x0000000080000000-0x0000000083ffffff]`). At the
current sample it is progressing through `memmap_init_range`/`free_area`
init; it is not yet a terminal boot or networking verdict. This witness
remains an asset-pipeline/irqgate validation on the pre-existing
netboot48 model. A separate `hyp8-net-speedcfg1-pgo-build` model build
was launched from the post-per-port-speed configuration closure and is
required before the edited RTL itself can claim Linux/OpenWrt evidence.


**w11 init disqualifier and w12 correction:** inspection of the injection
pipeline then exposed a second asset defect: Windows checkouts materialize
`netboot_init.sh` with CRLF, and the injector originally copied those bytes
verbatim. A CR in the shebang makes `/init` non-executable as a shell script,
so w11 can boot to a fallback shell but cannot execute the networking witness
commands. `inject_initramfs_init.py` now normalizes the injected script to LF.
`netboot_init.sh` was also made simulation-cost aware: it checks packet
counters after each wget, stops retrying once RX+TX have both advanced, and
uses bounded local opkg/curl inventory probes instead of uncapped network
timeouts against a loopback-only reactor. The corrected netbootw12 asset
built cleanly (firmware sha256
`9fe27099699cc489aa75c292cc798a11448aed87725315a1de6f39ce9f9f4ded`,
initrd end `0x826f8000`) and was launched as
`hyp8-netwitness-netbootw12` on netboot48. Stale w9g/w11, unfixed npctl47,
and unrelated camref2/storamic long-run processes were stopped at user
direction to give the corrected witness and the speedcfg model build the
machine; npctl48/imcctl48 remain as live control evidence.


## netbootw12 blacklist panic and corrected leaf-only blacklist

netbootw12 reached a terminal kernel fault before driver probe or userspace:
a NULL/invalid parent dereference in `kobject_get`, called from
`kobject_add_internal` -> `kset_register` -> `kset_create_and_add` ->
`pci_slot_init`, followed by `Kernel panic - not syncing: Fatal exception`.
The bad parent value was the small nonzero pointer `0x18`, exactly the
expected result of taking `&pci_bus_kset->kobj` when
`bus_get_kset(&pci_bus_type)` returns NULL. This was an asset-configuration
bug, not RTL evidence: the inherited boot-time blacklist contained
`pci_driver_init`, so the PCI bus core never registered, while the
non-blacklisted `pci_slot_init` still ran and depended on that bus kset.

`build_netboot_asset.py` therefore no longer blacklists subsystem-core
initcalls (`pci_driver_init`, `phy_init`, `usb_init`, `init_scsi`, `ata_init`,
`mmc_init`, `input_init`, `leds_init`, `init_mtd`, and similar level-4 bus or
class initializers). Its blacklist is restricted to leaf drivers, filesystem
registrations, and unrelated network protocols. In particular it preserves
`virtio_mmio_init`, `virtio_net_driver_init`, `inet_init`, `packet_init`, and
the IPv4/sysctl path. The w12 runs were stopped after this terminal asset
verdict; they do not indicate a per-port-speed or networking regression.

A reduced-rootfs fast witness path is now explicit in the asset builder
(`--fast-witness`): it prunes unused kernel modules, firewall/nftables
payloads, remote-access/service daemons, and CA-certificate/MII material,
and uses a 40 MiB memory map while retaining busybox, libc, `ip`, `wget`,
`opkg`, `curl` inventory, and the injected `/init`. `--initcall-debug` is
available for attribution of any further boot initcall failure, and
`--loglevel <0..8>` now controls the kernel console loglevel explicitly; the
default is 8 with `--initcall-debug` (otherwise initcall-debug messages would
be filtered out) and 4 for a quiet final witness. The builder also reads the
RISC-V kernel header image size (`_end - _start`, therefore including bss),
keeps a conservative 1 MiB guard, and places the replacement initramfs
immediately after that span instead of retaining historical zero padding out
to 30 MiB. OpenSBI jumps directly to `payload_bin` rather than
copying it, so the padding was not a runtime memcpy cost; the win is that
the initrd moves much lower and the memory map can shrink. For the reduced
witness this lowers the firmware payload from 34,725,888 to 27,385,856 bytes
and moves the initrd range from `0x82000000..0x8231d800` to
`0x81900000..0x81c1d800`.

The first reduced experiments (`netbootw13`/`netbootw14diag`) still used the
over-broad core blacklist and are observational only. `netbootw15diag` used
the corrected leaf-only blacklist but still used the padded layout; it was
superseded before terminal evidence. `netbootw16diag` (firmware sha256
`4e3299dd51fc8fc9c9e4bda2a7e01feb275a89e440156d0d06a46071d1eee67a`) then
exposed a second asset/firmware defect: it died in `kmem_cache_init` inside
`new_slab` while SLUB was building the boot cache freelist. The slab object
address was exactly at the start of the direct-mapped RAM window
(`PAGE_OFFSET_L3 = 0xffffffd800000000`), meaning Linux had allocated memory
at physical `0x80000000`, inside the M-mode firmware footprint. This was not
a virtio/network event. Inspection of the OpenSBI platform adaptation showed
that the netboot asset builder had disabled `fdt_fixups()` wholesale, which
also removed `fdt_reserved_memory_fixup()`; that fixup is what publishes the
PMP-protected OpenSBI memory as `/reserved-memory` for the Linux memblock
allocator. The builder now restores/keeps `fdt_fixups()` and only retains
the needed hyp8 PLIC-source-count adaptation.

`netbootw17diag` (firmware sha256
`91903fa6379ac9f7789ecf0f4523a4e56a3389407ea2cad4e31760127e50542b`) is the
reduced, leaf-only-blacklist, compact-layout initcall-debug witness on
`hyp8-net-speedcfg1-pgo-build` with reserved-memory fixups enabled. It has
passed both former fault regions: the w16 `kmem_cache_init`/`new_slab` slab
fault did not recur after the reserved-memory fix, and the w12 PCI blacklist
panic point was also crossed. It subsequently reached `Unpacking initramfs`.
`netbootw18full` (firmware sha256
`1d9724dd7c95f355f340e317b4fb7717e1ebb6ca86e258add069bd270912c775`) is the
full-unpruned-rootfs companion and likewise passed the former fault regions
into initramfs/device-init execution. Neither produced terminal
virtio/userspace/network markers; both witnesses demonstrate that the long
residual cost is broad kernel device/initcall work rather than the earlier
memory-corruption failures. They were consciously retired after that
classification so the testharness could concentrate on quieter successors.

The first strict fast witness, `netbootw19faststrict`, was superseded almost
immediately (1.6M cycles) by the quieter corrected witness below; it is not
evidence. `netbootw20quietstrict` (firmware sha256
`41c6ac6478e6dffe60bd6fd5f2010f0e94dbe71e7777928aa5460a14e878c204`) was the
first quiet optimized witness and is now a retired baseline. In addition to the compact layout and corrected
blacklist it:

* blacklists the expensive `check_unaligned_access_boot_cpu` diagnostic and
  additional leaf-only irrelevant initcalls (PPS/PTP/EDAC/vgaarb, UIO,
  PCI hotplug/portdrv, squashfs/fat/vfat/overlay filesystem registrations),
  while preserving virtio-mmio/virtio-net, IPv4, packet, sysctl, serial and
  rootfs init;
* uses `loglevel=4` so informational kernel-driver output does not dominate
  RTL simulation time, and the injected `/init` replays only selected
  virtio/initramfs/reserved-memory evidence from `dmesg` after userspace is
  reached;
* records explicit carrier/operstate/speed evidence (`speed=1000` expected
  for the current one-port hyp8 configuration) and explicit `/proc/net/dev`
  packet counters as well as byte counters around wget traffic.

Its firmware uses the fast pruned OpenWrt userspace (real busybox/libc/ip/
wget/opkg inventory retained; unused modules/services removed). It therefore
complements rather than replaces the full-rootfs w18 witness; both have since
been retired as non-terminal baselines.

Two successor witnesses refine observability and boot cost without changing
the networking contract. `netbootw21diag8` (firmware sha256
`8bb3d90f3a6885fd57c473b55d189d0861df480c7440f327b5be4716f0ebeb17`) keeps the
w20-style asset but selects `--initcall-debug`/`loglevel=8`; unlike w17/w18,
its initcall-debug messages are not filtered by the console loglevel. It is
intended to attribute the long post-`shpchp` device-init region exactly.
`netbootw22nozero` (firmware sha256
`2198f4c78428dab8c188aad89240cddb6c1987676d58457d6f3e0a3da14d5bef`) is the
quiet fast witness candidate. It removes a redundant DT `console=ttyS0` entry
(the fixed kernel's built-in `CONFIG_CMDLINE_EXTEND` suffix already supplies
one) and uses the resulting command-line budget for `init_on_alloc=0
init_on_free=0`. Those parameters are appropriate here because the OpenWrt
kernel's heap/page scrubbing hardening is a major cost on an RTL model and the
witness does not need that security property; they do not alter the virtio or
TCP/IP behavior under test.

`netbootw23nog_nl` (firmware sha256
`f105d7cbb7e6a90ebe3795419837758c630b877c50c21deef314e4e587c748bc`) is the
current fast candidate. Hot-PC attribution on w20 showed a long generic-netlink
family construction region (`genl_cmd_full_to_split`, `genl_op_from_full`,
`rtnl_register_internal` and related allocation/string work). The witness uses
rtnetlink through `ip` plus plain sysfs/proc counters, not ethtool/generic
netlink, so the asset now blacklists the coherent unused set `genl_init`,
`netdev_genl_init`, `ethnl_init` and `bpf_prog_test_run_init`. To remain below
the 1024-byte combined command-line limit it drops redundant `maxcpus=1` and
`nokaslr` DT arguments (the testharness has one hart) and stops spending budget
on the tiny fat/vfat/squashfs registration blacklist entries. w23 retains both
`init_on_alloc=0` and `init_on_free=0`.

w20, w21 and w22 have not produced terminal network evidence. w20/w21 were
retired as resource-expensive baselines after PC attribution; w22 remains a
comparison boot but is not the preferred candidate. Do not treat any witness as
a replacement verdict until `Run /init` and the `NETWIT_*` sequence are
observed.

`netbootw24aggr` is not valid aggressive-prune evidence: because an empty
optional positional argument disappeared in the invoking shell command, the
aggressive flag was consumed as the loglevel positional and aggressive pruning
was never enabled. `netbootw25aggr` (firmware sha256
`316300a6c5201afbeddce6a0fecbec332ee44d5a1cfca5a22fb3ca2cddd03232`) did enable
the intended blacklist extension, but it remained pre-userspace and was retired
once the more precise w26 mechanism below was available. It is diagnostic
boot-cost evidence only.

`netbootw26patch` (firmware sha256
`e80c33fda5409252b684c82a262b540d9dc0cac5a867cb479034a73267edef8a`) is an
experimental fast witness built with `--patch-initcalls`. Hot-PC attribution
on w22/w23 showed that the blacklist mechanism itself is costly on the RTL
model: with any blacklist entries present, every initcall performs kallsyms
symbol resolution and string comparisons (`get_symbol_offset`,
`get_symbol_pos`, `strcmp`/`strlen` dominated many samples). The w26 builder
therefore patches the pinned xrd kernel's built-in initcall table directly:
118 unused entries are rewritten to one tiny `li a0,0; ret` no-op and the
`initcall_blacklist` bootarg is omitted entirely. The patch is hash-pinned to
the exact xrd input kernel. A byte-level audit of the resulting kernel head
showed no pre-init or post-table differences, exactly the 8-byte no-op patch in
init text, and table-only differences in the initcall pointer region; essential
entries for virtio-mmio, virtio-net, net core, IPv4, packet, rootfs, sysctl,
serial8250 and console registration remain present exactly once. Skipped work
is limited to unrelated devices, filesystems, crypto algorithms,
storage/input/LED subsystems, IPv6/bridge/VLAN and other non-contract boot
services. This is a boot-time witness optimization, not a claim that a full
production OpenWrt kernel needs none of those subsystems. Until w26 reaches
`Run /init` and the `NETWIT_*` sequence it is not a verdict.

`netbootw27ultra` (firmware sha256
`7e0cdeec64105984b0f29b3600ef4fba8ced5a0233fbb83002c73be3e16701de`) extends
that experiment with `--patch-initcalls-ultra`: a hash-pinned set of
additional leaf-only initcalls for BPF/test infrastructure, block-layer
optional features, proc/sysctl/debug registration, console variants,
workqueue debugging, and other non-contract work is also rewritten to the
same no-op (226 entries total). A byte-level audit found exactly one surviving
copy each of the required virtio-mmio/virtio-net/netdev/IPv4/packet/rootfs/
sysctl/serial8250/univ8250-console/qdisc/TCP-congestion entries. This is even
less representative of a production boot than w26 and is explicitly a
bounded boot-cost diagnostic until terminal userspace evidence is observed.

`netbootw28ultrarf` (firmware sha256
`31629d7fb9941e0c671e28c9db8ae2715cf229eacc88b97a79e31f1327041e4f`) combines
the w27 initcall experiment with `--ultra-rootfs`. Ultra rootfs pruning is
an extension of `--fast-witness`: it additionally removes unused OpenWrt
service scripts, netifd/ubus/uci/firewall/procd infrastructure, module
metadata, package-info metadata, TLS-only libraries, and orphaned ucode/
ppp/dnsmasq payloads while retaining the direct witness contract (`/init`,
busybox, musl/ld, libgcc, libubox, libuclient/wget, `ip`, awk/dmesg/grep,
opkg plus its status inventory, and required device files). The rebuilt
initramfs falls to 305 entries and 1,332,736 bytes (versus 785 entries and
3,268,096 bytes in the w26/w27 fast rootfs), reducing synchronous initramfs
unpack cost. This is diagnostic boot-time evidence, not the stock OpenWrt
rootfs contract; it must be reported beside, not instead of, the full-rootfs
w18 progress evidence.

`netbootw29maxsafe` (firmware sha256
`0dd204b183713df6f2cd69816e8fd173525da7cad4f769425f28f592ca2cbfd3`) is the
next boot-cost experiment after w28. It keeps the same ultra-pruned rootfs
contract and extends the hash-pinned initcall patch set from 226 to 268 leaf
entries. The additional entries are primarily unused sysfs/parameter/PCI/
scheduler/debug registration work (`topology_init`, `param_sysfs_init`,
`cgroup_sysfs_init`, PCI core registration, mm/workqueue/IRQ sysfs and
scheduler sysctl registration). Memory-management cores, networking,
virtio-mmio/virtio-net, rootfs population, serial/console registration,
binfmt, event plumbing and the sysctl/IPv4/packet/qdisc/TCP entries needed
by the witness are deliberately retained. w26 was retired after reaching the
device/kernfs boot-cost region without terminal network evidence; w28 and
w29 remain diagnostic witnesses until `Run /init` and the `NETWIT_*`
sequence are observed. This is even further from a production OpenWrt boot
than w26 and must never be reported as stock-rootfs/stock-kernel
qualification.

w28 terminal failure note: `netbootw28ultrarf` did **not** reach userspace.
At guest time about 0.46 s it reported a NULL-pointer oops in
`kmem_cache_alloc+0x1c`, called from `mempool_alloc_slab+0x12`, on PID 1.
This is a kernel-asset construction failure, not RTL/network evidence: the
ultra initcall experiment had treated core block/bio/mempool initialization
as optional. The builder was therefore corrected to keep the block/bio and
crypto-core initialization entries live while still pruning independent leaf
registration work. w28 is diagnostic evidence for that asset bug only and
must not be counted as a boot or networking verdict. `netbootw29maxsafe`
used the same flawed ultra base and was retired before reaching the same
region.

`netbootw30corefix` (firmware sha256
`b8b863d08cf80118373a23876d01e3a137b5233282df421a5c328105023c589a`) is the
corrected successor to w28/w29. It patches 254 pinned initcall entries but
keeps the core block/bio/mempool and crypto-api initialization live, keeps
`bdi_class_init`, `cgroup_writeback_init` and `pid_namespaces_init` live as
conservative dependency avoidance, and otherwise retains the w29 leaf-only
sysfs/parameter/PCI/scheduler/debug pruning. It is diagnostic boot-cost
evidence only until terminal `Run /init` plus `NETWIT_*` output is observed;
even a pass would describe this explicitly pruned witness, not a stock
OpenWrt kernel/rootfs boot.

`netbootw35mmfast` (firmware sha256
`940d52d2a7206d494c03ab0a68f6ed41c6a2b503ae6fed28ff1b35f39a30a33e`) extends the
w30 initcall patch set to 259 entries after historical initcall-debug evidence
identified `init_lru_gen`, `kswapd_init`, `kcompactd_init`, `proc_genhd_init`
and `sg_pool_init` as expensive non-contract leaf/daemon initialization. It
also passes `page_alloc.shuffle=0`; direct reclaim and the MM core remain
live. `netbootw36minunpack` (firmware sha256
`da1b01c8ea1cef9d17077995f690f3fbe89957aedf1d2fc17159b4edc3cc80d5`) keeps that
kernel/bootarg contract and additionally prunes unused busybox applet links and
now-empty directories: the initramfs falls from 305 entries/1,332,736 bytes to
124 entries/1,275,904 bytes while preserving `/init`, busybox, musl/libgcc,
`sh`, `ip`, `awk`, `wget`/`uclient-fetch`, `opkg`, and the small shell utility
set used by the witness. These are boot-cost witnesses only. Neither is a
networking verdict unless its own patched-model run reaches `Run /init` and
emits the required `NETWIT_*` sequence; even then the result must be reported
as this explicitly pruned OpenWrt witness, never as stock-kernel/stock-rootfs
qualification.

Output-channel correction discovered after w36: the witness kernel has
`CONFIG_DEVTMPFS` unset and the inherited initramfs did not contain a static
`dev/kmsg` node. The shell witness therefore depended on user-space tty output
to `/dev/console`. On this testbench that path is unreliable because the mock
UART does not raise the TX interrupts used by the serial tty layer; kernel
printk is the proven path because the 8250 console writer polls. In addition,
the old `say` implementation echoed to the console before attempting kmsg, so
even a manually supplied kmsg node might not have been reached if the tty write
blocked. `inject_initramfs_init.py` now supports `--ensure-kmsg`, the asset
builder uses it, and `netboot_init.sh` writes markers only to `/dev/kmsg` and
suppresses nonessential console payload output. w36 was retired after this
defect was identified; w30/w31/w37 predate the fix and are progression/asset
predictors only, not reliable terminal marker witnesses.

`netbootw38kmsgfix` (firmware sha256
`6ca507084eb98b8b4ce8304da4d8e96ef35f2f1124ba0da4f8a1391870e67913`) is the
corrected successor to w36. It keeps the same 259-entry initcall patch set,
`page_alloc.shuffle=0`, ultra-pruned rootfs contract and kernel geometry, adds
static `dev/kmsg` (char 1:11), and uses the kmsg-only marker channel. The
archive is 125 entries / 1,276,416 bytes (one more entry than w36). It is
running on `hyp8-net-speedcfg2-speedduplex-pgo-build` as
`hyp8-netwitness-netbootw38kmsgfix`. This remains a deliberately pruned boot
witness: even a complete `NETWIT_PACKET_PASS` is evidence for this explicit
asset/model pair, not stock OpenWrt kernel/rootfs qualification.

`netbootw37blockless` (firmware sha256
`26edc0be83a84f09ae499af88def15e8594a0cc2df3b465aa9247afce32c26c7`) is a
separate more-aggressive experiment that additionally patches the coherent
unused AF_UNIX/swap/block/writeback initcall set (273 entries total). It also
predates the kmsg fix, so it can identify kernel-asset panics and relative
boot cost but cannot serve as the terminal marker witness. If it panics in
block/mempool/cgroup infrastructure, that is asset-construction evidence for
the experiment, not RTL/network evidence.

Priority correction after w38: unprefixed `/dev/kmsg` writes receive the
kernel default message priority. Because the accelerated witnesses boot with
`loglevel=3`, those records are suppressed by the console. The static
netprobe had already established the correct form: prefix witness records
with `<2>` so they are emitted through the polling printk console. w38 was
therefore retired early and replaced by `netbootw39kmsgprio` (firmware sha256
`c95ad361775b206ee5def89506f8ba2a7e83576a04e38328211acdd09a5965ea`), which is
otherwise the same 259-initcall/ultra-rootfs asset and is running as
`hyp8-netwitness-netbootw39kmsgprio` on
`hyp8-net-speedcfg2-speedduplex-pgo-build`. Until it reaches `Run /init` and
emits `NETWIT_LINK_PASS` plus `NETWIT_PACKET_PASS`, there is still no OpenWrt
networking verdict.

### Current accelerated witness contract correction (w43/hybrid)

`Run /init as init process` is a `pr_info` record in Linux 6.6. The
accelerated witnesses intentionally use `loglevel=3` to avoid spending RTL
simulation time on informational kernel output, so that exact kernel line is
suppressed even when userspace starts correctly. It is therefore not a hard
witness requirement at `loglevel=3`. The decisive userspace-entered evidence
is `NETWIT_INIT_START`: only the injected `/init` can emit it, and it is
written to `/dev/kmsg` with an explicit `<2>` priority so the polling printk
console emits it. When a diagnostic asset uses `loglevel>=6`, `Run /init` is
useful corroboration, but absence of that line in a loglevel-3 witness is not
a failure. The required terminal networking evidence remains
`NETWIT_LINK_PASS` with carrier `1` and speed `1000`, followed by
`NETWIT_PACKET_PASS` with both RX and TX packet counters increasing.

`netbootw43bootready` (firmware sha256
`cb2a48b440532aa0ebbb65c511ccbd125a797665869046c0d8875aee9374d8f7`, initramfs
sha256 `41d4f6e0935fa947b8fe35f8ce183f42de5ff9754c9a86683ae247e194723f22`)
is the current full-OpenWrt-kernel accelerated witness. Relative to w39 it
bounds each wget attempt in the background (about 0.2 guest seconds), keeps
wget's result diagnostic-only, replays evidence-bearing dmesg lines through
kmsg without requiring a missing `grep` applet, and avoids the missing `tr`
applet in the interface enumeration. w40/w41/w42 were intermediate builds of
these corrections and are not independent verdicts. The long-running w31
witness was stopped after serving as boot-cost evidence because it predates
the reliable kmsg marker channel and cannot be a terminal witness.

A complementary hybrid witness, `hyp8-openwrtfs43hybrid-speedduplex`, uses
the same w43 OpenWrt userspace/initramfs embedded in the much smaller
netprobe-derived kernel rather than the stock OpenWrt kernel. Its firmware
sha256 is `0bfc8d7eb54f448a7b1e671271880670eda7ebe7474c5e4190a62e6a354d0513`;
its kernel Image sha256 is
`7c7f59c9817f964c74e7c554b643426d2f4ef6c7eaab15cf9196565cb4b24786`. The
hybrid is an acceleration and driver/datapath witness only: even a complete
`NETWIT_PACKET_PASS` does not qualify the stock OpenWrt kernel. Conversely,
failure in the hybrid is asset/config evidence that must be separated from
the full-kernel w43 result. Neither witness has yet established OpenWrt
networking qualification unless its own terminal `NETWIT_*` sequence is
observed.
