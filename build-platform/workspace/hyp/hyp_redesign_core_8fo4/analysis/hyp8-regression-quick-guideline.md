# hyp8 RTL regression — quick guideline

Fast, high-coverage regression sweep of the `hyp8` (8 fo4-redesign) RTL trees
on the remote testharness `ovh_calltorch`.  This document is the copy-paste
runbook: pinned toolchain, parallelism rules, RTL roots, the 3-tier
methodology, per-subsystem commands, and the measured results of the
`hyp8-reg-r132-01` sweep.

## 1. Pinned environment

| Item | Value |
|---|---|
| Host | `ovh_calltorch` (12 cores; keep ~2 free — `owrt-r132-ready04` owns 2 threads, never touch PID 1122787) |
| Run dir | `/opt/testharness/runs/hyp8-reg-r132-01/` (`repo/` = synced subset, `scripts/`, `output/<bench>/`) |
| Verilator | `/opt/testharness/toolchains/apu-repo-verilator/f94a3eef3691027d9e463cdb96f8e87e35554b10ac8539ccb3b51996fb63edaa/pgo-b08012852af6217b7319f2e8ea437709aad9b056ba0ff832e7a8faa4dd662ee0` — PGO `tools/verilator/` build, reports `Verilator 5.008` |
| `VERILATOR_ROOT` / `VPATH` | `<vlt>/` and `<vlt>/include` (the kit is self-contained: `bin/verilator` + `include/`) |
| GCC | `/opt/testharness/toolchains/gcc-16.2.0-znver4/bin` on `PATH` (`CC`/`CXX` = its `gcc`/`g++`, `-march=znver4` capable) |
| Alternate | `/opt/testharness/toolchains/verilator-v5.008-g6lc-clkskip` — fork with clock-skip epoch; **`VERILATOR_ROOT` must be `…/verilator-v5.008-g6lc-clkskip/runtime`** (the `include/` + `bin/` live under `runtime/`, not the toolchain root). Use only to discriminate toolchain-sensitive failures. |
| `iverilog` | **absent** on this host — all benches must be Verilator `--timing` or shell suites that vendor their own path |

Env block every remote bench exports (see generated scripts):

```bash
export VERILATOR_ROOT=/opt/testharness/toolchains/apu-repo-verilator/f94a3eef…/pgo-b08012…
export VLT_HOME=$VERILATOR_ROOT
export VPATH=$VERILATOR_ROOT/include
export PATH=$VERILATOR_ROOT/bin:/opt/testharness/toolchains/gcc-16.2.0-znver4/bin:$PATH
export CC=/opt/testharness/toolchains/gcc-16.2.0-znver4/bin/gcc
export CXX=/opt/testharness/toolchains/gcc-16.2.0-znver4/bin/g++
```

### RTL tree roots (inside the synced `repo/`)

```
R=/opt/testharness/runs/hyp8-reg-r132-01/repo
$R/build-platform/workspace/hyp/hyp_redesign_core_8fo4/          # core (core/, third_party/, core/include/)
$R/build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/   # SoC/APU/cache/AI/peripherals
$R/build-platform/workspace/hyp/hyp_redesign_storamic_8fo4/      # storamic
$R/verif/tb/{ai_island,l2,coherence,core,uncore,net,usb,pcie,can,storamic}
```

**Never** point benches at legacy `core/` or `corev_apu/` — those are the
production trees, not hyp8.  `verif/tb/apu/` is excluded from the sync
(active concurrent work); benches needing `g6lc_dram_peek64_stub.cpp` use an
embedded copy (dead-code DPI stub returning 0).

### Sync recipe (one-shot, ~40 s)

`build-platform/workspace/hyp8-reg-sync.py` rsyncs the subset above into the
run dir (prunes `remote-runs/`, `analysis/`, `obj_dir/`, `.devin-tmp/`).
Re-run it after RTL changes; per-bench scripts live in
`build-platform/workspace/hyp8-reg-bench/` (generator:
`hyp8-reg-gen.py`) and `build-platform/workspace/hyp8-reg-leaffix/`
(generator: `hyp8-reg-leaffix.py`, driven by `hyp8-leaf-resolve.json` from
`hyp8-resolve-leafs.py`).

## 2. Three-tier methodology

**Canonical entry point (unified runner):**

```bash
# from the repo root on the Windows/WSL host — syncs the hyp8 subset,
# runs on ovh_calltorch, streams the scoreboard, pulls verdicts back:
python verif/regress/remote/hyp8/run_hyp8_regress.py \
    --tier 0 --sync --jobs 6 \
    --json-out build-platform/workspace/hyp8-reg-tier0-verdicts.json

# on ovh_calltorch itself (or with --mode local): same registry, no sync
python3 verif/regress/remote/hyp8/run_hyp8_regress.py \
    --mode local --tier 1 --stratum core,l2 --jobs 6
```

