# Hyp (8fo4) remote build & test guide

This directory holds the **timing-reworked ("8fo4") redesign sources** that the
Hyp8 Verilator testharness builds compile into simulation models. This README is
the map for turning an RTL edit in `hyp_redesign_*` into a running, qualified
remote model — the build variants, the optimization stack, the test runners, and
the test-driven loop. For snapshot-specific workflows (`save`/`resume`/
`snap-to-media`/`media-restore`) see `verif/regress/remote/hyp8/SNAPSHOTS.md`.

## 1. What lives here

| Directory | Contents | Built into |
| --- | --- | --- |
| `hyp_redesign_core_8fo4/` | the core pipeline (`core/g6lc_core.sv`, `core/store_buffer.sv`, `core/cache_subsystem/`, …) | every hyp8 target |
| `hyp_redesign_corev_apu_8fo4/` | cluster + caches + SoC (`corev_apu/src/g6lc_cluster.sv`, `l2_cache/`, `storamic/`, …) | every hyp8 target |
| `hyp_redesign_storamic_8fo4/` | Storamic media/checkpoint IP | `HYP8_STORAMIC_*` builds |
| `hyp_core_ws/` | earlier core workspace | reference |

The remote flists pull these trees in by absolute repo-relative path:

- `verif/regress/remote/hyp8/Flist.hyp8_sim` — scalar flist; `+incdir+` and
  `${CVA6_REPO_DIR}/build-platform/workspace/hyp/hyp_redesign_*/…` sources.
- `build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/Flist.g6lc_hyp8` —
  the core's own flist (closed over by `build_closure.py`).
- `verif/regress/remote/hyp8/Flist.hyp8_mc_sim` — added on top when the target
  is an `*_mc*` variant (sets `FLIST_MC`).

`build_closure.py` expands `${HYP_CORE_DIR}` → `hyp_redesign_core_8fo4` and
`${CVA6_REPO_DIR}` → repo root, then copies **every** flist source + `+incdir`
file + `EXTRA_FILES`/`EXTRA_GLOBS` into a self-contained snapshot. Anything not
in the closure does not reach the remote build.

## 2. Remote topology

- Host: `ovh_calltorch` (`TH_REMOTE_HOST`), work root `/opt/testharness`
  (`TH_REMOTE_ROOT`). Override with env if it moves.
- Transport: `verif/regress/remote/testharness_proxy.py` — `py` (push scripts +
  data, run a python runner remotely), `shell`, `sync`, `build`, etc. A
  persistent SSH ControlMaster is opened per invocation; the ssh key is unlocked
  into the agent once.
- Run dir per job: `/opt/testharness/runs/<tag>/`
  - `scripts/` — pushed runner(s)
  - `data/<closure-name>/` — the rsynced closure (`manifest.json` pins every
    file + sha256)
  - `output/` — `source/` (staged tree), `model/` (Verilator Mdir +
    `Variane_testharness`), `*.log`, `results.json`, `command-build.json`,
    `build-harness.log`, `runner.out`
- Toolchains: `/opt/testharness/toolchains/`
  - `verilator-v5.008-g6lc-*` — the g6lc fork family (see §5)
  - `xpack-riscv-none-elf-gcc-14.2.0-3` — RISC-V guest compiler (`RISCV`)
  - `gcc-16.2.0-znver4` — host C++ compiler for the model (`HYP8_BUILD_TOOLCHAIN`)
  - `spike` — ISS (`SPIKE_INSTALL_DIR`)

## 3. Build variants (`HYP8_BUILD_TARGET` / `SOFT_LADDER_BUILD_TARGET`)

| Target | Shape | Notes |
| --- | --- | --- |
| `g6lc64_hyp8` | scalar, 1 core | baseline; needs `HYP8_BUILD_SNAPSHOT=1` for savable |
| `g6lc64_hyp8_smt2` | 1 core × 2 SMT | `-DG6LC_HYP8_SMT2` lint profile |
| `g6lc64_hyp8_l3` / `_deep` / `_mmu_staged` / `_iqsteer2` / `_arb1` / `_aes3` / `_netboot` | scalar feature variants | see harness `case` |
| `g6lc64_hyp8_mc` | **4 cores × 2 SMT = 8 harts** | `FLIST_MC` → MC defaults (below) |
| `g6lc64_hyp8_mc_arb1` / `_mc_grpslow` / `_mc_sleep` | MC variants | `_sleep` auto-enables sink clock-skip |

