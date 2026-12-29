# Hyp8 AI and MC8 qualification

This is a checkpoint, not a system pass. Run Verilator through
`verif/regress/remote/testharness_proxy.py` on `ovh_calltorch`. Use fresh
tags under `/opt/testharness/runs/`. The tags below share prefix
`hyp8-w16-`. Do not reuse an old model based on a matching target name.

## Follow-up evidence

`part7z-ai-full` passed 52 benches and two expected failures, with no
skips or build failures. Scalar, SMT2 and MC lints passed with 57, 54
and 63 UNOPTFLAT warnings respectively, none in the island. The AI-only
screen measured a 19.80 FO4 peak across 2,056 paths in 50 modules. This
is not a full-chip timing result. The GEMM span inputs use explicit
combinational widths because Verilator 5.008 scheduled the port function
calls only at initialization. Separating exponent tree levels and computing
each slice carry independently removes apparent scheduling cycles.

`part8a-bounds` tests the later MC8 fixes, **not** the `part7z` PGO model.
With the original RTL checkpoint 0 returned token 65; with only the
checkpoint fix, demand fill slot 8 failed. Both fixes together passed
128 token reads and 16 captures each for demand and prefetch. The test
forces the allocation edge; it does not establish AXI or boot correctness.
MC8 uses 16 L2 MSHRs and eight L3 MSHRs. The L2 change replicates the
way selection per four slots; the checkpoint group compare grows from
three to four bits at depth 128. Neither adds state, cycles, clock/reset
domains or ISA, config or device-tree changes. Re-screen the wider decode
for fanout and timing before claiming closure.

Replay on the proxy in an isolated source tree with the pinned runtime,
`CVA6_REPO_DIR` set to the tree root, and a fresh output directory:

```sh
verilator --binary --timing -j 3 -DG6LC_HYP8_MC -DL2TB_STATIC \
  -Wno-fatal -Wno-PINMISSING --top-module tb_mc8_bounds --Mdir obj_bounds \
  -f verif/regress/remote/hyp8/Flist.hyp8_mc_sim verif/tb/l2/tb_g6lc_l2.sv \
  verif/regress/remote/hyp8/tb_mc8_bounds.sv verilator_config.vlt
obj_bounds/Vtb_mc8_bounds
```

`build_mc8_openwrt_bun_asset.py --help` lists the firmware inputs.
Stage `run_hyp8_mc8_qualify.py`, `run_hyp8_mc_directed.py`,
`run_hyp8_storamic_ckpt.py`, `hyp8_snapshot.py`, `tracedb/ingest.py`
(flat filenames) and `custom/{common,env,multicore,storamic}` in a fresh
campaign directory under the remote runs root. Run
`python3 run_hyp8_mc8_qualify.py BUILD ASSET` there. For a C++-only
resume append `--resume-tag DRIVER`; the model and config remain under
BUILD. Never resume an old Verilation to qualify RTL changes.

## Replay

From the checkout root in WSL, with the generated LiteDRAM simulation
core present, run the full AI manifest and scalar, SMT2 and MC lint:

```sh
h=verif/regress/remote/hyp8
tag=hyp8-ai-$(git rev-parse --short HEAD)-$(date +%s)
python3 "$h/run_hyp8_ai_island_remote.py" --tag "$tag" --shards 4 --jobs 2 --no-wait
python3 "$h/run_hyp8_ai_island_remote.py" --tag "$tag" --poll-only
```

The runner packages the local MC and scalar flists, includes and bench
sources. Do not seed from a prior run for qualification. `part7v-ai`
inherited eight outdated RTL files outside the AI cone, including the
testharness. Its `atomics_aw` and `lrsc` skips and `gemm_concurrent`
lookup failure are not passes. `part7w-settle` passed three separate
development benches (atomics, LR/SC and LiteDRAM), not the final bundle.
Require 1,523 PE checks, 272 descriptor rate checks, 18 GEMM records and
the named completion markers. A skip returns 4, a failure returns 1.
Use `output/identity.sha256`, `source.sha256`, per-bench logs and model
digests; inspect the shard tables, not just the process status.

`run_hyp8_peripherals.py --bundle NEW.tgz` builds a separate archive
from the peripheral CI manifests. Transfer via the proxy to a fresh run,
extract there and run `python3 run_hyp8_peripherals.py --jobs 3` there.
`part7v-periph` covered 210 inputs: 60 net, 16 USB, 8 PCIe, 5 CAN and
18 Storamic passes plus 7 expected Storamic refusals. Three additional
negative controls belong to their parent tests. All ten first errors
matched the expected assertion. These are leaf tests, not guest traffic.

## MC8 and OpenWrt

Use `build_closure.py NEW_DIR --mc` with a **nonexistent** output path
and pass that directory as `--data` to the proxy's `py` command running
`verif/regress/remote/run_hyp8_integration.py`. The exact environment
is in `part7v-mc8-sto/driver.sh`: `g6lc64_hyp8_mc`, `NHARTS=8`, snapshot,
Storamic model and checkpoint, 33,554,432 words, no boot clear. It requests
native GCC, simulator PGO, two partitions, Lua `hyp8_mc_sentinel.lua`,
sink clock skipping, split controls and rename carry. Check the build log
and profile counts for actual use. Do not overlap memory-heavy MC lints.