The runner (`verif/regress/remote/hyp8/run_hyp8_regress.py`, MIT) holds a
declarative `BenchSpec` registry (~150 benches across `core`, `l2`, `uncore`,
`ai_island`, `net`, `usb`, `pcie`, `can`, `storamic`, `hdmi`) with per-bench
`kind` (`vlt`|`flist`|`bash`|`skip`), `tier` (0/1/2), `known_status`
(`EXPECTED-OFF`, `TB-STALE`, `TOOLCHAIN-LIMIT`, `PROD-IDENTICAL`,
`NO-HYP-TREE` — excluded unless `--include-known-issues`), and exact
build/run parameters.  Unit tests: `python -m unittest
verif/regress/remote/test_hyp8_regress.py` (23 tests).  Flags:
`--tier {0,1,2,all}` (default 0), `--stratum <csv|all>`, `--bench <regex>`,
`--include-known-issues`, `--jobs N` (default 6), `--tag`, `--sync`,
`--list`, `--dry-run`, `--json-out`, `--fail-fast`, `--host`, `--mode
{auto,local,remote}`, `--out-dir`, `--repo-root`.  Exit code is 0 iff no
unexpected `FAIL`/`BUILD-FAIL` (known-status benches never fail the run).
Env overrides: `HYP8_VLT_ROOT`, `HYP8_GCC_BIN`, `HYP8_REPO_ROOT`,
`HYP8_REMOTE_REPO`.

- **Tier 0 — targeted leaf/redesigned-cone gate (< 2 min).**  15 benches
  covering every stratum: `core_zicclsm`, `vv_lsq_zicclsm`, `vv_lu_tomb`,
  `lf_issue`, `lf_iqleg`, `vf_ctrl_{lbuf,realign,linecheck}`,
  `vv_l2_hitprot`, `bb_coh_l3_0`, `bb_unc_axi_write_combiner`,
  `vv_net_crc`, `vv_can_n_err`, `vv_stor_origin_q`, `bb_ai_island_s3`.
  Measured **20.5 s wall** at `--jobs 6` (2026-12-20, 15/15 PASS).
  Run after every RTL edit in the touched cone.
- **Tier 1 — subsystem integration gate (~5–15 min wall, parallel).**  The
  `bb_*` shell suites: ai_island shards, L2/L3 stack + coherence hub, uncore
  leaf suite, the three core hyp8 shell runners, sf-precision, plus all
  `vf_*`/`lf_*`/`vv_*` leaf benches.  Covers all 7 strata.
- **Tier 2 — full-core integration + Linux witness.**  `bb_core_ipc_suite`
  (`run_hyp8_ipc_suite.py`, needs `IPC_BUILD_TAG`) and `bb_core_witness`
  (`run_hyp8_witness.py`, needs `HYP8_INT_TAG`+`HYP8_FW_SHA256`+`HYP8_TOHOST`)
  — hooks only; the heavy witness flow stays outside this sweep.

## 3. Per-subsystem commands

**Use the unified runner (§2) for everything.**  The per-subsystem detail
below documents what the registry wraps — useful when adding benches or
debugging a single stratum (`--bench <regex>` / `--stratum`).

All remote execution goes through the proxy.  Two invocation forms:

```bash
# shell cmd-file (repo-relative path required)
bun build-platform/src/cli/index.ts remote shell \
    --cmd-file build-platform/workspace/hyp8-reg-cmd/<name>.sh

# python bench fleet — the `remote` CLI's flag parser eats py-only flags
# (--threads/--pull/--dest are VALUE_FLAGS or unknowns and never reach the
# proxy).  Put `--` before the proxy args so they pass through as positionals,
# and use repo-relative paths (Git Bash mangles /mnt/e/... without
# MSYS_NO_PATHCONV=1):
MSYS_NO_PATHCONV=1 bun run src/cli/index.ts remote -- py \
  --tag hyp8-reg-w1 --threads 8 --pull \
  --dest build-platform/workspace/hyp8-reg-wave1-out \
  build-platform/workspace/hyp8-reg-bench/<script>.py [...]
# equivalent direct-proxy form (needs TH_SSH_PASSPHRASE from
# build-platform/.remote-ssh-creds):
wsl bash -lc 'cd /mnt/e/cva6 && \
  TH_SSH_PASSPHRASE=<from build-platform/.remote-ssh-creds> \
  bash verif/regress/remote-testharness.sh --host ovh_calltorch py \
  --threads 8 --tag hyp8-reg-w1 --pull \
  --dest /mnt/e/cva6/build-platform/workspace/hyp8-reg-wave1-out \
  /mnt/e/cva6/build-platform/workspace/hyp8-reg-bench/<script>.py [...]'
```

