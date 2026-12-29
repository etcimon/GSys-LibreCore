# Hyp8 simulation snapshots

There are two different rebuild contracts:

| Operation | What survives a rebuild | What executes |
| --- | --- | --- |
| `save` / `resume` | live machine, RAM and shell, plus independent copies of model and firmware | archived executable in a new process |
| `snap-to-media` | converts a paused live `save` snapshot into committed Storamic flash (`media.hex`) | archived producer resumes to run guest `SAVE` + `+media_export` |
| `media-save` / `media-restore` | committed Storamic flash, including records and both banks | newly specified (fixed-RTL) executable, cold recovery + optional boot-skipping resume trampoline |

The first is a **same executable, new process** checkpoint. It is not Linux
hibernation, a Storamic media image, a QEMU migration stream, or a way to
attach to an old unsavable process. A UART log cannot be turned into a
checkpoint. A compatible model must reach the prompt once.

## Promoted entry points and test suites

| Path | Role |
| --- | --- |
| `verif/regress/remote/hyp8_snapshot.py` | Remote worker & CLI (`save`, `resume`, `send`, `status`, `media-save`, `snap-to-media`, `media-restore`; repeatable `--extra-flag` pinned into `checkpoint.json` `identity.flags`). |
| `verif/openwrt/run_openwrt_snapshot.py` | End-to-end OpenWrt `--savable` orchestrator (`build-model`, `build-asset`, `save`, `resume`, `status`; injects `+smt_cyc_progress=500000`, `+stall_census`, `+hang_dump=8000` by default unless `--no-diag`). |
| `verif/regress/remote/hyp8/tracedb/ingest.py` | SQLite trace/telemetry ingester supporting `hyp8-snapshots/<tag>` directly (`run.log`, `uart.txt`, `state.json`, `checkpoint.json`, `[snapshot] saved/restored`, `[pubc]`/`[relstall]`, and `G6LC_OPENWRT_READY` / `RESVAL_*` verdicts). |
| `verif/openwrt/snapready_init.sh` | Console-primed OpenWrt `/init` that opens `/dev/ttyS0` **before** emitting `G6LC_OPENWRT_READY\n`, then `exec /bin/sh -i`. |
| `verif/openwrt/build_netboot_asset.py` | OpenWrt `fw_payload.elf` builder with `/init` injection (`inject_initramfs_init.py`), fast rootfs pruning, and initcall table patching. |
| `verif/net/build_bun_rootfs.py` | Packages `riscv64-musl` `/usr/bin/bun`, musl runtime libs, and `netvalidate.ts` / `periphcheck.ts` / `resumecheck.ts` into `bun-rootfs.cpio`. |
| `verif/net/resumecheck.ts` | Post-resumption in-guest Bun validation suite (`RESVAL_*` markers: uptime continuity, online CPUs, `BigUint64Array` XOR, prior netdevs, UDP loopback). |
| `verif/net/periphcheck.ts` | Broad in-guest Bun peripheral sweep (`PERIPH_*` markers across net, PCIe, USB, CAN, MMC, GPIO, I2C, SPI, WDT, TTY, hwmon). |
| `verif/net/netvalidate.ts` | Multi-port / multi-speed virtio-net UDP & throughput validation suite (`NETVAL_*` markers). |
| `verif/net/snapshot_bun.test.ts` | Host-runnable Bun unit/integration suite (`bun test verif/net/snapshot_bun.test.ts`, re-exported in `build-platform/test/snapshot-verif.test.ts`). |
| `verif/regress/remote/hyp8/storamic_ckpt_shards.py` | Detached `setsid -f` shard launcher and 12-case verdict aggregator for `run_hyp8_storamic_ckpt.py`. |
| `verif/regress/remote/hyp8/refresh_closure.py` | In-place closure source sync and `manifest.json` SHA-256 refresher. |
| `verif/regress/remote/hyp8/fix_savable_checkvals.py` | Normalizes mismatched Verilator `__Vdeserialize` checkvals against `__Vserialize` in `*__Slow.cpp`. |

## Remote workflow (`--savable` live save / resume)

