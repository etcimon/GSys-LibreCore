# GSys LibreCore Hyp8 APU and display development

This tree owns its RTL, packages, generators, shader sources, models and
verification. Do not refresh it with the repository-root staging tool.
The local `tools/stage_hyp8_apu.py --check` is read-only; `--inventory`
also checks for missing filenames against the original Git index. Content
divergence is intentional. The imported guide below describes the original
toolchain, **not** the entry points or qualification status of Hyp8.

Run from `hyp_redesign_corev_apu_8fo4/` in an isolated test workspace:

```sh
bash verif/run-hyp8-apu.sh check
G6LC_COVERAGE=standard bash verif/run-hyp8-apu.sh ci
bash verif/run-hyp8-apu.sh lint scalar  # or smt2, mc
bash verif/run-hyp8-apu.sh cfg
bash verif/run-hyp8-apu.sh dp
bash verif/run-hyp8-apu.sh ports
bash verif/run-hyp8-apu.sh rast-lint 8 4
bash verif/run-hyp8-apu.sh fps 8 4
bash verif/run-hyp8-apu.sh fps 8 8
bash verif/run-hyp8-apu.sh scale
bash verif/run-hyp8-apu.sh model --preset max --res 2560x1080
```

`ci` defaults to quick (source, opcode and model checks); standard adds
configuration, arbitration, DP and 4:2 raster lint. Full also runs the
subsystem benches, shader oracle, legacy raster and two 8-pipe topologies.
The runner uses `verif/.build` unless `APU_BUILD_CACHE` selects another
absolute build directory. Keep separate output directories for concurrent
builds of the same topology.

The runner sets `CVA6_REPO_DIR` to the **APU workspace** for leaf file
lists. The full SoC and overlay lists instead use the repository root
and explicitly name Hyp paths. The standalone enabled lint fixture uses
`HYP_CORE_DIR` and `HYP_APU_DIR`. Only the top-level Venus lists select
the live engines; the other file lists preserve independent unit and
experimental designs, not additional advertised Vulkan capabilities.
The full `Flist.hyp8_sim_venus_dp` selects the APU, Venus and DP branches;
the overlay leaves macro selection to its parent.
See `fpnew/README.md` before changing arithmetic dependencies.

Use `rast` for legacy defaults, `shwave` for the checked-in `.hex`/`.exp`
shader pairs, and `apmem`, `apmem-cluster`, `xfer`, `cmdexec`, `tex`,
`tex-shared` and `rop-wc` for subsystem isolation. `VERILATOR` selects
the simulator; these scripts do not install a compiler. Remote execution
and qualification still follow the repository proxy policy. The optional
registry and CTS generators read the pinned `specs` submodules, but write
their products locally. The bridge fixture includes only the two smoke
tapes, not a guest image or the full Venus corpus.

See `../../analysis/apu-cycle-cuts.md` for the counter definitions.

## Historical functional-tree guide

The following reference describes the source tree before migration.

Authoritative documents (read these before editing):

| Document | Owns |
|---|---|
| `AGENTS-impl-interplays.md` §16 | Live engine arborescence + dataflow; §15/open joints stay honest |
| `architecture/uncore/apu-vulkan-engine.md` | Engine decomposition, contracts, increments, CTS gate ladder (§13) |
| `architecture/uncore/apu-cts-ledger.md` | Generated CTS ledger — never hand-edit; regenerate via `tools/cts_ledger.py` |
| `specs/architecture/cts-*.md` | LOGIC/EXCEPTION decomposition cards per must-pass family |
| `specs/architecture/venus-fence-contract.md` | Completion/fence ordering contract |
| `specs/architecture/cts-isolated-tdd-methodology.md` | Isolated-test discipline |
| `tools/verilator/apu-performance.md` | Simulator/compiler performance worklog (dated entries) |
| `agents/guides/AGENTS-verilator-performance.md` | Verilator bottleneck methodology; §"APU Compiler/Simulator PGO And Bounded Unroll" is the policy of record |
| `architecture/uncore/apu-pgo-dma-increment.md`, `apu-simulator-pgo-implementation.md` | PGO policy/status of record |

## 1. What is in this directory