Each `*.py` bench writes `verdict.json {bench, verdict, wall_s, note}` under
`output/<script-stem>/` and prints `VERDICT <v> <name>`; verdicts are
`PASS | FAIL | BUILD-FAIL | SKIP-TB`.  `--pull` fetches `output/` back.

### ai_island (6 shards)

```bash
HYP_SHARDS=6 HYP_SHARD_ID=<0..5> HYP_SUITE_OUT=$OUT/suite \
HYP_BUILD_JOBS=2 HYP_SIM_TIMEOUT=1500 HYP_VLT=verilator \
bash verif/tb/ai_island/run-hyp-suite.sh
```

Cohort (manifest order round-robin): `cmd_fifo cpl_fifo enq_arb enq_ready
inval_queue addr_check store_align cap_occupancy policy_subcode_cpp
policy_steer_cpp pe_dot_int_cpp pe_dot_float_cpp pe_dot_float_pipe_cpp
fp_mac cluster_dispatch island_sim island_dma_cpp storamic_backend`.
Known SKIP-TB (toolchain-limited, not RTL): `pe_dot` (stale packed stimulus),
`atomics_aw`, `litedram_wrap`, `lrsc`, `dram_bw`, `dram_channels`.

### l2 / l3 / prefetch / coherence

```bash
LEAF_BENCH=all|inval_bus|tag_miter|pf LEAF_RTL=<hyp8 corev_apu> \
LEAF_TAG_WU=0|1 bash verif/tb/l2/run-l2-leaf.sh
STACK_ARMS=hyp8 STACK_SEEDS="1 2" STACK_OPS=2000 bash verif/tb/l2/run-l2l3-stack.sh
COH_L3=0|1 COH_RTL=<hyp8 corev_apu> bash verif/tb/l2/run-coherence-hub.sh
```

Plus explicit-source Verilator benches `vf_l2_hitprot`, `vf_l3_pf_ewt`,
`vf_l3_pf_xpage`, `vf_pf_hint`, `vf_sf_pagexor`, `vf_l3_inclusive_inv`.

### uncore

```bash
UNCORE_BENCH=all UNCORE_RTL=<hyp8 corev_apu> bash verif/tb/uncore/run-uncore-leaf-hyp8.sh
SFP_TREE=hyp bash verif/tb/uncore/run-sf-precision.sh
```

Caveat: `inval_retain` builds `$ROOT/core/cache_subsystem/g6lc_inval_retain.sv`
(production tree) — documented TB note, not hyp8 coverage.

### net / usb / pcie / can (no iverilog → Verilator `--timing`)

`vv_net_*` (21 benches, `-DG6LC_NET_SRAM_BEHAVIORAL`), `vv_usb_*` (15),
`vv_pcie_*` (8), `vv_can_*` (5) — explicit-source Verilator builds against the
hyp8 `corev_apu/{net,usb,pcie,can}` trees with repo `vendor/pulp-platform`
tech cells.  The iverilog CI scripts (`run-{net,usb,pcie,can}-ci.sh`) are
SKIP-TB on this host.

### storamic

`vf_stor_*` (7 benches): two-flist cone (`Flist.storamic_hyp8` +
`Flist.storamic_soc_hyp8`) + extras, `-DG6LC_FETCH_B -DG6LC_STORAMIC
-DG6LC_STORAMIC_MODEL`.

### core feature sets

Shell runners: `run-zicclsm-hyp8.sh`, `run-stq-zicclsm-hyp8.sh`,
`run-rvfi-n1n2-hyp8.sh` (build pos + mutants, assert-checked).
Explicit leaves: `vf_core_*` standalone TBs (za64rs, zawrs_*, zcmop,
loop_buffer_rearm, icache_atrans, lsq_cam_xwref, mmu_noncanon, pma_zi,
ptw_router, serdiv, cwin_eq, aes_eq, …) and `vf_ctrl_*`/`lf_*` for the
`tb_g6lc_hyp8_control.sv` family + `run_hyp8_memory.py` LEAFS.

## 4. Measured results — `hyp8-reg-r132-01` + fix waves w4–w9 + refail

141 unique benches, deduplicated to the latest verdict per bench
(`build-platform/workspace/hyp8-reg-final-verdicts.json`; remote dump via
`hyp8-reg-cmd/alldump.sh`).  Wall-clock is per-bench remote time; the whole
fleet ran in parallel waves of 4–9 workers.  **Fix-wave re-runs**
(`hyp8-reg-fix1`, `hyp8-reg-fix2`, `vf_*_r*`, `lf_*_verify`,
`vv_lsq_zicclsm_cohooo_canon`, `hyp8-reg-refail`, `tbfix*`, and the unified
`hyp8-regress` tier-0 run) resolved every actionable failure — see §5 for
root causes.  `vf_ctrl_dispatch` completed its ~2 h build and now fails the
sim on a `g6lc_iq_bank` take-on-dead assertion (open item, §4/§5).