For an instruction window, pass both `--extra-flag +rvfi_trace_lo=2000`
and `--extra-flag +rvfi_trace_hi=6000` to `hyp8_snapshot.py save`. The
inclusive limits must precede `--cap`. The worker removes the default
`+rvfi_notrace` and adds `+rvfi_cycle_stamp` only for this explicit pair.
Resume preserves the recorded flags; it cannot enable tracing on a saved
notrace model. Check that the window contains retirements before applying
the oracle. A late window lacks the earlier stores and page-table writes
needed by `rvfi_memcheck.py` for a full memory comparison.

### Scalar OpenWrt panic replay

Use `query.py --db hyp8-trace.sqlite panics` for the first kernel error
per failed boot and `primary -r hyp8-w16-part7b-owrt20m` for monitor
evidence. UART cycles are samples, **not** exact fault cycles. A standalone
ESC at 101.5M had backdated both `errred` and `nlunlearn`. The three PID 1
backtraces include `do_page_fault`, but not the failing user instruction.

The seven historical failures share `fw1cpu-snapready01` SHA-256
`1a38d22017b4231b4820a968d0608f03ddfd6c3b7c47e196d2bbbf1030827244`.
Tags below omit `hyp8-w16-` except for the snapshot. Use tags, not SQLite
row IDs, which can change after reimport.

| Run | Evidence | Remaining discriminator |
| --- | --- | --- |
| `part3b-owrt400m` | percpu initialization failed; grant wake enabled | No PRF monitor in this build. Check the first divergent allocation on a traced scalar boot. |
| `part4d-owrt400m` | `pcpu_alloc` warning precedes the fatal interrupt; grant and upper-lane take wakes enabled | Distinguish producer stall from other changes; the interrupt message alone is not the cause. |
| `part7-owrt400m`, `part7b-owrt20m` | `kmem_cache` size 208, reason -22, both with upper-lane and full-ALU take wake | `part7b` has 23 PRF read-before-write records; `part7c-owrt20m` has zero and no panic through 20M. Not a shell pass. |
| `errred-owrt400m`, `nlunlearn-owrt400m`, `owrt-r132-ready04` | init SIGSEGV; first two panic lines near 297M and 328M; no cycle on the snapshot UART | Compare user faults with live `sepc`, `stval`, retiring operands and prior stores. Do not infer pointer truncation from the signal alone. |

`part7b` and `part7c` differ in the Hyp RTL only in `g6lc_ooo_dispatch`.
The latter restricts take wake to low-latency ALU instructions on lanes
0-2. Later lanes can lose the three-lane ALU arbitration. `part7b` already
disabled grant wake, so grant wake alone cannot explain its failure.
The production profiles keep this restriction and `IqGrantWake=0`.
`hyp_cfg_ok` now rejects grant wake even with a staged arbiter: the grant
cannot ensure the producer reaches writeback before an awakened consumer.
This is an elaboration check only, with no new synthesized path, state,
clock, reset, or change to the ISA, device tree or production parameters.
`part8d-wake` runs the negative and positive profile checks in `tb_mc8_bounds`.

The historical r132 observer is not an opcode oracle: `part8d-rvfi-smoke`
reported different opcodes at the same firmware PC in the boot loop.
`part8d-r132-init` is a historical replay only. For the new scalar model,
check `rvfi_alucheck.py` and `rvfi_memcheck.py` from reset, not just the
shell marker. A printed mismatch is a diagnostic even if the script exits
zero. Scope-less `[PRF_RAW]` reports must not be assigned to an arbitrary
core, and need retirement evidence to prove architectural impact.

Snapshot support is **on by default for every MC target**
(`g6lc64_hyp8_mc`, `_mc_arb1`, `_mc_grpslow`, `_mc_sleep`): the harness adds
`--savable -DG6LC_SIM_SNAPSHOT` unless `HYP8_BUILD_SNAPSHOT=0` is passed
explicitly. Scalar targets still need `HYP8_BUILD_SNAPSHOT=1`. The optimized
MC default is likewise `HYP8_BUILD_TUNING=lua` with
`hyp8_mc_sentinel.lua` plus the sentinel DFG observer; any explicit
`HYP8_BUILD_TUNING`/`_PLUGIN`/`_SENTINEL` overrides win.