- `g6lc_apu_*.sv` (~614 files) — engines and leaves. Live path per
  impl-interplays §16: `g6lc_apu_sys` → `axi_lite`/`virtio_mmio` →
  `vgsys` → `vqwalk`/`apmem`/`tdma` → `vgtop` → `vgctl`, `vnpump`,
  `vndec`/`vnfront`/`vnrep`, `cmdrec`/`cmdexec`, `objtab`/`objpay`,
  `vgpages`, `shmod`/`shwave` (ShaderCore), `rast`, `xfer`, `doneq`.
- `include/` — per-engine packages (`g6lc_apu_pkg.sv`,
  `g6lc_apu_vn_pkg.sv`, `g6lc_apu_sh_pkg.sv`, `g6lc_apu_rast_pkg.sv`,
  `g6lc_apu_{bus,mp,cmdrec,cmdexec,objtab,objpay,vg,vgpages,vnfront,
  bitops,sfu,srgb,sh_op_lut,sku}_pkg.sv`, …). Generated files carry
  their generator and pin in the banner; regenerate, never hand-edit.
  The top-level `apu_cfg_t`/`apu_cfg_legal` lives one level up at
  `corev_apu/include/g6lc_apu_cfg_pkg.sv`.
- `tools/` — host generators/models/tests:
  - `gen_vn_tables.py` — Venus wire decoder/profile generator
    (`--audit-profile` is the bounded capability audit).
  - `cts_ledger.py`, `cts_prefilter.py`, `cts_axes.py` — CTS evidence
    pipeline (`.qpa` → `cts-results.json` → ledger).
  - `shader/` — `spirv_scan.py`/`spirv_model.py` (Gate-1 oracle),
    `shader_vectors.py`/`shader_audit.py` (vector corpus),
    `gen_sfu_tables.py`, `gen_dmprog.py`, `sg_reduce_spv.py`.
  - `test_vn_*.py`, `native_test_wire.py` — frozen host-model cohorts
    (run from copied, hashed inputs; see §5).
- `Flist.apu*` — per-leaf file lists consumed by every bench and the
  synth screens. A new module enters through a flist, never ad hoc.

## 2. Remote run settings (the only qualified path)

All Verilator regressions for this directory run through the remote
testharness proxy on an isolated source snapshot. Local WSL/PowerShell
runs are one-off diagnostics and never substitute (AGENTS.md §0.8).

```
verif/tb/apu/run-apu-remote-leaf.sh          # entry wrapper
  └─ verif/regress/remote/testharness_proxy.py apu-leaf <root> --stages …
       └─ remote: /opt/testharness/runs/apu-leaf-<ts>-<hash>/source
            └─ bash verif/tb/apu/run-apu-regress.sh --stages … --out …
```

- **Snapshot identity:** the pushed source tree's sha256 is proven equal
  locally, on arrival, and after the run (`snapshot.sha256`,
  `source-local.json`, `leaf-result.json` in each `remote-runs/apu-leaf-*`).
  A leaf result is evidence for exactly that tree — dirty-tree edits
  invalidate prior leaves.
- **Proxy subcommands:** `apu-leaf` (launch), `apu-leaf-collect <tag>`
  (verdict), `apu-leaf-progress <tags>` (poll). Detached `dev` launches
  return exit 4 = INCOMPLETE until collected.
- **Stages** (`run-apu-regress.sh --stages`):
  `unit` (objtab vgpages vgctl vnfront cmdexec xfer rast gcs doneq
  vndec vnrep vnpump shmod dmprog shwave-sfu shwave shcore) ·
  `top` (vgtop vgsys sys-venus) · `soc` (cva6-venus) · `bridge`
  (venus/venusoff build + selftest) · `synth` (Enable=0/1 yosys
  screens: vgpages objtab vnpump cmdexec vgctl rast vnfront shwave) ·
  `guest` (stock Ubuntu riscv64 Venus gate, ~1.2 GiB image) ·
  `profile` (static capability audit) · `dev` (bounded vgtop cohort) ·
  `perf` (throughput loop vs admitted capture).
- **Exit codes:** 0 PASS · 1 FAIL · 2 usage · 3 tools · 4 INCOMPLETE.
  INCOMPLETE is never a pass; missing PGO receipts, timeouts and
  unrun stages all land here.
- **Remote budget:** the builder reports 12 logical CPUs / ~115 GiB —
  at most ~12 aggregate compiler jobs (three concurrent isolated leaf
  runners at the default `-j4`). Unique run tags only; never kill a
  live workload; serialize shared-tree mutation.