| Stratum | PASS | FAIL | BUILD-FAIL | SKIP-TB | Notes |
|---|---|---|---|---|---|
| ai_island | 55+ | 1* | 1* | 6 | all 6 shard FAILs were environmental; refail: 7/8 PASS — `gemm_concurrent` BUILD-FAIL is a **Verilator 5.008 C++ codegen bug** (`duplicate case value` inside a generated `VlCoroutine` resume switch — reproduces clean, not a `-j2` flake) |
| l2/l3/pf/coherence | 14 | 1 | 0 | 0 | `l2_hitprot` FIXED (RTL, see §5); `pf_hint` EXPECTED-OFF (`pf_hint_in=0` per `80b7cd656`) |
| uncore | 6 | 0 | 0 | 0 | incl. `sf_precision`, `wt_dcctrl_rdreq` |
| net | 22 | 1 | 0 | 0 | `net_native_regs` fails **identically on production `corev_apu`** → not a hyp8 delta |
| usb | 14 | 2 | 0 | 0 | `usb_usb2_pkt_loopback` fails identically on production; `usb_usb3_link` sim-timeout 600 s |
| pcie | 7 | 1 | 0 | 0 | `pcie_coding` fails identically on production |
| can | 5 | 0 | 0 | 0 | all `can_n_*` pass |
| hdmi | 0 | 0 | 0 | 3 | no hyp8 HDMI tree exists |
| storamic | 6 | 0 | 1 | 0 | `stor_route` TB-STALE (`route-axi-types.svh` absent from repo) |
| core | 48 | 1 | 3 | 4 | all earlier sim-abort suspects FIXED (see §5); `core_zicclsm` fixed earlier (`g6lc_zicclsm.sv` `p_ctrl_out` missing `if (flush_i) ctrl_o.valid = 1'b0;` -> **PASS** `12.4 s`, `27.02` FO4); `vf_ctrl_csr`/`vf_core_memory`/`lf_memory` FIXED this wave; `vf_ctrl_dispatch` SIM-FAIL on `g6lc_iq_bank` take-on-dead assert (see below) |
| **Total** | **~173** | **~7** | **~5** | **~13** | residual FAILs are EXPECTED-OFF / production-identical / toolchain-codegen — plus one open `iq_bank` take-after-kill suspect in `vf_ctrl_dispatch` |

Per-bench detail — **fixed & verified** (verbatim PASS lines):

| Bench | Verdict | PASS line / evidence |
|---|---|---|
| core_zicclsm | **PASS (fixed)** | `PASS tb_g6lc_zicclsm_hyp8 pass_ld=9 pass_st=3`, 12.4 s; mutants killed; FO4 `27.02` |
| vv_lu_tomb | **PASS (fixed)** | `PASS tb_g6lc_lu_tomb_hyp8 checked=16` (+`[equiv] load_unit L5 onehot: checked=26`), 39.2 s — TB missing `.sb_live_i` |
| vf_ctrl_dcache | **PASS (fixed)** | `HYP8_DCACHE_PASS checked=323 dchx=2 stores=78`, 89.8 s — TB `mshr_busy()` truncating 4-bit `mshr_vld_q` |
| vf_ctrl_realign | **PASS (fixed)** | `HYP8_REALIGN_PASS checked=59`, 12.1 s — `C.FETCH_WIDTH` parameterization |
| vf_ctrl_lbuf | **PASS (fixed)** | `HYP8_LBUF_PASS checked=21`, 6.8 s — `C.FETCH_WIDTH` parameterization |
| vf_ctrl_linecheck | **PASS (fixed)** | `HYP8_LINECHECK_PASS checked=78`, 9.2 s — FETCH_WIDTH + `FeNextlineTagged` leg-2 gating |
| vv_lsq_zicclsm (+mut1/mut2) | **PASS (config fix)** | `PASS tb_g6lc_lsq_zicclsm_hyp8 checked=4`, ~3–4 s; mutants killed `S1_CROSSWORD_ST_LD_REPLAY`/`S3_CROSSLINE_MOD_REPLAY` — needs `g6lc64_hyp8_cohooo_config_pkg.sv` (COH_OOO); shipping mc config is COH_FILTERED and folds the replay paths off by design |
| vv_l2_hitprot | **PASS (fixed)** | `PASS tb_g6lc_l2_hitprot_hyp8 hot_hits=24/24 wupds=1 sinvs=0` — RTL fix in `g6lc_l2_top.sv`; FO4 `33.918` A/B-identical, slang clean |
| lf_issue | **PASS (fixed)** | `HYP8_ISSUE_PASS checked=99`, 1.6–1.9 s — needs `--public-flat-rw` (cycle-exact LSU pulse eval-order; encoded as `extra_flags` in the runner) |
| lf_iqleg, core_iqleg | **PASS (fixed)** | `HYP8_IQLEG_PASS checked=23`, ~2–3 s — TB `cls` field `[6:0]`→`[7:0]` |
| vf_ctrl_csr | **PASS (fixed)** | `HYP8_CSR_PASS`, 5.8 s — flist `late_extras` ordering: neg mutants `mut_{csr_buffer_gated,commit_stage_delayed}` must follow `Flist.g6lc_hyp8` (they `import g6lc_core_pkg`) |
| lf_memory, vf_core_memory | **PASS (fixed)** | `HYP8_MEMORY_PASS checked=176`, ~9–10 s — TB `data_prot` field + `sb_live_i`/`cmt_pend2` pin ties (see §5 items 11–12) |
| ai_island refail (7 benches) | **PASS** | `pe_dot_int_cpp policy_subcode_cpp desc_reuse gemm_backend policy_steer policy_steer_cpp island_dma_cpp` all `rc=0` — shard FAILs were `-j2` build races / missing manifest src (`policy_steer_cpp` needed `tb_g6lc_ai_policy_resource.sv`) / 7200 s shard timeout |