Setting any `*_mc*` target flips on `FLIST_MC`, which changes several defaults
(§4). The MC model is large — verilate alone is tens of minutes and the C++
compile is ~1 h at `-j6`; budget `HYP8_BUILD_TIMEOUT` accordingly (21600 s is
proven for non-PGO, 28800 s for PGO).

## 4. The optimization stack (what "all optimizations" means)

Layers, outermost first. All are **performance-only transforms of the
generated Verilator C++** — none touch RTL, firmware, or checkpoint semantics,
so a correctness verdict is valid regardless of flags. Enable them for speed
and production parity; disable for a minimal-variable first-pass debug.

| Layer | Env | Default | Effect |
| --- | --- | --- | --- |
| Verilator fork | `HYP8_VERILATOR_FLAVOUR=g6lc` | `g6lc` | fork carries split_var, unroll-before-split, clock-skip, DFG peepholes |
| Split-loops / unroll | `HYP8_BUILD_SPLIT_VLT` | **1 for g6lc** | `verilator-split-loops.vlt` → unroll-before-split; emits `--unroll-count/--unroll-stmts` |
| Native tuning | `HYP8_BUILD_TUNING=auto\|off\|packed-tiled\|lua` | `auto`→`lua`+`hyp8_mc_sentinel.lua` on MC | `g6lc_hyp8_tuning.py` generates `hyp8-packed-tiled/rules.mk`; Lua plugin picks flags + bit-exact SIMD/algebraic lowerings |
| Lua plugin | `HYP8_BUILD_TUNING_PLUGIN=<name>.lua` | `hyp8_mc_sentinel.lua` on MC | policies in `verif/regress/remote/hyp8/policies/`; auto-set for MC |
| Sentinel DFG | `HYP8_BUILD_SENTINEL=0\|1` | **1 on MC** | `--dumpi-sentinel 1` observer JSON feeding Lua evidence probes |
| Rename-carry split | `HYP8_BUILD_RENAME_CARRY=0\|1` | **1 on MC** | `policies/hyp8_mc_rename_carry.vlt` split_var on the rename-read carry lane |
| Clock-skip | `HYP8_BUILD_CLOCK_SKIP=auto\|sink\|causal\|off` | `auto` | eval-scheduling domain deferral; `sink` needs the `clkskip` fork |
| Snapshot | `HYP8_BUILD_SNAPSHOT=0\|1` | **1 on MC** | `--savable -DG6LC_SIM_SNAPSHOT` (Verilator live snapshot) |
| Sim-PGO | `HYP8_BUILD_PGO=0\|1` | **1, enforced** | instrumented build → `ooo_fp_ooo.S` training → `-fprofile-use` rebuild |
| PGO stage | `HYP8_BUILD_PGO_STAGE=full\|verilate\|instrumented\|use` | `full` | staged PGO for incremental/resume builds |
| PGO train | `HYP8_BUILD_PGO_TRAIN`, `HYP8_BUILD_PGO_CYCLES` | `ooo_fp_ooo.S`, 2 Mcyc | training workloads (bounded — never the ckpt suite) |
| Host C++ opt | — | `-O2` fast / `-O1` slow, `-march=native`, `-DVL_SIMD_PREFER_512` | fixed by harness |
| Compile jobs | `HYP8_BUILD_JOBS`, `HYP8_VERILATOR_THREADS` | 2 / 2 | `-j` and Verilator `--threads` (partition granularity) |

`HYP8_BUILD_PGO=0` is **refused** unless `HYP8_BUILD_ALLOW_NOPGO=1` — that is
the deliberate opt-out for minimal-variable debug builds.

### Recommended flag sets

- **First-pass correctness / minimal variables** (what ckpt-01/02/03 used):
  `TUNING=off SENTINEL=0 PGO=0 ALLOW_NOPGO=1 CLOCK_SKIP=off`.
- **All optimizations / production parity** (ckpt-04 debug build):
  `TUNING=lua TUNING_PLUGIN=hyp8_mc_sentinel.lua SENTINEL=1 PGO=1
  CLOCK_SKIP=sink RENAME_CARRY=1 SNAPSHOT=1`. Loop unrolling, split_var,
  clock-skip and the DFG peepholes all come along automatically on `g6lc`.