- **Environment the leaf injects** (`testharness_proxy.py` ~line 2452):
  `APU_VERILATOR_SOURCE_ID_FILE`, `APU_SOURCE_FILES`, `TH_PROXY_TAG`,
  `VERILATOR=<remote toolchain>`, `YOSYS`, `APU_REGRESS_TIMEOUT`, and an
  allowlist of `APU_*` timeouts. `APU_VERILATOR_PGO=1` is forced
  internally — it is **not** user-env-allowlisted.
- **Artifacts:** large pulls go to
  `C:/Users/etcim/AppData/Local/Temp/cva6-artifacts/` (E: exhausted
  2026-09-15). Reclaim via `./build.sh clean diag verify formal timings
  stale --older-than 2d --include-active --dry-run` — never ad-hoc `rm`
  in `remote-runs/`; cited runs are evidence.
- **Credentials:** `build-platform/.remote-ssh-creds` via the
  build-platform `remote` gateway or `TH_*` env vars; never in-repo,
  never on the command line.

## 3. The build chain — what is always on

Selection entry point: `verif/tb/apu/local-verilator.sh`
(sourced by the heavy runners; executed standalone it builds the tool).
`apu_ensure_verilator` → `apu_select_verilator` exports, for the whole
process tree:

- `VERILATOR=verif/tb/apu/apu-verilator.sh` — the simulator-PGO wrapper
  (execs `apu_sim_pgo.py`). Every `"$VERILATOR" --binary` in every suite
  routes through it on remote leaves, including suites that never source
  `local-verilator.sh` themselves.
- `APU_REAL_VERILATOR` — the real compiler binary behind the wrapper.
- `APU_VERILATOR_FLAGS` — codegen flags array (see below); only scripts
  that reference it receive them.
- `VERILATOR_UNROLL_COUNT=256`, `VERILATOR_UNROLL_STMTS=131072`,
  `VERILATOR_UNROLL_ROLL_NARROW=0` — fork environment overrides pinned
  so ambient experiments cannot undo the policy.

| Layer | Mechanism | Policy |
|---|---|---|
| Compiler PGO | `apu_verilator_pgo.py` builds `tools/verilator` (5.008 + g6lc patches) out-of-tree via GCC generate→train→use on `vlt_pgo_train.sv` (threads 1 and 2, 60 s cap each). Receipt `pgo.json` validated by `apu_vlt_policy.py --check` (recipe/source/binary hashes, `unrolledLoops==2>0`, `profileUseReturnCode==0`). | ON by default (`APU_VERILATOR_PGO=1`); `=0` keeps the old plain cache, reported `compiler_pgo=external-unverified`; not allowed on leaves |
| Simulator PGO | `apu-verilator.sh` → `apu_sim_pgo.py` intercepts `--binary`/`--build`: C++ generation, GCC-instrumented build, bounded training via `apu_sim_training.py`, forced profile-use rebuild in identical object paths. Overrides CXX **and** LINK so compiler-PGO profiles cannot leak; rejects user `-fprofile-*` flags. Receipt `simulator-pgo.json` per model; `run-apu-regress.sh` exports `APU_SIM_RECEIPT_DIR` and a missing/invalid receipt yields INCOMPLETE. | ON by default (`APU_SIM_PGO=1`); forced internally for remote RTL leaves; `APU_AUTO_INSTALL=0` blocks stale/missing images — no unprofiled fallback |
| Bounded unroll | `--unroll-count 256 --unroll-stmts 131072 --stats` appended by both PGO drivers **and** pinned via `VERILATOR_UNROLL_*` env. | Always, on the PGO path |
| Codegen flags | `apu_vlt_policy.py::perf_flags()` → `APU_VERILATOR_FLAGS`: `--x-initial fast --inline-mult 500 --output-split-cfuncs 2000` (measured +4.4 %/+3.5 %/I1-layout, bit-exact cycles kept `--assert`), `-CFLAGS -march=native -DVL_SIMD_PREFER_512 -fno-semantic-interposition`, `-MAKEFLAGS OPT_FAST=-O3 OPT_SLOW=-O1 OPT_GLOBAL=-O2`. Opt-out `APU_VLT_NO_OPT=1`. | Applied only where the script passes `"${APU_VERILATOR_FLAGS[@]}"` — today: `run-apu-{vgtop,vgtop_lf,vgsys,shwave,alu64,tess}.sh` + `build-apu-{vgtop,shwave}.sh`. The other ~335 leaf benches still get sim-PGO + unroll + `OPT_*` through the wrapper but not these flags — promotion needs the directed bit-exact battery, not a silent add |
| Fork passes | `-fclock-skip-epoch -fclock-skip-sink -fdfg-peephole*` (measured 2.29–4.19× wall / ~49 % fewer insns on vgsys) | Opt-in `APU_VLT_FORK_PASSES=1` **and** `_fork_supports()` binary-marker check; sink is incompatible with `--timing`/`--binary`, DFG reports 0 candidates on current RTL — do not promote without the owed-before-adoption battery |
| Selective tuning | `verif/regress/remote/g6lc_hyp8_tuning.py --observe --plugin apu_vgsys_perf.lua` hot-TU rebuild; sentinel/DFG/native-db profiling (`g6lc_sentinel_execution.py`, `apu_replay_pair.py --profile`) | Manual experiment path (`APU_SIM_TUNING`); "No default or PGO changes" — never a silent default |

