# snap_probe — snapshot-restore state probe

`snap_probe` restores a `--savable` Verilator snapshot into a fresh process
and dumps the post-restore state of the RISC-V debug module transport
(`dm_top` → `spill_register` → `dm_csrs` → response FIFO) on every half
cycle. It exists to diagnose restore-time desyncs that a normal
uninterrupted-vs-restored RVFI compare cannot see: state that is *legal* to
serialize but meaningless to the host side that re-attaches after the
restore.

It was written for the Hyp8 MC `dtm_t::producer_thread()` assert
`DM_HARTINFO_NSCRATCH > 0` fired ~15 cycles after restore. **Root cause
confirmed and fixed**: a DTM request was accepted by `dm_csrs`
(`req_v_q=1`, `reqq={DMSTATUS read}`, `rspq=0xc0c82`) in the same
evaluation that the snapshot stream ended, and a second response
(`0x303208`) was already popped into the resp spill. The resumed process
inherited both; the fresh `dtm_t` consumed the orphaned DMStatus response
as the reply to its own first request, shifting the whole DMI stream by
one entry so the HARTINFO read returned another register's payload
(`nscratch` field = 0) and fesvr asserted at ~t=5014.

Resolution: `g6lc_snapshot::begin()` gained a `post_restore` hook and
`hyp8_tb.cpp` passes `g6lc_snapshot_reset_dmi`, which empties the DMI
transport (accepted request, `dmi_req_valid_c`, pending abstract command,
response FIFO `_q`/`_n`/`mem`, `gate_clock`, `resp_queue_*`, both spill
halves, plus the top-level serialized combinational `debug_resp_valid` /
`debug_resp_ready` wires and `SimDTM` `___05Fdebug_*` DPI holding regs so the
first resumed `posedge clk` cannot hand a stale `resp_valid=1` to a fresh
`dtm_t` with `resp_wait == false` at `fesvr/dtm.cc:627`) before the first
resumed eval — the same empty-transport state a cold boot presents. CSR
storage (`dmcontrol_q`, `progbuf_q`, `data_q`, `sb*`) and hart halt state are
preserved; the dm_top system-bus side is left to drain. Verified: probe A/B
(assert vs 60 clean cycles, correct hartinfo `0x00212380`), full
`check_snapshot.py` compare — resume leg `SUCCESS after 12188 cycles` with all
four `trace_rvfi_hart_*.dasm` byte-identical to control — and OpenWrt
`hyp8_snapshot.py save` → `resume` on `hyp8-save-r132-01`.

## Persistence architecture (what is actually saved where)

Three different mechanisms cover three different state boundaries. They
are not interchangeable.

### 1. Verilator `--savable` live snapshot — `save`/`resume`

| Property | Value |
| --- | --- |
| Captures | Entire Verilated model state: pipelines, caches, in-flight transactions, debug module, `main_time`, host-side scheduling bookkeeping |
| Executes on | The **same executable** that wrote it (archived copy), in a new process |
| Survives | Replacement of the original build directory (the runner pins `model` + `firmware.elf` into the checkpoint tag) |
| Does **not** survive | Recompilation, Verilator/source changes, a different host libc/toolchain, `--savable`-incompatible designs |
| Guest contract | None — resume is transparent; the guest never knows |

Protocol (`verif/regress/remote/hyp8/g6lc_snapshot.h`, driver side
`verif/regress/remote/hyp8_snapshot.py`):

- Build: `HYP8_BUILD_SNAPSHOT=1` → `--savable -DG6LC_SIM_SNAPSHOT`
  (default on all `FLIST_MC` targets since the MC-default change, including
  `HYP8_STORAMIC_CKPT=1` builds — `hyp8_tb.cpp`'s `post_restore` hook
  resynchronizes `ckpt_boot_ready_q` and `ckpt_preload_count` so a restored
  snapshot never re-runs initial cold ELF preload; `HYP8_BUILD_SNAPSHOT=0`
  opts out).
- Save modes: `G6LC_SAVE_CYCLE=N` (cycle boundary), `G6LC_SAVE_UART=<marker>`
  (UART text marker), exactly one per run. `boundary()` writes
  `snapshot.part` then `_Exit(75)`; the runner verifies framing and
  publishes `checkpoint.json` last.
- Restore: `G6LC_RESTORE=<snapshot.bin>` + `G6LC_EXPECT_CYCLE=<n>`;
  `begin()` opens a `VerilatedRestore`, checks the leading cycle word,
  then `stream >> model` replaces all state before the first guest cycle.
- Checkpoint tag layout: `model`, `firmware.elf`, `snapshot.bin`,
  `checkpoint.json`, `uart.txt`, `state.json`.
- Supported profile only: debug-disabled, no-trace, no-external-I/O boot
  profile. No live JTAG, host packets, disk backends, pending memory
  pokes, or host probe counters migrate. The mock UART is a fresh
  process-local `uart.txt`/`console.in` pair, not a restored descriptor.