## 5. Verilator toolchain & runtime

`HYP8_VERILATOR_DIR` selects the fork prefix; `VLT_HOME`/`VERILATOR_INSTALL_DIR`
are derived from it. With `VERILATOR_FLAVOUR=g6lc` the harness prefers a
compiler-PGO `*-pgo` prefix **unless** `VLT_HOME` is pinned to a specific g6lc
prefix.

| Prefix | `-fclock-skip-sink` | `fdfg-peephole` | `split_var` | `unroll` | compiler-PGO'd |
| --- | --- | --- | --- | --- | --- |
| `verilator-v5.008-g6lc-clkskip` | **yes** | yes | yes | yes | no |
| `verilator-v5.008-g6lc-*-pgo` | **no** | yes | yes | yes | yes |
| `verilator-v5.008-g6lc` | no | yes | yes | yes | no |
| `verilator-v5.008` (pinned) | no | no | no | no | no |

**`CLOCK_SKIP=sink` requires the `clkskip` prefix** — it is the only build with
the flag. Pin it via `HYP8_VERILATOR_DIR=…-clkskip` when sink is wanted; the
slower (non-PGO) verilation is a one-time cost versus multi-hour sims.

**Runtime.** `HYP8_RUNTIME_DIR`/`HYP8_RUNTIME_DIGEST` pin `VERILATOR_ROOT`
(headers the generated C++ compiles against). Two sanctioned choices:

- **Fork-native runtime** (preferred, documented in `SNAPSHOTS.md`): point at the
  same fork's `runtime/`. For clkskip:
  `HYP8_RUNTIME_DIR=/opt/testharness/toolchains/verilator-v5.008-g6lc-clkskip/runtime`
  `HYP8_RUNTIME_DIGEST=1248bcd5fbaec2640ef0ef0422a54d948618bb154c0f16a881b78b09b47786a4`.
  The fork runtime already carries the CONSTHI zero-fill fix and matches the
  generating `verilator_bin`.
- **Private runtime** `…/runs/review-private-runtime-20260915/runtime`
  (stock 5.008 + CONSTHI patch, digest `dfbc2c4a…`) — **was purged by run
  retention**; recreate with `verif/regress/remote/rebuild_private_runtime.py`
  if exact ckpt-03 parity is ever needed. It only matters for >64-bit constants.

## 6. Canonical build invocation

`build_closure.py` snapshots the live tree (re-run after **every** source edit —
it does not track changes). `testharness_proxy.py py` stages closure + script and
runs `run_hyp8_integration.py`, which lints then builds.

```bash
export MSYS_NO_PATHCONV=1   # Windows Git Bash only
r=verif/regress/remote
v=/opt/testharness/toolchains/verilator-v5.008-g6lc-clkskip

# 1. fresh closure (replaces the destination)
python "$r/hyp8/build_closure.py" .devin-tmp/<closure-name> --mc

# 2. build (synchronous; ~2-3 h for MC+PGO)
python "$r/testharness_proxy.py" py "$r/run_hyp8_integration.py" \
  --tag <build-tag> --data .devin-tmp/<closure-name> \
  --env HYP8_VERILATOR_DIR="$v" \
  --env HYP8_RUNTIME_DIR="$v/runtime" \
  --env HYP8_RUNTIME_DIGEST=1248bcd5fbaec2640ef0ef0422a54d948618bb154c0f16a881b78b09b47786a4 \
  --env HYP8_BUILD_TOOLCHAIN=/opt/testharness/toolchains/gcc-16.2.0-znver4 \
  --env HYP8_BUILD_TARGET=g6lc64_hyp8_mc \
  --env HYP8_STORAMIC_CKPT=1 --env HYP8_STORAMIC_MEDIA=1 --env HYP8_STORAMIC_MODEL=1 \
  --env HYP8_BUILD_TUNING=lua --env HYP8_BUILD_TUNING_PLUGIN=hyp8_mc_sentinel.lua \
  --env HYP8_BUILD_SENTINEL=1 --env HYP8_BUILD_PGO=1 --env HYP8_BUILD_CLOCK_SKIP=sink \
  --env HYP8_BUILD_RENAME_CARRY=1 --env HYP8_BUILD_SNAPSHOT=1 \
  --env HYP8_BUILD_JOBS=6 --env HYP8_VERILATOR_THREADS=2 \
  --env HYP8_VERILATOR_FLAVOUR=g6lc \
  --env HYP8_BUILD_TIMEOUT=28800 --env HYP8_ALLOW_OVERLAP=1
```