### Provisioning the compiler image — local build vs remote pull

The qualified compiler is the `tools/verilator` fork (5.008 + g6lc
patches), always used **with** compiler-PGO (`pgo.json`). Two ways to
provision it locally:

- **Local build (the working path):** run `bash verif/tb/apu/local-verilator.sh`
  standalone. `apu_build_verilator` runs `apu_verilator_pgo.py`
  (GCC generate→train→use on `vlt_pgo_train.sv`) and installs
  `bin/`+`include/`+`pgo.json`+`source.id` into `APU_VERILATOR_HOME`
  (default `${XDG_CACHE_HOME:-~/.cache}/librecore/apu-verilator-pgo-v1`).
  `~/.cache` is root-owned on this WSL image, so point
  `APU_VERILATOR_HOME=$HOME/apu-verilator-pgo-v1` (or any writable dir)
  before running the suites — `apu_select_verilator` then finds the
  ready image. This is the only path that produces a binary for *this*
  CPU's `-march`.
- **Remote pull (usually NOT usable locally):**
  `python3 verif/regress/remote/pull_apu_verilator.py` copies the remote
  leaf's already-built PGO image from
  `/opt/testharness/toolchains/apu-repo-verilator/<identity>/pgo-<recipe>/`
  into `$HOME/apu-verilator-pgo-v1`. **Caveat:** that image is compiled
  for the remote builder's `-march` (znver4 + AVX-512) and **SIGILLs** on
  local AVX2-only CPUs — it is only a drop-in when the local microarch
  matches the builder. On this machine the correct image is the local
  rebuild above (same `source.id`/recipe, natively compiled).

Either way `apu_repo_verilator_ready` re-validates `source.id`
(`git rev-parse HEAD` + source-diff sha256 of `tools/verilator`, or
`APU_VERILATOR_SOURCE_ID_FILE` on a leaf snapshot) and
`apu_vlt_policy.py --check` (`pgo.json` recipe/binary/profile hashes).
A stale or mismatched copy is rejected and rebuilt — never silently
used. System Verilator (e.g. 5.020) is **not** the qualified tool and
fails on large designs (`tb_g6lc_apu_vgtop` hits a 5.020 codegen bug);
always select the repo fork.

### Deliberate exceptions (documented, do not "fix" silently)

- `run-apu-perf.sh` and the regress `perf` stage: `APU_SIM_PGO=0` —
  dev throughput loop, "same results, shorter build". The perf gates
  compare against an admitted capture (`apu-perf-baseline.json` /
  `apu-perf-current.json`), not qualification.
- `run-apu-rast.sh` standalone bench: unsets `VERILATOR_UNROLL_*` and
  bypasses the wrapper to `APU_REAL_VERILATOR` — the bench's reference
  loops unroll into a ~344 MB TU that never compiles. The DUT has no
  loop needing the policy.
- `run-apu-vgsys.sh`: `VGSYS_INLINE=(--inline-mult -1)` only for the
  legacy dual-model decoder workaround on Verilator 5.008
  (`VGSYS_SPLIT=0`, non-build-only); split models keep the bounded
  inline policy.
- Local `APU_SIM_PGO=0` / `APU_VERILATOR_PGO=0`: diagnostic-only,
  reported unverified; remote leaves force PGO internally regardless.