Known limitation this tool exists for: **host-side transaction state is
not part of the model**. `fesvr::dtm_t` lives in the testbench process,
not in the Verilated image. A DMI request accepted by the RTL but not yet
answered when the stream ends leaves `req_v_q`/FIFO/spill state that the
*new* `dtm_t` cannot account for. `--reset-dmi` drops exactly that state;
the same quiesce now runs automatically post-restore via
`g6lc_snapshot_reset_dmi` in `hyp8_tb.cpp` (the probe's version additionally
clears the dm_top `slave_*` bus registers, which the TB fix deliberately
preserves so an in-flight abstract bus transaction can drain).

### 2. Storamic committed flash — `media-save`/`media-restore`

| Property | Value |
| --- | --- |
| Captures | Committed checkpoint image banks + records inside the Storamic flash array (protected RAM snapshot written by the RTL recovery engine) |
| Executes on | **Any** compatible model build, including a different Verilator/toolchain |
| Survives | Full rebuilds, Verilator upgrades, RTL changes that keep the media ABI |
| Does **not** capture | Live pipeline, caches, dirty lines, in-flight DMA, hart retire state — it is a *cold recovery* of committed RAM, not a live migration |
| Guest contract | Firmware must issue SAVE, wait for completion, and provide a resume entry point (see `g6lc_storamic/architecture/checkpoint-coordination.md`) |

Media format (`verif/regress/remote/hyp8/g6lc_storamic_media.svh`):
`g6lc-storamic-flash-hex64-v1` — one 64-bit hex word per line, the actual
committed flash backing array (user blocks + image bank A/B + record
A/B). Export requires `initialized && checkpoint_valid && metadata_ok &&
!recovery_locked && !busy && !media_hold && flash_drained && !degraded`.
Import verifies geometry (`ModelBytes`/`RawFlashBytes`), SHA-256 of
firmware and media, then the RTL recovery engine re-validates module
identity, mapping generation, geometry, CRC32C and commit markers before
RAM recovery. `+ckpt_preload_max=0` disables the ELF boot-ready preload so
a fresh firmware load cannot masquerade as recovery.

Cross-build qualification passed: writer on `verilator-v5.008-g6lc-clkskip`,
reader on `verilator-v5.008-g6lc` with 4-cycle memory latency — image A
recovered, both user-block sentinels intact; size mismatch rejected;
one-bit corruption prevented recovery (bench timeout). End-to-end
snapshot → `snap-to-media` → fixed-RTL `media-restore --require-skip-boot`
also passed across two distinct RTL builds (`hyp8-skipboot-prod-02`
`g6lc64_hyp8` → `snap-skipboot-01` → `media-from-snap-01` →
`hyp8-skipboot-fixedrtl-02` `g6lc64_hyp8_arb1` + FO4-reduced Storamic RTL in
`fixedrtl-resume-01`): raw `snapshot.bin` rejected on the fixed RTL (`rc=255`),
while Storamic media recovered generation 1 with 0 ELF preloads, skipped
`cold_boot_only()` via `g6lc_ckpt_resume.h`, restored CSR/FPR/GPR/stack state,
and executed the injected `console.in` payload (`G6LC_CONSOLE_IN=1`).

### 3. `g6lc_qemu` B3/D1 `Checkpoint` — architectural boundary

`g6lc_qemu/crates/g6q-diag/src/lib.rs` defines the hand-off record between
the B3 interpreter and the D1 diagnosis harness: GPRs, PC, FPRs, FCSR,
privilege mode, `instret`, LR/SC reservation, `fault_addr`, CSR bank,
deterministic clock counters, physical memory regions and per-device
snapshots (`clint`, `uart`, …). It is **architectural state only** — no
Verilator scheduling, no in-flight pipeline, no cache coherence state.
Neither it nor a virt-profile image is accepted by the snapshot/media
paths above; it serves QEMU-side replay/compare, not testharness resume.

## The DMI transport under probe

```
fesvr dtm_t::producer_thread()          (host, testbench process)
        │  DMI req {addr,op,data} / resp {data,resp}
        ▼
SimDTM.cc debug_tick  ── DPI ──▶  debug_req/debug_resp ports
        │                            (g6lc_testharness.sv)
        ▼
dm_top: i_dmi_req_spill / i_dmi_resp_spill   (spill_register, rank-4 cut)
        │                            a_/b_ data+full regs
        ▼
dm_csrs: req_q/req_v_q → decode → resp_queue_data
        │                            resp_queue_push = req_v_q
        ▼
fifo_v2 (DEPTH=2) → fifo_v3: mem_q, read/write_pointer_q, status_cnt_q
        │                            dmi_resp_valid_o = ~empty
        ▼
dmi_resp_o → resp spill → debug_resp_* → DPI → dtm_t::tick()
```

Handshake rules that make stale state dangerous:

- `dmi_req_ready_o = ~resp_queue_full & ~req_v_q` — one accepted request
  in flight at a time.