For transparent Linux/OpenWrt `save` / `resume`, keep `HYP8_STORAMIC_CKPT=0`
(the default `axi2mem` 256 MiB DRAM backend): enabling 256 MiB Storamic
(`HYP8_STORAMIC_CKPT=1 HYP8_STORAMIC_CKPT_WORDS=33554432`) instantiates two
256 MiB flash banks alongside RAM, doubling `snapshot.bin` from ~512.5 MiB to
~1,024.5 MiB (`HYP8_STORAMIC_MEDIA=1` also rejects `HYP8_STORAMIC_CKPT_NO_BOOT_CLEAR=1`
in `hyp8-build-harness.sh`).

### Orchestrated OpenWrt save / resume (`run_openwrt_snapshot.py`)

```bash
export MSYS_NO_PATHCONV=1  # only needed from Windows Git Bash
o=verif/openwrt/run_openwrt_snapshot.py

# 1. Build a --savable scalar hyp8 model (add --mc for g6lc64_hyp8_mc):
python "$o" build-model --tag hyp8-save-r132-04

# 2. Build the console-primed OpenWrt firmware asset (snapready_init.sh):
python "$o" build-asset --tag snapready01

# 3. Boot once to G6LC_OPENWRT_READY and seal snapshot.bin
#    (automatically passes +smt_cyc_progress=500000, +stall_census, +hang_dump=8000):
python "$o" save owrt-r132-ready04 --model hyp8-save-r132-04 --firmware snapready01
python "$o" status owrt-r132-ready04

# 4a. Resume into the live OpenWrt /bin/sh session with shell commands:
python "$o" resume owrt-r132-shell01 --from owrt-r132-ready04 \
  --line 'cat /etc/openwrt_release; uname -a; cat /proc/uptime'
python "$o" status owrt-r132-shell01

# 4b. Or resume and inject the Bun post-resumption validation suite (requires /usr/bin/bun in rootfs):
python "$o" resume owrt-r132-bun01 --from owrt-r132-ready04 --bun-resumecheck
python "$o" status owrt-r132-bun01
```

> **Windows host note:** Native Windows `ssh.exe` does not support OpenSSH `-M`
> `ControlMaster` multiplexing used by `testharness_proxy.py`. From Windows,
> invoke remote snapshot commands inside WSL (`wsl -e bash -lc "cd /mnt/e/cva6 && ..."`)
> or route proxy calls through `MSYS_NO_PATHCONV=1 bun build-platform/src/cli/index.ts remote -- ...`.

### Live telemetry and `tracedb` ingestion (`ingest.py`)

`hyp8_snapshot.py save` accepts repeatable `--extra-flag +<plusarg>` options
(allowlisted in `hyp8_tb.cpp`), records them inside `checkpoint.json`
`identity["flags"]`, and automatically re-applies the identical flag list on
`resume` so `verify()` enforces flag parity alongside `model_sha256`,
`firmware_sha256`, and `cap`. `run_openwrt_snapshot.py save` enables
`+smt_cyc_progress=500000`, `+stall_census`, and `+hang_dump=8000` by default
(pass `--no-diag` to omit) so detached runs emit queryable retirement heartbeats
and hang diagnostics instead of spinning silently if a core stalls before the
UART marker.

`verif/regress/remote/hyp8/tracedb/ingest.py` discovers `hyp8-snapshots/<tag>`
directly (accepting either `<tag>` or `hyp8-snapshots/<tag>` under `--runs-root`):

```bash
python3 /opt/testharness/tracedb/ingest.py \
  --db /opt/testharness/tracedb/hyp8-trace.sqlite \
  --runs-root /opt/testharness/runs \
  --force owrt-r132-ready04 owrt-r132-bun01
```

- **Events extracted:** `snapshot.saved` and `snapshot.restored` (`[snapshot] ...`),
  `progress.cycprog` (`[cycprog]`), `hang.*` (`[hang]`), `stall.lu_pub` (`[pubc]`),
  and `stall.lsq_rel` (`[relstall]`), plus symbol loading from pinned `firmware.elf`.