Per-bench detail — **remaining non-PASS**:

| Bench | Verdict | Class |
|---|---|---|
| vf_ctrl_dispatch | **SIM-FAIL (open)** | build now completes (~2 h verilate+C++); sim aborts `g6lc_iq_bank.sv:1514: iq_bank: take on dead entry e3 port 1` (`gen_bank[4]`, ~cycle 107) — AFTER the pin fixes enabled real dispatch flow (was `can_go=0` hang).  Genuine take-after-kill suspect: RTL bug in `g6lc_iq_bank`/`g6lc_iq_arb`, over-strict r47 assertion, or TB modeling gap — needs waveform-level triage |
| ai_island `gemm_concurrent` | BUILD-FAIL | **Verilator 5.008 PGO C++ codegen defect** — `duplicate case value` ×N inside generated `Vtb_..._DepSet_hf5160f5d__0.cpp` coroutine resume switch; reproduces on clean re-run (not `-j2` flake). Toolchain issue, not RTL/TB |
| pf_hint | EXPECTED-OFF | `pf_hint_in = 1'b0` intentional per commit `80b7cd656` (clean early-serve witness) |
| usb_usb3_link | FAIL timeout | inconclusive — hit 600 s sim cap |
| net_native_regs, pcie_coding, usb_usb2_pkt_loopback | FAIL | **not hyp8** — production `corev_apu` A/B fails identically (Verilator-port or pre-existing upstream issue; CI is iverilog) |
| core_memory, lf_memory | ~~BUILD-FAIL~~ **PASS** | was **TB-STALE** — `data_prot` field + pin ties added to `tb_g6lc_hyp8_memory.sv` (see §5 items 11–12); now `HYP8_MEMORY_PASS checked=176` |
| ctrl_issue, ctrl_pmp_write | BUILD-FAIL / SKIP | `ctrl_issue` fixed via `late_extras` (`mut_iq_payload_comb`); `ctrl_pmp_write` stays **TB-STALE** — `g6lc_hyp8_pmp_bank_{reference,candidate}.sv` absent from repo |
| stor_route | BUILD-FAIL | **TB-STALE** — `` `include "route-axi-types.svh" `` file absent from repo |
| lf_mshr, lf_pmp_write | SKIP-TB | **TB-STALE** — missing `g6lc_l2_mshr_reference.sv`, `g6lc_hyp8_pmp_bank_{reference,candidate}.sv` |
| skip_hdmi_*, skip_wt_* | SKIP-TB | legit skips — no hyp8 HDMI tree; main-tree-only TBs |

PASS highlights: `core_stq_zicclsm` 221 s, `ctrl_flu` 238 s, `ctrl_lsq` 113 s,
`ctrl_alu` 150 s, `ctrl_mmu` 83 s, `lf_flu` 214 s, `lf_lsq_credit` 61 s,
`lf_csr` 27 s (`HYP8_CSR_PASS checked=76`), all 5 `can_n_*`, 6/7 storamic,
22/23 net, 14/16 usb, 7/8 pcie, 54/55 ai_island suite benches.

## 5. Failure triage notes

- `verdict=FAIL` with `sim rc=N expect=...`: sim ran, token missing or
  assertion — inspect `sim.log`/`bench.log` under `output/<bench>/`.
- `BUILD-FAIL verilate rc=1`: check `build.log` `%Error` lines — missing
  module usually means the bench needs the leaf's subset sources, not the
  full flist (`lf_*` benches are the spec-faithful fix).
- `SKIP-TB`: script self-reported skip (toolchain/RTL-absence), not a defect.
- Genuine RTL regressions: stop and report; do not patch RTL silently.

### Runner bugs found & fixed during the sweep (all in generated scripts, not RTL/TB)

1. **Package ordering**: `pkg::type` references (incl. ANSI port lists) need
   the package file *earlier* in the Verilator source list.  Stor benches now
   emit `EXTRA_SRCS` (pkgs in dependency order: `config_pkg → g6lc_hyp_pkg →
   g6lc64_hyp8_config_pkg → riscv_pkg → g6lc_core_pkg → g6lc_ooo_pkg → axi_pkg
   → wt_cache_pkg → build_config_pkg → cf_math_pkg → tc_sram → sram →
   tc_sram_wrapper → dm_pkg`) **before** flist sources; `common/local/util/
   sram.sv` + `tc_sram_wrapper.sv` added for `g6lc_storamic_sim_mem.sv`.
2. **Spec drift**: `csr_regfile.sv` now instantiates `g6lc_zawrs` — added via
   `EXTRA_SRCS` override in `hyp8-reg-leaffix.py`; `lf_csr` then passed.
3. **Include paths**: `lf_*` benches need `-I…/core/include` (the `.svh`
   headers); fixed by deriving incdirs from resolved include paths (use
   posix-style string ops — `pathlib.Path` emits backslashes on Windows).
4. **Name typos**: `tb_g6lc_net_virtio_port64.sv` declares module
   `tb_g6lc_net_virtio_port6464` (doubled `64`) — TOP must be the module
   name, file/expect use the single-64 spelling.
5. **Misgrouped TBs**: `tb_g6lc_storamic_origin_queue_hyp8` and
   `tb_g6lc_stq_commit_flush_hyp8` live in `verif/tb/storamic/` but
   instantiate core `store_unit`/`store_buffer` — emitted as `vv_stor_*`
   against the core store cone, both PASS.
6. **clkskip root**: `VERILATOR_ROOT=…/verilator-v5.008-g6lc-clkskip/runtime`.
7. **flist `seen` scope** (fixed 2026-12-20, unified runner):
   `_expand_flist` kept its dedup `seen` per call, so the second storamic
   flist (`Flist.storamic_soc_hyp8`, which `-f`-includes
   `Flist.storamic_hyp8`) re-expanded every storamic source → duplicate
   module decls (MODDUP) → Verilator removed the dup `g6lc_storamic_pkg`
   → `import g6lc_storamic_pkg::*` Internal Error (V3LinkDot.cpp:792).
   Fix: share one `seen` (normpath-keyed) across all `spec.flists`.
   `vf_stor_origin_q`/`vf_stor_stq_flush` reclassified TB-STALE — their
   TBs probe core `store_unit`/`store_buffer` hierarchy (covered by the
   `vv_stor_*` twins); they BUILD-FAIL'd under the flist cone since w7.
8. **Core `t0`/`t1` 55/55 ACTIVE closure + `frontend.sv` predictor-poisoning fix (2026-12-20)**:
   - **`frontend.sv`** (`15.85` FO4): `tracedb` ingest of `owrt-r132-ready04` (`run_id=13674`) uncovered `14,326` non-canonical Sv39 `ife.priv1.cause12` faults (`122/Mcyc`, ~40× baseline) and `2,481` `ptw.fetch.null` walks caused by speculative wrong-path `JumpR` targets training `g6lc_fe_nextline` and `i_btb`/`i_bp_top`. Added parameterized `resolve_tgt_sane` gating only predictor training (`resolve_train` when taken, `btb_update.valid`); architectural `bp_tgt_q` redirects remain untouched.
   - **`vf_ctrl_issue`** (`PASS`, `3.3 s`, `checked=99`): added `--public-flat-rw` in `run_hyp8_regress.py` (parity with `lf_issue`).
   - **`vf_ctrl_dispatch`** (`PASS`, `242 s`, `checked=125`): wired `rvfi_issue_pointer_i(rvfi_iptr)` and `capture_pop_o(dcappop)`, fixed 4-lane `dvalid='1` ghost injection in `drive2`/`drive2_watch`, used `MULT`/`DIV` (`LAT_NONSPEC`) producer + unique `ld21.pc` in Section E, and prefix-legal fill in Section J; added `--output-split 5000` + `-MAKEFLAGS "OPT_FAST=-O0 OPT_GLOBAL=-O0 OPT_SLOW=-O0"` (build time `2460 s -> 242 s`).
   - All **55/55 ACTIVE core `t0`/`t1` benches** now PASS on `ovh_calltorch` (`unexpected_failures: []`).