### Snapshot compilation and training

`part7z-mc8-sto-r2` timed out after 43,200 s, with the 58,021,206-byte
core snapshot translation unit still compiling. Its 5,423 counters did
not prove successful training: the model had already aborted on the L2
row assertion. `HYP8_BUILD_PGO_STAGE=use` reuses counters, **not** phase-two
objects. It is not a single-object link retry.

`HYP8_BUILD_PGO_COLD=auto` (default) applies a target-specific GNU make
`OPT_SLOW=-O0` only during phase two for split core `__Slow.cpp` files
at least 32 MiB containing both snapshot methods. All DepSet files keep
their original PGO settings. `off` restores uniform profile-use. Inspect
`simPgoColdOverrides`, the phase-two command log and `simPgoApplied`.
`part8e-cold` compiled the missing object in 107 s and linked an isolated
diagnostic model. Do not qualify that model or reuse its aborted training.
The in-flight `part8b` received the equivalent conditional rule in its
generated makefile only; `part8e-cold/live.sha256` records that intervention.

At the original failure, `pf_row_q=1`, `state_q=0`, `pf_admit_en=0`,
`wu_first_probe=0`: the registered row was set 4, no lookup consumed it,
and the demand index still selected set 3. The tag observer must compare
valid and prefetch snapshots against the **launched** set. The independent
consumption check remains fatal. Run `tb_mc8_bounds` with `--assert`:
the normal arm checks an unused PF row and a later hit, and `+wrong_row`
must fail specifically with `L2_TAG_ROW_INDEX got=3 want=4`. Both arms
were verified in `part8e-row`. The RTL change affects verification only:
no datapath, FO4, storage, reset, ISA, config or device-tree change.
The `part8f-mc8-sto` closure includes the corrected assertions; older
generated models cannot validate them.

All 1,245 inputs matched the checkout. The config probe reports four cores
with two harts each, L1 hardware prefetch, L2/L3 and both prefetchers on,
Storamic I/O and checkpoint on, and `AiCfg.IslandFpEn=0`. The old `part7u`
MC lint ended on signal 9. The corrected `part7v` integration passed `scalar`, `smt2` and
`storamic-scalar` with zero errors and zero latches, but `mc` lint timed
out at 2,400 s (`rc=124`) under concurrent load with `part7u` and
`part7v-ai`. Both runners now enable `-Wwarn-UNOPTFLAT` before
`verilator_config.vlt` so pre-existing core/vendor UNOPTFLAT counts stay
visible while any `ai_island/` UNOPTFLAT fails the standalone lint gate.

`part7v-qualification` waits for `build_complete` and a matching model
SHA before `mc_all_harts_present`, `mc_l2_write_read`, `mc_l3_stride_scan`,
`mc_l3_evict_inclusion`, `mc_pmu_l3`, Storamic boot and OpenWrt. Require
nonzero L1 requests/responses and L2/L3 issues, PMU trace agreement and
the checkpoint final state. Check each isolated `tracedb/ingest.py` database
against the build SHA. No model execution or guest result is claimed here.

`part7t-owrt-fw` contains RV64 Bun, `netvalidate.ts`, `periphcheck.ts` and
`resumecheck.ts`. The first two run from init; resume needs a separate
snapshot restore. Require `G6LC_OPENWRT_READY`, eight CPUs online (`0-7`),
both suites' begin/end and zero run codes, and actual per-device PASS
records. CAN is absent from this flist; USB connection and PCIe RX are
tied off. Neither enumeration nor a skipped device proves traffic.

## SHA-256 identities

```text
Verilator driver       1da6decbd57bb1e87799bcb22c5d013f9e4d31eb15f2c33c786994f6a421b7b0
runtime/bin/verilator_bin d1ab113a1b74d2f9f7d22a60a96f122c1b7d50696a54f104e34b953a9516024c
bin/verilator_bin      8b390b26e29a5617c9105c3c82abd9ecb4ed2a90d9dbb73a133b38aa7f8e4346
verilated_funcs.h      1248bcd5fbaec2640ef0ef0422a54d948618bb154c0f16a881b78b09b47786a4
GCC 16.2 g++           3c9fdb92ac9b1c7e565b2ae769af20dc83dbd6059bf703ce506e658e2c367395
peripheral manifest    5bfd28a6f10439e58cc5bb0180db7525c27deccdea18b6b1e6c04aeac0335d07
MC8 manifest           22f49a2521efbade4643c56173599036d29fe6f385b4b6c64cd075b9246be119
MC8 parameter map      981b0a8cc5888da9a9c6540710bf2061d31374eb1e97c6dec00da0647e2fce98
OpenWrt firmware ELF   e00834aed7e30ecc37dce2412284a1b653e1cb7770049e97ca155776d86eb483
```

The optimized `verilator-v5.008-g6lc-clkskip` driver used the **runtime**
binary for the live MC8 and GEMM lints, verified via `/proc/<pid>/exe`.
The adjacent binary alone does not identify the executable.