- **Snapshot verdicts:** `saved` (sealed live checkpoint), `exported` (a held-peer
  snapshot-to-media run with program exit 0 and a verified flash receipt, **not**
  an SMP pass), `pass` (ordered `RESVAL_BEGIN`, nonempty `RESVAL_END` with
  `fail=0`, and `RESVAL_RUN_RC=0`, or legacy `RESVAL_ALL_PASS`,
  `RESVAL_SUMMARY: ... fail=0`, or Storamic `recovered`), `shell`
  (`G6LC_OPENWRT_READY` / `G6LC_LINUX_SHELL`), `wedged` (non-idle `hang` or RTL
  `assert`), `stopped` (`SIGTERM` / timeout exit `124`/`143`), or `running`.

### Direct manual workflow (`build_closure.py` + `hyp8_snapshot.py`)

Use a new build tag and generate a fresh closure directory (the closure tool
replaces an existing destination). Example for the pinned `ovh_calltorch`
toolchain; use the matching runtime digest if the installation changes.

```bash
export MSYS_NO_PATHCONV=1  # only needed from Windows Git Bash
r=verif/regress/remote
v=/opt/testharness/toolchains/verilator-v5.008-g6lc-clkskip
python "$r/hyp8/build_closure.py" .devin-tmp/snapshot-closure-01 --mc
python "$r/testharness_proxy.py" py "$r/run_hyp8_integration.py" \
  --tag hyp8-save-mc-01 --data .devin-tmp/snapshot-closure-01 \
  --env HYP8_VERILATOR_DIR="$v" --env HYP8_RUNTIME_DIR="$v/runtime" \
  --env HYP8_RUNTIME_DIGEST=1248bcd5fbaec2640ef0ef0422a54d948618bb154c0f16a881b78b09b47786a4 \
  --env HYP8_BUILD_TARGET=g6lc64_hyp8_mc --env HYP8_LINT_MC=1 \
  --env HYP8_BUILD_CLOCK_SKIP=off \
  --env HYP8_BUILD_TUNING=off --env HYP8_BUILD_SENTINEL=0 --env HYP8_BUILD_PGO=0 \
  --env HYP8_BUILD_ALLOW_NOPGO=1 --env HYP8_BUILD_TIMEOUT=21600
```

Check `results.json` for `build_complete`. First compare an uninterrupted
and restored run using the same known-passing MC i64 ELF with tohost at
0x80001000. The check requires identical successful exit cycles and four
nonempty cycle-stamped RVFI traces starting after the cut.

```bash
m=/opt/testharness/runs/hyp8-save-mc-01/output/model/Variane_testharness
python "$r/testharness_proxy.py" py "$r/hyp8/check_snapshot.py" \
  --tag hyp8-save-check-01 --env HYP8_MODEL="$m" --env HYP8_ELF="$I64_ELF"
```

Use absolute **remote** ELF paths. The OpenWrt firmware must include the
matching DTB, kernel and rootfs, with a working `ttyS0` console and a
guest shell.

**Mandatory `/dev/ttyS0`-before-marker rule (`mock_uart.sv`):** When Linux
opens `/dev/ttyS0` (`serial8250_do_startup`), it writes `FCR[1] = 1`
(`UART_FCR_CLEAR_RCVR`), which clears `rx_valid_q` in `mock_uart.sv`. Do **not**
arm `--marker` on a kernel print emitted *before* `/dev/ttyS0` is opened (such
as `Run /bin/sh as init process`), or `serial8250_do_startup` will drop the
first byte of `console.in` after restore. Always save on a marker printed
**after** userspace has opened `/dev/ttyS0` — e.g. `G6LC_OPENWRT_READY\n` from
`verif/openwrt/snapready_init.sh` or `verif/net/netvalidate_init.sh`, or
`Please press Enter to activate this console` from OpenWrt `askfirst`.

```bash
s=verif/regress/remote/hyp8_snapshot.py
python "$s" save owrt01 --model "$m" --firmware "$OPENWRT_ELF" \
  --marker $'G6LC_OPENWRT_READY\n' --cap 400000000
python "$s" status owrt01
# Wait for "saved", then resume and inject shell commands or a Bun suite:
python "$s" resume shell01 --from owrt01 \
  --line 'cat /etc/openwrt_release; cat /proc/uptime'
python "$s" status shell01
python "$s" resume shell02 --from owrt01 --bun-script verif/net/resumecheck.ts
```