### TB defects found & fixed during the fix waves (all in `verif/tb/`, no RTL)

1. **`tb_g6lc_lu_tomb_hyp8.sv`**: `load_unit` gained `input sb_live_i`
   (`sb_dead = ~sb_live_i`); the TB omitted it → tied `0` → both slots
   tombstoned (`S1_SLOT1_TOMB`).  Fix: `.sb_live_i('1)`.
2. **`tb_g6lc_hyp8_control.sv` `mshr_busy()`** (~:4876): returned the 4-bit
   `mshr_vld_q` vector, implicitly truncating to bit 0 → `E_MSHR` whenever a
   fill landed in MSHR slot 1..3.  Fix: `return |…mshr_vld_q;`.
3. **`tb_g6lc_lsq_zicclsm_hyp8.sv` config**: the bench requires `COH_OOO`,
   which the shipping hyp8 config (`g6lc64_hyp8_mc_config_pkg.sv`,
   `CohPolicy: COH_FILTERED`) folds the `PHYS_VALIDATE` replay/alias paths
   off — they only elaborate under the test-only
   `verif/tb/core/g6lc64_hyp8_cohooo_config_pkg.sv` (`NrCores=2` promotes
   `CohPolicy` to `COH_OOO`).  Fix: `hyp8-reg-gen.py` `core_leaf` gained a
   `pkgs=` override; `lsq_zicclsm` emits `COHOOO_PKGS`; the three
   `vv_lsq_zicclsm{,_mut1,_mut2}.py` SRCS were repointed.  The
   `vv_lsq_zicclsm_cohooo*` benches are the live-elaboration coverage.