For jobs longer than ~1 h, launch **detached** (`setsid nohup … > runner.out`)
so an SSH drop cannot kill the build — replicate `testharness_proxy.py`'s `py`
staging but wrap the final `python3 __th_py_runner__.py` in `setsid nohup`
(see `.devin-tmp/launch_ckpt04_build.py` for a working template).

**Verify the build actually applied the optimizations** — do not trust the env
alone. Check `output/results.json` → `build.nativeTuning`, `build.simPgoProfiles`
(>0 = profiles generated), `build.simPgoApplied`, `build.simPgoStage`; and
`output/model/build.log` → `native_tuning=`, `clock_skip=`, `sentinel=`,
`pgo=`. `command-build.json` records the exact env.

## 7. Test runners

All run against a built model via `HYP8_INT_TAG` (the build tag) or an explicit
model path. Push with `testharness_proxy.py py --data <closure>` so firmware
sources resolve.

| Runner | Purpose | Key env |
| --- | --- | --- |
| `run_hyp8_storamic_ckpt.py` | 12-case Storamic checkpoint suite | `HYP8_INT_TAG`, `HYP8_CKPT_TESTS` (omit for full matrix — do **not** pass `all`), `HYP8_CKPT_SRC`, `HYP8_MAX_CYCLES` (12 M for MC), `HYP8_NEG_CYCLES` (600 k provider-negs), `HYP8_PLUSARGS`, `HYP8_STORAMIC_CKPT` |
| `hyp8_snapshot.py` | `save`/`resume`/`status`/`send`/`snap-to-media`/`media-restore` | `--model`, `--firmware`, `--marker`, `--cap`, `--require-skip-boot` |
| `check_snapshot.py` | post-cut RVFI/exit-cycle compare | `HYP8_MODEL`, `HYP8_ELF` |
| `check_media.py` | media.hex portability check | `MEDIA_WRITER`, `MEDIA_READER` |
| soak (`Variane_testharness` + big `+max-cycles`) | long OpenWrt/boot soak | launched directly |

Shard a suite by giving each runner a disjoint `HYP8_CKPT_TESTS` subset and its
own `--tag`; each writes `output/<case>.log` + `storamic-ckpt-results.json`.
MC ckpt cases need `timeout≈43200` (12 h) each — the earlier 4 h cap killed
`flow` mid-RESTORE.

## 8. Test-driven loop

1. **Edit RTL** under `hyp_redesign_*/`.
2. **Rebuild closure** (fresh — it snapshots the live tree):
   `python verif/regress/remote/hyp8/build_closure.py .devin-tmp/<c> --mc`.
3. **Build** the target (detached for MC): canonical command in §6.
4. **Run the narrowest test first** — a single ckpt case or `check_snapshot.py`
   — before the full suite. Grep the `.log` for `[ckptdbg]`, `STORAMIC_CKPT_STATE`,
   `mc_verdict`, `program exit code`, `prog_exit`.