When booting the `verif/net/netvalidate_init.sh` or `verif/openwrt/snapready_init.sh`
image, `G6LC_OPENWRT_READY\n` is emitted right before `exec /bin/sh`, giving a
deterministic boundary with `/dev/ttyS0` already open and `UART_IER_RDI` armed.

`--cycle N` replaces `--marker` for a diagnostic checkpoint, not proof
of userspace. The absolute cap includes the pre-save cycles. A save
stops that run (internal exit 75, never a pass). Resume as many times as
needed with new tags. `send` appends a line to the guest UART, not the
host shell. It is not a PTY. Enter commands only for trusted guests;
console lines and boot state are retained in the run directory. Use
`status` for the recent log and UART tail. An `exited` state reports the
actual process return code, not a boot verdict.

The proxy launches detached workers in `runs/hyp8-snapshots/<tag>/`.
`checkpoint.json` is published last, after verifying the stream framing,
trigger, save acknowledgement and cycle; `snapshot.part` is never loaded.
The runner copies the model and firmware into the private tag before
starting. A rebuild can replace the original paths. Keep the tag and
compatible host libraries/ISA available; hashes do not authenticate
untrusted files. Never feed a Verilated stream to a different executable.

## Native Storamic across builds (and live snapshot → Storamic → fixed-RTL boot-skip)

`HYP8_STORAMIC_CKPT=1 HYP8_STORAMIC_MEDIA=1` co-exists with
`HYP8_BUILD_SNAPSHOT=1` (enabled by default on MC targets; pass
`HYP8_BUILD_SNAPSHOT=1` on scalar targets): `hyp8_tb.cpp`'s `post_restore`
hook resynchronizes `ckpt_boot_ready_q` and `ckpt_preload_count` from the
restored model so resuming a live snapshot never re-triggers initial cold ELF
preload.

Two cross-build workflows are supported:

1. **Direct `media-save` → `media-restore`**: cooperative firmware (`CKPT_COLD`
   in `storamic_ckpt.c` or `storamic_skip_boot.c`) saves architectural state,
   issues `R_SAVE`, and exports `media.hex`.
2. **Snapshot → `snap-to-media` → `media-restore` on fixed RTL skipping boot**:
   boot once and capture a live Verilator snapshot (`save`), resume that
   snapshot on the archived producer to commit Storamic `R_SAVE` + export
   `media.hex` (`snap-to-media`), then rebuild/fix RTL and launch `NEW_MC` via
   `media-restore --require-skip-boot` (with optional `--line` or
   `--bun-script` console input via `G6LC_CONSOLE_IN=1`). With
   `verif/tests/custom/storamic/g6lc_ckpt_resume.h` (`storamic_skip_boot.c`),
   `_start` at `0x80000000` detects `(R_STATUS & ST_CP_VALID)` +
   `G6LC_CKPT_RESUME_MAGIC`, skips `cold_boot_only()` completely, restores M/S
   CSRs, FPRs, GPRs, and stack, and `mret`s straight into the post-boot
   continuation. Always pass `--line` (or `--bun-script`) when the resumed
   firmware waits on UART input; omitting it leaves `console.in` empty so the
   guest polls UART LSR until its cycle cap expires.

```bash
# 1. Boot once on OLD_MODEL and pause into a live snapshot:
python "$s" save snap01 --model "$OLD_MODEL" --firmware "$SKIP_BOOT_ELF" \
  --marker $'G6LC_SNAP_READY\n' --tohost 0x80001000 --cap 2000000
# 2. Convert the paused snapshot into portable Storamic media.hex:
python "$s" snap-to-media media01 --from snap01 --tohost 0x80001000 --line SAVE
# 3. Fix RTL / rebuild NEW_FIXED_MODEL, then resume skipping boot + inject payload:
python "$s" media-restore fixed01 --from media01 --model "$NEW_FIXED_MODEL" \
  --require-skip-boot --line RUN_BUN_RESUME_CHECK
python "$s" status fixed01
```

For the 12-case native Storamic checkpoint qualification matrix across parallel
remote shards (`boot`, `flow`, `oracle-expect-b`, `presence-drop`,
`power-good-drop`, `hot-swap`, `cold-recovery`, `cold-oracle-expect-b`,
`mh-dual-active`, `mh-oracle-peer-b`, `skip-boot-cold`, `skip-boot-oracle-b`),
use `verif/regress/remote/hyp8/storamic_ckpt_shards.py`:

```bash
python verif/regress/remote/hyp8/storamic_ckpt_shards.py launch \
  --int-tag hyp8-mc-ckpt-05 \
  --ckpt-src /opt/testharness/runs/hyp8-mc-ckpt-05/data/mc-ckpt-closure-04/verif/tests/custom \
  --all-default-shards
python verif/regress/remote/hyp8/storamic_ckpt_shards.py aggregate --int-tag hyp8-mc-ckpt-05
```

`media.json` identifies `g6lc-storamic-flash-hex64-v1`. `media.hex` is
one 64-bit hex word per line, lowest flash address first. The export
requires initialized, idle, drained, valid, non-degraded media. The loader
checks firmware and flash digests, format and geometry, and disables the
ELF boot-ready preload. Only committed flash goes into the new model.
The native recovery engine must scan and validate the identity, map,
generation, commit marker and CRC before RAM recovery. The runner checks
successful firmware exit, the platform verdict and matching generation.
Changing the record ABI requires an explicit migration, not a hash bypass.
Keep these trusted simulation artifacts private; not a hardware export ABI.

This is not a transparent Linux resume on new RTL. The default native
image is only 256 KiB. Even a larger image still needs a guest suspend
and resume entry point, saved hart state, quiesced DMA, and device/queue
reinitialization. See `g6lc_storamic/architecture/checkpoint-coordination.md`.
`media-restore` does not translate QEMU or Verilator snapshots.

Reproduce the portable media test using a fresh MC closure and two
installed compiler/runtime prefixes:

```bash
python "$r/testharness_proxy.py" py "$r/hyp8/check_media.py" \
  --tag hyp8-media-check-01 --data .devin-tmp/snapshot-closure-01 \
  --env MEDIA_WRITER="$v" \
  --env MEDIA_READER=/opt/testharness/toolchains/verilator-v5.008-g6lc
```

The writer commits A and overwrites volatile RAM with B. A new build with
four response-delay cycles instead of zero must recover A and both user
block sentinels. The wrong-size control must reject; a one-bit image
mutation must not recover (current bench reaches its timeout).

## Local Bun and Python verification

Run the host-side unit tests for snapshot framing, `bun-rootfs.cpio` packing,
OpenWrt snapshot command generation, Storamic shard aggregation, and live
execution of `resumecheck.ts` / `periphcheck.ts`:

```bash
bun test verif/net/snapshot_bun.test.ts
(cd build-platform && bun test test/snapshot-verif.test.ts)
PYTHONPATH=verif/regress/remote:verif/regress/remote/hyp8 python verif/regress/remote/test_hyp8_snapshot.py
```
*(On Windows PowerShell/CMD, separate `PYTHONPATH` entries with `;` instead of `:`.)*

## Core RTL forward-progress invariants for OpenWrt boot & snapshot

- **`FeNextlineTagged` sub-block CF offset & split-window override (`g6lc_fe_nextline.sv`, `g6lc_fe_override.sv`, `g6lc_fe_btb_check.sv`, `frontend.sv`):**
  Under 128-bit fetch (`BLOCK_W = 4`) + `FeNextlineTagged`, an intra-block forward
  jump (e.g. OpenSBI `printi` `0x80008aea: c.j 0x80008aee` landing on a 32-bit
  split instruction at `+14`) shares the same block index and tag as its target.
  `g6lc_fe_nextline` therefore stores each cached CF's start halfword offset
  `lsub_q` (`SUB_W = BLOCK_W - 1` bits) and requires `rd_sub <= rd_sel_sub` on
  tagged read-ahead hits so mid-block entries past an earlier CF fall through to
  `next_block` instead of self-looping (while backward intra-block loops with
  `rd_sub <= lsub_q` continue predicting taken). As defense in depth,
  `g6lc_fe_override` also arms `fallthrough_override` (with immediate
  `train_uncond_o` unlearn) when `l_line_taken_q` steers a zero-instruction
  split/prefix-filtered window (`!(|instruction_valid)`), while preserving
  backpressure immunity when `|instruction_valid && !(|consumed_i)`.