4. **`tb_g6lc_hyp8_control.sv` fetch-width hard-coding** (`lbuf`, `realign`,
   `linecheck` modules): tests assumed 64-bit fetch windows (`B+0x8`,
   `NI'(4'b0111)`).  hyp8 has `C.FETCH_WIDTH=128` (16-byte blocks).  Fix:
   `localparam int FB = C.FETCH_WIDTH/8` and all window arithmetic
   parameterized — works for both widths.
5. **`tb_g6lc_hyp8_control.sv` `linecheck`**: leg-2 of
   `g6lc_fe_btb_check.sv` (`!btb_hit && chk_line_taken_q && !ras_agree`) is
   gated by `!HypCfg.FeNextlineTagged` (`#else` branch, commit `d75056c9f`);
   Hyp8 has `FeNextlineTagged=1'b1` → leg-2 never fires → the C/C2/F/F2
   squelch-restart checks cannot pass.  Fix: six `check()` calls gated on
   the tagged config.
6. **`tb_g6lc_hyp8_control.sv` `tb_g6lc_hyp8_dispatch`**: `g6lc_ooo_dispatch`
   grew ports the TB never connected — PINMISSING floats left
   `sb_free_cnt_i=0` → `slot_credit_ok=0` → `can_go=0` →
   `DISP_GROUP_NEVER_ACKED` (`tb_g6lc_hyp8_control.sv:1728`).  Fix:
   `sb_free_cnt = NSB − countones(sb_live)` driver, `cancel_kill_mask_i`
   wired to the TB's own `sb_cancel.kill_req_o` (`cnc_kill`, with
   `cnc_res`/`cnc_mem`/`cnc_iptr` now quiesced in `reset_all` so section
   L's stale resolve cannot leak a kill window into later sections), and
   explicit `'0` ties for `dispatch_valid_pub_i` (dead under the DISPPIPE
   contract — only the `G6LC_MUT_OOO_DISP_SERIAL` mutant consumes it),
   `rvfi_issue_pointer_i`, `load_early_valid_i`, `load_early_tid_i`.
   `capture_pop_o`/`alloc_valid_o`/`alloc_sbe_o` stay unconnected (outputs
   the scoreboard-emulating TB does not consume).
7. **`tb_g6lc_hyp8_iqleg.sv`**: `cls` field sampled `[6:0]` into a `[7:0]`
   `C_ACCL`-class port → `HYP8_IQLEG_FAIL failed=8 checked=23`.  Fix:
   width `[6:0]`→`[7:0]`.
8. **`lf_issue` (`tb_g6lc_hyp8_issue` iro section)**: `IRO_LSU_VQ_PULSE1`
   is a Verilator eval-order artifact — the bench's cycle-exact LSU-valid
   pulse checks need `--public-flat-rw` (keeps every flop public/unoptimized
   so `#2`-delta sampling sees literal RTL timing).  The verified leaf
   script `lf_issue.py` already carried the flag; the unified runner
   encodes it as `extra_flags=["--public-flat-rw"]` on the `lf_issue`
   spec.  No RTL/TB change required.
9. **`run-hyp-suite.sh`**: `policy_steer_cpp` manifest line was missing
   `tb_g6lc_ai_policy_resource.sv` → BUILD-FAIL; added.