- `resp_queue_push = req_v_q` — the response is pushed the cycle *after*
  accept, from `resp_queue_data` computed off `req_q`.
- `dmi_resp_valid_o = ~resp_queue_empty` — the host sees a response as
  soon as the FIFO is non-empty, whether or not it corresponds to a
  request the *current* `dtm_t` issued.

At snapshot time (cycle 5000 in the reproducer) the trace showed
`req_v_q=1` with `reqq={DMSTATUS read}` — a response about to be pushed
that the resumed `dtm_t` never requested. Clearing `req_v_q` and emptying
the FIFO/spills before the first eval removes the phantom; the new host
then sees a clean transport identical to post-reset.

## Usage

Build (against a model obj_dir — see `build_probe.sh` header):

```bash
verif/tools/snap_probe/build_probe.sh /path/to/model /path/to/source [snap_probe]
```

Run:

```bash
./snap_probe /path/to/snapshot.bin --cycles 3000 --expect 5000 \
    [--elf /path/to/firmware.elf] [--reset-dmi] [--quiet]
```

- `--cycles N` — half-cycle-accurate clock loop matching `hyp8_tb.cpp`
  (clk_i, xgmii/pma/serial derived clocks, RTC toggle on even `main_time`).
- `--expect C` — verify the snapshot's leading cycle word.
- `--elf PATH` — forwarded to `dtm_t`/`htif_t` via `commandArgs` (kept
  minimal: `sanitize_args()` rejects unknown `+plusargs`).
- `--reset-dmi` — after `stream >> model`, zero `req_v_q`, `req_q`,
  `command_q`, `cmd_valid_q`, `abstractauto_q`, `cmderr_q`, the resp FIFO
  pointers/count/memory, both spill halves, and the dm_top slave bus
  registers. CSR storage the host rewrites (`dmcontrol_q` session bits,
  `progbuf_q`, `data_q`, `sb*`) is preserved. Use this to A/B the
  in-flight-transaction hypothesis before changing the testbench.
- `--quiet` — suppress per-cycle dumps (crash dump still prints).

Output: `[dm t=C.H]` lines decode `reqq` as `a<addr> <R|W|NOP> 0x<data>`
with DMI register names (`dm_pkg.sv dm_csr_e`), plus `dmctl`, `hartsel`,
spill `a_/b_` data+full, FIFO `rp/wp/cnt/mem`, and the SimDTM/debug_resp
handshake bits. On `SIGABRT`/`SIGSEGV` the same state is dumped as
`[dm CRASH]` — this is the line that identified the phantom response.

## Adapting to other models

Defaults target the partitioned `Vg6lc_testharness` build:

- `SNAP_MODEL_HDR` / `SNAP_SYMS_HDR` / `SNAP_MODEL` — generated header and
  model class names.
- `SNAP_ROOT_EXPR` — object owning the flattened `i_dm_top` members
  (`top->g6lc_testharness` partitioned, `top->rootp` flat).
- `SNAP_DM_PREFIX` — member prefix (`__PVT__i_dm_top__DOT__` partitioned,
  `g6lc_testharness__DOT__i_dm_top__DOT__` flat).
- `SNAP_FLAT` — select the flat-root spelling.
- `SNAP_PROVIDE_DPI_GLUE=0` — when linking `hyp8_tb_probe.o` or the real
  TB object, which already define `g6lc_console_read/write` and
  `g6lc_dram_peek64`.
- The clock loop assumes the hyp8 top-level ports (`clk_i`, `rtc_i`,
  `net_xgmii_clk_i`, `net_pma_clk_i`, `net_serial_clk_i`); edit `main()`
  for other boards.

If a member name is missing, check the generated
`Vg6lc_testharness_g6lc_testharness.h` (partitioned) or
`Vg6lc_testharness___024root.h` (flat) — Verilator spelling of
`__DOT__`/`__PVT__` paths and `gen_*`/`__BRA__` generate blocks varies
with partitioning and `--public-flat-rw` settings.

## Related files

- `verif/regress/remote/hyp8/g6lc_snapshot.h` — save/restore protocol
  used by `hyp8_tb.cpp` (this probe replicates `begin()` restore inline).
- `verif/regress/remote/hyp8_snapshot.py` — remote save/resume/send/
  status/media-* driver.
- `verif/regress/remote/hyp8/SNAPSHOTS.md` — operator workflow and the
  state-boundary contract.
- `verif/regress/remote/hyp8/check_snapshot.py` — uninterrupted-vs-
  restored RVFI comparison gate.
- `verif/regress/remote/hyp8/check_media.py` — cross-build Storamic media
  round-trip regression.
- `corev_apu/riscv-dbg/src/dm_csrs.sv`, `dm_top.sv`, `dm_pkg.sv` — the
  probed RTL.
- `g6lc_storamic/architecture/checkpoint-coordination.md` — coordinated
  SAVE/restore contract required before transparent Linux migration.