5. **For a suspected restore/resync bug**, add sim-only probes under
   `` `ifdef VERILATOR `` + `pragma translate_off` (Verilator ignores
   `translate_off`; `SYNTHESIS` is not defined) — e.g. a `$display` watch on a
   DRAM window in `g6lc_storamic_sim_mem.sv`, or a raw `MEM[]` dump in
   `hyp8_tb.cpp` before the exit-code block. Keep probes always-on for a
   dedicated debug build; gate by `$test$plusargs` + allowlist entry in
   `hyp8_tb.cpp` if the build is shared.
6. **Iterate**: fix → rebuild closure → rebuild model → rerun.

Determinism tip: a first-pass qualification wants the minimal-variable flag set
(§4); once correctness is established, re-qualify on the all-optimizations build
for production parity *and* throughput.

## 9. The trace database & the deviation→root-cause loop

The remote host keeps a **central normalized evidence store** for every run it
ever executes: `hyp8-trace.sqlite` under `/opt/testharness/tracedb/` (~1.7 GB
and growing). It is the difference between "grep a log" and "query a corpus" —
it turns GBs of per-run `[cycprog]`/`[uart]`/`[ptw-err]`/assert/hang records into
joinable, bucketed, symbolized facts so a deviation from expectation can be
isolated, root-caused, and re-verified as *gone* rather than merely *different*.

### 9.1 Ingest — logs → normalized tables

`verif/regress/remote/hyp8/tracedb/` holds the pipeline:

- **`ingest.py`** — the parser/indexer. `discover()` walks
  `/opt/testharness/runs/<tag>/output/` and, for each model log, also reads
  `storamic-ckpt-results.json` so every ckpt case lands with its runner verdict
  (`ckpt_pass`, `ckpt_why`, `ckpt_state`, `prog_exit`, `modelSha256`, `intTag`)
  as queryable metadata — not just a PASS/FAIL string. It regex-parses stamped
  lines (`RE_STAMP`, `RE_KV`, `RE_RVFI_*`) into categorical columns and keeps
  **RVFI instruction context** (a window of retired insns) around *anchored*
  events: every assert/hang/verdict plus the first/last of each error type.
- **`autoingest`** — a remote loop (`/opt/testharness/tracedb/autoingest.sh`,
  `autoingest.log`) that re-runs `ingest.py` continuously, so newly finished
  runs appear in the DB without manual steps. `ingest.py` is idempotent — it
  skips runs whose `(log_bytes, log_mtime)` are unchanged.
- **`tq.sh`** — the query wrapper. Pushes `query.py` (content-addressed) and
  runs a report remotely, DB staying next to the logs it indexes:
  `tq.sh runs`, `tq.sh classes -r <tag>`, `tq.sh --ingest <tag>`.

Tables (`SCHEMA` in `ingest.py`): `run` (one row/run: tag, test, kind, verdict,
last_cycle, cores, harts, log_bytes), `etype` (error-type taxonomy), `event`
(cycle-exact classified events), `event_analysis` (the second-pass evidence
bucket per event), `census` (per-hart retire/IPC snapshots), `uart` (reassembled
boot text), `rvfi` (anchored instruction context), `pc_sample` (sampled PCs),
`kv`, `thread` (per-core/hart retire/IPC/gap/wfi), `symbol` (ELF symbols for
witness boots). Views `v_event`/`v_event_ex` join event→etype→analysis so a
single SELECT carries origin + rfix + bucket + evidence.

### 9.2 The taxonomy — `ETYPES` (error type → origin → fix)

Every observed `etype` is matched by **longest prefix** against `ETYPES`, which
records three things per class:

- **`origin`** — *where in the machine the fault lives*:
  `wrong-path` (a request went somewhere it shouldn't), `stale-context`
  (right path, wrong stale context — e.g. MPRV/satp aliasing),
  `architectural?` (may be a real spec behaviour like demand paging),
  `liveness` (a hart stopped retiring), `idle` (WFI/halted — **not** an error),
  `model-assert` (an RTL `$error`/`$fatal`), `checkpoint` (Storamic
  state/error/preload records), `diagnostic`, `trace`, `progress`, `verdict`,
  `unknown`.
- **`rfix`** — the fix-tracking entry (e.g. `RFIX-131a-02`) that already
  resolved this class, so a recurrence is instantly recognizable as a
  *regression* vs a *new* bug.
- **`descr`** — a one-line human description of the mechanism.

Concrete classes worth knowing: `axi.r.va-alias`/`ptw.*.phys-alias` (stale
context), `axi.r.hole`/`ptw.*.null`/`*.noncanonical` (wrong path), `hang`
(commit-gap over `+hang_dump`), `idle.wfi`/`idle.halted` (benign sleeps),
`stall.l2/l3/coh/xbar/dcache` (per-unit liveness), `assert`, `verdict`, and the
`storamic.ckpt.*`/`storamic.preload` checkpoint classes.

### 9.3 Deviation triage — `event_analysis` buckets

`analyze_run_events()` runs a **second pass** over each ingested run and stamps
every event with an `evidence` bucket. This is the core "deviation from
expectation" filter — it separates a real bug from observer noise *before* a
human reads a single instruction:

| bucket | meaning | examples |
| --- | --- | --- |
| `primary-candidate` | real, actionable fault | `model-assert`, `hang-persistent`/`-candidate`/`-unresolved`, `diagnostic-nonplain` |
| `context-noise` | real signal but expected/resolved | `hang-resolved` (run later reached shell/pass), `age-stall`, `live-stall`, `addressed-bus-error`, `boot-baseline`, `tlb-trace` |
| `observer-artifact` | measurement artifact, not a bug | `hang-sample` (periodic observer caught a transient gap), `terminal-state`, `diagnostic-plain`/`truncated`, `harness-untagged` |
| `benign` | not an error at all | `idle.wfi`, `idle.halted` |
| `progress` / `verdict` / `unknown` | bookkeeping | `progress.cycprog`, `verdict`, anything unmatched |

The hang logic is the subtle part: it groups commit-gap events into a
**series** per `(core,hart,etype,pc)`, then uses the per-hart `census` retire
counts to decide whether the hart *kept retiring after* the gap
(`retired_after`) — a gap that resolves is `context-noise`, one that persists
past `max_ack≥100000` is `primary-candidate hang-persistent`. Hart numbers and
cycles are **core-local**, so a sibling core's progress never resolves another
hart's wedge (`census_by_hart` is keyed `(core,hart)`).

### 9.4 Querying — the report surface

`query.py` (run remotely via `tq.sh`, or `python3 query.py --db … <report>`)
exposes the deviation→root-cause ladder:

| report | answers |
| --- | --- |
| `runs` | one line per ingested run: rev, tag, test, kind, **verdict**, last_cycle, cores/harts, event+assert counts, log size |
| `classes -r TAG` | error types × selected runs (count per run, origin, rfix) — *what deviated, where, is it known* |
| `origins -r TAG` | events grouped by origin bucket |
| `buckets -r TAG` | `event_analysis` counts by bucket+evidence — *signal vs noise* |
| `primary -r TAG` | only `primary-candidate` events, with evidence/series stats — *the real suspects* |
| `top -r TAG -e PFX` | most frequent addr/PC of an error type (+symbol) — *where* |
| `around -r TAG -e PFX -n K` | the K retired instructions before the first K events, symbolized — *what the hart was doing* |
| `asserts` | every model assertion with its last-K-instruction RVFI context |
| `hangs -r TAG` | commit-gap dumps grouped by head instruction, with LSU/L1/dtlb state |
| `threads -r TAG` | per core/hart: retired, IPC, max_gap, wfi, event count |
| `timeline -r TAG -b N` | events per N-cycle bucket + IPC + mem_viol + last UART line — *when* |
| `uart -r TAG` | boot phases (cycle, kernel time, text) |
| `profile -r TAG -b N` | sampled-PC regions × privilege over time |
| `diff A B` | error types of two runs over their **common cycles** — *did the fix remove the class* |
| `sql "SELECT …"` | arbitrary SQL (`-f file.sql`) |

### 9.5 The methodology — deviation → root cause → fix → verify

This is the loop the whole `verif/` + `devtools/` tree is organized around:

1. **Ingest (automatic).** Every run that finishes on the host is normalized
   into the DB by `autoingest`. Nothing is lost to a rotated log.
2. **Deviation.** Compare *expected* vs *observed* at the verdict layer —
   `prog_exit`/`ckpt_pass`/`ckpt_why`/`verdict` in `run`/`kv` meta vs the case
   contract — then widen with `classes`/`origins`/`buckets`/`primary` to see
   *which* error classes fired and whether they are `primary-candidate` (real)
   or `observer-artifact`/`context-noise` (ignore).
3. **Root cause.** Drill from population to instruction:
   `top`/`around`/`asserts`/`hangs`/`threads`/`timeline` narrow the failing
   `(core,hart,pc,addr)`; `around`/`asserts` hand you the exact retired
   instruction window; `hangs` gives the commit-gap head + LSU/L1 state;
   `threads` shows whether one hart or the whole core wedged. For
   cache/coherence suspects, cross-check the per-unit `stall.*` classes and
   the `census` retire series. Then confirm in RTL — the DB tells you *what*
   deviated and *where*; the always-on sim probes (§8 step 5) and RTL reads tell
   you *why*.
4. **Fix.** Edit under `hyp_redesign_*/`, rebuild closure → model → rerun the
   **narrowest** reproducer first.
5. **Verify the class is gone.** Re-ingest the new run (`tq.sh --ingest <tag>`
   or wait for autoingest) and `diff <old> <new>` over common cycles — the
   target `etype` count must drop to zero while unrelated classes are
   unchanged. A green single test is necessary but not sufficient; the DB
   `diff` is the *evidence* the fix removed the mechanism, not just the
   symptom.

**Worked example (the ckpt data-restore bug):** `flow` + `oracle-expect-b`
returned `prog_exit=16`/`FAIL_DATA_RESTORED` — `cdata[]` read pattern `B` after
`R_RESTORE`. In the DB this surfaces as a checkpoint-class deviation on the MC
tag only (scalar passed → config-dependent, not test-dependent). RTL tracing
(store_buffer `stb_drain` has no resync input; `HPDCACHE_WT` L1 keeps clean
lines valid under `CMO_FLUSH_ALL` because `DcacheInvalidateOnFlush=0`) pinned
the mechanism; the fix (`InvalidateOnFlush=1` → `CMO_FLUSH_INVAL_ALL`) is
verified by re-running the two cases and confirming `prog_exit` flips —
exactly steps 2→5 above.

### 9.6 The wider `verif/devtools/` methodology map

The tracedb loop is one instance of a general pattern repeated across
`verif/devtools/`:

- **`harness/`** — *drive the remote host*: `remote_capture.py` (one-command
  ssh-master harness driver), `awscan_v4.py` (autonomous witness-verdict
  scanner — reconstructs UART from `[uart]` chars, discriminates real
  tohost successes from `(tohost=0)` timeout artifacts), `wide-sql.remote.sh`
  (the canonical testdb SQL pack), `build_launch_*.py`/`relaunch_*.py` (the
  standard build+launch idiom with correct plusargs), `upload_chunks.sh`
  (chunked base64 upload that survives Windows-ssh quoting limits).
- **`analysis/`** — *mine logs/metrics at scale*: `analyze_flowtrace2_test.py`
  (multi-GB trace mining via cheap prefilters), `analyze_initcall_cycles*.py`
  (boot-cost attribution), `analyze_hitratios.py`/`analyze_stall_census_*`
  (testdb counter extraction), `query_trap_symbols.py` (PC→symbol).
- **`ops/`** — *one-off ops + SQL research*: `sql_*_novel.py`,
  `deep_sql_research.py`, `eval_tracedb.py` (richest testdb joins),
  `kallsyms.py` (vmlinux→elf symbol reconstruction for stripped witness
  kernels), `run_sentinel_ab.py` (A/B validation pattern).
- **`core-debug/`** — *pipeline/memory debug*: `setup_l2svc.sh` (reference
  harness-side bench assembly), `q_l2l3_hitrate.py` (perf-counter→DB),
  `run_l1line_coh.sh` (coherence validation), the `relaunch_hitmaxl2es_*`
  validation-matrix idiom.
- **`net-witness/`, `boot-linux/`, `usbpcie-witness/`, `formal/`** — the same
  loop specialized per domain (OpenWrt/net witnesses, Linux boot witnesses,
  USB/PCIe, formal covers).

The common spine: **a normalized evidence store (sqlite) + a taxonomy that maps
each observation to (origin, known-fix) + a bucketed second pass that separates
signal from observer noise + symbolized instruction context + an A/B `diff`
that proves a fix removed a class.** Build/test *produces* runs; tracedb
*remembers* them; the reports *explain* them.

### 9.7 Other stores & when to use which

- **`hyp8-trace.sqlite`** (tracedb) — *correctness/liveness* evidence across
  all runs. First stop for "what deviated and is it a real bug."
- **`witness_db.sqlite`** (`/tmp/` on host) — *OpenWrt/net witness verdicts*;
  ingest must discriminate `(tohost=0)` timeout artifacts from genuine passes
  (see `verif/net/README.md`).
- **hotpath DB** (`g6lc_hotpath_ingest.py` + `g6lc_sentinel_execution.py`) —
  *performance* hotpath ranking: joins sentinel-DFG snapshots + `perf`
  instruction-pointer samples into function-level weight tables. Use for
  "which function is hot," **not** for correctness verdicts.

Practical query entry points: `bash verif/regress/remote/hyp8/tracedb/tq.sh
<report> [opts]` from the repo root; or push `query.py` once and call
`python3 /opt/testharness/tracedb/query.py --db
/opt/testharness/tracedb/hyp8-trace.sqlite <report>` via
`testharness_proxy.py shell`. For ad-hoc SQL, `tq.sh sql -f <file>` or the
`sql` report with an inline `SELECT`.

## 10. Pitfalls & gotchas

- **Overlap guard**: `run_hyp8_integration.py` refuses to build while any
  `Variane_testharness`/`soft-ladder` process runs → status
  `build_blocked_by_overlap` after lint only. Pass `HYP8_ALLOW_OVERLAP=1` for a
  deliberate concurrent build (the sanctioned opt-in).
- **Private runtime purged**: `review-private-runtime-20260915` lived under
  `runs/` and was deleted by retention. Use the fork-native runtime (§5) or
  rebuild it. A missing `verilated_funcs.h` fails fast at the digest assert.
- **PGO is enforced**: `HYP8_BUILD_PGO=0` needs `HYP8_BUILD_ALLOW_NOPGO=1`.
  `PGO_STAGE=full` does instrumented→train→`-fprofile-use` in one harness call;
  `simPgoProfiles==0` in `results.json` means PGO did not actually apply.
- **Detached or die**: `testharness_proxy.py py` blocks for the whole job;
  anything >~1 h must be `setsid nohup` or it dies with the SSH session.
- **Closure staleness**: the closure is a point-in-time copy. Any RTL/script
  edit after `build_closure.py` is invisible until you rebuild it.
- **Host contention**: `ovh_calltorch` is shared and frequently saturated
  (load ≈ nproc). Check `uptime` before launching; sims run ~200–400 cyc/s each
  under load. MC ckpt cases are ~5–10 M cycles → hours, not minutes.
- **`HYP8_CKPT_TESTS`**: omit entirely for the full 12-case matrix; an unknown
  name trips the runner's `missing` assert.
- **Kill a suite shard cleanly**: kill the `run_hyp8_storamic_ckpt.py` runner
  (stops next-case launches) *and* its `Variane_testharness` child, or the shard
  respawns the next case.
- **Licensing**: edits under `hyp_redesign_*/` are tier-R RTL
  (`CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial`) — run the §0.4 licensing pass;
  keep sim-only probes under `translate_off`/`VERILATOR` guards.

## 11. Quick reference — env vars

Build (`run_hyp8_integration.py` → `hyp8-build-harness.sh`):
`HYP8_BUILD_TARGET`, `HYP8_BUILD_TOOLCHAIN`, `HYP8_BUILD_JOBS`,
`HYP8_VERILATOR_THREADS`, `HYP8_VERILATOR_FLAVOUR`, `HYP8_VERILATOR_DIR`,
`HYP8_RUNTIME_DIR`, `HYP8_RUNTIME_DIGEST`, `HYP8_BUILD_TIMEOUT`,
`HYP8_ALLOW_OVERLAP`, `HYP8_RESUME_TAG`, `HYP8_LINT_MC`, `HYP8_LINT_TIMEOUT`,
`HYP8_STORAMIC_CKPT/MEDIA/MODEL/CKPT_WORDS/CKPT_NO_BOOT_CLEAR`,
`HYP8_BUILD_SNAPSHOT`, `HYP8_BUILD_TUNING`, `HYP8_BUILD_TUNING_PLUGIN`,
`HYP8_BUILD_SENTINEL`, `HYP8_BUILD_PGO`, `HYP8_BUILD_ALLOW_NOPGO`,
`HYP8_BUILD_PGO_STAGE`, `HYP8_BUILD_PGO_TRAIN`, `HYP8_BUILD_PGO_CYCLES`,
`HYP8_BUILD_CLOCK_SKIP`, `HYP8_BUILD_RENAME_CARRY`, `HYP8_BUILD_SPLIT_VLT`,
`HYP8_BUILD_OPT`, `HYP8_BUILD_NO_ASSERT`, `HYP8_BUILD_HIER_TRACE`,
`HYP8_BUILD_VERILATE_ONLY`, `HYP8_NET_*` (net test defines).

Test (`run_hyp8_storamic_ckpt.py`): `HYP8_INT_TAG`, `HYP8_CKPT_TESTS`,
`HYP8_CKPT_SRC`, `HYP8_MAX_CYCLES`, `HYP8_NEG_CYCLES`, `HYP8_PLUSARGS`,
`HYP8_STORAMIC_CKPT`.

Proxy/runner plumbing: `TH_REMOTE_HOST`, `TH_REMOTE_ROOT`, `TH_DATA_DIR`,
`TH_OUT_DIR`, `TH_PROXY_TAG`, `TH_PROXY_THREADS`, `--data`, `--env`, `--tag`,
`--pull`, `--threads`.