## 4. Core guiding files

| File | Role |
|---|---|
| `verif/tb/apu/local-verilator.sh` | Tool selection/provisioning; functions `apu_ensure_verilator`, `apu_select_verilator`, `apu_verilator_flags`, `apu_repo_verilator_ready`, `apu_record_verilator` |
| `verif/tb/apu/apu-verilator.sh` | Simulator-PGO wrapper exec'd as `$VERILATOR` |
| `verif/tb/apu/apu_vlt_policy.py` | Shared recipe: `unroll_flags()`, `perf_flags()`, `recipe_id()`, `validate_receipt()`; `--flags`/`--check`/`--recipe` CLI |
| `verif/tb/apu/apu_verilator_pgo.py` | Compiler-PGO builder (private attempt, receipt `pgo.json`) |
| `verif/tb/apu/apu_sim_pgo.py` | Simulator-PGO driver; receipt `simulator-pgo.json`; `verilate_only`, `receipt_valid`, `source_state` |
| `verif/tb/apu/apu_sim_training.py` | Bounded per-top training workloads; unknown top = blocked, no silent fallback |
| `verif/tb/apu/verilator-pgo-cxx.sh` | GCC `-fprofile-generate/-fprofile-use -fprofile-correction` (+opt-in LTO) wrapper |
| `verif/tb/apu/vlt_pgo_train.sv` | Fixed compiler-training SV (verification-only, not APU RTL) |
| `verif/tb/apu/run-apu-regress.sh` | Unified stage launcher; sources `local-verilator.sh` when `APU_VERILATOR_SOURCE_ID_FILE` is set (remote leaf path) |
| `verif/tb/apu/run-apu-remote-leaf.sh` | Local entry to `testharness_proxy.py apu-leaf` |
| `verif/regress/remote/pull_apu_verilator.py` | Pulls the remote leaf's PGO-built repo Verilator into `$HOME/apu-verilator-pgo-v1`; only usable when local `-march` matches the builder (remote image is znver4/AVX-512 → SIGILL on AVX2-only hosts) |
| `verif/tb/apu/run-apu-{vgtop,vgtop_lf,vgsys,shwave,alu64,tess,qrydelta,dev,perf,rast,regress}.sh` + `build-apu-{vgtop,shwave}.sh` | The 13 scripts that source `local-verilator.sh` (wrapper + unroll env + flags where referenced) |
| `verif/tb/apu/run-apu-<leaf>.sh` (343 total) | Per-leaf benches; inherit the wrapper on leaves, plain `verilator` locally |
| `verif/tb/apu/apu_replay_pair.py` | ABBA replay pairs (`--baseline/--candidate/--session/--out`, `--profile`, `--warm-directory`) |
| `verif/tb/apu/test_apu_{sim_pgo,vlt_policy,dev}.py`, `test_local_verilator.py` | Policy/receipt/selector unit tests |
| `tools/verilator/` | The Verilator fork submodule (5.008 + g6lc patches; `8c69f297…` lineage) |

Receipt identities that must never be bypassed: compiler `pgo.json`
(recipe+source+binary+profiles+unroll counters), simulator
`simulator-pgo.json` (request hash, binary sha, mode `profile-use`),
leaf `snapshot.sha256`/`source-local.json`/`leaf-result.json`, and the
`toolchain.txt` each run records.

## 5. Test-driven development rules for this directory

1. **Evidence classes stay separate.** A fixture PASS is not CTS
   coverage; a CTS `Pass`/`NotSupported` is not device qualification;
   a leaf PASS covers selected stages on one snapshot only. The
   aggregate runner requires nonempty valid stages, positive checked
   work, enabled/disabled synth evidence, and hashed logs — old partial
   `--remote` routing is refused.
2. **Oracle independence.** Gate 1 = RTL bit-exact vs `spirv_model.py`;
   Gate 2 = ≤2 ULP vs lavapipe (integer/bool bit-exact) with per-shader
   max reported. Wire decode vs `vn_golden.py` + Mesa C decode harness.
   Never substitute one oracle for another or widen tolerances to hide
   a defect.