- **Speculative store `WAIT_TRANSLATION` / `WAIT_STORE_READY` bounded replay (`store_unit.sv`, `load_store_unit.sv`, `g6lc_zicclsm.sv`, `sb_lifecycle.sv`):**
  With `lsu_no_walk` suppressing wrong-path PTW walks on non-commit-head loads
  and stores (`trans_id != commit_tran_id_i`), a surviving speculative store that
  misses in the DTLB (or stalls in `WAIT_STORE_READY`) cannot wait indefinitely
  at the `lsu_bypass` head: four younger loads in `iss_q` (`iss_v_q = '1`) stall
  on `lsu_ready = 0` and block `pres_q[0]` (the older commit-head branch/op) from
  issuing (`tracedb` `run 13662`). `store_unit` mirrors `load_unit`'s
  `WSL_REPLAY_AFTER` contract via `swt_cnt_q` (`SWT_REPLAY_AFTER = 32`), popping
  the speculative store and asserting `st_replay_o` → `lu_replay_o` / `replay_o`
  (`sb_lifecycle` accepts `LOAD` or `STORE` on `lu_replay_i`, and `g6lc_zicclsm`
  likewise hands back unchecked cross-word split stores before beat 0 enters the
  store buffer) so the store refetches cleanly once it becomes the commit head
  (`hyp8-save-r132-04`, `tracedb` `run 13673`: 0 hangs/asserts, 0 `ptw_err`).

## State boundary and post-restore DMI quiesce

- `docs/03_cva6_design/storamic_checkpoint_model.md` describes protected RAM,
  alternating media and commit markers. That does not capture the active
  pipeline, dirty cache lines, device queues or every hart. The native
  boot-ready preload driver has independent C++ state and is excluded.
- `g6lc_qemu/crates/g6q-diag/src/lib.rs` defines the B3 architectural
  `Checkpoint` (registers, CSRs, clock, reservations, memory and device
  snapshots). It has no Verilator scheduling or in-flight pipeline state.
  Neither that format nor a virt-profile image is accepted here.
- `tools/verilator/src/V3EmitCModel.cpp`, `V3EmitCSyms.cpp` and
  `V3EmitCImp.cpp` implement quiesced model serialization, initialization
  state, context and module members. Trigger vectors and MTask bookkeeping
  are evaluation-local. `hyp8_tb.cpp` saves only between completed cycles,
  including the external `main_time` that drives the PHY clocks and RTC.
  On restore normal startup initializes host resources, then deserialization
  replaces the reset/preload state before the first guest cycle.
- **Post-restore DMI & `SimDTM` quiesce (`hyp8_tb.cpp:g6lc_snapshot_reset_dmi`):**
  `fesvr::dtm_t` lives in the host process and is newly constructed on restore.
  In addition to clearing `i_dm_csrs` (`req_v_q`, `req_q`, `dmi_req_valid_c`,
  `command_q`, `cmd_valid_q`, response `fifo_v3` `_q`/`_n`/`mem`) and both
  `i_dmi_req_spill` / `i_dmi_resp_spill` halves, `g6lc_snapshot_reset_dmi` must
  explicitly zero the top-level serialized combinational wires
  `debug_resp_valid` / `debug_resp_ready` and `SimDTM` DPI holding registers
  (`genblk3__DOT__i_SimDTM__DOT_____05Fdebug_*`). Mutating `a_full_q`/`b_full_q`
  directly in C++ does not schedule an NBA recomputation of `debug_resp_valid`
  ahead of the first restored `posedge clk`, which otherwise passes a stale
  `resp_valid = 1` into `dtm_t::tick` while `resp_wait == false` and aborts on
  `fesvr/dtm.cc:627: Assertion 'resp_wait' failed`.
- Only the isolated debug-disabled, no-trace, no-external-I/O boot profile
  is supported. No live JTAG, host packets, disk backends, pending memory
  pokes or host probe counters are migrated. The mock UART uses a fresh
  process-local file rather than restoring a stale UART descriptor. Its
  RX register, DLAB, line status and interrupt state are modeled; this is
  not a baud-accurate UART. The existing ttyS0 DTB uses register shift 2
  and PLIC source 1. No synthesized interface, clock or timing path changes.
