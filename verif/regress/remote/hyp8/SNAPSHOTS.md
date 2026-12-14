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

## Remote workflow

Snapshot support is **on by default for every MC target**
(`g6lc64_hyp8_mc`, `_mc_arb1`, `_mc_grpslow`, `_mc_sleep`): the harness adds
`--savable -DG6LC_SIM_SNAPSHOT` unless `HYP8_BUILD_SNAPSHOT=0` is passed
explicitly. Scalar targets still need `HYP8_BUILD_SNAPSHOT=1`. The optimized
MC default is likewise `HYP8_BUILD_TUNING=lua` with
`hyp8_mc_sentinel.lua` plus the sentinel DFG observer; any explicit
`HYP8_BUILD_TUNING`/`_PLUGIN`/`_SENTINEL` overrides win.

Use a new MC build tag. Generate a new closure directory (the closure tool
replaces an existing destination). Example for the pinned `ovh_calltorch`
toolchain; use the matching runtime digest if the installation changes.
The normal integration overlap guard still applies.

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
matching MC DTB, kernel and rootfs, with a working ttyS0 console and a
guest shell. `OPENWRT_ELF` below is that payload, not the i64 test program.
Use the actual UART marker emitted by that image. A generic `# ` could
match unrelated text; prefer `root@OpenWrt:/# ` or a unique guest sentinel.

```bash
s=verif/regress/remote/hyp8_snapshot.py
python "$s" save owrt01 --model "$m" --firmware "$OPENWRT_ELF" \
  --marker 'Please press Enter to activate this console' --cap 2000000000
python "$s" status owrt01
# Wait for "saved". An empty first line activates an askfirst console.
python "$s" resume shell01 --from owrt01 --line ''
python "$s" status shell01
# Wait for "restored" and confirm that the console is ready.
python "$s" send shell01 'cat /etc/openwrt_release; cat /proc/uptime'
python "$s" status shell01
# Or inject and execute a post-resumption Bun TypeScript suite (companion to verif/net/netvalidate.ts):
python "$s" resume shell02 --from owrt01 --bun-script verif/net/resumecheck.ts
```

When booting the `verif/net/netvalidate_init.sh` image, `G6LC_OPENWRT_READY` is
emitted immediately after `NETVAL_RUN_RC` right before `exec /bin/sh`, giving a
deterministic `--marker G6LC_OPENWRT_READY` boundary ready to accept
`--bun-script` payloads on `resume` or `send`.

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

`HYP8_STORAMIC_CKPT=1 HYP8_STORAMIC_MEDIA=1` now co-exists with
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
   continuation.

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

## State boundary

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
- Only the isolated debug-disabled, no-trace, no-external-I/O boot profile
  is supported. No live JTAG, host packets, disk backends, pending memory
  pokes or host probe counters are migrated. The mock UART uses a fresh
  process-local file rather than restoring a stale UART descriptor. Its
  RX register, DLAB, line status and interrupt state are modeled; this is
  not a baud-accurate UART. The existing ttyS0 DTB uses register shift 2
  and PLIC source 1. No synthesized interface, clock or timing path changes.
