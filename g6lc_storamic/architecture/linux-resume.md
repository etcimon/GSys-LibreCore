# Linux / OpenWrt checkpoint-resume on fixed RTL

Status: design contract, not an advertised capability. Extends
`checkpoint-coordination.md` (ST-025) — that document already states "restoring
RAM is not CPU hibernation" and treats device/CPU state as a separate contract.
This note scopes that contract for a booted Linux/OpenWrt guest on Hyp8.

## Goal

Boot OpenWrt (or the reduced-initcall probe kernel) once on a given RTL, reach
userspace running Bun validations, then — after an RTL fix and rebuild — resume
on the *fixed* RTL from committed Storamic media **without replaying the
hundreds-of-millions-of-cycle boot**, and re-run the same Bun validations.

The expensive, RTL-sensitive work is the boot (OpenSBI + kernel decompress +
driver init + initramfs unpack). Once userspace is reached, the validation
suites are comparatively cheap. Checkpoint/resume amortizes the boot across RTL
iterations.

## What Storamic media already gives us

`g6lc-storamic-flash-hex64-v1` (see `media-and-persistence.md`,
`verif/regress/remote/hyp8/SNAPSHOTS.md`) captures the committed flash array:
user flash + checkpoint image banks + records. On `media-restore` the native
recovery engine validates identity/map/generation/CRC and reconstructs the
protected RAM image before harts are released. This is **DRAM persistence** —
verified cross-Verilator-build in `check_media.py`.

What it does **not** capture (per `checkpoint-coordination.md`):

- Per-hart architectural state (GPRs, FPRs, CSRs, privilege mode, resume PC).
  The design "does not serialize internal CPU register files or CSRs."
- Cache contents beyond the RAM-image contract (invalidated/resynced on restore).
- Device/queue state: VirtIO ring cursors, PCIe link/endpoint config, USB
  controller state, net MAC/filters, CAN mailboxes, in-flight DMA.

## The two gaps that block a running-Linux resume

### Gap 1 — per-hart architectural state

A running Linux hart is in S- or U-mode. Its live architectural state is *not*
in DRAM; it lives in the physical register file / CSR storage of an out-of-order
core. Reading those Verilator signals directly yields *physical* (renamed)
registers, not the architectural `x0..x31`/`f0..f31`/CSRs the ISA defines — so a
raw scope dump is the wrong layer.

Two viable capture paths:

**(a) Testbench DMI agent (recommended first).** The `dtm_t` debug client
(`verif/core-v-verif/vendor/riscv/riscv-isa-sim/fesvr/dtm.{h,cc}`) already
implements the abstract-command transport: `halt`, `resume`, `select_hart`,
`save_reg`, `restore_reg`, `read_csr`/`write_csr`/`set_csr`/`clear_csr`,
`run_abstract_command` (progbuf), and `read_chunk`/`write_chunk` (memory).
A checkpoint agent inside `hyp8_tb.cpp`'s main loop would, on a trigger:

1. `dtm->halt(hart)` each hart (stops at an instruction boundary — consistent
   architectural state).
2. Dump `x1..x31` via `save_reg`, CSRs via `read_csr` (M- and S-mode addresses),
   into a per-hart `g6lc_ckpt_hart_ctx_t`-compatible record in DRAM.
3. FPRs: abstract commands do not expose `f0..f31` directly; either inject a
   progbuf/RAM trampoline that `fsd`s the FPRs to a scratch buffer then read it
   via `read_chunk`, or checkpoint only when harts are in kernel/idle with clean
   FP state.
4. Write the record(s) to a reserved DRAM slot, then issue `R_SAVE` and export
   media.

On `media-restore` the agent runs in reverse before releasing harts: halt each
hart, `restore_reg`/`write_csr`, set the resume PC (`dpc`/`mepc` per privilege),
resume. Privilege mode must be reconstructed correctly — a hart halted in
U-mode resumes through the S→U return path, not a bare `mret` to U.

Caveat: `dtm_t` is driven by HTIF commands through `producer_thread()` on a
cooperative ucontext (`start_host_thread`/`tick`/`switch_to`), not by direct
synchronous calls from the sim loop. The agent must either issue HTIF debug
commands or be structured as a cooperating host context — it cannot simply call
`dtm->read_csr()` from the clock loop without deadlocking the transport.

**(b) OpenSBI / SBI-extension capture.** Add an M-mode checkpoint routine
reachable via a custom SBI call or a repurposed suspend/HSM hook. Each hart, at
a coordinated safepoint (IPI or a kernel checkpoint syscall), runs the routine
in M-mode and writes its own `g6lc_ckpt_hart_ctx_t` to a per-hart DRAM slot —
the same self-capture model `storamic_skip_boot.c` already proves for one hart.
This needs OpenSBI modification plus a Linux trigger path, but avoids the DMI
transport complexity and naturally handles FPRs (M-mode `fsd`).