3. **CTS is the acceptance oracle.** Pinned `specs/VK-GL-CTS`
   (`vulkan-cts-1.4.6.2` = `f6a29701…`), must-pass lists consumed
   as-is, `Pass`/`NotSupported` (honest absence only) acceptable,
   `Fail`/`Crash`/`Timeout`/`InternalError`/`ResourceError` are defects
   to classify — never re-labelled, no waivers, no test patches. Every
   increment names its caselist and reports the ledger delta
   (`cts_ledger.py` → `apu-cts-ledger.md`, generated).
4. **Negative controls are mandatory.** Every positive vector family
   keeps its wrong-arm/mutation control (`ue_cneg_*`, `neg_*` arms);
   the perf runner refuses identical control/candidate images; a
   missing readmem input must not produce a vacuous PASS (0 cases).
5. **Frozen inputs for host cohorts.** `test_vn_*.py` /
   `native_test_wire.py` run from copied, hashed Python inputs while the
   live tree keeps moving; byte-identical regeneration is the gate.
   Host-model durations are never simulator throughput or PGO claims.
6. **Remote throughput.** ≤12 aggregate jobs on the 12-CPU builder;
   unique tags; `remote-runs/` cleanup only via `build.sh clean`;
   cited runs are evidence. Detached launches must be collected —
   exit 4 is INCOMPLETE, not failure or pass.
7. **No silent promotion.** Fork passes, selective tuning, new codegen
   flags and unroll-policy changes are opt-in experiments until they
   carry the directed bit-exact/differential battery on the affected
   benches. `APU_VLT_NO_OPT=1`, `APU_SIM_PGO=0`,
   `APU_VERILATOR_PGO=0` exist for diagnosis only and are reported
   unverified.
8. **Licensing/SoC gates still apply.** `AGENTS.md` §0.2 carry-over
   checklist, §0.4 licensing pass for code edits, §0.6 spec-traceability
   rows, and `AGENTS-coding-philosophy.md` timing-impact notes bind
   every RTL change here exactly as elsewhere.

## 6. Quick reference

```bash
# Qualified remote leaf (isolated snapshot, full PGO chain)
bash verif/tb/apu/run-apu-remote-leaf.sh                       # unit,top,soc,bridge,synth
APU_LEAF_STAGES=dev APU_DEV_COHORT=layout \
  bash verif/tb/apu/run-apu-remote-leaf.sh                     # detached dev cohort
python3 verif/regress/remote/testharness_proxy.py \
  apu-leaf-collect apu-leaf-<tag>                             # verdict for a detached run

# Local diagnostics only (never qualification)
# (remote pull SIGILLs on AVX2-only hosts — build locally instead)
bash verif/tb/apu/local-verilator.sh                           # build repo Verilator+PGO once -> APU_VERILATOR_HOME
export APU_VERILATOR_HOME=$HOME/apu-verilator-pgo-v1          # if ~/.cache is unwritable, use a $HOME image
bash verif/tb/apu/run-apu-dev.sh                               # 4-probe dev cohort
bash verif/tb/apu/run-apu-perf.sh                              # perf loop, PGO off by design
bash verif/tb/apu/run-apu-ci.sh --coverage standard            # host CI cohort

# Evidence tooling
python3 -B corev_apu/apu/tools/gen_vn_tables.py --audit-profile
python3 -B corev_apu/apu/tools/cts_ledger.py …                 # regenerate CTS ledger
python3 -B -m unittest discover -s verif/tb/apu -p 'test_*.py' # policy/selector tests (WSL)
```

Environment knobs (all optional, all recorded): `APU_BUILD_JOBS`
(default 4), `APU_BUILD_CACHE`/`XDG_CACHE_HOME` (default
`~/.cache/librecore/apu`), `APU_VERILATOR_HOME`, `APU_AUTO_INSTALL`,
`APU_TOOL_SETUP_TIMEOUT` (1200), `APU_SIM_PGO_TIMEOUT` (1800),
`APU_SIM_BUILD_TIMEOUT` (600), `APU_SIM_TRAIN_TIMEOUT` (60),
`APU_REGRESS_TIMEOUT`, `APU_CI_{STANDARD,FULL}_SUITES`,
`APU_CI_SUITE_TIMEOUT`, `APU_CI_JOBS`, `VGSYS_SPLIT`, `VGSYS_OBSERVE`,
`APU_MP_BURST`, `APU_RAST_GFLAGS` (`-GName=<int>` only),
`APU_LEAF_{STAGES,TIMEOUT,DETACH}`.