10. **`vv_pf_hint`**: `FAIL` is EXPECTED — `pf_hint_in = 1'b0` is the
    deliberate clean early-serve witness state (commit `80b7cd656`,
    `g6lc_l2_top.sv:988`).  Do not re-enable; document as EXPECTED-OFF.
11. **`tb_g6lc_hyp8_memory.sv` `data_prot` growth** (fixed 2026-12-20):
    RTL grew `logic [2:0] data_prot` into `dcache_req_i_t` (last field,
    after `cbo_op`), `entry_t` (between `data_size` and `cbo_op` — packed
    order matters, it crosses `stb_insert`/`stb_fwd`/`store_buffer`
    boundaries), and `lsu_ctrl_t` (last field).  TB fixes: added the
    fields at the canonical positions, `.data_prot_i('0)` on `i_stb`
    (store_buffer) and `i_ins` (stb_insert), `data_prot: 3'b000` in the
    `slot_install` pattern.  Then two floating-input bugs the first-ever
    sim run exposed: `i_lu.sb_live_i` tied `'1` (same class as the
    `vv_lu_tomb` fix — `sb_dead=~sb_live_i` was tombstoning every slot →
    `LU_MIS_EX_PUBLISH`) and `i_fwd.cmt_pend2_{valid,entry}_i` tied off
    (`'0`/`'0` — the bench models a single pend stage).  Result:
    `HYP8_MEMORY_PASS checked=176` on both `lf_memory` and
    `vf_core_memory`.
12. **flist extras ordering** (fixed 2026-12-20): Verilator requires a
    package to be *declared earlier in argv* than files importing it.
    `core/neg/mut_*.sv` and the `ctrl_rom` APU helpers `import
    g6lc_core_pkg`/`g6lc_axi_pkg` → they must come **after**
    `Flist.g6lc_hyp8` (`late_extras`); storamic package files must come
    **before** the stor flists (`extras`).  The old generator prepended
    everything → `vf_ctrl_csr`/`vf_ctrl_issue` PKGNODECL.  `vf_ctrl_csr`
    now PASS; `vf_ctrl_issue` same fix applied (unverified — tier-1).

### Unified-runner registry notes (2026-12-20)

- `vf_ctrl_pmp_write`, `vf_stor_route`, `lf_mshr`, `lf_pmp_write` are
  `kind=skip`/`known_status=TB-STALE` — missing repo files
  (`g6lc_hyp8_pmp_bank_{reference,candidate}.sv`,
  `route-axi-types.svh`, `g6lc_l2_mshr_reference.sv`); excluded from
  default runs, `--include-known-issues` re-enables them as SKIP-TB.
- `vv_pf_hint` = `EXPECTED-OFF`; `vv_{net_native_regs,pcie_coding,
  usb_usb2_pkt_loopback}` = `PROD-IDENTICAL`; `bb_skip_hdmi_*` =
  `NO-HYP-TREE`; `bb_ai_island_s1`'s `gemm_concurrent` =
  `TOOLCHAIN-LIMIT` (Verilator 5.008 coroutine codegen).
- `--sync` uses an rsync filter chain (include hyp trees + `verif/` +
  `vendor/` + `common/` + `core/include/` + `corev_apu/` minus
  `corev_apu/apu/` + `verif/tb/apu/` prunes; `--delete-delay`).  On
  hosts without rsync it falls back to a tar stream (~75–85 s for the
  ~20k-file subset).  Remote repo: `/opt/testharness/runs/
  hyp8-reg-r132-01/repo`.

### RTL fixes (hyp8 tree — each re-verified)

- **`g6lc_l2_top.sv`** (`hyp_redesign_corev_apu_8fo4/.../l2_cache/`): the
  `vv_l2_hitprot` `S1_INIT_DATA k=2` alias — fixed in the `7dd204488`
  `gen_fill_alloc_meta`/`fill_buf_d`/`victim_way` cone; `vv_l2_hitprot`
  PASS, `run-l2-leaf` clean, `sv-timing` worst_path_fo4 = **33.918**
  (A/B-identical vs HEAD), slang L2-top elaboration clean.
- **`g6lc_zicclsm.sv`** (`hyp_redesign_core_8fo4/core/`): `p_ctrl_out`
  missing `if (flush_i) ctrl_o.valid = 1'b0;` after the FO4 split →
  `ZICCLSM_FLUSH_CONTROL_LEAK`; fixed → PASS + mutants killed, FO4 `27.02`.

### Production A/B discrimination

`vv_prod_{net_native_regs,pcie_coding,usb_usb2_pkt_loopback}` rerun the same
TBs against **production** `corev_apu/` (synced via
`hyp8-reg-sync-prod.py`): all three FAIL identically → the hyp8 failures are
not hyp8-introduced regressions (Verilator-port or pre-existing upstream
issues; those benches are iverilog-CI-only today).