Single-hart (`g6lc64_hyp8`, `MAXCPUS=1`) is the near-term target: one record,
one privilege context. The MC (`g6lc64_hyp8_mc`, `maxcpus=8`) path repeats the
record per hart.

### Gap 2 — device state

Even with perfect hart state, resumed PCIe/USB/net/CAN devices are in whatever
state the new model's reset left them. `checkpoint-coordination.md` is explicit:
"queue indices in a restored image cannot be combined with newer volatile
VirtIO cursors" — restored RAM must either exclude transient queue/driver state
or explicitly reset/rebind it.

Practical options, in increasing effort:

- **Quiesce-then-resume-clean:** checkpoint at a point where devices are idle
  and their persistent config (BARs, ring bases, MAC) lives in DRAM. On resume,
  trigger a bus rescan / driver re-probe (e.g., `echo 1 >
  /sys/bus/pci/rescan`, virtio re-negotiation, `ip link set` re-up). Works if
  the RTL devices come out of reset in a re-enumerable state.
- **Driver-level reinit:** on resume, run a resume hook that re-initializes each
  peripheral (virtio-net renegotiate, USB xHCI port reset, PCIe link retrain,
  CAN restart). This is the S4-hibernation model and is the robust answer but is
  real driver work per device.
- **Device-state capture:** extend the checkpoint record to cover device
  registers — largest effort, deferred.

For the Bun-validation use case, option 1 (rescan/re-probe on resume) is the
first thing to try: the validators (`netvalidate.ts`, `periphcheck.ts`) already
re-enumerate `/sys` state, so a re-probe that restores the same `/sys` view is
enough to re-run them.

## Validation integration

Three Bun suites run in-guest under the cross-compiled riscv64-musl runtime:

- `verif/net/netvalidate.ts` — deep virtio-net traffic validation
  (SYS/LL/HL/MP/PERF categories).
- `verif/net/periphcheck.ts` — broad peripheral sweep: net, PCIe, USB, CAN,
  MMC/SD, GPIO, I2C, SPI, watchdog, UART, hwmon/thermal via sysfs. Absent
  subsystems report `PERIPH_<CLASS>_<NAME> SKIP`, not FAIL.
- `verif/net/resumecheck.ts` — post-resume checks (uptime continuity proves no
  cold reboot, typed-array memory integrity, prior iface state, UDP loopback).
  Injected at resume via `hyp8_snapshot.py ... --bun-script resumecheck.ts`.

`netvalidate_init.sh` runs netvalidate + periphcheck on cold boot and emits
`G6LC_OPENWRT_READY` before `exec /bin/sh`, so a live snapshot or Storamic
checkpoint can be taken at a known post-validation point.

## Enabling build

A single model must combine the OpenWrt-booting config with checkpoint/media:

```
HYP8_BUILD_TARGET=<openwrt target, e.g. g6lc64_hyp8 or g6lc64_hyp8_mc>
HYP8_STORAMIC_CKPT=1 HYP8_STORAMIC_MEDIA=1 HYP8_BUILD_SNAPSHOT=1
HYP8_STORAMIC_MODEL=1            # native providers + endpoint + model
```

The `work-ver-hyp8-wfix*` models already carry Storamic RTL
(`storamic_ckpt_*`/`ckpt_preload_max` symbols) but were built without the
snapshot (`--savable`) and media-export path; the skip-boot models have
snapshot+media but run the tiny `storamic_skip_boot` firmware, not OpenWrt.
The enabling build merges both feature sets on the OpenWrt-booting target.

## Ordered work packages

| # | Package | Boundary |
| --- | --- | --- |
| L1 | Enabling build: OpenWrt target + STORAMIC_CKPT + MEDIA + SNAPSHOT | Model boots OpenWrt payload; `+media_export`/`+media_import` accepted; snapshot save/resume works |
| L2 | Boot to userspace checkpoint point | `G6LC_OPENWRT_READY` + `PERIPH_END` reached; live snapshot + `snap-to-media` both succeed |
| L3 | Per-hart state capture (single hart first) | DMI agent or SBI routine writes a valid hart record to DRAM before `R_SAVE`; record survives media round-trip |
| L4 | Fixed-RTL resume | `media-restore` on rebuilt model restores DRAM + hart record; hart resumes at saved PC in correct privilege; no cold boot |
| L5 | Device re-init + re-validation | Resumed system re-enumerates net/PCIe/USB/CAN; `resumecheck.ts` + `periphcheck.ts`/`netvalidate.ts` re-run with comparable verdicts |
| L6 | MC extension | Repeat L3–L5 across 8 harts; verify no cross-hart state bleed |

L3 is the critical-path enabler and is gated on L2 (needs a live hart to verify
abstract-command coverage of every CSR/FPR and the privilege-mode resume). L4–L5
additionally need the device re-init decision from Gap 2.
